#include "Message.hpp"

#include <cctype>

#define MAX_PARAMS 15   // RFC 2812: the 15th param takes the rest of the line

static void skipSpaces(const std::string &s, std::string::size_type &i)
{
	while (i < s.size() && s[i] == ' ')
		i++;
}

// reads the next space-delimited word starting at i, advancing i past it
static std::string nextWord(const std::string &s, std::string::size_type &i)
{
	std::string::size_type start = i;
	while (i < s.size() && s[i] != ' ')
		i++;
	return (s.substr(start, i - start));
}

// [":" prefix] COMMAND [param]* [":" trailing]
// the prefix is skipped: only meaningful server-to-server, never trusted from a client
bool parseMessage(const std::string &line, Message &msg)
{
	msg = Message();
	std::string::size_type i = 0;
	skipSpaces(line, i);
	if (i < line.size() && line[i] == ':')
	{
		nextWord(line, i);
		skipSpaces(line, i);
	}
	msg.command = nextWord(line, i);
	if (msg.command.empty())
		return (false);                  // empty line, or prefix without a command
	for (std::string::size_type k = 0; k < msg.command.size(); k++)
		msg.command[k] = std::toupper(static_cast<unsigned char>(msg.command[k]));
	while (msg.params.size() < MAX_PARAMS)
	{
		skipSpaces(line, i);
		if (i >= line.size())
			break;
		if (line[i] == ':' || msg.params.size() == MAX_PARAMS - 1)
		{                                // trailing: rest of the line, spaces kept
			msg.params.push_back(line.substr(line[i] == ':' ? i + 1 : i));
			break;
		}
		msg.params.push_back(nextWord(line, i));
	}
	return (true);
}
