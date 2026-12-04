// Unit test for parseMessage (not part of the server).
// Built and run by tests/chat_test.sh. Each case: input line -> expected
// "COMMAND [param1] [param2] ..." or "false" when parseMessage rejects the line.

#include "../Message.hpp"
#include <iostream>
#include <string>

static int g_fail = 0;

static std::string render(const std::string &line)
{
	Message m;
	if (!parseMessage(line, m))
		return ("false");
	std::string s = m.command;
	for (size_t i = 0; i < m.params.size(); i++)
		s += " [" + m.params[i] + "]";
	return (s);
}

static void expect(const std::string &line, const std::string &want)
{
	std::string got = render(line);
	if (got == want)
		std::cout << "PASS parse \"" << line << "\"" << std::endl;
	else
	{
		std::cout << "FAIL parse \"" << line << "\"" << std::endl
			<< "  want: " << want << std::endl
			<< "  got:  " << got << std::endl;
		g_fail++;
	}
}

int main()
{
	// registration, as irssi sends it
	expect("CAP LS 302", "CAP [LS] [302]");
	expect("CAP END", "CAP [END]");
	expect("PASS secret", "PASS [secret]");
	expect("NICK bob", "NICK [bob]");
	expect("USER bob bob localhost :Bob Smith", "USER [bob] [bob] [localhost] [Bob Smith]");
	expect("USER bob 0 * :Bob", "USER [bob] [0] [*] [Bob]");
	expect("PING :ircserv", "PING [ircserv]");
	expect("PING 1700000000", "PING [1700000000]");
	expect("QUIT", "QUIT");
	expect("QUIT :Gone to lunch", "QUIT [Gone to lunch]");

	// channels and messages
	expect("JOIN #chat", "JOIN [#chat]");
	expect("JOIN #a,#b key1,key2", "JOIN [#a,#b] [key1,key2]");
	expect("PART #chat :see you", "PART [#chat] [see you]");
	expect("PRIVMSG #chat :hello there", "PRIVMSG [#chat] [hello there]");
	expect("PRIVMSG bob :hi :) how are you?", "PRIVMSG [bob] [hi :) how are you?]");
	expect("NOTICE bob :ping", "NOTICE [bob] [ping]");
	expect("PRIVMSG #chat hello", "PRIVMSG [#chat] [hello]");          // one-word text, no colon
	expect("PRIVMSG #chat :h\xc3\xa9llo \xc3\xbcnicode", "PRIVMSG [#chat] [h\xc3\xa9llo \xc3\xbcnicode]");

	// operator commands
	expect("KICK #chat bob :bye bye", "KICK [#chat] [bob] [bye bye]");
	expect("KICK #chat bob", "KICK [#chat] [bob]");
	expect("INVITE bob #chat", "INVITE [bob] [#chat]");
	expect("TOPIC #chat", "TOPIC [#chat]");
	expect("TOPIC #chat :new topic here", "TOPIC [#chat] [new topic here]");
	expect("TOPIC #chat :", "TOPIC [#chat] []");                       // empty trailing = clear topic
	expect("MODE #chat", "MODE [#chat]");
	expect("MODE #chat +i", "MODE [#chat] [+i]");
	expect("MODE #chat +kl secret 10", "MODE [#chat] [+kl] [secret] [10]");
	expect("MODE #chat -o+t bob", "MODE [#chat] [-o+t] [bob]");
	expect("MODE bob +i", "MODE [bob] [+i]");

	// case: only the command is uppercased
	expect("privmsg #Chat :Hello", "PRIVMSG [#Chat] [Hello]");
	expect("PrIvMsG Bob :MiXeD", "PRIVMSG [Bob] [MiXeD]");

	// prefix: skipped, never stored
	expect(":alice PRIVMSG bob :hi", "PRIVMSG [bob] [hi]");
	expect(":alice!a@host NICK bob", "NICK [bob]");
	expect(":alice", "false");
	expect(":alice   ", "false");
	expect(":", "false");

	// spaces
	expect("MODE #c  +k   key", "MODE [#c] [+k] [key]");
	expect("   NICK bob", "NICK [bob]");
	expect("NICK bob   ", "NICK [bob]");
	expect("PRIVMSG #c :  spaced  out  ", "PRIVMSG [#c] [  spaced  out  ]");   // trailing keeps spaces
	expect("NICK\tbob", "NICK\tBOB");                                   // only ' ' separates

	// colons
	expect("TOPIC #c ::-)", "TOPIC [#c] [:-)]");                        // only the first ':' is removed
	expect("MODE #c +k a:b", "MODE [#c] [+k] [a:b]");                  // ':' inside a middle param is plain
	expect("PRIVMSG #c ::", "PRIVMSG [#c] [:]");
	expect("NICK :", "NICK []");
	expect("NICK :bob", "NICK [bob]");

	// empty lines
	expect("", "false");
	expect(" ", "false");
	expect("     ", "false");

	// 15 params max: the 15th takes the rest of the line
	expect("CMD 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15",
		"CMD [1] [2] [3] [4] [5] [6] [7] [8] [9] [10] [11] [12] [13] [14] [15]");
	expect("CMD 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17",
		"CMD [1] [2] [3] [4] [5] [6] [7] [8] [9] [10] [11] [12] [13] [14] [15 16 17]");
	expect("CMD 1 2 3 4 5 6 7 8 9 10 11 12 13 14 :last one",
		"CMD [1] [2] [3] [4] [5] [6] [7] [8] [9] [10] [11] [12] [13] [14] [last one]");
	expect("CMD 1 2 3 4 5 6 7 8 9 10 11 12 13 :x y",
		"CMD [1] [2] [3] [4] [5] [6] [7] [8] [9] [10] [11] [12] [13] [x y]");

	// numeric and unknown commands are still parsed (dispatch decides)
	expect("001 bob :Welcome", "001 [bob] [Welcome]");
	expect("FOO", "FOO");
	expect("@tag=1 PRIVMSG #c :x", "@TAG=1 [PRIVMSG] [#c] [x]");       // tags not supported: 421 later

	return (g_fail != 0);
}
