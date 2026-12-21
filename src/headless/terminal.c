/* A host owns one PTY and screen, even when the Machine server restarts. */
#define _GNU_SOURCE
#include "terminal.h"
#include <ghostty/vt.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pty.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { MAX_CLIENTS = 8, QUEUE_LIMIT = 16 * 1024 * 1024 };
typedef struct { uint8_t *bytes; size_t start, end, capacity; } Queue;
typedef struct { int fd; bool ready, full; char name[64]; Queue output; } Client;
typedef struct {
  int master, controller;
  pid_t child;
  uint32_t generation;
  AnvilTerminalSize size;
  GhosttyTerminal model;
  Client clients[MAX_CLIENTS];
  Queue input;
  bool stop, started, busy, pi;
} Host;

socklen_t linux_terminal_address(struct sockaddr_un *a, const char *id) {
  *a = (struct sockaddr_un){.sun_family = AF_UNIX};
  int n = snprintf(a->sun_path + 1, sizeof(a->sun_path) - 1, "anvil.%u.%.32s", getuid(), id);
  return offsetof(struct sockaddr_un, sun_path) + 1 + n;
}

static bool append(Queue *q, const void *bytes, size_t n) {
  if (n > QUEUE_LIMIT - (q->end - q->start)) return false;
  if (q->end + n > q->capacity && q->start) {
    memmove(q->bytes, q->bytes + q->start, q->end - q->start);
    q->end -= q->start; q->start = 0;
  }
  if (q->end + n > q->capacity) {
    size_t cap = q->capacity ? q->capacity : 4096;
    while (cap < q->end + n) cap *= 2;
    void *next = realloc(q->bytes, cap);
    if (!next) return false;
    q->bytes = next; q->capacity = cap;
  }
  if (n) memcpy(q->bytes + q->end, bytes, n);
  q->end += n;
  return true;
}

static bool record(Client *c, uint16_t type, const void *data, size_t n) {
  AnvilIPCHeader header = {n, type, ANVIL_TERMINAL_PROTOCOL_VERSION};
  return append(&c->output, &header, sizeof(header)) && append(&c->output, data, n);
}

static bool flush(int fd, Queue *q, bool socket) {
  if (q->start == q->end) return true;
  size_t count = q->end - q->start;
  if (socket) {
    AnvilIPCHeader header;
    memcpy(&header, q->bytes + q->start, sizeof(header));
    count = sizeof(header) + header.size;
  }
  ssize_t n = write(fd, q->bytes + q->start, count);
  if (n < 0) return errno == EAGAIN || errno == EINTR;
  q->start += n;
  if (q->start == q->end) q->start = q->end = 0;
  return true;
}

static bool snapshot(void *ctx, const uint8_t *bytes, size_t len) {
  while (len) {
    size_t n = len < ANVIL_TERMINAL_MAX_PAYLOAD ? len : ANVIL_TERMINAL_MAX_PAYLOAD;
    if (!record(ctx, ANVIL_TERMINAL_REPLAY, bytes, n)) return false;
    bytes += n; len -= n;
  }
  return true;
}

static void detach(Host *h, int i) {
  Client *c = &h->clients[i];
  close(c->fd);
  free(c->output.bytes);
  *c = (Client){.fd = -1};
  if (h->controller == i) h->controller = -1;
}

static void roles(Host *h) {
  bool retry;
  do {
    retry = false;
    AnvilTerminalRole role = {.size = h->size};
    for (int i = 0; i < MAX_CLIENTS; i++) {
      Client *c = &h->clients[i];
      if (!c->ready) continue;
      role.clients++;
      if (h->controller < 0 && c->full) { h->controller = i; h->generation++; }
    }
    role.generation = h->generation;
    if (h->controller >= 0) memcpy(role.controller_name, h->clients[h->controller].name, sizeof(role.controller_name));
    for (int i = 0; i < MAX_CLIENTS; i++) {
      Client *c = &h->clients[i];
      role.controller = h->controller == i;
      if (c->ready && !record(c, ANVIL_TERMINAL_ROLE, &role, sizeof(role))) { detach(h, i); retry = true; }
    }
  } while (retry);
}

