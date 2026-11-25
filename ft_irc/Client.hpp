#ifndef CLIENT_HPP
# define CLIENT_HPP

# include <string>

// per-client state; inbuf carries the partial line across recvs,
// outbuf holds bytes queued for this client but not yet accepted by the kernel
struct Client
{
	Client() : passOk(false), closing(false) {}   // C++98: bool members are not zeroed otherwise
	std::string nickname;
	std::string username;          // from USER; used in nick!user@host (step 17)
	std::string realname;
	std::string inbuf;
	std::string outbuf;
	bool passOk;                   // correct PASS received (required at registration, step 17)
	bool closing;                  // no more commands handled; removed by Server::sweep() once outbuf is empty
	// later: channels...
};

#endif
