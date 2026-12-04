#ifndef MESSAGE_HPP
# define MESSAGE_HPP

# include <string>
# include <vector>

// one IRC command line, split: "privmsg #chat :hello there"
//   -> command "PRIVMSG", params ["#chat", "hello there"]
struct Message
{
	std::string command;             // uppercased
	std::vector<std::string> params; // the trailing param (after " :") is the last one, spaces kept
};

// splits one line (already without \r\n) into msg; false if there is no command
bool parseMessage(const std::string &line, Message &msg);

#endif
