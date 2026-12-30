#include "query_cache.h"

#include <SDL3/SDL.h>

#include <stdio.h>
#include <string.h>

typedef struct AnvilTSQueryCacheEntry {
  const TSLanguage *language;
  uint32_t language_abi;
  char *kind;
  char *source;
  uint32_t source_len;
  uint64_t fingerprint;
  TSQuery *query;
  char *error;
  bool capture_local_structural;
  struct AnvilTSQueryCacheEntry *next;
} AnvilTSQueryCacheEntry;

static void skip_simple_query_space(
  const char *source,
  uint32_t *position,
  uint32_t end
) {
  while (*position < end) {
    char byte = source[*position];
    if (byte == ';') {
      while (*position < end && source[*position] != '\n') (*position)++;
    } else if (byte == ' ' || byte == '\t' || byte == '\r' || byte == '\n') {
      (*position)++;
    } else {
      break;
    }
  }
}

static bool simple_query_identifier_byte(char byte) {
  return (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') ||
    (byte >= '0' && byte <= '9') || byte == '_' || byte == '-' ||
    byte == '.' || byte == '?' || byte == '!';
}

static bool simple_query_token(
  const char *source,
  uint32_t *position,
  uint32_t end,
  char token
) {
  skip_simple_query_space(source, position, end);
  if (*position >= end || source[*position] != token) return false;
  (*position)++;
  return true;
}

static bool simple_query_identifier(const char *source, uint32_t *position, uint32_t end) {
  uint32_t start = *position;
  while (*position < end && simple_query_identifier_byte(source[*position])) (*position)++;
  return *position > start;
}

/* Accepts `(node) @capture` and `(parent (child) @capture)`. A match of
 * either depends only on the captured node and its ancestors. Changed ranges
 * cover any change to that chain, so captures outside them stay valid. */
static bool compute_capture_local_structural(const TSQuery *query, const char *source) {
  if (!query || !source) return false;
  bool safe = true;
  uint32_t pattern_count = ts_query_pattern_count(query);
  for (uint32_t pattern = 0; safe && pattern < pattern_count; pattern++) {
    uint32_t position = ts_query_start_byte_for_pattern(query, pattern);
    uint32_t end = ts_query_end_byte_for_pattern(query, pattern);
    if (!simple_query_token(source, &position, end, '(') ||
        !simple_query_identifier(source, &position, end)) {
      safe = false;
      break;
    }
    bool nested = simple_query_token(source, &position, end, '(');
    if (nested && !simple_query_identifier(source, &position, end)) { safe = false; break; }
    safe = simple_query_token(source, &position, end, ')') &&
      simple_query_token(source, &position, end, '@') &&
      simple_query_identifier(source, &position, end) &&
      (!nested || simple_query_token(source, &position, end, ')'));
    skip_simple_query_space(source, &position, end);
    if (position != end) safe = false;
  }
  return safe && pattern_count > 0;
}

static SDL_InitState cache_init;
static SDL_Mutex *cache_mutex;
static AnvilTSQueryCacheEntry *cache_entries;

static SDL_Mutex *query_cache_mutex(void) {
  if (SDL_ShouldInit(&cache_init)) {
    cache_mutex = SDL_CreateMutex();
    SDL_SetInitialized(&cache_init, cache_mutex != NULL);
  }
  return cache_mutex;
}

static uint64_t fingerprint_bytes(const char *kind, const char *source, uint32_t source_len) {
  uint64_t hash = UINT64_C(1469598103934665603);
  const unsigned char *kind_bytes = (const unsigned char *)(kind ? kind : "");
  for (size_t i = 0; kind_bytes[i]; i++) {
    hash ^= kind_bytes[i];
    hash *= UINT64_C(1099511628211);
  }
  hash ^= 0xff;
  hash *= UINT64_C(1099511628211);
  for (uint32_t i = 0; i < source_len; i++) {
    hash ^= (unsigned char)source[i];
    hash *= UINT64_C(1099511628211);
  }
  return hash;
}

static char *copy_bytes(const char *source, size_t len) {
  if (len == SIZE_MAX) return NULL;
  char *copy = (char *)SDL_malloc(len + 1);
  if (!copy) return NULL;
  if (len) memcpy(copy, source, len);
  copy[len] = '\0';
  return copy;
}

static bool entry_matches(
  const AnvilTSQueryCacheEntry *entry,
  const TSLanguage *language,
  uint32_t language_abi,
  const char *kind,
  const char *source,
  uint32_t source_len,
  uint64_t fingerprint
) {
  return entry->language == language && entry->language_abi == language_abi &&
    entry->fingerprint == fingerprint && entry->source_len == source_len &&
    strcmp(entry->kind, kind) == 0 &&
    (source_len == 0 || memcmp(entry->source, source, source_len) == 0);
}

bool anvil_ts_query_cache_get(
  const TSLanguage *language,
  const char *kind,
  const char *source,
  uint32_t source_len,
  AnvilTSQueryCacheResult *result
) {
  if (result) memset(result, 0, sizeof(*result));
  if (!language || !kind || !source || source_len == 0 || !result) return false;
  SDL_Mutex *mutex = query_cache_mutex();
  if (!mutex) return false;

  uint32_t language_abi = ts_language_abi_version(language);
  uint64_t fingerprint = fingerprint_bytes(kind, source, source_len);
  SDL_LockMutex(mutex);
  for (AnvilTSQueryCacheEntry *entry = cache_entries; entry; entry = entry->next) {
    if (!entry_matches(entry, language, language_abi, kind, source, source_len, fingerprint)) continue;
    result->query = entry->query;
    result->error = entry->error;
    result->fingerprint = fingerprint;
    result->cache_hit = true;
    result->failed = entry->query == NULL;
    result->capture_local_structural = entry->capture_local_structural;
    SDL_UnlockMutex(mutex);
    return true;
  }

  AnvilTSQueryCacheEntry *entry = (AnvilTSQueryCacheEntry *)SDL_calloc(1, sizeof(*entry));
  if (!entry) {
    SDL_UnlockMutex(mutex);
    return false;
  }
  entry->language = language;
  entry->language_abi = language_abi;
  entry->kind = copy_bytes(kind, strlen(kind));
  entry->source = copy_bytes(source, source_len);
  entry->source_len = source_len;
  entry->fingerprint = fingerprint;
  if (!entry->kind || !entry->source) {
    SDL_free(entry->kind);
    SDL_free(entry->source);
    SDL_free(entry);
    SDL_UnlockMutex(mutex);
    return false;
  }

  uint32_t error_offset = 0;
  TSQueryError error_type = TSQueryErrorNone;
  entry->query = ts_query_new(language, source, source_len, &error_offset, &error_type);
  if (entry->query) {
    entry->capture_local_structural = compute_capture_local_structural(entry->query, source);
  } else {
    char message[256];
    snprintf(message, sizeof(message), "Tree-sitter %s query error %d at byte %u",
      kind, (int)error_type, (unsigned)error_offset);
    entry->error = copy_bytes(message, strlen(message));
    if (!entry->error) {
      SDL_free(entry->kind);
      SDL_free(entry->source);
      SDL_free(entry);
      SDL_UnlockMutex(mutex);
      return false;
    }
  }

  entry->next = cache_entries;
  cache_entries = entry;
  result->query = entry->query;
  result->error = entry->error;
  result->fingerprint = fingerprint;
  result->failed = entry->query == NULL;
  result->capture_local_structural = entry->capture_local_structural;
  SDL_UnlockMutex(mutex);
  return true;
}
