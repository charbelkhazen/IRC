#include <iostream>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#include <cerrno>
#include <poll.h>
#include <string>
#include <map>
#include <sstream>
#include <vector>
#include <fcntl.h>
#include <csignal>

#define BUFF_SIZE 1024
#define DEBUG 1
#define MAX_LINE 510   // 512 incl. \r\n

// set by SIGINT/SIGQUIT; the main loop checks it so the cleanup runs
volatile sig_atomic_t g_stop = 0;
void onSignal(int) { g_stop = 1; }

// per-client state; inbuf carries the partial line across recvs,
// outbuf holds bytes queued for this client but not yet accepted by the kernel
struct Client
{
	std::string nickname;
	std::string inbuf;
	std::string outbuf;
	// later: channels...
};

// prints a byte range with CR and LF escaped so chunk boundaries stay visible
void debugDump(const char *label, const char *buf, size_t len)
{
	if (!DEBUG) return;
	std::cout << label << " [" << len << "] \"";
	for (size_t k = 0; k < len; k++)
	{
		if (buf[k] == '\n') std::cout << "\\n";
		else if (buf[k] == '\r') std::cout << "\\r";
		else std::cout << buf[k];
	}
	std::cout << "\"" << std::endl;
}

// digits only, 1..65535
bool isValidPort(const std::string &s)
{
	if (s.empty() || s.size() > 5) return (false);
	int p = 0;
	for (size_t i = 0; i < s.size(); i++)
	{
		if (s[i] < '0' || s[i] > '9') return (false);
		p = p * 10 + (s[i] - '0');
	}
	return (p >= 1 && p <= 65535);
}

// returns a bound, listening, non-blocking socket, or -1
int createListener(const char *port)
{
	struct addrinfo hints = addrinfo();   // value-init = zeroed, replaces memset
	struct addrinfo *res;
	hints.ai_family = AF_INET;            // v4 only: deterministic, subject allows it
	hints.ai_socktype = SOCK_STREAM;
	hints.ai_flags = AI_PASSIVE;          // NULL host -> bind all interfaces
	int status = getaddrinfo(NULL, port, &hints, &res);
	if (status != 0) { std::cerr << gai_strerror(status) << std::endl; return (-1); }

	int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
	int yes = 1;
	if (fd == -1
		|| setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == -1
		|| bind(fd, res->ai_addr, res->ai_addrlen) == -1
		|| listen(fd, SOMAXCONN) == -1
		|| fcntl(fd, F_SETFL, O_NONBLOCK) == -1)
	{
		std::cerr << "Error: cannot set up listening socket" << std::endl;
		if (fd != -1) close(fd);
		freeaddrinfo(res);
		return (-1);
	}
	freeaddrinfo(res);
	return (fd);
}

