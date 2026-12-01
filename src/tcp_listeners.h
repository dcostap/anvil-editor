#ifndef ANVIL_TCP_LISTENERS_H
#define ANVIL_TCP_LISTENERS_H

/* Tells if a TCP listener of this PC holds `port` on any IPv4 or IPv6 address. Windows lets a socket bind
 * 127.0.0.1 while another program listens on 0.0.0.0 with the same port, and then the new socket takes that
 * program's local connections. A bind alone cannot find this case. Returns 1 for yes, 0 for no, and -1 when this
 * PC cannot tell. This file has no Lua headers. */
int anvil_tcp_port_listening(unsigned short port);

#endif
