#include "terminal_model.h"
#include "memory_stats.h"
#include <malloc.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <SDL3/SDL.h>
#include <SDL3_image/SDL_image.h>

/* Bound decoded pixels before SDL allocates a surface. File and shared-memory
 * image transfers remain disabled; only bytes from the terminal are decoded. */
#define TERMINAL_IMAGE_LIMIT (32u * 1024u * 1024u)

static uint32_t png_u32(const uint8_t *p) {
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static bool terminal_decode_png(void *userdata, const GhosttyAllocator *allocator,
    const uint8_t *data, size_t length, GhosttySysImage *out) {
  (void)userdata;
  if (length < 24 || memcmp(data, "\x89PNG\r\n\x1a\n", 8) ||
      png_u32(data + 8) != 13 || memcmp(data + 12, "IHDR", 4)) return false;
  uint32_t width = png_u32(data + 16), height = png_u32(data + 20);
  if (!width || !height || width > TERMINAL_IMAGE_LIMIT / 4 / height) return false;
  SDL_IOStream *stream = SDL_IOFromConstMem(data, length);
  if (!stream) return false;
  SDL_Surface *decoded = IMG_LoadPNG_IO(stream);
  SDL_CloseIO(stream);
  if (!decoded) return false;
  SDL_Surface *rgba = SDL_ConvertSurface(decoded, SDL_PIXELFORMAT_RGBA32);
  SDL_DestroySurface(decoded);
  if (!rgba) return false;
  if ((uint32_t)rgba->w != width || (uint32_t)rgba->h != height) {
    SDL_DestroySurface(rgba);
    return false;
  }
  size_t bytes = (size_t)width * height * 4;
  uint8_t *pixels = ghostty_alloc(allocator, bytes);
  if (pixels) {
    for (uint32_t y = 0; y < height; y++)
      memcpy(pixels + (size_t)y * width * 4,
        (uint8_t *)rgba->pixels + (size_t)y * rgba->pitch, (size_t)width * 4);
    *out = (GhosttySysImage){ .width = width, .height = height, .data = pixels, .data_len = bytes };
  }
  SDL_DestroySurface(rgba);
  return pixels != NULL;
}

static BOOL CALLBACK init_terminal_images(PINIT_ONCE once, PVOID param, PVOID *context) {
  (void)once; (void)param; (void)context;
  return ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, (const void *)terminal_decode_png) == GHOSTTY_SUCCESS;
}

static bool terminal_images_init(void) {
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  return InitOnceExecuteOnce(&once, init_terminal_images, NULL, NULL) != 0;
}

/* Ghostty passes alignment as a power of two. It asks for page-aligned terminal pages. */
static void account_terminal(void *ctx, int64_t bytes, int64_t objects) {
  anvil_memory_account(ANVIL_MEMORY_TERMINAL_MODEL, bytes, objects);
  AnvilTerminalMemory *memory = ctx;
  if (memory) {
    memory->bytes += bytes;
    memory->objects += objects;
    if (memory->bytes > memory->peak_bytes) memory->peak_bytes = memory->bytes;
  }
}

static void *terminal_alloc(
  void *ctx, size_t len, uint8_t alignment, uintptr_t ret_addr
) {
  (void)ret_addr;
  if (alignment >= sizeof(size_t) * CHAR_BIT) return NULL;
  size_t align = (size_t)1 << alignment;
  if (align < sizeof(void *)) align = sizeof(void *);
  if (len > SIZE_MAX - (align - 1) - sizeof(void *)) return NULL;
  /* MSVCRT has no _aligned_msize. Keep the base pointer so _msize includes
     the owned alignment padding, also after Ghostty shrinks a logical span. */
  void *base = malloc(len + align - 1 + sizeof(void *));
  if (!base) return NULL;
  void *memory = (void *)(((uintptr_t)base + sizeof(void *) + align - 1) & ~(uintptr_t)(align - 1));
  ((void **)memory)[-1] = base;
  account_terminal(ctx, _msize(base), 1);
  return memory;
}

static bool terminal_resize(
  void *ctx, void *memory, size_t memory_len, uint8_t alignment,
  size_t new_len, uintptr_t ret_addr
) {
  (void)ctx;
  (void)memory;
  (void)alignment;
  (void)ret_addr;
  return new_len <= memory_len;
}

static void terminal_free(
  void *ctx, void *memory, size_t memory_len, uint8_t alignment,
  uintptr_t ret_addr
);

