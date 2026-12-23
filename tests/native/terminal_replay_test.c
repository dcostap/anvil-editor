#include <ghostty/vt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../../src/terminal_model.h"
#include "../../src/terminal_snapshot.h"
#include "../../src/memory_stats.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); return 1; } } while (0)

static int compare(GhosttyTerminal a, GhosttyTerminal b) {
  const GhosttyTerminalData fields[] = { GHOSTTY_TERMINAL_DATA_CURSOR_X,
    GHOSTTY_TERMINAL_DATA_CURSOR_Y, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS,
    GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN };
  for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); i++) {
    size_t av = 0, bv = 0;
    CHECK(ghostty_terminal_get(a, fields[i], &av) == GHOSTTY_SUCCESS);
    CHECK(ghostty_terminal_get(b, fields[i], &bv) == GHOSTTY_SUCCESS);
    CHECK(av == bv);
  }
  GhosttyFormatter fa = NULL, fb = NULL;
  bool trim = false;
  uint8_t *at = NULL, *bt = NULL;
  size_t al = 0, bl = 0;
  CHECK(ghostty_formatter_terminal_new(&terminal_allocator, &fa, a) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_terminal_new(&terminal_allocator, &fb, b) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_set(fa, GHOSTTY_FORMATTER_OPT_TRIM, &trim) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_set(fb, GHOSTTY_FORMATTER_OPT_TRIM, &trim) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_format_alloc(fa, &terminal_allocator, &at, &al) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_format_alloc(fb, &terminal_allocator, &bt, &bl) == GHOSTTY_SUCCESS);
  CHECK(al == bl && memcmp(at, bt, al) == 0);
  ghostty_free(&terminal_allocator, at, al); ghostty_free(&terminal_allocator, bt, bl);
  ghostty_formatter_free(fa); ghostty_formatter_free(fb);
  return 0;
}

static int round_trip(int alternate, int utf8) {
  uint64_t before = anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes;
  GhosttyTerminal a = NULL, b = NULL;
  size_t lines = 1000;
  AnvilTerminalMemory owner = {0};
  GhosttyAllocator allocator = anvil_terminal_allocator(&owner);
  CHECK(anvil_terminal_model_new(&a, 20, 3, 8, 16, &lines, &allocator));
  CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes > before);
  CHECK(owner.bytes == anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes - before);
  const char *primary = "one\r\ntwo\r\nthree\r\nfour\r\nfive";
  ghostty_terminal_vt_write(a, (const uint8_t *)primary, strlen(primary));
  if (alternate) ghostty_terminal_vt_write(a, (const uint8_t *)"\033[?1049hALT\033[2;4H", 18);
  /* Snapshot between PTY reads, not just at a parser ground boundary. */
  const char *prefix = utf8 ? "\xe7\x95" : "\033[3";
  const char *suffix = utf8 ? "\x8c" : "1mred";
  ghostty_terminal_vt_write(a, (const uint8_t *)prefix, strlen(prefix));
  uint8_t *bytes = NULL; size_t length = 0;
  CHECK(ghostty_snapshot_encode_alloc(a, &terminal_allocator, &bytes, &length) == GHOSTTY_SUCCESS);
  GhosttySnapshotDecoder decoder = NULL;
  CHECK(ghostty_snapshot_decoder_new_buf(&terminal_allocator, &decoder, bytes, length) == GHOSTTY_SUCCESS);
  CHECK(ghostty_snapshot_decoder_ready(decoder, &b) == GHOSTTY_SUCCESS);
  GhosttyResult result;
  do { result = ghostty_snapshot_decoder_next(decoder); } while (result == GHOSTTY_SUCCESS);
  CHECK(result == GHOSTTY_NO_VALUE);
  size_t consumed = 0;
  CHECK(ghostty_snapshot_decoder_get(decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET,
    &consumed) == GHOSTTY_SUCCESS && consumed == length);
  ghostty_snapshot_decoder_free(decoder);
  CHECK(compare(a, b) == 0);
  ghostty_terminal_vt_write(a, (const uint8_t *)suffix, strlen(suffix));
  ghostty_terminal_vt_write(b, (const uint8_t *)suffix, strlen(suffix));
  CHECK(compare(a, b) == 0);
  if (alternate) {
    ghostty_terminal_vt_write(a, (const uint8_t *)"\033[?1049l", 8);
    ghostty_terminal_vt_write(b, (const uint8_t *)"\033[?1049l", 8);
    CHECK(compare(a, b) == 0);
  }
  ghostty_terminal_free(b); b = NULL;
  /* Neither truncated nor corrupt snapshots may publish a complete model. */
  CHECK(ghostty_snapshot_decoder_new_buf(&terminal_allocator, &decoder, bytes, length - 1) == GHOSTTY_SUCCESS);
  CHECK(ghostty_snapshot_decoder_decode(decoder, &b) != GHOSTTY_SUCCESS && !b);
  ghostty_snapshot_decoder_free(decoder);
  bytes[length - 1] ^= 1;
  CHECK(ghostty_snapshot_decoder_new_buf(&terminal_allocator, &decoder, bytes, length) == GHOSTTY_SUCCESS);
  CHECK(ghostty_snapshot_decoder_decode(decoder, &b) != GHOSTTY_SUCCESS && !b);
  ghostty_snapshot_decoder_free(decoder);
  ghostty_free(&terminal_allocator, bytes, length); ghostty_terminal_free(a);
  CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes == before);
  CHECK(owner.bytes == 0 && owner.objects == 0 && owner.peak_bytes > 0);
  return 0;
}

