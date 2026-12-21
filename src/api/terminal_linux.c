#define _GNU_SOURCE
#include "headless/terminal.h"
#include "api.h"
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define LINK "Anvil.LinuxTerminal"
typedef struct {
  int fd;
  pid_t pid;
  bool full, starting;
  size_t sent, pending;
  char id[33];
  AnvilTerminalWelcome welcome;
} Link;

/* A PID alone can name a different process after a reboot or after wraparound. */
static int identity(lua_State *L) {
  int pid = luaL_checkinteger(L, 1);
  char path[64], line[4096], boot[37] = {0};
  if (pid <= 0) return 0;
  snprintf(path, sizeof(path), "/proc/%d/stat", pid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    if (errno != ENOENT) return 0;
    lua_pushboolean(L, false); return 1;
  }
  ssize_t n = read(fd, line, sizeof(line) - 1);
  close(fd);
  if (n <= 0) return 0;
  line[n] = 0;
  char *p = strrchr(line, ')');
  if (!p || p[1] != ' ') return 0;
  p += 2;
  if (*p == 'Z') { waitpid(pid, NULL, WNOHANG); lua_pushboolean(L, false); return 1; }
  for (int field = 3; field < 22; field++) {
    p = strchr(p, ' ');
    if (!p) return 0;
    p++;
  }
  p[strcspn(p, " ")] = 0;
  fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return 0;
  n = read(fd, boot, 36);
  close(fd);
  if (n != 36) return 0;
  lua_pushfstring(L, "%s:%s", boot, p);
  return 1;
}

