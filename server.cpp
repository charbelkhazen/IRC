#include <iostream>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <string.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <netinet/in.h>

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
	char ipstr[INET6_ADDRSTRLEN];
	tmp = res;
	while (tmp)
	{
		void *addr;
		const char *ipver;
		if (tmp->ai_family == AF_INET)
		{
			struct sockaddr_in *ipv4 = (struct sockaddr_in *)tmp->ai_addr;
			addr = &(ipv4->sin_addr);
			ipver = "IPv4";
		}
		else
		{
			struct sockaddr_in6 *ipv6 = (struct sockaddr_in6 *)tmp->ai_addr;
			addr = &(ipv6->sin6_addr);
			ipver = "IPv6";
		}
		inet_ntop(tmp->ai_family, addr, ipstr, sizeof(ipstr));
		std::cout << ipver << ": " << ipstr << std::endl;
		tmp = tmp->ai_next;
	}

	socket(res->ai_family, res-> ai_socktype, res-> ai_protocol);

	freeaddrinfo(res);
}
