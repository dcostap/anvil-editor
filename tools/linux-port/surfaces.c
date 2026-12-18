/* Headless two-Project experiment. One request grants one write to a reusable slot.
 * The shell reads it before sending the next request. No shared lock survives a crash. */
#define _GNU_SOURCE
#include "surface_protocol.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)
enum { CAPACITY = 3840 * 2160 * 4, SAMPLES = 100 };
typedef enum { FULL, COMMANDS, TILE } Mode;
typedef struct { AnvilSurfaceConfigure config; Mode mode; } Request;
typedef struct { uint16_t x, y, w, h; uint32_t color; } Rect;
typedef struct { int socket; pid_t pid; const void *slot; } Project;
typedef struct { float last_x, distance, click_x; } Receipt;

/* Test packets have two distinct fixed sizes. No event contains text or pointers. */
_Static_assert(sizeof(Request) < sizeof(AnvilSurfaceInput), "distinct probe messages");

static void paint(uint32_t *pixels, int width, Rect rect) {
  for (int y = rect.y; y < rect.y + rect.h; y++) {
    uint32_t *row = pixels + y * width + rect.x;
    for (int x = 0; x < rect.w; x++) row[x] = rect.color;
  }
}

static void produce(int socket, unsigned id) {
  void *slot = NULL;
  uint32_t generation = 0;
  union { Request frame; AnvilSurfaceInput input; } packet;
  Receipt receipt = {0};
  for (;;) {
    ssize_t n = recv(socket, &packet, sizeof(packet), MSG_TRUNC);
    if (!n) _exit(0);
    if (n == sizeof(AnvilSurfaceInput)) {
      SDL_Event *event = &packet.input.event;
      if (event->type == SDL_EVENT_MOUSE_MOTION) {
        receipt.last_x = event->motion.x;
        receipt.distance += event->motion.xrel;
      } else {
        CHECK(event->type == SDL_EVENT_MOUSE_BUTTON_DOWN);
        receipt.click_x = event->button.x;
        CHECK(send(socket, &receipt, sizeof(receipt), MSG_NOSIGNAL) == sizeof(receipt));
        receipt = (Receipt){0};
      }
      continue;
    }
    CHECK(n == sizeof(Request));
    Request request = packet.frame;
    AnvilSurfaceConfigure c = request.config;
    CHECK(c.pixel_w > 0 && c.pixel_h > 0 && c.pixel_w <= 3840 && c.pixel_h <= 2160);
    CHECK(c.pixel_w % 16 == 0 && c.pixel_h % 18 == 0);
    int fd = -1;
    if (!slot) {
      fd = memfd_create("anvil-probe", MFD_CLOEXEC | MFD_ALLOW_SEALING);
      CHECK(fd >= 0 && !ftruncate(fd, CAPACITY));
      CHECK(!fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL));
      slot = mmap(NULL, CAPACITY, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
      CHECK(slot != MAP_FAILED);
    }
    AnvilSurfaceFrame frame = {.kind = ANVIL_SURFACE_FRAME_SHARED_MEMORY, .generation = ++generation,
      .configuration = c.configuration, .pane_request = c.pane_request, .width = c.pixel_w, .height = c.pixel_h,
      .name = "slot-0"};
    uint32_t color = (id << 24) | generation;
    if (request.mode == TILE) {
      paint(slot, 60, (Rect){0, 0, 60, 60, color});
    } else {
      Rect *out = slot;
      for (int y = 0; y < c.pixel_h; y += 18) {
        for (int x = 0; x < c.pixel_w; x += 16) {
          Rect rect = {x, y, 16, 18, color ^ (unsigned)(x + y)};
          if (request.mode == FULL) paint(slot, c.pixel_w, rect);
          else *out++ = rect;
        }
      }
    }
    struct iovec payload = {&frame, sizeof(frame)};
    struct msghdr msg = {.msg_iov = &payload, .msg_iovlen = 1};
    char control[CMSG_SPACE(sizeof(int))] = {0};
    if (fd >= 0) {
      msg.msg_control = control;
      msg.msg_controllen = sizeof(control);
      struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
      header->cmsg_level = SOL_SOCKET;
      header->cmsg_type = SCM_RIGHTS;
      header->cmsg_len = CMSG_LEN(sizeof(fd));
      memcpy(CMSG_DATA(header), &fd, sizeof(fd));
    }
    CHECK(sendmsg(socket, &msg, MSG_NOSIGNAL) == sizeof(frame));
    if (fd >= 0) close(fd);
  }
}

