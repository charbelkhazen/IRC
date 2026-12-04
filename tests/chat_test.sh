#!/bin/bash
# Multi-client nc tests for ircserv (run from the repo root: bash tests/chat_test.sh)
# Each nc client reads its input from a fifo and writes what it receives to a file.
# Client output is compared exactly: every line the server sends ends with \r\n.

PORT=${PORT:-6699}
BIN=./ircserv
D=$(mktemp -d)
PASS=0; FAIL=0
PIDS=()

TMUX_SOCK="irctest$$"   # private tmux server for the irssi tests

cleanup() { tmux -L "$TMUX_SOCK" kill-server 2>/dev/null; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$D"; }
trap cleanup EXIT
trap '' PIPE            # writing to a client the server closed fails that check, not the whole run

# wait_until <command...>: retries every 0.05 s until it succeeds, at most ~2 s (no fixed pauses)
wait_until()
{
	local i
	for i in $(seq 1 40); do "$@" && return 0; sleep 0.05; done
	return 1
}
wait_long() # same, at most ~6 s: valgrind start-up and exit (leak check) are slow
{
	local i
	for i in $(seq 1 120); do "$@" && return 0; sleep 0.05; done
	return 1
}
socks() { ls -l "/proc/$SRV/fd" 2>/dev/null | grep -c socket; }   # sockets the server holds
socks_is() { [ "$(socks)" = "$1" ]; }
socks_above() { [ "$(socks)" -gt "$1" ]; }
dead() { ! kill -0 "$1" 2>/dev/null; }
recvs() { grep -c '^RECV' "$D/server.log"; }                        # recv calls logged by the server
recvs_above() { [ "$(recvs)" -gt "$1" ]; }

check() # name expected_file actual_file: waits for actual to match (max ~2 s), then 0.1 s more
{       # so a late unexpected line still fails the check
	wait_until cmp -s "$2" "$3"; sleep 0.1
	if diff "$2" "$3" > "$D/diff"; then
		echo "PASS $1"; PASS=$((PASS + 1))
	else
		echo "FAIL $1"; cat "$D/diff"; FAIL=$((FAIL + 1))
	fi
}

start_server() # [ulimit -n]
{
	( [ -n "$1" ] && ulimit -n "$1"; exec $BIN "$PORT" pw ) > "$D/server.log" 2>&1 &
	SRV=$!; PIDS+=("$SRV")
	wait_until grep -q '^Listening' "$D/server.log"
}

# connect <name> <fd> [plain]: nc reads from fifo $D/in<name>, output in $D/out<name>
# default nc -C (sends \r\n); "plain" sends bare \n
connect()
{
	local crlf=-C n; [ "$3" = plain ] && crlf=
	n=$(socks)
	mkfifo "$D/in$1"
	nc $crlf 127.0.0.1 "$PORT" < "$D/in$1" > "$D/out$1" &
	eval "PID_$1=$!"; PIDS+=("$!")
	eval "exec $2>\"$D/in$1\""
	wait_until socks_above "$n"                   # the server accepted it (never, if accept failed)
}

say() # say <fd> <bytes>: send, then wait until the server has received it (keeps order and pieces)
{
	local n; n=$(recvs)
	printf '%s' "$2" >&"$1"
	wait_until recvs_above "$n"
	case "$2" in *$'\n') wait_until recv_ended "$n";; esac   # nc -C writes "\r\n" separately
}
# recv_ended <n>: a recv after the first n ends the line (logged with a literal \n)
recv_ended() { grep '^RECV' "$D/server.log" | tail -n +$(($1 + 1)) | grep -q '\\n"$'; }
rep() { printf "%0${2}d" 0 | tr 0 "$1"; }         # rep <char> <count>
lines() { printf '%s\r\n' "$@"; }                 # expected client output
e421() { printf ':ircserv 421 %s %s :Unknown command' "$1" "$2"; }   # e421 <nick> <COMMAND>
e451() { printf ':ircserv 451 * %s :You have not registered' "$1"; }  # e451 <COMMAND>: not registered

[ -x "$BIN" ] || { echo "build first: make"; exit 1; }

# ---------- test 1: three clients, each line answered to its sender only ----------
start_server
connect A 7; connect B 8; connect C 9
say 7 $'hello from A\n'
say 8 $'hello from B\n'
say 9 'com'; say 9 'man'; say 9 $'d\n'          # subject partial-data test
kill "$PID_C"; wait_until socks_is 3               # C disconnects: listener + A + B left
say 7 $'after C left\n'

lines "$(e451 HELLO)" "$(e451 AFTER)" > "$D/expA"       # not registered: 451, target *
lines "$(e451 HELLO)" > "$D/expB"
lines "$(e451 COMMAND)" > "$D/expC"
check "A: own replies only, nothing relayed, no join/leave notices" "$D/expA" "$D/outA"
check "B: own reply only, nothing relayed, no join/leave notices" "$D/expB" "$D/outB"
check "C: partial line rebuilt, answered as COMMAND" "$D/expC" "$D/outC"

# server side: lines reassembled exactly as sent, in order, \r\n stripped
printf '%s\n' 'hello from A' 'hello from B' 'command' 'after C left' > "$D/expS"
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
lines "$(e451 HI)" > "$D/expA"
lines "$(e451 HI)" > "$D/expB"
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
for i in $(seq 1 80); do dead "$SRV" && break; sleep 0.05; done   # up to 4 s: poll's timeout is 2.5 s
if kill -0 "$SRV" 2>/dev/null; then st=running; else wait "$SRV"; st="exit $?"; fi
printf 'exit 1\n' > "$D/expExit"; printf '%s\n' "$st" > "$D/exit"
check "server exits with 1 on fatal poll error" "$D/expExit" "$D/exit"
printf '1\n' > "$D/expErr"; grep -c 'Error: poll failed' "$D/server.log" > "$D/err"
check "server reports the poll error once" "$D/expErr" "$D/err"
exec 7>&- 8>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 4 (step 5): SIGINT / SIGQUIT stop the server cleanly ----------
# valgrind --track-fds lists the fds still open at exit: only 0,1,2 means cleanup ran
for SIG in INT QUIT; do
	valgrind --track-fds=yes --log-file="$D/vg.log" $BIN "$PORT" pw > "$D/server.log" 2>&1 &
	SRV=$!; PIDS+=("$SRV"); wait_long grep -q '^Listening' "$D/server.log"
	connect A 7; connect B 8
	kill -"$SIG" "$SRV"; wait_long dead "$SRV"    # server is waiting in poll -> EINTR
	if kill -0 "$SRV" 2>/dev/null; then st=running; else wait "$SRV"; st="exit $?"; fi
	printf 'exit 0\n' > "$D/expExit"; printf '%s\n' "$st" > "$D/exit"
	check "SIG$SIG: server exits with 0" "$D/expExit" "$D/exit"
	# (valgrind's own log file shows up as an extra fd, so count sockets only)
	{ grep -q 'FILE DESCRIPTORS' "$D/vg.log" && echo 'fd report: yes' || echo 'fd report: no'
	  echo "open sockets: $(grep -c 'Open AF_INET socket' "$D/vg.log")"
	  grep -o 'in use at exit: .*' "$D/vg.log"; } > "$D/fd"
	printf 'fd report: yes\nopen sockets: 0\nin use at exit: 0 bytes in 0 blocks\n' > "$D/expFd"
	check "SIG$SIG: every socket closed, no heap left at exit" "$D/expFd" "$D/fd"
	exec 7>&- 8>&-
	kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*
done

# ---------- test 5 (step 6): line endings and overlong lines ----------
start_server
connect A 7; connect B 8 plain                   # B sends bare \n
say 8 $'bare newline from B\n'
say 7 "$(rep X 1000)"; say 7 "$(rep X 1000)"     # partial line > 510: inbuf capped
say 7 $'\n'
say 7 "$(rep Z 800)"$'\n'                         # complete line > 510 in one recv
say 7 $'hi\n'
say 8 $'still there\n'                            # A stayed connected
x=$(e451 "$(rep X 510)"); z=$(e451 "$(rep Z 510)")    # replies cut to 510 too (512 with \r\n)
lines "${x:0:510}" "${z:0:510}" "$(e451 HI)" > "$D/expA"
lines "$(e451 BARE)" "$(e451 STILL)" > "$D/expB"
check "overlong lines cut at 510 (and the replies echoing them), sender stays connected" "$D/expA" "$D/outA"
check "bare \n understood, reply ends with \r\n" "$D/expB" "$D/outB"
exec 7>&- 8>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 6 (step 2): immediate restart while a client was connected ----------
# the old connection lingers (FIN-WAIT/TIME_WAIT); SO_REUSEADDR lets bind succeed anyway
start_server
connect A 7
kill -INT "$SRV"; wait "$SRV" 2>/dev/null
start_server
kill -0 "$SRV" 2>/dev/null && st=running || st=dead
{ echo "$st"; head -1 "$D/server.log"; } > "$D/restart"
printf 'running\nListening on port %s\n' "$PORT" > "$D/expRestart"
check "immediate restart: port reusable" "$D/expRestart" "$D/restart"
exec 7>&-
kill "$SRV" "$PID_A" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 7 (step 8): clients removed after the round, no invalid memory access ----------
# a client is marked dead mid-round and removed by sweep(); valgrind must report 0 errors
valgrind --log-file="$D/vg.log" $BIN "$PORT" pw > "$D/server.log" 2>&1 &
SRV=$!; PIDS+=("$SRV"); wait_long grep -q '^Listening' "$D/server.log"
connect A 7
printf 'last words\n' | timeout 5 nc -C -N 127.0.0.1 "$PORT" > /dev/null   # a line and the close together
wait_until socks_is 2                                                        # listener + A
connect C 9; kill "$PID_C"; wait_until socks_is 2                            # abrupt close; reuses fd 6
kill -INT "$SRV"; wait "$SRV" 2>/dev/null
: > "$D/expA"
check "peers closing mid-round: A receives nothing" "$D/expA" "$D/outA"
printf 'ERROR SUMMARY: 0 errors\n' > "$D/expVg"
grep -o 'ERROR SUMMARY: [0-9]* errors' "$D/vg.log" > "$D/vg"
check "disconnects mid-round: no invalid memory access" "$D/expVg" "$D/vg"
exec 7>&- 9>&-
kill "$PID_A" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 8 (step 10): parser unit test (tests/parser_test.cpp) ----------
if c++ -Wall -Wextra -Werror -std=c++98 tests/parser_test.cpp Message.cpp -o "$D/parser_test"; then
	while IFS= read -r l; do
		echo "$l"
		case $l in PASS*) PASS=$((PASS + 1));; FAIL*) FAIL=$((FAIL + 1));; esac
	done < <("$D/parser_test")
