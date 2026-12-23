#pragma once

#include <stdbool.h>
#include <stddef.h>

#if defined(_WIN32)

/* Writes UTF-8 text to the clipboard without a window. The Machine server has no SDL video subsystem, so SDL cannot
   reach the clipboard there. Line ends become \r\n. */
bool win32_clipboard_set_text(const char *text);

/* The clipboard's text as UTF-8 when it has at most `max` UTF-16 units, or NULL. The caller frees it with free(). Any
   thread can call it. Another program can take long to give its text, so do not call it on the UI thread. */
char *win32_clipboard_get_text(size_t max);

#else

static inline bool win32_clipboard_set_text(const char *text) { (void)text; return false; }

#endif
