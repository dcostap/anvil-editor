#ifndef ANVIL_TERMINAL_PAGE_H
#define ANVIL_TERMINAL_PAGE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The lines of a text. Line `i` is text[offsets[i]] up to offsets[i + 1] - 1. An empty text has one empty line. */
typedef struct { const char *text; size_t *offsets, count; } AnvilTextLines;
bool anvil_text_lines_init(AnvilTextLines *lines, const char *text, size_t length);
void anvil_text_lines_free(AnvilTextLines *lines);
uint64_t anvil_text_line_hash(const AnvilTextLines *lines, size_t line);

typedef struct {
  size_t first, last;       /* Read only the lines [first, last). */
  const char *query;        /* Keep only lines that contain this text, ignoring ASCII case. NULL keeps every line. */
  size_t query_length;
  size_t context;           /* Also keep this many lines around each match. */
  size_t max_bytes;         /* 0 counts matches and returns no text. */
  bool from_start;          /* Keep the oldest lines that fit, not the newest. */
} AnvilTerminalPageOptions;

typedef struct {
  char *text;               /* Free with free(). "--" separates kept lines that are not neighbors. */
  size_t length;
  size_t first, last;       /* The lines that this page covers. The next page starts outside them. */
  size_t matches;           /* All matches in the requested lines, also those that did not fit. */
  bool stopped;             /* Kept lines did not fit. */
} AnvilTerminalPage;

bool anvil_terminal_page(const AnvilTextLines *lines, const AnvilTerminalPageOptions *options, AnvilTerminalPage *page);
#endif