else
	echo "FAIL parser test does not build"; FAIL=$((FAIL + 1))
fi

# ---------- test 9 (step 12): dispatch: parse, then answer ----------
start_server
connect A 7; connect B 8
say 7 $'hello\n'                                  # lowercase -> echoed uppercased
say 7 $'foo\nbar\nbaz\n'                          # several commands in one packet, order kept
say 7 $'\n'; say 7 $'   \n'; say 7 $':alice\n'     # empty, spaces only, prefix only: ignored
say 7 $':alice NICKX bob\n'                        # prefix skipped, the command is answered
say 7 $'PRIVMSG #c :hi there\n'                    # params and trailing don't reach the reply
say 7 $'001 me\n'                                  # a numeric from a client is just unknown
say 7 'fo'; say 7 $'o2\n'                          # split across two packets
lines "$(e451 HELLO)" "$(e451 FOO)" "$(e451 BAR)" "$(e451 BAZ)" \
	"$(e451 NICKX)" "$(e451 PRIVMSG)" "$(e451 001)" "$(e451 FOO2)" > "$D/expA"
check "every command answered (451: not registered), empty lines ignored" "$D/expA" "$D/outA"
: > "$D/expB"
check "commands are never relayed to other clients" "$D/expB" "$D/outB"
connect C 9                                        # fresh client: its output holds only the burst
burst=; for i in $(seq 1 300); do burst+="c$i"$'\n'; done
say 9 "$burst"                                     # 300 commands in one write
for i in $(seq 1 300); do lines "$(e451 "C$i")"; done > "$D/expC"
check "300 commands in one write: 300 replies, in order" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 10 (step 13): CAP, the first command in the table ----------
start_server
connect A 7; connect B 8
say 7 $'CAP LS\n'                                 # no capabilities offered
say 7 $'CAP LS 302\n'                             # what irssi sends: version ignored
say 7 $'cap LS\n'                                 # command uppercased, found in the table
say 7 $'CAP END\n'                                # nothing to answer
say 7 $'CAP\n'                                    # missing subcommand
say 7 $'CAP FOO bar\n'                            # unknown subcommand
say 7 $'CAP end\n'; say 7 $'CAP ls\n'             # subcommands are case-sensitive
say 7 $'NOTCAP LS\n'                              # other commands: 451 before registration
lines ':ircserv CAP * LS :' ':ircserv CAP * LS :' ':ircserv CAP * LS :' \
	':ircserv 461 * CAP :Not enough parameters' ':ircserv 410 * FOO :Invalid CAP command' \
	':ircserv 410 * end :Invalid CAP command' ':ircserv 410 * ls :Invalid CAP command' \
	"$(e451 NOTCAP)" > "$D/expA"
check "CAP: LS answered, END silent, errors 461/410, others 451 before registration" "$D/expA" "$D/outA"
: > "$D/expB"
check "CAP is never relayed to other clients" "$D/expB" "$D/outB"
exec 7>&- 8>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 12 (step 14): PASS ----------
start_server
connect A 7; connect B 8; connect C 9 plain        # C: plain nc, sends exactly the bytes written
say 7 $'PASS\n'                                   # missing param
say 7 $'PASS pw\n'; say 7 $'PASS :pw\n'; say 7 $'pass pw\n'   # correct: no reply
say 7 $'CAP LS\n'                                 # still connected, and every PASS above was silent
before=$(socks)
say 7 $'PASS PW\n'; wait_until socks_is $((before - 1))   # case-sensitive: wrong
after=$(socks)
say 9 'PASS wro'                                   # split: the line completes in the next piece,
say 9 $'ng\r\nCAP LS\r\n'                         #   which also carries the CAP (read in one recv)
lines ':ircserv 461 * PASS :Not enough parameters' ':ircserv CAP * LS :' \
	':ircserv 464 * :Password incorrect' 'ERROR :Password incorrect' > "$D/expA"
check "PASS: 461, silent when correct, 464 + ERROR when wrong" "$D/expA" "$D/outA"
printf 'sockets: 4 -> 3\n' > "$D/expSock"; printf 'sockets: %s -> %s\n' "$before" "$after" > "$D/sock"
check "PASS wrong: the server closes the connection after the ERROR" "$D/expSock" "$D/sock"
sed -n 's/^LINE \[[0-9]*\] "\(.*\)"$/\1/p' "$D/server.log" | grep -iE '^(PASS|CAP)' > "$D/lines"
printf '%s\n' 'PASS' 'PASS pw' 'PASS :pw' 'pass pw' 'CAP LS' 'PASS PW' 'PASS wrong' > "$D/expS"
check "PASS wrong: the server handles nothing after it (LINE log)" "$D/expS" "$D/lines"
lines ':ircserv 464 * :Password incorrect' 'ERROR :Password incorrect' > "$D/expC"
check "PASS wrong split + CAP: exactly 464 + ERROR, the CAP ignored" "$D/expC" "$D/outC"
: > "$D/expB"
check "PASS wrong: the others receive nothing" "$D/expB" "$D/outB"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# a closing client is still read (input discarded): closing a socket with unread input sends
# RST, and the client may lose the ERROR. Without that read, ~half the ERRORs are lost; with it,
# none on an idle machine, but data the client sends after our close() still triggers RST
# (~1 in 9 on a loaded machine, not fixed: see ROADMAP step 14). Up to 5 of 20 lost is accepted.
# Limit: removing POLLIN for closing clients loses only ~4 of 20, so this loop catches it only sometimes.
start_server
lost=0
for i in $(seq 1 20); do
	mkfifo "$D/inR"; n=$(socks)
	nc -C 127.0.0.1 "$PORT" < "$D/inR" > "$D/outR" & PR=$!
	exec 6> "$D/inR"; wait_until socks_above "$n"               # connected: the server accepted it
	printf 'PASS wrong\nCAP LS\n' >&6
	wait_until grep -q '^ERROR :Password incorrect' "$D/outR" || lost=$((lost + 1))
	exec 6>&-; kill "$PR" 2>/dev/null; wait "$PR" 2>/dev/null; rm -f "$D/inR"
done
[ "$lost" -le 5 ] && res="lost: 5 or fewer" || res="lost: $lost"
printf 'lost: 5 or fewer\n' > "$D/expLost"; printf '%s\n' "$res" > "$D/lost"
check "PASS wrong + more input, 20 times: the ERROR arrives (at most 5 lost)" "$D/expLost" "$D/lost"
kill "$SRV" 2>/dev/null; wait 2>/dev/null

if command -v python3 > /dev/null; then
	# PASS bad and the client's FIN arrive together: the closing client still gets its ERROR
	start_server
	timeout 5 python3 -I tests/raw_client.py "$PORT" half-close > "$D/outH"
	lines ':ircserv 464 * :Password incorrect' 'ERROR :Password incorrect' > "$D/expH"
	check "PASS wrong then half-close: 464 + ERROR still delivered" "$D/expH" "$D/outH"
	kill "$SRV" 2>/dev/null; wait 2>/dev/null
	# a broken connection is removed even with output still queued (drop() empties the outbuf)
	start_server
	python3 -I tests/raw_client.py "$PORT" slow-reset
	for i in $(seq 1 30); do [ "$(socks)" = 1 ] && break; sleep 0.1; done
	errs=$(grep -cE '(send|recv) failed' "$D/server.log")   # reset seen by recv or by send: 1 error
	printf 'sockets: 1\nerrors: 1\n' > "$D/expSl"
	printf 'sockets: %s\nerrors: %s\n' "$(socks)" "$errs" > "$D/sl"
	check "broken with output queued: removed at once, one error (no send loop)" "$D/expSl" "$D/sl"
	kill "$SRV" 2>/dev/null; wait 2>/dev/null
else
	echo "SKIP raw client tests (python3 not installed)"
fi

