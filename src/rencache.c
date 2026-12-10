#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdbool.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifdef _MSC_VER
  #ifndef alignof
    #define alignof _Alignof
  #endif
  /* max_align_t is a compiler defined type, but
  ** MSVC doesn't provide it, so we'll have to improvise */
  typedef long double max_align_t;
#else
  #include <stdalign.h>
#endif

#ifdef _WIN32
  #include <windows.h>
  #include <dwmapi.h>
#endif

#include <lauxlib.h>
#include "rencache.h"
#include "renwindow.h"
#include "d3d11_backend.h"
#include "win32_frame.h"
#include "hosted_surface.h"
#include "input_latency_probe.h"
#include "memory_stats.h"

/* a cache over the software renderer -- all drawing operations are stored as
** commands when issued. At the end of the frame we write the commands to a grid
** of hash values, take the cells that have changed since the previous frame,
** merge them into dirty rectangles and redraw only those regions */

#define CMD_BUF_RESIZE_RATE 1.2
#define CMD_BUF_INIT_SIZE (1024 * 512)

#ifdef _WIN32
static HWND rencache_get_hwnd(SDL_Window *window) {
  SDL_PropertiesID props = SDL_GetWindowProperties(window);
  return (HWND) SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
}

static void rencache_activate_window(SDL_Window *window) {
  HWND hwnd = rencache_get_hwnd(window);
  if (!hwnd) return;

  if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);

  /* SDL_RaiseWindow() is not enough in the failing startup path: the window is
  ** visible, but Windows/SDL never reports input focus until the user alt-tabs.
  ** Attach to the current foreground thread while activating so SetForegroundWindow
  ** has the best chance to move keyboard focus to the newly shown editor window. */
  HWND foreground = GetForegroundWindow();
  DWORD foreground_thread = foreground ? GetWindowThreadProcessId(foreground, NULL) : 0;
  DWORD current_thread = GetCurrentThreadId();
  BOOL attached = FALSE;
  if (foreground_thread && foreground_thread != current_thread) {
    attached = AttachThreadInput(current_thread, foreground_thread, TRUE);
  }

  SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  BringWindowToTop(hwnd);
  SetActiveWindow(hwnd);
  SetFocus(hwnd);
  SetForegroundWindow(hwnd);

  if (attached) AttachThreadInput(current_thread, foreground_thread, FALSE);
}
#endif

static void rencache_finish_latency_probe(void) {
  _Exit(anvil_latency_probe_succeeded() ? 0 : 1);
}

/* In direct mode this process owns the visible window, so it generates the
** latency probe input and records when a frame reached Present. */
static void rencache_note_direct_present(SDL_Window *window) {
  if (!anvil_latency_probe_enabled()) return;
  anvil_latency_probe_start(window, rencache_finish_latency_probe);
  anvil_latency_probe_presented(anvil_latency_probe_consumed_seq(), 0);
}
#define CMD_BUF_CANVAS_INIT_SIZE (1024 * 64)
#define COMMAND_BARE_SIZE offsetof(Command, command)

static size_t command_storage_size(size_t payload_size);

enum CommandType { SET_CLIP, PUSH_TRANSFORM, POP_TRANSFORM, DRAW_TEXT, DRAW_RECT, DRAW_ROUNDED_RECT, DRAW_RECT_GRID, DRAW_POLY, DRAW_CANVAS, DRAW_PIXELS };

typedef struct {
  enum CommandType type;
  uint32_t size;
  /* Commands *must* always begin with a RenRect
  ** This is done to ensure alignment */
  RenRect command[];
} Command;

typedef struct {
  RenRect rect;
} SetClipCommand;

typedef struct {
  RenRect rect;
  float center_x;
  float center_y;
  float scale;
  float opacity;
} PushTransformCommand;

typedef struct {
  RenRect rect;
} PopTransformCommand;

typedef struct {
  RenRect rect;
  RenColor color;
  RenFont *fonts[FONT_FALLBACK_MAX];
  uint32_t font_generations[FONT_FALLBACK_MAX];
  float font_surface_scales[FONT_FALLBACK_MAX];
  float text_x;
  size_t len;
  int8_t tab_size;
  RenTab tab;
  /* Cell text stores its cells after the text's terminator. */
  float text_y;
  float cell_width;
  uint32_t cell_count;
  char text[];
} DrawTextCommand;

typedef struct {
  RenRect rect;
  RenColor color;
  bool replace;
} DrawRectCommand;

typedef struct {
  /* The area that the command draws: the shape and its soft edge. */
  RenRect rect;
  RenRect shape;
  RenColor color;
  RenColor bottom;
  float radius;
  float softness;
  /* An outline's width, or 0 for a filled shape. */
  float stroke;
} DrawRoundedRectCommand;

typedef struct {
  RenRect rect;
  float x;
  float y;
  float step_x;
  float w;
  float h;
  int count;
  RenColor color;
} DrawRectGridCommand;

typedef struct {
  RenRect rect;
  RenColor color;
  unsigned short npoints;
  RenPoint points[];
} DrawBezierCommand;

typedef struct {
  RenRect rect;
  RenCache *canvas;
  RenColor color;
  /* Part of the cell hash, so an in-place frame change repaints its cells. */
  unsigned content_version;
} DrawCanvasCommand;

typedef struct {
  RenRect rect;
  size_t len;
  char bytes[];
} DrawPixelsCommand;

size_t rencache_text_command_storage_size(size_t text_len) {
  if (text_len == SIZE_MAX
    || text_len + 1 > SIZE_MAX - sizeof(DrawTextCommand)) return SIZE_MAX;
  return command_storage_size(sizeof(DrawTextCommand) + text_len + 1);
}

size_t rencache_rect_command_storage_size(void) {
  return command_storage_size(sizeof(DrawRectCommand));
}

size_t rencache_rect_grid_command_storage_size(void) {
  return command_storage_size(sizeof(DrawRectGridCommand));
}

static bool show_debug = false;
static RenCacheFrameStats g_rencache_frame_stats;
static RenCacheFrameStats g_rencache_last_frame_stats;
static bool g_test_fail_next_packet_reserve = false;

static double rencache_perf_ms(uint64_t start, uint64_t end) {
  uint64_t freq = SDL_GetPerformanceFrequency();
  if (!freq) return 0.0;
  return ((double)(end - start) * 1000.0) / (double)freq;
}

static inline int rencache_min(int a, int b) { return a < b ? a : b; }
static inline int rencache_max(int a, int b) { return a > b ? a : b; }

#define RENCACHE_TRANSFORM_STACK_MAX 32

static RenTransform identity_transform(void) {
  return (RenTransform) { 1.0f, 0.0f, 0.0f, 1.0f };
}

static RenTransform compose_transform(
  RenTransform parent, const PushTransformCommand *command
) {
  float local_offset_x = command->center_x * (1.0f - command->scale);
  float local_offset_y = command->center_y * (1.0f - command->scale);
  return (RenTransform) {
    .scale = parent.scale * command->scale,
    .offset_x = parent.offset_x + parent.scale * local_offset_x,
    .offset_y = parent.offset_y + parent.scale * local_offset_y,
    .opacity = parent.opacity * command->opacity,
  };
}

static RenRect transform_rect(RenRect rect, RenTransform transform) {
  return rencache_rect_from_floats(
    transform.offset_x + (double)rect.x * transform.scale,
    transform.offset_y + (double)rect.y * transform.scale,
    (double)rect.width * transform.scale,
    (double)rect.height * transform.scale
  );
}

/* Images keep fractional positions, as on the D3D11 path. Rounding would move a zoomed image by up to a pixel. */
static RenRect transform_image_rect(RenRect rect, RenTransform transform) {
  return (RenRect){
    transform.offset_x + (double)rect.x * transform.scale,
    transform.offset_y + (double)rect.y * transform.scale,
    (double)rect.width * transform.scale,
    (double)rect.height * transform.scale
  };
}

static RenColor transform_color(RenColor color, RenTransform transform) {
  int alpha = (int)lroundf((float)color.a * transform.opacity);
  color.a = (uint8_t)(alpha < 0 ? 0 : (alpha > 255 ? 255 : alpha));
  return color;
}


/* 32bit fnv-1a hash */
#define HASH_INITIAL 2166136261

