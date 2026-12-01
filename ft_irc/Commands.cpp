#include "Server.hpp"
#include "Message.hpp"

#include <cctype>
#include <sstream>

// one handler per command, registered in _handlers by the constructor

// nick!user@host: the source of messages a user sends
static std::string userPrefix(const Client &c)
{
	return (c.nickname + "!" + c.username + "@" + c.host);
}

// a channel name: '#' or '&', then 1 to 49 chars without space, comma, colon or ^G
static bool isValidChannel(const std::string &name)
{
	return (name.size() >= 2 && name.size() <= 50 && (name[0] == '#' || name[0] == '&')
		&& name.find_first_of(" ,:\a") == std::string::npos);
}

static std::string lowercase(std::string s)
{
	for (std::string::size_type i = 0; i < s.size(); i++)
		s[i] = std::tolower(static_cast<unsigned char>(s[i]));
	return (s);
}

// "#a,,#b" -> {"#a", "", "#b"}: empty entries kept, each command rejects them itself
static std::vector<std::string> splitList(const std::string &s)
{
	std::vector<std::string> items;
	std::string::size_type start = 0;
	std::string::size_type comma = s.find(',');
	while (comma != std::string::npos)
	{
		items.push_back(s.substr(start, comma - start));
		start = comma + 1;
		comma = s.find(',', start);
	}
	items.push_back(s.substr(start));
	return (items);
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

// the registered client with this nickname (case-insensitive), or NULL
Client *Server::findNick(const std::string &nick)
{
	for (std::map<int, Client>::iterator it = _clients.begin(); it != _clients.end(); ++it)
		if (it->second.registered && sameNick(it->second.nickname, nick))
			return (&it->second);
	return (NULL);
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
	quitChannels(c, reason);
}

// ":nick!user@host QUIT :reason" once to each client sharing a channel with c (a set: two
// shared channels, one QUIT), then c leaves every channel; an empty one is deleted
void Server::quitChannels(Client &c, const std::string &reason)
{
	std::set<int> peers;
	std::map<std::string, Channel>::iterator ch;
	for (ch = _channels.begin(); ch != _channels.end(); ++ch)
		if (ch->second.members.count(c.fd))
			peers.insert(ch->second.members.begin(), ch->second.members.end());
	peers.erase(c.fd);                                // not to the quitter
	for (std::set<int>::iterator it = peers.begin(); it != peers.end(); ++it)
		appendToOutbuf(_clients[*it], ":" + userPrefix(c) + " QUIT :" + reason);
	for (ch = _channels.begin(); ch != _channels.end(); )
	{
		ch->second.members.erase(c.fd);
		ch->second.ops.erase(c.fd);
		ch->second.invited.erase(c.fd);               // a new client reusing the fd inherits nothing
		if (ch->second.members.empty())
			_channels.erase(ch++);                    // erase(it++): it stays valid
		else
			++ch;
	}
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

static std::string toString(size_t n)
{
	std::ostringstream out;
	out << n;
	return (out.str());
}

// "+itkl secret 10": the flags set, then the key (members only) and the limit
static std::string modeString(const Channel &ch, bool showKey)
{
	std::string flags = "+";
	std::string params;
	if (ch.inviteOnly)
		flags += 'i';
	if (ch.topicOps)
		flags += 't';
	if (!ch.key.empty())
	{
		flags += 'k';
		if (showKey)
			params += " " + ch.key;
	}
	if (ch.limit)
	{
		flags += 'l';
		params += " " + toString(ch.limit);
	}
	return (flags + params);
}

// +l value: digits only, 1 to 999999999
static bool parseLimit(const std::string &s, size_t &n)
{
	if (s.empty() || s.size() > 9 || s.find_first_not_of("0123456789") != std::string::npos)
		return (false);
	n = 0;
	for (std::string::size_type i = 0; i < s.size(); i++)
		n = n * 10 + (s[i] - '0');
	return (n > 0);
}

// one MODE #chan walk: the current sign, the next unused parameter, and the changes
// actually made, gathered into one line ("+it-o" + " ann")
struct Server::ModeWalk
{
	ModeWalk(Channel &c, const Message &m) : ch(c), msg(m), next(2), sign('+') {}
	Channel &ch;
	const Message &msg;
	size_t next;            // index of the next unused parameter
	char sign;              // '+' or '-', the last one seen
	std::string modes;      // e.g. "+it-o"
	std::string params;     // e.g. " ann"

	bool takeParam(std::string &p)          // false: none left (or empty)
	{
		if (next >= msg.params.size() || msg.params[next].empty())
			return (false);
		p = msg.params[next++];
		return (true);
	}
	void record(char letter, const std::string &param)   // the sign only when it switches
	{
		std::string::size_type last = modes.find_last_of("+-");
		if (last == std::string::npos || modes[last] != sign)
			modes += sign;
		modes += letter;
		if (!param.empty())
			params += " " + param;
	}
};

// MODE #chan: 324 (anyone; the key for members only); MODE #chan b: 368, empty ban list
// (irssi asks); changes: operators only, applied letter by letter
void Server::channelMode(Client &c, const Message &msg)
{
	std::map<std::string, Channel>::iterator it = _channels.find(lowercase(msg.params[0]));
	if (it == _channels.end())
		appendToOutbuf(c, serverMsg(c, "403", msg.params[0] + " :No such channel"));
	else if (msg.params.size() < 2)
		appendToOutbuf(c, serverMsg(c, "324", it->second.name + " "
			+ modeString(it->second, it->second.members.count(c.fd))));
	else if (msg.params[1] == "b" || msg.params[1] == "+b")
		appendToOutbuf(c, serverMsg(c, "368", it->second.name + " :End of channel ban list"));
	else if (!it->second.ops.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "482", it->second.name + " :You're not channel operator"));
	else
		applyChannelModes(c, it->second, msg);
}

// walks "+it-k+l 10": '+'/'-' set the sign, k/l/o take the next parameter; the changes
// actually made go to every member, the setter too, as one MODE line
void Server::applyChannelModes(Client &c, Channel &ch, const Message &msg)
{
	ModeWalk w(ch, msg);
	const std::string &letters = msg.params[1];
	for (std::string::size_type i = 0; i < letters.size(); i++)
	{
		char m = letters[i];
		if (m == '+' || m == '-')
			w.sign = m;
		else if (m == 'i')
			modeFlag(w, ch.inviteOnly, 'i');
		else if (m == 't')
			modeFlag(w, ch.topicOps, 't');
		else if (m == 'k')
			modeKey(c, w);
		else if (m == 'l')
			modeLimit(c, w);
		else if (m == 'o')
			modeOp(c, w);
		else
			appendToOutbuf(c, serverMsg(c, "472", std::string(1, m) + " :is unknown mode char to me"));
	}
	if (!w.modes.empty())
		sendToChannel(ch, ":" + userPrefix(c) + " MODE " + ch.name + " " + w.modes + w.params, -1);
}

// i, t: recorded only when the flag really changes
void Server::modeFlag(ModeWalk &w, bool &flag, char letter)
{
	bool on = (w.sign == '+');
	if (flag != on)
	{
		flag = on;
		w.record(letter, "");
	}
}

// +k key (461 without one); -k clears it, no parameter
void Server::modeKey(Client &c, ModeWalk &w)
{
	std::string key;
	if (w.sign == '-')
	{
		if (!w.ch.key.empty())
		{
			w.ch.key.clear();
			w.record('k', "");
		}
	}
	else if (!w.takeParam(key))
		appendToOutbuf(c, serverMsg(c, "461", "MODE :Not enough parameters"));
	else if (key != w.ch.key)
	{
		w.ch.key = key;
		w.record('k', key);
	}
}

// +l n (461 without one, 696 if not a number > 0); -l clears it, no parameter
void Server::modeLimit(Client &c, ModeWalk &w)
{
	std::string arg;
	size_t n;
	if (w.sign == '-')
	{
		if (w.ch.limit)
		{
			w.ch.limit = 0;
			w.record('l', "");
		}
	}
	else if (!w.takeParam(arg))
		appendToOutbuf(c, serverMsg(c, "461", "MODE :Not enough parameters"));
	else if (!parseLimit(arg, n))
		appendToOutbuf(c, serverMsg(c, "696", w.ch.name + " l " + arg + " :Invalid limit"));
	else if (n != w.ch.limit)
	{
		w.ch.limit = n;
		w.record('l', toString(n));
	}
}

// +o / -o nick: 461 without one, 401 unknown, 441 not in the channel
void Server::modeOp(Client &c, ModeWalk &w)
{
	std::string nick;
	if (!w.takeParam(nick))
	{
		appendToOutbuf(c, serverMsg(c, "461", "MODE :Not enough parameters"));
		return;
	}
	Client *t = findNick(nick);
	if (!t)
		appendToOutbuf(c, serverMsg(c, "401", nick + " :No such nick/channel"));
	else if (!w.ch.members.count(t->fd))
		appendToOutbuf(c, serverMsg(c, "441", t->nickname + " " + w.ch.name
			+ " :They aren't on that channel"));
	else if (w.sign == '+' && !w.ch.ops.count(t->fd))
	{
		w.ch.ops.insert(t->fd);
		w.record('o', t->nickname);
	}
	else if (w.sign == '-' && w.ch.ops.count(t->fd))
	{
		w.ch.ops.erase(t->fd);
		w.record('o', t->nickname);
	}
}

// MODE <nick> [modes]: own user modes (query -> 221, change -> applyUserModes);
// MODE #chan -> channelMode
void Server::handleMode(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
		appendToOutbuf(c, serverMsg(c, "461", "MODE :Not enough parameters"));
	else if (msg.params[0][0] == '#' || msg.params[0][0] == '&')
		channelMode(c, msg);
	else if (nickInUse(msg.params[0], c))            // another client's nick (self is skipped)
		appendToOutbuf(c, serverMsg(c, "502", ":Cant change mode for other users"));
	else if (!sameNick(msg.params[0], c.nickname))
		appendToOutbuf(c, serverMsg(c, "401", msg.params[0] + " :No such nick/channel"));
	else if (msg.params.size() < 2)
		appendToOutbuf(c, serverMsg(c, "221", c.invisible ? "+i" : "+"));
	else
		applyUserModes(c, msg.params[1]);
}

// queues line for every member of ch except exceptFd (-1: all of them)
void Server::sendToChannel(const Channel &ch, const std::string &line, int exceptFd)
{
	for (std::set<int>::const_iterator it = ch.members.begin(); it != ch.members.end(); ++it)
		if (*it != exceptFd)
			appendToOutbuf(_clients[*it], line);
}

// joins one channel (created on first join, its creator becomes operator): JOIN to every
// member including the joiner, then the topic if any and the member list (NAMES)
// the numeric refusing c ("473 #c :..."), or "" when c may join; order: +i, +k, +l
// (an invite only gets past +i)
static std::string joinRefusal(const Channel &ch, const Client &c, const std::string &key)
{
	if (ch.inviteOnly && !ch.invited.count(c.fd))
		return ("473 " + ch.name + " :Cannot join channel (+i)");
	if (!ch.key.empty() && key != ch.key)
		return ("475 " + ch.name + " :Cannot join channel (+k)");
	if (ch.limit && ch.members.size() >= ch.limit)
		return ("471 " + ch.name + " :Cannot join channel (+l)");
	return ("");
}

void Server::joinChannel(Client &c, const std::string &name, const std::string &key)
{
	Channel &ch = _channels[lowercase(name)];
	if (ch.members.count(c.fd))
		return;                                       // already in
	if (ch.members.empty())
	{                                                 // new channel: no modes, no checks
		ch.name = name;
		ch.ops.insert(c.fd);
	}
	else
	{
		std::string why = joinRefusal(ch, c, key);
		if (!why.empty())
		{
			appendToOutbuf(c, serverMsg(c, why.substr(0, 3), why.substr(4)));
			return;
		}
	}
	ch.members.insert(c.fd);
	ch.invited.erase(c.fd);                           // the invite is used up
	sendToChannel(ch, ":" + userPrefix(c) + " JOIN " + ch.name, -1);
	if (!ch.topic.empty())
		appendToOutbuf(c, serverMsg(c, "332", ch.name + " :" + ch.topic));
	sendNames(c, ch.name);
}

// 353 (the members, @ before ops) if the channel exists, then always 366
void Server::sendNames(Client &c, const std::string &name)
{
	std::map<std::string, Channel>::iterator ch = _channels.find(lowercase(name));
	if (ch == _channels.end())
	{
		appendToOutbuf(c, serverMsg(c, "366", name + " :End of /NAMES list"));
		return;
	}
	std::string names;
	for (std::set<int>::const_iterator it = ch->second.members.begin();
		it != ch->second.members.end(); ++it)
		names += (names.empty() ? "" : " ") + std::string(ch->second.ops.count(*it) ? "@" : "")
			+ _clients[*it].nickname;
	appendToOutbuf(c, serverMsg(c, "353", "= " + ch->second.name + " :" + names));
	appendToOutbuf(c, serverMsg(c, "366", ch->second.name + " :End of /NAMES list"));
}

// NAMES #a,#b: every channel is public (no secret modes), so anyone may ask;
// no channel given → just 366 * (no listing of every channel and user)
void Server::handleNames(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		appendToOutbuf(c, serverMsg(c, "366", "* :End of /NAMES list"));
		return;
	}
	std::vector<std::string> names = splitList(msg.params[0]);
	for (size_t i = 0; i < names.size(); i++)
		sendNames(c, names[i]);
}