# ---------- test 13 (step 14): wrong PASS under valgrind ----------
valgrind --log-file="$D/vg.log" $BIN "$PORT" pw > "$D/server.log" 2>&1 &
SRV=$!; PIDS+=("$SRV"); wait_long grep -q '^Listening' "$D/server.log"
connect A 7; connect B 8
say 7 $'PASS bad\nCAP LS\n'; wait_until socks_is 2   # closing path: flush, then removal by sweep()
printf 'sockets: 2\n' > "$D/expSock"; printf 'sockets: %s\n' "$(socks)" > "$D/sock"
kill -INT "$SRV"; wait "$SRV" 2>/dev/null
check "PASS wrong under valgrind: client removed (listener + B left)" "$D/expSock" "$D/sock"
printf 'ERROR SUMMARY: 0 errors\n' > "$D/expVg"
grep -o 'ERROR SUMMARY: [0-9]* errors' "$D/vg.log" > "$D/vg"
check "PASS wrong: no invalid memory access" "$D/expVg" "$D/vg"
exec 7>&- 8>&-
kill "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 14 (step 15): NICK ----------
start_server
connect A 7; connect B 8; connect C 9
say 7 $'CAP LS\n'                                  # no nickname yet: target *
say 7 $'NICK\n'; say 7 $'NICK :\n'                  # 431
say 7 $'NICK 1bob\n'; say 7 $'NICK b@d\n'; say 7 $'NICK abcdefghij\n'   # 432: first char, bad char, 10 chars
say 7 $'NICK bob\n'; say 7 $'CAP LS\n'             # set silently; the target is now bob
say 8 $'NICK BOB\n'                                # 433: taken, case-insensitive
say 7 $'NICK bob\n'; say 7 $'NICK Bob\n'; say 7 $'CAP LS\n'   # own nick again / new case: allowed
say 8 $'nick [x]-_^\n'; say 8 $'CAP LS\n'          # specials and '-' allowed
say 9 $'NICK abcdefghi\n'; say 9 $'CAP LS\n'       # 9 chars: allowed
lines ':ircserv CAP * LS :' ':ircserv 431 * :No nickname given' ':ircserv 431 * :No nickname given' \
	':ircserv 432 * 1bob :Erroneous nickname' ':ircserv 432 * b@d :Erroneous nickname' \
	':ircserv 432 * abcdefghij :Erroneous nickname' ':ircserv CAP bob LS :' ':ircserv CAP Bob LS :' > "$D/expA"
check "NICK: 431, 432, set silently, own nick and new case allowed" "$D/expA" "$D/outA"
lines ':ircserv 433 * BOB :Nickname is already in use' ':ircserv CAP [x]-_^ LS :' > "$D/expB"
check "NICK: 433 when taken (case-insensitive), specials allowed" "$D/expB" "$D/outB"
kill "$PID_A"; wait_until socks_is 3               # A leaves: Bob is free again
say 9 $'NICK BOB\n'; say 9 $'CAP LS\n'
lines ':ircserv CAP abcdefghi LS :' ':ircserv CAP BOB LS :' > "$D/expC"
check "NICK: 9 chars allowed, a nick is freed when its client leaves" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 15 (step 16): USER ----------
start_server
connect A 7; connect B 8
say 7 $'USER\n'; say 7 $'USER bob 0 *\n'           # 461: no params, only 3
say 7 $'USER :\n'                                  # 461: a single (empty) param
say 7 $'USER bob 0 * :Bob Smith\n'                 # stored silently
say 7 $'USER bob 0 * :Again\n'                     # 462: only once
say 8 $'user ann 0 * :x\n'                         # lowercase command: stored silently
say 8 $'USER ann 0 * :y\n'                         # 462
lines ':ircserv 461 * USER :Not enough parameters' ':ircserv 461 * USER :Not enough parameters' \
	':ircserv 461 * USER :Not enough parameters' ':ircserv 462 * :You may not reregister' > "$D/expA"
check "USER: 461 when incomplete, stored silently, 462 the second time" "$D/expA" "$D/outA"
lines ':ircserv 462 * :You may not reregister' > "$D/expB"
check "USER: lowercase accepted, per-client (B unaffected by A)" "$D/expB" "$D/outB"
exec 7>&- 8>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 16 (step 17): registration ----------
welcome() { lines ":ircserv 001 $1 :Welcome to the Internet Relay Network $1!$2@127.0.0.1" \
	":ircserv 002 $1 :Your host is ircserv, running version 1.0" ":ircserv 003 $1 :This server was created today" \
	":ircserv 004 $1 ircserv 1.0 i itkol" ":ircserv 422 $1 :MOTD File is missing"; }   # welcome <nick> <user>
start_server
connect A 7; connect B 8; connect C 9; connect E 5
say 7 $'FOO\n'                                    # 451 before registration
say 7 $'PASS pw\n'; say 7 $'NICK bob\n'; say 7 $'USER bobu 0 * :Bob Smith\n'   # complete: welcome burst
say 7 $'FOO\n'                                    # registered: unknown -> 421
say 7 $'PASS pw\n'; say 7 $'USER x 0 * :x\n'     # 462 after registration
say 7 $'NICK bobby\n'                             # announced with the old prefix
{ lines "$(e451 FOO)"; welcome bob bobu; lines "$(e421 bob FOO)" ':ircserv 462 bob :You may not reregister' \
	':ircserv 462 bob :You may not reregister' ':bob!bobu@127.0.0.1 NICK bobby'; } > "$D/expA"
check "registration: 451 before, 001-004 + 422 once complete, then 421/462/NICK" "$D/expA" "$D/outA"
say 8 $'NICK ann\n'; say 8 $'USER ann 0 * :Ann\n'   # no PASS at all
lines ':ircserv 464 ann :Password required' 'ERROR :Password required' > "$D/expB"
check "registration without PASS: 464 Password required + ERROR" "$D/expB" "$D/outB"
say 9 $'CAP LS\n'; say 9 $'PASS pw\n'; say 9 $'NICK cat\n'; say 9 $'USER cat 0 * :C\n'   # held by CAP
cp "$D/outC" "$D/beforeEnd"
say 9 $'CAP END\n'
lines ':ircserv CAP * LS :' > "$D/expC0"
check "registration waits for CAP END" "$D/expC0" "$D/beforeEnd"
{ lines ':ircserv CAP * LS :'; welcome cat cat; } > "$D/expC"
check "CAP END completes the registration" "$D/expC" "$D/outC"
say 5 $'USER eve 0 * :E\n'; say 5 $'NICK eve\n'; printf 'PASS pw\n' >&5   # PASS too late: already closed, not waited for
lines ':ircserv 464 eve :Password required' 'ERROR :Password required' > "$D/expE"
check "PASS after NICK + USER: too late, 464 Password required" "$D/expE" "$D/outE"
exec 7>&- 8>&- 9>&- 5>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" "$PID_E" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out* "$D/beforeEnd"

# ---------- test 17 (step 18): PING and QUIT ----------
start_server
connect A 7; connect B 8; connect C 9 plain        # C: plain nc, one write = one piece
say 7 $'PING abc\n'; say 7 $'PING :hello world\n'; say 7 $'PING\n'   # allowed before registration
say 8 $'PASS pw\n'; say 8 $'NICK bob\n'; say 8 $'USER bob 0 * :B\n'; say 8 $'PING x\n'
lines ':ircserv PONG ircserv :abc' ':ircserv PONG ircserv :hello world' ':ircserv 409 * :No origin specified' > "$D/expA"
check "PING: PONG with the same token before registration, 409 without one" "$D/expA" "$D/outA"
{ welcome bob bob; lines ':ircserv PONG ircserv :x'; } > "$D/expB"
check "PING after registration: PONG" "$D/expB" "$D/outB"
before=$(socks)
say 9 $'QUIT :bye\r\nFOO\r\n'; wait_until socks_is $((before - 1))   # one piece: FOO read, ignored
after=$(socks)
lines 'ERROR :Closing Link: 127.0.0.1 (Quit: bye)' > "$D/expC"
check "QUIT: ERROR with the reason, lines after it ignored" "$D/expC" "$D/outC"
printf 'sockets: %s\n' "$((before - 1))" > "$D/expSock"; printf 'sockets: %s\n' "$after" > "$D/sock"
check "QUIT: the server closes the connection" "$D/expSock" "$D/sock"
say 7 $'QUIT\n'; wait_until socks_is $((before - 2))
lines ':ircserv PONG ircserv :abc' ':ircserv PONG ircserv :hello world' ':ircserv 409 * :No origin specified' \
	'ERROR :Closing Link: 127.0.0.1 (Client Quit)' > "$D/expA"
check "QUIT without a reason (and before registration): Client Quit" "$D/expA" "$D/outA"
{ welcome bob bob; lines ':ircserv PONG ircserv :x'; } > "$D/expB"
check "QUIT: the other clients receive nothing" "$D/expB" "$D/outB"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 18 (step 19): MODE for users ----------
start_server
connect A 7; connect B 8
say 7 $'MODE bob +i\n'                            # 451 before registration
say 7 $'PASS pw\n'; say 7 $'NICK bob\n'; say 7 $'USER bob 0 * :B\n'
say 8 $'PASS pw\n'; say 8 $'NICK ann\n'; say 8 $'USER ann 0 * :A\n'
say 7 $'MODE\n'                                   # 461
say 7 $'MODE bob\n'                               # 221: no modes
say 7 $'MODE bob +i\n'; say 7 $'MODE bob +i\n'    # echoed once: the second changes nothing
say 7 $'MODE bob\n'                               # 221 +i
say 7 $'mode BOB -i\n'                            # case-insensitive nick
say 7 $'MODE bob +x\n'                            # 501
say 7 $'MODE bob +ix\n'                           # i applied, x -> 501
say 7 $'MODE ann +i\n'; say 7 $'MODE ghost\n'; say 7 $'MODE #chan\n'   # 502, 401, 403
{ lines "$(e451 MODE)"; welcome bob bob; lines ':ircserv 461 bob MODE :Not enough parameters' \
	':ircserv 221 bob +' ':bob!bob@127.0.0.1 MODE bob :+i' ':ircserv 221 bob +i' \
	':bob!bob@127.0.0.1 MODE bob :-i' ':ircserv 501 bob :Unknown MODE flag' \
	':bob!bob@127.0.0.1 MODE bob :+i' ':ircserv 501 bob :Unknown MODE flag' \
	':ircserv 502 bob :Cant change mode for other users' ':ircserv 401 bob ghost :No such nick/channel' \
	':ircserv 403 bob #chan :No such channel'; } > "$D/expA"
