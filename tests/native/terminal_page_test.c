#include "../../src/terminal_page.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #ok); failures++; } } while (0)

static AnvilTerminalPage read_page(const char *text, AnvilTerminalPageOptions options) {
  AnvilTextLines lines;
  AnvilTerminalPage page = {0};
  CHECK(anvil_text_lines_init(&lines, text, strlen(text)));
  if (!options.last) options.last = lines.count;
  if (options.query) options.query_length = strlen(options.query);
  CHECK(anvil_terminal_page(&lines, &options, &page));
  anvil_text_lines_free(&lines);
  return page;
}

static void expect(const char *text, AnvilTerminalPageOptions options, const char *wanted,
                   size_t first, size_t last, size_t matches, bool stopped) {
  AnvilTerminalPage page = read_page(text, options);
  const char *got = page.text ? page.text : "";
  if (strcmp(got, wanted) || page.first != first || page.last != last || page.matches != matches ||
      page.stopped != stopped || page.length != strlen(got)) {
    fprintf(stderr, "wanted <%s> %zu-%zu %zu %d\n   got <%s> %zu-%zu %zu %d\n", wanted, first, last, matches, stopped,
      got, page.first, page.last, page.matches, page.stopped);
    failures++;
  }
  free(page.text);
}

int main(void) {
#define OPTIONS(...) (AnvilTerminalPageOptions){ .max_bytes = 1000, __VA_ARGS__ }
  expect("", OPTIONS(0), "", 0, 1, 0, false);
  expect("a\n\nb", OPTIONS(0), "a\n\nb", 0, 3, 0, false);
  /* Whole lines only, from the chosen end. */
  expect("one\ntwo\nsix", (AnvilTerminalPageOptions){ .max_bytes = 8 }, "two\nsix", 1, 3, 0, true);
  expect("one\ntwo\nsix", (AnvilTerminalPageOptions){ .max_bytes = 8, .from_start = true }, "one\ntwo", 0, 2, 0, true);
  expect("one\ntwo\nsix", OPTIONS(.first = 1, .last = 2), "two", 1, 2, 0, false);
  expect("one\ntwo", OPTIONS(.first = 5, .last = 9), "", 2, 2, 0, false);
  /* A filter ignores ASCII case, merges contexts that touch and separates the others. */
  const char *log = "start\nERROR a\nx\nerror b\ny\nz\nw\nError c";
  expect(log, OPTIONS(.query = "error"), "ERROR a\n--\nerror b\n--\nError c", 0, 8, 3, false);
  expect(log, OPTIONS(.query = "error", .context = 1), "start\nERROR a\nx\nerror b\ny\n--\nw\nError c", 0, 8, 3, false);
  expect(log, OPTIONS(.query = "error", .context = (size_t)-1), log, 0, 8, 3, false);
  expect(log, OPTIONS(.query = "absent"), "", 0, 8, 0, false);
  expect(log, OPTIONS(.query = "a query longer than every line"), "", 0, 8, 0, false);
  /* A full page counts all matches and covers only the lines that it has. */
  expect(log, (AnvilTerminalPageOptions){ .query = "error", .max_bytes = 10 }, "Error c", 7, 8, 3, true);
  expect(log, (AnvilTerminalPageOptions){ .query = "error" }, "", 0, 8, 3, false);
  /* Invalid UTF-8 and bytes outside ASCII pass through unchanged. */
  expect("\xff\xfe ok\ncaf\xc3\xa9", OPTIONS(.query = "\xc3\xa9"), "caf\xc3\xa9", 0, 2, 1, false);

  /* A line longer than a page is cut between characters. Paging still moves past it. */
  size_t size = 5 * 1024 * 1024;
  char *text = malloc(size + 8);
  for (size_t i = 0; i < size; i += 2) memcpy(text + i, "\xc3\xa9", 2);
  memcpy(text + size, "\nend", 5);
  AnvilTerminalPage page = read_page(text, (AnvilTerminalPageOptions){ .max_bytes = 257, .last = 1 });
  CHECK(page.length <= 257 && strstr(page.text, " bytes]"));
  CHECK(((uint8_t)page.text[strcspn(page.text, " ") - 1] & 0xc0) == 0x80);
  CHECK(strcspn(page.text, " ") % 2 == 0);
  CHECK(page.first == 0 && page.last == 1 && !page.stopped);
  free(page.text);
  page = read_page(text, (AnvilTerminalPageOptions){ .max_bytes = 257 });
  CHECK(!strcmp(page.text, "end") && page.first == 1 && page.stopped);
  free(page.text);
  free(text);

  AnvilTextLines lines;
  CHECK(anvil_text_lines_init(&lines, "same\nsame\nother\n", 16));
  CHECK(lines.count == 4);
  CHECK(anvil_text_line_hash(&lines, 0) == anvil_text_line_hash(&lines, 1));
  CHECK(anvil_text_line_hash(&lines, 0) != anvil_text_line_hash(&lines, 2));
  CHECK(anvil_text_line_hash(&lines, 3) != anvil_text_line_hash(&lines, 2));
  anvil_text_lines_free(&lines);
  if (failures) fprintf(stderr, "%d failures\n", failures);
  return failures != 0;
}