static Project launch(unsigned id, int previous_socket) {
  int pair[2];
  CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair));
  pid_t pid = fork();
  CHECK(pid >= 0);
  if (!pid) {
    CHECK(!prctl(PR_SET_PDEATHSIG, SIGKILL));
    close(pair[0]);
    if (previous_socket >= 0) close(previous_socket);
    produce(pair[1], id);
    _exit(1);
  }
  close(pair[1]);
  return (Project){pair[0], pid, NULL};
}

static void request(Project *p, AnvilSurfaceConfigure c, Mode mode) {
  Request r = {c, mode};
  CHECK(send(p->socket, &r, sizeof(r), MSG_NOSIGNAL) == sizeof(r));
}

static AnvilSurfaceInput input(int x, bool click) {
  AnvilSurfaceConfigure config = {.origin_x = 17, .configuration = 1};
  AnvilSurfaceInput message = {.configuration = config.configuration};
  if (click) {
    message.event.type = SDL_EVENT_MOUSE_BUTTON_DOWN;
    message.event.button.x = x + config.origin_x;
  } else {
    message.event.type = SDL_EVENT_MOUSE_MOTION;
    message.event.motion.x = x + config.origin_x;
    message.event.motion.xrel = 1;
  }
  anvil_surface_translate_input(&config, &message.event);
  return message;
}

static bool offer(int socket, AnvilSurfaceInput message) {
  ssize_t n = send(socket, &message, sizeof(message), MSG_DONTWAIT | MSG_NOSIGNAL);
  if (n < 0 && errno == EAGAIN) return false;
  CHECK(n == sizeof(message));
  return true;
}

static void expect_click(int socket, int x) {
  struct pollfd ready = {.fd = socket, .events = POLLIN};
  CHECK(poll(&ready, 1, 5000) == 1);
  Receipt reply;
  CHECK(recv(socket, &reply, sizeof(reply), MSG_TRUNC) == sizeof(reply));
  CHECK(reply.click_x == x && reply.last_x == x && reply.distance == x);
}

static void stall(Project *active, Project *blocked) {
  CHECK(!kill(blocked->pid, SIGSTOP));
  int status;
  CHECK(waitpid(blocked->pid, &status, WUNTRACED) == blocked->pid && WIFSTOPPED(status));
  int budget = 8192;
  CHECK(!setsockopt(blocked->socket, SOL_SOCKET, SO_SNDBUF, &budget, sizeof(budget)));
  int sent = 0;
  AnvilSurfaceInput pending = {0};
  for (int x = 1; x <= 10000; x++) {
    AnvilSurfaceInput next = input(x, false);
    if (!pending.event.type && offer(blocked->socket, next)) { sent++; continue; }
    /* As in the shell, combine only adjacent motion in one configuration. */
    if (pending.event.type) {
      CHECK(pending.configuration == next.configuration);
      next.event.motion.xrel += pending.event.motion.xrel;
      next.event.motion.yrel += pending.event.motion.yrel;
    }
    pending = next;
  }
  CHECK(sent > 0 && sent < 10000);
  AnvilSurfaceInput click = input(10000, true);
  CHECK(offer(active->socket, input(1, false)) && offer(active->socket, input(1, true)));
  expect_click(active->socket, 1);
  CHECK(!kill(blocked->pid, SIGCONT));
  struct pollfd ready = {.fd = blocked->socket, .events = POLLOUT};
  CHECK(poll(&ready, 1, 5000) == 1);
  CHECK(offer(blocked->socket, pending));
  CHECK(offer(blocked->socket, click));
  expect_click(blocked->socket, 10000);
  printf("stalled peer: %d motion packets sent before backpressure, active peer responded, resumed click passed\n", sent);
}