// JOIN #a,#b [k1,k2]: each channel gets the key at its position
void Server::handleJoin(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		appendToOutbuf(c, serverMsg(c, "461", "JOIN :Not enough parameters"));
		return;
	}
	std::vector<std::string> names = splitList(msg.params[0]);
	std::vector<std::string> keys;                    // "JOIN #a,#b k1,k2": k1 → #a, k2 → #b
	if (msg.params.size() > 1)
		keys = splitList(msg.params[1]);
	for (size_t i = 0; i < names.size(); i++)
		if (!isValidChannel(names[i]))                 // empty entries too
			appendToOutbuf(c, serverMsg(c, "476", names[i] + " :Bad Channel Mask"));
		else
			joinChannel(c, names[i], i < keys.size() ? keys[i] : "");
}

// PART #a,#b [:reason]: PART to every member including the parter, then it leaves;
// a channel left empty is deleted
void Server::handlePart(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		appendToOutbuf(c, serverMsg(c, "461", "PART :Not enough parameters"));
		return;
	}
	std::string reason = msg.params.size() > 1 ? " :" + msg.params[1] : "";
	std::vector<std::string> names = splitList(msg.params[0]);
	for (size_t i = 0; i < names.size(); i++)
	{
		std::map<std::string, Channel>::iterator ch = _channels.find(lowercase(names[i]));
		if (ch == _channels.end())
			appendToOutbuf(c, serverMsg(c, "403", names[i] + " :No such channel"));
		else if (!ch->second.members.count(c.fd))
			appendToOutbuf(c, serverMsg(c, "442", names[i] + " :You're not on that channel"));
		else
		{
			sendToChannel(ch->second, ":" + userPrefix(c) + " PART " + ch->second.name + reason, -1);
			ch->second.members.erase(c.fd);
			ch->second.ops.erase(c.fd);
			if (ch->second.members.empty())
				_channels.erase(ch);
		}
	}
}

