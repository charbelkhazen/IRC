#include "Server.hpp"
#include "Message.hpp"

#include <cctype>

// one handler per command, registered in _handlers by the constructor

// capability negotiation: no IRCv3 capability is offered, so LS gets an empty
// list and END needs nothing; anything else is an invalid subcommand
void Server::handleCap(Client &c, const Message &msg)
{
	if (msg.params.empty())
		appendToOutbuf(c, serverMsg(c, "461", "CAP :Not enough parameters"));
	else if (msg.params[0] == "LS")
		appendToOutbuf(c, serverMsg(c, "CAP", "LS :"));
	else if (msg.params[0] != "END")
		appendToOutbuf(c, serverMsg(c, "410", msg.params[0] + " :Invalid CAP command"));
}

// wrong password: 464, then ERROR, then the connection is closed once both are sent
void Server::handlePass(Client &c, const Message &msg)
{
	if (msg.params.empty())
		appendToOutbuf(c, serverMsg(c, "461", "PASS :Not enough parameters"));
	else if (msg.params[0] != _password)
	{
		appendToOutbuf(c, serverMsg(c, "464", ":Password incorrect"));
		appendToOutbuf(c, "ERROR :Password incorrect");   // before closing: closing blocks appends
		c.closing = true;
	}
	else
		c.passOk = true;
}

// RFC 2812: a letter or special first, then letters, digits, specials or '-'; 9 chars max
static bool isValidNick(const std::string &n)
{
	const std::string special = "[]\\`_^{|}";
	if (n.empty() || n.size() > 9
		|| (!std::isalpha(static_cast<unsigned char>(n[0]))
			&& special.find(n[0]) == std::string::npos))
		return (false);
	for (std::string::size_type i = 1; i < n.size(); i++)
		if (!std::isalnum(static_cast<unsigned char>(n[i]))
			&& special.find(n[i]) == std::string::npos && n[i] != '-')
			return (false);
	return (true);
}

// ASCII case-insensitive equality: bob and BOB are the same nickname
static bool sameNick(const std::string &a, const std::string &b)
{
	if (a.size() != b.size())
		return (false);
	for (std::string::size_type i = 0; i < a.size(); i++)
		if (std::toupper(static_cast<unsigned char>(a[i]))
			!= std::toupper(static_cast<unsigned char>(b[i])))
			return (false);
	return (true);
}

// true if another client already uses nick
bool Server::nickInUse(const std::string &nick, const Client &self) const
{
	for (std::map<int, Client>::const_iterator it = _clients.begin();
		it != _clients.end(); ++it)
		if (&it->second != &self && sameNick(it->second.nickname, nick))
			return (true);
	return (false);
}

// 431 no nick, 432 invalid, 433 taken by someone else; otherwise set (silent before registration)
void Server::handleNick(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
		appendToOutbuf(c, serverMsg(c, "431", ":No nickname given"));
	else if (!isValidNick(msg.params[0]))
		appendToOutbuf(c, serverMsg(c, "432", msg.params[0] + " :Erroneous nickname"));
	else if (nickInUse(msg.params[0], c))
		appendToOutbuf(c, serverMsg(c, "433", msg.params[0] + " :Nickname is already in use"));
	else
		c.nickname = msg.params[0];
}

// USER <username> <mode> <unused> :<realname>: the two middle params are ignored;
// sent only once (a second USER gets 462, before or after registration)
void Server::handleUser(Client &c, const Message &msg)
{
	if (!c.username.empty())
		appendToOutbuf(c, serverMsg(c, "462", ":You may not reregister"));
	else if (msg.params.size() < 4)                  // only the last param can be empty
		appendToOutbuf(c, serverMsg(c, "461", "USER :Not enough parameters"));
	else
	{
		c.username = msg.params[0];
		c.realname = msg.params[3];
	}
}
