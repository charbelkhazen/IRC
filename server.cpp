#include <iostream>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <string.h>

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
		inet_ntop(tmp->ai_family, addr, ipstr, sizeof ipstr);
		std::cout<< ((sockaddr_in *) tmp->ai_addr)->sin_addr.s_addr;
		tmp = tmp->ai_next;
	}

	socket(res->ai_family, res-> ai_socktype, res-> ai_protocol);

	freeaddrinfo(res);
}
