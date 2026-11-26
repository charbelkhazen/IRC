#ifndef CHANNEL_HPP
# define CHANNEL_HPP

# include <set>
# include <string>

// one channel; members are client fds (keys of Server::_clients);
// fields for keys, limits and invites arrive with the operator commands (Phase 5)
struct Channel
{
	std::string name;       // as first written, e.g. "#Chat"
	std::set<int> members;
	std::set<int> ops;      // channel operators: '@' in NAMES
	std::string topic;      // empty until TOPIC (Phase 5)
};

#endif