static bool disk_encode(GhosttyTerminal model, uint8_t **bytes, size_t *length) {
  return anvil_terminal_snapshot_encode(model, bytes, length) &&
    anvil_terminal_disk_snapshot_prepare(bytes, length, NULL);
}

static int disk_bounds(void) {
  GhosttyTerminal model = NULL, restored = NULL;
  size_t lines = 100000;
  CHECK(anvil_terminal_model_new(&model, 80, 24, 8, 16, &lines, &terminal_allocator));
  for (int i = 0; i < 40000; i++) {
    char line[128]; int count = snprintf(line, sizeof(line), "%06d a retained row with enough text to fill many history pages\r\n", i);
    ghostty_terminal_vt_write(model, (const uint8_t *)line, count);
  }
  const char *tail = "RECENT_DISK_SNAPSHOT_TEXT";
  ghostty_terminal_vt_write(model, (const uint8_t *)tail, strlen(tail));
  size_t before = 0, after = 0, kept = 0;
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &before);
  uint8_t *bytes = NULL; size_t length = 0;
  CHECK(disk_encode(model, &bytes, &length));
  CHECK(length <= ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT);
  CHECK(anvil_terminal_snapshot_decode(bytes, length, &restored));
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &after);
  ghostty_terminal_get(restored, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &kept);
  CHECK(before == after && kept <= before && kept > 0);
  GhosttyFormatter formatter = NULL;
  bool trim = false;
  CHECK(ghostty_formatter_terminal_new(&terminal_allocator, &formatter, restored) == GHOSTTY_SUCCESS);
  CHECK(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim) == GHOSTTY_SUCCESS);
  uint8_t *text = NULL; size_t text_length = 0;
  CHECK(ghostty_formatter_format_alloc(formatter, &terminal_allocator, &text, &text_length) == GHOSTTY_SUCCESS);
  CHECK(text_length >= strlen(tail));
  bool found = false;
  for (size_t i = 0; i + strlen(tail) <= text_length; i++) if (!memcmp(text + i, tail, strlen(tail))) found = true;
  CHECK(found);
  ghostty_free(&terminal_allocator, text, text_length); ghostty_formatter_free(formatter);
  ghostty_terminal_free(restored); free(bytes); bytes = NULL;
  /* An unfinished graphics payload cannot be trimmed as history. Reject it
     rather than publish an oversized or partial checkpoint. */
  ghostty_terminal_vt_write(model, (const uint8_t *)"\033_G", 3);
  size_t oversized = ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT + 1024;
  uint8_t *payload = malloc(oversized); CHECK(payload); memset(payload, 'A', oversized);
  ghostty_terminal_vt_write(model, payload, oversized); free(payload);
  CHECK(!disk_encode(model, &bytes, &length));
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &after);
  CHECK(before == after);
  ghostty_terminal_free(model); free(bytes);
  return 0;
}

