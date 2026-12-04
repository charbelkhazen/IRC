*This project has been created as part of the 42 curriculum by chkhazen, aawad.*

# ft_irc

## Description

`ircserv` is an IRC server written in C++98. It handles many clients at once with a single `poll()` loop and non-blocking sockets, and it uses no threads and no `fork`. Its reference client is **irssi**.

Supported commands:

| Area | Commands |
|---|---|
| Registration | `CAP`, `PASS`, `NICK`, `USER` |
| Connection | `PING`, `QUIT` |
| Channels | `JOIN`, `PART`, `NAMES`, `WHO`, `TOPIC` |
| Messages | `PRIVMSG`, `NOTICE` (to a nick or a channel) |
| Operators | `KICK`, `INVITE`, `TOPIC`, `MODE` (`i` `t` `k` `o` `l`) |

Design:
- **One `poll()`**: every `accept`, `recv` and `send` runs only after `poll()` reports the fd ready.
- **Buffered I/O**: input is split into lines (partial commands are rebuilt). Output is queued per client and sent on `POLLOUT`, so a slow client never blocks the others.
- **Deferred removal**: a client that quits or fails is marked as closing and removed after the loop iteration, once its last reply is sent.
- **Clean exit**: `SIGINT` and `SIGQUIT` close every socket and free all memory (valgrind clean).

| File | Role |
|---|---|
| `main.cpp` | Arguments, signals, server start |
| `Server.cpp` | Socket setup, poll loop, accept / read / write |
| `Message.cpp` | IRC line parser: `[:prefix] COMMAND params [:trailing]` |
| `Commands.cpp` | One handler per command, numeric replies |
| `Client.hpp`, `Channel.hpp` | Client and channel state |

## Instructions

```sh
make
./ircserv <port> <password>
```

Connect with irssi:

```
/connect localhost <port> <password>
```

Or with nc (`-C` sends `\r\n`):

```sh
nc -C localhost <port>
PASS <password>
NICK alice
USER alice 0 * :Alice
JOIN #chat
PRIVMSG #chat :hello
```

Tests (need `nc`, `python3`, `valgrind`, `irssi` and `tmux`):

```sh
bash tests/chat_test.sh
```

## Resources

- [RFC 1459: Internet Relay Chat Protocol](https://www.rfc-editor.org/rfc/rfc1459)
- [RFC 2812: IRC Client Protocol](https://www.rfc-editor.org/rfc/rfc2812)
- [Modern IRC Client Protocol](https://modern.ircdocs.horse/)
- [Beej's Guide to Network Programming](https://beej.us/guide/bgnet/)
- `man 2 poll`, `man 2 socket`, `man 3 getaddrinfo`

**AI usage**: Claude (Anthropic) was used as a pair programmer. We designed each step and Claude reviewed it, then implemented it once we approved. It also wrote the test suite and ran it after every change. Every change was reviewed, tested and understood by us before it was committed.
