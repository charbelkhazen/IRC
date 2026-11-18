#ifndef CLIENT_HPP
# define CLIENT_HPP

# include <string>

// per-client state; inbuf carries the partial line across recvs,
// outbuf holds bytes queued for this client but not yet accepted by the kernel
struct Client
{
	Client() : dead(false) {}   // C++98: without it, a bool member may be uninitialized
	std::string nickname;
	std::string inbuf;
	std::string outbuf;
	bool dead;                  // marked during the round, removed by Server::sweep()
	// later: channels...
};

#endif
