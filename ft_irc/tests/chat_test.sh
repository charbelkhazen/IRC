#!/bin/bash
# Multi-client nc tests for ircserv (run from ft_irc/: bash tests/chat_test.sh)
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
socks() { ls -l "/proc/$SRV/fd" 2>/dev/null | grep -c socket; }   # sockets the server holds
socks_is() { [ "$(socks)" = "$1" ]; }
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
	local crlf=-C; [ "$3" = plain ] && crlf=
	mkfifo "$D/in$1"
	nc $crlf 127.0.0.1 "$PORT" < "$D/in$1" > "$D/out$1" &
	eval "PID_$1=$!"; PIDS+=("$!")
	eval "exec $2>\"$D/in$1\""
	wait_until test -s "$D/out$1"                 # its Welcome line arrived (none if accept failed)
}

say() # say <fd> <bytes>: send, then wait until the server has received it (keeps order and pieces)
{
	local n; n=$(recvs)
	printf '%s' "$2" >&"$1"
	wait_until recvs_above "$n"
}
rep() { printf "%0${2}d" 0 | tr 0 "$1"; }         # rep <char> <count>
lines() { printf '%s\r\n' "$@"; }                 # expected client output
e421() { printf ':ircserv 421 %s %s :Unknown command' "$1" "$2"; }   # e421 <nick> <COMMAND>

[ -x "$BIN" ] || { echo "build first: make"; exit 1; }

# ---------- test 1: three clients, each line answered to its sender only ----------
start_server
connect A 7; connect B 8; connect C 9
say 7 $'hello from A\n'
say 8 $'hello from B\n'
say 9 'com'; say 9 'man'; say 9 $'d\n'          # subject partial-data test
kill "$PID_C"; wait_until socks_is 3               # C disconnects: listener + A + B left
say 7 $'after C left\n'

lines 'Welcome, Client4' 'Client5 has joined' 'Client6 has joined' \
	"$(e421 Client4 HELLO)" 'Client6 has left' "$(e421 Client4 AFTER)" > "$D/expA"
lines 'Welcome, Client5' 'Client6 has joined' "$(e421 Client5 HELLO)" 'Client6 has left' > "$D/expB"
lines 'Welcome, Client6' "$(e421 Client6 COMMAND)" > "$D/expC"
check "A: own 421s and notifications, nothing relayed" "$D/expA" "$D/outA"
check "B: own 421 and notifications, nothing relayed" "$D/expB" "$D/outB"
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
lines 'Welcome, Client4' 'Client5 has joined' "$(e421 Client4 HI)" > "$D/expA"
lines 'Welcome, Client5' "$(e421 Client5 HI)" > "$D/expB"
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
	SRV=$!; PIDS+=("$SRV"); wait_until grep -q '^Listening' "$D/server.log"
	connect A 7; connect B 8
	kill -"$SIG" "$SRV"; wait_until dead "$SRV"   # server is waiting in poll -> EINTR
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
lines 'Welcome, Client4' 'Client5 has joined' \
	"$(e421 Client4 "$(rep X 510)")" "$(e421 Client4 "$(rep Z 510)")" "$(e421 Client4 HI)" > "$D/expA"
lines 'Welcome, Client5' "$(e421 Client5 BARE)" "$(e421 Client5 STILL)" > "$D/expB"
check "overlong lines cut at 510, sender stays connected" "$D/expA" "$D/outA"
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
SRV=$!; PIDS+=("$SRV"); wait_until grep -q '^Listening' "$D/server.log"
connect A 7
printf 'last words\n' | timeout 5 nc -C -N 127.0.0.1 "$PORT" > /dev/null   # a line and the close together
wait_until socks_is 2                                                        # listener + A
connect C 9; kill "$PID_C"; wait_until socks_is 2                            # abrupt close; reuses fd 6
kill -INT "$SRV"; wait "$SRV" 2>/dev/null
# fds shift by one under valgrind (its log file is fd 3): A is Client5
lines 'Welcome, Client5' 'Client6 has joined' 'Client6 has left' \
	'Client6 has joined' 'Client6 has left' > "$D/expA"
check "peer closing mid-round: only join/leave reach A" "$D/expA" "$D/outA"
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
lines 'Welcome, Client4' 'Client5 has joined' \
	"$(e421 Client4 HELLO)" "$(e421 Client4 FOO)" "$(e421 Client4 BAR)" "$(e421 Client4 BAZ)" \
	"$(e421 Client4 NICKX)" "$(e421 Client4 PRIVMSG)" "$(e421 Client4 001)" "$(e421 Client4 FOO2)" > "$D/expA"
check "every command answered with 421, empty lines ignored" "$D/expA" "$D/outA"
lines 'Welcome, Client5' > "$D/expB"
check "commands are never relayed to other clients" "$D/expB" "$D/outB"
connect C 9                                        # fresh client: its output holds only the burst
burst=; for i in $(seq 1 300); do burst+="c$i"$'\n'; done
say 9 "$burst"                                     # 300 commands in one write
{ lines 'Welcome, Client6'; for i in $(seq 1 300); do lines "$(e421 Client6 "C$i")"; done; } > "$D/expC"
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
say 7 $'NOTCAP LS\n'                              # unknown commands still get 421
lines 'Welcome, Client4' 'Client5 has joined' \
	':ircserv CAP Client4 LS :' ':ircserv CAP Client4 LS :' ':ircserv CAP Client4 LS :' \
	':ircserv 461 Client4 CAP :Not enough parameters' ':ircserv 410 Client4 FOO :Invalid CAP command' \
	':ircserv 410 Client4 end :Invalid CAP command' ':ircserv 410 Client4 ls :Invalid CAP command' \
	"$(e421 Client4 NOTCAP)" > "$D/expA"