// WHO #chan (minimal, irssi sends it after every JOIN): one 352 per member, then 315;
// any other mask matches nobody: just 315
void Server::handleWho(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		appendToOutbuf(c, serverMsg(c, "461", "WHO :Not enough parameters"));
		return;
	}
	std::map<std::string, Channel>::iterator ch = _channels.find(lowercase(msg.params[0]));
	if (ch != _channels.end())
		for (std::set<int>::const_iterator it = ch->second.members.begin();
			it != ch->second.members.end(); ++it)
		{
			const Client &m = _clients[*it];
			appendToOutbuf(c, serverMsg(c, "352", ch->second.name + " " + m.username + " "
				+ m.host + " " SERVER_NAME " " + m.nickname
				+ (ch->second.ops.count(*it) ? " H@" : " H") + " :0 " + m.realname));
		}
	appendToOutbuf(c, serverMsg(c, "315", msg.params[0] + " :End of WHO list"));
}

// one PRIVMSG/NOTICE target: a channel the sender is in (every other member) or a nickname;
// errors only for PRIVMSG
void Server::relayTo(Client &c, const std::string &target, const Message &msg, bool notice)
{
	std::string tail = " :" + msg.params[1];
	if (target.find_first_of("#&") == 0)                 // a channel name (an empty target is a nick)
	{
		std::map<std::string, Channel>::iterator ch = _channels.find(lowercase(target));
		if (ch != _channels.end() && ch->second.members.count(c.fd))
			sendToChannel(ch->second, ":" + userPrefix(c) + " " + msg.command + " " + ch->second.name + tail, c.fd);
		else if (!notice && ch == _channels.end())
			appendToOutbuf(c, serverMsg(c, "401", target + " :No such nick/channel"));
		else if (!notice)
			appendToOutbuf(c, serverMsg(c, "404", target + " :Cannot send to channel"));
	}
	else if (Client *to = findNick(target))
		appendToOutbuf(*to, ":" + userPrefix(c) + " " + msg.command + " " + to->nickname + tail);
	else if (!notice)
		appendToOutbuf(c, serverMsg(c, "401", target + " :No such nick/channel"));
}

