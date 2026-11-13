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

#define BUFF_SIZE 1024
#define DEBUG 1

// per-client state; inbuf carries the partial line across recvs
struct Client
{
	std::string nickname;
	std::string inbuf;
	// later: outbuf, channels...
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

// sends all len bytes of buf, looping over partial sends; returns 0 or -1
int sendAll(int fd, const char *buf, size_t len)
{
	size_t total = 0;
	while (total < len)
	{
		ssize_t bytes_sent = send(fd, buf + total, len - total, MSG_NOSIGNAL);
		if (bytes_sent == -1)
		{
			if (errno == EINTR) continue;
			perror("send");
			return (-1);
		}
		total += bytes_sent;
	}
	return (0);
}

// forwards a line to every client except senderfd; senderfd = -1 excludes none
void broadcast(std::map<int, Client> &clients, int senderfd,
	const std::string &line)
{
	for (std::map<int, Client>::iterator it = clients.begin();
		it != clients.end(); ++it)
	{
		if (it->first == senderfd) continue;
		sendAll(it->first, line.c_str(), line.size());
	}
}

// accepts a pending connection on socketfd, appends it to pfds and registers
// its per-client state in clients
void acceptClient(int socketfd, struct pollfd *pfds, int &count,
	std::map<int, Client> &clients)
{
	struct sockaddr_in clientaddr;
	socklen_t len = sizeof(clientaddr);
	int clientfd = accept(socketfd, (struct sockaddr *)&clientaddr, &len);
	pfds[count].fd = clientfd;
	pfds[count].events = POLLIN;
	count++;

	std::ostringstream oss;
	oss << "Client" << clientfd;
	clients[clientfd].nickname = oss.str();

	broadcast(clients, -1, clients[clientfd].nickname + " has joined\n");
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

// announces the departure, then drops the client from clients and from pfds
// by swapping in the last one
void disconnectClient(struct pollfd *pfds, int &count, int i,
	std::map<int, Client> &clients)
{
	int fd = pfds[i].fd;

	std::map<int, Client>::iterator it = clients.find(fd);
	if (it != clients.end())
	{
		broadcast(clients, fd, it->second.nickname + " has left\n");
		clients.erase(it);
	}
	close(fd);
	pfds[i] = pfds[count - 1];
	count--;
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

	struct pollfd pfds[100]; //this defines max in members of channel
	int count = 1;
	std::map<int, Client> clients; //per-client state, keyed by fd

	pfds[0].fd = socketfd;
	pfds[0].events = POLLIN;

	while (1){
		poll(pfds, count, 2500);
		char buf[BUFF_SIZE];
		int bytes_rec;

		for (int i = 0; i < count; i++) {
		if (pfds[i].revents & POLLIN) { // either accept or recv
			if (pfds[i].fd == socketfd) {
			    acceptClient(socketfd, pfds, count, clients);
			} else {
			    bool drop = false;
			    if ((bytes_rec = recv(pfds[i].fd, buf, BUFF_SIZE, 0)) > 0) {
				debugDump("RECV", buf, bytes_rec);
				Client &client = clients[pfds[i].fd];
				client.inbuf.append(buf, bytes_rec);

				std::string line;
				while (extractLine(client.inbuf, line))
				{
					debugDump("LINE", line.c_str(), line.size());
					broadcast(clients, pfds[i].fd, line);
				}
			    } else if (!bytes_rec){
				drop = true;
			    } else {perror("recv"); drop = true;}
			    if (drop) {
				disconnectClient(pfds, count, i, clients);
				i--;
				continue;
			    }
			}
		}}
	}
	for (int i = 0; i < count; i++) { close(pfds[i].fd);}
	freeaddrinfo(res); 
}