check "CAP: LS answered, END silent, errors 461/410, others 421" "$D/expA" "$D/outA"
lines 'Welcome, Client5' > "$D/expB"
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
lines 'Welcome, Client4' 'Client5 has joined' 'Client6 has joined' \
	':ircserv 461 Client4 PASS :Not enough parameters' ':ircserv CAP Client4 LS :' \
	':ircserv 464 Client4 :Password incorrect' 'ERROR :Password incorrect' > "$D/expA"
check "PASS: 461, silent when correct, 464 + ERROR when wrong" "$D/expA" "$D/outA"
printf 'sockets: 4 -> 3\n' > "$D/expSock"; printf 'sockets: %s -> %s\n' "$before" "$after" > "$D/sock"
check "PASS wrong: the server closes the connection after the ERROR" "$D/expSock" "$D/sock"
sed -n 's/^LINE \[[0-9]*\] "\(.*\)"$/\1/p' "$D/server.log" | grep -iE '^(PASS|CAP)' > "$D/lines"
printf '%s\n' 'PASS' 'PASS pw' 'PASS :pw' 'pass pw' 'CAP LS' 'PASS PW' 'PASS wrong' > "$D/expS"
check "PASS wrong: the server handles nothing after it (LINE log)" "$D/expS" "$D/lines"
lines 'Welcome, Client6' 'Client4 has left' ':ircserv 464 Client6 :Password incorrect' 'ERROR :Password incorrect' > "$D/expC"
check "PASS wrong split + CAP: exactly 464 + ERROR, the CAP ignored" "$D/expC" "$D/outC"
lines 'Welcome, Client5' 'Client6 has joined' 'Client4 has left' 'Client6 has left' > "$D/expB"
check "PASS wrong: the others see the client leave, nothing else" "$D/expB" "$D/outB"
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
	mkfifo "$D/inR"
	nc -C 127.0.0.1 "$PORT" < "$D/inR" > "$D/outR" & PR=$!
	exec 6> "$D/inR"; wait_until test -s "$D/outR"              # connected: Welcome arrived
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
	lines 'Welcome, Client4' ':ircserv 464 Client4 :Password incorrect' 'ERROR :Password incorrect' > "$D/expH"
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
SRV=$!; PIDS+=("$SRV"); wait_until grep -q '^Listening' "$D/server.log"
connect A 7; connect B 8
say 7 $'PASS bad\nCAP LS\n'; wait_until socks_is 2   # closing path: flush, then removal by sweep()
kill -INT "$SRV"; wait "$SRV" 2>/dev/null
# fds shift by one under valgrind: A is Client5, B is Client6
lines 'Welcome, Client6' 'Client5 has left' > "$D/expB"
check "PASS wrong under valgrind: client removed" "$D/expB" "$D/outB"
printf 'ERROR SUMMARY: 0 errors\n' > "$D/expVg"
grep -o 'ERROR SUMMARY: [0-9]* errors' "$D/vg.log" > "$D/vg"
check "PASS wrong: no invalid memory access" "$D/expVg" "$D/vg"
exec 7>&- 8>&-
kill "$PID_A" "$PID_B" 2>/dev/null; wait 2>/dev/null; rm -f "$D"/in* "$D"/out*

# ---------- test 11 (steps 13-14): irssi, the reference client, run headless in tmux ----------
# limited until registration works (step 17): NICK/USER still get 421
# run_irssi <password> <server log pattern to wait for>: screen in $D/screen, lines sent in $D/lines
run_irssi()
{
	start_server
	rm -rf "$D/irssi"; mkdir "$D/irssi"            # fixed identity: no dependency on the local user
	printf 'settings = { core = { nick = "bob"; user_name = "tester"; real_name = "Tester"; }; };\n' > "$D/irssi/config"
	tmux -L "$TMUX_SOCK" new-session -d -x 200 -y 50 "irssi --home=$D/irssi -c 127.0.0.1 -p $PORT -w $1"
	for i in $(seq 1 50); do grep -q "$2" "$D/server.log" && break; sleep 0.1; done
	sleep 0.5
	tmux -L "$TMUX_SOCK" capture-pane -p > "$D/screen"
	tmux -L "$TMUX_SOCK" kill-server
	kill "$SRV" 2>/dev/null; wait 2>/dev/null
	sed -n 's/^LINE \[[0-9]*\] "\(.*\)"$/\1/p' "$D/server.log" | grep -E '^(CAP|PASS|NICK|USER) ' > "$D/lines"
}
if command -v irssi > /dev/null && command -v tmux > /dev/null; then
	run_irssi pw '^LINE .*"USER '
	# without a CAP reply irssi waits forever and never sends CAP END/PASS/NICK/USER
	printf '%s\n' 'CAP LS 302' 'CAP END' 'PASS pw' 'NICK bob' 'USER tester tester 127.0.0.1 :Tester' > "$D/expS"
	check "irssi: empty CAP LS accepted, negotiation ended, PASS + registration sent" "$D/expS" "$D/lines"
	printf '%s\n' 'Capabilities supported:' > "$D/expScr"
	grep -oE 'Capabilities supported:|CAP .*(Unknown command|Invalid CAP command|Not enough parameters)|Password incorrect' "$D/screen" > "$D/scr"
	check "irssi: shows the empty capability list, no CAP or PASS error" "$D/expScr" "$D/scr"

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
