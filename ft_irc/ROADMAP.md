# ft_irc roadmap (built on multichat/implementation.cpp)

Workflow: Claude proposes a step → I give feedback → proceed or not.
Each step: compile (`c++ -Wall -Wextra -Werror -std=c++98 -pedantic`), nc smoke test, commit.

## Compliance review: subject vs current implementation.cpp

| Requirement | Status | Action |
|---|---|---|
| Binary `ircserv`, Makefile `NAME all clean fclean re` | ✓ | Makefile with `-Wall -Wextra -Werror -std=c++98` |
| C++98 | ✓ | keep `-pedantic` |
| Only the allowed functions | ✓ | `memset` → `addrinfo hints = addrinfo();`, `perror` → `std::cerr` |
| `./ircserv <port> <password>` | ✓ | arg count, port 1–65535, password not empty (step 1) |
| No fork | ✓ | — |
| All I/O non-blocking | ✓ | clients and listener `O_NONBLOCK`, both checked (steps 2–3) |
| One poll(); recv/send/accept only after poll | ✓ | never call `send` outside `flushOutbuf` |
| Several clients, no hang | ✓ outbuf + POLLOUT | `accept` checked (step 3); out-of-fds spin → step 32 |
| TCP v4/v6 | ✓ (v4) | `getaddrinfo(NULL, port)` with `AI_PASSIVE` |
| Partial data (`com^Dman^Dd`) | ✓ framing | `\r\n` stripped, lines truncated at 510 bytes (step 6) |
| Low bandwidth | ✓ outbuf | optional outbuf cap ("SendQ exceeded") |
| Reference client | ✗ | **irssi** |
| Auth / nickname / username | ✗ | Phase 3 |
| Join, private messages, forward channel messages to the other members | ✗ (currently broadcasts to everyone) | Phase 4 |
| Operators vs regular users; KICK INVITE TOPIC MODE itkol | ✗ | Phase 5 |
| Clean code | ✗ (one file) | Phase 1 |
| Not in the subject but needed | ✓ | clean exit on SIGINT/SIGQUIT, poll/socket/listen checked, SO_REUSEADDR (steps 2, 4, 5) |

## Step 0: protect the pet project
- [x] Commit the current #4 work
- [x] Create `IRC/ft_irc/` from a copy of `implementation.cpp` (+ Makefile, root .gitignore); rename to main.cpp in Phase 1

## Phase 0: compliance (one file, small diffs)
- [x] 1. args `<port> <password>`, validated
- [x] 2. `getaddrinfo(NULL, port, AI_PASSIVE)` → socket (checked) → `setsockopt(SO_REUSEADDR)` → bind → listen (checked) → `fcntl(O_NONBLOCK)`
- [x] 3. `accept` checked (on -1, return without registering); `fcntl` checked
- [x] 4. `poll` checked: `EINTR` → continue, other error → stop
- [x] 5. Signals: `volatile sig_atomic_t g_stop` set by SIGINT/SIGQUIT (no SIGPIPE ignore: eval on Linux, `MSG_NOSIGNAL` covers it), `while (!g_stop)` so cleanup is reachable. Test: server waiting in poll + `kill -INT` → poll returns EINTR → loop ends, exit 0, all fds closed
- [x] 6. `extractLine` strips `\r\n` / `\n`; lines cut at 510 bytes (complete line in `extractLine`, pending `inbuf` after the loop), never a disconnect; `appendToOutbuf` adds `\r\n` to every outgoing line, in one place

Done when: the nc -C com/man/d test works, an immediate restart works (no bind failure), Ctrl-C exits cleanly, valgrind clean.

## Phase 1: structure (pure move first, no behavior change)
Files are created only when a step needs them (no empty shells):
```
main.cpp            args, signals, Server s(port, pass); s.run();          (step 7)
Client.hpp          struct Client                                          (step 7)
Server.hpp/.cpp     class Server: listenfd, password, clients, poll loop,  (step 7)
                    acceptClient, disconnectClient, broadcast; ctor throws, dtor closes all fds
Message.hpp/.cpp    parser                                                 (step 10)
Replies.hpp         numeric reply formatting                               (step 11)
Commands.cpp        one handler per command                                (step 13)
Channel.hpp         channel state (header only)                            (step 21)
Makefile            + -MMD -MP header dependencies                         (step 7)
```
- [x] 7. Pure move commit, behavior unchanged
- [x] 8. Deferred removal: disconnecting sets `client.dead = true` (replaced by `closing` in step 14); `sweep()` after the dispatch loop removes the client from channels and `clients`, then `close`
- [~] 9. Merged into step 12 (a `dispatch` that only wraps `broadcast` would be code with no job)
- [x] 9b. Readability: lower the cyclomatic complexity of core functions (`lizard`), starting with `Server::run` (CCN 23, 93 lines); pure refactor, all tests unchanged; utils and parser left as is. From then on, check lizard at every step

