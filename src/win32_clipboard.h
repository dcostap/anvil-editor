#pragma once

#include <stdbool.h>

#if defined(_WIN32)

/* Writes UTF-8 text to the clipboard without a window. The Machine server has no SDL video subsystem, so SDL cannot
   reach the clipboard there. Line ends become \r\n. */
bool win32_clipboard_set_text(const char *text);

#else

static inline bool win32_clipboard_set_text(const char *text) { (void)text; return false; }

#endif
