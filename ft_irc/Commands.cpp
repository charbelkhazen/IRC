#include "Server.hpp"
#include "Message.hpp"

#include <cctype>

// one handler per command, registered in _handlers by the constructor

// nick!user@host: the source of messages a user sends
static std::string userPrefix(const Client &c)
{
	return (c.nickname + "!" + c.username + "@" + c.host);
}

// 464 + ERROR, then the connection is closed once both are sent
void Server::rejectPassword(Client &c, const std::string &reason)
{
	appendToOutbuf(c, serverMsg(c, "464", ":" + reason));
	appendToOutbuf(c, "ERROR :" + reason);   // before closing: closing blocks appends
	c.closing = true;
}

// registered once it has a nickname, a username and no CAP negotiation in progress;
// called after NICK, USER and CAP END, the only events that can complete it
void Server::tryRegister(Client &c)
{
	if (c.registered || c.capPending || c.nickname.empty() || c.username.empty())
		return;
	if (!c.passOk)
	{
		rejectPassword(c, "Password required");   // PASS never sent (a wrong one already closed)
		return;
	}
	c.registered = true;
	appendToOutbuf(c, serverMsg(c, "001", ":Welcome to the Internet Relay Network " + userPrefix(c)));
	appendToOutbuf(c, serverMsg(c, "002", ":Your host is " SERVER_NAME ", running version 1.0"));
	appendToOutbuf(c, serverMsg(c, "003", ":This server was created today"));
	appendToOutbuf(c, serverMsg(c, "004", SERVER_NAME " 1.0 i itkol"));   // user modes, channel modes
	appendToOutbuf(c, serverMsg(c, "422", ":MOTD File is missing"));
}

// capability negotiation: no IRCv3 capability is offered, so LS gets an empty list and
// holds registration until END; anything else is an invalid subcommand
void Server::handleCap(Client &c, const Message &msg)
{
	if (msg.params.empty())
		appendToOutbuf(c, serverMsg(c, "461", "CAP :Not enough parameters"));
	else if (msg.params[0] == "LS")
	{
		appendToOutbuf(c, serverMsg(c, "CAP", "LS :"));
		c.capPending = true;
	}
	else if (msg.params[0] == "END")
	{
		c.capPending = false;
		tryRegister(c);
	}
	else
		appendToOutbuf(c, serverMsg(c, "410", msg.params[0] + " :Invalid CAP command"));
}

// 462 once registered; a wrong password closes the connection at once
void Server::handlePass(Client &c, const Message &msg)
{
	if (c.registered)
		appendToOutbuf(c, serverMsg(c, "462", ":You may not reregister"));
	else if (msg.params.empty())
		appendToOutbuf(c, serverMsg(c, "461", "PASS :Not enough parameters"));
	else if (msg.params[0] != _password)
		rejectPassword(c, "Password incorrect");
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

// 431 no nick, 432 invalid, 433 taken by someone else; otherwise set: silent before
// registration, announced as :old!user@host NICK new after it
void Server::handleNick(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
		appendToOutbuf(c, serverMsg(c, "431", ":No nickname given"));
	else if (!isValidNick(msg.params[0]))
		appendToOutbuf(c, serverMsg(c, "432", msg.params[0] + " :Erroneous nickname"));
	else if (nickInUse(msg.params[0], c))
		appendToOutbuf(c, serverMsg(c, "433", msg.params[0] + " :Nickname is already in use"));
	else
	{
		if (c.registered)
			appendToOutbuf(c, ":" + userPrefix(c) + " NICK " + msg.params[0]);   // old prefix
		c.nickname = msg.params[0];
		tryRegister(c);
	}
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
		tryRegister(c);
	}
}

// PING <token> -> PONG with the same token (also before registration); the first
// PONG param is the server name, not the client's nick, so no serverMsg here
void Server::handlePing(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
		appendToOutbuf(c, serverMsg(c, "409", ":No origin specified"));
	else
		appendToOutbuf(c, ":" SERVER_NAME " PONG " SERVER_NAME " :" + msg.params[0]);
}

// QUIT [:reason] -> ERROR, then the connection is closed once it is sent
// (channel peers are told in step 21)
void Server::handleQuit(Client &c, const Message &msg)
{
	std::string reason = msg.params.empty() ? "Client Quit" : "Quit: " + msg.params[0];
	appendToOutbuf(c, "ERROR :Closing Link: " + c.host + " (" + reason + ")");
	c.closing = true;
}

// user modes: only i exists; the actual changes are echoed back, an unknown letter gets
// one 501 ("+i" when already invisible changes nothing, so nothing is echoed)
void Server::applyUserModes(Client &c, const std::string &modes)
{
	bool add = true;
	bool unknown = false;
	char lastSign = 0;
	std::string applied;
	for (std::string::size_type i = 0; i < modes.size(); i++)
	{
		if (modes[i] == '+' || modes[i] == '-')
			add = (modes[i] == '+');
		else if (modes[i] != 'i')
			unknown = true;
		else if (c.invisible != add)
		{
			c.invisible = add;
			char sign = add ? '+' : '-';
			if (sign != lastSign)                // "+i-i" style: a sign only when it changes
				applied += sign;
			lastSign = sign;
			applied += 'i';
		}
	}
	if (!applied.empty())
		appendToOutbuf(c, ":" + userPrefix(c) + " MODE " + c.nickname + " :" + applied);
	if (unknown)
		appendToOutbuf(c, serverMsg(c, "501", ":Unknown MODE flag"));
}

// MODE <nick> [modes]: own user modes (query -> 221, change -> applyUserModes);
// channel modes come in Phase 5 (no channel exists yet -> 403)
void Server::handleMode(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
		appendToOutbuf(c, serverMsg(c, "461", "MODE :Not enough parameters"));
	else if (msg.params[0][0] == '#' || msg.params[0][0] == '&')
		appendToOutbuf(c, serverMsg(c, "403", msg.params[0] + " :No such channel"));
	else if (nickInUse(msg.params[0], c))            // another client's nick (self is skipped)
		appendToOutbuf(c, serverMsg(c, "502", ":Cant change mode for other users"));
	else if (!sameNick(msg.params[0], c.nickname))
		appendToOutbuf(c, serverMsg(c, "401", msg.params[0] + " :No such nick/channel"));
	else if (msg.params.size() < 2)
		appendToOutbuf(c, serverMsg(c, "221", c.invisible ? "+i" : "+"));
	else
		applyUserModes(c, msg.params[1]);
}
