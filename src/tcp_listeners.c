#include "tcp_listeners.h"

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <stdlib.h>

/* Returns 1 when the listener table of `family` has `port`, 0 when not, and -1 on an error. */
static int family_listening(ULONG family, unsigned short port) {
  DWORD size = 0;
  void *table = NULL;
  DWORD rc = ERROR_INSUFFICIENT_BUFFER;
  /* The table can grow between the size query and the read. */
  for (int attempt = 0; attempt < 4 && rc == ERROR_INSUFFICIENT_BUFFER; attempt++) {
    free(table);
    table = size ? malloc(size) : NULL;
    if (size && !table) return -1;
    rc = GetExtendedTcpTable(table, &size, FALSE, family, TCP_TABLE_OWNER_PID_LISTENER, 0);
  }
  if (rc != NO_ERROR) {
    free(table);
    return -1;
  }
  int found = 0;
  if (family == AF_INET) {
    MIB_TCPTABLE_OWNER_PID *rows = table;
    for (DWORD i = 0; i < rows->dwNumEntries && !found; i++)
      found = ntohs((u_short)rows->table[i].dwLocalPort) == port;
  } else {
    MIB_TCP6TABLE_OWNER_PID *rows = table;
    for (DWORD i = 0; i < rows->dwNumEntries && !found; i++)
      found = ntohs((u_short)rows->table[i].dwLocalPort) == port;
  }
  free(table);
  return found;
}

int anvil_tcp_port_listening(unsigned short port) {
  int v4 = family_listening(AF_INET, port);
  if (v4 == 1) return 1;
  int v6 = family_listening(AF_INET6, port);
  if (v6 == 1) return 1;
  return v4 == 0 && v6 == 0 ? 0 : -1;
}
#else
/* Other systems refuse such a bind, so the bind itself is the check. */
int anvil_tcp_port_listening(unsigned short port) {
  (void)port;
  return -1;
}
#endif