// one send of whatever fits; the rest stays queued for the next POLLOUT
// returns false if the connection is dead
bool flushOutbuf(Client &client, int fd)
{
	ssize_t n = send(fd, client.outbuf.c_str(), client.outbuf.size(),
		MSG_NOSIGNAL);
	if (n > 0)
	{
		client.outbuf.erase(0, n);
		return (true);
	}
	if (n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
		return (true); // no room / interrupted: retry on next POLLOUT
	std::cerr << "Error: send failed" << std::endl;
	return (false); // EPIPE, ECONNRESET...
}

// queues one IRC line for c; the terminator is added here and only here
void queueLine(Client &c, const std::string &line)
{
	c.outbuf += line + "\r\n";
}

// queues a line (without terminator) for every client except senderfd;
// senderfd = -1 excludes none
void broadcast(std::map<int, Client> &clients, int senderfd,
	const std::string &line)
{
	for (std::map<int, Client>::iterator it = clients.begin();
		it != clients.end(); ++it)
	{
		if (it->first == senderfd) continue;
		queueLine(it->second, line);
	}
}

// accepts a pending connection on socketfd and registers its per-client state;
// pfds is derived from clients, so it is not touched here
void acceptClient(int socketfd, std::map<int, Client> &clients)
{
	struct sockaddr_in clientaddr;
	socklen_t len = sizeof(clientaddr);
	int clientfd = accept(socketfd, (struct sockaddr *)&clientaddr, &len);
	if (clientfd == -1)
		return;                                   // nothing pending / no fd left: register nothing
	if (fcntl(clientfd, F_SETFL, O_NONBLOCK) == -1)
	{
		close(clientfd);                          // never keep a blocking client fd
		return;
	}

	std::ostringstream oss;
	oss << "Client" << clientfd;
	Client &client = clients[clientfd];
	client.nickname = oss.str();

	queueLine(client, "Welcome, " + client.nickname);              // reply to the joiner
	broadcast(clients, clientfd, client.nickname + " has joined"); // notify the others
}

// pops the first complete line out of inbuf into line, without its \r\n or \n
// and cut to MAX_LINE; false if none yet
bool extractLine(std::string &inbuf, std::string &line)
{
	std::string::size_type pos = inbuf.find('\n');
	if (pos == std::string::npos)
		return (false);
	line = inbuf.substr(0, pos);                  // without \n
	inbuf.erase(0, pos + 1);
	if (!line.empty() && line[line.size() - 1] == '\r')
		line.erase(line.size() - 1);              // without \r
	if (line.size() > MAX_LINE)
		line.resize(MAX_LINE);                    // complete line too long: keep the first 510 bytes
	return (true);
}

// announces the departure, then drops the client from clients and closes its fd
void disconnectClient(std::map<int, Client> &clients, int fd)
{
	std::map<int, Client>::iterator it = clients.find(fd);
	if (it == clients.end())
		return;

	broadcast(clients, fd, it->second.nickname + " has left");
	clients.erase(it);
	close(fd);
}

int main(int ac, char *av[])
{
	if (ac != 3 || !isValidPort(av[1]) || !*av[2])
	{ std::cerr << "Usage: ./ircserv <port> <password>" << std::endl; return (1); }

	signal(SIGINT, onSignal);    // Ctrl-C
	signal(SIGQUIT, onSignal);   // Ctrl-backslash

	int socketfd = createListener(av[1]);
	if (socketfd == -1) return (1);
	std::cout << "Listening on port " << av[1] << std::endl;

	std::vector<struct pollfd> pfds; //derived view of clients, rebuilt each loop
	std::map<int, Client> clients; //per-client state, keyed by fd; the truth
	int status = 0;

	while (!g_stop){
		// rebuild the poll set from clients; clear() keeps the capacity
		pfds.clear();

		struct pollfd p;
		p.revents = 0;
		p.fd = socketfd;
		p.events = POLLIN;
		pfds.push_back(p);

		for (std::map<int, Client>::iterator it = clients.begin();
			it != clients.end(); ++it)
		{
			p.fd = it->first;
			// POLLOUT only when something is queued, otherwise poll never sleeps
			p.events = POLLIN | (it->second.outbuf.empty() ? 0 : POLLOUT);
			pfds.push_back(p);
		}

		if (poll(&pfds[0], pfds.size(), 2500) == -1)
		{
			if (errno == EINTR)
				continue;                 // signal handled: poll again
			std::cerr << "Error: poll failed" << std::endl;
			status = 1;
			break;                        // fatal: leave the loop, cleanup runs
		}

		for (size_t i = 0; i < pfds.size(); i++)
		{
			if (!pfds[i].revents) continue;
			int fd = pfds[i].fd;

			if (fd == socketfd)
			{
				acceptClient(socketfd, clients);
				continue;
			}

			std::map<int, Client>::iterator it = clients.find(fd);
			if (it == clients.end()) continue; //already dropped this round

			if (pfds[i].revents & POLLIN)
			{
				char buf[BUFF_SIZE];
				ssize_t n = recv(fd, buf, BUFF_SIZE, 0);
				if (n > 0)
				{
					debugDump("RECV", buf, n);
					it->second.inbuf.append(buf, n);

					std::string line;
					while (extractLine(it->second.inbuf, line))
					{
						debugDump("LINE", line.c_str(), line.size());
						broadcast(clients, fd, line);
					}
					if (it->second.inbuf.size() > MAX_LINE)
						it->second.inbuf.resize(MAX_LINE); // no \n yet: drop the excess, memory stays bounded
				}
				else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK
					&& errno != EINTR))
				{
					if (n < 0) std::cerr << "Error: recv failed" << std::endl;
					disconnectClient(clients, fd);
					continue;
				}
				// else: spurious wakeup, nothing to read; fall through to POLLOUT
			}
			else if (pfds[i].revents & (POLLHUP | POLLERR))
			{
				disconnectClient(clients, fd); // dead without readable data
				continue;
			}

			if (pfds[i].revents & POLLOUT)
			{
				if (!flushOutbuf(it->second, fd))
				{
					disconnectClient(clients, fd);
					continue;
				}
			}
		}
	}
	for (std::map<int, Client>::iterator it = clients.begin();
		it != clients.end(); ++it)
		close(it->first);
	close(socketfd);
	return (status);
}