static void hash(unsigned *h, const void *data, int size) {
  const unsigned char *p = data;
  while (size--) {
    *h = (*h ^ *p++) * 16777619;
  }
}


static inline int cell_idx(int x, int y) {
  return x + y * RENCACHE_CELLS_X;
}


static inline bool rects_overlap(RenRect a, RenRect b) {
  return b.x + b.width  >= a.x && b.x <= a.x + a.width
      && b.y + b.height >= a.y && b.y <= a.y + a.height;
}


static RenRect intersect_rects(RenRect a, RenRect b) {
  int x1 = rencache_max(a.x, b.x);
  int y1 = rencache_max(a.y, b.y);
  int x2 = rencache_min(a.x + a.width, b.x + b.width);
  int y2 = rencache_min(a.y + a.height, b.y + b.height);
  return (RenRect) { x1, y1, rencache_max(0, x2 - x1), rencache_max(0, y2 - y1) };
}


static RenRect merge_rects(RenRect a, RenRect b) {
  int x1 = rencache_min(a.x, b.x);
  int y1 = rencache_min(a.y, b.y);
  int x2 = rencache_max(a.x + a.width, b.x + b.width);
  int y2 = rencache_max(a.y + a.height, b.y + b.height);
  return (RenRect) { x1, y1, x2 - x1, y2 - y1 };
}

static bool expand_command_buffer(RenCache *ren_cache) {
  size_t new_size = (size_t)(ren_cache->command_buf_size * CMD_BUF_RESIZE_RATE);
  if (new_size == 0) {
    new_size = ren_cache->window ? CMD_BUF_INIT_SIZE : CMD_BUF_CANVAS_INIT_SIZE;
  } else if (new_size <= ren_cache->command_buf_size) {
    if (ren_cache->command_buf_size == SIZE_MAX) return false;
    new_size = ren_cache->command_buf_size + 1;
  }
  uint8_t *new_command_buf = SDL_realloc(ren_cache->command_buf, new_size);
  if (!new_command_buf) {
    return false;
  }
  anvil_memory_account(ANVIL_MEMORY_RENDER_BUFFERS, (int64_t)new_size - ren_cache->command_buf_size,
    ren_cache->command_buf_size == 0);
  ren_cache->command_buf_size = new_size;
  ren_cache->command_buf = new_command_buf;
  return true;
}

static size_t command_storage_size(size_t payload_size) {
  size_t alignment = alignof(max_align_t) - 1;
  if (payload_size > SIZE_MAX - COMMAND_BARE_SIZE - alignment) return SIZE_MAX;
  size_t size = payload_size + COMMAND_BARE_SIZE;
  return (size + alignment) & ~alignment;
}

static void fail_frame_allocation(RenCache *ren_cache, bool packet_replay) {
  if (!ren_cache) return;
  ren_cache->resize_issue = true;
  ren_cache->frame_failed = true;
  ren_cache->command_buf_idx = 0;
  if (ren_cache->window) {
    memset(&g_rencache_frame_stats, 0, sizeof(g_rencache_frame_stats));
    g_rencache_frame_stats.rencache_frame_failed = true;
    if (packet_replay)
      g_rencache_frame_stats.display_packet_frame_allocation_failures = 1;
  }
}

static bool reserve_command_bytes(
  RenCache *ren_cache, size_t bytes, bool packet_replay
) {
  if (!ren_cache || ren_cache->resize_issue || ren_cache->frame_failed) return false;
  if (packet_replay && g_test_fail_next_packet_reserve) {
    g_test_fail_next_packet_reserve = false;
    fail_frame_allocation(ren_cache, true);
    return false;
  }
  if (bytes > SIZE_MAX - ren_cache->command_buf_idx) {
    fail_frame_allocation(ren_cache, packet_replay);
    return false;
  }
  size_t wanted = ren_cache->command_buf_idx + bytes;
  while (wanted > ren_cache->command_buf_size) {
    if (!expand_command_buffer(ren_cache)) {
      fprintf(stderr, "Warning: (" __FILE__ "): unable to resize command buffer\n");
      fail_frame_allocation(ren_cache, packet_replay);
      return false;
    }
  }
  return true;
}

void rencache_test_fail_next_packet_reserve(void) {
  g_test_fail_next_packet_reserve = true;
}

bool rencache_reserve_command_bytes(RenCache *ren_cache, size_t bytes) {
  return reserve_command_bytes(ren_cache, bytes, true);
}

static void* push_command(RenCache *ren_cache, enum CommandType type, size_t payload_size) {
  if (!ren_cache || ren_cache->resize_issue || ren_cache->frame_failed) {
    // Don't push new commands as we had problems resizing the command buffer.
    // Or, we don't have an active buffer.
    // Let's wait for the next frame.
    return NULL;
  }
  size_t size = command_storage_size(payload_size);
  if (size == SIZE_MAX || size > UINT32_MAX
    || size > SIZE_MAX - ren_cache->command_buf_idx) {
    fail_frame_allocation(ren_cache, false);
    return NULL;
  }
  if (!reserve_command_bytes(ren_cache, size, false)) return NULL;
  size_t n = ren_cache->command_buf_idx + size;
  Command *cmd = (Command*) (ren_cache->command_buf + ren_cache->command_buf_idx);
  ren_cache->command_buf_idx = n;
  memset(cmd, 0, size);
  cmd->type = type;
  cmd->size = (uint32_t)size;
  if (ren_cache->window) {
    g_rencache_frame_stats.commands++;
    g_rencache_frame_stats.command_bytes += (size_t)size;
    switch (type) {
      case SET_CLIP: g_rencache_frame_stats.set_clip_commands++; break;
      case PUSH_TRANSFORM:
      case POP_TRANSFORM: break;
      case DRAW_TEXT: g_rencache_frame_stats.text_commands++; break;
      case DRAW_RECT:
      case DRAW_ROUNDED_RECT:
      case DRAW_RECT_GRID: g_rencache_frame_stats.rect_commands++; break;
      case DRAW_POLY: g_rencache_frame_stats.poly_commands++; break;
      case DRAW_CANVAS: g_rencache_frame_stats.canvas_commands++; break;
      case DRAW_PIXELS: g_rencache_frame_stats.pixels_commands++; break;
    }
  }
  return cmd->command;
}

const RenCacheFrameStats *rencache_get_last_frame_stats(void) {
  return &g_rencache_last_frame_stats;
}


static bool next_command(RenCache *ren_cache, Command **prev) {
  if (*prev == NULL) {
    *prev = (Command*) ren_cache->command_buf;
  } else {
    *prev = (Command*) (((char*) *prev) + (*prev)->size);
  }
  return *prev != ((Command*) (ren_cache->command_buf + ren_cache->command_buf_idx));
}


void rencache_init(RenCache *rc) {
  memset(rc, 0, sizeof(RenCache));
  rc->window = NULL;
  rc->rensurface.surface = NULL;
#ifdef ANVIL_USE_SDL_RENDERER
  rc->window_width = 0;
  rc->window_height = 0;
  rc->window_pixel_width = 0;
  rc->window_pixel_height = 0;
  rc->texture = NULL;
  rc->renderer = NULL;
#endif
  rc->command_buf = NULL;
  rc->command_buf_idx = 0;
  rc->command_buf_size = 0;
  rc->cells_prev = rc->cells_buf1;
  rc->cells = rc->cells_buf2;
}


/* Counts freed caches, which include canvases. A Draw Capture that points to a canvas
   is only safe while it is unchanged. */
static uint32_t cache_free_count = 0;

void rencache_uninit(RenCache *rc) {
  if (rc) {
    cache_free_count++;
    if (rc->command_buf) {
      anvil_memory_account(ANVIL_MEMORY_RENDER_BUFFERS, -(int64_t)rc->command_buf_size, -1);
      SDL_free(rc->command_buf);
    }
    rencache_init(rc);
  }
}


void rencache_show_debug(bool enable) {
  show_debug = enable;
}


void rencache_set_clip_rect(RenCache *ren_cache, RenRect rect) {
  SetClipCommand *cmd = push_command(ren_cache, SET_CLIP, sizeof(SetClipCommand));
  if (cmd) {
    cmd->rect = intersect_rects(rect, ren_cache->screen_rect);
    ren_cache->last_clip_rect = cmd->rect;
  }
}

