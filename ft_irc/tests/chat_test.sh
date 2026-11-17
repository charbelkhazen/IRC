#!/bin/bash
# Multi-client nc tests for ircserv (run from ft_irc/: bash tests/chat_test.sh)
# Each nc client reads its input from a fifo and writes what it receives to a file.
# \r is stripped before comparing (the server forwards lines as received until step 6).

PORT=${PORT:-6699}
BIN=./ircserv
D=$(mktemp -d)
PASS=0; FAIL=0
PIDS=()

cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$D"; }
trap cleanup EXIT

check() # name expected_file actual_file
{
	if diff <(tr -d '\r' < "$2") <(tr -d '\r' < "$3") > "$D/diff"; then
		echo "PASS $1"; PASS=$((PASS + 1))
	else
		echo "FAIL $1"; cat "$D/diff"; FAIL=$((FAIL + 1))
	fi
}

start_server() # [ulimit -n]
{
	( [ -n "$1" ] && ulimit -n "$1"; exec $BIN "$PORT" pw ) > "$D/server.log" 2>&1 &
	SRV=$!; PIDS+=("$SRV")
	sleep 0.3
}

# connect <name> <fd>: nc reads from fifo $D/in<name>, output in $D/out<name>
connect()
{
	mkfifo "$D/in$1"
	nc -C 127.0.0.1 "$PORT" < "$D/in$1" > "$D/out$1" &
	eval "PID_$1=$!"; PIDS+=("$!")
	eval "exec $2>\"$D/in$1\""
	sleep 0.3
}

say() { printf '%s' "$2" >&"$1"; sleep 0.3; }   # say <fd> <bytes>

[ -x "$BIN" ] || { echo "build first: make"; exit 1; }

# ---------- test 1: three clients chat ----------
start_server
connect A 7; connect B 8; connect C 9
say 7 $'hello from A\n'
say 8 $'hello from B\n'
say 9 'com'; say 9 'man'; say 9 $'d\n'          # subject partial-data test
kill "$PID_C"; sleep 0.3                          # C disconnects
say 7 $'after C left\n'

printf '%s\n' 'Welcome, Client4' 'Client5 has joined' 'Client6 has joined' \
	'hello from B' 'command' 'Client6 has left' > "$D/expA"
printf '%s\n' 'Welcome, Client5' 'Client6 has joined' \
	'hello from A' 'command' 'Client6 has left' 'after C left' > "$D/expB"
printf '%s\n' 'Welcome, Client6' 'hello from A' 'hello from B' > "$D/expC"
check "A receives B, C and notifications" "$D/expA" "$D/outA"
check "B receives A, C and notifications" "$D/expB" "$D/outB"
check "C receives A, B (partial line rebuilt)" "$D/expC" "$D/outC"

# server side: lines reassembled exactly as sent, in order
printf '%s\n' 'hello from A\r\n' 'hello from B\r\n' 'command\r\n' 'after C left\r\n' > "$D/expS"
sed -n 's/^LINE \[[0-9]*\] "\(.*\)"$/\1/p' "$D/server.log" > "$D/lines"
check "server reassembles every line" "$D/expS" "$D/lines"

exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 2 (step 3): accept failure registers nothing ----------
# fds 0-2 + listener 3 + clients 4,5 => the 3rd accept fails with EMFILE
start_server 6
connect A 7; connect B 8; connect C 9
say 7 $'hi B\n'
say 8 $'hi A\n'
kill -0 "$SRV" 2>/dev/null && alive=yes || alive=no
printf 'yes\n' > "$D/expAlive"; printf '%s\n' "$alive" > "$D/alive"
check "server survives failed accept" "$D/expAlive" "$D/alive"
printf '%s\n' 'Welcome, Client4' 'Client5 has joined' 'hi A' > "$D/expA"
printf '%s\n' 'Welcome, Client5' 'hi B' > "$D/expB"
check "A unaffected, no ghost client" "$D/expA" "$D/outA"
check "B unaffected, no ghost client" "$D/expB" "$D/outB"
: > "$D/empty"
check "rejected client gets nothing" "$D/empty" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 3 (step 4): fatal poll error stops the server with exit 1 ----------
start_server
connect A 7; connect B 8                 # poll watches 3 fds: listener, A, B
prlimit --pid "$SRV" --nofile=2:2        # fd limit < fds watched -> poll fails (EINVAL)
sleep 3                                  # longer than poll's 2.5 s timeout
if kill -0 "$SRV" 2>/dev/null; then st=running; else wait "$SRV"; st="exit $?"; fi
printf 'exit 1\n' > "$D/expExit"; printf '%s\n' "$st" > "$D/exit"
check "server exits with 1 on fatal poll error" "$D/expExit" "$D/exit"
printf '1\n' > "$D/expErr"; grep -c 'Error: poll failed' "$D/server.log" > "$D/err"
check "server reports the poll error once" "$D/expErr" "$D/err"
exec 7>&- 8>&-

echo "---- $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
