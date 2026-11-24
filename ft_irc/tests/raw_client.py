# TCP behaviors nc cannot produce, for tests/chat_test.sh
#   raw_client.py <port> slow-reset   sends many commands, never reads the replies (they pile up
#                                     in the server's outbuf), then resets the connection (RST)
#   raw_client.py <port> half-close   sends PASS bad and its FIN together, prints what comes back
import socket, struct, sys, time

port, mode = int(sys.argv[1]), sys.argv[2]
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
