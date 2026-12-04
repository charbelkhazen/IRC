#ifndef CLIENT_HPP
# define CLIENT_HPP

# include <string>

// per-client state; inbuf carries the partial line across recvs,
// outbuf holds bytes queued for this client but not yet accepted by the kernel
struct Client
{
	Client() : fd(-1), passOk(false), capPending(false), registered(false), invisible(false), closing(false) {}   // C++98: not zeroed otherwise
	int fd;                        // its socket: how channels refer to it
	std::string nickname;
	std::string username;          // from USER; used in nick!user@host
	std::string realname;
	std::string host;              // client IP, from accept()
	std::string inbuf;
	std::string outbuf;
	bool passOk;                   // correct PASS received (required at registration)
	bool capPending;               // CAP LS received: registration waits for CAP END
	bool registered;               // 001 sent
	bool invisible;                // user mode +i
	bool closing;                  // no more commands handled; removed by Server::sweep() once outbuf is empty
	// later: channels...
};

#endif
