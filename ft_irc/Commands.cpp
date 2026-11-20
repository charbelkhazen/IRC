#include "Server.hpp"
#include "Message.hpp"

// one handler per command, registered in _handlers by the constructor

// capability negotiation: no IRCv3 capability is offered, so LS gets an empty
// list and END needs nothing; anything else is an invalid subcommand
void Server::handleCap(Client &c, const Message &msg)
{
	if (msg.params.empty())
		appendServerMsgToOutbuf(c, "461", "CAP :Not enough parameters");
	else if (msg.params[0] == "LS")
		appendServerMsgToOutbuf(c, "CAP", "LS :");
	else if (msg.params[0] != "END")
		appendServerMsgToOutbuf(c, "410", msg.params[0] + " :Invalid CAP command");
}
