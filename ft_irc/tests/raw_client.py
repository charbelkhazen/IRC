# TCP behaviors nc cannot produce, for tests/chat_test.sh
#   raw_client.py <port> slow-reset   sends many commands, never reads the replies (they pile up
#                                     in the server's outbuf), then resets the connection (RST)
#   raw_client.py <port> half-close   sends PASS bad and its FIN together, prints what comes back
#   raw_client.py <port> quit-race    zed QUITs while amy messages it (a PING flood keeps the server
#                                     busy so both land in one round); prints the rounds where zed
#                                     still got the message after its ERROR (password pw)
import socket, struct, sys, time

port, mode = int(sys.argv[1]), sys.argv[2]

def read_until(sock, token):                                   # what arrived up to token, or EOF
    sock.settimeout(3)
    data = b""
    while token not in data:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    return data

def register(nick):
    sock = socket.create_connection(("127.0.0.1", port))
    sock.sendall(("PASS pw\r\nNICK %s\r\nUSER %s 0 * :%s\r\n" % (nick, nick, nick)).encode())
    read_until(sock, b" 001 ")
    return sock

if mode == "quit-race":
    rounds, leaked, errors = 5, 0, 0
    for i in range(rounds):
        z = register("zed%d" % i)                              # lower fd: handled first in a round
        a = register("amy%d" % i)
        b = socket.create_connection(("127.0.0.1", port))
        b.sendall(b"PING x\r\n" * 20000)
        z.sendall(b"QUIT\r\n")
        a.sendall(("PRIVMSG zed%d :after\r\n" % i).encode())
        data = read_until(z, b"never")                         # everything until the server closes
        errors += b"ERROR" in data
        leaked += b"after" in data
        for sock in (z, a, b):
            sock.close()
    print("leaked %d/%d, ERROR %d/%d" % (leaked, rounds, errors, rounds))
    sys.exit(0)

s = socket.socket()
if mode == "slow-reset":
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)   # small window: the server's sends block early
s.connect(("127.0.0.1", port))
time.sleep(0.3)                                                # Welcome already sent

if mode == "slow-reset":
    s.setblocking(False)
    data = b"x\r\n" * 200000
    sent = 0
    start = time.time()
    while sent < len(data) and time.time() - start < 3:
        try:
            sent += s.send(data[sent:sent + 65536])
        except BlockingIOError:
            time.sleep(0.01)
    time.sleep(0.5)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))   # close = RST
    s.close()
elif mode == "half-close":
    s.sendall(b"PASS bad\r\n")
    s.shutdown(socket.SHUT_WR)
    s.settimeout(3)
    data = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    sys.stdout.write(data.decode())
