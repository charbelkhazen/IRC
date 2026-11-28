#include "Server.hpp"
#include "Message.hpp"

#include <iostream>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#include <cerrno>
#include <poll.h>
#include <stdexcept>
#include <vector>
#include <fcntl.h>

#define BUFF_SIZE 1024
#define DEBUG 1
#define MAX_LINE 510   // 512 incl. \r\n

// prints a byte range with CR and LF escaped so chunk boundaries stay visible
static void debugDump(const char *label, const char *buf, size_t len)
{
	if (!DEBUG) return;
	std::cout << label << " [" << len << "] \"";
	for (size_t k = 0; k < len; k++)
	{
		if (buf[k] == '\n') std::cout << "\\n";
		else if (buf[k] == '\r') std::cout << "\\r";
		else std::cout << buf[k];
	}
	std::cout << "\"" << std::endl;
}

// sets up a bound, listening, non-blocking socket; throws if any step fails
Server::Server(const char *port, const std::string &password)
	: _listenfd(-1), _password(password)
{
	struct addrinfo hints = addrinfo();   // value-init = zeroed, replaces memset
	struct addrinfo *res;
	hints.ai_family = AF_INET;            // v4 only: deterministic, subject allows it
	hints.ai_socktype = SOCK_STREAM;
	hints.ai_flags = AI_PASSIVE;          // NULL host -> bind all interfaces
	int status = getaddrinfo(NULL, port, &hints, &res);
	if (status != 0) throw std::runtime_error(gai_strerror(status));

	int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
	int yes = 1;
	if (fd == -1
		|| setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == -1
		|| bind(fd, res->ai_addr, res->ai_addrlen) == -1
		|| listen(fd, SOMAXCONN) == -1
		|| fcntl(fd, F_SETFL, O_NONBLOCK) == -1)
	{
		if (fd != -1) close(fd);
		freeaddrinfo(res);
		throw std::runtime_error("Error: cannot set up listening socket");
	}
	freeaddrinfo(res);
	_listenfd = fd;
	_handlers["CAP"] = &Server::handleCap;
	_handlers["PASS"] = &Server::handlePass;
	_handlers["NICK"] = &Server::handleNick;
	_handlers["USER"] = &Server::handleUser;
	_handlers["PING"] = &Server::handlePing;
	_handlers["QUIT"] = &Server::handleQuit;
	_handlers["MODE"] = &Server::handleMode;
	_handlers["JOIN"] = &Server::handleJoin;
	_handlers["WHO"] = &Server::handleWho;
	_handlers["PART"] = &Server::handlePart;
	_handlers["PRIVMSG"] = &Server::handlePrivmsg;
	_handlers["NOTICE"] = &Server::handleNotice;
	_handlers["NAMES"] = &Server::handleNames;
	_handlers["TOPIC"] = &Server::handleTopic;
	_handlers["INVITE"] = &Server::handleInvite;
	_handlers["KICK"] = &Server::handleKick;
	std::cout << "Listening on port " << port << std::endl;
}

// closes every client fd, then the listener
Server::~Server()
{
	for (std::map<int, Client>::iterator it = _clients.begin();
		it != _clients.end(); ++it)
		close(it->first);
	close(_listenfd);
}

// errors after which the same call can simply be retried on the next poll
static bool isRetryable(int err)
{
	return (err == EAGAIN || err == EWOULDBLOCK || err == EINTR);
}

// one send of whatever fits; the rest stays queued for the next POLLOUT
// returns false if the connection is broken
static bool flushOutbuf(Client &client, int fd)
{
	ssize_t n = send(fd, client.outbuf.c_str(), client.outbuf.size(),
		MSG_NOSIGNAL);
	if (n > 0)
	{
		client.outbuf.erase(0, n);
		return (true);
	}
	if (n == -1 && isRetryable(errno))
		return (true); // no room / interrupted: retry on next POLLOUT
	std::cerr << "Error: send failed" << std::endl;
	return (false); // EPIPE, ECONNRESET...
}

// appends one IRC line to c.outbuf; the terminator is added here and only here;
// a closing client gets nothing more
void Server::appendToOutbuf(Client &c, const std::string &line)
{
	if (c.closing)
		return;
	c.outbuf += line.substr(0, MAX_LINE) + "\r\n";   // 512 bytes at most, like incoming lines
}

// connection broken: nothing can be delivered anymore, sweep() removes it this round
void Server::drop(Client &c)
{
	c.outbuf.clear();
	c.closing = true;
	quitChannels(c, "Connection closed");   // the others learn it now, not at removal
}

// builds ":ircserv <command> <target> <text>" (appends nothing): a numeric or a command
// sent in the server's name; the target is the nick, or * while there is none
std::string Server::serverMsg(const Client &c, const std::string &command,
	const std::string &text)
{
	std::string target = c.nickname.empty() ? "*" : c.nickname;
	return (":" SERVER_NAME " " + command + " " + target + " " + text);
}

// the only commands an unregistered client may send
static bool allowedBeforeRegistration(const std::string &cmd)
{
	return (cmd == "CAP" || cmd == "PASS" || cmd == "NICK" || cmd == "USER"
		|| cmd == "PING" || cmd == "QUIT");
}

// every complete line from a client arrives here: parsed, then answered
void Server::dispatch(Client &c, const std::string &line)
{
	Message msg;
	if (!parseMessage(line, msg))
		return;                                          // empty line: ignored
	std::map<std::string, Handler>::iterator it = _handlers.find(msg.command);
	if (!c.registered && !allowedBeforeRegistration(msg.command))
		appendToOutbuf(c, serverMsg(c, "451", msg.command + " :You have not registered"));
	else if (it == _handlers.end())
		appendToOutbuf(c, serverMsg(c, "421", msg.command + " :Unknown command"));
	else
		(this->*(it->second))(c, msg);                   // the command's handler
}