static bool resize(Host *h, AnvilTerminalSize size) {
  if (!size.cols || !size.rows || !size.cell_width || !size.cell_height ||
      size.cols > 2048 || size.rows > 2048 || (unsigned)size.cols * size.rows > 512 * 1024 ||
      size.cell_width > 65535 || size.cell_height > 65535) return false;
  struct winsize winsize = {.ws_row = size.rows, .ws_col = size.cols};
  if (ghostty_terminal_resize(h->model, size.cols, size.rows, size.cell_width, size.cell_height) != GHOSTTY_SUCCESS ||
      ioctl(h->master, TIOCSWINSZ, &winsize)) return false;
  h->size = size;
  return true;
}

static bool send_status(Host *h, Client *c) {
  AnvilTerminalStatus state = {.busy = h->busy || h->pi};
  if (h->pi) memcpy(state.agent_app, "pi", 3);
  return record(c, ANVIL_TERMINAL_STATUS, &state, sizeof(state));
}

static bool attach(Host *h, int i) {
  Client *c = &h->clients[i];
  LinuxAttach hello;
  if (recv(c->fd, &hello, sizeof(hello), MSG_TRUNC) != sizeof(hello)) return false;
  c->full = !(hello.client.flags & ANVIL_TERMINAL_VIEW_ONLY);
  if (hello.close_only && c->full) {
    for (int j = 0; j < MAX_CLIENTS; j++) if (h->clients[j].ready) return false;
    h->stop = true;
    return false;
  }
  memcpy(c->name, hello.client.name, sizeof(c->name) - 1);
  if (c->full && h->controller < 0 && !hello.preserve_grid && !resize(h, hello.size)) return false;
  AnvilTerminalWelcome welcome = {.host_pid = getpid(), .shell_pid = h->child, .size = h->size};
  if (send(c->fd, &welcome, sizeof(welcome), 0) != sizeof(welcome)) return false;
  h->started = true;
  c->ready = true;
  roles(h);
  if (!c->ready) return true;
  return ghostty_snapshot_encode(h->model, (GhosttyWriter){snapshot, c}) == GHOSTTY_SUCCESS &&
    record(c, ANVIL_TERMINAL_REPLAY_END, NULL, 0) && send_status(h, c);
}

static void output(Host *h, const uint8_t *data, size_t n) {
  ghostty_terminal_vt_write(h->model, data, n);
  for (int i = 0; i < MAX_CLIENTS; i++) {
    Client *c = &h->clients[i];
    if (c->ready && !record(c, ANVIL_TERMINAL_OUTPUT, data, n)) { detach(h, i); roles(h); }
  }
}

static bool receive(Host *h, int i) {
  Client *c = &h->clients[i];
  if (!c->ready) return attach(h, i);
  struct { AnvilIPCHeader header; uint8_t data[ANVIL_TERMINAL_MAX_PAYLOAD]; } msg;
  ssize_t n = recv(c->fd, &msg, sizeof(msg), MSG_TRUNC);
  if (n < (ssize_t)sizeof(msg.header) || n > (ssize_t)sizeof(msg) || !c->full ||
      msg.header.version != ANVIL_TERMINAL_PROTOCOL_VERSION || msg.header.size != n - sizeof(msg.header)) return false;
  switch (msg.header.type) {
    case ANVIL_TERMINAL_INPUT:
      return h->controller != i || append(&h->input, msg.data, msg.header.size);
    case ANVIL_TERMINAL_TAKE: {
      AnvilTerminalTake take;
      if (msg.header.size != sizeof(take)) return false;
      memcpy(&take, msg.data, sizeof(take));
      if (take.generation == h->generation && resize(h, take.size)) {
        h->controller = i;
        h->generation++;
      }
      roles(h);
      return true;
    }
    case ANVIL_TERMINAL_RESIZE: {
      AnvilTerminalSize size;
      if (msg.header.size != sizeof(size)) return false;
      memcpy(&size, msg.data, sizeof(size));
      if (h->controller == i && resize(h, size)) roles(h);
      return true;
    }
    case ANVIL_TERMINAL_CLEAR: {
      static const uint8_t clear[] = "\033[2J\033[3J\033[H";
      if (h->controller == i && !msg.header.size) output(h, clear, sizeof(clear) - 1);
      return true;
    }
    case ANVIL_TERMINAL_END:
    case ANVIL_TERMINAL_CLOSE:
      for (int j = 0; j < MAX_CLIENTS; j++) if (i != j && h->clients[j].ready) return false;
      h->stop = true;
      return false;
    default: return false;
  }
}