check "MODE: 221 query, +i/-i echoed only on change, 501, 502, 401, 403" "$D/expA" "$D/outA"
welcome ann ann > "$D/expB"
check "MODE: another user's modes are untouched, nothing sent to them" "$D/expB" "$D/outB"
exec 7>&- 8>&-
kill "$SRV" "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 19 (steps 20-21): channels and JOIN ----------
reg() { say "$1" $'PASS pw\n'; say "$1" "NICK $2"$'\n'; say "$1" "USER $2 0 * :$2"$'\n'; }   # reg <fd> <nick>
joined() { lines ":$1!$1@127.0.0.1 JOIN $2" ":ircserv 353 $1 = $2 :$3" ":ircserv 366 $1 $2 :End of /NAMES list"; }
start_server
connect A 7; connect B 8; connect C 9
reg 7 bob; reg 8 ann; reg 9 cat
say 7 $'JOIN\n'; say 7 $'JOIN foo\n'               # 461, 476
say 7 $'JOIN #chat\n'                              # created: bob is operator
say 8 $'JOIN #CHAT\n'                              # same channel (case-insensitive), named as created
say 7 $'JOIN #chat\n'                              # already in: nothing
say 7 $'JOIN #a,,#b\n'                             # two channels, the empty entry gets 476
say 7 $'MODE #chat\n'; say 7 $'MODE #nochan\n'     # 324 (no modes yet), 403
say 7 $'WHO #chat\n'; say 7 $'WHO #nochan\n'; say 7 $'WHO\n'   # 352 per member + 315, 315, 461
{ welcome bob bob; lines ':ircserv 461 bob JOIN :Not enough parameters' ':ircserv 476 bob foo :Bad Channel Mask'
  joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat'; joined bob '#a' '@bob'
  lines ':ircserv 476 bob  :Bad Channel Mask'; joined bob '#b' '@bob'
  lines ':ircserv 324 bob #chat +' ':ircserv 403 bob #nochan :No such channel' \
	':ircserv 352 bob #chat bob 127.0.0.1 ircserv bob H@ :0 bob' ':ircserv 352 bob #chat ann 127.0.0.1 ircserv ann H :0 ann' \
	':ircserv 315 bob #chat :End of WHO list' ':ircserv 315 bob #nochan :End of WHO list' \
	':ircserv 461 bob WHO :Not enough parameters'; } > "$D/expA"
check "JOIN: 461, 476, creator is @, others' JOIN seen, lists; MODE #chan 324/403; WHO 352+315" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; } > "$D/expB"
check "JOIN: the joiner gets its own JOIN and NAMES (@ before ops)" "$D/expB" "$D/outB"
welcome cat cat > "$D/expC"
check "JOIN: a client in no channel receives nothing" "$D/expC" "$D/outC"
kill "$PID_A"; wait_until socks_is 3                # bob leaves: removed from #chat, #a and #b
connect D 7; reg 7 dee; say 7 $'JOIN #chat\n'       # dee reuses bob's fd: must not inherit anything
{ welcome dee dee; joined dee '#chat' 'dee ann'; } > "$D/expD"
check "JOIN after a member left: no ghost, its fd reused cleanly" "$D/expD" "$D/outD"
kill "$PID_B" "$PID_D"; wait_until socks_is 2       # #chat now empty: deleted
say 9 $'MODE #chat\n'                              # deleted: 403, not 324
say 9 $'JOIN #chat,#a\n'
{ welcome cat cat; lines ':ircserv 403 cat #chat :No such channel'; joined cat '#chat' '@cat'; joined cat '#a' '@cat'; } > "$D/expC"
check "JOIN: empty channels were deleted, the next joiner creates them (@)" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 20 (step 22): PART ----------
start_server
connect A 7; connect B 8; connect C 9
reg 7 bob; reg 8 ann; reg 9 cat
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'
say 9 $'PART\n'; say 9 $'PART #nochan\n'; say 9 $'PART #chat\n'   # 461, 403, 442 (not a member)
say 7 $'PART #chat :bye\n'                         # both members told, the parter too
say 7 $'JOIN #chat\n'                              # back in, but no longer operator
say 8 $'PART #chat\n'; say 7 $'PART #chat\n'       # no reason; then empty: deleted
say 7 $'MODE #chat\n'                              # 403
say 7 $'JOIN #a,#b\n'; say 7 $'PART #a,#b\n'       # two PARTs; both deleted
say 7 $'JOIN ,\n'                                  # two empty entries: two 476, nothing joined
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 PART #chat :bye'
  joined bob '#chat' 'bob ann'; lines ':ann!ann@127.0.0.1 PART #chat' ':bob!bob@127.0.0.1 PART #chat' \
	':ircserv 403 bob #chat :No such channel'; joined bob '#a' '@bob'; joined bob '#b' '@bob'
  lines ':bob!bob@127.0.0.1 PART #a' ':bob!bob@127.0.0.1 PART #b' ':ircserv 476 bob  :Bad Channel Mask' ':ircserv 476 bob  :Bad Channel Mask'; } > "$D/expA"
check "PART: own PART with/without reason, op status cleared, empty channel deleted, lists" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ':bob!bob@127.0.0.1 PART #chat :bye' ':bob!bob@127.0.0.1 JOIN #chat'
  lines ':ann!ann@127.0.0.1 PART #chat'; } > "$D/expB"
check "PART: the other members are told, with the reason" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 461 cat PART :Not enough parameters' ':ircserv 403 cat #nochan :No such channel' \
	":ircserv 442 cat #chat :You're not on that channel"; } > "$D/expC"
check "PART: 461, 403, 442; a client in no channel receives no PART" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 21 (step 23): PRIVMSG and NOTICE ----------
start_server
connect A 7; connect B 8; connect C 9; connect D 10
reg 7 bob; reg 8 ann; reg 9 cat
say 10 $'NICK zed\n'                              # not registered: invisible
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'
say 9 $'PRIVMSG\n'; say 9 $'PRIVMSG bob\n'; say 9 $'PRIVMSG bob :\n'   # 411, 412, 412
say 9 $'PRIVMSG nobody :x\n'; say 9 $'PRIVMSG #nochan :x\n'          # 401, 401
say 9 $'PRIVMSG #chat :x\n'                                          # 404: not a member
say 9 $'PRIVMSG zed :x\n'                                            # 401: unregistered
say 9 $'NOTICE\n'; say 9 $'NOTICE bob\n'; say 9 $'NOTICE nobody :x\n'; say 9 $'NOTICE #chat :x\n'   # silent
say 7 $'PRIVMSG #chat :hi there\n'               # ann only, not echoed to bob, not to cat
say 7 $'PRIVMSG ANN :psst\n'                      # nickname case-insensitive
say 7 $'PRIVMSG ann,#chat :two\n'                 # both targets
say 7 $'NOTICE ann :note\n'
say 7 "PRIVMSG ann :$(rep Y 600)"$'\n'            # 510 in, longer with the prefix: cut to 510 out
long=":bob!bob@127.0.0.1 PRIVMSG ann :$(rep Y 600)"
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat'; } > "$D/expA"
check "PRIVMSG: a channel message is not echoed to its sender" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ':bob!bob@127.0.0.1 PRIVMSG #chat :hi there' \
	':bob!bob@127.0.0.1 PRIVMSG ann :psst' ':bob!bob@127.0.0.1 PRIVMSG ann :two' ':bob!bob@127.0.0.1 PRIVMSG #chat :two' \
	':bob!bob@127.0.0.1 NOTICE ann :note' "${long:0:510}"; } > "$D/expB"
check "PRIVMSG/NOTICE: channel to the other members, nick to that client, lists, 512-byte cap" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 411 cat :No recipient given (PRIVMSG)' ':ircserv 412 cat :No text to send' \
	':ircserv 412 cat :No text to send' ':ircserv 401 cat nobody :No such nick/channel' \
	':ircserv 401 cat #nochan :No such nick/channel' ':ircserv 404 cat #chat :Cannot send to channel' \
	':ircserv 401 cat zed :No such nick/channel'; } > "$D/expC"
check "PRIVMSG: 411, 412, 401, 404, unregistered = 401; NOTICE: never a reply" "$D/expC" "$D/outC"
: > "$D/expD"
check "PRIVMSG: an unregistered client receives nothing" "$D/expD" "$D/outD"
exec 7>&- 8>&- 9>&- 10>&-
kill "$PID_A" "$PID_B" "$PID_C" "$PID_D" 2>/dev/null; wait_until socks_is 1
# a message to a closing client is not queued (the appendToOutbuf guard)
timeout 40 python3 -I tests/raw_client.py "$PORT" quit-race > "$D/race"
echo 'leaked 0/5, ERROR 5/5' > "$D/expRace"
check "PRIVMSG to a client that just sent QUIT: dropped, never after its ERROR" "$D/expRace" "$D/race"
kill "$SRV" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 22 (step 24): QUIT reaches the channel peers ----------
start_server
connect A 7; connect B 8; connect C 9; connect D 10; connect E 11
reg 7 bob; reg 8 ann; reg 9 cat; reg 10 dee
say 11 $'NICK zed\n'                              # never registered
say 7 $'JOIN #chat,#b\n'; say 8 $'JOIN #chat,#b\n'; say 9 $'JOIN #chat\n'
say 7 $'QUIT :bye\n'                              # ann shares 2 channels: told once; dee: not at all
say 8 $'WHO #chat\n'                              # bob already out of the channel
say 11 $'QUIT\n'                                  # unregistered: nobody told
say 9 $'QUIT\n'                                   # no reason
say 10 $'JOIN #chat\n'
{ welcome dee dee; joined dee '#chat' 'ann dee'; } > "$D/expD"
check "QUIT: a client sharing no channel is not told" "$D/expD" "$D/outD"
kill "$PID_D"                                      # connection lost, no QUIT sent
{ welcome bob bob; joined bob '#chat' '@bob'; joined bob '#b' '@bob'
  lines ':ann!ann@127.0.0.1 JOIN #chat' ':ann!ann@127.0.0.1 JOIN #b' ':cat!cat@127.0.0.1 JOIN #chat' \
	'ERROR :Closing Link: 127.0.0.1 (Quit: bye)'; } > "$D/expA"
