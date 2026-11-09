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

#define BUFF_SIZE 1024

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

// accepts a pending connection on socketfd and appends it to pfds
void acceptClient(int socketfd, struct pollfd *pfds, int &count)
{
	struct sockaddr_in clientaddr;
	socklen_t len = sizeof(clientaddr);
	int clientfd = accept(socketfd, (struct sockaddr *)&clientaddr, &len);
	pfds[count].fd = clientfd;
	pfds[count].events = POLLIN;
	count++;
}

// forwards len bytes of buf to every client except the listener and the sender
void broadcast(struct pollfd *pfds, int count, int socketfd, int senderIdx,
	const char *buf, int len)
{
	for (int j = 0; j < count; j++)
	{
		if (pfds[j].fd != socketfd && j != senderIdx)
			send(pfds[j].fd, buf, len, 0);
	}
}

// closes client at index i and removes it from pfds by swapping in the last one
void removeClient(struct pollfd *pfds, int &count, int i)
{
	close(pfds[i].fd);
	pfds[i] = pfds[count - 1];
	count--;
}

int main(int ac, char *av[])
{
	if (ac != 3) {std::cerr << "Invalid Input"<< std::endl; return (1);}
	struct addrinfo hints, *res;
	int status;
	int socketfd;
	struct sockaddr_storage their_addr;
	socklen_t addr_size = sizeof(their_addr);
	int clientfd;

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

	pfds[0].fd = socketfd;
	pfds[0].events = POLLIN;

	while (1){
		poll(pfds, count, 2500);
		char buf[BUFF_SIZE];
		int bytes_rec;

		for (int i = 0; i < count; i++) {
		if (pfds[i].revents & POLLIN) { // either accept or recv
			if (pfds[i].fd == socketfd) {
			    acceptClient(socketfd, pfds, count);
			} else {
			    bool drop = false;
			    if ((bytes_rec = recv(pfds[i].fd, buf, BUFF_SIZE, 0)) > 0) {
				std::cout<<"This is the received msg: "; std::cout.write(buf, bytes_rec);
				broadcast(pfds, count, socketfd, i, buf, bytes_rec);
			    } else if (!bytes_rec){
				drop = true;
			    } else {perror("recv"); drop = true;}
			    if (drop) {
				removeClient(pfds, count, i);
				i--;
				continue;
			    }
			}
		}}
	}
	for (int i = 0; i < count; i++) { close(pfds[i].fd);}
	freeaddrinfo(res); 
}
