#include <iostream>
#include <string>
#include <exception>
#include <csignal>
#include "Server.hpp"

// set by SIGINT/SIGQUIT; the main loop checks it so the cleanup runs
volatile sig_atomic_t g_stop = 0;
void onSignal(int) { g_stop = 1; }

// digits only, 1..65535
bool isValidPort(const std::string &s)
{
	if (s.empty() || s.size() > 5) return (false);
	int p = 0;
	for (size_t i = 0; i < s.size(); i++)
	{
		if (s[i] < '0' || s[i] > '9') return (false);
		p = p * 10 + (s[i] - '0');
	}
	return (p >= 1 && p <= 65535);
}

int main(int ac, char *av[])
{
	if (ac != 3 || !isValidPort(av[1]) || !*av[2])
	{ std::cerr << "Usage: ./ircserv <port> <password>" << std::endl; return (1); }

	signal(SIGINT, onSignal);    // Ctrl-C
	signal(SIGQUIT, onSignal);   // Ctrl-backslash

	try
	{
		Server server(av[1], av[2]);
		return (server.run());   // ~Server closes every fd on the way out
	}
	catch (const std::exception &e)
	{
		std::cerr << e.what() << std::endl;
		return (1);
	}
}
