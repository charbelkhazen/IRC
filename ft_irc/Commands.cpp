#include "Server.hpp"
#include "Message.hpp"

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
