#ifndef SERVER_HPP
# define SERVER_HPP

# include <csignal>
# include <map>
# include <string>
# include <vector>
# include <poll.h>
# include "Client.hpp"
# include "Channel.hpp"

# define SERVER_NAME "ircserv"   // prefix of every server-originated message

struct Message;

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
	typedef void (Server::*Handler)(Client &c, const Message &msg);
	struct ModeWalk;                // state of one MODE #chan walk (Commands.cpp)

	int _listenfd;
	std::string _password;          // checked by PASS
	std::map<int, Client> _clients; // per-client state, keyed by fd; the truth
	std::map<std::string, Handler> _handlers; // command -> handler, filled in the constructor
	std::map<std::string, Channel> _channels; // key: lowercased name (#Chat and #chat are one)

	void acceptClient();
	void disconnectClient(int fd);
	void sweep();
	void drop(Client &c);
	void buildPollSet(std::vector<struct pollfd> &pfds) const;
	void handleEvent(const struct pollfd &p);
	void handleRead(int fd, Client &c);
	void dispatch(Client &c, const std::string &line);

	static void appendToOutbuf(Client &c, const std::string &line);
	static std::string serverMsg(const Client &c, const std::string &command,
		const std::string &text);

	// command handlers (Commands.cpp)
	void handleCap(Client &c, const Message &msg);
	void handlePass(Client &c, const Message &msg);
	void handleNick(Client &c, const Message &msg);
	void handleUser(Client &c, const Message &msg);
	void handlePing(Client &c, const Message &msg);
	void handleQuit(Client &c, const Message &msg);
	void handleMode(Client &c, const Message &msg);
	void handleJoin(Client &c, const Message &msg);
	void handleWho(Client &c, const Message &msg);
	void handlePart(Client &c, const Message &msg);
	void handleNames(Client &c, const Message &msg);
	void handleTopic(Client &c, const Message &msg);
	void handleInvite(Client &c, const Message &msg);
	void handleKick(Client &c, const Message &msg);
	int memberByNick(const Channel &ch, const std::string &nick);
	void sendNames(Client &c, const std::string &name);
	void handlePrivmsg(Client &c, const Message &msg);
	void handleNotice(Client &c, const Message &msg);
	void relayMessage(Client &c, const Message &msg, bool notice);
	void relayTo(Client &c, const std::string &target, const Message &msg, bool notice);
	void channelMode(Client &c, const Message &msg);
	void applyChannelModes(Client &c, Channel &ch, const Message &msg);
	static void modeFlag(ModeWalk &w, bool &flag, char letter);
	static void modeKey(Client &c, ModeWalk &w);
	static void modeLimit(Client &c, ModeWalk &w);
	void modeOp(Client &c, ModeWalk &w);
	void joinChannel(Client &c, const std::string &name, const std::string &key);
	void sendToChannel(const Channel &ch, const std::string &line, int exceptFd);
	void quitChannels(Client &c, const std::string &reason);
	static void applyUserModes(Client &c, const std::string &modes);
	bool nickInUse(const std::string &nick, const Client &self) const;
	Client *findNick(const std::string &nick);
	void tryRegister(Client &c);
	static void rejectPassword(Client &c, const std::string &reason);

	Server(const Server &);            // not copyable: two copies would close the same fds
	Server &operator=(const Server &);
};

#endif