check "QUIT: the quitter gets only its ERROR, not its own QUIT" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; joined ann '#b' '@bob ann'
  lines ':cat!cat@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 QUIT :Quit: bye' \
	':ircserv 352 ann #chat ann 127.0.0.1 ircserv ann H :0 ann' ':ircserv 352 ann #chat cat 127.0.0.1 ircserv cat H :0 cat' \
	':ircserv 315 ann #chat :End of WHO list' ':cat!cat@127.0.0.1 QUIT :Client Quit' ':dee!dee@127.0.0.1 JOIN #chat' \
	':dee!dee@127.0.0.1 QUIT :Connection closed'; } > "$D/expB"
check "QUIT: once per peer, removed at once, no reason = Client Quit, lost link = Connection closed" "$D/expB" "$D/outB"
{ welcome cat cat; joined cat '#chat' '@bob ann cat'
  lines ':bob!bob@127.0.0.1 QUIT :Quit: bye' 'ERROR :Closing Link: 127.0.0.1 (Client Quit)'; } > "$D/expC"
check "QUIT: every peer is told" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&- 10>&- 11>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" "$PID_E" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 23 (step 25b): NAMES ----------
start_server
connect A 7; connect B 8; connect C 9
reg 7 bob; reg 8 ann; reg 9 cat
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'
say 8 $'NAMES #chat\n'                            # member
say 9 $'NAMES #CHAT\n'                            # not a member (public), stored name
say 9 $'NAMES #nochan\n'                          # just 366
say 9 $'NAMES #chat,#nochan\n'
say 9 $'NAMES\n'                                  # just 366 *
{ welcome ann ann; joined ann '#chat' '@bob ann'
  lines ':ircserv 353 ann = #chat :@bob ann' ':ircserv 366 ann #chat :End of /NAMES list'; } > "$D/expB"
check "NAMES: 353 (@ before ops) + 366" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 353 cat = #chat :@bob ann' ':ircserv 366 cat #chat :End of /NAMES list' \
	':ircserv 366 cat #nochan :End of /NAMES list' \
	':ircserv 353 cat = #chat :@bob ann' ':ircserv 366 cat #chat :End of /NAMES list' ':ircserv 366 cat #nochan :End of /NAMES list' \
	':ircserv 366 cat * :End of /NAMES list'; } > "$D/expC"
check "NAMES: public to non-members, stored name, unknown = just 366, lists, no param = 366 *" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 24 (step 26): TOPIC ----------
start_server
connect A 7; connect B 8; connect C 9
reg 7 bob; reg 8 ann; reg 9 cat
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'
say 7 $'TOPIC\n'; say 7 $'TOPIC #nochan\n'        # 461, 403
say 8 $'TOPIC #chat\n'                            # 331: none yet
say 7 $'TOPIC #chat :hello world\n'               # set: every member told, the setter too
say 9 $'TOPIC #chat\n'                            # not a member: may view (332)
say 9 $'TOPIC #chat :x\n'                         # but not set: 442
say 9 $'TOPIC #CHAT\n'                            # unchanged, under the stored name
say 9 $'JOIN #chat\n'                             # 332 between JOIN and the names
say 7 $'TOPIC #chat :\n'                          # empty text: cleared
say 8 $'TOPIC #chat\n'                            # 331 again
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' \
	':ircserv 461 bob TOPIC :Not enough parameters' ':ircserv 403 bob #nochan :No such channel' \
	':bob!bob@127.0.0.1 TOPIC #chat :hello world' ':cat!cat@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 TOPIC #chat :'; } > "$D/expA"
check "TOPIC: 461, 403; the setter gets its own TOPIC; an empty text clears it" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ':ircserv 331 ann #chat :No topic is set' \
	':bob!bob@127.0.0.1 TOPIC #chat :hello world' ':cat!cat@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 TOPIC #chat :' \
	':ircserv 331 ann #chat :No topic is set'; } > "$D/expB"
check "TOPIC: 331 when none, members told of changes, 331 after clearing" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 332 cat #chat :hello world' ":ircserv 442 cat #chat :You're not on that channel" \
	':ircserv 332 cat #chat :hello world' ':cat!cat@127.0.0.1 JOIN #chat' ':ircserv 332 cat #chat :hello world' \
	':ircserv 353 cat = #chat :@bob ann cat' ':ircserv 366 cat #chat :End of /NAMES list' ':bob!bob@127.0.0.1 TOPIC #chat :'; } > "$D/expC"
check "TOPIC: a non-member may view (332) but not set (442); JOIN shows the topic" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 25 (step 27): INVITE ----------
start_server
connect A 7; connect B 8; connect C 9; connect D 10
reg 7 bob; reg 8 ann; reg 9 cat
say 10 $'NICK zed\n'                              # never registered
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'
say 7 $'INVITE\n'; say 7 $'INVITE cat\n'          # 461, 461
say 7 $'INVITE nobody #chat\n'; say 7 $'INVITE zed #chat\n'   # 401, 401 (unregistered)
say 7 $'INVITE cat #nochan\n'                     # 403
say 9 $'INVITE ann #chat\n'                       # 442: cat is not in #chat
say 7 $'INVITE ann #chat\n'                       # 443: ann already in
say 7 $'INVITE CAT #CHAT\n'                       # 341 + INVITE to cat only, stored names
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' \
	':ircserv 461 bob INVITE :Not enough parameters' ':ircserv 461 bob INVITE :Not enough parameters' \
	':ircserv 401 bob nobody :No such nick/channel' ':ircserv 401 bob zed :No such nick/channel' \
	':ircserv 403 bob #nochan :No such channel' ':ircserv 443 bob ann #chat :is already on channel' \
	':ircserv 341 bob cat #chat'; } > "$D/expA"
check "INVITE: 461, 401 (unregistered too), 403, 443; 341 to the inviter, stored names" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; } > "$D/expB"
check "INVITE: the channel's members are not told" "$D/expB" "$D/outB"
{ welcome cat cat; lines ":ircserv 442 cat #chat :You're not on that channel" ':bob!bob@127.0.0.1 INVITE cat #chat'; } > "$D/expC"
check "INVITE: 442 for a non-member; the target gets the INVITE" "$D/expC" "$D/outC"
: > "$D/expD"
check "INVITE: an unregistered client receives nothing" "$D/expD" "$D/outD"
exec 7>&- 8>&- 9>&- 10>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" "$PID_D" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 26 (step 28): KICK ----------
start_server
connect A 7; connect B 8; connect C 9; connect D 10
reg 7 bob; reg 8 ann; reg 9 cat; reg 10 dee
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'; say 10 $'JOIN #chat\n'   # bob is the operator
say 7 $'KICK\n'; say 7 $'KICK #chat\n'; say 7 $'KICK #nochan ann\n'   # 461, 461, 403
say 9 $'KICK #chat ann\n'                         # 442: cat is not in #chat
say 8 $'KICK #chat bob\n'                         # 482: ann is not an operator
say 7 $'KICK #chat nobody\n'; say 7 $'KICK #chat cat\n'   # 441, 441
say 7 $'KICK #CHAT ANN :bye\n'                    # every member told, ann too; stored names
say 7 $'PRIVMSG #chat :x\n'                       # ann is out: dee only
say 7 $'KICK #chat dee\n'                         # default reason: the kicker's nick
say 8 $'JOIN #chat\n'                             # back, not an operator
say 7 $'KICK #chat bob\n'                         # the operator kicks himself
say 7 $'JOIN #chat\n'                             # back without @ (op status cleared)
say 7 $'KICK #chat ann\n'                         # 482: no longer an operator
say 7 $'JOIN #solo\n'; say 7 $'KICK #solo bob\n'   # last member out: #solo deleted
say 7 $'MODE #solo\n'                             # 403
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' ':dee!dee@127.0.0.1 JOIN #chat' \
	':ircserv 461 bob KICK :Not enough parameters' ':ircserv 461 bob KICK :Not enough parameters' \
	':ircserv 403 bob #nochan :No such channel' ":ircserv 441 bob nobody #chat :They aren't on that channel" \
	":ircserv 441 bob cat #chat :They aren't on that channel" ':bob!bob@127.0.0.1 KICK #chat ann :bye' \
	':bob!bob@127.0.0.1 KICK #chat dee :bob' ':ann!ann@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 KICK #chat bob :bob'
  joined bob '#chat' 'bob ann'; lines ":ircserv 482 bob #chat :You're not channel operator"; joined bob '#solo' '@bob'
  lines ':bob!bob@127.0.0.1 KICK #solo bob :bob' ':ircserv 403 bob #solo :No such channel'; } > "$D/expA"