// PRIVMSG/NOTICE target[,target] :text: 411 no target, 412 no text (NOTICE: silent)
void Server::relayMessage(Client &c, const Message &msg, bool notice)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		if (!notice)
			appendToOutbuf(c, serverMsg(c, "411", ":No recipient given (" + msg.command + ")"));
		return;
	}
	if (msg.params.size() < 2 || msg.params[1].empty())
	{
		if (!notice)
			appendToOutbuf(c, serverMsg(c, "412", ":No text to send"));
		return;
	}
	std::vector<std::string> targets = splitList(msg.params[0]);
	for (size_t i = 0; i < targets.size(); i++)
		relayTo(c, targets[i], msg, notice);
}

void Server::handlePrivmsg(Client &c, const Message &msg)
{
	relayMessage(c, msg, false);   // errors are sent
}

void Server::handleNotice(Client &c, const Message &msg)
{
	relayMessage(c, msg, true);    // same delivery, no error replies
}

// TOPIC #chan: view (anyone: channels are public) → 331 / 332;
// TOPIC #chan :text: set by a member (empty text clears it), TOPIC to every member
// (+t, operators only: step 30)
void Server::handleTopic(Client &c, const Message &msg)
{
	if (msg.params.empty() || msg.params[0].empty())
	{
		appendToOutbuf(c, serverMsg(c, "461", "TOPIC :Not enough parameters"));
		return;
	}
	std::map<std::string, Channel>::iterator it = _channels.find(lowercase(msg.params[0]));
	if (it == _channels.end())
		appendToOutbuf(c, serverMsg(c, "403", msg.params[0] + " :No such channel"));
	else if (msg.params.size() < 2 && it->second.topic.empty())
		appendToOutbuf(c, serverMsg(c, "331", it->second.name + " :No topic is set"));
	else if (msg.params.size() < 2)
		appendToOutbuf(c, serverMsg(c, "332", it->second.name + " :" + it->second.topic));
	else if (!it->second.members.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "442", it->second.name + " :You're not on that channel"));
	else if (it->second.topicOps && !it->second.ops.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "482", it->second.name + " :You're not channel operator"));
	else
	{
		it->second.topic = msg.params[1];
		sendToChannel(it->second, ":" + userPrefix(c) + " TOPIC " + it->second.name + " :"
			+ it->second.topic, -1);
	}
}

