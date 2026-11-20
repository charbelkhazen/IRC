#ifndef SERVER_HPP
# define SERVER_HPP

# include <csignal>
# include <map>
# include <string>
# include <vector>
# include <poll.h>
# include "Client.hpp"

// set by SIGINT/SIGQUIT (defined in main.cpp); run() checks it so the cleanup runs
extern volatile sig_atomic_t g_stop;

// owns the listening socket and every client; exists => listening,
// destroyed => every fd closed
class Server
{
public:
	Server(const char *port, const std::string &password); // throws if the listener can't be set up
	~Server();
	int run();                                             // poll loop; returns the exit status

private:
	int _listenfd;
	std::string _password;          // unused until PASS (Phase 3)
	std::map<int, Client> _clients; // per-client state, keyed by fd; the truth

	void acceptClient();
	void disconnectClient(int fd);
	void sweep();
	void buildPollSet(std::vector<struct pollfd> &pfds) const;
	void handleEvent(const struct pollfd &p);
	void handleRead(int fd, Client &c);
	void broadcast(int senderfd, const std::string &line);
	void appendServerMsgToOutbuf(Client &c, const std::string &code, const std::string &text);
	void dispatch(Client &c, const std::string &line);

	Server(const Server &);            // not copyable: two copies would close the same fds
	Server &operator=(const Server &);
};

#endif