void rencache_push_transform(
  RenCache *ren_cache, float center_x, float center_y, float scale, float opacity
) {
  if (!ren_cache || !isfinite(center_x) || !isfinite(center_y)
      || !isfinite(scale) || scale <= 0.0f || !isfinite(opacity)) return;
  PushTransformCommand *cmd = push_command(
    ren_cache, PUSH_TRANSFORM, sizeof(PushTransformCommand)
  );
  if (cmd) {
    cmd->rect = ren_cache->screen_rect;
    cmd->center_x = center_x;
    cmd->center_y = center_y;
    cmd->scale = scale;
    cmd->opacity = opacity < 0.0f ? 0.0f : (opacity > 1.0f ? 1.0f : opacity);
  }
}

void rencache_pop_transform(RenCache *ren_cache) {
  if (!ren_cache) return;
  PopTransformCommand *cmd = push_command(
    ren_cache, POP_TRANSFORM, sizeof(PopTransformCommand)
  );
  if (cmd) cmd->rect = ren_cache->screen_rect;
}


void rencache_draw_rect(RenCache *ren_cache, RenRect rect, RenColor color, bool replace) {
  if (rect.width == 0 || rect.height == 0 || !rects_overlap(ren_cache->last_clip_rect, rect)) {
    return;
  }
  DrawRectCommand *cmd = push_command(ren_cache, DRAW_RECT, sizeof(DrawRectCommand));
  if (cmd) {
    cmd->rect = rect;
    cmd->color = color;
    cmd->replace = replace;
  }
}

void rencache_draw_rounded_rect(RenCache *ren_cache, RenRect rect, float radius, RenColor color,
                                RenColor bottom, float softness, float stroke) {
  if (!isfinite(softness) || softness < 0.0f) softness = 0.0f;
  if (!isfinite(stroke) || stroke < 0.0f) stroke = 0.0f;
  if (stroke > 0.0f) bottom = color;
  int reach = softness > 0.0f ? (int)ceilf(softness) + 1 : 0;
  RenRect bounds = { rect.x - reach, rect.y - reach, rect.width + 2 * reach, rect.height + 2 * reach };
  if (rect.width <= 0 || rect.height <= 0 || (color.a == 0 && bottom.a == 0) ||
      !rects_overlap(ren_cache->last_clip_rect, bounds)) {
    return;
  }
  DrawRoundedRectCommand *cmd = push_command(ren_cache, DRAW_ROUNDED_RECT, sizeof(DrawRoundedRectCommand));
  if (cmd) {
    float max_radius = (float)(rect.width < rect.height ? rect.width : rect.height) * 0.5f;
    cmd->rect = bounds;
    cmd->shape = rect;
    cmd->color = color;
    cmd->bottom = bottom;
    cmd->radius = radius < 0.0f ? 0.0f : (radius > max_radius ? max_radius : radius);
    cmd->softness = softness;
    cmd->stroke = stroke;
  }
}

RenRect rencache_rect_from_floats(double x, double y, double w, double h) {
  int x1 = (int) (x + 0.5), y1 = (int) (y + 0.5);
  int x2 = (int) (x + w + 0.5), y2 = (int) (y + h + 0.5);
  return (RenRect) {x1, y1, x2 - x1, y2 - y1};
}

static inline RenRect float_rect_to_grid(float x, float y, float w, float h) {
  int x1 = (int) (x + 0.5f), y1 = (int) (y + 0.5f);
  int x2 = (int) (x + w + 0.5f), y2 = (int) (y + h + 0.5f);
  return (RenRect) {x1, y1, x2 - x1, y2 - y1};
}

void rencache_draw_rect_grid(RenCache *ren_cache, float x, float y, float step_x, float w, float h, int count, RenColor color) {
  if (!ren_cache || count <= 0 || w <= 0 || h <= 0 || step_x <= 0 || color.a == 0) {
    return;
  }

  RenRect first = float_rect_to_grid(x, y, w, h);
  RenRect last = float_rect_to_grid(x + step_x * (float)(count - 1), y, w, h);
  RenRect bounds = merge_rects(first, last);
  if (bounds.width == 0 || bounds.height == 0 || !rects_overlap(ren_cache->last_clip_rect, bounds)) {
    return;
  }

  DrawRectGridCommand *cmd = push_command(ren_cache, DRAW_RECT_GRID, sizeof(DrawRectGridCommand));
  if (cmd) {
    cmd->rect = bounds;
    cmd->x = x;
    cmd->y = y;
    cmd->step_x = step_x;
    cmd->w = w;
    cmd->h = h;
    cmd->count = count;
    cmd->color = color;
  }
}

static DrawTextCommand *rencache_push_text_payload(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, const uint8_t *cells, size_t cell_count, double x, RenRect rect, RenColor color, RenTab tab, int tab_size) {
  size_t cells_len = cell_count * REN_TEXT_CELL_BYTES;
  if (len > UINT32_MAX || cell_count > UINT32_MAX) return NULL;
  DrawTextCommand *cmd = push_command(ren_cache, DRAW_TEXT, sizeof(DrawTextCommand) + len + 1 + cells_len);
  if (cmd) {
    memcpy(cmd->text, text, len);
    cmd->text[len] = 0;
    if (cells_len) memcpy(cmd->text + len + 1, cells, cells_len);
    cmd->color = color;
    memcpy(cmd->fonts, fonts, sizeof(RenFont*)*FONT_FALLBACK_MAX);
    for (int index = 0; index < FONT_FALLBACK_MAX && fonts[index]; index++) {
      cmd->font_generations[index] = ren_font_get_generation(fonts[index]);
      cmd->font_surface_scales[index] = ren_font_get_surface_scale(fonts[index]);
    }
    cmd->rect = rect;
    cmd->text_x = x;
    cmd->len = len;
    cmd->tab_size = tab_size;
    cmd->tab = tab;
    cmd->text_y = (float)rect.y;
    cmd->cell_width = 0;
    cmd->cell_count = (uint32_t)cell_count;
    if (ren_cache->window) {
      g_rencache_frame_stats.text_bytes += len;
      if (len > g_rencache_frame_stats.max_text_bytes)
        g_rencache_frame_stats.max_text_bytes = len;
    }
  }
  return cmd;
}

static double rencache_push_text_command(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, double x, RenRect rect, RenColor color, RenTab tab, int tab_size, double end_x, uint64_t draw_text_start) {
  if (rects_overlap(ren_cache->last_clip_rect, rect)) {
    rencache_push_text_payload(ren_cache, fonts, text, len, NULL, 0, x, rect, color, tab, tab_size);
  }
  if (draw_text_start) {
    uint64_t draw_text_end = SDL_GetPerformanceCounter();
    g_rencache_frame_stats.draw_text_ms += rencache_perf_ms(draw_text_start, draw_text_end);
  }
  return end_x;
}

double rencache_draw_text_cells(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, const uint8_t *cells, size_t cell_count, int columns, double x, double y, double cell_width, RenColor color)
{
  uint64_t draw_text_start = ren_cache && ren_cache->window ? SDL_GetPerformanceCounter() : 0;
  double end_x = x + columns * cell_width;
  /* Centered glyphs may overhang their cells. The margin bounds both the
     area the cache repaints and the area the command may draw. */
  int height = ren_font_group_get_height(fonts);
  RenRect rect = rencache_rect_from_floats(
    x - height, y - height, end_x - x + height * 2.0, height * 3.0
  );
  if (rects_overlap(ren_cache->last_clip_rect, rect)) {
    DrawTextCommand *cmd = rencache_push_text_payload(
      ren_cache, fonts, text, len, cells, cell_count, x, rect, color,
      (RenTab){ .offset = NAN }, ren_font_group_get_tab_size(fonts)
    );
    if (cmd) {
      cmd->cell_width = (float)cell_width;
      cmd->text_y = (float)y;
    }
  }
  if (draw_text_start) {
    uint64_t draw_text_end = SDL_GetPerformanceCounter();
    g_rencache_frame_stats.draw_text_ms += rencache_perf_ms(draw_text_start, draw_text_end);
  }
  return end_x;
}

