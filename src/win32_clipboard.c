#include "win32_clipboard.h"

#include <stdlib.h>
#include <windows.h>

bool win32_clipboard_set_text(const char *text) {
  /* CF_UNICODETEXT ends lines with \r\n. Count the \n without a \r before it. Invalid UTF-8 becomes U+FFFD. */
  int count = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
  if (count <= 0) return false;
  WCHAR *wide = HeapAlloc(GetProcessHeap(), 0, (size_t)count * sizeof(WCHAR));
  if (!wide) return false;
  MultiByteToWideChar(CP_UTF8, 0, text, -1, wide, count);
  size_t bare = 0;
  for (int i = 0; i < count; i++) if (wide[i] == L'\n' && (i == 0 || wide[i - 1] != L'\r')) bare++;
  HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, ((size_t)count + bare) * sizeof(WCHAR));
  WCHAR *out = memory ? GlobalLock(memory) : NULL;
  if (!out) {
    if (memory) GlobalFree(memory);
    HeapFree(GetProcessHeap(), 0, wide);
    return false;
  }
  for (int i = 0, j = 0; i < count; i++) {
    if (wide[i] == L'\n' && (i == 0 || wide[i - 1] != L'\r')) out[j++] = L'\r';
    out[j++] = wide[i];
  }
  GlobalUnlock(memory);
  HeapFree(GetProcessHeap(), 0, wide);
  /* With no owner window, EmptyClipboard makes SetClipboardData fail. A message-only window owns the data until it
     closes; the text stays. Another program can hold the clipboard for a moment. */
  HWND owner = CreateWindowExW(0, L"STATIC", NULL, 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, NULL, NULL);
  bool opened = false;
  for (int attempt = 0; owner && attempt < 5 && !(opened = OpenClipboard(owner)); attempt++) Sleep(10);
  bool ok = opened && EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, memory) != NULL;
  if (opened) CloseClipboard();
  if (owner) DestroyWindow(owner);
  if (!ok) GlobalFree(memory); /* The clipboard owns the memory only after SetClipboardData succeeds. */
  return ok;
}

char *win32_clipboard_get_text(size_t max) {
  if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return NULL;
  bool opened = false;
  for (int attempt = 0; attempt < 5 && !(opened = OpenClipboard(NULL)); attempt++) Sleep(10);
  if (!opened) return NULL;
  char *text = NULL;
  HGLOBAL memory = GetClipboardData(CF_UNICODETEXT);
  const WCHAR *wide = memory ? GlobalLock(memory) : NULL;
  if (wide) {
    /* The memory can be larger than the text, and another program can leave out the final zero. */
    size_t size = GlobalSize(memory) / sizeof(WCHAR), length = 0;
    while (length < size && length <= max && wide[length]) length++;
    if (length <= max) {
      int bytes = length ? WideCharToMultiByte(CP_UTF8, 0, wide, (int)length, NULL, 0, NULL, NULL) : 0;
      text = malloc((size_t)bytes + 1);
      if (text) {
        if (bytes) WideCharToMultiByte(CP_UTF8, 0, wide, (int)length, text, bytes, NULL, NULL);
        text[bytes] = 0;
      }
    }
    GlobalUnlock(memory);
  }
  CloseClipboard();
  return text;
}