static bool consume(Project *p, AnvilSurfaceConfigure wanted, Mode mode, uint32_t *held) {
  AnvilSurfaceFrame frame;
  struct iovec payload = {&frame, sizeof(frame)};
  char control[CMSG_SPACE(sizeof(int))];
  struct msghdr msg = {.msg_iov = &payload, .msg_iovlen = 1,
    .msg_control = control, .msg_controllen = sizeof(control)};
  CHECK(recvmsg(p->socket, &msg, MSG_CMSG_CLOEXEC) == sizeof(frame));
  CHECK(!(msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)));
  struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
  if (!p->slot) {
    CHECK(header && header->cmsg_level == SOL_SOCKET && header->cmsg_type == SCM_RIGHTS);
    CHECK(header->cmsg_len == CMSG_LEN(sizeof(int)));
    int fd;
    memcpy(&fd, CMSG_DATA(header), sizeof(fd));
    CHECK(fcntl(fd, F_GET_SEALS) == (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL));
    CHECK(lseek(fd, 0, SEEK_END) == CAPACITY);
    p->slot = mmap(NULL, CAPACITY, PROT_READ, MAP_SHARED, fd, 0);
    CHECK(p->slot != MAP_FAILED);
    close(fd);
  } else CHECK(!header);
  if (!anvil_surface_frame_matches(&wanted, &frame)) return false;
  CHECK(frame.width >= 60 && frame.height >= 60 && frame.width <= 3840 && frame.height <= 2160);
  if (mode == FULL) memcpy(held, p->slot, frame.width * frame.height * 4);
  if (mode == TILE) {
    const uint32_t *pixels = p->slot;
    for (int y = 0; y < 60; y++) memcpy(held + y * frame.width, pixels + y * 60, 60 * 4);
  }
  if (mode == COMMANDS) {
    const Rect *rects = p->slot;
    for (int i = 0; i < (frame.width / 16) * (frame.height / 18); i++) {
      Rect r = rects[i];
      CHECK(r.x + r.w <= frame.width && r.y + r.h <= frame.height);
      paint(held, frame.width, r);
    }
  }
  return true;
}

static double now_ms(void) {
  struct timespec t;
  CHECK(!clock_gettime(CLOCK_MONOTONIC, &t));
  return t.tv_sec * 1000.0 + t.tv_nsec / 1e6;
}

static int compare(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}

static void measure(Project *p, AnvilSurfaceConfigure c, Mode mode, uint32_t *held) {
  double samples[SAMPLES];
  for (int i = -10; i < SAMPLES; i++) {
    uint32_t previous = held[0];
    double start = now_ms();
    request(p, c, mode);
    CHECK(consume(p, c, mode, held));
    double elapsed = now_ms() - start;
    if (i >= 0) samples[i] = elapsed;
    CHECK(held[0] != previous && held[0] >> 24 == 1);
  }
  int w = c.pixel_w, h = c.pixel_h;
  int bytes = mode == FULL ? w * h * 4 : mode == TILE ? 60 * 60 * 4 : (w / 16) * (h / 18) * (int)sizeof(Rect);
  printf("%dx%d %-8s %8d B ", w, h, mode == FULL ? "pixels" : mode == TILE ? "tile" : "commands", bytes);
  qsort(samples, SAMPLES, sizeof(double), compare);
  printf("p50 %.3f p95 %.3f max %.3f ms\n", samples[49], samples[94], samples[99]);
  for (int y = 0; y < (mode == TILE ? 60 : h); y++)
    for (int x = 0; x < (mode == TILE ? 60 : w); x++)
      CHECK(held[y*w+x] == (held[0] ^ (mode == TILE ? 0u : (unsigned)(x/16*16 + y/18*18))));
}

int main(void) {
  Project a = launch(1, -1), b = launch(2, a.socket);
  stall(&a, &b);
  uint32_t *held = malloc(CAPACITY);
  CHECK(held);
  AnvilSurfaceConfigure c = {.pixel_w = 1920, .pixel_h = 1080, .configuration = 1, .pane_request = 1};
  request(&a, c, FULL);
  CHECK(consume(&a, c, FULL, held) && held[0] >> 24 == 1);
  request(&b, c, FULL);
  c.pane_request++;
  CHECK(!consume(&b, c, FULL, held) && held[0] >> 24 == 1);
  request(&b, c, FULL);
  c.configuration++;
  c.pixel_w *= 2; c.pixel_h *= 2;
  CHECK(!consume(&b, c, FULL, held) && held[0] >> 24 == 1);
  request(&b, c, FULL);
  CHECK(consume(&b, c, FULL, held) && held[0] >> 24 == 2);
  CHECK(!kill(b.pid, SIGKILL));
  int status;
  CHECK(waitpid(b.pid, &status, 0) == b.pid && WIFSIGNALED(status));
  char byte;
  CHECK(recv(b.socket, &byte, 1, 0) == 0 && held[0] >> 24 == 2);
  close(b.socket);
  munmap((void *)b.slot, CAPACITY);
  puts("stale Pane, resize, switch, producer loss: pass");
  for (int scale = 2; scale >= 1; scale--) {
    c.configuration++;
    c.pixel_w = scale * 1920; c.pixel_h = scale * 1080;
    measure(&a, c, FULL, held);
    measure(&a, c, COMMANDS, held);
    measure(&a, c, TILE, held);
  }
  close(a.socket);
  CHECK(waitpid(a.pid, &status, 0) == a.pid && WIFEXITED(status) && !WEXITSTATUS(status));
  munmap((void *)a.slot, CAPACITY);
  free(held);
}