/* Images are part of a snapshot and are no history. A screen with many images must still save its text. */
static int disk_images(void) {
  GhosttyTerminal model = NULL, restored = NULL;
  size_t lines = 100000;
  CHECK(anvil_terminal_model_new(&model, 80, 24, 8, 16, &lines, &terminal_allocator));
  const char *head = "TEXT_BEFORE_IMAGES\r\n", *tail = "TEXT_AFTER_IMAGES";
  ghostty_terminal_vt_write(model, (const uint8_t *)head, strlen(head));
  /* Four RGB images of 1000 x 1000 pixels, in chunks of 4096 base64 bytes. */
  char chunk[4096]; memset(chunk, 'A', sizeof(chunk));
  for (int image = 1; image <= 4; image++) {
    for (size_t left = 4000000, first = 1; left; first = 0) {
      size_t count = left > sizeof(chunk) ? sizeof(chunk) : left;
      char start[96];
      left -= count;
      int length = first ? snprintf(start, sizeof(start), "\033_Ga=T,q=2,f=24,s=1000,v=1000,c=10,r=4,i=%d,m=%d;", image, left > 0)
        : snprintf(start, sizeof(start), "\033_Gm=%d;", left > 0);
      ghostty_terminal_vt_write(model, (const uint8_t *)start, length);
      ghostty_terminal_vt_write(model, (const uint8_t *)chunk, count);
      ghostty_terminal_vt_write(model, (const uint8_t *)"\033\\", 2);
    }
    ghostty_terminal_vt_write(model, (const uint8_t *)"\r\n", 2);
  }
  ghostty_terminal_vt_write(model, (const uint8_t *)tail, strlen(tail));
  uint8_t *bytes = NULL, *text = NULL; size_t length = 0, text_length = 0;
  CHECK(anvil_terminal_snapshot_encode(model, &bytes, &length));
  CHECK(length > ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT);
  CHECK(anvil_terminal_disk_snapshot_prepare(&bytes, &length, NULL));
  /* The newest image stays. */
  CHECK(length <= ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT && length > 3000000);
  CHECK(anvil_terminal_snapshot_decode(bytes, length, &restored));
  CHECK(anvil_terminal_model_text(restored, &text, &text_length));
  bool before = false, after = false;
  for (size_t i = 0; i < text_length; i++) {
    if (text_length - i >= strlen(tail) && !memcmp(text + i, tail, strlen(tail))) after = true;
    if (text_length - i >= 18 && !memcmp(text + i, head, 18)) before = true;
  }
  CHECK(before && after);
  free(text); free(bytes);
  ghostty_terminal_free(restored); ghostty_terminal_free(model);
  return 0;
}

