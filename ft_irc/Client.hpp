#ifndef CLIENT_HPP
# define CLIENT_HPP

# include <string>

// per-client state; inbuf carries the partial line across recvs,
// outbuf holds bytes queued for this client but not yet accepted by the kernel
struct Client
{
	std::string nickname;
	std::string inbuf;
	std::string outbuf;
	// later: channels...
};

#endif