check "KICK: 461, 403, 441; reason (default: kicker); a kicked operator loses @; last member out: deleted" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ':dee!dee@127.0.0.1 JOIN #chat' \
	":ircserv 482 ann #chat :You're not channel operator" ':bob!bob@127.0.0.1 KICK #chat ann :bye'
  joined ann '#chat' '@bob ann'; lines ':bob!bob@127.0.0.1 KICK #chat bob :bob' ':bob!bob@127.0.0.1 JOIN #chat'; } > "$D/expB"
check "KICK: 482 for a non-operator; the kicked member is told, then out of the channel" "$D/expB" "$D/outB"
{ welcome cat cat; lines ":ircserv 442 cat #chat :You're not on that channel"; } > "$D/expC"
check "KICK: 442 for a non-member" "$D/expC" "$D/outC"
{ welcome dee dee; joined dee '#chat' '@bob ann dee'; lines ':bob!bob@127.0.0.1 KICK #chat ann :bye' \
	':bob!bob@127.0.0.1 PRIVMSG #chat :x' ':bob!bob@127.0.0.1 KICK #chat dee :bob'; } > "$D/expD"
check "KICK: the other members are told; messages no longer reach the kicked one" "$D/expD" "$D/outD"
exec 7>&- 8>&- 9>&- 10>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" "$PID_D" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 27 (steps 29-30): channel MODE ----------
start_server
connect A 7; connect B 8; connect C 9
reg 7 bob; reg 8 ann; reg 9 cat
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'      # bob is the operator
say 8 $'MODE #chat +t\n'                          # 482: ann is not an operator
say 7 $'MODE #chat +it\n'                         # every member told, the setter too
say 7 $'MODE #chat +i\n'                          # no change: nothing sent
say 7 $'MODE #chat +k secret\n'; say 7 $'MODE #chat +l 5\n'
say 7 $'MODE #chat\n'                             # 324 with the key (member)
say 9 $'MODE #chat\n'                             # 324 without the key (not a member)
say 7 $'MODE #chat +l abc\n'; say 7 $'MODE #chat +l 0\n'   # 696, 696: nothing changed
say 7 $'MODE #chat +k\n'; say 7 $'MODE #chat +o\n'          # 461, 461
say 7 $'MODE #chat +o ANN\n'                      # ann becomes an operator (stored nick)
say 8 $'NAMES #chat\n'                            # @ann
say 7 $'MODE #chat +o nobody\n'; say 7 $'MODE #chat +o cat\n'   # 401, 441
say 8 $'MODE #chat -o+x bob\n'                    # 472 for x, then -o bob applied
say 7 $'TOPIC #chat :x\n'                         # +t and bob no longer an operator: 482
say 8 $'TOPIC #chat :ok\n'                        # ann (operator) may
say 7 $'MODE #chat b\n'                           # 368: empty ban list, anyone
say 8 $'MODE #chat -itkl\n'                       # all cleared
say 8 $'MODE #chat +ik-i key2\n'                  # signs regrouped, parameters in order
say 8 $'MODE #chat\n'
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 MODE #chat +it' \
	':bob!bob@127.0.0.1 MODE #chat +k secret' ':bob!bob@127.0.0.1 MODE #chat +l 5' ':ircserv 324 bob #chat +itkl secret 5' \
	':ircserv 696 bob #chat l abc :Invalid limit' ':ircserv 696 bob #chat l 0 :Invalid limit' \
	':ircserv 461 bob MODE :Not enough parameters' ':ircserv 461 bob MODE :Not enough parameters' \
	':bob!bob@127.0.0.1 MODE #chat +o ann' ':ircserv 401 bob nobody :No such nick/channel' \
	":ircserv 441 bob cat #chat :They aren't on that channel" ':ann!ann@127.0.0.1 MODE #chat -o bob' \
	":ircserv 482 bob #chat :You're not channel operator" ':ann!ann@127.0.0.1 TOPIC #chat :ok' \
	':ircserv 368 bob #chat :End of channel ban list' ':ann!ann@127.0.0.1 MODE #chat -itkl' \
	':ann!ann@127.0.0.1 MODE #chat +ik-i key2'; } > "$D/expA"
check "MODE #chan: changes echoed once, only real ones; 324 with key; 696, 461, 401, 441; +t blocks TOPIC; 368" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ":ircserv 482 ann #chat :You're not channel operator" \
	':bob!bob@127.0.0.1 MODE #chat +it' ':bob!bob@127.0.0.1 MODE #chat +k secret' ':bob!bob@127.0.0.1 MODE #chat +l 5' \
	':bob!bob@127.0.0.1 MODE #chat +o ann' ':ircserv 353 ann = #chat :@bob @ann' ':ircserv 366 ann #chat :End of /NAMES list' \
	':ircserv 472 ann x :is unknown mode char to me' ':ann!ann@127.0.0.1 MODE #chat -o bob' ':ann!ann@127.0.0.1 TOPIC #chat :ok' \
	':ann!ann@127.0.0.1 MODE #chat -itkl' ':ann!ann@127.0.0.1 MODE #chat +ik-i key2' ':ircserv 324 ann #chat +k key2'; } > "$D/expB"
check "MODE #chan: 482 for a non-operator; +o gives @, -o takes it; 472 for unknown letters" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 324 cat #chat +itkl 5'; } > "$D/expC"
check "MODE #chan: a non-member sees the modes without the key" "$D/expC" "$D/outC"
exec 7>&- 8>&- 9>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 28 (step 30b): JOIN obeys +i, +k, +l; the invite list ----------
start_server
connect A 7; connect B 8; connect C 9; connect D 10; connect E 11
reg 7 bob; reg 8 ann; reg 9 cat; reg 10 dee; reg 11 eve
say 7 $'JOIN #chat\n'; say 8 $'JOIN #chat\n'      # bob is the operator
say 7 $'MODE #chat +k secret\n'
say 9 $'JOIN #chat\n'; say 9 $'JOIN #chat wrong\n'   # 475, 475
say 9 $'JOIN #chat secret\n'                      # in
say 7 $'MODE #chat +k new2\n'                     # members already inside stay
say 10 $'JOIN #chat secret\n'                     # 475: the old key
say 10 $'JOIN #other,#chat none,new2\n'           # keys pair by position: new2 goes to #chat
say 7 $'MODE #chat +i\n'
say 11 $'JOIN #chat new2\n'                       # 473: not invited
say 8 $'INVITE eve #chat\n'                       # 482: +i, ann is not an operator
say 7 $'INVITE eve #chat\n'
say 11 $'JOIN #chat new2\n'                       # in (the key is still needed)
say 11 $'PART #chat\n'; say 11 $'JOIN #chat new2\n'   # 473: the invite was used up
say 7 $'INVITE eve #chat\n'                       # invited again, then she leaves
{ welcome eve eve; lines ':ircserv 473 eve #chat :Cannot join channel (+i)' ':bob!bob@127.0.0.1 INVITE eve #chat'
  joined eve '#chat' '@bob ann cat dee eve'; lines ':eve!eve@127.0.0.1 PART #chat' \
	':ircserv 473 eve #chat :Cannot join channel (+i)' ':bob!bob@127.0.0.1 INVITE eve #chat'; } > "$D/expE"
check "JOIN +i: 473 until invited, the invite used up by the JOIN" "$D/expE" "$D/outE"
n=$(socks); exec 11>&-; kill "$PID_E"; wait_until socks_is $((n - 1))
connect F 11; reg 11 fox                           # gets eve's fd back
say 11 $'JOIN #chat new2\n'                       # 473: eve's invite not inherited
say 7 $'MODE #chat -i\n'; say 7 $'MODE #chat +l 2\n'   # 4 members inside: nobody removed
say 11 $'JOIN #chat new2\n'                       # 471
say 9 $'PART #chat\n'; say 10 $'PART #chat\n'     # 2 left: still full
say 11 $'JOIN #chat new2\n'                       # 471
say 8 $'PART #chat\n'                             # 1 left
say 11 $'JOIN #chat new2\n'                       # in
{ welcome fox fox; lines ':ircserv 473 fox #chat :Cannot join channel (+i)' ':ircserv 471 fox #chat :Cannot join channel (+l)' \
	':ircserv 471 fox #chat :Cannot join channel (+l)'; joined fox '#chat' '@bob fox'; } > "$D/expF"
check "JOIN: no inherited invite; +l: 471 while members >= limit, then in" "$D/expF" "$D/outF"
{ welcome bob bob; joined bob '#chat' '@bob'; lines ':ann!ann@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 MODE #chat +k secret' \
	':cat!cat@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 MODE #chat +k new2' ':dee!dee@127.0.0.1 JOIN #chat' \
	':bob!bob@127.0.0.1 MODE #chat +i' ':ircserv 341 bob eve #chat' ':eve!eve@127.0.0.1 JOIN #chat' ':eve!eve@127.0.0.1 PART #chat' \
	':ircserv 341 bob eve #chat' ':bob!bob@127.0.0.1 MODE #chat -i' ':bob!bob@127.0.0.1 MODE #chat +l 2' \
	':cat!cat@127.0.0.1 PART #chat' ':dee!dee@127.0.0.1 PART #chat' ':ann!ann@127.0.0.1 PART #chat' ':fox!fox@127.0.0.1 JOIN #chat'; } > "$D/expA"