// accepts a pending connection on the listener and registers its per-client state;
// pfds is derived from _clients, so it is not touched here
void Server::acceptClient()
{
	struct sockaddr_in clientaddr;
	socklen_t len = sizeof(clientaddr);
	int clientfd = accept(_listenfd, (struct sockaddr *)&clientaddr, &len);
	if (clientfd == -1)
		return;                                   // nothing pending / no fd left: register nothing
	if (fcntl(clientfd, F_SETFL, O_NONBLOCK) == -1)
	{
		close(clientfd);                          // never keep a blocking client fd
		return;
	}
	Client &c = _clients[clientfd];               // no nickname yet; nobody is told (IRC)
	c.fd = clientfd;
	c.host = inet_ntoa(clientaddr.sin_addr);
}

// pops the first complete line out of inbuf into line, without its \r\n or \n
// and cut to MAX_LINE; false if none yet
static bool extractLine(std::string &inbuf, std::string &line)
{
	std::string::size_type pos = inbuf.find('\n');
	if (pos == std::string::npos)
		return (false);
	line = inbuf.substr(0, pos);                  // without \n
	inbuf.erase(0, pos + 1);
	if (!line.empty() && line[line.size() - 1] == '\r')
		line.erase(line.size() - 1);              // without \r
	if (line.size() > MAX_LINE)
		line.resize(MAX_LINE);                    // complete line too long: keep the first 510 bytes
	return (true);
}

// drops the client from its channels (empty channels are deleted) and from _clients,
// then closes its fd;
// called only by sweep(), once nothing points into _clients anymore
void Server::disconnectClient(int fd)
{
	std::map<int, Client>::iterator it = _clients.find(fd);
	if (it == _clients.end())
		return;
	quitChannels(it->second, "");                 // no ghost; normally already out: sends nothing
	_clients.erase(it);
	close(fd);
}

// removes the closing clients with nothing left to send: erase, close
void Server::sweep()
{
	std::vector<int> done;                        // collect first: no erasing while iterating
	for (std::map<int, Client>::iterator it = _clients.begin();
		it != _clients.end(); ++it)
		if (it->second.closing && it->second.outbuf.empty())
			done.push_back(it->first);
	for (size_t i = 0; i < done.size(); i++)
		disconnectClient(done[i]);
}

// rebuilds the poll set from _clients: listener first, POLLOUT only when output is queued
void Server::buildPollSet(std::vector<struct pollfd> &pfds) const
{
	pfds.clear();
	struct pollfd p;
	p.revents = 0;
	p.fd = _listenfd;
	p.events = POLLIN;
	pfds.push_back(p);
	for (std::map<int, Client>::const_iterator it = _clients.begin();
		it != _clients.end(); ++it)
	{
		p.fd = it->first;
		p.events = POLLIN | (it->second.outbuf.empty() ? 0 : POLLOUT);
		pfds.push_back(p);
	}
}

// one recv; complete lines are handled, a partial one waits in inbuf
void Server::handleRead(int fd, Client &c)
{
	char buf[BUFF_SIZE];
	ssize_t n = recv(fd, buf, BUFF_SIZE, 0);
	if (n < 0 && isRetryable(errno))
		return;                                      // spurious wakeup: nothing to read
	if (n == 0 && c.closing)
		return;                                      // peer done sending: the ERROR still goes out
	if (n <= 0)
	{
		if (n < 0) std::cerr << "Error: recv failed" << std::endl;
		drop(c);                                     // closed by the client, or a real error
		return;
	}
	debugDump("RECV", buf, n);
	c.inbuf.append(buf, n);
	std::string line;
	while (!c.closing && extractLine(c.inbuf, line))  // a command may close the client
	{
		debugDump("LINE", line.c_str(), line.size());
		dispatch(c, line);
	}
	if (c.inbuf.size() > MAX_LINE)
		c.inbuf.resize(MAX_LINE);                    // no \n yet: drop the excess, memory stays bounded
}

// routes one poll result: listener -> accept; client -> read, hang-up or write
void Server::handleEvent(const struct pollfd &p)
{
	if (!p.revents)
		return;
	if (p.fd == _listenfd)
	{
		acceptClient();
		return;
	}
	std::map<int, Client>::iterator it = _clients.find(p.fd);
	if (it == _clients.end())
		return;
	Client &c = it->second;
	if (p.revents & POLLIN)
		handleRead(p.fd, c);
	else if (p.revents & (POLLHUP | POLLERR))
		drop(c);                                     // broken without readable data
	if (!c.outbuf.empty() && (p.revents & POLLOUT) && !flushOutbuf(c, p.fd))
		drop(c);                                     // send failed
}

int Server::run()
{
	std::vector<struct pollfd> pfds;     // derived view of _clients, rebuilt each round
	while (!g_stop)
	{
		buildPollSet(pfds);
		if (poll(&pfds[0], pfds.size(), 2500) == -1)
		{
			if (errno == EINTR)
				continue;                // signal handled: poll again
			std::cerr << "Error: poll failed" << std::endl;
			return (1);                  // ~Server cleans up
		}
		for (size_t i = 0; i < pfds.size(); i++)
			handleEvent(pfds[i]);
		sweep();                         // nothing points into _clients anymore
	}
	return (0);
}