static void *terminal_remap(
  void *ctx, void *memory, size_t memory_len, uint8_t alignment,
  size_t new_len, uintptr_t ret_addr
) {
  if (!memory) return terminal_alloc(ctx, new_len, alignment, ret_addr);
  if (!new_len) {
    terminal_free(ctx, memory, memory_len, alignment, ret_addr);
    return NULL;
  }
  void *next = terminal_alloc(ctx, new_len, alignment, ret_addr);
  if (next) {
    memcpy(next, memory, memory_len < new_len ? memory_len : new_len);
    terminal_free(ctx, memory, memory_len, alignment, ret_addr);
  }
  return next;
}

static void terminal_free(
  void *ctx, void *memory, size_t memory_len, uint8_t alignment,
  uintptr_t ret_addr
) {
  (void)memory_len;
  (void)alignment;
  (void)ret_addr;
  if (!memory) return;
  void *base = ((void **)memory)[-1];
  account_terminal(ctx, -(int64_t)_msize(base), -1);
  free(base);
}

static const GhosttyAllocatorVtable terminal_allocator_vtable = {
  .alloc = terminal_alloc,
  .resize = terminal_resize,
  .remap = terminal_remap,
  .free = terminal_free,
};

const GhosttyAllocator terminal_allocator = {
  .ctx = NULL,
  .vtable = &terminal_allocator_vtable,
};

GhosttyAllocator anvil_terminal_allocator(AnvilTerminalMemory *memory) {
  return (GhosttyAllocator){ .ctx = memory, .vtable = &terminal_allocator_vtable };
}

bool anvil_terminal_model_options(GhosttyTerminal model, const size_t *scrollback_lines) {
  /* ConPTY owns the live screen and keeps no history. Pulling saved history
     into it on a resize moves the visible prompt away from ConPTY's prompt. */
  bool pull_scrollback = false;
  if (ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK,
      &pull_scrollback) != GHOSTTY_SUCCESS) return false;
  uint64_t image_limit = TERMINAL_IMAGE_LIMIT;
  if (!terminal_images_init() || ghostty_terminal_set(model,
      GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &image_limit) != GHOSTTY_SUCCESS) return false;
  size_t max_bytes = 64u * 1024u * 1024u;
  if (scrollback_lines && (
      ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &max_bytes) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, scrollback_lines) != GHOSTTY_SUCCESS)) return false;
  /* Pi's OSC 133 A marker must not move the cursor during synchronized repaint. */
  bool fresh_line = false;
  if (ghostty_terminal_set(model,
      GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT_FRESH_LINE_IN_SYNCHRONIZED_OUTPUT,
      &fresh_line) != GHOSTTY_SUCCESS) return false;
  size_t continuation = ANVIL_TERMINAL_CONTINUATION_LIMIT;
  return ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
    &continuation) == GHOSTTY_SUCCESS;
}

bool anvil_terminal_model_new(GhosttyTerminal *model, uint16_t cols, uint16_t rows,
                              uint32_t cell_width, uint32_t cell_height,
                              const size_t *scrollback_lines, const GhosttyAllocator *allocator) {
  return terminal_images_init() &&
    ghostty_terminal_new(allocator, model, cols, rows) == GHOSTTY_SUCCESS &&
    anvil_terminal_model_options(*model, scrollback_lines) &&
    ghostty_terminal_resize(*model, cols, rows, cell_width, cell_height) == GHOSTTY_SUCCESS;
}

typedef struct { uint8_t *bytes; size_t length, capacity, limit; } SnapshotBuffer;

static bool snapshot_write(void *userdata, const uint8_t *bytes, size_t length) {
  SnapshotBuffer *buffer = userdata;
  if (length > buffer->limit - buffer->length) return false;
  size_t required = buffer->length + length;
  if (required > buffer->capacity) {
    size_t capacity = buffer->capacity ? buffer->capacity : 65536;
    while (capacity < required) capacity *= 2;
    uint8_t *next = realloc(buffer->bytes, capacity);
    if (!next) return false;
    buffer->bytes = next; buffer->capacity = capacity;
  }
  memcpy(buffer->bytes + buffer->length, bytes, length);
  buffer->length += length;
  return true;
}

static bool encode_limit(GhosttyTerminal model, uint8_t **bytes, size_t *length, size_t limit) {
  SnapshotBuffer buffer = { .limit = limit };
  *bytes = NULL; *length = 0;
  if (ghostty_snapshot_encode(model, (GhosttyWriter){ snapshot_write, &buffer }) != GHOSTTY_SUCCESS) {
    free(buffer.bytes); return false;
  }
  *bytes = buffer.bytes; *length = buffer.length;
  return true;
}

bool anvil_terminal_snapshot_encode(GhosttyTerminal model, uint8_t **bytes, size_t *length) {
  return encode_limit(model, bytes, length, ANVIL_TERMINAL_SNAPSHOT_LIMIT);
}