static int disk_atomic_and_quota(void) {
  char temp[MAX_PATH], directory[MAX_PATH + 40], path[MAX_PATH + 340], id[33];
  CHECK(GetTempPathA(MAX_PATH, temp));
  snprintf(directory, sizeof(directory), "%sanvil-snapshots-%lu", temp, (unsigned long)GetCurrentProcessId());
  CHECK(CreateDirectoryA(directory, NULL));
  GhosttyTerminal model = NULL, restored = NULL;
  CHECK(anvil_terminal_model_new(&model, 20, 3, 8, 16, NULL, &terminal_allocator));
  ghostty_terminal_vt_write(model, (const uint8_t *)"atomic saved screen", 19);
  uint8_t *bytes = NULL; size_t length = 0; DWORD error;
  CHECK(disk_encode(model, &bytes, &length));
  for (unsigned i = 0; i <= ANVIL_TERMINAL_PROJECT_SNAPSHOTS; i++) {
    snprintf(id, sizeof(id), "%032x", i);
    snprintf(path, sizeof(path), "%s/%s.snapshot", directory, id);
    CHECK(anvil_terminal_snapshot_store(path, "project-one", id, bytes, length, false, &error));
  }
  char pattern[MAX_PATH + 80]; snprintf(pattern, sizeof(pattern), "%s/*.snapshot", directory);
  WIN32_FIND_DATAA entry; HANDLE scan = FindFirstFileA(pattern, &entry); unsigned count = 0;
  CHECK(scan != INVALID_HANDLE_VALUE);
  do { count++; } while (FindNextFileA(scan, &entry)); FindClose(scan);
  CHECK(count == ANVIL_TERMINAL_PROJECT_SNAPSHOTS);
  /* An open Terminal has a record without a closed marker. Its screen stays, also when it is the oldest one. */
  char marker[MAX_PATH + 340], oldest[MAX_PATH + 340];
  for (unsigned i = 1; i <= ANVIL_TERMINAL_PROJECT_SNAPSHOTS; i++) {
    snprintf(marker, sizeof(marker), "%s/%032x.lua", directory, i);
    fclose(fopen(marker, "wb"));
    if (i % 2) continue;
    snprintf(marker, sizeof(marker), "%s/%032x.closed", directory, i);
    fclose(fopen(marker, "wb"));
  }
  snprintf(oldest, sizeof(oldest), "%s/%032x.snapshot", directory, 1);
  HANDLE file = CreateFileA(oldest, FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
  FILETIME past = { 0, 0x01d00000 };
  CHECK(file != INVALID_HANDLE_VALUE && SetFileTime(file, NULL, NULL, &past)); CloseHandle(file);
  char next_id[33], next_path[MAX_PATH + 340];
  /* More new Terminals than closed ones: then the count grows, and no open screen goes. */
  for (unsigned i = 100; i < 100 + ANVIL_TERMINAL_PROJECT_SNAPSHOTS; i++) {
    snprintf(marker, sizeof(marker), "%s/%032x.lua", directory, i);
    fclose(fopen(marker, "wb"));
    snprintf(next_id, sizeof(next_id), "%032x", i);
    snprintf(next_path, sizeof(next_path), "%s/%s.snapshot", directory, next_id);
    CHECK(anvil_terminal_snapshot_store(next_path, "project-one", next_id, bytes, length, false, &error));
    if (i == 100) CHECK(GetFileAttributesA(oldest) != INVALID_FILE_ATTRIBUTES);
  }
  for (unsigned i = 1; i <= ANVIL_TERMINAL_PROJECT_SNAPSHOTS; i++) {
    snprintf(next_path, sizeof(next_path), "%s/%032x.snapshot", directory, i);
    CHECK((GetFileAttributesA(next_path) != INVALID_FILE_ATTRIBUTES) == (i % 2 == 1));
    DeleteFileA(next_path);
  }
  for (unsigned i = 1; i < 100 + ANVIL_TERMINAL_PROJECT_SNAPSHOTS; i++) {
    static const char *const extensions[] = { "lua", "closed" };
    for (size_t j = 0; j < 2; j++) {
      snprintf(marker, sizeof(marker), "%s/%032x.%s", directory, i, extensions[j]);
      DeleteFileA(marker);
    }
  }
  CHECK(anvil_terminal_snapshot_store(path, "project-one", id, bytes, length, false, &error));
  CHECK(!anvil_terminal_snapshot_store(path, "project-one", id, bytes, length - 1, false, &error));
  GhosttyTerminal replacement = NULL;
  CHECK(anvil_terminal_model_new(&replacement, 20, 3, 8, 16, NULL, &terminal_allocator));
  ghostty_terminal_vt_write(replacement, (const uint8_t *)"unpublished text", 16);
  uint8_t *next = NULL; size_t next_length = 0;
  CHECK(disk_encode(replacement, &next, &next_length));
  HANDLE locked = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
    NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
  CHECK(locked != INVALID_HANDLE_VALUE);
  CHECK(!anvil_terminal_snapshot_store(path, "project-one", id, next, next_length, true, &error));
  CloseHandle(locked); free(next); ghostty_terminal_free(replacement);
  CHECK(anvil_terminal_snapshot_load(path, "project-one", id, &restored, &error));
  CHECK(compare(model, restored) == 0); ghostty_terminal_free(restored); restored = NULL;
  CHECK(!anvil_terminal_snapshot_load(path, "project-two", id, &restored, &error));
  snprintf(id, sizeof(id), "%032x", 999);
  snprintf(path, sizeof(path), "%s/%s.snapshot", directory, id);
  CHECK(anvil_terminal_snapshot_store(path, "project-two", id, bytes, length, true, &error));
  scan = FindFirstFileA(pattern, &entry); count = 0;
  CHECK(scan != INVALID_HANDLE_VALUE);
  do { count++; snprintf(path, sizeof(path), "%s/%s", directory, entry.cFileName); DeleteFileA(path); }
    while (FindNextFileA(scan, &entry)); FindClose(scan);
  CHECK(count == ANVIL_TERMINAL_PROJECT_SNAPSHOTS + 1);
  CHECK(RemoveDirectoryA(directory));
  free(bytes); ghostty_terminal_free(model);
  return 0;
}

/* Ghostty asks for page-aligned terminal pages. The allocator must honor each requested alignment. */
static int allocator_alignment(void) {
  const GhosttyAllocatorVtable *vt = terminal_allocator.vtable;
  uint64_t before = anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes;
  for (uint8_t alignment = 0; alignment <= 12; alignment++) {
    for (size_t len = 1; len <= 1 << 20; len *= 16) {
      size_t size = len;
      uint8_t *memory = vt->alloc(terminal_allocator.ctx, size, alignment, 0);
      CHECK(memory && (uintptr_t)memory % ((uintptr_t)1 << alignment) == 0);
      memset(memory, 0x5a, size);
      uint8_t *grown = vt->remap(terminal_allocator.ctx, memory, size, alignment, size * 4, 0);
      if (grown) {
        CHECK((uintptr_t)grown % ((uintptr_t)1 << alignment) == 0);
        CHECK(grown[0] == 0x5a && grown[size - 1] == 0x5a);
        memory = grown; size *= 4;
      }
      uint64_t allocated = anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes;
      CHECK(allocated >= before + size);
      CHECK(vt->alloc(NULL, SIZE_MAX, alignment, 0) == NULL);
      CHECK(vt->remap(NULL, memory, size, alignment, SIZE_MAX, 0) == NULL);
      CHECK(memory[0] == 0x5a && memory[len - 1] == 0x5a);
      CHECK(vt->resize(NULL, memory, size, alignment, 1, 0));
      CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes == allocated);
      size = 1;
      vt->free(terminal_allocator.ctx, memory, size, alignment, 0);
      CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes == before);
    }
  }
  return 0;
}

int main(void) {
  CHECK(allocator_alignment() == 0);
  CHECK(disk_bounds() == 0);
  CHECK(disk_images() == 0);
  CHECK(disk_atomic_and_quota() == 0);
  for (int alternate = 0; alternate <= 1; alternate++)
    for (int utf8 = 0; utf8 <= 1; utf8++) CHECK(round_trip(alternate, utf8) == 0);
  CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).bytes == 0);
  CHECK(anvil_memory_counter(ANVIL_MEMORY_TERMINAL_MODEL).objects == 0);
  puts("snapshots preserve both screens, history, cursor, and unfinished VT/UTF-8 input");
  return 0;
}
