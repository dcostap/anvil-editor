#ifndef ANVIL_LINUX_TERMINAL_H
#define ANVIL_LINUX_TERMINAL_H

#include <sys/un.h>
#include <sys/socket.h>
#include <stddef.h>
#include "terminal_protocol.h"

/* Private Linux host handshake. The stream after Welcome uses the shared Terminal protocol. */
typedef struct {
  AnvilTerminalSize size;
  AnvilTerminalClientInfo client;
  bool close_only, preserve_grid;
} LinuxAttach;

socklen_t linux_terminal_address(struct sockaddr_un *address, const char *id);
int linux_terminal_main(int argc, char **argv);
#endif