static int launch(lua_State *L, int fd, const char *id, AnvilTerminalSize size, pid_t *pid) {
  char cols[12], rows[12];
  snprintf(cols, sizeof(cols), "%u", size.cols);
  snprintf(rows, sizeof(rows), "%u", size.rows);
  lua_getglobal(L, "DATADIR");
  char *argv[] = {"anvil", "--terminal-session", (char *)id, (char *)luaL_checkstring(L, 8),
    (char *)luaL_checkstring(L, 9), (char *)luaL_checkstring(L, 10), (char *)luaL_checkstring(L, 11),
    cols, rows, (char *)luaL_checkstring(L, -1), NULL};
  posix_spawn_file_actions_t files;
  int err = posix_spawn_file_actions_init(&files);
  if (err) return err;
  err = posix_spawn_file_actions_adddup2(&files, fd, 3);
  if (!err) err = posix_spawn_file_actions_addclosefrom_np(&files, 4);
  for (int i = 0; i <= 2 && !err; i++)
    err = posix_spawn_file_actions_addopen(&files, i, "/dev/null", O_RDWR, 0);
  posix_spawnattr_t attr;
  if (!err && !(err = posix_spawnattr_init(&attr))) {
    err = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
    if (!err) err = posix_spawn(pid, "/proc/self/exe", &files, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
  }
  posix_spawn_file_actions_destroy(&files);
  lua_pop(L, 1);
  return err;
}

static int open_link(lua_State *L, bool start) {
  const char *id = luaL_checkstring(L, 1);
  luaL_argcheck(L, strlen(id) == 32 && strspn(id, "0123456789abcdef") == 32, 1, "Invalid session ID");
  LinuxAttach hello = {.size = {luaL_checkinteger(L, 2), luaL_checkinteger(L, 3),
                               luaL_checkinteger(L, 4), luaL_checkinteger(L, 5)}};
  const char *name = luaL_optstring(L, 6, "");
  snprintf(hello.client.name, sizeof(hello.client.name), "%s", name);
  hello.client.flags = lua_toboolean(L, 7) ? 0 : ANVIL_TERMINAL_VIEW_ONLY;
  hello.close_only = !start && lua_toboolean(L, 9);
  hello.preserve_grid = !start && lua_toboolean(L, 10);
  Link *link = lua_newuserdata(L, sizeof(*link));
  *link = (Link){.fd = -1, .full = !hello.client.flags, .starting = true};
  memcpy(link->id, id, sizeof(link->id));
  luaL_setmetatable(L, LINK);
  int type = SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK;
  if (start) {
    int pair[2];
    if (socketpair(AF_UNIX, type, 0, pair)) return luaL_error(L, "Cannot create a Terminal socket");
    link->fd = pair[0];
    int err = launch(L, pair[1], id, hello.size, &link->pid);
    close(pair[1]);
    if (err) return luaL_error(L, "Cannot start the Terminal host: %s", strerror(err));
  } else {
    struct sockaddr_un a;
    socklen_t len = linux_terminal_address(&a, id);
    link->pid = luaL_checkinteger(L, 8);
    link->fd = socket(AF_UNIX, type, 0);
    struct ucred peer;
    socklen_t size = sizeof(peer);
    if (link->fd < 0 || connect(link->fd, (struct sockaddr *)&a, len) ||
        getsockopt(link->fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) ||
        peer.uid != geteuid() || peer.pid != link->pid) {
      lua_pushnil(L); lua_pushliteral(L, "The Terminal host is unavailable"); return 2;
    }
  }
  if (send(link->fd, &hello, sizeof(hello), MSG_NOSIGNAL) != sizeof(hello)) {
    lua_pushnil(L); lua_pushliteral(L, "The Terminal host did not accept the connection"); return 2;
  }
  return 1;
}

static int start_link(lua_State *L) { return open_link(L, true); }
static int connect_link(lua_State *L) { return open_link(L, false); }

/* A Machine write is atomic from the caller's point of view. Retain one validated Lua string
   until every packet has gone out. Never ask the Client to repeat a partially sent batch. */
static void flush_link(lua_State *L, Link *link) {
  if (!link->pending) return;
  lua_getuservalue(L, 1);
  const char *data = lua_tostring(L, -1);
  for (int i = 0; i < 256 && link->sent < link->pending; i++) {
    AnvilIPCHeader h;
    memcpy(&h, data + link->sent, sizeof(h));
    size_t n = sizeof(h) + h.size;
    ssize_t sent = send(link->fd, data + link->sent, n, MSG_NOSIGNAL);
    if (sent < 0 && (errno == EAGAIN || errno == EINTR)) break;
    if (sent != (ssize_t)n) { close(link->fd); link->fd = -1; break; }
    link->sent += n;
  }
  lua_pop(L, 1);
  if (link->fd < 0 || link->sent == link->pending) {
    link->sent = link->pending = 0;
    lua_pushnil(L);
    lua_setuservalue(L, 1);
  }
}

static int status(lua_State *L) {
  Link *link = luaL_checkudata(L, 1, LINK);
  flush_link(L, link);
  AnvilTerminalWelcome *w = &link->welcome;
  if (link->starting && link->fd >= 0) {
    ssize_t n = recv(link->fd, w, sizeof(*w), MSG_TRUNC);
    if (n == sizeof(*w) && w->host_pid == (unsigned)link->pid) link->starting = false;
    else if (n >= 0 || errno != EAGAIN) { close(link->fd); link->fd = -1; }
  }
  lua_pushstring(L, link->fd < 0 ? "closed" : link->starting ? "connecting" : "open");
  lua_newtable(L);
  if (!link->starting) {
    lua_pushstring(L, link->id); lua_setfield(L, -2, "session_id");
    lua_pushinteger(L, link->pid); lua_setfield(L, -2, "host_pid");
    lua_pushinteger(L, w->shell_pid); lua_setfield(L, -2, "shell_pid");
    lua_pushinteger(L, w->size.cols); lua_setfield(L, -2, "cols");
    lua_pushinteger(L, w->size.rows); lua_setfield(L, -2, "rows");
    lua_pushinteger(L, w->size.cell_width); lua_setfield(L, -2, "cell_width");
    lua_pushinteger(L, w->size.cell_height); lua_setfield(L, -2, "cell_height");
  } else if (link->fd < 0 && link->pid > 0) waitpid(link->pid, NULL, WNOHANG);
  return 2;
}

static int read_link(lua_State *L) {
  Link *link = luaL_checkudata(L, 1, LINK);
  size_t max = luaL_checkinteger(L, 2);
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t used = 0;
  while (link->fd >= 0 && used + sizeof(AnvilIPCHeader) + ANVIL_TERMINAL_MAX_PAYLOAD <= max) {
    uint8_t bytes[sizeof(AnvilIPCHeader) + ANVIL_TERMINAL_MAX_PAYLOAD];
    ssize_t n = recv(link->fd, bytes, sizeof(bytes), MSG_TRUNC);
    if (n < 0 && errno == EAGAIN) break;
    if (n <= 0 || n > (ssize_t)sizeof(bytes)) { close(link->fd); link->fd = -1; break; }
    luaL_addlstring(&b, (char *)bytes, n);
    used += n;
  }
  luaL_pushresult(&b);
  if (!used && link->fd < 0) lua_pushnil(L);
  return 1;
}

static int write_link(lua_State *L) {
  Link *link = luaL_checkudata(L, 1, LINK);
  size_t length;
  const char *data = luaL_checklstring(L, 2, &length);
  for (size_t at = 0; at < length;) {
    AnvilIPCHeader h;
    if (length - at < sizeof(h)) goto invalid;
    memcpy(&h, data + at, sizeof(h));
    if (h.version != ANVIL_TERMINAL_PROTOCOL_VERSION || h.size > ANVIL_TERMINAL_MAX_PAYLOAD ||
        h.size > length - at - sizeof(h)) goto invalid;
    switch (h.type) {
      case ANVIL_TERMINAL_DETACH: break;
      case ANVIL_TERMINAL_INPUT: case ANVIL_TERMINAL_RESIZE: case ANVIL_TERMINAL_TAKE:
      case ANVIL_TERMINAL_CLEAR: case ANVIL_TERMINAL_CLOSE: case ANVIL_TERMINAL_END:
        if (!link->full) goto invalid;
        break;
      default: goto invalid;
    }
    at += sizeof(h) + h.size;
  }
  if (length > 2 * 1024 * 1024) goto invalid;
  if (link->pending) {
    lua_pushboolean(L, false); lua_pushliteral(L, "full"); return 2;
  }
  if (length) {
    link->pending = length;
    lua_pushvalue(L, 2);
    lua_setuservalue(L, 1);
    flush_link(L, link);
  }
  if (link->fd < 0) {
    lua_pushboolean(L, false); lua_pushliteral(L, "closed"); return 2;
  }
  lua_pushboolean(L, true); return 1;
invalid:
  lua_pushboolean(L, false); lua_pushliteral(L, "invalid"); return 2;
}

static int close_link(lua_State *L) {
  Link *link = luaL_checkudata(L, 1, LINK);
  if (link->fd >= 0) {
    if (link->pending && lua_toboolean(L, 3)) {
      flush_link(L, link);
      if (link->pending) { lua_pushboolean(L, false); return 1; }
    }
    if (link->full && lua_toboolean(L, 2)) {
      AnvilIPCHeader h = {0, ANVIL_TERMINAL_CLOSE, ANVIL_TERMINAL_PROTOCOL_VERSION};
      send(link->fd, &h, sizeof(h), MSG_NOSIGNAL);
    }
    close(link->fd); link->fd = -1;
  }
  lua_pushboolean(L, true); return 1;
}

int luaopen_linux_terminal(lua_State *L) {
  static const luaL_Reg methods[] = {{"status", status}, {"read", read_link}, {"write", write_link},
    {"close", close_link}, {"__gc", close_link}, {NULL, NULL}};
  static const luaL_Reg lib[] = {{"launch", start_link}, {"connect", connect_link}, {"identity", identity}, {NULL, NULL}};
  luaL_newmetatable(L, LINK);
  luaL_setfuncs(L, methods, 0);
  lua_pushvalue(L, -1); lua_setfield(L, -2, "__index");
  lua_pop(L, 1);
  luaL_newlib(L, lib);
  return 1;
}