bool anvil_terminal_snapshot_decode(const uint8_t *bytes, size_t length, GhosttyTerminal *model) {
  GhosttySnapshotDecoder decoder = NULL;
  *model = NULL;
  size_t consumed = 0;
  bool ok = length <= ANVIL_TERMINAL_SNAPSHOT_LIMIT &&
    ghostty_snapshot_decoder_new_buf(&terminal_allocator, &decoder, bytes, length) == GHOSTTY_SUCCESS &&
    ghostty_snapshot_decoder_decode(decoder, model) == GHOSTTY_SUCCESS &&
    ghostty_snapshot_decoder_get(decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET, &consumed) == GHOSTTY_SUCCESS &&
    consumed == length;
  ghostty_snapshot_decoder_free(decoder);
  if (!ok && *model) { ghostty_terminal_free(*model); *model = NULL; }
  return ok;
}

bool anvil_terminal_disk_snapshot_prepare(uint8_t **bytes, size_t *length, GhosttyTerminal *decoded) {
  if (decoded) *decoded = NULL;
  GhosttyTerminal copy = NULL;
  bool ok = anvil_terminal_snapshot_decode(*bytes, *length, &copy);
  size_t continuation = ANVIL_TERMINAL_CONTINUATION_LIMIT;
  ok = ok && ghostty_terminal_set(copy, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &continuation) == GHOSTTY_SUCCESS;
  if (ok && *length > ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT) {
    /* Images are not history, so the trim below cannot remove them. Keep the newest ones in half of the space: the
       text is worth more. */
    uint64_t images = ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT / 2;
    GhosttyResult limited = ghostty_terminal_set(copy, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images);
    if (limited != GHOSTTY_SUCCESS && limited != GHOSTTY_UNSUPPORTED) ok = false;
    size_t budget = 0;
    ok = ok && ghostty_terminal_get(copy, GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES, &budget) == GHOSTTY_SUCCESS;
    uint8_t *trimmed = NULL; size_t count = 0;
    for (; ok; budget /= 2) {
      ok = ghostty_terminal_set(copy, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &budget) == GHOSTTY_SUCCESS;
      if (ok && encode_limit(copy, &trimmed, &count, ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT)) break;
      if (!budget) { ok = false; break; }
    }
    if (ok) { free(*bytes); *bytes = trimmed; *length = count; }
  }
  if (ok && decoded) *decoded = copy;
  else if (copy) ghostty_terminal_free(copy);
  return ok;
}

static bool format_text(GhosttyTerminal model, size_t first_row, bool unwrap, uint8_t **text, size_t *length) {
  *text = NULL; *length = 0;
  uint16_t cols = 0; size_t total_rows = 0;
  if (ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_COLS, &cols) != GHOSTTY_SUCCESS || !cols ||
      ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total_rows) != GHOSTTY_SUCCESS || !total_rows ||
      first_row >= total_rows)
    return false;
  GhosttyPoint start = { .tag = GHOSTTY_POINT_TAG_SCREEN,
    .value = { .coordinate = { .x = 0, .y = (uint32_t)first_row } } };
  GhosttyPoint end = { .tag = GHOSTTY_POINT_TAG_SCREEN,
    .value = { .coordinate = { .x = (uint16_t)(cols - 1), .y = (uint32_t)(total_rows - 1) } } };
  GhosttySelection selection = {0};
  if (ghostty_terminal_grid_ref(model, start, &selection.start) != GHOSTTY_SUCCESS ||
      ghostty_terminal_grid_ref(model, end, &selection.end) != GHOSTTY_SUCCESS) return false;
  GhosttyFormatter formatter = NULL;
  bool ok = ghostty_formatter_terminal_new(&terminal_allocator, &formatter, model) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS;
  size_t needed = 0;
  GhosttyResult result = ok ? ghostty_formatter_format_buf(formatter, NULL, 0, &needed) : GHOSTTY_INVALID_VALUE;
  ok = result == GHOSTTY_OUT_OF_SPACE || result == GHOSTTY_SUCCESS;
  uint8_t *buffer = ok ? malloc(needed ? needed : 1) : NULL;
  ok = buffer && (!needed || ghostty_formatter_format_buf(formatter, buffer, needed, &needed) == GHOSTTY_SUCCESS);
  ghostty_formatter_free(formatter);
  if (!ok) {
    free(buffer);
    return false;
  }
  *text = buffer; *length = needed;
  return true;
}

bool anvil_terminal_model_text(GhosttyTerminal model, uint8_t **text, size_t *length) {
  return format_text(model, 0, false, text, length);
}

bool anvil_terminal_model_lines(GhosttyTerminal model, size_t first_row, uint8_t **text, size_t *length) {
  return format_text(model, first_row, true, text, length);
}
