#ifndef ANVIL_FUZZY_H
#define ANVIL_FUZZY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum {
  FUZZY_MODE_GENERIC = 0,
  FUZZY_MODE_PATH = 1,
} FuzzyMode;

#define FUZZY_MAX_QUERY_WORDS 32
#define FUZZY_MAX_WORD_LEN 128

typedef struct {
  char text[FUZZY_MAX_WORD_LEN];
  uint32_t len;
} FuzzyWord;

/* Normalize a query once when scoring many already-normalized candidates. */
typedef struct {
  FuzzyWord words[FUZZY_MAX_QUERY_WORDS];
  uint32_t word_count;
  FuzzyMode mode;
  bool case_sensitive;
} FuzzyQuery;

void fuzzy_query_prepare(FuzzyQuery *prepared, FuzzyMode mode, const char *query, bool case_sensitive);
int fuzzy_query_score(const FuzzyQuery *query, const char *text, const char *lower,
  uint32_t len, uint32_t basename_start, int *out_boundary_score);

typedef enum {
  FUZZY_MATCH_NONE = 0,
  FUZZY_MATCH_LOOSE = 1,
  FUZZY_MATCH_COMPACT = 2,
  FUZZY_MATCH_CONTIGUOUS = 3,
} FuzzyMatchClass;

typedef struct {
  uint32_t text_offset;
  uint32_t lower_offset;
  uint32_t match_offset;
  uint32_t len;
  uint32_t source_index;    /* 1-based source item index */
  uint32_t basename_start;  /* 0-based byte offset */
  uint32_t extension_start; /* UINT32_MAX when absent */
} FuzzyEntry;

typedef struct {
  FuzzyEntry *entries;
  char *text_arena;
  char *match_arena;
  char *lower_arena;
  uint32_t count;
  uint32_t text_arena_len;
  uint32_t match_arena_len;
  uint32_t lower_arena_len;
  FuzzyMode mode;
  uint64_t generation;
} FuzzyIndex;

typedef struct {
  uint32_t entry_index;  /* 0-based FuzzyIndex entry index */
  uint32_t source_index; /* 1-based source item index */
  int score;
} FuzzySearchResult;

typedef struct {
  uint32_t start; /* 1-based inclusive */
  uint32_t end;   /* 1-based inclusive */
} FuzzySpan;

/* A normalized view of one string used for direct, non-indexed matching. */
typedef struct {
  char *match;
  char *lower;
  uint32_t len;
} FuzzyMatchBuffer;

/* A prepared contiguous search. Results use original UTF-8 byte positions.
 * The scratch ring belongs to the query; do not use one query concurrently. */
typedef struct FuzzyLiteral FuzzyLiteral;
FuzzyLiteral *fuzzy_literal_create(const char *query, uint32_t len, bool case_sensitive);
void fuzzy_literal_free(FuzzyLiteral *query);
bool fuzzy_literal_find(FuzzyLiteral *query, const char *text, uint32_t len,
  uint32_t offset, FuzzySpan *span);
/* Check a line once, then use the ASCII matcher for all matches on that line. */
bool fuzzy_text_is_ascii(const char *text, uint32_t len);
bool fuzzy_literal_find_ascii(const FuzzyLiteral *query, const char *text, uint32_t len,
  uint32_t offset, FuzzySpan *span);
/* True when the text starts with a combining mark used by accent folding. */
bool fuzzy_starts_with_combining_mark(const char *text, size_t len);
/* Caller frees the ripgrep/PCRE2 candidate pattern. Check candidates with find:
 * it admits extra combining marks and can use only a prefix of a long query. */
char *fuzzy_literal_pattern(const FuzzyLiteral *query);

typedef struct {
  const char *relative_prefix;
  const char *label;
  const char *role;
  const char *id;
  int32_t rank_penalty;
} FuzzyFilePathMappingSpec;

typedef struct {
  const char *path;
  const char *label;
  const char *role;
  const char *id;
  int32_t rank_penalty;
  const FuzzyFilePathMappingSpec *mappings;
  uint32_t mapping_count;
} FuzzyFileRootSpec;

typedef struct FuzzyFileIndexBuilder FuzzyFileIndexBuilder;
typedef struct FuzzyFileIndex FuzzyFileIndex;
typedef bool (*FuzzyCancelFn)(void *payload);

typedef struct {
  uint32_t candidates;
  uint32_t accepted;
  uint32_t duplicates;
  uint64_t input_bytes;
} FuzzyFileIndexStats;

typedef struct {
  const char *display_path;
  const char *relative_path;
  const char *root_path;
  const char *root_label;
  const char *role;
  const char *root_id;
  int32_t rank_penalty;
  uint32_t root_index;
} FuzzyFileEntryView;

FuzzyMode fuzzy_mode_from_string(const char *mode);
const char *fuzzy_mode_name(FuzzyMode mode);