static void answer(GhosttyTerminal vt, void *ctx, const uint8_t *data, size_t length) {
  (void)vt;
  Host *h = ctx;
  if (h->controller < 0) append(&h->input, data, length);
}

static void run(Host *h, int listener) {
  while (!h->stop) {
    struct pollfd fds[MAX_CLIENTS + 2] = {{listener, POLLIN, 0}, {h->master, POLLIN, 0}};
    if (h->input.end) fds[1].events |= POLLOUT;
    for (int i = 0; i < MAX_CLIENTS; i++) {
      Client *c = &h->clients[i];
      fds[i+2] = (struct pollfd){c->fd, POLLIN | (c->output.end ? POLLOUT : 0), 0};
    }
    if (poll(fds, MAX_CLIENTS + 2, -1) < 0) { if (errno == EINTR) continue; break; }
    for (int i = 0; i < MAX_CLIENTS; i++) {
      Client *c = &h->clients[i];
      short events = fds[i+2].revents;
      if ((events & (POLLIN | POLLHUP | POLLERR) && !receive(h, i)) ||
          (events & POLLOUT && !flush(c->fd, &c->output, true))) {
        if (!h->started && i == 0) h->stop = true;
        detach(h, i); roles(h);
      }
    }
    pid_t foreground = tcgetpgrp(h->master);
    if (foreground > 0 && h->busy != (foreground != h->child)) {
      h->busy = foreground != h->child;
      for (int i = 0; i < MAX_CLIENTS; i++) {
        Client *c = &h->clients[i];
        if (c->ready && !send_status(h, c)) { detach(h, i); roles(h); }
      }
    }
    if (fds[1].revents & POLLOUT && !flush(h->master, &h->input, false)) break;
    if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
      uint8_t data[32768];
      ssize_t n = read(h->master, data, sizeof(data));
      if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
      if (n <= 0) break;
      output(h, data, n);
    }
    if (fds[0].revents & POLLIN) {
      int fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
      struct ucred peer;
      socklen_t len = sizeof(peer);
      if (fd >= 0 && !getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &len) && peer.uid == geteuid()) {
        for (int i = 0; i < MAX_CLIENTS; i++) if (h->clients[i].fd < 0) {
          h->clients[i].fd = fd; fd = -1; break;
        }
      }
      if (fd >= 0) close(fd);
    }
  }
}

/* Drain the last output and EXITED in order. A stalled Viewer must not keep the host alive. */
static void finish(Host *h) {
  int result;
  for (int i = 0; i < 50; i++) {
    if (waitpid(h->child, &result, WNOHANG) == h->child) goto exited;
    usleep(10000);
  }
  kill(-h->child, SIGKILL);
  if (waitpid(h->child, &result, 0) != h->child) return;
exited:
  if (h->stop) return;
  AnvilTerminalExited end = {WIFEXITED(result) ? WEXITSTATUS(result) : 128 + WTERMSIG(result)};
  struct pollfd fds[MAX_CLIENTS];
  for (int i = 0; i < MAX_CLIENTS; i++) {
    Client *c = &h->clients[i];
    bool send = c->ready && record(c, ANVIL_TERMINAL_EXITED, &end, sizeof(end));
    fds[i] = (struct pollfd){send ? c->fd : -1, POLLOUT, 0};
  }
  struct timespec start, now;
  clock_gettime(CLOCK_MONOTONIC, &start);
  while (poll(fds, MAX_CLIENTS, 250) > 0) {
    bool pending = false;
    for (int i = 0; i < MAX_CLIENTS; i++) {
      Queue *q = &h->clients[i].output;
      if (fds[i].revents && (!flush(fds[i].fd, q, true) || !q->end)) fds[i].fd = -1;
      pending |= fds[i].fd >= 0;
    }
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (!pending || now.tv_sec - start.tv_sec >= 5) break;
  }
}