double rencache_draw_text(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, double x, double y, RenColor color, RenTab tab)
{
  uint64_t draw_text_start = ren_cache && ren_cache->window ? SDL_GetPerformanceCounter() : 0;
  int x_offset;
  uint64_t width_start = draw_text_start ? SDL_GetPerformanceCounter() : 0;
  double width = ren_font_group_get_width(fonts, text, len, tab, &x_offset);
  if (width_start) {
    uint64_t width_end = SDL_GetPerformanceCounter();
    g_rencache_frame_stats.draw_text_width_ms += rencache_perf_ms(width_start, width_end);
  }
  RenRect rect = { x + x_offset, y, (int)(width - x_offset), ren_font_group_get_height(fonts) };
  return rencache_push_text_command(ren_cache, fonts, text, len, x, rect, color, tab, ren_font_group_get_tab_size(fonts), x + width, draw_text_start);
}

double rencache_draw_text_known_bounds(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, double x, double y, RenRect rect, RenColor color, RenTab tab)
{
  uint64_t draw_text_start = ren_cache && ren_cache->window ? SDL_GetPerformanceCounter() : 0;
  (void)y;
  return rencache_push_text_command(ren_cache, fonts, text, len, x, rect, color, tab, ren_font_group_get_tab_size(fonts), x + rect.width, draw_text_start);
}

double rencache_draw_text_known_bounds_captured(RenCache *ren_cache, RenFont **fonts, const char *text, size_t len, double x, double y, RenRect rect, RenColor color, RenTab tab, int tab_size)
{
  uint64_t draw_text_start = ren_cache && ren_cache->window ? SDL_GetPerformanceCounter() : 0;
  (void)y;
  return rencache_push_text_command(
    ren_cache, fonts, text, len, x, rect, color, tab, tab_size,
    x + rect.width, draw_text_start
  );
}

RenRect rencache_draw_poly(RenCache *ren_cache, RenPoint *points, int npoints, RenColor color) {
  RenRect rect;
  if (ren_poly_cbox(points, npoints, &rect) != 0) {
    return (RenRect){-1};
  }
  if (rects_overlap(ren_cache->last_clip_rect, rect)) {
    size_t size = npoints + npoints * sizeof(RenPoint);
    DrawBezierCommand *cmd = push_command(ren_cache, DRAW_POLY, sizeof(DrawBezierCommand) + size);
    if (cmd) {
      cmd->rect = rect;
      cmd->color = color;
      cmd->npoints = npoints;
      memcpy(cmd->points, points, npoints * sizeof(RenPoint));
    }
  }
  return rect;
}

void rencache_draw_canvas(RenCache *ren_cache, RenRect rect, RenCache *canvas, RenColor color) {
  if (rect.width == 0 || rect.height == 0 || !rects_overlap(ren_cache->last_clip_rect, rect)) {
    return;
  }
  DrawCanvasCommand *cmd = push_command(ren_cache, DRAW_CANVAS, sizeof(DrawCanvasCommand));
  if (cmd) {
    cmd->rect = rect;
    cmd->canvas = canvas;
    cmd->color = color;
    cmd->content_version = canvas->content_version;
    rencache_begin_frame(canvas);
  }
}

void rencache_draw_pixels(RenCache *ren_cache, RenRect rect, const char* bytes, size_t len) {
  if (rect.width > 0 && rect.height > 0 && rects_overlap(ren_cache->last_clip_rect, rect)) {
    int sz = len + 1;
    DrawPixelsCommand *cmd = push_command(ren_cache, DRAW_PIXELS, sizeof(DrawPixelsCommand) + sz);
    if (cmd) {
      memcpy(cmd->bytes, bytes, sz);
      cmd->len = len;
      cmd->rect = rect;
    }
  }
}

void rencache_invalidate(RenCache *ren_cache) {
  memset(ren_cache->cells_prev, 0xff, sizeof(ren_cache->cells_buf1));
}


void rencache_begin_frame(RenCache *ren_cache) {
  anvil_latency_probe_stage("render-begin");
  if (!ren_cache) return;
  if (ren_cache->frame_active && ren_cache->window) {
    rencache_abandon_frame(ren_cache);
  }
  ren_cache->frame_active = true;
  ren_cache->frame_failed = false;
  if (ren_cache && ren_cache->window) {
    memset(&g_rencache_frame_stats, 0, sizeof(g_rencache_frame_stats));
    ren_text_stats_begin_frame();
  }
  /* reset all cells if the screen width/height has changed */
  int w, h;
  ren_cache->resize_issue = false;
  rencache_get_size(ren_cache, &w, &h);
  if (ren_cache->screen_rect.width != w || h != ren_cache->screen_rect.height) {
    ren_cache->screen_rect.width = w;
    ren_cache->screen_rect.height = h;
    rencache_invalidate(ren_cache);
  }
  ren_cache->last_clip_rect = ren_cache->screen_rect;
  ren_cache->capture_open = false;
}

void rencache_abandon_frame(RenCache *ren_cache) {
  if (!ren_cache) return;
  ren_cache->capture_open = false;
  ren_cache->command_buf_idx = 0;
  ren_cache->resize_issue = false;
  ren_cache->frame_failed = false;
  ren_cache->frame_active = false;
}

bool rencache_frame_is_failed(const RenCache *ren_cache) {
  return !ren_cache || ren_cache->frame_failed;
}

void rencache_record_display_packet_replay(
  RenCache *ren_cache,
  size_t commands,
  size_t text_commands,
  size_t rect_commands,
  size_t source_bytes,
  size_t frame_bytes,
  uint64_t started
) {
  if (!ren_cache || !ren_cache->window || ren_cache->frame_failed) return;
  g_rencache_frame_stats.display_packet_replays++;
  g_rencache_frame_stats.display_packet_commands_replayed += (int)commands;
  g_rencache_frame_stats.display_packet_text_commands_replayed +=
    (int)text_commands;
  g_rencache_frame_stats.display_packet_rect_commands_replayed +=
    (int)rect_commands;
  g_rencache_frame_stats.display_packet_source_bytes += source_bytes;
  g_rencache_frame_stats.display_packet_frame_bytes_copied += frame_bytes;
  if (started) {
    g_rencache_frame_stats.display_packet_replay_ms += rencache_perf_ms(
      started, SDL_GetPerformanceCounter()
    );
  }
}


static void update_overlapping_cells(RenCache *ren_cache, RenRect r, unsigned h) {
  int x1 = r.x / RENCACHE_CELL_SIZE;
  int y1 = r.y / RENCACHE_CELL_SIZE;
  int x2 = (r.x + r.width) / RENCACHE_CELL_SIZE;
  int y2 = (r.y + r.height) / RENCACHE_CELL_SIZE;

  for (int y = y1; y <= y2; y++) {
    for (int x = x1; x <= x2; x++) {
      int idx = cell_idx(x, y);
      hash(&ren_cache->cells[idx], &h, sizeof(h));
    }
  }
}


static void push_rect(RenCache *ren_cache, RenRect r, int *count) {
  /* try to merge with existing rectangle */
  for (int i = *count - 1; i >= 0; i--) {
    RenRect *rp = &ren_cache->rect_buf[i];
    if (rects_overlap(*rp, r)) {
      *rp = merge_rects(*rp, r);
      return;
    }
  }
  /* couldn't merge with previous rectangle: push */
  ren_cache->rect_buf[(*count)++] = r;
}


static RenColor rencache_detect_frame_clear_color(RenCache *ren_cache) {
  RenColor clear = { 0, 0, 0, 255 };
  if (!ren_cache) return clear;
  /* A transparent Sidebar surface starts each frame empty; the shell blends it over the Project. */
  if (ren_cache->window && anvil_hosted_surface_is_window(ren_cache->window) && anvil_hosted_surface_sidebar() && anvil_d3d11_enabled())
    return (RenColor){ 0, 0, 0, 0 };

  /* DXGI uses the swapchain background color for newly exposed pixels during
     fast live-resize before the next presented frame lands.  Anvil's command
     renderer draws the theme background as a full-window rect, so detect that
     rect and use its color for both the D3D clear and swapchain background. */
  Command *cmd = NULL;
  RenRect screen = ren_cache->screen_rect;
  /* A wallpaper draws an image and then a translucent theme-background tint over the full window.
     Without an opaque full-window rect, the tint's colour stands in for the background. */
  bool tinted = false;
  int transform_depth = 0;
  while (next_command(ren_cache, &cmd)) {
    if (cmd->type == PUSH_TRANSFORM) {
      transform_depth++;
      continue;
    }
    if (cmd->type == POP_TRANSFORM) {
      if (transform_depth > 0) transform_depth--;
      continue;
    }
    if (transform_depth > 0) continue;
    if (cmd->type != DRAW_RECT) continue;
    DrawRectCommand *rcmd = (DrawRectCommand*)&cmd->command;
    RenRect r = rcmd->rect;
    if (r.x <= 0 && r.y <= 0 && r.x + r.width >= screen.width && r.y + r.height >= screen.height) {
      if (rcmd->color.a == 255) {
        clear = rcmd->color;
        break;
      }
      if (!tinted && rcmd->color.a > 0) {
        clear = rcmd->color;
        clear.a = 255;
        tinted = true;
      }
    }
  }
  return clear;
}

