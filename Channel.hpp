#ifndef CHANNEL_HPP
# define CHANNEL_HPP

# include <set>
# include <string>

// one channel; members are client fds (keys of Server::_clients); modes set by MODE
struct Channel
{
	Channel() : inviteOnly(false), topicOps(false), limit(0) {}   // C++98: not zeroed otherwise
	std::string name;       // as first written, e.g. "#Chat"
	std::set<int> members;
	std::set<int> ops;      // channel operators: '@' in NAMES
	std::string topic;      // empty: none (set or cleared by TOPIC)
	bool inviteOnly;        // +i
	bool topicOps;          // +t: only operators may set the topic
	std::string key;        // +k, empty: none
	size_t limit;           // +l, 0: none
	std::set<int> invited;  // fds invited by INVITE; a JOIN uses the invite up
};

#endif
