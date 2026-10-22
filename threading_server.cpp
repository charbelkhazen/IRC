#include <iostream>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <string.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#include <pthread.h>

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

// sends all len bytes of buf, looping over partial sends
void sendAll(int fd, const char *buf, size_t len)
{
	size_t total = 0;
	while (total < len)
		total += send(fd, buf + total, len - total, MSG_NOSIGNAL);
}

// runs in its own thread: echo loop for one client
void *handleClient(void *arg)
{
	int clientfd = *(int *)arg;
	delete (int *)arg;

	char buf[BUFF_SIZE];
	int bytes_rec;
	while ((bytes_rec = recv(clientfd, buf, BUFF_SIZE, 0)) > 0)
	{
		std::cout << "[fd " << clientfd << "] received: ";
		std::cout.write(buf, bytes_rec);
		sendAll(clientfd, buf, bytes_rec);
	}
	std::cout << "[fd " << clientfd << "] disconnected" << std::endl;
	close(clientfd);
	return (NULL);
}

int main(int ac, char *av[])
{
	(void)ac;
	struct addrinfo hints, *res;
	struct sockaddr_storage their_addr;
	socklen_t addr_size;
	int socketfd;

	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	getaddrinfo(av[1], av[2], &hints, &res);

	socketfd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
	bind(socketfd, res->ai_addr, res->ai_addrlen);
	listen(socketfd, 20);

	while (true)
	{
		addr_size = sizeof(their_addr);
		int *clientfd = new int(accept(socketfd, (struct sockaddr *)&their_addr, &addr_size));
		printAddr("Client", (struct sockaddr *)&their_addr);

		pthread_t tid;
		pthread_create(&tid, NULL, handleClient, clientfd);
		pthread_detach(tid);
	}
}