/* Hashes each command into the cells that it covers. Puts the merged pixel rects of the cells that changed since
 * the last frame in rect_buf, and returns their count. rencache_swap_cells ends the frame. */
static int rencache_find_changed_rects(RenCache *ren_cache) {
  /* The cell loops include the right and bottom endpoints. Never index the
     fixed grid for a surface that does not fit, including offscreen images. */
  if (ren_cache->screen_rect.width >= RENCACHE_CELLS_X * RENCACHE_CELL_SIZE ||
      ren_cache->screen_rect.height >= RENCACHE_CELLS_Y * RENCACHE_CELL_SIZE) {
    /* A decoded image with no drawing commands already has its pixels. */
    if (!ren_cache->window && !ren_cache->command_buf_idx) return 0;
    ren_cache->rect_buf[0] = ren_cache->screen_rect;
    return 1;
  }
  Command *cmd = NULL;
  RenRect cr = ren_cache->screen_rect;
  RenTransform transform = identity_transform();
  RenTransform transform_stack[RENCACHE_TRANSFORM_STACK_MAX];
  int transform_depth = 0;
  while (next_command(ren_cache, &cmd)) {
    /* cmd->command[0] should always be the Command rect */
    if (cmd->type == SET_CLIP) {
      SetClipCommand *ccmd = (SetClipCommand*)&cmd->command;
      cr = ccmd->rect;
      continue;
    }
    if (cmd->type == PUSH_TRANSFORM) {
      if (transform_depth < RENCACHE_TRANSFORM_STACK_MAX) {
        transform_stack[transform_depth++] = transform;
        transform = compose_transform(
          transform, (PushTransformCommand*)&cmd->command
        );
      }
      continue;
    }
    if (cmd->type == POP_TRANSFORM) {
      if (transform_depth > 0) transform = transform_stack[--transform_depth];
      continue;
    }
    RenRect r = intersect_rects(
      transform_rect(cmd->command[0], transform),
      transform_rect(cr, transform)
    );
    r = intersect_rects(r, ren_cache->screen_rect);
    if (r.width == 0 || r.height == 0) { continue; }
    unsigned h = HASH_INITIAL;
    hash(&h, cmd, cmd->size);
    hash(&h, &transform, sizeof(transform));
    /* A clip change can change what a command draws without a change to the command. */
    hash(&h, &r, sizeof(r));
    update_overlapping_cells(ren_cache, r, h);
  }

  /* push rects for all cells changed from last frame, reset cells */
  int rect_count = 0;
  int max_x = ren_cache->screen_rect.width / RENCACHE_CELL_SIZE + 1;
  int max_y = ren_cache->screen_rect.height / RENCACHE_CELL_SIZE + 1;
  for (int y = 0; y < max_y; y++) {
    for (int x = 0; x < max_x; x++) {
      /* compare previous and current cell for change */
      int idx = cell_idx(x, y);
      if (ren_cache->cells[idx] != ren_cache->cells_prev[idx]) {
        push_rect(ren_cache, (RenRect) { x, y, 1, 1 }, &rect_count);
      }
      ren_cache->cells_prev[idx] = HASH_INITIAL;
    }
  }

  /* expand rects from cells to pixels */
  for (int i = 0; i < rect_count; i++) {
    RenRect *r = &ren_cache->rect_buf[i];
    r->x *= RENCACHE_CELL_SIZE;
    r->y *= RENCACHE_CELL_SIZE;
    r->width *= RENCACHE_CELL_SIZE;
    r->height *= RENCACHE_CELL_SIZE;
    *r = intersect_rects(*r, ren_cache->screen_rect);
  }

  return rect_count;
}

static void rencache_swap_cells(RenCache *ren_cache) {
  unsigned *tmp = ren_cache->cells;
  ren_cache->cells = ren_cache->cells_prev;
  ren_cache->cells_prev = tmp;
}

/* At most this many changed rects redraw alone in a kept frame; more redraw the whole frame. */
#define RENCACHE_D3D11_REGIONS_MAX 8
/* Text and soft edges can draw a little outside their command rect. */
#define RENCACHE_D3D11_INK_MARGIN 8

/* Replays the frame's commands. With a region, it replays only the commands near the region, and the region's
 * scissor clips them. Returns NULL, or the reason for a failure. */
static const char *rencache_replay_d3d11(RenCache *ren_cache, const RenRect *region) {
  Command *cmd = NULL;
  RenRect clip = ren_cache->screen_rect;
  RenTransform transform = identity_transform();
  RenTransform transform_stack[RENCACHE_TRANSFORM_STACK_MAX];
  int transform_depth = 0;
  anvil_d3d11_set_transform(transform);
  while (next_command(ren_cache, &cmd)) {
    if (region && cmd->type != SET_CLIP && cmd->type != PUSH_TRANSFORM && cmd->type != POP_TRANSFORM) {
      RenRect r = intersect_rects(transform_rect(cmd->command[0], transform), transform_rect(clip, transform));
      r = (RenRect){ r.x - RENCACHE_D3D11_INK_MARGIN, r.y - RENCACHE_D3D11_INK_MARGIN,
                     r.width + 2 * RENCACHE_D3D11_INK_MARGIN, r.height + 2 * RENCACHE_D3D11_INK_MARGIN };
      if (!rects_overlap(r, *region)) continue;
    }
    switch (cmd->type) {
      case SET_CLIP: {
        SetClipCommand *ccmd = (SetClipCommand*)&cmd->command;
        clip = intersect_rects(ccmd->rect, ren_cache->screen_rect);
      } break;
      case PUSH_TRANSFORM: {
        PushTransformCommand *tcmd = (PushTransformCommand*)&cmd->command;
        if (transform_depth >= RENCACHE_TRANSFORM_STACK_MAX) return "transform_stack_overflow";
        transform_stack[transform_depth++] = transform;
        transform = compose_transform(transform, tcmd);
        anvil_d3d11_set_transform(transform);
      } break;
      case POP_TRANSFORM: {
        if (transform_depth <= 0) return "transform_stack_underflow";
        transform = transform_stack[--transform_depth];
        anvil_d3d11_set_transform(transform);
      } break;
      case DRAW_RECT: {
        DrawRectCommand *rcmd = (DrawRectCommand*)&cmd->command;
        if (!anvil_d3d11_push_rect(ren_cache->window, rcmd->rect, clip, rcmd->color)) return "draw_rect";
      } break;
      case DRAW_ROUNDED_RECT: {
        DrawRoundedRectCommand *rcmd = (DrawRoundedRectCommand*)&cmd->command;
        if (!anvil_d3d11_push_rounded_rect(ren_cache->window, rcmd->shape, rcmd->radius, clip, rcmd->color,
                                           rcmd->bottom, rcmd->softness, rcmd->stroke)) return "draw_rounded_rect";
      } break;
      case DRAW_RECT_GRID: {
        DrawRectGridCommand *gcmd = (DrawRectGridCommand*)&cmd->command;
        if (!anvil_d3d11_push_rect_grid(ren_cache->window, gcmd->x, gcmd->y, gcmd->step_x, gcmd->w, gcmd->h, gcmd->count, clip, gcmd->color)) return "draw_rect_grid";
      } break;
      case DRAW_TEXT: {
        DrawTextCommand *tcmd = (DrawTextCommand*)&cmd->command;
        ren_font_group_set_tab_size(tcmd->fonts, tcmd->tab_size);
        if (tcmd->cell_count) {
          if (!ren_draw_text_cells_d3d11(
                ren_cache->window, intersect_rects(clip, tcmd->rect), tcmd->fonts,
                tcmd->text, tcmd->len, (const uint8_t *)tcmd->text + tcmd->len + 1,
                tcmd->cell_count, tcmd->text_x, tcmd->text_y, tcmd->cell_width,
                tcmd->color)) return "draw_text_cells";
        } else if (!ren_draw_text_d3d11(ren_cache->window, clip, tcmd->fonts, tcmd->text, tcmd->len,
                                 tcmd->text_x, tcmd->rect.y, tcmd->color, tcmd->tab)) return "draw_text";
      } break;
      case DRAW_CANVAS: {
        DrawCanvasCommand *cvcmd = (DrawCanvasCommand*)&cmd->command;
        if (cvcmd->canvas->frame_active) rencache_end_frame(cvcmd->canvas);
        SDL_Surface *surface = cvcmd->canvas->rensurface.surface;
        if (surface) {
          RenRect src = { 0, 0, surface->w, surface->h };
          RenRect dst = cvcmd->rect;
          if (!anvil_d3d11_push_texture(ren_cache->window, surface, src, dst, clip,
                                        cvcmd->color, ANVIL_D3D11_IMAGE_TEXTURE)) return "draw_canvas";
        }
      } break;
      case DRAW_PIXELS: {
        DrawPixelsCommand *pcmd = (DrawPixelsCommand*)&cmd->command;
        int pitch = (int)pcmd->rect.width * 4;
        if (!anvil_d3d11_push_pixels(ren_cache->window, pcmd->bytes, pcmd->len,
                                     (int)pcmd->rect.width, (int)pcmd->rect.height, pitch,
                                     pcmd->rect, clip)) return "draw_pixels";
      } break;
      case DRAW_POLY: {
        DrawBezierCommand *bcmd = (DrawBezierCommand*)&cmd->command;
        if (!ren_draw_poly_commands(ren_cache->window, bcmd->points,
                                   bcmd->npoints, clip, bcmd->color)) return "draw_poly_spans";
      } break;
    }
  }
  return transform_depth != 0 ? "unbalanced_transform_stack" : NULL;
}