// INVITE nick #chan: a member invites a registered user who is not in the channel
// (+i: operators only); the target goes on the invite list; 341 to the inviter,
// INVITE to the target only
void Server::handleInvite(Client &c, const Message &msg)
{
	if (msg.params.size() < 2)
	{
		appendToOutbuf(c, serverMsg(c, "461", "INVITE :Not enough parameters"));
		return;
	}
	Client *to = findNick(msg.params[0]);
	std::map<std::string, Channel>::iterator it = _channels.find(lowercase(msg.params[1]));
	if (!to)
		appendToOutbuf(c, serverMsg(c, "401", msg.params[0] + " :No such nick/channel"));
	else if (it == _channels.end())
		appendToOutbuf(c, serverMsg(c, "403", msg.params[1] + " :No such channel"));
	else if (!it->second.members.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "442", it->second.name + " :You're not on that channel"));
	else if (it->second.inviteOnly && !it->second.ops.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "482", it->second.name + " :You're not channel operator"));
	else if (it->second.members.count(to->fd))
		appendToOutbuf(c, serverMsg(c, "443", to->nickname + " " + it->second.name
			+ " :is already on channel"));
	else
	{
		it->second.invited.insert(to->fd);
		appendToOutbuf(c, serverMsg(c, "341", to->nickname + " " + it->second.name));
		appendToOutbuf(*to, ":" + userPrefix(c) + " INVITE " + to->nickname + " " + it->second.name);
	}
}