## Phase 2: protocol core
- [x] 10. Parser: `[:prefix] COMMAND param* [:trailing]`; command uppercased, at most 15 params, empty lines ignored
- [~] 11. Merged: `numeric` → `appendServerMsgToOutbuf(c, code, text)` in step 12; `userPrefix` → step 15
- [x] 12. Read path `broadcast(line)` → `dispatch(c, line)`: parse, empty line ignored, otherwise `421 Unknown command` (no command exists yet); `appendServerMsgToOutbuf(c, code, text)` → `:ircserv <code> <nick> <text>`

## Phase 3: registration
- [x] 13. `_handlers` table (`std::map<std::string, Handler>`, filled in the constructor), unknown → 421; `CAP LS` → `CAP <target> LS :`, `CAP END` → nothing, no subcommand → 461, other (case-sensitive) → 410; helpers renamed `appendToOutbuf` / `appendServerMsgToOutbuf` (target `*` while the nick is empty); step 14: the latter became `serverMsg`, which only builds the line, so `appendToOutbuf` is the only function that appends
- [x] 14. `dead` → `closing` (one flag: no more commands handled, removed by `sweep()` once outbuf is empty; `drop()` empties the outbuf of a broken connection; `appendToOutbuf` ignores closing clients; a closing client is still read, input discarded: closing a socket with unread input sends RST and the client can lose the ERROR). PASS: 461; wrong → 464 + `ERROR :Password incorrect` + closing; correct → `passOk`. Known limit: data the client sends after our `close()` gets a reset (RST) and the client may lose the ERROR (~1 in 9 on a loaded machine, never seen idle); full fix = lingering close (wait for the client to hang up, or ~1 s, before closing), not needed for the evaluation
- [x] 14b. Test speed (tests only): measured 51.6 s, ~80% fixed pauses; `say`/`connect`/`start_server`/`check` now wait for a condition (server RECV, Welcome, "Listening", matching output + 0.1 s for late extra lines; socket count, process exit) instead of sleeping → ~20 s; fast mode not needed (valgrind/irssi are a few seconds); all mutations rerun, same results
- [x] 15. NICK: 431 (none/empty), 432 (first char a letter or ``[]\`_^{|}``, then letters/digits/specials/`-`, ≤ 9 chars), 433 (taken by another client, ASCII case-insensitive); otherwise set silently. Clients start without a nickname (`serverMsg` target `*`); chat leftovers removed here instead of step 17 (`Welcome, ClientN`, `has joined`/`has left`, `broadcast()`)
- [x] 16. `USER <user> <mode> <unused> :<realname>`: < 4 params → 461; a second USER → 462 (before or after registration); stores username + realname, middle params ignored
- [x] 17. Registered once it has a nickname, a username and no CAP negotiation in progress (`tryRegister` after NICK, USER, CAP END): correct PASS → 001–004 + 422, sent only to the client; no PASS → 464 `Password required` + ERROR + closing (`rejectPassword`, shared with a wrong PASS). Before registration only CAP/PASS/NICK/USER/PING/QUIT, anything else → 451. After it: PASS/USER → 462, NICK → `:old!user@host NICK new` (`userPrefix`, host from accept). irssi's `JOIN :` gets 451, not displayed by irssi
- [x] 18. `PING <token>` → `:ircserv PONG ircserv :<token>` (also before registration), no token → 409; `QUIT [:reason]` → `ERROR :Closing Link: <host> (Quit: <reason>)` (or `Client Quit`), then closing. Telling channel peers (QUIT, or a client lost without QUIT) → step 21
- [x] 19. `MODE <nick> [modes]` (own user modes): 461, 221 query, `+i`/`-i` echoed as `:nick!user@host MODE nick :+i` only when it changes something, other letters → 501, another user → 502, unknown nick → 401, `#channel` → 403 until Phase 5 (handler created here)

Done when: irssi connects with the password and shows no errors; `nc -C` registration works by hand. ✓ (test 11: irssi shows 001 and no error; test 16: nc registration)

## Phase 4: channels and messages
- [~] 20. Merged into 21 (a Channel alone has no visible behavior): `Channel { name, members, ops, topic }`; key/limit/invite fields come with Phase 5
- [x] 21. `JOIN #a,#b`: 461, 476 (`#`/`&`, ≤ 50 chars, no space/comma/colon/^G), empty entries skipped (476 since step 22); created on first join (creator → op), names case-insensitive (kept as first written); JOIN to every member including the joiner; 332 if a topic is set; 353 (`@` before ops) + 366; already a member → nothing. `disconnectClient` removes the fd from every channel and deletes empty ones (no ghost when the fd is reused). Also, because irssi sends them after every JOIN: `MODE #chan` query → 324 (`+`, no modes yet) / 403, and a minimal `WHO #chan` → 352 per member + 315 (steps 25 and the query of 29, done early). Keys (475), invite-only (473), limit (471) moved to Phase 5
- [x] 22. `PART #a,#b [:reason]`: 461, 403, 442; PART to every member of that channel, including the parting client; removed from members and ops; delete the channel when empty. Shared `splitList` for JOIN/PART: empty entries kept and rejected (JOIN 476, PART 403), so `JOIN ,` gives two 476s
- [x] 23. `PRIVMSG target[,target] :text`: 411, 412, 401 (unknown nick or channel, as RFC 2812; unregistered clients are invisible), 404 (not a member: outsiders blocked, like the usual default +n); channel → other members, nick → that client (case-insensitive). `NOTICE`: same delivery, never an error reply. Outgoing lines cut to 510 bytes + \r\n in `appendToOutbuf` (like incoming ones). A message to a closing client is not queued (tested with `raw_client.py quit-race`)
- [x] 24. Disconnect/QUIT: `quitChannels` sends `:nick!user@host QUIT :<reason>` once to each peer (a set across shared channels) as soon as the client starts closing, then removes it from every channel (empty ones deleted). Reasons: `Quit: <msg>` / `Client Quit` (as in the ERROR), `Connection closed` for a lost connection (`drop`). `disconnectClient` calls it too (no ghost; normally sends nothing). Invite lists: Phase 5
- [x] 25. Minimal `WHO #chan` (352 + 315): done in step 21, irssi needs it
- [x] 25b. Standalone `NAMES #a,#b`: the 353 + 366 code moved out of `joinChannel` into `sendNames(c, name)`; public to non-members (no secret modes); unknown channel → just 366; no parameter → `366 *` (no listing of every channel). irssi's `/names` uses its cached list and sends nothing: tested with `/quote NAMES #chat`

## Phase 5: operator commands
- [x] 26. `TOPIC #c [:new]`: 461, 403; view by anyone (channels are public) → 331/332 under the stored name; set by a member (else 442), `TOPIC #c :` clears it; TOPIC to every member including the setter. The 482 check (+t, operators only) moved to step 30, when +t can be set
- [x] 27. `INVITE nick #c`: 461, 401 (registered users only), 403, 442, 443; 341 to the inviter, INVITE to the target only, stored names. The 482 check (+i, operators only) and the invite list itself moved to step 30b, where JOIN reads it
- [x] 28. `KICK #c nick [:reason]` (one channel, one nick: the subject's "a client"): 461, 403, 442, 482, 441 (unknown nick too, as RFC 2812), in that order; KICK to every member including the kicked one, stored names, default reason the kicker's nick; removed from members and ops; empty channel deleted
- [x] 29. `MODE #c` → 324 `+itkl [key] [limit]` (the key for members only); `MODE #c b` (irssi's ban list query) → 368, anyone
- [x] 30. `MODE #c +-flags params`: operators only (482); the letters walked with the sign tracked; i/t no param; k on + only (`-k` takes none); l a number > 0 on + only (696 otherwise); o on both (401, 441); missing parameter → 461 and the letter skipped; unknown → 472; only real changes sent, as one MODE line to every member including the setter. TOPIC on a +t channel needs an operator (482)
- [x] 30b. JOIN obeys the modes of an existing channel, in this order: 473 (+i, not invited), 475 (+k, wrong or missing key), 471 (+l, members >= limit); `JOIN #a,#b k1,k2` pairs keys by position. INVITE puts the target on the channel's invite list (482 for a non-operator on a +i channel); a JOIN uses the invite up; an invite only gets past +i; -i keeps the list; a quitter's invites are removed (no inheritance by a reused fd). A key change keeps members inside; a limit below the current count removes nobody (tested)

## Phase 6: hardening
- [x] 31. Test 29, the evaluation sheet's "Networking specials" under valgrind (no code change): partial command with others still served; Ctrl-Z + flood (2000 lines), the server does not hang, every line delivered after the resume; a client killed (-9) mid-command, QUIT to the others, half line dropped; a new client registers after; 0 errors, no leak. No outbuf cap (the sheet wants every stored line delivered after the resume). Long/empty lines, commands before registration, duplicate nicks were already covered (tests 5, 9, 14, 16)
- [x] 31b. Evaluation sheet, Basic checks: "after accept/recv/send, errno should not be used to trigger specific action". `isRetryable(errno)` removed after `recv` (handleRead) and `send` (flushOutbuf): they run only on POLLIN/POLLOUT, so -1 is a real error → `drop()`. The `EINTR` check after `poll()` stays (clean Ctrl-C; poll is not one of the listed calls)
- [ ] 32. Out of fds (`accept` → EMFILE/ENFILE): today the queued connection keeps the listener ready → poll spins at 100% CPU. Fix: `acceptPaused = true` → listener left out of pfds; `disconnectClient` resets it. (Spare-fd trick needs `open()`, not allowed.) Test: `ulimit -n 6` + 3 clients, server CPU time stays flat
- [ ] 32b. A closing client whose peer never reads keeps its outbuf (and the client) forever: limit how long a closing client may stay
- [ ] 33. Full irssi flow covering every feature in the subject, plus a second client (nc) in the same channel
- [ ] 34. Bonus parts only after all of the above passes