check "JOIN checks: members see only the real joins; the limit removes nobody" "$D/expA" "$D/outA"
{ welcome ann ann; joined ann '#chat' '@bob ann'; lines ':bob!bob@127.0.0.1 MODE #chat +k secret' ':cat!cat@127.0.0.1 JOIN #chat' \
	':bob!bob@127.0.0.1 MODE #chat +k new2' ':dee!dee@127.0.0.1 JOIN #chat' ':bob!bob@127.0.0.1 MODE #chat +i' \
	":ircserv 482 ann #chat :You're not channel operator" ':eve!eve@127.0.0.1 JOIN #chat' ':eve!eve@127.0.0.1 PART #chat' \
	':bob!bob@127.0.0.1 MODE #chat -i' ':bob!bob@127.0.0.1 MODE #chat +l 2' ':cat!cat@127.0.0.1 PART #chat' \
	':dee!dee@127.0.0.1 PART #chat' ':ann!ann@127.0.0.1 PART #chat'; } > "$D/expB"
check "INVITE on +i: 482 for a non-operator; a key change keeps members inside" "$D/expB" "$D/outB"
{ welcome cat cat; lines ':ircserv 475 cat #chat :Cannot join channel (+k)' ':ircserv 475 cat #chat :Cannot join channel (+k)'
  joined cat '#chat' '@bob ann cat'; lines ':bob!bob@127.0.0.1 MODE #chat +k new2' ':dee!dee@127.0.0.1 JOIN #chat' \
	':bob!bob@127.0.0.1 MODE #chat +i' ':eve!eve@127.0.0.1 JOIN #chat' ':eve!eve@127.0.0.1 PART #chat' \
	':bob!bob@127.0.0.1 MODE #chat -i' ':bob!bob@127.0.0.1 MODE #chat +l 2' ':cat!cat@127.0.0.1 PART #chat'; } > "$D/expC"
check "JOIN +k: 475 without or with a wrong key, in with the right one" "$D/expC" "$D/outC"
{ welcome dee dee; lines ':ircserv 475 dee #chat :Cannot join channel (+k)'; joined dee '#other' '@dee'
  joined dee '#chat' '@bob ann cat dee'; lines ':bob!bob@127.0.0.1 MODE #chat +i' ':eve!eve@127.0.0.1 JOIN #chat' \
	':eve!eve@127.0.0.1 PART #chat' ':bob!bob@127.0.0.1 MODE #chat -i' ':bob!bob@127.0.0.1 MODE #chat +l 2' \
	':cat!cat@127.0.0.1 PART #chat' ':dee!dee@127.0.0.1 PART #chat'; } > "$D/expD"
check "JOIN +k: the old key refused after a change; keys pair with channels in order" "$D/expD" "$D/outD"
exec 7>&- 8>&- 9>&- 10>&- 11>&-
kill "$SRV" "$PID_A" "$PID_B" "$PID_C" "$PID_D" "$PID_F" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 29 (step 31): the evaluation sheet's "Networking specials", under valgrind ----------
wait_for() { local i; for i in $(seq 1 "$1"); do "${@:2}" && return 0; sleep 0.1; done; return 1; }   # wait_for <tenths> <cmd...>
valgrind --leak-check=full --log-file="$D/vg.log" $BIN "$PORT" pw > "$D/server.log" 2>&1 &
SRV=$!; PIDS+=("$SRV"); wait_long grep -q '^Listening' "$D/server.log"
connect A 7; connect B 8; connect C 9; connect D 10
reg 7 ann; reg 8 bob; reg 9 cat; reg 10 dee
say 7 $'JOIN #c\n'; say 8 $'JOIN #c\n'; say 9 $'JOIN #c\n'    # dee stays outside #c

# 1. partial command (nc): ann's line in 3 pieces, bob's complete line lands in between
say 7 'PRIV'; say 8 $'PRIVMSG #c :from bob\n'; say 7 'MSG #c :he'; say 7 $'llo\n'

# 2. Ctrl-Z: cat suspended, ann floods #c; dee is still answered; after the resume cat gets everything
N=2000
kill -STOP "$PID_C"
seq -f "PRIVMSG #c :flood %g" 1 "$N" >&7
say 10 $'PING alive\n'
{ welcome dee dee; lines ':ircserv PONG ircserv :alive'; } > "$D/expD"
wait_for 100 cmp -s "$D/expD" "$D/outD"
check "flood with a suspended client: the server does not hang, others answered" "$D/expD" "$D/outD"
kill -CONT "$PID_C"
flooded() { [ "$(grep -c ' PRIVMSG #c :flood ' "$D/outC")" -ge "$N" ]; }
wait_for 300 flooded
{ welcome cat cat; joined cat '#c' '@ann bob cat'
  lines ':bob!bob@127.0.0.1 PRIVMSG #c :from bob' ':ann!ann@127.0.0.1 PRIVMSG #c :hello'
  seq -f ":ann!ann@127.0.0.1 PRIVMSG #c :flood %g" 1 "$N" | sed 's/$/\r/'; } > "$D/expC"
check "partial command rebuilt; resumed client gets every flood line, in order" "$D/expC" "$D/outC"

# 3. bob killed (SIGKILL) with half a command sent: the others see a QUIT, never the half line
say 8 'PRIVMSG #c :half a comm'
n=$(socks); disown "$PID_B"; kill -9 "$PID_B"; wait_for 100 socks_is $((n - 1))
say 7 $'PRIVMSG #c :still here\n'
lines ':bob!bob@127.0.0.1 QUIT :Connection closed' ':ann!ann@127.0.0.1 PRIVMSG #c :still here' > "$D/expK"
tail -n 2 "$D/outC" > "$D/k"
check "client killed mid-command: QUIT to the others, half line dropped, channel still works" "$D/expK" "$D/k"

# 4. a new client after the kill
connect E 11; reg 11 eve
welcome eve eve > "$D/expE"
check "after the kill, a new client registers normally" "$D/expE" "$D/outE"

kill -INT "$SRV"; wait "$SRV" 2>/dev/null
printf 'ERROR SUMMARY: 0 errors\ndefinitely lost: 0\n' > "$D/expVg"
{ grep -o 'ERROR SUMMARY: [0-9]* errors' "$D/vg.log"
  grep -q 'definitely lost' "$D/vg.log" && grep -o 'definitely lost: [0-9,]*' "$D/vg.log" | head -1 || echo 'definitely lost: 0'; } > "$D/vg"
