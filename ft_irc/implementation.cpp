#include <iostream>
#include <cstdio>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <string.h>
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

#define BUFF_SIZE 1024
#define DEBUG 1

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

// prints "label: ip:port" for an IPv4 or IPv6 socket address
void printAddr(const char *label, struct sockaddr *sa)
{
	char ipstr[INET6_ADDRSTRLEN];
	void *addr;
	int port;
	if (sa->sa_family == AF_INET)
	{
		struct sockaddr_in *ipv4 = (struct sockaddr_in *)sa;
		addr = &(ipv4->sin_addr);
		port = ntohs(ipv4->sin_port);
	}
	else
	{
		struct sockaddr_in6 *ipv6 = (struct sockaddr_in6 *)sa;
		addr = &(ipv6->sin6_addr);
		port = ntohs(ipv6->sin6_port);
	}
	inet_ntop(sa->sa_family, addr, ipstr, sizeof(ipstr));
	std::cout << label << ": " << ipstr << ":" << port << std::endl;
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
	perror("send");
	return (false); // EPIPE, ECONNRESET...
}

// queues a line for every client except senderfd; senderfd = -1 excludes none
void broadcast(std::map<int, Client> &clients, int senderfd,
	const std::string &line)
{
	for (std::map<int, Client>::iterator it = clients.begin();
		it != clients.end(); ++it)
	{
		if (it->first == senderfd) continue;
		it->second.outbuf += line;
	}
}

// accepts a pending connection on socketfd and registers its per-client state;
// pfds is derived from clients, so it is not touched here
void acceptClient(int socketfd, std::map<int, Client> &clients)
{
	struct sockaddr_in clientaddr;
	socklen_t len = sizeof(clientaddr);
	int clientfd = accept(socketfd, (struct sockaddr *)&clientaddr, &len);
	fcntl(clientfd, F_SETFL, O_NONBLOCK);

	std::ostringstream oss;
	oss << "Client" << clientfd;
	Client &client = clients[clientfd];
	client.nickname = oss.str();

	client.outbuf += "Welcome, " + client.nickname + "\n";           // reply to the joiner
	broadcast(clients, clientfd, client.nickname + " has joined\n"); // notify the others
}

// pops the first complete line out of inbuf into line; false if none yet
bool extractLine(std::string &inbuf, std::string &line)
{
	std::string::size_type pos = inbuf.find('\n');
	if (pos == std::string::npos)
		return (false);
	line = inbuf.substr(0, pos + 1);
	inbuf.erase(0, pos + 1);
	return (true);
}

// announces the departure, then drops the client from clients and closes its fd
void disconnectClient(std::map<int, Client> &clients, int fd)
{
	std::map<int, Client>::iterator it = clients.find(fd);
	if (it == clients.end())
		return;

	broadcast(clients, fd, it->second.nickname + " has left\n");
	clients.erase(it);
	close(fd);
}

int main(int ac, char *av[])
{
	if (ac != 3) {std::cerr << "Invalid Input"<< std::endl; return (1);}
	struct addrinfo hints, *res;
	int status;
	int socketfd;

	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;

	if ((status = getaddrinfo(av[1], av[2], &hints, &res)) != 0)
	{ std::cerr << gai_strerror(status) << std::endl; return (1); }

	struct addrinfo *tmp;
	tmp = res;
	while (tmp)
	{
		printAddr(tmp->ai_family == AF_INET ? "IPv4" : "IPv6", tmp->ai_addr);
		tmp = tmp->ai_next;
	}

	socketfd = socket(res->ai_family, res-> ai_socktype, res-> ai_protocol);
	//need to guard against failure!!

	if (bind(socketfd, res->ai_addr, res-> ai_addrlen) == -1)
	{ perror("bind"); freeaddrinfo(res); return (1); }

	listen(socketfd, 20);

	std::vector<struct pollfd> pfds; //derived view of clients, rebuilt each loop
	std::map<int, Client> clients; //per-client state, keyed by fd; the truth

	while (1){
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

		poll(&pfds[0], pfds.size(), 2500);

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
				}
				else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK
					&& errno != EINTR))
				{
					if (n < 0) perror("recv");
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
	freeaddrinfo(res); 
}