/* The launcher passes the first connection as fd 3. No server sockets or files survive exec. */
int linux_terminal_main(int argc, char **argv) {
  if (argc != 10 || strlen(argv[2]) != 32 || strspn(argv[2], "0123456789abcdef") != 32 ||
      fcntl(3, F_SETFD, FD_CLOEXEC) < 0) return 1;
  signal(SIGPIPE, SIG_IGN);
  Host h = {.controller = -1, .pi = !strcmp(argv[5], "pi")};
  for (int i = 0; i < MAX_CLIENTS; ++i) h.clients[i].fd = i ? -1 : 3;
  int listener = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
  struct sockaddr_un address;
  socklen_t len = linux_terminal_address(&address, argv[2]);
  if (listener < 0 || bind(listener, (struct sockaddr *)&address, len) || listen(listener, MAX_CLIENTS)) return 1;
  struct winsize ws = {.ws_col = atoi(argv[7]), .ws_row = atoi(argv[8])};
  if (!ws.ws_col || !ws.ws_row || ws.ws_col > 2048 || ws.ws_row > 2048 ||
      (unsigned)ws.ws_col * ws.ws_row > 512 * 1024) return 1;
  if (chdir(argv[4])) return 1;
  int error[2];
  if (pipe2(error, O_CLOEXEC)) return 1;
  h.child = forkpty(&h.master, NULL, NULL, &ws);
  if (h.child < 0) return 1;
  if (!h.child) {
    signal(SIGPIPE, SIG_DFL);
    char pid[32];
    snprintf(pid, sizeof(pid), "%d", getppid());
    setenv("ANVIL_TERMINAL_HOST_PID", pid, 1);
    setenv("ANVIL_TERMINAL_ID", argv[2], 1);
    setenv("ANVIL_TERMINAL_PROJECT", argv[3], 1);
    setenv("ANVIL_TERMINAL_AGENT_REPORT", argv[6], 1);
    unsetenv("ANVIL_TERMINAL_AGENT_OWNER");
    setenv("TERM", "xterm-256color", 1);
    setenv("COLORTERM", "truecolor", 0);
    setenv("PI_PROGRAM_STATUS", "1", 0);
    setenv("PI_HYPERLINKS", "1", 0);
    setenv("PI_CLIPBOARD_OSC52", "1", 0);
    setenv("PI_IMAGE_PROTOCOL", "kitty", 0);
    char *options;
    if (asprintf(&options, "--require \"%s/tools/agent-sessions/pi.cjs\" %s", argv[9], getenv("NODE_OPTIONS") ?: "") > 0) {
      setenv("NODE_OPTIONS", options, 1);
      free(options);
    }
    /* Bun splits at whitespace even inside quotes. Don't break unrelated Bun commands. */
    if (!strpbrk(argv[9], " \t\n") &&
        asprintf(&options, "--preload=%s/tools/agent-sessions/pi.cjs %s", argv[9], getenv("BUN_OPTIONS") ?: "") > 0) {
      setenv("BUN_OPTIONS", options, 1);
      free(options);
    }
    execlp(argv[5], argv[5], (char *)NULL);
    if (write(error[1], "!", 1) < 0) _exit(127);
    _exit(127);
  }
  close(error[1]);
  char failed;
  if (read(error[0], &failed, 1) != 0) return 1;
  close(error[0]);
  if (fcntl(h.master, F_SETFL, O_NONBLOCK) < 0 ||
      ghostty_terminal_new(NULL, &h.model, ws.ws_col, ws.ws_row) != GHOSTTY_SUCCESS) return 1;
  bool fresh_line = false;
  size_t scrollback = 8 * 1024 * 1024;
  if (ghostty_terminal_set(h.model, GHOSTTY_TERMINAL_OPT_USERDATA, &h) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(h.model, GHOSTTY_TERMINAL_OPT_WRITE_PTY, answer) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(h.model, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &fresh_line) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(h.model, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollback) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(h.model, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT_FRESH_LINE_IN_SYNCHRONIZED_OUTPUT,
        &fresh_line) != GHOSTTY_SUCCESS) return 1;
  run(&h, listener);
  close(h.master);
  close(listener);
  finish(&h);
  ghostty_terminal_free(h.model);
  return 0;
}