check "networking specials under valgrind: no invalid access, no leak" "$D/expVg" "$D/vg"
exec 7>&- 8>&- 9>&- 10>&- 11>&-
kill "$PID_A" "$PID_C" "$PID_D" "$PID_E" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 11 (steps 13-14): irssi, the reference client, run headless in tmux ----------
# irssi's "JOIN :" (sent before registration) gets 451, which irssi does not display;
# its "MODE bob +i" after registration is accepted (step 19)
# run_irssi <password> <server log pattern to wait for> [quit reason] [channel]: screen in
# $D/screen (and $D/screenJoin after /join), lines sent in $D/lines
run_irssi()
{
	start_server
	rm -rf "$D/irssi"; mkdir "$D/irssi"            # fixed identity: no dependency on the local user
	printf 'settings = { core = { nick = "bob"; user_name = "tester"; real_name = "Tester"; }; };\n' > "$D/irssi/config"
	tmux -L "$TMUX_SOCK" new-session -d -x 200 -y 50 "irssi --home=$D/irssi -c 127.0.0.1 -p $PORT -w $1"
	for i in $(seq 1 50); do grep -q "$2" "$D/server.log" && break; sleep 0.1; done
	sleep 0.5
	tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screen"
	if [ -n "$4" ]; then                           # /join <channel>: its window opens, captured too
		tmux -L "$TMUX_SOCK" send-keys "/join $4" Enter
		for i in $(seq 1 150); do grep -q "LINE .*\"WHO $4\"" "$D/server.log" && break; sleep 0.1; done
		sleep 0.5                                  # irssi follows JOIN with MODE and WHO (2.2 s apart)
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenJoin"
		tmux -L "$TMUX_SOCK" send-keys M-1; sleep 0.3   # back to the status window: errors land there
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenAfter"
		connect A 7; reg 7 ann                         # an nc user to chat with
		tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3
		tmux -L "$TMUX_SOCK" send-keys "/invite ann" Enter   # before ann is in #chat (else 443)
		wait_until grep -q 'INVITE ann #chat' "$D/outA"
		say 7 $'JOIN #side\n'; say 7 $'INVITE bob #side\n'; sleep 0.5
		tmux -L "$TMUX_SOCK" send-keys M-1; sleep 0.3   # irssi shows 341 and invitations there
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenInvite"
		tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3
		say 7 $'JOIN #chat\n'
		tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3
		tmux -L "$TMUX_SOCK" send-keys "/quote NAMES #chat" Enter   # /names alone uses irssi's cached list
		wait_until grep -q 'LINE .*"NAMES #chat"' "$D/server.log"; sleep 0.3
		tmux -L "$TMUX_SOCK" send-keys "hello" Enter
		wait_until grep -q 'PRIVMSG #chat :hello' "$D/outA"
		say 7 $'PRIVMSG #chat :hi bob\n'; say 7 $'PRIVMSG bob :psst\n'; sleep 0.5
		tmux -L "$TMUX_SOCK" send-keys "/topic hello" Enter
		wait_until grep -q 'TOPIC #chat :hello' "$D/outA"; sleep 0.3
		tmux -L "$TMUX_SOCK" send-keys "/kick ann bye" Enter
		wait_long grep -q 'KICK #chat ann :bye' "$D/outA"   # irssi spaces commands ~2.2 s apart
		say 7 $'JOIN #chat\n'; sleep 0.3               # back: the peer QUIT check below needs her
		tmux -L "$TMUX_SOCK" send-keys "/mode #chat +tko secret ann" Enter
		wait_long grep -q 'MODE #chat +tko secret ann' "$D/outA"; sleep 0.3
		say 7 $'JOIN #locked\n'; say 7 $'MODE #locked +k pw\n'; say 7 $'JOIN #vip\n'; say 7 $'MODE #vip +i\n'
		tmux -L "$TMUX_SOCK" send-keys "/join #locked wrong" Enter
		wait_long grep -q 'LINE .*"JOIN #locked wrong"' "$D/server.log"
		tmux -L "$TMUX_SOCK" send-keys "/join #vip" Enter
		vip2() { [ "$(grep -c 'LINE .*"JOIN #vip"' "$D/server.log")" -ge 2 ]; }   # ann's, then bob's
		wait_long vip2; sleep 0.5
		tmux -L "$TMUX_SOCK" send-keys M-1; sleep 0.3   # refusals are shown in the status window
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenRefuse"
		tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenChat"
		tmux -L "$TMUX_SOCK" send-keys M-3; sleep 0.3   # the private message opened a query window
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenQuery"
		tmux -L "$TMUX_SOCK" send-keys "/window close" Enter; sleep 0.3   # else it becomes window 2 after /part
		tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3
		say 7 $'QUIT :bye\n'; sleep 0.5               # ann leaves: shown in the channel window
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenPeerQuit"
		tmux -L "$TMUX_SOCK" send-keys M-1; sleep 0.3
		cp "$D/outA" "$D/annOut"; exec 7>&-; kill "$PID_A" 2>/dev/null
		tmux -L "$TMUX_SOCK" send-keys "/part $4" Enter   # from the status window
		for i in $(seq 1 50); do grep -q "LINE .*\"PART $4" "$D/server.log" && break; sleep 0.1; done
		sleep 0.3; tmux -L "$TMUX_SOCK" send-keys M-2; sleep 0.3   # window 2 (#chat) should be gone
		tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screenPart"
	fi
	if [ -n "$3" ]; then                           # then /quit <reason>: irssi exits, the server closes
		tmux -L "$TMUX_SOCK" send-keys "/quit $3" Enter
		wait_until socks_is 1
		printf 'sockets: %s\n' "$(socks)" > "$D/quitSock"
	fi
	tmux -L "$TMUX_SOCK" kill-server 2>/dev/null
	kill "$SRV" 2>/dev/null; wait 2>/dev/null
	sed -n 's/^LINE \[[0-9]*\] "\(.*\)"$/\1/p' "$D/server.log" | grep -E '^(CAP|PASS|NICK|USER|QUIT|JOIN #|PART #|NAMES #|TOPIC #|INVITE |KICK #|MODE #chat \+)' > "$D/lines"
}
if command -v irssi > /dev/null && command -v tmux > /dev/null; then
	run_irssi pw '^LINE .*"USER ' bye '#chat'
	# without a CAP reply irssi waits forever and never sends CAP END/PASS/NICK/USER
	printf '%s\n' 'CAP LS 302' 'CAP END' 'PASS pw' 'NICK bob' 'USER tester tester 127.0.0.1 :Tester' 'JOIN #chat' \
		'PASS pw' 'NICK ann' 'USER ann 0 * :ann' 'INVITE ann #chat' 'JOIN #side' 'INVITE bob #side' 'JOIN #chat' 'NAMES #chat' 'TOPIC #chat :hello' 'KICK #chat ann :bye' 'JOIN #chat' 'MODE #chat +tko secret ann' \
		'JOIN #locked' 'JOIN #vip' 'JOIN #locked wrong' 'JOIN #vip' 'QUIT :bye' 'PART #chat' 'QUIT :bye' > "$D/expS"   # ann: the nc user
	check "irssi: empty CAP LS accepted, negotiation ended, PASS + registration sent, /quit" "$D/expS" "$D/lines"
	printf 'sockets: 1\n' > "$D/expQ"
	check "irssi /quit: the server closes the connection" "$D/expQ" "$D/quitSock"
	errs='Unknown command|Bad Channel Mask|Not enough parameters|No such|not registered'
	printf '%s\n' 'has joined #chat' '[@bob]' > "$D/expJ"
	grep -oE "has joined #chat|\[@bob\]|$errs" "$D/screenJoin" > "$D/scrJ"
	check "irssi /join #chat: joined, listed as operator, no error in the channel window" "$D/expJ" "$D/scrJ"
	: > "$D/expAfter"; grep -oE "$errs" "$D/screenAfter" > "$D/scrAfter"
	check "irssi after JOIN, MODE #chat and WHO #chat: no error in the status window" "$D/expAfter" "$D/scrAfter"
	printf '%s\n' ':bob!tester@127.0.0.1 PRIVMSG #chat :hello' > "$D/expHello"; grep -o ':bob[^ ]* PRIVMSG #chat :hello' "$D/annOut" | tr -d '\r' > "$D/hello"
	check "irssi: a line typed in the channel window reaches the other member" "$D/expHello" "$D/hello"
	printf '%s\n' 'hi bob' > "$D/expChat"; grep -oE "hi bob|psst|$errs" "$D/screenChat" > "$D/scrChat"
	check "irssi: a channel message shown in the channel window, no error" "$D/expChat" "$D/scrChat"
	printf '%s\n' ':bob!tester@127.0.0.1 INVITE ann #chat' > "$D/expInv"; grep -o ':bob[^ ]* INVITE ann #chat' "$D/annOut" | tr -d '\r' > "$D/inv"
	check "irssi /invite ann: ann receives the INVITE" "$D/expInv" "$D/inv"
	printf '%s\n' 'Inviting ann to #chat' 'ann invites you to #side' > "$D/expInvScr"
	grep -oE "Inviting ann to #chat|ann invites you to #side|$errs" "$D/screenInvite" > "$D/invScr"
	check "irssi: 341 shown (Inviting ann), ann's invitation shown, no error" "$D/expInvScr" "$D/invScr"
	printf '%s\n' 'Cannot join to channel #locked (Bad channel key)' 'Cannot join to channel #vip (You must be invited)' > "$D/expRefuse"
	grep -oE "Cannot join to channel #[a-z]+ \([^)]*\)|$errs" "$D/screenRefuse" > "$D/scrRefuse"
	check "irssi /join on +k (wrong key) and +i (not invited): refusals shown, no other error" "$D/expRefuse" "$D/scrRefuse"
	printf '%s\n' 'mode/#chat [+tko secret ann] by bob' > "$D/expMode"; grep -oE "mode/#chat \[\+tko secret ann\] by bob|$errs" "$D/screenChat" > "$D/scrMode"
	check "irssi /mode #chat +tko secret ann: applied, shown, no error" "$D/expMode" "$D/scrMode"
	printf '%s\n' 'ann was kicked from #chat by bob [bye]' > "$D/expKick"; grep -oE "ann was kicked from #chat by bob \[bye\]|$errs" "$D/screenChat" > "$D/scrKick"
	check "irssi /kick ann bye: shown in the channel window, no error" "$D/expKick" "$D/scrKick"
	printf '%s\n' 'bob changed the topic of #chat to: hello' > "$D/expTopic"; grep -oE "bob changed the topic of #chat to: hello|$errs" "$D/screenChat" > "$D/scrTopic"
	check "irssi /topic: set, shown in the channel window, no error" "$D/expTopic" "$D/scrTopic"
	printf '%s\n' '-!- @bob ann' > "$D/expNames"; grep -oE -- '-!- @bob ann' "$D/screenChat" > "$D/scrNames"
	check "irssi /quote NAMES #chat: our 353 shown (@bob ann), no error" "$D/expNames" "$D/scrNames"
	printf '%s\n' '<ann> psst' > "$D/expQuery"; grep -oE "<ann> psst|hi bob|$errs" "$D/screenQuery" > "$D/scrQuery"
	check "irssi: a private message opens a query window" "$D/expQuery" "$D/scrQuery"
	printf '%s\n' 'ann [ann@127.0.0.1] has quit [Quit: bye]' > "$D/expPQ"; grep -oE "ann \[[^]]*\] has quit \[[^]]*\]|$errs" "$D/screenPeerQuit" > "$D/scrPQ"
	check "irssi: a peer's QUIT shown in the channel window, no error" "$D/expPQ" "$D/scrPQ"
	printf '%s\n' '[(status)]' > "$D/expPart"; grep -oE "\[\(status\)\]|\[#chat\]|$errs" "$D/screenPart" > "$D/scrPart"
	check "irssi /part #chat: its window closed (M-2 stays in status), no error" "$D/expPart" "$D/scrPart"
	printf '%s\n' 'Capabilities supported:' 'Welcome to the Internet Relay Network bob!tester@127.0.0.1' > "$D/expScr"
	grep -oE 'Capabilities supported:|Welcome to the Internet Relay Network [^ ]*|Unknown command|Invalid CAP command|Not enough parameters|Password (incorrect|required)|[Nn]ickname|reregister|not registered|Unknown MODE flag' "$D/screen" > "$D/scr"
	check "irssi: registered (001 shown), no error at all (Phase 3 done)" "$D/expScr" "$D/scr"

	run_irssi bad '^LINE .*"PASS '
	printf '%s\n' 'CAP LS 302' 'CAP END' 'PASS bad' > "$D/expS"
	check "irssi wrong password: nothing handled after PASS" "$D/expS" "$D/lines"
	printf '%s\n' 'Password incorrect' 'ERROR Password incorrect' 'Connection lost' > "$D/expScr"
	grep -oE 'ERROR Password incorrect|Password incorrect|Connection lost' "$D/screen" > "$D/scr"
	check "irssi wrong password: shows 464, ERROR, then the closed connection" "$D/expScr" "$D/scr"
else
	echo "SKIP irssi tests (irssi or tmux not installed)"
fi

echo "---- $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