static bool rencache_try_d3d11_command_frame(RenCache *ren_cache) {
  if (!anvil_d3d11_enabled() || !ren_cache || !ren_cache->window) return false;

  int width = 0, height = 0;
  rencache_get_size(ren_cache, &width, &height);
  if (width <= 0 || height <= 0) return false;

  RenColor clear = rencache_detect_frame_clear_color(ren_cache);
  win32_frame_set_background(ren_cache->window, clear);
  /* A hosted window keeps its last frame, so a frame redraws only the cells that changed. */
  bool hosted = anvil_hosted_surface_is_window(ren_cache->window);
  int rect_count = hosted ? rencache_find_changed_rects(ren_cache) : 0;
  RenRect screen = ren_cache->screen_rect, first = ren_cache->rect_buf[0];
  bool whole = rect_count == 1 && first.x == screen.x && first.y == screen.y
    && first.width == screen.width && first.height == screen.height;
  bool kept = false;
  if (!anvil_d3d11_begin_frame(ren_cache->window, width, height, clear,
                               hosted && !whole && rect_count <= RENCACHE_D3D11_REGIONS_MAX ? &kept : NULL)) {
    if (hosted) rencache_invalidate(ren_cache);
    return false;
  }
  uint64_t command_replay_start = SDL_GetPerformanceCounter();

  const char *fail_reason = NULL;
  if (!kept) fail_reason = rencache_replay_d3d11(ren_cache, NULL);
  for (int i = 0; kept && i < rect_count && !fail_reason; i++) {
    RenRect region = ren_cache->rect_buf[i];
    fail_reason = anvil_d3d11_begin_region(ren_cache->window, region, clear)
      ? rencache_replay_d3d11(ren_cache, &region) : "begin_region";
  }
  if (fail_reason) goto fail;
  /* End the canvases that no region reached. */
  for (Command *cmd = NULL; kept && next_command(ren_cache, &cmd);) {
    DrawCanvasCommand *cvcmd = (DrawCanvasCommand*)&cmd->command;
    if (cmd->type == DRAW_CANVAS && cvcmd->canvas->frame_active) rencache_end_frame(cvcmd->canvas);
  }

  g_rencache_frame_stats.command_replay_ms = rencache_perf_ms(
    command_replay_start, SDL_GetPerformanceCounter()
  );
  if (!anvil_d3d11_end_frame(ren_cache->window)) {
    if (hosted) rencache_invalidate(ren_cache);
    return false;
  }
  /* The shell shows hosted surfaces; their SDL window stays hidden. */
  if (!anvil_hosted_surface_is_window(ren_cache->window)) {
    SDL_ShowWindow(ren_cache->window);
    if (!ren_cache->window_shown) {
      SDL_RaiseWindow(ren_cache->window);
#ifdef _WIN32
      rencache_activate_window(ren_cache->window);
#endif
      ren_cache->window_shown = true;
    }
    rencache_note_direct_present(ren_cache->window);
  }
  if (hosted) rencache_swap_cells(ren_cache);
  ren_text_stats_end_frame();
  g_rencache_last_frame_stats = g_rencache_frame_stats;
  ren_cache->command_buf_idx = 0;
  ren_cache->frame_active = false;
  return true;

fail:
  g_rencache_frame_stats.command_replay_ms = rencache_perf_ms(
    command_replay_start, SDL_GetPerformanceCounter()
  );
  anvil_d3d11_abort_frame_reason(ren_cache->window, fail_reason);
  if (hosted) rencache_invalidate(ren_cache);
  return false;
}