bool fuzzy_match_buffer_build(FuzzyMatchBuffer *buffer, FuzzyMode mode, const char *text, uint32_t text_len);
void fuzzy_match_buffer_free(FuzzyMatchBuffer *buffer);
int fuzzy_match_buffer_score(FuzzyMode mode, const FuzzyMatchBuffer *buffer, const char *query);
int fuzzy_match_buffer_score_parts(FuzzyMode mode, const FuzzyMatchBuffer *buffer, const char *query, int *out_boundary_score);
int fuzzy_match_buffer_score_case(FuzzyMode mode, const FuzzyMatchBuffer *buffer, const char *query, bool case_sensitive, int *out_boundary_score);
uint32_t fuzzy_match_buffer_spans(FuzzyMode mode, const char *original, uint32_t original_len, const FuzzyMatchBuffer *buffer, const char *query, FuzzySpan *spans, uint32_t max_spans);
uint32_t fuzzy_match_buffer_spans_case(FuzzyMode mode, const char *original, uint32_t original_len, const FuzzyMatchBuffer *buffer, const char *query, bool case_sensitive, FuzzySpan *spans, uint32_t max_spans);

bool fuzzy_index_build(FuzzyIndex *idx, const char **items, uint32_t count, FuzzyMode mode);
bool fuzzy_index_build_cancellable(
  FuzzyIndex *idx,
  const char **items,
  uint32_t count,
  FuzzyMode mode,
  FuzzyCancelFn cancel,
  void *cancel_payload
);
void fuzzy_index_free(FuzzyIndex *idx);

FuzzyFileIndexBuilder *fuzzy_file_index_builder_create(
  const FuzzyFileRootSpec *roots,
  uint32_t root_count
);
void fuzzy_file_index_builder_free(FuzzyFileIndexBuilder *builder);
bool fuzzy_file_index_builder_feed(
  FuzzyFileIndexBuilder *builder,
  uint32_t root_index,
  const char *data,
  size_t len
);
FuzzyFileIndex *fuzzy_file_index_builder_finish(
  FuzzyFileIndexBuilder *builder,
  FuzzyFileIndexStats *stats
);
void fuzzy_file_index_free(FuzzyFileIndex *index);
uint32_t fuzzy_file_index_count(const FuzzyFileIndex *index);
bool fuzzy_file_index_entry_at(
  const FuzzyFileIndex *index,
  uint32_t index_number,
  FuzzyFileEntryView *view
);
FuzzySearchResult *fuzzy_file_index_search(
  const FuzzyFileIndex *index,
  const char *query,
  uint32_t limit,
  uint32_t *out_count,
  bool *out_has_more
);
FuzzySearchResult *fuzzy_file_index_search_case(const FuzzyFileIndex *index, const char *query, uint32_t limit, uint32_t *out_count, bool *out_has_more, bool case_sensitive);
uint32_t fuzzy_file_index_match_spans(
  const FuzzyFileIndex *index,
  uint32_t fuzzy_entry_index,
  const char *query,
  FuzzySpan *spans,
  uint32_t max_spans
);
uint32_t fuzzy_file_index_match_spans_case(const FuzzyFileIndex *index, uint32_t fuzzy_entry_index, const char *query, bool case_sensitive, FuzzySpan *spans, uint32_t max_spans);

FuzzySearchResult *fuzzy_index_search(const FuzzyIndex *idx, const char *query, uint32_t limit, uint32_t *out_count, bool *out_has_more);
FuzzySearchResult *fuzzy_index_search_case(const FuzzyIndex *idx, const char *query, uint32_t limit, uint32_t *out_count, bool *out_has_more, bool case_sensitive);
const char *fuzzy_index_text(const FuzzyIndex *idx, uint32_t entry_index);

int fuzzy_match_score(FuzzyMode mode, const char *text, const char *lower, uint32_t len, uint32_t basename_start, const char *query);
int fuzzy_match_score_parts(FuzzyMode mode, const char *text, const char *lower, uint32_t len, uint32_t basename_start, const char *query, int *out_boundary_score);
int fuzzy_match_score_case(FuzzyMode mode, const char *text, const char *lower, uint32_t len, uint32_t basename_start, const char *query, bool case_sensitive);
int fuzzy_match_score_parts_case(FuzzyMode mode, const char *text, const char *lower, uint32_t len, uint32_t basename_start, const char *query, bool case_sensitive, int *out_boundary_score);
FuzzyMatchClass fuzzy_match_text_class(FuzzyMode mode, const char *lower, uint32_t len, const char *query);
FuzzyMatchClass fuzzy_match_text_class_case(FuzzyMode mode, const char *text, uint32_t len, const char *query, bool case_sensitive);
const char *fuzzy_match_class_name(FuzzyMatchClass match_class);
uint32_t fuzzy_match_text_spans(FuzzyMode mode, const char *lower, uint32_t len, const char *query, FuzzySpan *spans, uint32_t max_spans);
uint32_t fuzzy_match_text_spans_case(FuzzyMode mode, const char *text, uint32_t len, const char *query, bool case_sensitive, FuzzySpan *spans, uint32_t max_spans);
uint32_t fuzzy_match_spans(const FuzzyIndex *idx, uint32_t entry_index, const char *query, FuzzySpan *spans, uint32_t max_spans);
uint32_t fuzzy_match_spans_case(const FuzzyIndex *idx, uint32_t entry_index, const char *query, bool case_sensitive, FuzzySpan *spans, uint32_t max_spans);

#endif
