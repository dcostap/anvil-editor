/* One host, a real interactive PTY, and two short-lived clients. No Anvil state. */
#define _GNU_SOURCE
#include <ghostty/vt.h>
#include <poll.h>
#include <pty.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/pidfd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)
enum { CAPACITY = 8192, SNAPSHOT_LIMIT = 128 * 1024 };

static void wait_clean(pid_t pid) {
  int status;
  CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static void check_peer(int socket, pid_t pid) {
  struct ucred peer;
  socklen_t len = sizeof(peer);
  CHECK(!getsockopt(socket, SOL_SOCKET, SO_PEERCRED, &peer, &len));
  CHECK(peer.pid == pid && peer.uid == geteuid());
}

static void expect(int socket, const char *one, const char *two) {
  uint8_t bytes[SNAPSHOT_LIMIT];
  ssize_t n = recv(socket, bytes, sizeof(bytes), MSG_TRUNC);
  CHECK(n > 0 && n <= SNAPSHOT_LIMIT);
  GhosttySnapshotDecoder decoder;
  GhosttyTerminal vt;
  CHECK(ghostty_snapshot_decoder_new_buf(NULL, &decoder, bytes, n) == GHOSTTY_SUCCESS);
  CHECK(ghostty_snapshot_decoder_decode(decoder, &vt) == GHOSTTY_SUCCESS);
  ghostty_snapshot_decoder_free(decoder);
  GhosttyFormatter fmt;
  CHECK(ghostty_formatter_terminal_new(NULL, &fmt, vt) == GHOSTTY_SUCCESS);
  GhosttyFormatterFormat plain = GHOSTTY_FORMATTER_FORMAT_PLAIN;
  CHECK(ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_EMIT, &plain) == GHOSTTY_SUCCESS);
  char text[CAPACITY];
  size_t len;
  CHECK(ghostty_formatter_format_buf(fmt, (uint8_t *)text, sizeof(text) - 1, &len) == GHOSTTY_SUCCESS);
  ghostty_formatter_free(fmt);
  ghostty_terminal_free(vt);
  text[len] = 0;
  if (!strstr(text, one) || !strstr(text, two)) {
    fprintf(stderr, "expected '%s' and '%s' in the decoded screen\n", one, two);
    exit(1);
  }
}

static void client(const struct sockaddr_un *address, socklen_t size, pid_t shell, int phase) {
  int fd = socket(AF_UNIX, SOCK_SEQPACKET, 0);
  CHECK(fd >= 0 && !connect(fd, (const struct sockaddr *)address, size));
  check_peer(fd, getppid());
  char marker[80];
  snprintf(marker, sizeof(marker), "first:%d", shell);
  if (phase == 2) expect(fd, marker, "detached:ready");
  CHECK(send(fd, &phase, sizeof(phase), MSG_NOSIGNAL) == sizeof(phase));
  if (phase == 1) expect(fd, marker, "24 80");
  else {
    snprintf(marker, sizeof(marker), "again:%d:kept:ready", shell);
    expect(fd, marker, "37 115");
  }
  close(fd);
  _exit(0);
}

typedef struct { uint8_t bytes[SNAPSHOT_LIMIT]; size_t len; } Packet;

static bool append(void *ctx, const uint8_t *bytes, size_t len) {
  Packet *packet = ctx;
  if (len > sizeof(packet->bytes) - packet->len) return false;
  memcpy(packet->bytes + packet->len, bytes, len);
  packet->len += len;
  return true;
}

static void snapshot(GhosttyTerminal vt, int fd) {
  Packet packet = {.len = 0};
  CHECK(ghostty_snapshot_encode(vt, (GhosttyWriter){append, &packet}) == GHOSTTY_SUCCESS);
  CHECK(send(fd, packet.bytes, packet.len, MSG_NOSIGNAL) == (ssize_t)packet.len);
}

/* A reset and newline end each test reply. Neither sequence appears in the echoed command. */
static void command(int master, GhosttyTerminal vt, const char *input) {
  CHECK(write(master, input, strlen(input)) == (ssize_t)strlen(input));
  char bytes[CAPACITY] = {0};
  size_t used = 0;
  while (!strstr(bytes, "\033[0m\r\n")) {
    ssize_t n = read(master, bytes + used, sizeof(bytes) - 1 - used);
    CHECK(n > 0);
    ghostty_terminal_vt_write(vt, (const uint8_t *)bytes + used, n);
    used += n;
  }
}

int main(void) {
  alarm(20);
  struct winsize size = {.ws_row = 24, .ws_col = 80};
  int master;
  pid_t shell = forkpty(&master, NULL, NULL, &size);
  CHECK(shell >= 0);
  if (!shell) {
    char *env[] = {"TERM=dumb", "PATH=/usr/bin:/bin", "HOME=/nonexistent", "HISTFILE=/dev/null", "PS1=", NULL};
    execle("/bin/bash", "bash", "--noprofile", "--norc", "--noediting", "-i", NULL, env);
    _exit(127);
  }
  int pidfd = pidfd_open(shell, 0);
  CHECK(pidfd >= 0);
  GhosttyTerminal vt;
  CHECK(ghostty_terminal_new(NULL, &vt, size.ws_col, size.ws_row) == GHOSTTY_SUCCESS);
  int listener = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  /* Abstract address for this test only. Accept only the expected child. */
  int n = snprintf(address.sun_path + 1, sizeof(address.sun_path) - 1, "anvil-pty-probe-%d", getpid());
  socklen_t length = offsetof(struct sockaddr_un, sun_path) + 1 + n;
  CHECK(listener >= 0 && !bind(listener, (struct sockaddr *)&address, length) && !listen(listener, 1));
  for (int phase = 1; phase <= 2; phase++) {
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
      close(listener); close(master); close(pidfd);
      client(&address, length, shell, phase);
    }
    int fd = accept(listener, NULL, NULL);
    CHECK(fd >= 0);
    check_peer(fd, pid);
    if (phase == 2) snapshot(vt, fd);
    int request;
    CHECK(recv(fd, &request, sizeof(request), MSG_TRUNC) == sizeof(request) && request == phase);
    if (phase == 1) {
      command(master, vt, "stty -echo; v=kept; stty size; printf '\\033[32mfirst:%s\\033[0m\\n' $$; "
                          "read -r word; printf 'detached:%s\\033[0m\\n' \"$word\"\n");
    } else {
      size.ws_row = 37; size.ws_col = 115;
      CHECK(!ioctl(master, TIOCSWINSZ, &size));
      CHECK(ghostty_terminal_resize(vt, size.ws_col, size.ws_row, 8, 16) == GHOSTTY_SUCCESS);
      command(master, vt, "stty size; printf 'again:%s:%s:%s\\033[0m\\n' $$ \"$v\" \"$word\"\n");
    }
    snapshot(vt, fd);
    wait_clean(pid);
    close(fd);
    if (phase == 1) command(master, vt, "ready\n");
  }
  CHECK(write(master, "exit 0\n", 7) == 7);
  struct pollfd exited = {.fd = pidfd, .events = POLLIN};
  CHECK(poll(&exited, 1, 5000) == 1 && (exited.revents & POLLIN));
  wait_clean(shell);
  close(master); close(pidfd); close(listener);
  ghostty_terminal_free(vt);
  puts("PTY, peer identity, detach, Ghostty replay, Bash state, resize, pidfd exit: pass");
}