void rencache_end_frame(RenCache *ren_cache) {
  if (!ren_cache) return;
  if (ren_cache->frame_failed) {
    ren_cache->command_buf_idx = 0;
    ren_cache->resize_issue = false;
    ren_cache->frame_active = false;
    if (ren_cache->window) {
      ren_text_stats_end_frame();
      g_rencache_last_frame_stats = g_rencache_frame_stats;
    }
    return;
  }
  if (ren_cache->window && anvil_hosted_surface_is_window(ren_cache->window)) {
    RenColor clear = rencache_detect_frame_clear_color(ren_cache);
    anvil_hosted_surface_set_background(ren_cache->window,
      (uint32_t)clear.r | (uint32_t)clear.g << 8 | (uint32_t)clear.b << 16 | (uint32_t)clear.a << 24);
  }
  if (rencache_try_d3d11_command_frame(ren_cache)) return;

  int rect_count = rencache_find_changed_rects(ren_cache);
  Command *cmd = NULL;
  RenTransform transform = identity_transform();
  RenTransform transform_stack[RENCACHE_TRANSFORM_STACK_MAX];
  int transform_depth = 0;

  RenSurface rs = rencache_get_surface(ren_cache);
  /* redraw updated regions */
  for (int i = 0; i < rect_count; i++) {
    /* draw */
    RenRect r = ren_cache->rect_buf[i];
    ren_set_clip_rect(&rs, r);
    RenRect logical_clip = ren_cache->screen_rect;
    transform = identity_transform();
    transform_depth = 0;

    cmd = NULL;
    while (next_command(ren_cache, &cmd)) {
      SetClipCommand *ccmd = (SetClipCommand*)&cmd->command;
      DrawRectCommand *rcmd = (DrawRectCommand*)&cmd->command;
      DrawRoundedRectCommand *rrcmd = (DrawRoundedRectCommand*)&cmd->command;
      DrawRectGridCommand *gcmd = (DrawRectGridCommand*)&cmd->command;
      DrawTextCommand *tcmd = (DrawTextCommand*)&cmd->command;
      DrawBezierCommand *bcmd = (DrawBezierCommand*)&cmd->command;
      DrawCanvasCommand *cvcmd = (DrawCanvasCommand*)&cmd->command;
      DrawPixelsCommand *pcmd = (DrawPixelsCommand*)&cmd->command;
      switch (cmd->type) {
        case SET_CLIP:
          logical_clip = ccmd->rect;
          ren_set_clip_rect(
            &rs, intersect_rects(transform_rect(logical_clip, transform), r)
          );
          break;
        case PUSH_TRANSFORM:
          if (transform_depth < RENCACHE_TRANSFORM_STACK_MAX) {
            transform_stack[transform_depth++] = transform;
            transform = compose_transform(
              transform, (PushTransformCommand*)&cmd->command
            );
          }
          ren_set_clip_rect(
            &rs, intersect_rects(transform_rect(logical_clip, transform), r)
          );
          break;
        case POP_TRANSFORM:
          if (transform_depth > 0) transform = transform_stack[--transform_depth];
          ren_set_clip_rect(
            &rs, intersect_rects(transform_rect(logical_clip, transform), r)
          );
          break;
        case DRAW_RECT:
          ren_draw_rect(
            &rs, transform_rect(rcmd->rect, transform),
            transform_color(rcmd->color, transform),
            rcmd->replace && transform.opacity >= 1.0f
          );
          break;
        case DRAW_ROUNDED_RECT:
          ren_draw_rounded_rect(
            &rs, transform_rect(rrcmd->shape, transform),
            rrcmd->radius * transform.scale,
            transform_color(rrcmd->color, transform),
            transform_color(rrcmd->bottom, transform),
            rrcmd->softness * transform.scale,
            rrcmd->stroke * transform.scale
          );
          break;
        case DRAW_RECT_GRID:
          for (int i = 0; i < gcmd->count; i++) {
            RenRect item = rencache_rect_from_floats(gcmd->x + gcmd->step_x * (float)i, gcmd->y, gcmd->w, gcmd->h);
            ren_draw_rect(
              &rs, transform_rect(item, transform),
              transform_color(gcmd->color, transform), false
            );
          }
          break;
        case DRAW_TEXT:
          ren_font_group_set_tab_size(tcmd->fonts, tcmd->tab_size);
          if (tcmd->cell_count) {
            RenRect text_clip = intersect_rects(transform_rect(logical_clip, transform), r);
            ren_set_clip_rect(
              &rs, intersect_rects(text_clip, transform_rect(tcmd->rect, transform))
            );
            ren_draw_text_cells_transformed(
              &rs, tcmd->fonts, tcmd->text, tcmd->len,
              (const uint8_t *)tcmd->text + tcmd->len + 1, tcmd->cell_count,
              tcmd->text_x, tcmd->text_y, tcmd->cell_width, tcmd->color, transform
            );
            ren_set_clip_rect(&rs, text_clip);
            break;
          }
          ren_draw_text_transformed(
            &rs, tcmd->fonts, tcmd->text, tcmd->len,
            tcmd->text_x, tcmd->rect.y,
            tcmd->color, tcmd->tab, transform
          );
          break;
        case DRAW_POLY: {
          RenPoint *points = SDL_malloc(sizeof(RenPoint) * bcmd->npoints);
          if (!points) break;
          for (int point = 0; point < bcmd->npoints; point++) {
            points[point] = bcmd->points[point];
            points[point].x = (int)lroundf(
              transform.offset_x + points[point].x * transform.scale
            );
            points[point].y = (int)lroundf(
              transform.offset_y + points[point].y * transform.scale
            );
          }
          ren_draw_poly(
            &rs, points, bcmd->npoints,
            transform_color(bcmd->color, transform)
          );
          SDL_free(points);
        }
          break;
        case DRAW_CANVAS:
          rencache_end_frame(cvcmd->canvas);
          ren_draw_canvas_scaled(
            &rs, cvcmd->canvas->rensurface.surface,
            transform_image_rect(cvcmd->rect, transform),
            transform_color(cvcmd->color, transform)
          );
          break;
        case DRAW_PIXELS: {
          if (transform.scale == 1.0f && transform.offset_x == 0.0f
              && transform.offset_y == 0.0f && transform.opacity >= 1.0f) {
            ren_draw_pixels(&rs, pcmd->rect, pcmd->bytes, pcmd->len);
            break;
          }
          const SDL_PixelFormatDetails *details = SDL_GetPixelFormatDetails(
            SDL_PIXELFORMAT_RGBA32
          );
          int pitch = details->bytes_per_pixel * (int)pcmd->rect.width;
          if (pcmd->len < (size_t)pitch * (size_t)pcmd->rect.height) break;
          SDL_Surface *surface = SDL_CreateSurfaceFrom(
            pcmd->rect.width, pcmd->rect.height, SDL_PIXELFORMAT_RGBA32,
            pcmd->bytes, pitch
          );
          if (!surface) break;
          SDL_SetSurfaceBlendMode(
            surface, transform.opacity < 1.0f
              ? SDL_BLENDMODE_BLEND : SDL_BLENDMODE_NONE
          );
          ren_draw_canvas_scaled(
            &rs, surface, transform_image_rect(pcmd->rect, transform),
            transform_color((RenColor){255, 255, 255, 255}, transform)
          );
          SDL_DestroySurface(surface);
        }
          break;
      }
    }

    if (show_debug) {
      RenColor color = { rand(), rand(), rand(), 50 };
      ren_draw_rect(&rs, r, color, false);
    }
  }

  /* update dirty rects */
  if (rect_count > 0 && ren_cache->window) {
    rencache_update_rects(ren_cache, ren_cache->rect_buf, rect_count);
  } else if (rect_count > 0 && rs.surface) {
    SDL_PropertiesID props = SDL_GetSurfaceProperties(rs.surface);
    SDL_SetNumberProperty(props, "anvil_d3d11_generation",
                          SDL_GetNumberProperty(props, "anvil_d3d11_generation", 0) + 1);
    anvil_d3d11_note_surface_generation();
  }

  rencache_swap_cells(ren_cache);
  if (ren_cache->window) {
    ren_text_stats_end_frame();
    g_rencache_last_frame_stats = g_rencache_frame_stats;
  }
  ren_cache->command_buf_idx = 0;
  ren_cache->frame_active = false;
}

struct RenCapture {
  const RenCache *cache;
  RenRect screen_rect;
  uint32_t font_free_count;
  uint32_t cache_free_count;
  /* The clip that the range leaves active, so later commands cull the same way. */
  bool sets_clip;
  RenRect clip;
  size_t commands;
  size_t len;
  uint8_t bytes[];
};

RenCaptureResult rencache_capture_begin(RenCache *ren_cache) {
  if (!ren_cache || !ren_cache->frame_active) return REN_CAPTURE_NO_FRAME;
  if (ren_cache->frame_failed) return REN_CAPTURE_FRAME_FAILED;
  if (ren_cache->capture_open) return REN_CAPTURE_ALREADY_OPEN;
  ren_cache->capture_open = true;
  ren_cache->capture_start = ren_cache->command_buf_idx;
  return REN_CAPTURE_OK;
}

RenCaptureResult rencache_capture_end(RenCache *ren_cache, RenCapture **out) {
  *out = NULL;
  if (!ren_cache || !ren_cache->frame_active) return REN_CAPTURE_NO_FRAME;
  if (!ren_cache->capture_open) return REN_CAPTURE_NOT_OPEN;
  ren_cache->capture_open = false;
  /* A failed frame drops its commands, so the start no longer marks a command. */
  if (ren_cache->frame_failed || ren_cache->capture_start > ren_cache->command_buf_idx)
    return REN_CAPTURE_FRAME_FAILED;

  size_t start = ren_cache->capture_start, end = ren_cache->command_buf_idx;
  bool sets_clip = false;
  RenRect clip = { 0 };
  size_t commands = 0;
  int depth = 0;
  for (size_t at = start; at < end; ) {
    Command *cmd = (Command*)(ren_cache->command_buf + at);
    switch (cmd->type) {
      case DRAW_PIXELS: return REN_CAPTURE_PIXELS;
      case SET_CLIP:
        sets_clip = true;
        clip = ((SetClipCommand*)&cmd->command)->rect;
        break;
      case PUSH_TRANSFORM: depth++; break;
      case POP_TRANSFORM:
        if (--depth < 0) return REN_CAPTURE_TRANSFORM;
        break;
      default: break;
    }
    commands++;
    at += cmd->size;
  }
  if (depth != 0) return REN_CAPTURE_TRANSFORM;

  RenCapture *capture = SDL_malloc(sizeof(RenCapture) + (end - start));
  if (!capture) return REN_CAPTURE_NO_MEMORY;
  anvil_memory_account(ANVIL_MEMORY_RENDER_BUFFERS, sizeof(RenCapture) + (end - start), 1);
  capture->cache = ren_cache;
  capture->screen_rect = ren_cache->screen_rect;
  capture->font_free_count = ren_font_free_count();
  capture->cache_free_count = cache_free_count;
  capture->sets_clip = sets_clip;
  capture->clip = clip;
  capture->commands = commands;
  capture->len = end - start;
  memcpy(capture->bytes, ren_cache->command_buf + start, end - start);
  *out = capture;
  return REN_CAPTURE_OK;
}