// the member of ch with this nickname (case-insensitive), or -1
int Server::memberByNick(const Channel &ch, const std::string &nick)
{
	for (std::set<int>::const_iterator it = ch.members.begin(); it != ch.members.end(); ++it)
		if (sameNick(_clients[*it].nickname, nick))
			return (*it);
	return (-1);
}

// KICK #chan nick [:reason]: an operator ejects one member; KICK to every member, the
// kicked one included (default reason: the kicker's nick), then it leaves the channel
void Server::handleKick(Client &c, const Message &msg)
{
	if (msg.params.size() < 2)
	{
		appendToOutbuf(c, serverMsg(c, "461", "KICK :Not enough parameters"));
		return;
	}
	std::map<std::string, Channel>::iterator it = _channels.find(lowercase(msg.params[0]));
	if (it == _channels.end())
	{
		appendToOutbuf(c, serverMsg(c, "403", msg.params[0] + " :No such channel"));
		return;
	}
	Channel &ch = it->second;
	int target = memberByNick(ch, msg.params[1]);
	if (!ch.members.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "442", ch.name + " :You're not on that channel"));
	else if (!ch.ops.count(c.fd))
		appendToOutbuf(c, serverMsg(c, "482", ch.name + " :You're not channel operator"));
	else if (target == -1)
		appendToOutbuf(c, serverMsg(c, "441", msg.params[1] + " " + ch.name + " :They aren't on that channel"));
	else
	{
		std::string reason = msg.params.size() > 2 ? msg.params[2] : c.nickname;
		sendToChannel(ch, ":" + userPrefix(c) + " KICK " + ch.name + " " + _clients[target].nickname
			+ " :" + reason, -1);
		ch.members.erase(target);
		ch.ops.erase(target);
		if (ch.members.empty())
			_channels.erase(it);
	}
}
