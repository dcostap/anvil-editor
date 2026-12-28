#include "terminal_page.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool anvil_text_lines_init(AnvilTextLines *lines, const char *text, size_t length) {
  size_t count = 1;
  for (size_t i = 0; i < length; i++) count += text[i] == '\n';
  *lines = (AnvilTextLines){ .text = text, .offsets = malloc((count + 1) * sizeof(size_t)), .count = count };
  if (!lines->offsets) return false;
  size_t line = 0;
  lines->offsets[line++] = 0;
  for (size_t i = 0; i < length; i++) if (text[i] == '\n') lines->offsets[line++] = i + 1;
  lines->offsets[line] = length + 1;
  return true;
}

void anvil_text_lines_free(AnvilTextLines *lines) {
  free(lines->offsets);
  *lines = (AnvilTextLines){0};
}

static size_t line_length(const AnvilTextLines *lines, size_t line) {
  return lines->offsets[line + 1] - 1 - lines->offsets[line];
}

uint64_t anvil_text_line_hash(const AnvilTextLines *lines, size_t line) {
  uint64_t hash = 14695981039346656037ull;
  const char *text = lines->text + lines->offsets[line];
  for (size_t i = 0, length = line_length(lines, line); i < length; i++) {
    hash = (hash ^ (uint8_t)text[i]) * 1099511628211ull;
  }
  return hash;
}

static char fold(char ch) { return ch >= 'A' && ch <= 'Z' ? (char)(ch + 32) : ch; }

static bool contains(const char *text, size_t length, const char *query, size_t query_length) {
  if (query_length > length) return false;
  for (size_t i = 0; i <= length - query_length; i++) {
    size_t at = 0;
    while (at < query_length && fold(text[i + at]) == fold(query[at])) at++;
    if (at == query_length) return true;
  }
  return false;
}

static const char SEPARATOR[] = "--\n";
#define SEPARATOR_LENGTH (sizeof(SEPARATOR) - 1)
/* Space for the note at the end of a line that is longer than the page. */
#define CUT_NOTE 40

bool anvil_terminal_page(const AnvilTextLines *lines, const AnvilTerminalPageOptions *options, AnvilTerminalPage *page) {
  size_t last = options->last < lines->count ? options->last : lines->count;
  size_t first = options->first < last ? options->first : last;
  size_t count = last - first;
  *page = (AnvilTerminalPage){ .first = first, .last = last };
  bool filtered = options->query && options->query_length;
  uint8_t *keep = NULL;
  if (filtered && count) {
    keep = calloc(count, 1);
    if (!keep) return false;
    size_t marked = first; /* Lines before this one are done, so overlapping contexts cost nothing extra. */
    for (size_t line = first; line < last; line++) {
      if (!contains(lines->text + lines->offsets[line], line_length(lines, line),
          options->query, options->query_length)) continue;
      page->matches++;
      size_t from = line - first > options->context ? line - options->context : first;
      size_t to = last - line - 1 > options->context ? line + options->context + 1 : last;
      if (from < marked) from = marked;
      for (; from < to; from++) keep[from - first] = 1;
      marked = to;
    }
  }
  if (!options->max_bytes || !count) { free(keep); return true; }

  /* Choose whole lines from one end until the page is full. */
  size_t used = 0, taken = 0, from = last, to = first, previous = 0, cut = 0;
  for (size_t step = 0; step < count; step++) {
    size_t line = options->from_start ? first + step : last - 1 - step;
    if (keep && !keep[line - first]) continue;
    size_t gap = taken && (line > previous ? line - previous : previous - line) > 1 ? SEPARATOR_LENGTH : 0;
    size_t cost = line_length(lines, line) + 1 + gap;
    if (cost > options->max_bytes - used) {
      page->stopped = true;
      if (taken) break;
      cut = options->max_bytes > CUT_NOTE ? options->max_bytes - CUT_NOTE : 1;
      /* Never cut inside a UTF-8 character. */
      while (cut && ((uint8_t)lines->text[lines->offsets[line] + cut] & 0xc0) == 0x80) cut--;
      cost = options->max_bytes;
    }
    used += cost;
    taken++;
    previous = line;
    if (line < from) from = line;
    if (line + 1 > to) to = line + 1;
    if (cut) break;
  }
  if (cut) {
    /* The cut line is delivered. Report more only when other kept lines remain. */
    page->stopped = false;
    for (size_t line = first; line < last && !page->stopped; line++) {
      page->stopped = line != previous && (!keep || keep[line - first]);
    }
  }
  if (page->stopped && taken) {
    if (options->from_start) page->last = to;
    else page->first = from;
  }
  page->text = malloc(used + CUT_NOTE + 1);
  if (!page->text) { free(keep); return false; }
  char *out = page->text;
  bool any = false;
  for (size_t line = from; line < to; line++) {
    if (keep && !keep[line - first]) continue;
    if (any && line - previous > 1) { memcpy(out, SEPARATOR, SEPARATOR_LENGTH); out += SEPARATOR_LENGTH; }
    size_t length = line_length(lines, line);
    size_t copied = cut ? cut : length;
    memcpy(out, lines->text + lines->offsets[line], copied);
    out += copied;
    if (cut) out += snprintf(out, CUT_NOTE, " [+%llu bytes]", (unsigned long long)(length - cut));
    *out++ = '\n';
    previous = line;
    any = true;
  }
  if (any) out--; /* No newline after the last line. */
  *out = 0;
  page->length = (size_t)(out - page->text);
  free(keep);
  return true;
}