RenCaptureResult rencache_capture_draw(RenCache *ren_cache, const RenCapture *capture) {
  if (!ren_cache || !ren_cache->frame_active) return REN_CAPTURE_NO_FRAME;
  if (ren_cache->frame_failed) return REN_CAPTURE_FRAME_FAILED;
  if (capture->cache != ren_cache) return REN_CAPTURE_OTHER_TARGET;
  if (capture->screen_rect.width != ren_cache->screen_rect.width
    || capture->screen_rect.height != ren_cache->screen_rect.height) {
    return REN_CAPTURE_SCREEN_CHANGED;
  }
  /* A freed Font can leave a pointer to freed memory, so check before reading any. */
  if (capture->font_free_count != ren_font_free_count()) return REN_CAPTURE_FONT_FREED;
  if (capture->cache_free_count != cache_free_count) return REN_CAPTURE_CANVAS_FREED;
  for (size_t at = 0; at < capture->len; ) {
    const Command *cmd = (const Command*)(capture->bytes + at);
    if (cmd->type == DRAW_TEXT) {
      const DrawTextCommand *text = (const DrawTextCommand*)&cmd->command;
      for (int index = 0; index < FONT_FALLBACK_MAX && text->fonts[index]; index++) {
        if (ren_font_get_generation(text->fonts[index]) != text->font_generations[index]
          || ren_font_get_surface_scale(text->fonts[index]) != text->font_surface_scales[index]) {
          return REN_CAPTURE_STALE_FONT;
        }
      }
    }
    at += cmd->size;
  }

  if (!reserve_command_bytes(ren_cache, capture->len, false)) return REN_CAPTURE_FRAME_FAILED;
  uint8_t *copy = ren_cache->command_buf + ren_cache->command_buf_idx;
  memcpy(copy, capture->bytes, capture->len);
  ren_cache->command_buf_idx += capture->len;
  /* Prepare each canvas as a live draw does. Its current content shows. */
  for (size_t at = 0; at < capture->len; ) {
    Command *cmd = (Command*)(copy + at);
    if (cmd->type == DRAW_CANVAS) {
      DrawCanvasCommand *canvas_cmd = (DrawCanvasCommand*)&cmd->command;
      canvas_cmd->content_version = canvas_cmd->canvas->content_version;
      rencache_begin_frame(canvas_cmd->canvas);
      if (ren_cache->window) g_rencache_frame_stats.canvas_commands++;
    }
    at += cmd->size;
  }
  if (capture->sets_clip) ren_cache->last_clip_rect = capture->clip;
  if (ren_cache->window) {
    g_rencache_frame_stats.commands += (int)capture->commands;
    g_rencache_frame_stats.command_bytes += capture->len;
    g_rencache_frame_stats.capture_replays++;
    g_rencache_frame_stats.capture_commands_replayed += (int)capture->commands;
  }
  return REN_CAPTURE_OK;
}

void rencache_capture_free(RenCapture *capture) {
  if (capture) anvil_memory_account(ANVIL_MEMORY_RENDER_BUFFERS, -(int64_t)(sizeof(RenCapture) + capture->len), -1);
  SDL_free(capture);
}

const char *rencache_capture_result_string(RenCaptureResult result) {
  switch (result) {
    case REN_CAPTURE_OK: return "ok";
    case REN_CAPTURE_NO_FRAME: return "no_frame";
    case REN_CAPTURE_ALREADY_OPEN: return "already_open";
    case REN_CAPTURE_NOT_OPEN: return "not_open";
    case REN_CAPTURE_PIXELS: return "pixels";
    case REN_CAPTURE_TRANSFORM: return "transform";
    case REN_CAPTURE_NO_MEMORY: return "no_memory";
    case REN_CAPTURE_OTHER_TARGET: return "other_target";
    case REN_CAPTURE_SCREEN_CHANGED: return "screen_changed";
    case REN_CAPTURE_FONT_FREED: return "font_freed";
    case REN_CAPTURE_CANVAS_FREED: return "canvas_freed";
    case REN_CAPTURE_STALE_FONT: return "stale_font";
    case REN_CAPTURE_FRAME_FAILED: return "frame_failed";
  }
  return "unknown";
}

RenSurface rencache_get_surface(RenCache *ren_cache) {
#ifdef ANVIL_USE_SDL_RENDERER
  return ren_cache->rensurface;
#else
  if (ren_cache->window) {
    SDL_Surface *surface = SDL_GetWindowSurface(ren_cache->window);
    if (!surface) {
      fprintf(stderr, "Error getting window surface: %s", SDL_GetError());
      exit(1);
    }
    return (RenSurface){.surface = surface, .scale_x = 1, .scale_y = 1};
  } else if (!ren_cache->rensurface.surface) {
    fprintf(stderr, "RenCache surface not initialized");
    exit(1);
  }
  return ren_cache->rensurface;
#endif
}

void rencache_get_size(RenCache *ren_cache, int *w, int *h) {
#ifdef ANVIL_USE_SDL_RENDERER
  if (w) *w = 0;
  if (h) *h = 0;
  if (ren_cache && ren_cache->window && ren_cache->window_width > 0 && ren_cache->window_height > 0) {
    if (w) *w = ren_cache->window_width;
    if (h) *h = ren_cache->window_height;
    return;
  }
#endif
  if (!ren_cache) return;
  RenSurface rs = rencache_get_surface(ren_cache);
  ren_get_size(&rs, w, h);
}


void rencache_update_rects(RenCache *rc, RenRect *rects, int count) {
  // TODO: Does not work nicely with multiple windows
  static bool initial_window = true;
  if (rc->window && anvil_hosted_surface_is_window(rc->window)) {
    /* Too many dirty rects publish the whole surface. */
    SDL_Rect dirty[64];
    RenSurface rs = rencache_get_surface(rc);
    int dirty_count = count <= (int)SDL_arraysize(dirty) ? count : 0;
    for (int i = 0; i < dirty_count; i++) {
      dirty[i] = (SDL_Rect){
        (int)(rects[i].x * rs.scale_x), (int)(rects[i].y * rs.scale_y),
        (int)(rects[i].width * rs.scale_x), (int)(rects[i].height * rs.scale_y)
      };
    }
    anvil_hosted_surface_publish_software(rc->window, rs.surface, dirty, dirty_count);
    return;
  }
  if (rc->window){
#ifdef ANVIL_USE_SDL_RENDERER
    bool presented = anvil_d3d11_present(rc->window, rc->rensurface.surface,
                                          rc->rensurface.scale_x, rc->rensurface.scale_y,
                                          rects, count);
    if (!presented) {
      const float scale_x = rc->rensurface.scale_x;
      const float scale_y = rc->rensurface.scale_y;
      for (int i = 0; i < count; i++) {
        const RenRect *r = &rects[i];
        const int x = scale_x * r->x, y = scale_y * r->y;
        const int w = scale_x * r->width, h = scale_y * r->height;
        const SDL_Rect sr = {.x = x, .y = y, .w = w, .h = h};
        uint8_t *pixels = ((uint8_t *) rc->rensurface.surface->pixels) + y * rc->rensurface.surface->pitch + x * SDL_BYTESPERPIXEL(rc->rensurface.surface->format);
        SDL_UpdateTexture(rc->texture, &sr, pixels, rc->rensurface.surface->pitch);
      }
      SDL_RenderTexture(rc->renderer, rc->texture, NULL, NULL);
      SDL_RenderPresent(rc->renderer);
#ifdef _WIN32
      /* A window without a Win32 handle, such as one of the dummy video driver in tests, is not composed. */
      if (rencache_get_hwnd(rc->window)) DwmFlush();
#endif
    }
#else
    SDL_UpdateWindowSurfaceRects(rc->window, (SDL_Rect*) rects, count);
#endif
    if (initial_window) {
      SDL_ShowWindow(rc->window);
      if (!rc->window_shown) {
        SDL_RaiseWindow(rc->window);
#ifdef _WIN32
        rencache_activate_window(rc->window);
#endif
        rc->window_shown = true;
      }
      initial_window = false;
    }
    rencache_note_direct_present(rc->window);
  }
}
