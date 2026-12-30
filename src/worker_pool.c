#include "worker_pool.h"
#include "shutdown_diagnostics.h"

#include "git_status_index.h"
#include "project_file_manifest.h"
#include "markdown_vault_index.h"
#include "markdown_parser.h"
#include "markdown_extensions.h"
#include "language_detector.h"
#include "image_decode.h"
#include "custom_events.h"
#include "treesitter/languages.h"
#include "treesitter/query_cache.h"
#include "treesitter/project_index.h"
#include "treesitter/service.h"
#include "treesitter/snapshot.h"
#ifdef _WIN32
#include "terminal_snapshot.h"
#endif

#include <tree_sitter/api.h>
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>

#include <stdio.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#define ANVIL_WORKER_STATUS_QUEUED 0
#define ANVIL_WORKER_STATUS_RUNNING 1
#define ANVIL_WORKER_STATUS_COMPLETE 2
#define ANVIL_WORKER_STATUS_CANCELLED 3
#define ANVIL_WORKER_STATUS_FAILED 4

struct AnvilWorkerJob {
  SDL_AtomicInt refcount;
  SDL_AtomicInt cancel;
  SDL_AtomicInt status;
  uint64_t id;
  char *kind;
  int priority;
  char *value;
  int count;
  uint32_t sleep_ms;
  uint32_t image_width;
  uint32_t image_height;

  char *path;
  char *relpath;
  char *language;
  char *text;
  size_t text_len;
  char *outline_query;
  size_t outline_query_len;
  char *usage_query;
  size_t usage_query_len;
  char *cancel_token;
  char *repository_root;
  char *status_text;
  size_t status_text_len;
  char *numstat_text;
  size_t numstat_text_len;
  bool case_insensitive_paths;
  AnvilGitStatusSnapshot *git_status_snapshot_to_release;
  uint32_t parse_timeout_ms;
  uint32_t query_timeout_ms;
  uint32_t match_limit;
  uint32_t max_captures;
  uint32_t usage_query_timeout_ms;
  uint32_t usage_match_limit;
  uint32_t usage_max_captures;
  uint32_t max_file_bytes;
  uint32_t result_capabilities;
  AnvilWorkerTreeSitterIndexResult *previous_result;
  AnvilWorkerProjectBatchFileSpec *project_files;
  uint32_t project_file_count;
  uint64_t project_builder_id;
  AnvilTSProjectBuilder *project_builder;
  AnvilTSProjectSnapshot *project_base_snapshot;
  AnvilTSProjectSnapshot *project_snapshot_to_release;
  AnvilTSProjectSnapshot *project_query_snapshot;
  bool project_query_search_declaration;
  bool project_query_case_sensitive;
  uint32_t project_query_offset;
  uint32_t project_query_limit;
  char **project_query_kinds;
  uint32_t project_query_kind_count;
  char **project_query_parent_names;
  uint32_t project_query_parent_name_count;
  char **project_query_languages;
  uint32_t project_query_language_count;
  char **project_query_included_paths;
  uint32_t project_query_included_path_count;
  bool close_project_builder;
  uint32_t project_usage_cap;
  char *project_root;
  char **project_scan_paths;
  uint32_t project_scan_path_count;
  char **project_remove_paths;
  uint32_t project_remove_path_count;
  bool project_scoped;
  char **project_excluded_paths;
  uint32_t project_excluded_path_count;
  AnvilWorkerProjectRunLanguageSpec *project_languages;
  uint32_t project_language_count;
  bool project_mixed_headers;
  uint32_t project_progress_files;
  bool project_publish_partial_snapshots;
  bool manifest_show_unsupported_files;
  AnvilProjectFileManifestSnapshot *manifest_snapshot;
  uint64_t markdown_vault_shallow_bytes;
  AnvilMarkdownVaultSnapshot *previous_markdown_vault_snapshot;
  AnvilMarkdownVaultSnapshot *markdown_vault_snapshot_to_release;
  struct AnvilWorkerJob *cancel_parent;

  struct AnvilWorkerJob *next;
  struct AnvilWorkerJob *running_next;
};

struct AnvilWorkerResult {
  uint64_t job_id;
  char *kind;
  char *type;
  char *value;
  char *error;
  int index;
  bool cancelled;
  uint32_t files_completed;
  uint32_t files_skipped;
  uint32_t invalid_text_files_skipped;
  uint32_t io_files_skipped;
  uint32_t parse_files_skipped;
  uint32_t files_reused;
  uint32_t symbols_found;
  uint32_t usages_found;
  double batch_total_ms;
  double batch_parse_ms;
  double batch_project_record_ms;
  double project_builder_ms;
  double project_snapshot_ms;
  char *first_skipped_path;
  char *first_skipped_reason;
  bool project_symbol_query;
  AnvilTSProjectSnapshot *project_query_snapshot;
  uint32_t *project_query_indices;
  uint32_t project_query_count;
  uint32_t project_query_total;
  bool project_query_has_more;
  double project_query_ms;
  AnvilWorkerTreeSitterIndexResult *treesitter_index_result;
  AnvilTSProjectSnapshot *project_snapshot;
  AnvilGitStatusSnapshot *git_status_snapshot;
  AnvilProjectFileManifestSnapshot *project_file_manifest;
  AnvilMarkdownVaultSnapshot *markdown_vault_snapshot;
  SDL_Surface *image;
  int image_covers_width;
  int image_covers_height;
  struct AnvilWorkerResult *next;
};

typedef struct AnvilWorkerTreeSitterCapture {
  char *name;
  uint32_t name_len;
  uint32_t start_byte;
  uint32_t end_byte;
  TSPoint start_point;
  TSPoint end_point;
  int32_t priority;
  uint32_t match_id;
  uint32_t pattern_index;
  uint32_t capture_index;
  uint32_t order;
  bool reused_semantic_id;
  uint64_t node_id;
} AnvilWorkerTreeSitterCapture;

typedef struct AnvilWorkerTreeSitterQueryResult {
  AnvilWorkerTreeSitterCapture *captures;
  uint32_t count;
  uint32_t capacity;
  uint64_t query_ms;
  uint64_t query_ns;
  uint64_t query_compile_ns;
  uint64_t line_index_ns;
  uint64_t query_fingerprint;
  char *status;
  char *error;
  bool exceeded_match_limit;
  bool query_cache_hit;
  bool query_cache_miss;
  uint32_t *line_order;
  uint32_t *line_tree_max_end;
  bool line_index_ready;
} AnvilWorkerTreeSitterQueryResult;

/* Zero-based rows in source order. A row appears once. */
typedef struct AnvilRowList {
  uint32_t *rows;
  uint32_t count;
  uint32_t capacity;
} AnvilRowList;

static bool row_list_append(AnvilRowList *list, uint32_t row) {
  if (list->count > 0 && list->rows[list->count - 1] == row) return true;
  if (list->count == list->capacity) {
    uint32_t capacity = list->capacity ? list->capacity * 2 : 16;
    uint32_t *rows = (uint32_t *)SDL_realloc(list->rows, sizeof(*rows) * capacity);
    if (!rows) return false;
    list->rows = rows;
    list->capacity = capacity;
  }
  list->rows[list->count++] = row;
  return true;
}

struct AnvilWorkerTreeSitterIndexResult {
  SDL_AtomicInt refcount;
  char *language;
  char *outline_query_source;
  char *usage_query_source;
  uint32_t byte_len;
  uint32_t line_count;
  uint64_t parse_ms;
  uint64_t block_parse_ms;
  uint64_t inline_parse_ms;
  uint64_t total_ms;
  uint64_t total_ns;
  uint64_t prepare_input_ns;
  uint64_t parser_setup_ns;
  uint64_t parse_ns;
  uint64_t project_record_ns;
  uint32_t result_capabilities;
  uint32_t line_indexes_skipped;
  bool parser_reused;
  bool incremental;
  bool outline_query_reusable;
  uint32_t reused_block_capture_count;
  uint32_t reused_inline_count;
  AnvilRowList markdown_footnote_definitions;
  /* Rows with a footnote reference or an inline footnote. */
  AnvilRowList markdown_footnotes;
  uint32_t *markdown_line_masks;
  uint32_t markdown_line_mask_count;
  AnvilMarkdownTree *markdown_tree;
  AnvilTSProjectFileResult *project_file;
  AnvilWorkerTreeSitterQueryResult outline;
  AnvilWorkerTreeSitterQueryResult usage;
};

struct AnvilWorkerCancelToken {
  SDL_AtomicInt refcount;
  SDL_AtomicInt cancelled;
  char *name;
  struct AnvilWorkerCancelToken *next;
};

static SDL_InitState cancel_tokens_init;
static SDL_Mutex *cancel_tokens_mutex = NULL;
static AnvilWorkerCancelToken *cancel_tokens = NULL;
static SDL_AtomicInt cancel_token_sequence;
static SDL_AtomicInt markdown_semantic_id_sequence;
static bool project_run_path_belongs(const char *path, const char *root);
static SDL_InitState project_parse_slots_init;
static SDL_Semaphore *project_parse_slots;

typedef struct AnvilWorkerContext {
  struct AnvilWorkerPool *pool;
  TSParser *parser;
  TSQueryCursor *query_cursor;
  AnvilMarkdownParserCache markdown_parsers;
  struct AnvilWorkerContext *diagnostic_next;
  uint64_t diagnostic_job_id;
  SDL_ThreadID diagnostic_thread;
  const char *diagnostic_phase;
  Uint64 diagnostic_started_ns;
  char diagnostic_kind[64];
  char diagnostic_path[1024];
} AnvilWorkerContext;

struct AnvilWorkerPool {
  char *name;
  int worker_count;
  SDL_Thread **workers;
  AnvilWorkerContext *contexts;
  SDL_Mutex *queue_mutex;
  SDL_Condition *queue_cond;
  SDL_Mutex *result_mutex;
  SDL_Mutex *diagnostic_mutex;
  AnvilWorkerContext *diagnostic_contexts;
  AnvilWorkerJob *input_first;
  AnvilWorkerJob **input_last;
  AnvilWorkerJob *running_first;
  AnvilWorkerResult *result_first;
  AnvilWorkerResult **result_last;
  bool terminate;
  uint64_t next_job_id;
  uint64_t submitted;
  uint64_t completed;
  uint64_t cancelled;
  uint64_t failed;
  uint64_t result_count;
  uint32_t active_project_runs;
  uint32_t active_background_jobs;
};

/* The mutex protects copied paths and stack-owned Project worker contexts.
 * Record only the current phase until shutdown starts. */
static void worker_diag_log_locked(AnvilWorkerContext *context, const char *event) {
  if (!anvil_shutdown_diag_enabled()) return;
  anvil_shutdown_diag_log(
    "worker %s pool=%s worker_thread=%llu job=%llu kind=%s phase=%s phase_ms=%.3f path=%s",
    event, context->pool->name, (unsigned long long)context->diagnostic_thread,
    (unsigned long long)context->diagnostic_job_id, context->diagnostic_kind,
    context->diagnostic_phase,
    (double)(SDL_GetTicksNS() - context->diagnostic_started_ns) / 1000000.0,
    context->diagnostic_path);
}

static void worker_diag_register(AnvilWorkerContext *context, const AnvilWorkerJob *job) {
  context->diagnostic_job_id = job ? job->id : 0;
  context->diagnostic_thread = SDL_GetCurrentThreadID();
  context->diagnostic_phase = "run-job";
  context->diagnostic_started_ns = SDL_GetTicksNS();
  SDL_strlcpy(context->diagnostic_kind, job ? job->kind : "thread-exit", sizeof(context->diagnostic_kind));
  SDL_strlcpy(context->diagnostic_path,
    job && job->path ? job->path : (job && job->project_root ? job->project_root : ""),
    sizeof(context->diagnostic_path));
  SDL_LockMutex(context->pool->diagnostic_mutex);
  context->diagnostic_next = context->pool->diagnostic_contexts;
  context->pool->diagnostic_contexts = context;
  worker_diag_log_locked(context, "begin");
  SDL_UnlockMutex(context->pool->diagnostic_mutex);
}

static void worker_diag_phase(AnvilWorkerContext *context, const char *phase, const char *path) {
  SDL_LockMutex(context->pool->diagnostic_mutex);
  worker_diag_log_locked(context, "end");
  context->diagnostic_phase = phase;
  context->diagnostic_started_ns = SDL_GetTicksNS();
  if (path) SDL_strlcpy(context->diagnostic_path, path, sizeof(context->diagnostic_path));
  worker_diag_log_locked(context, "begin");
  SDL_UnlockMutex(context->pool->diagnostic_mutex);
}

static void worker_diag_unregister(AnvilWorkerContext *context) {
  SDL_LockMutex(context->pool->diagnostic_mutex);
  worker_diag_log_locked(context, "end");
  AnvilWorkerContext **cursor = &context->pool->diagnostic_contexts;
  while (*cursor && *cursor != context) cursor = &(*cursor)->diagnostic_next;
  if (*cursor) *cursor = context->diagnostic_next;
  SDL_UnlockMutex(context->pool->diagnostic_mutex);
}

static void worker_diag_dump(AnvilWorkerPool *pool) {
  if (!pool->diagnostic_mutex) return;
  SDL_LockMutex(pool->diagnostic_mutex);
  for (AnvilWorkerContext *context = pool->diagnostic_contexts; context; context = context->diagnostic_next) {
    worker_diag_log_locked(context, "active-at-shutdown");
  }
  SDL_UnlockMutex(pool->diagnostic_mutex);
}

static char *pool_memdup0(const char *source, size_t len) {
  if (!source || len == SIZE_MAX) return NULL;
  char *copy = (char *)SDL_malloc(len + 1);
  if (!copy) return NULL;
  if (len) memcpy(copy, source, len);
  copy[len] = '\0';
  return copy;
}

static char *pool_strdup(const char *s) {
  return s ? pool_memdup0(s, strlen(s)) : NULL;
}

static char *pool_textdup(const char *source, size_t len) {
  if (!source || len == SIZE_MAX) return NULL;
  char *copy = (char *)malloc(len + 1);
  if (!copy) return NULL;
  if (len) memcpy(copy, source, len);
  copy[len] = '\0';
  return copy;
}

static void pool_set_error(char **error, const char *message) {
  if (!error) return;
  *error = pool_strdup(message ? message : "worker pool error");
}

static SDL_Mutex *cancel_token_mutex(void) {
  if (SDL_ShouldInit(&cancel_tokens_init)) {
    cancel_tokens_mutex = SDL_CreateMutex();
    SDL_SetInitialized(&cancel_tokens_init, cancel_tokens_mutex != NULL);
  }
  return cancel_tokens_mutex;
}

static char *unique_cancel_token_name(void) {
  int seq = SDL_AddAtomicInt(&cancel_token_sequence, 1) + 1;
  char buffer[128];
  snprintf(buffer, sizeof(buffer), "anvil-cancel-token-%llu-%d", (unsigned long long)SDL_GetTicksNS(), seq);
  return pool_strdup(buffer);
}

AnvilWorkerCancelToken *anvil_worker_cancel_token_create(const char *name) {
  AnvilWorkerCancelToken *token = (AnvilWorkerCancelToken *)SDL_calloc(1, sizeof(*token));
  if (!token) return NULL;
  SDL_SetAtomicInt(&token->refcount, 1);
  token->name = name && name[0] ? pool_strdup(name) : unique_cancel_token_name();
  if (!token->name) {
    SDL_free(token);
    return NULL;
  }
  SDL_Mutex *mutex = cancel_token_mutex();
  if (!mutex) {
    SDL_free(token->name);
    SDL_free(token);
    return NULL;
  }
  SDL_LockMutex(mutex);
  token->next = cancel_tokens;
  cancel_tokens = token;
  SDL_UnlockMutex(mutex);
  return token;
}

AnvilWorkerCancelToken *anvil_worker_cancel_token_open(const char *name) {
  if (!name || !name[0]) return NULL;
  SDL_Mutex *mutex = cancel_token_mutex();
  if (!mutex) return NULL;
  SDL_LockMutex(mutex);
  for (AnvilWorkerCancelToken *token = cancel_tokens; token; token = token->next) {
    if (token->name && strcmp(token->name, name) == 0) {
      SDL_AtomicIncRef(&token->refcount);
      SDL_UnlockMutex(mutex);
      return token;
    }
  }
  SDL_UnlockMutex(mutex);
  return NULL;
}

void anvil_worker_cancel_token_retain(AnvilWorkerCancelToken *token) {
  if (token) SDL_AtomicIncRef(&token->refcount);
}

void anvil_worker_cancel_token_release(AnvilWorkerCancelToken *token) {
  if (!token) return;
  SDL_Mutex *mutex = cancel_token_mutex();
  bool should_free = false;
  if (mutex) SDL_LockMutex(mutex);
  should_free = SDL_AtomicDecRef(&token->refcount);
  if (should_free) {
    AnvilWorkerCancelToken **cursor = &cancel_tokens;
    while (*cursor) {
      if (*cursor == token) {
        *cursor = token->next;
        break;
      }
      cursor = &(*cursor)->next;
    }
  }
  if (mutex) SDL_UnlockMutex(mutex);
  if (!should_free) return;
  SDL_free(token->name);
  SDL_free(token);
}

void anvil_worker_cancel_token_cancel(AnvilWorkerCancelToken *token) {
  if (token) SDL_SetAtomicInt(&token->cancelled, 1);
}

bool anvil_worker_cancel_token_cancelled(const AnvilWorkerCancelToken *token) {
  return token && SDL_GetAtomicInt((SDL_AtomicInt *)&token->cancelled) != 0;
}

const char *anvil_worker_cancel_token_name(const AnvilWorkerCancelToken *token) {
  return token && token->name ? token->name : "";
}

static void free_string_array(char **items, uint32_t count) {
  for (uint32_t i = 0; i < count; i++) SDL_free(items[i]);
  SDL_free(items);
}

static char **copy_string_array(const char *const *items, uint32_t count) {
  if (!count) return NULL;
  char **copy = (char **)SDL_calloc(count, sizeof(*copy));
  if (!copy) return NULL;
  for (uint32_t i = 0; i < count; i++) {
    copy[i] = pool_strdup(items[i]);
    if (!copy[i]) {
      free_string_array(copy, count);
      return NULL;
    }
  }
  return copy;
}

static void job_free(AnvilWorkerJob *job) {
  if (!job) return;
  SDL_free(job->kind);
  SDL_free(job->value);
  SDL_free(job->path);
  SDL_free(job->relpath);
  SDL_free(job->language);
  free(job->text);
  SDL_free(job->outline_query);
  SDL_free(job->usage_query);
  SDL_free(job->cancel_token);
  SDL_free(job->repository_root);
  free(job->status_text);
  free(job->numstat_text);
  anvil_git_status_snapshot_release(job->git_status_snapshot_to_release);
  anvil_project_file_manifest_release(job->manifest_snapshot);
  anvil_markdown_vault_snapshot_release(job->markdown_vault_snapshot_to_release);
  anvil_markdown_vault_snapshot_release(job->previous_markdown_vault_snapshot);
  for (uint32_t i = 0; i < job->project_file_count; i++) {
    SDL_free((void *)job->project_files[i].path);
    SDL_free((void *)job->project_files[i].relpath);
    SDL_free((void *)job->project_files[i].fingerprint);
    SDL_free((void *)job->project_files[i].language);
    SDL_free((void *)job->project_files[i].outline_query);
    SDL_free((void *)job->project_files[i].usage_query);
  }
  SDL_free(job->project_files);
  SDL_free(job->project_root);
  for (uint32_t i = 0; i < job->project_scan_path_count; i++) SDL_free(job->project_scan_paths[i]);
  SDL_free(job->project_scan_paths);
  for (uint32_t i = 0; i < job->project_remove_path_count; i++) SDL_free(job->project_remove_paths[i]);
  SDL_free(job->project_remove_paths);
  for (uint32_t i = 0; i < job->project_excluded_path_count; i++) SDL_free(job->project_excluded_paths[i]);
  SDL_free(job->project_excluded_paths);
  for (uint32_t i = 0; i < job->project_language_count; i++) {
    AnvilWorkerProjectRunLanguageSpec *language = &job->project_languages[i];
    SDL_free((void *)language->id);
    SDL_free((void *)language->grammar);
    for (uint32_t p = 0; p < language->file_pattern_count; p++) SDL_free((void *)language->file_patterns[p]);
    SDL_free((void *)language->file_patterns);
    SDL_free((void *)language->outline_query);
    SDL_free((void *)language->usage_query);
  }
  SDL_free(job->project_languages);
  anvil_worker_treesitter_index_result_free(job->previous_result);
  if (job->project_builder) {
    if (job->close_project_builder) anvil_ts_project_builder_close(job->project_builder);
    else anvil_ts_project_builder_release(job->project_builder);
  }
  anvil_ts_project_snapshot_release(job->project_base_snapshot);
  anvil_ts_project_snapshot_release(job->project_snapshot_to_release);
  anvil_ts_project_snapshot_release(job->project_query_snapshot);
  free_string_array(job->project_query_kinds, job->project_query_kind_count);
  free_string_array(job->project_query_parent_names, job->project_query_parent_name_count);
  free_string_array(job->project_query_languages, job->project_query_language_count);
  free_string_array(job->project_query_included_paths, job->project_query_included_path_count);
  SDL_free(job);
}

void anvil_worker_job_retain(AnvilWorkerJob *job) {
  if (job) SDL_AtomicIncRef(&job->refcount);
}

void anvil_worker_job_release(AnvilWorkerJob *job) {
  if (job && SDL_AtomicDecRef(&job->refcount)) job_free(job);
}

static AnvilWorkerResult *result_new(const AnvilWorkerJob *job, const char *type) {
  AnvilWorkerResult *result = (AnvilWorkerResult *)SDL_calloc(1, sizeof(*result));
  if (!result) return NULL;
  result->job_id = job ? job->id : 0;
  result->kind = pool_strdup(job && job->kind ? job->kind : "");
  result->type = pool_strdup(type ? type : "result");
  if ((job && job->kind && !result->kind) || !result->type) {
    anvil_worker_result_free(result);
    return NULL;
  }
  return result;
}

static void treesitter_query_result_free(AnvilWorkerTreeSitterQueryResult *query) {
  if (!query) return;
  for (uint32_t i = 0; i < query->count; ++i) SDL_free(query->captures[i].name);
  SDL_free(query->captures);
  SDL_free(query->status);
  SDL_free(query->error);
  SDL_free(query->line_order);
  SDL_free(query->line_tree_max_end);
  memset(query, 0, sizeof(*query));
}

void anvil_worker_treesitter_index_result_retain(AnvilWorkerTreeSitterIndexResult *result) {
  if (result) SDL_AtomicIncRef(&result->refcount);
}

void anvil_worker_treesitter_index_result_free(AnvilWorkerTreeSitterIndexResult *result) {
  if (!result || !SDL_AtomicDecRef(&result->refcount)) return;
  SDL_free(result->language);
  SDL_free(result->outline_query_source);
  SDL_free(result->usage_query_source);
  treesitter_query_result_free(&result->outline);
  treesitter_query_result_free(&result->usage);
  anvil_markdown_tree_free(result->markdown_tree);
  anvil_ts_project_file_free(result->project_file);
  SDL_free(result->markdown_footnote_definitions.rows);
  SDL_free(result->markdown_footnotes.rows);
  SDL_free(result->markdown_line_masks);
  SDL_free(result);
}

static const AnvilWorkerTreeSitterQueryResult *treesitter_query_result_for_kind(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  if (!result || !kind) return NULL;
  if (strcmp(kind, "outline") == 0) return &result->outline;
  if (strcmp(kind, "usage") == 0 || strcmp(kind, "usages") == 0) return &result->usage;
  return NULL;
}

static AnvilWorkerTreeSitterQueryResult *treesitter_query_result_for_kind_mut(AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  if (!result || !kind) return NULL;
  if (strcmp(kind, "outline") == 0) return &result->outline;
  if (strcmp(kind, "usage") == 0 || strcmp(kind, "usages") == 0) return &result->usage;
  return NULL;
}

const char *anvil_worker_treesitter_index_result_language(const AnvilWorkerTreeSitterIndexResult *result) {
  return result && result->language ? result->language : "";
}

uint32_t anvil_worker_treesitter_index_result_byte_len(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->byte_len : 0;
}

uint32_t anvil_worker_treesitter_index_result_line_count(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->line_count : 0;
}

uint32_t anvil_worker_treesitter_index_result_capture_count(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? query->count : 0;
}

const char *anvil_worker_treesitter_index_result_status(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query && query->status ? query->status : "absent";
}

const char *anvil_worker_treesitter_index_result_error(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? query->error : NULL;
}

bool anvil_worker_treesitter_index_result_exceeded_match_limit(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? query->exceeded_match_limit : false;
}

bool anvil_worker_treesitter_index_result_line_indexed(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query && query->line_index_ready;
}

uint64_t anvil_worker_treesitter_index_result_parse_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->parse_ms : 0;
}

uint64_t anvil_worker_treesitter_index_result_block_parse_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->block_parse_ms : 0;
}

uint64_t anvil_worker_treesitter_index_result_inline_parse_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->inline_parse_ms : 0;
}

uint64_t anvil_worker_treesitter_index_result_total_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->total_ms : 0;
}

static double ticks_ns_to_ms(uint64_t ticks_ns) {
  return (double)ticks_ns / 1000000.0;
}

double anvil_worker_treesitter_index_result_precise_total_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  if (!result) return 0.0;
  return result->total_ns ? ticks_ns_to_ms(result->total_ns) : (double)result->total_ms;
}

double anvil_worker_treesitter_index_result_prepare_input_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? ticks_ns_to_ms(result->prepare_input_ns) : 0.0;
}

double anvil_worker_treesitter_index_result_parser_setup_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? ticks_ns_to_ms(result->parser_setup_ns) : 0.0;
}

double anvil_worker_treesitter_index_result_precise_parse_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  if (!result) return 0.0;
  return result->parse_ns ? ticks_ns_to_ms(result->parse_ns) : (double)result->parse_ms;
}

bool anvil_worker_treesitter_index_result_incremental(const AnvilWorkerTreeSitterIndexResult *result) {
  return result && result->incremental;
}

bool anvil_worker_treesitter_index_result_markdown_changed_lines(
  const AnvilWorkerTreeSitterIndexResult *result,
  uint32_t *line1,
  uint32_t *line2
) {
  if (!result || !result->markdown_tree) return false;
  uint32_t count = anvil_markdown_tree_changed_range_count(result->markdown_tree);
  if (count == 0) return false;
  uint32_t first = UINT32_MAX;
  uint32_t last = 0;
  for (uint32_t i = 0; i < count; i++) {
    TSRange range = anvil_markdown_tree_changed_range(result->markdown_tree, i);
    uint32_t range_line1 = range.start_point.row + 1;
    uint32_t range_line2 = range.end_point.row + 1;
    if (range.end_point.column == 0 && range_line2 > range_line1) range_line2--;
    if (range_line1 < first) first = range_line1;
    if (range_line2 > last) last = range_line2;
  }
  if (first == UINT32_MAX) return false;
  if (line1) *line1 = first;
  if (line2) *line2 = last;
  return true;
}

uint32_t anvil_worker_treesitter_index_result_reused_block_capture_count(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->reused_block_capture_count : 0;
}

uint32_t anvil_worker_treesitter_index_result_reused_inline_count(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->reused_inline_count : 0;
}

uint32_t anvil_worker_treesitter_index_result_markdown_footnote_definition_count(
  const AnvilWorkerTreeSitterIndexResult *result
) {
  return result ? result->markdown_footnote_definitions.count : 0;
}

/* The zero-based row of a footnote definition, in source order. */
uint32_t anvil_worker_treesitter_index_result_markdown_footnote_definition_row(
  const AnvilWorkerTreeSitterIndexResult *result,
  uint32_t index
) {
  if (!result || index >= result->markdown_footnote_definitions.count) return 0;
  return result->markdown_footnote_definitions.rows[index];
}

uint32_t anvil_worker_treesitter_index_result_markdown_footnote_count(
  const AnvilWorkerTreeSitterIndexResult *result
) {
  return result ? result->markdown_footnotes.count : 0;
}

/* The zero-based row of a footnote reference or inline footnote, in source
   order. A row with several footnotes appears once. */
uint32_t anvil_worker_treesitter_index_result_markdown_footnote_row(
  const AnvilWorkerTreeSitterIndexResult *result,
  uint32_t index
) {
  if (!result || index >= result->markdown_footnotes.count) return 0;
  return result->markdown_footnotes.rows[index];
}

uint32_t anvil_worker_treesitter_index_result_markdown_line_mask_count(
  const AnvilWorkerTreeSitterIndexResult *result
) {
  return result ? result->markdown_line_mask_count : 0;
}

uint32_t anvil_worker_treesitter_index_result_markdown_line_mask(
  const AnvilWorkerTreeSitterIndexResult *result,
  uint32_t line
) {
  if (!result || !result->markdown_line_masks || line == 0 || line > result->markdown_line_mask_count) {
    return 0;
  }
  return result->markdown_line_masks[line - 1];
}

uint64_t anvil_worker_treesitter_index_result_query_ms(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? query->query_ms : 0;
}

double anvil_worker_treesitter_index_result_precise_query_ms(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  if (!query) return 0.0;
  return query->query_ns ? ticks_ns_to_ms(query->query_ns) : (double)query->query_ms;
}

double anvil_worker_treesitter_index_result_query_compile_ms(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? ticks_ns_to_ms(query->query_compile_ns) : 0.0;
}

double anvil_worker_treesitter_index_result_line_index_ms(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query ? ticks_ns_to_ms(query->line_index_ns) : 0.0;
}

double anvil_worker_treesitter_index_result_project_record_ms(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? ticks_ns_to_ms(result->project_record_ns) : 0.0;
}

bool anvil_worker_treesitter_index_result_query_cache_hit(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query && query->query_cache_hit;
}

bool anvil_worker_treesitter_index_result_query_cache_miss(const AnvilWorkerTreeSitterIndexResult *result, const char *kind) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  return query && query->query_cache_miss;
}

bool anvil_worker_treesitter_index_result_parser_reused(const AnvilWorkerTreeSitterIndexResult *result) {
  return result && result->parser_reused;
}

uint32_t anvil_worker_treesitter_index_result_capabilities(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? result->result_capabilities : 0;
}

uint32_t anvil_worker_treesitter_index_result_project_symbol_count(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? anvil_ts_project_file_symbol_count(result->project_file) : 0;
}

uint32_t anvil_worker_treesitter_index_result_project_usage_count(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? anvil_ts_project_file_usage_count(result->project_file) : 0;
}

AnvilTSProjectFileResult *anvil_worker_treesitter_index_result_take_project_file(AnvilWorkerTreeSitterIndexResult *result) {
  if (!result) return NULL;
  AnvilTSProjectFileResult *file = result->project_file;
  result->project_file = NULL;
  return file;
}

const char *anvil_worker_treesitter_index_result_project_path(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? anvil_ts_project_file_path(result->project_file) : NULL;
}

const char *anvil_worker_treesitter_index_result_project_relpath(const AnvilWorkerTreeSitterIndexResult *result) {
  return result ? anvil_ts_project_file_relpath(result->project_file) : NULL;
}

bool anvil_worker_treesitter_index_result_project_symbol_at(const AnvilWorkerTreeSitterIndexResult *result, uint32_t index, AnvilTSProjectSymbolView *view) {
  return result && anvil_ts_project_file_symbol_at(result->project_file, index, view);
}

bool anvil_worker_treesitter_index_result_project_usage_at(const AnvilWorkerTreeSitterIndexResult *result, uint32_t index, AnvilTSProjectUsageView *view) {
  return result && anvil_ts_project_file_usage_at(result->project_file, index, view);
}

bool anvil_worker_treesitter_index_result_capture_at(
  const AnvilWorkerTreeSitterIndexResult *result,
  const char *kind,
  uint32_t index,
  const char **name,
  uint32_t *name_len,
  uint32_t *start_byte,
  uint32_t *end_byte,
  uint32_t *start_line,
  uint32_t *start_col,
  uint32_t *end_line,
  uint32_t *end_col,
  int32_t *priority,
  uint32_t *match_id,
  uint32_t *pattern_index,
  uint32_t *capture_index,
  uint32_t *order,
  uint64_t *node_id
) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  if (!query || index >= query->count) return false;
  const AnvilWorkerTreeSitterCapture *capture = &query->captures[index];
  if (name) *name = capture->name;
  if (name_len) *name_len = capture->name_len;
  if (start_byte) *start_byte = capture->start_byte;
  if (end_byte) *end_byte = capture->end_byte;
  if (start_line) *start_line = capture->start_point.row + 1;
  if (start_col) *start_col = capture->start_point.column + 1;
  if (end_line) *end_line = capture->end_point.row + 1;
  if (end_col) *end_col = capture->end_point.column + 1;
  if (priority) *priority = capture->priority;
  if (match_id) *match_id = capture->match_id;
  if (pattern_index) *pattern_index = capture->pattern_index;
  if (capture_index) *capture_index = capture->capture_index;
  if (order) *order = capture->order;
  if (node_id) *node_id = capture->node_id;
  return true;
}

typedef struct MarkdownIdentitySlot {
  uint64_t hash;
  uint32_t index_plus_one;
  bool consumed;
} MarkdownIdentitySlot;

static uint64_t markdown_capture_hash(
  const char *name,
  uint32_t name_len,
  uint32_t start_byte,
  uint32_t end_byte
) {
  uint64_t hash = UINT64_C(1469598103934665603);
  for (uint32_t i = 0; i < name_len; i++) {
    hash ^= (unsigned char)name[i];
    hash *= UINT64_C(1099511628211);
  }
  hash ^= start_byte;
  hash *= UINT64_C(1099511628211);
  hash ^= end_byte;
  hash *= UINT64_C(1099511628211);
  return hash ? hash : 1;
}

static uint32_t markdown_map_old_start_byte(uint32_t byte, const TSInputEdit *edit) {
  if (byte < edit->start_byte ||
    (byte == edit->start_byte && edit->old_end_byte > edit->start_byte)) return byte;
  if (byte >= edit->old_end_byte) return edit->new_end_byte + (byte - edit->old_end_byte);
  return edit->new_end_byte;
}

static uint32_t markdown_map_old_end_byte(uint32_t byte, const TSInputEdit *edit) {
  if (byte <= edit->start_byte) return byte;
  if (byte >= edit->old_end_byte) return edit->new_end_byte + (byte - edit->old_end_byte);
  return edit->new_end_byte;
}

static TSPoint markdown_map_old_point(TSPoint point, uint32_t byte,
  const TSInputEdit *edit, bool end_point) {
  if (byte < edit->start_byte || (byte == edit->start_byte &&
      (end_point || edit->old_end_byte > edit->start_byte))) return point;
  if (byte < edit->old_end_byte) return edit->new_end_point;
  if (point.row == edit->old_end_point.row) {
    point.column = edit->new_end_point.column + point.column - edit->old_end_point.column;
  }
  point.row = edit->new_end_point.row + point.row - edit->old_end_point.row;
  return point;
}

static uint64_t next_markdown_semantic_id(void) {
  return (uint64_t)(uint32_t)(SDL_AddAtomicInt(&markdown_semantic_id_sequence, 1) + 1);
}

static void reconcile_markdown_query_identities(
  AnvilWorkerTreeSitterQueryResult *current,
  const AnvilWorkerTreeSitterQueryResult *previous,
  const TSInputEdit *edit
) {
  uint32_t unmatched = 0;
  for (uint32_t i = 0; i < current->count; i++) {
    if (current->captures[i].reused_semantic_id) continue;
    current->captures[i].node_id = next_markdown_semantic_id();
    unmatched++;
  }
  if (!unmatched || !previous || previous->count == 0 || !edit) return;

  uint32_t capacity = 1;
  while (capacity < unmatched * 2 && capacity < UINT32_MAX / 2) capacity <<= 1;
  MarkdownIdentitySlot *slots = (MarkdownIdentitySlot *)SDL_calloc(capacity, sizeof(*slots));
  if (!slots) return;
  uint32_t mask = capacity - 1;
  /* Reused captures already have their identities. Match only new captures,
   * then scan the previous records once to supply their old identities. */
  for (uint32_t i = 0; i < current->count; i++) {
    const AnvilWorkerTreeSitterCapture *capture = &current->captures[i];
    if (capture->reused_semantic_id) continue;
    uint64_t hash = markdown_capture_hash(capture->name, capture->name_len,
      capture->start_byte, capture->end_byte);
    uint32_t slot = (uint32_t)hash & mask;
    while (slots[slot].index_plus_one) slot = (slot + 1) & mask;
    slots[slot] = (MarkdownIdentitySlot) { .hash = hash, .index_plus_one = i + 1 };
  }
  for (uint32_t i = 0; i < previous->count && unmatched; i++) {
    const AnvilWorkerTreeSitterCapture *candidate = &previous->captures[i];
    uint32_t start = markdown_map_old_start_byte(candidate->start_byte, edit);
    uint32_t end = markdown_map_old_end_byte(candidate->end_byte, edit);
    uint64_t hash = markdown_capture_hash(candidate->name, candidate->name_len, start, end);
    uint32_t slot = (uint32_t)hash & mask;
    while (slots[slot].index_plus_one) {
      AnvilWorkerTreeSitterCapture *capture =
        &current->captures[slots[slot].index_plus_one - 1];
      if (!slots[slot].consumed && slots[slot].hash == hash &&
        candidate->name_len == capture->name_len &&
        memcmp(candidate->name, capture->name, capture->name_len) == 0 &&
        start == capture->start_byte && end == capture->end_byte) {
        capture->node_id = candidate->node_id;
        slots[slot].consumed = true;
        unmatched--;
        break;
      }
      slot = (slot + 1) & mask;
    }
  }
  SDL_free(slots);
}

static bool capture_line_less(
  const AnvilWorkerTreeSitterQueryResult *query,
  uint32_t left,
  uint32_t right
) {
  const AnvilWorkerTreeSitterCapture *a = &query->captures[left];
  const AnvilWorkerTreeSitterCapture *b = &query->captures[right];
  if (a->start_point.row != b->start_point.row) return a->start_point.row < b->start_point.row;
  if (a->start_byte != b->start_byte) return a->start_byte < b->start_byte;
  return a->order < b->order;
}

static uint32_t capture_effective_end_line(const AnvilWorkerTreeSitterCapture *capture) {
  uint32_t line = capture->end_point.row + 1;
  if (capture->end_point.column == 0 && capture->end_point.row > capture->start_point.row) line--;
  return line;
}

static int capture_source_compare(const void *left, const void *right) {
  const AnvilWorkerTreeSitterCapture *a = (const AnvilWorkerTreeSitterCapture *)left;
  const AnvilWorkerTreeSitterCapture *b = (const AnvilWorkerTreeSitterCapture *)right;
  if (a->start_byte < b->start_byte) return -1;
  if (a->start_byte > b->start_byte) return 1;
  if (a->end_byte > b->end_byte) return -1;
  if (a->end_byte < b->end_byte) return 1;
  uint32_t shared = a->name_len < b->name_len ? a->name_len : b->name_len;
  int name_order = memcmp(a->name, b->name, shared);
  if (name_order != 0) return name_order;
  if (a->name_len < b->name_len) return -1;
  if (a->name_len > b->name_len) return 1;
  if (a->order < b->order) return -1;
  if (a->order > b->order) return 1;
  return 0;
}

static void merge_capture_order(AnvilWorkerTreeSitterQueryResult *query, uint32_t prefix) {
  /* Edits retain the sorted prefix. Only the new query's captures need a sort. */
  for (uint32_t i = 1; i < prefix; i++) {
    if (capture_source_compare(&query->captures[i - 1], &query->captures[i]) > 0) {
      qsort(query->captures, query->count, sizeof(*query->captures), capture_source_compare);
      return;
    }
  }
  if (prefix == query->count) return;
  qsort(query->captures + prefix, query->count - prefix,
    sizeof(*query->captures), capture_source_compare);
  AnvilWorkerTreeSitterCapture *merged = SDL_malloc(sizeof(*merged) * query->count);
  if (!merged) {
    qsort(query->captures, query->count, sizeof(*query->captures), capture_source_compare);
    return;
  }
  uint32_t left = 0, right = prefix, count = 0;
  while (left < prefix && right < query->count) {
    bool take_left = capture_source_compare(&query->captures[left], &query->captures[right]) <= 0;
    merged[count++] = query->captures[take_left ? left++ : right++];
  }
  if (left < prefix) memcpy(merged + count, query->captures + left,
    sizeof(*merged) * (prefix - left));
  else if (right < query->count) memcpy(merged + count, query->captures + right,
    sizeof(*merged) * (query->count - right));
  SDL_free(query->captures);
  query->captures = merged;
  query->capacity = query->count;
}

static void normalize_capture_order(AnvilWorkerTreeSitterQueryResult *query, uint32_t reused_count) {
  if (!query) return;
  if (reused_count && query->count > 1) merge_capture_order(query, reused_count);
  for (uint32_t i = 0; i < query->count; i++) {
    query->captures[i].order = i;
    if (reused_count) query->captures[i].match_id = i;
  }
}

static bool enforce_query_capture_limit(
  AnvilWorkerTreeSitterQueryResult *query,
  uint32_t max_captures
) {
  if (!query || max_captures == 0 || query->count <= max_captures) return true;
  if (!query->status || (strcmp(query->status, "ready") != 0 &&
      strcmp(query->status, "limit") != 0)) return true;
  for (uint32_t i = max_captures; i < query->count; i++) {
    SDL_free(query->captures[i].name);
    query->captures[i].name = NULL;
  }
  query->count = max_captures;
  query->exceeded_match_limit = true;
  SDL_free(query->status);
  query->status = pool_strdup("limit");
  return query->status != NULL;
}

static uint32_t build_line_tree(
  AnvilWorkerTreeSitterQueryResult *query,
  uint32_t node,
  uint32_t left,
  uint32_t right
) {
  if (right - left == 1) {
    uint32_t value = capture_effective_end_line(&query->captures[query->line_order[left]]);
    query->line_tree_max_end[node] = value;
    return value;
  }
  uint32_t mid = left + (right - left) / 2;
  uint32_t a = build_line_tree(query, node * 2, left, mid);
  uint32_t b = build_line_tree(query, node * 2 + 1, mid, right);
  query->line_tree_max_end[node] = a > b ? a : b;
  return query->line_tree_max_end[node];
}

static uint32_t markdown_capture_line_bit(const char *name) {
  if (!name) return 0;
  if (strncmp(name, "block.", 6) == 0) {
    const char *rest = name + 6;
    if (strcmp(rest, "paragraph") == 0) return ANVIL_MD_LINE_PARAGRAPH;
    if (strcmp(rest, "heading") == 0) return ANVIL_MD_LINE_HEADING;
    if (strcmp(rest, "quote") == 0) return ANVIL_MD_LINE_QUOTE;
    if (strcmp(rest, "list") == 0 || strcmp(rest, "list_item") == 0) return ANVIL_MD_LINE_LIST;
    if (strcmp(rest, "code.fenced") == 0) return ANVIL_MD_LINE_CODE_FENCED;
    if (strcmp(rest, "code.indented") == 0 || strcmp(rest, "frontmatter") == 0
      || strcmp(rest, "html") == 0) {
      return ANVIL_MD_LINE_RAW_BLOCK;
    }
    if (strcmp(rest, "thematic_break") == 0) return ANVIL_MD_LINE_THEMATIC_BREAK;
    if (strncmp(rest, "table", 5) == 0) return ANVIL_MD_LINE_TABLE;
    return ANVIL_MD_LINE_OTHER;
  }
  if (strncmp(name, "span.", 5) == 0) {
    const char *rest = name + 5;
    if (strcmp(rest, "comment") == 0) return ANVIL_MD_LINE_COMMENT;
    if (strcmp(rest, "strong") == 0 || strcmp(rest, "emphasis") == 0
      || strcmp(rest, "strikethrough") == 0 || strcmp(rest, "code") == 0
      || strcmp(rest, "highlight") == 0 || strcmp(rest, "escape") == 0
      || strcmp(rest, "html") == 0) {
      return ANVIL_MD_LINE_FORMATTING;
    }
    if (strcmp(rest, "link") == 0 || strcmp(rest, "link_reference") == 0
      || strcmp(rest, "image") == 0 || strcmp(rest, "wiki_link") == 0
      || strcmp(rest, "embed") == 0) {
      return ANVIL_MD_LINE_LINK;
    }
    if (strcmp(rest, "math") == 0) return ANVIL_MD_LINE_MATH;
    if (strcmp(rest, "hard_break") == 0) return ANVIL_MD_LINE_HARD_BREAK;
    if (strncmp(rest, "footnote", 8) == 0) return ANVIL_MD_LINE_FOOTNOTE;
    if (strcmp(rest, "tag") == 0) return ANVIL_MD_LINE_TAG;
    return ANVIL_MD_LINE_OTHER;
  }
  if (strcmp(name, "marker.footnote_definition_open") == 0) return ANVIL_MD_LINE_FOOTNOTE;
  return 0;
}

static void mark_query_line_masks(
  const AnvilWorkerTreeSitterQueryResult *query,
  uint32_t *masks,
  uint32_t line_count
) {
  if (!query || !masks || line_count == 0) return;
  for (uint32_t i = 0; i < query->count; i++) {
    const AnvilWorkerTreeSitterCapture *capture = &query->captures[i];
    uint32_t bit = markdown_capture_line_bit(capture->name);
    if (!bit) continue;
    uint32_t l1 = capture->start_point.row + 1;
    uint32_t l2 = capture_effective_end_line(capture);
    if (l1 < 1) l1 = 1;
    if (l2 > line_count) l2 = line_count;
    for (uint32_t l = l1; l <= l2; l++) masks[l - 1] |= bit;
  }
}

static void build_markdown_line_masks(AnvilWorkerTreeSitterIndexResult *result) {
  if (!result || result->line_count == 0) return;
  uint32_t *masks = (uint32_t *)SDL_calloc(result->line_count, sizeof(uint32_t));
  if (!masks) return;
  mark_query_line_masks(&result->outline, masks, result->line_count);
  mark_query_line_masks(&result->usage, masks, result->line_count);
  SDL_free(result->markdown_line_masks);
  result->markdown_line_masks = masks;
  result->markdown_line_mask_count = result->line_count;
}

static void build_query_line_index(AnvilWorkerTreeSitterQueryResult *query) {
  if (!query || query->count == 0) {
    if (query) query->line_index_ready = true;
    return;
  }
  size_t capture_count = query->count;
  if (capture_count > SIZE_MAX / sizeof(*query->line_order) ||
    capture_count > SIZE_MAX / (4 * sizeof(*query->line_tree_max_end))) return;
  query->line_order = (uint32_t *)SDL_malloc(sizeof(*query->line_order) * capture_count);
  uint32_t *scratch = (uint32_t *)SDL_malloc(sizeof(*scratch) * capture_count);
  query->line_tree_max_end = (uint32_t *)SDL_calloc(capture_count * 4, sizeof(*query->line_tree_max_end));
  if (!query->line_order || !scratch || !query->line_tree_max_end) {
    SDL_free(query->line_order);
    SDL_free(scratch);
    SDL_free(query->line_tree_max_end);
    query->line_order = NULL;
    query->line_tree_max_end = NULL;
    return;
  }
  for (uint32_t i = 0; i < query->count; i++) query->line_order[i] = i;
  for (uint32_t width = 1; width < query->count; width *= 2) {
    for (uint32_t left = 0; left < query->count; left += width * 2) {
      uint32_t mid = left + width < query->count ? left + width : query->count;
      uint32_t right = left + width * 2 < query->count ? left + width * 2 : query->count;
      uint32_t i = left, j = mid, out = left;
      while (i < mid || j < right) {
        if (j >= right || (i < mid && capture_line_less(query, query->line_order[i], query->line_order[j]))) {
          scratch[out++] = query->line_order[i++];
        } else {
          scratch[out++] = query->line_order[j++];
        }
      }
    }
    memcpy(query->line_order, scratch, sizeof(*scratch) * query->count);
    if (width > query->count / 2) break;
  }
  SDL_free(scratch);
  build_line_tree(query, 1, 0, query->count);
  query->line_index_ready = true;
}

static void collect_line_matches(
  const AnvilWorkerTreeSitterQueryResult *query,
  uint32_t node,
  uint32_t left,
  uint32_t right,
  uint32_t line1,
  uint32_t line2,
  uint32_t *indices,
  uint32_t capacity,
  uint32_t *count
) {
  if (left >= right || query->line_tree_max_end[node] < line1) return;
  const AnvilWorkerTreeSitterCapture *first = &query->captures[query->line_order[left]];
  if (first->start_point.row + 1 > line2) return;
  if (right - left == 1) {
    uint32_t index = query->line_order[left];
    const AnvilWorkerTreeSitterCapture *capture = &query->captures[index];
    if (capture_effective_end_line(capture) >= line1 && capture->start_point.row + 1 <= line2) {
      if (*count < capacity) indices[*count] = index;
      (*count)++;
    }
    return;
  }
  uint32_t mid = left + (right - left) / 2;
  collect_line_matches(query, node * 2, left, mid, line1, line2, indices, capacity, count);
  collect_line_matches(query, node * 2 + 1, mid, right, line1, line2, indices, capacity, count);
}

uint32_t anvil_worker_treesitter_index_result_captures_for_lines(
  const AnvilWorkerTreeSitterIndexResult *result,
  const char *kind,
  uint32_t line1,
  uint32_t line2,
  uint32_t *indices,
  uint32_t capacity
) {
  const AnvilWorkerTreeSitterQueryResult *query = treesitter_query_result_for_kind(result, kind);
  if (!query || line1 == 0 || line2 < line1) return 0;
  uint32_t count = 0;
  if (query->line_index_ready && query->count > 0) {
    collect_line_matches(query, 1, 0, query->count, line1, line2, indices, capacity, &count);
    return count;
  }
  for (uint32_t i = 0; i < query->count; i++) {
    const AnvilWorkerTreeSitterCapture *capture = &query->captures[i];
    if (capture_effective_end_line(capture) < line1 || capture->start_point.row + 1 > line2) continue;
    if (count < capacity) indices[count] = i;
    count++;
  }
  return count;
}

static void enqueue_result(AnvilWorkerPool *pool, AnvilWorkerResult *result) {
  if (!pool || !result) return;
  if (!pool->result_mutex) {
    anvil_worker_result_free(result);
    return;
  }
  SDL_LockMutex(pool->result_mutex);
  result->next = NULL;
  *pool->result_last = result;
  pool->result_last = &result->next;
  pool->result_count++;
  SDL_UnlockMutex(pool->result_mutex);
}

static void enqueue_simple_result(AnvilWorkerPool *pool, AnvilWorkerJob *job, const char *type) {
  AnvilWorkerResult *result = result_new(job, type);
  enqueue_result(pool, result);
}

static void running_add_locked(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  if (!pool || !job) return;
  job->running_next = pool->running_first;
  pool->running_first = job;
}

static void running_remove_locked(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  if (!pool || !job) return;
  AnvilWorkerJob **cursor = &pool->running_first;
  while (*cursor) {
    if (*cursor == job) {
      *cursor = job->running_next;
      job->running_next = NULL;
      return;
    }
    cursor = &(*cursor)->running_next;
  }
}

static void cancel_running_locked(AnvilWorkerPool *pool) {
  for (AnvilWorkerJob *job = pool ? pool->running_first : NULL; job; job = job->running_next) {
    SDL_SetAtomicInt(&job->cancel, 1);
  }
}

static bool job_cancelled(const AnvilWorkerJob *job) {
  if (!job) return false;
  if (job->cancel_parent) return job_cancelled(job->cancel_parent);
  return SDL_GetAtomicInt((SDL_AtomicInt *)&job->cancel) != 0;
}

static bool project_snapshot_cancelled(void *payload) {
  return job_cancelled((const AnvilWorkerJob *)payload);
}

static void sleep_cooperative(uint32_t ms) {
  if (ms > 0) SDL_Delay(ms);
}

static void run_test_echo(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  AnvilWorkerResult *result = result_new(job, "result");
  if (result) result->value = pool_strdup(job->value ? job->value : "");
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

static void run_test_count(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  int count = job->count > 0 ? job->count : 1;
  for (int i = 1; i <= count; ++i) {
    if (job_cancelled(job)) {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(pool, job, "cancelled");
      return;
    }
    AnvilWorkerResult *progress = result_new(job, "progress");
    if (progress) progress->index = i;
    enqueue_result(pool, progress);
    sleep_cooperative(job->sleep_ms);
  }
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

static void run_test_fail(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
  AnvilWorkerResult *result = result_new(job, "error");
  if (result) result->error = pool_strdup(job->value ? job->value : "native worker test failure");
  enqueue_result(pool, result);
}

static void run_language_detect(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  AnvilLanguageDetection detection;
  char *error = NULL;
  if (!job->path || !job->text
      || !anvil_language_detect(job->path, job->text, job->text_len, &detection, &error)) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = error ? error : pool_strdup("native language detection failed");
    else SDL_free(error);
    enqueue_result(pool, result);
    return;
  }
  if (job_cancelled(job)) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }

  char scores[2048];
  size_t used = 0;
  for (size_t i = 0; i < ANVIL_LANGUAGE_DETECTOR_CLASS_COUNT; i++) {
    int written = snprintf(
      scores + used, sizeof(scores) - used, "%s %.9g\n",
      anvil_language_detector_slug(i), detection.probabilities[i]
    );
    if (written < 0 || (size_t)written >= sizeof(scores) - used) {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = pool_strdup("native language detection result is too large");
      enqueue_result(pool, result);
      return;
    }
    used += (size_t)written;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result || !(result->value = pool_textdup(scores, used))) {
    anvil_worker_result_free(result);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *failed = result_new(job, "error");
    if (failed) failed->error = pool_strdup("out of memory publishing language detection");
    enqueue_result(pool, failed);
    return;
  }
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

/* Decodes a JPEG for drawing at the job's size. The `imagedecoded` event wakes an idle event loop to drain it. */
static void run_image_decode(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  char *error = NULL;
  int covers_width = 0, covers_height = 0;
  /* A newer request cancels a queued one, such as while the user browses wallpapers. */
  SDL_Surface *image = job->path && !job_cancelled(job) ? anvil_image_decode_jpeg(job->path, (int)job->image_width,
    (int)job->image_height, &covers_width, &covers_height, &error) : NULL;
  CustomEvent wake = {0};
  if (job_cancelled(job)) {
    SDL_DestroySurface(image);
    SDL_free(error);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }
  AnvilWorkerResult *result = image ? result_new(job, "result") : NULL;
  if (!result) {
    SDL_DestroySurface(image);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *failed = result_new(job, "error");
    if (failed) failed->error = error ? error : pool_strdup("cannot decode the image");
    else SDL_free(error);
    enqueue_result(pool, failed);
    push_custom_event("imagedecoded", &wake);
    return;
  }
  result->image = image;
  result->image_covers_width = covers_width;
  result->image_covers_height = covers_height;
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
  push_custom_event("imagedecoded", &wake);
}

#ifdef _WIN32
/* The plain text of a Terminal Session's saved screen, one line for each row. `path` names the file. `text` names
   the Project and `value` the Terminal Session that own it. */
static void run_terminal_snapshot_text(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  GhosttyTerminal model = NULL;
  DWORD error = ERROR_SUCCESS;
  uint8_t *text = NULL;
  size_t length = 0;
  bool ok = job->path && job->text && job->value &&
    anvil_terminal_snapshot_load(job->path, job->text, job->value, &model, &error) &&
    anvil_terminal_model_text(model, &text, &length);
  if (model) ghostty_terminal_free(model);
  if (job_cancelled(job)) {
    free(text);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }
  AnvilWorkerResult *result = ok ? result_new(job, "result") : NULL;
  if (result && !(result->value = pool_textdup((const char *)text, length))) {
    anvil_worker_result_free(result);
    result = NULL;
  }
  free(text);
  if (!result) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *failed = result_new(job, "error");
    if (failed) {
      char buffer[96];
      snprintf(buffer, sizeof(buffer), "cannot read the saved Terminal screen (Windows error %lu)",
        (unsigned long)error);
      failed->error = pool_strdup(ok ? "out of memory publishing Terminal text" : buffer);
    }
    enqueue_result(pool, failed);
    return;
  }
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}
#endif

typedef struct AnvilWorkerTSParseRun {
  uint64_t started_ticks;
  uint32_t timeout_ms;
  /* Nonzero for an input-thread run. Passing it cancels the whole run. */
  uint64_t deadline_ns;
  AnvilWorkerJob *job;
  AnvilWorkerCancelToken *cancel_token;
  bool timed_out;
  bool cancelled;
} AnvilWorkerTSParseRun;

static bool worker_job_or_token_cancelled(AnvilWorkerJob *job, AnvilWorkerCancelToken *token) {
  return job_cancelled(job) || anvil_worker_cancel_token_cancelled(token);
}

static bool treesitter_run_deadline_passed(const AnvilWorkerTSParseRun *run) {
  return run && run->deadline_ns && SDL_GetTicksNS() >= run->deadline_ns;
}

static bool treesitter_cancel_callback(void *payload) {
  AnvilWorkerTSParseRun *run = (AnvilWorkerTSParseRun *)payload;
  return run && (worker_job_or_token_cancelled(run->job, run->cancel_token)
    || treesitter_run_deadline_passed(run));
}

static bool treesitter_deadline_callback(void *payload) {
  AnvilWorkerTSParseRun *run = (AnvilWorkerTSParseRun *)payload;
  if (!run) return false;
  if (worker_job_or_token_cancelled(run->job, run->cancel_token)
      || treesitter_run_deadline_passed(run)) {
    run->cancelled = true;
    return true;
  }
  if (run->timeout_ms > 0 && SDL_GetTicks() - run->started_ticks >= run->timeout_ms) {
    run->timed_out = true;
    return true;
  }
  return false;
}

static bool treesitter_parse_progress(TSParseState *parse_state) {
  AnvilWorkerTSParseRun *run = (AnvilWorkerTSParseRun *) parse_state->payload;
  if (!run) return false;
  if (worker_job_or_token_cancelled(run->job, run->cancel_token)) {
    run->cancelled = true;
    return true;
  }
  if (run->timeout_ms > 0 && SDL_GetTicks() - run->started_ticks >= run->timeout_ms) {
    run->timed_out = true;
    return true;
  }
  return false;
}

static bool validate_text_buffer(char *text, size_t input_len, uint32_t *output_len, char **error) {
  if (!text || !output_len) return false;
  if (input_len > UINT32_MAX) {
    pool_set_error(error, "Tree-sitter input exceeds 4GB byte limit");
    return false;
  }
  if (memchr(text, '\0', input_len) != NULL) {
    pool_set_error(error, "Tree-sitter input contains embedded NUL");
    return false;
  }
  *output_len = (uint32_t)input_len;
  return true;
}

static bool normalize_text_in_place(char *text, size_t input_len, uint32_t *output_len, char **error) {
  if (!validate_text_buffer(text, input_len, output_len, error)) return false;
  size_t read = 0;
  size_t write = 0;
  while (read < input_len) {
    if (text[read] == '\r') {
      if (read + 1 < input_len && text[read + 1] == '\n') read++;
      text[write++] = '\n';
      read++;
    } else {
      text[write++] = text[read++];
    }
  }
  text[write] = '\0';
  *output_len = (uint32_t)write;
  return true;
}

static char *read_file_text(const char *path, size_t *text_len, uint32_t max_file_bytes, char **error) {
  if (text_len) *text_len = 0;
  if (!path || !path[0]) {
    pool_set_error(error, "Tree-sitter native index job requires text or path");
    return NULL;
  }
  FILE *fp = fopen(path, "rb");
  if (!fp) {
    pool_set_error(error, "failed to open Tree-sitter index file");
    return NULL;
  }
  if (fseek(fp, 0, SEEK_END) != 0) {
    fclose(fp);
    pool_set_error(error, "failed to seek Tree-sitter index file");
    return NULL;
  }
  long raw_size = ftell(fp);
  if (raw_size >= 0 && max_file_bytes && (uint64_t)raw_size > max_file_bytes) {
    fclose(fp);
    pool_set_error(error, "Tree-sitter index file exceeds byte limit");
    return NULL;
  }
  if (raw_size < 0 || (uint64_t)raw_size > UINT32_MAX) {
    fclose(fp);
    pool_set_error(error, raw_size < 0 ? "failed to size Tree-sitter index file" : "Tree-sitter input exceeds 4GB byte limit");
    return NULL;
  }
  if (fseek(fp, 0, SEEK_SET) != 0) {
    fclose(fp);
    pool_set_error(error, "failed to rewind Tree-sitter index file");
    return NULL;
  }
  char *text = (char *)malloc((size_t)raw_size + 1);
  if (!text) {
    fclose(fp);
    pool_set_error(error, "out of memory reading Tree-sitter index file");
    return NULL;
  }
  size_t read = fread(text, 1, (size_t)raw_size, fp);
  fclose(fp);
  if (read != (size_t)raw_size) {
    free(text);
    pool_set_error(error, "failed to read Tree-sitter index file");
    return NULL;
  }
  text[read] = '\0';
  if (text_len) *text_len = read;
  return text;
}

static const TSQuery *cached_treesitter_query(
  const AnvilTSLanguage *language,
  const char *kind,
  const char *source,
  uint32_t source_len,
  AnvilWorkerTreeSitterQueryResult *query_result,
  char **error
) {
  if (!language || !source || source_len == 0) return NULL;
  AnvilTSQueryCacheResult cached;
  if (!anvil_ts_query_cache_get(
      anvil_ts_language_ptr(language), kind ? kind : "", source, source_len, &cached
    )) {
    pool_set_error(error, "failed to allocate Tree-sitter query cache entry");
    return NULL;
  }
  if (query_result) {
    query_result->query_fingerprint = cached.fingerprint;
    query_result->query_cache_hit = cached.cache_hit;
    query_result->query_cache_miss = !cached.cache_hit;
  }
  if (!cached.query) pool_set_error(error, cached.error ? cached.error : "Tree-sitter query compilation failed");
  return cached.query;
}

/* Cached per compiled query in query_cache.c so first parses never recompile
 * the query just to check incremental reuse eligibility. */
static bool query_is_capture_local_structural(
  const AnvilTSLanguage *language,
  const char *source,
  uint32_t source_len
) {
  if (!language || !source || source_len == 0) return false;
  AnvilTSQueryCacheResult cached;
  if (!anvil_ts_query_cache_get(
      anvil_ts_language_ptr(language), "outline", source, source_len, &cached
    )) {
    return false;
  }
  return cached.query != NULL && cached.capture_local_structural;
}

static const char *treesitter_query_status_from_error(const char *error, bool exceeded_match_limit) {
  if (exceeded_match_limit) return "limit";
  if (!error) return "failed";
  if (strstr(error, "cancelled")) return "cancelled";
  if (strstr(error, "timed out")) return "timeout";
  if (strstr(error, "limit exceeded")) return "limit";
  return "failed";
}

static bool collect_treesitter_index_capture(const AnvilTSQueryCapture *capture, void *payload) {
  AnvilWorkerTreeSitterQueryResult *query = (AnvilWorkerTreeSitterQueryResult *)payload;
  if (!query || !capture) return false;
  if (query->count == query->capacity) {
    uint32_t next_capacity = query->capacity ? query->capacity * 2 : 64;
    AnvilWorkerTreeSitterCapture *next = (AnvilWorkerTreeSitterCapture *)SDL_realloc(query->captures, sizeof(*next) * next_capacity);
    if (!next) return false;
    query->captures = next;
    query->capacity = next_capacity;
  }
  AnvilWorkerTreeSitterCapture *copy = &query->captures[query->count];
  memset(copy, 0, sizeof(*copy));
  copy->name = (char *)SDL_malloc((size_t)capture->name_len + 1);
  if (!copy->name) return false;
  memcpy(copy->name, capture->name, capture->name_len);
  copy->name[capture->name_len] = '\0';
  copy->name_len = capture->name_len;
  copy->start_byte = capture->start_byte;
  copy->end_byte = capture->end_byte;
  copy->start_point = capture->start_point;
  copy->end_point = capture->end_point;
  copy->priority = capture->priority;
  copy->match_id = capture->match_id;
  copy->pattern_index = capture->pattern_index;
  copy->capture_index = capture->capture_index;
  copy->order = query->count;
  copy->node_id = capture->node_id;
  query->count++;
  return true;
}

static bool markdown_exclusion_name(const AnvilWorkerTreeSitterCapture *capture) {
  if (!capture || !capture->name) return false;
  return strcmp(capture->name, "block.code.fenced") == 0 ||
    strcmp(capture->name, "block.code.indented") == 0 ||
    strcmp(capture->name, "block.frontmatter") == 0 ||
    strcmp(capture->name, "block.html") == 0 ||
    strcmp(capture->name, "span.code") == 0 ||
    strcmp(capture->name, "span.html") == 0 ||
    strcmp(capture->name, "span.math") == 0;
}

static int markdown_exclusion_compare(const void *left, const void *right) {
  const AnvilMarkdownExclusion *a = (const AnvilMarkdownExclusion *)left;
  const AnvilMarkdownExclusion *b = (const AnvilMarkdownExclusion *)right;
  if (a->start_byte < b->start_byte) return -1;
  if (a->start_byte > b->start_byte) return 1;
  if (a->end_byte < b->end_byte) return -1;
  if (a->end_byte > b->end_byte) return 1;
  return 0;
}

static AnvilMarkdownExclusion *markdown_exclusions_build(
  const AnvilWorkerTreeSitterIndexResult *result,
  uint32_t *out_count
) {
  *out_count = 0;
  uint32_t capacity = result->outline.count + result->usage.count;
  if (capacity == 0) return NULL;
  AnvilMarkdownExclusion *ranges = (AnvilMarkdownExclusion *)SDL_malloc(sizeof(*ranges) * capacity);
  if (!ranges) {
    *out_count = UINT32_MAX;
    return NULL;
  }
  const AnvilWorkerTreeSitterQueryResult *queries[] = { &result->outline, &result->usage };
  for (uint32_t q = 0; q < 2; q++) {
    for (uint32_t i = 0; i < queries[q]->count; i++) {
      const AnvilWorkerTreeSitterCapture *capture = &queries[q]->captures[i];
      if (!markdown_exclusion_name(capture)) continue;
      ranges[(*out_count)++] = (AnvilMarkdownExclusion) {
        .start_byte = capture->start_byte,
        .end_byte = capture->end_byte,
      };
    }
  }
  if (*out_count == 0) {
    SDL_free(ranges);
    return NULL;
  }
  qsort(ranges, *out_count, sizeof(*ranges), markdown_exclusion_compare);
  uint32_t merged = 0;
  for (uint32_t i = 0; i < *out_count; i++) {
    if (merged > 0 && ranges[i].start_byte <= ranges[merged - 1].end_byte) {
      if (ranges[i].end_byte > ranges[merged - 1].end_byte) {
        ranges[merged - 1].end_byte = ranges[i].end_byte;
      }
    } else {
      ranges[merged++] = ranges[i];
    }
  }
  *out_count = merged;
  return ranges;
}

static TSPoint markdown_snapshot_point(const AnvilTSSnapshot *snapshot, uint32_t byte) {
  if (byte > snapshot->byte_len) byte = snapshot->byte_len;
  if (byte == snapshot->byte_len && byte > 0 && snapshot->bytes[byte - 1] == '\n') {
    return (TSPoint) { .row = snapshot->line_count, .column = 0 };
  }
  uint32_t low = 0, high = snapshot->line_count;
  while (low + 1 < high) {
    uint32_t mid = low + (high - low) / 2;
    if (snapshot->line_starts[mid] <= byte) low = mid;
    else high = mid;
  }
  return (TSPoint) { .row = low, .column = byte - snapshot->line_starts[low] };
}

typedef struct MarkdownExtensionCollector {
  AnvilWorkerTreeSitterQueryResult *query;
  AnvilWorkerTreeSitterIndexResult *index_result;
  const AnvilTSSnapshot *snapshot;
  uint32_t max_captures;
  bool limit_reached;
  bool out_of_memory;
} MarkdownExtensionCollector;

static bool collect_markdown_extension_capture(
  const AnvilMarkdownExtensionCapture *capture,
  void *payload
) {
  MarkdownExtensionCollector *collector = (MarkdownExtensionCollector *)payload;
  if (collector->max_captures > 0 && collector->query->count >= collector->max_captures) {
    collector->limit_reached = true;
    return false;
  }
  AnvilTSQueryCapture synthetic = {
    .name = capture->name,
    .name_len = (uint32_t)strlen(capture->name),
    .start_byte = capture->start_byte,
    .end_byte = capture->end_byte,
    .start_point = markdown_snapshot_point(collector->snapshot, capture->start_byte),
    .end_point = markdown_snapshot_point(collector->snapshot, capture->end_byte),
    .match_id = UINT32_MAX - capture->match_id,
    .pattern_index = UINT32_MAX,
    .capture_index = UINT32_MAX,
    .order = collector->query->count,
  };
  if (!collect_treesitter_index_capture(&synthetic, collector->query)) {
    collector->out_of_memory = true;
    return false;
  }
  AnvilWorkerTreeSitterIndexResult *result = collector->index_result;
  AnvilRowList *rows = NULL;
  if (strcmp(capture->name, "span.footnote_definition") == 0) {
    rows = &result->markdown_footnote_definitions;
  } else if (strcmp(capture->name, "span.footnote_reference") == 0 ||
             strcmp(capture->name, "span.footnote_inline") == 0) {
    rows = &result->markdown_footnotes;
  }
  if (rows && !row_list_append(rows, synthetic.start_point.row)) {
    collector->out_of_memory = true;
    return false;
  }
  return true;
}

static bool run_treesitter_index_query(
  AnvilWorkerTreeSitterIndexResult *index_result,
  const AnvilTSLanguage *language,
  const char *field,
  const char *source,
  uint32_t source_len,
  TSTree *tree,
  const AnvilTSSnapshot *snapshot,
  uint32_t byte_start,
  uint32_t byte_end,
  AnvilWorkerTSParseRun *run,
  TSQueryCursor *cursor,
  uint32_t match_limit,
  uint32_t max_captures,
  uint32_t timeout_ms,
  char **fatal_error
) {
  AnvilWorkerTreeSitterQueryResult *query_result = treesitter_query_result_for_kind_mut(index_result, field);
  if (!query_result || !source || source_len == 0) return true;
  bool delete_cursor = false;
  if (!cursor) {
    cursor = ts_query_cursor_new();
    delete_cursor = true;
    if (!cursor) {
      pool_set_error(fatal_error, "failed to allocate Tree-sitter query cursor");
      return false;
    }
  }
  char *compile_error = NULL;
  uint64_t compile_started_ns = SDL_GetTicksNS();
  const TSQuery *query = cached_treesitter_query(
    language, field, source, source_len, query_result, &compile_error
  );
  query_result->query_compile_ns = SDL_GetTicksNS() - compile_started_ns;
  if (!query) {
    query_result->status = pool_strdup("failed");
    query_result->error = compile_error;
    if (delete_cursor) ts_query_cursor_delete(cursor);
    return true;
  }
  uint64_t started = SDL_GetTicks();
  uint64_t started_ns = SDL_GetTicksNS();
  bool exceeded = false;
  char *query_error = NULL;
  bool ok = anvil_ts_query_captures_in_tree_with_cursor(
    tree,
    snapshot,
    query,
    cursor,
    byte_start,
    byte_end,
    match_limit,
    max_captures,
    timeout_ms,
    collect_treesitter_index_capture,
    query_result,
    treesitter_cancel_callback,
    run,
    &exceeded,
    &query_error
  );
  query_result->query_ms = SDL_GetTicks() - started;
  query_result->query_ns = SDL_GetTicksNS() - started_ns;
  query_result->exceeded_match_limit = exceeded;
  query_result->status = pool_strdup(ok ? (exceeded ? "limit" : "ready") : treesitter_query_status_from_error(query_error, exceeded));
  if (!ok && !query_error && !query_result->status) pool_set_error(fatal_error, "out of memory storing Tree-sitter query status");
  if (query_error) {
    query_result->error = pool_strdup(query_error);
    free(query_error);
  }
  if (delete_cursor) ts_query_cursor_delete(cursor);
  return true;
}

static AnvilTSProjectCapture *project_capture_array(const AnvilWorkerTreeSitterQueryResult *query) {
  if (!query || !query->count) return NULL;
  if ((size_t)query->count > SIZE_MAX / sizeof(AnvilTSProjectCapture)) return NULL;
  AnvilTSProjectCapture *captures = (AnvilTSProjectCapture *)SDL_malloc(sizeof(*captures) * query->count);
  if (!captures) return NULL;
  for (uint32_t i = 0; i < query->count; i++) {
    const AnvilWorkerTreeSitterCapture *source = &query->captures[i];
    captures[i] = (AnvilTSProjectCapture) {
      .name = source->name,
      .name_len = source->name_len,
      .start_byte = source->start_byte,
      .end_byte = source->end_byte,
      .start_point = source->start_point,
      .end_point = source->end_point,
      .match_id = source->match_id,
      .order = source->order,
    };
  }
  return captures;
}

static bool build_project_file_records(
  AnvilWorkerTreeSitterIndexResult *result,
  const AnvilWorkerJob *job,
  const AnvilTSSnapshot *snapshot,
  char **fatal_error
) {
  AnvilTSProjectCapture *outline = project_capture_array(&result->outline);
  AnvilTSProjectCapture *usages = project_capture_array(&result->usage);
  if ((result->outline.count && !outline) || (result->usage.count && !usages)) {
    SDL_free(outline);
    SDL_free(usages);
    pool_set_error(fatal_error, "out of memory preparing native Project captures");
    return false;
  }
  char *project_error = NULL;
  result->project_file = anvil_ts_project_file_build(
    snapshot,
    job->path ? job->path : "",
    job->relpath ? job->relpath : (job->path ? job->path : ""),
    result->language,
    outline,
    result->outline.count,
    usages,
    result->usage.count,
    &project_error
  );
  SDL_free(outline);
  SDL_free(usages);
  if (!result->project_file) {
    pool_set_error(fatal_error, project_error ? project_error : "native Project record construction failed");
    free(project_error);
    return false;
  }
  return true;
}

static AnvilWorkerTreeSitterIndexResult *execute_treesitter_index_text(
  AnvilWorkerContext *context,
  AnvilWorkerJob *job,
  char **out_error,
  bool *out_cancelled
) {
  if (out_error) *out_error = NULL;
  if (out_cancelled) *out_cancelled = false;
  uint64_t job_started = SDL_GetTicks();
  uint64_t job_started_ns = SDL_GetTicksNS();
  uint64_t prepare_input_started_ns = job_started_ns;
  if (!job->language || !job->language[0]) {
    if (out_error) *out_error = pool_strdup("Tree-sitter native index job requires language");
    return NULL;
  }
  const AnvilTSLanguage *language = anvil_ts_language_by_id(job->language);
  if (!language || !anvil_ts_language_is_compatible(language)) {
    if (out_error) {
      char buffer[256];
      snprintf(buffer, sizeof(buffer), "unknown or incompatible Tree-sitter language '%s'", job->language);
      *out_error = pool_strdup(buffer);
    }
    return NULL;
  }

  char *error = NULL;
  size_t owned_text_len = 0;
  char *owned_text;
  if (job->text) {
    owned_text = job->text;
    owned_text_len = job->text_len;
    job->text = NULL;
    job->text_len = 0;
  } else {
    worker_diag_phase(context, "read-file", job->path);
    owned_text = read_file_text(job->path, &owned_text_len, job->max_file_bytes, &error);
  }
  if (!owned_text) {
    if (out_error) *out_error = error ? error : pool_strdup("failed to read Tree-sitter input");
    else SDL_free(error);
    return NULL;
  }

  uint32_t normalized_text_len = 0;
  worker_diag_phase(context, "normalize-text", job->path);
  if (!normalize_text_in_place(owned_text, owned_text_len, &normalized_text_len, &error)) {
    free(owned_text);
    if (out_error) *out_error = error ? error : pool_strdup("failed to normalize Tree-sitter input");
    else SDL_free(error);
    return NULL;
  }

  worker_diag_phase(context, "input-snapshot", NULL);
  AnvilTSSnapshot *snapshot = anvil_ts_snapshot_new_take_text(owned_text, normalized_text_len, &error);
  if (!snapshot) {
    if (out_error) *out_error = error ? pool_strdup(error) : pool_strdup("failed to create Tree-sitter snapshot");
    free(error);
    return NULL;
  }

  uint64_t prepare_input_ns = SDL_GetTicksNS() - prepare_input_started_ns;
  uint64_t parser_setup_started_ns = SDL_GetTicksNS();
  worker_diag_phase(context, "parser-setup", NULL);
  AnvilWorkerCancelToken *cancel_token = job->cancel_token ? anvil_worker_cancel_token_open(job->cancel_token) : NULL;
  bool parser_reused = context->parser != NULL;
  if (!context->parser) context->parser = ts_parser_new();
  TSParser *parser = context->parser;
  if (!parser || !ts_parser_set_language(parser, anvil_ts_language_ptr(language))) {
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (out_error) *out_error = pool_strdup("failed to initialize Tree-sitter parser");
    return NULL;
  }

  ts_parser_reset(parser);
  if (!context->query_cursor) context->query_cursor = ts_query_cursor_new();
  if (!context->query_cursor) {
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (out_error) *out_error = pool_strdup("failed to initialize Tree-sitter query cursor");
    return NULL;
  }
  uint64_t parser_setup_ns = SDL_GetTicksNS() - parser_setup_started_ns;
  AnvilWorkerTSParseRun run;
  memset(&run, 0, sizeof(run));
  run.started_ticks = SDL_GetTicks();
  run.timeout_ms = job->parse_timeout_ms ? job->parse_timeout_ms : 750;
  run.job = job;
  run.cancel_token = cancel_token;
  TSParseOptions parse_options;
  parse_options.payload = &run;
  parse_options.progress_callback = treesitter_parse_progress;
  TSInput input = anvil_ts_snapshot_input(snapshot);
  uint64_t parse_started_ns = SDL_GetTicksNS();
  worker_diag_phase(context, "parse", NULL);
  TSTree *tree = ts_parser_parse_with_options(parser, NULL, input, parse_options);
  uint64_t parse_ns = SDL_GetTicksNS() - parse_started_ns;
  uint64_t parse_ms = SDL_GetTicks() - run.started_ticks;
  if (!tree) {
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (run.cancelled || job_cancelled(job)) {
      if (out_cancelled) *out_cancelled = true;
    } else if (out_error) {
      *out_error = pool_strdup(run.timed_out ? "Tree-sitter parse timed out" : "Tree-sitter parse failed");
    }
    return NULL;
  }

  AnvilWorkerTreeSitterIndexResult *index_result = (AnvilWorkerTreeSitterIndexResult *)SDL_calloc(1, sizeof(*index_result));
  if (!index_result) {
    ts_tree_delete(tree);
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (out_error) *out_error = pool_strdup("out of memory allocating Tree-sitter index result");
    return NULL;
  }
  SDL_SetAtomicInt(&index_result->refcount, 1);
  index_result->language = pool_strdup(language->id);
  index_result->byte_len = snapshot->byte_len;
  index_result->line_count = snapshot->line_count;
  index_result->parse_ms = parse_ms;
  index_result->prepare_input_ns = prepare_input_ns;
  index_result->parser_setup_ns = parser_setup_ns;
  index_result->parse_ns = parse_ns;
  index_result->result_capabilities = job->result_capabilities;
  index_result->parser_reused = parser_reused;
  if (!index_result->language) {
    anvil_worker_treesitter_index_result_free(index_result);
    ts_tree_delete(tree);
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (out_error) *out_error = pool_strdup("out of memory storing Tree-sitter index result");
    return NULL;
  }

  bool have_fatal_error = false;
  char *fatal_error = NULL;
  if (job->outline_query) {
    worker_diag_phase(context, "outline-query", NULL);
    run_treesitter_index_query(index_result, language, "outline", job->outline_query,
      (uint32_t)job->outline_query_len, tree, snapshot, 0, snapshot->byte_len, &run,
      context->query_cursor, job->match_limit ? job->match_limit : 50000,
      job->max_captures ? job->max_captures : 50000,
      job->query_timeout_ms ? job->query_timeout_ms : 20, &fatal_error);
    have_fatal_error = fatal_error != NULL;
  }
  if (!have_fatal_error && job->usage_query) {
    worker_diag_phase(context, "usage-query", NULL);
    run_treesitter_index_query(index_result, language, "usage", job->usage_query,
      (uint32_t)job->usage_query_len, tree, snapshot, 0, snapshot->byte_len, &run,
      context->query_cursor,
      job->usage_match_limit ? job->usage_match_limit : (job->match_limit ? job->match_limit : 50000),
      job->usage_max_captures ? job->usage_max_captures : (job->max_captures ? job->max_captures : 50000),
      job->usage_query_timeout_ms ? job->usage_query_timeout_ms : (job->query_timeout_ms ? job->query_timeout_ms : 20),
      &fatal_error);
    have_fatal_error = fatal_error != NULL;
  }
  if (!have_fatal_error && (job->result_capabilities & ANVIL_WORKER_TS_COMPACT_PROJECT_RECORDS) != 0) {
    worker_diag_phase(context, "build-project-records", NULL);
    uint64_t project_record_started_ns = SDL_GetTicksNS();
    bool project_records_built = build_project_file_records(index_result, job, snapshot, &fatal_error);
    index_result->project_record_ns = SDL_GetTicksNS() - project_record_started_ns;
    have_fatal_error = !project_records_built;
  }
  if ((job->result_capabilities & ANVIL_WORKER_TS_LINE_RANGE_LOOKUP) != 0) {
    worker_diag_phase(context, "query-line-index", NULL);
    uint64_t line_index_started_ns = SDL_GetTicksNS();
    build_query_line_index(&index_result->outline);
    index_result->outline.line_index_ns = SDL_GetTicksNS() - line_index_started_ns;
    line_index_started_ns = SDL_GetTicksNS();
    build_query_line_index(&index_result->usage);
    index_result->usage.line_index_ns = SDL_GetTicksNS() - line_index_started_ns;
  } else {
    if (index_result->outline.count > 0) index_result->line_indexes_skipped++;
    if (index_result->usage.count > 0) index_result->line_indexes_skipped++;
  }
  index_result->total_ms = SDL_GetTicks() - job_started;
  index_result->total_ns = SDL_GetTicksNS() - job_started_ns;
  worker_diag_phase(context, "free-parse-data", NULL);
  ts_tree_delete(tree);
  anvil_worker_cancel_token_release(cancel_token);
  anvil_ts_snapshot_free(snapshot);

  if (job_cancelled(job) || strcmp(anvil_worker_treesitter_index_result_status(index_result, "outline"), "cancelled") == 0 || strcmp(anvil_worker_treesitter_index_result_status(index_result, "usage"), "cancelled") == 0) {
    anvil_worker_treesitter_index_result_free(index_result);
    SDL_free(fatal_error);
    if (out_cancelled) *out_cancelled = true;
    return NULL;
  }
  if (have_fatal_error) {
    anvil_worker_treesitter_index_result_free(index_result);
    if (out_error) *out_error = fatal_error ? fatal_error : pool_strdup("Tree-sitter native indexing failed");
    else SDL_free(fatal_error);
    return NULL;
  }
  return index_result;
}

static void run_treesitter_index_text(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilWorkerPool *pool = context->pool;
  char *error = NULL;
  bool cancelled = false;
  AnvilWorkerTreeSitterIndexResult *index_result = execute_treesitter_index_text(context, job, &error, &cancelled);
  if (!index_result) {
    if (cancelled) {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      SDL_free(error);
      enqueue_simple_result(pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = error ? error : pool_strdup("Tree-sitter native indexing failed");
      else SDL_free(error);
      enqueue_result(pool, result);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_worker_treesitter_index_result_free(index_result);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    enqueue_simple_result(pool, job, "error");
    return;
  }
  result->treesitter_index_result = index_result;
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

static bool markdown_extension_capture_name(const char *name) {
  return name && (strcmp(name, "span.wiki_link") == 0 || strcmp(name, "span.embed") == 0 ||
    strcmp(name, "span.highlight") == 0 || strcmp(name, "span.comment") == 0 ||
    strcmp(name, "span.tag") == 0 || strcmp(name, "content.tag") == 0 ||
    strncmp(name, "marker.wiki_", 12) == 0 || strncmp(name, "marker.embed_", 13) == 0 ||
    strncmp(name, "marker.highlight_", 17) == 0 || strncmp(name, "marker.comment_", 15) == 0 ||
    strncmp(name, "span.footnote_", 14) == 0 || strncmp(name, "marker.footnote_", 16) == 0 ||
    strncmp(name, "content.footnote_", 17) == 0 ||
    strcmp(name, "content.target") == 0 || strcmp(name, "content.alias") == 0 ||
    strcmp(name, "content.highlight") == 0 || strcmp(name, "content.comment") == 0);
}

static bool capture_in_reused_inline_tree(
  const AnvilMarkdownTree *tree,
  uint32_t start_byte,
  uint32_t end_byte
) {
  uint32_t low = 0;
  uint32_t high = anvil_markdown_tree_inline_count(tree);
  while (low < high) {
    uint32_t mid = low + (high - low) / 2;
    TSRange range = anvil_markdown_tree_inline_source_range(tree, mid);
    if (range.start_byte <= start_byte) low = mid + 1;
    else high = mid;
  }
  if (low == 0) return false;
  uint32_t index = low - 1;
  TSRange range = anvil_markdown_tree_inline_source_range(tree, index);
  return anvil_markdown_tree_inline_was_reused(tree, index) &&
    range.start_byte <= start_byte && range.end_byte >= end_byte;
}

static bool copy_reused_inline_captures(
  AnvilWorkerTreeSitterQueryResult *query_result,
  const AnvilWorkerTreeSitterQueryResult *previous,
  const AnvilMarkdownTree *tree,
  const TSInputEdit *edit,
  uint32_t max_captures
) {
  if (!previous || !edit) return true;
  for (uint32_t i = 0; i < previous->count; i++) {
    const AnvilWorkerTreeSitterCapture *capture = &previous->captures[i];
    if (markdown_extension_capture_name(capture->name)) continue;
    uint32_t start = markdown_map_old_start_byte(capture->start_byte, edit);
    uint32_t end = markdown_map_old_end_byte(capture->end_byte, edit);
    // Deleted captures can collapse onto the start of an unchanged inline tree.
    if (end <= start) continue;
    if (!capture_in_reused_inline_tree(tree, start, end)) continue;
    if (max_captures > 0 && query_result->count >= max_captures) return true;
    AnvilTSQueryCapture mapped = {
      .name = capture->name,
      .name_len = capture->name_len,
      .start_byte = start,
      .end_byte = end,
      .start_point = markdown_map_old_point(capture->start_point, capture->start_byte, edit, false),
      .end_point = markdown_map_old_point(capture->end_point, capture->end_byte, edit, true),
      .priority = capture->priority,
      .match_id = capture->match_id,
      .pattern_index = capture->pattern_index,
      .capture_index = capture->capture_index,
      .order = query_result->count,
      .node_id = capture->node_id,
    };
    if (!collect_treesitter_index_capture(&mapped, query_result)) return false;
    query_result->captures[query_result->count - 1].reused_semantic_id = true;
  }
  return true;
}

static bool copy_reused_block_captures(
  AnvilWorkerTreeSitterQueryResult *query_result,
  const AnvilWorkerTreeSitterQueryResult *previous,
  const TSInputEdit *edit,
  uint32_t changed_start,
  uint32_t changed_end
) {
  if (!previous || !edit) return true;
  for (uint32_t i = 0; i < previous->count; i++) {
    const AnvilWorkerTreeSitterCapture *capture = &previous->captures[i];
    uint32_t start = markdown_map_old_start_byte(capture->start_byte, edit);
    uint32_t end = markdown_map_old_end_byte(capture->end_byte, edit);
    /* Use the requery's intersection rule, so each capture is kept or found again. */
    bool changed_overlap = changed_end > changed_start &&
      end > changed_start && start < changed_end;
    if (end <= start || changed_overlap) continue;
    AnvilTSQueryCapture mapped = {
      .name = capture->name,
      .name_len = capture->name_len,
      .start_byte = start,
      .end_byte = end,
      .start_point = markdown_map_old_point(capture->start_point, capture->start_byte, edit, false),
      .end_point = markdown_map_old_point(capture->end_point, capture->end_byte, edit, true),
      .priority = capture->priority,
      .match_id = capture->match_id,
      .pattern_index = capture->pattern_index,
      .capture_index = capture->capture_index,
      .order = query_result->count,
      .node_id = capture->node_id,
    };
    if (!collect_treesitter_index_capture(&mapped, query_result)) return false;
    query_result->captures[query_result->count - 1].reused_semantic_id = true;
  }
  return true;
}

static bool markdown_query_reusable(
  const AnvilWorkerTreeSitterIndexResult *previous,
  const char *field,
  const char *source
) {
  if (!previous || !source) return false;
  const char *previous_source = strcmp(field, "outline") == 0
    ? previous->outline_query_source
    : previous->usage_query_source;
  return previous_source && strcmp(previous_source, source) == 0 &&
    strcmp(anvil_worker_treesitter_index_result_status(previous, field), "ready") == 0;
}

static bool run_markdown_block_query(
  AnvilWorkerTreeSitterIndexResult *index_result,
  const AnvilWorkerTreeSitterIndexResult *previous_result,
  const AnvilTSLanguage *language,
  const char *source,
  uint32_t source_len,
  AnvilMarkdownTree *tree,
  const AnvilTSSnapshot *snapshot,
  const TSInputEdit *edit,
  AnvilWorkerTSParseRun *run,
  TSQueryCursor *cursor,
  uint32_t match_limit,
  uint32_t max_captures,
  uint32_t timeout_ms,
  char **fatal_error
) {
  uint32_t changed_count = edit ? anvil_markdown_tree_changed_range_count(tree) : 0;
  if (!previous_result || !edit) {
    return run_treesitter_index_query(
      index_result, language, "outline", source, source_len,
      anvil_markdown_tree_block_tree(tree), snapshot, 0, snapshot->byte_len, run, cursor,
      match_limit, max_captures, timeout_ms, fatal_error
    );
  }

  /* The requery window covers the edited bytes and every changed range.
   * Changed ranges report structure only, so they omit a token that absorbs
   * inserted text and a container that keeps its type but gains or loses
   * extent at a range edge, such as a list extended at the start or split
   * off at the end. Touching the window therefore counts as changed. */
  uint32_t changed_start = edit->start_byte;
  uint32_t changed_end = edit->new_end_byte;
  for (uint32_t i = 0; i < changed_count; i++) {
    TSRange range = anvil_markdown_tree_changed_range(tree, i);
    if (range.start_byte < changed_start) changed_start = range.start_byte;
    if (range.end_byte > changed_end) changed_end = range.end_byte;
  }
  if (changed_end > snapshot->byte_len) changed_end = snapshot->byte_len;
  if (changed_start > changed_end) changed_start = changed_end;
  if (changed_start > 0) changed_start--;
  if (changed_end < snapshot->byte_len) changed_end++;

  AnvilWorkerTreeSitterQueryResult *query_result = &index_result->outline;
  uint32_t count_before_reuse = query_result->count;
  if (!copy_reused_block_captures(
      query_result, &previous_result->outline, edit,
      changed_start, changed_end)) {
    pool_set_error(fatal_error, "out of memory reusing Markdown block captures");
    return false;
  }
  index_result->reused_block_capture_count += query_result->count - count_before_reuse;
  return run_treesitter_index_query(
    index_result, language, "outline", source, source_len,
    anvil_markdown_tree_block_tree(tree), snapshot, changed_start, changed_end, run,
    cursor, match_limit, max_captures, timeout_ms, fatal_error
  );
}

static bool run_markdown_inline_query(
  AnvilWorkerTreeSitterIndexResult *index_result,
  const AnvilWorkerTreeSitterIndexResult *previous_result,
  const char *source,
  uint32_t source_len,
  AnvilMarkdownTree *tree,
  const TSInputEdit *edit,
  AnvilWorkerTSParseRun *run,
  TSQueryCursor *cursor,
  uint32_t match_limit,
  uint32_t max_captures,
  uint32_t timeout_ms
) {
  AnvilWorkerTreeSitterQueryResult *query_result = &index_result->usage;
  if (!source || !source[0]) return true;
  const AnvilTSLanguage *language = anvil_ts_language_by_id("markdown_inline");
  char *compile_error = NULL;
  uint64_t compile_started_ns = SDL_GetTicksNS();
  const TSQuery *query = cached_treesitter_query(
    language, "inline", source, source_len, query_result, &compile_error
  );
  query_result->query_compile_ns = SDL_GetTicksNS() - compile_started_ns;
  if (!query) {
    query_result->status = pool_strdup("failed");
    query_result->error = compile_error;
    return true;
  }

  uint64_t started = SDL_GetTicks();
  bool ok = copy_reused_inline_captures(
    query_result,
    previous_result ? &previous_result->usage : NULL,
    tree,
    edit,
    max_captures
  );
  bool exceeded_any = false;
  if (!ok) query_result->error = pool_strdup("out of memory reusing Markdown inline captures");
  uint32_t inline_count = anvil_markdown_tree_inline_count(tree);
  for (uint32_t i = 0; ok && i < inline_count; i++) {
    if (anvil_markdown_tree_inline_was_reused(tree, i)) continue;
    if (treesitter_cancel_callback(run)) {
      ok = false;
      query_result->error = pool_strdup("Tree-sitter query cancelled");
      break;
    }
    uint64_t elapsed = SDL_GetTicks() - started;
    if (timeout_ms > 0 && elapsed >= timeout_ms) {
      ok = false;
      query_result->error = pool_strdup("Tree-sitter query timed out");
      break;
    }
    if (query_result->count >= max_captures) {
      exceeded_any = true;
      break;
    }

    TSRange range = anvil_markdown_tree_inline_source_range(tree, i);
    bool exceeded = false;
    char *query_error = NULL;
    uint32_t remaining_timeout = timeout_ms > 0 ? timeout_ms - (uint32_t) elapsed : 0;
    TSTree *owned_inline_tree = NULL;
    const TSTree *inline_tree = anvil_markdown_tree_borrow_inline_tree(tree, i, &owned_inline_tree);
    ok = anvil_ts_query_captures_in_tree_with_cursor(
      inline_tree,
      anvil_markdown_tree_snapshot(tree),
      query,
      cursor,
      range.start_byte,
      range.end_byte,
      match_limit,
      max_captures - query_result->count,
      remaining_timeout,
      collect_treesitter_index_capture,
      query_result,
      treesitter_cancel_callback,
      run,
      &exceeded,
      &query_error
    );
    if (owned_inline_tree) ts_tree_delete(owned_inline_tree);
    exceeded_any = exceeded_any || exceeded;
    if (!ok) {
      query_result->error = query_error ? pool_strdup(query_error) : pool_strdup("Markdown inline query failed");
      free(query_error);
      break;
    }
  }
  query_result->query_ms = SDL_GetTicks() - started;
  query_result->exceeded_match_limit = exceeded_any;
  query_result->status = pool_strdup(ok ? (exceeded_any ? "limit" : "ready")
    : treesitter_query_status_from_error(query_result->error, exceeded_any));
  return true;
}

typedef enum MarkdownParseOutcome {
  MARKDOWN_PARSE_OK,
  MARKDOWN_PARSE_CANCELLED,
  MARKDOWN_PARSE_FAILED,
} MarkdownParseOutcome;

/* Parses one Markdown source and runs its block and inline queries. The
 * worker job and the bounded input-thread parse share this path. A nonzero
 * deadline cancels the whole run once it passes. Returned errors use the
 * pool allocator. */
static AnvilWorkerTreeSitterIndexResult *execute_markdown_parse(
  AnvilWorkerJob *job,
  TSQueryCursor **query_cursor,
  AnvilMarkdownParserCache *parser_cache,
  uint64_t deadline_ns,
  MarkdownParseOutcome *outcome,
  char **out_error
) {
  uint64_t job_started = SDL_GetTicks();
  char *error = NULL;
  *outcome = MARKDOWN_PARSE_FAILED;
  *out_error = NULL;
  size_t owned_text_len = 0;
  char *owned_text;
  if (job->text) {
    owned_text = job->text;
    owned_text_len = job->text_len;
    job->text = NULL;
    job->text_len = 0;
  } else {
    owned_text = read_file_text(job->path, &owned_text_len, job->max_file_bytes, &error);
  }
  if (!owned_text) {
    *out_error = error ? error : pool_strdup("failed to read Markdown input");
    return NULL;
  }
  uint32_t normalized_text_len = 0;
  if (!validate_text_buffer(owned_text, owned_text_len, &normalized_text_len, &error)) {
    free(owned_text);
    *out_error = error ? error : pool_strdup("failed to validate Markdown input");
    return NULL;
  }
  AnvilTSSnapshot *snapshot = anvil_ts_snapshot_new_take_text(owned_text, normalized_text_len, &error);
  if (!snapshot) {
    *out_error = error ? pool_strdup(error) : pool_strdup("failed to create Markdown snapshot");
    free(error);
    return NULL;
  }

  if ((job->outline_query || job->usage_query) && !*query_cursor) {
    *query_cursor = ts_query_cursor_new();
    if (!*query_cursor) {
      anvil_ts_snapshot_free(snapshot);
      *out_error = pool_strdup("failed to initialize Markdown query cursor");
      return NULL;
    }
  }
  AnvilWorkerCancelToken *cancel_token = job->cancel_token ? anvil_worker_cancel_token_open(job->cancel_token) : NULL;
  AnvilWorkerTSParseRun run;
  memset(&run, 0, sizeof(run));
  run.started_ticks = SDL_GetTicks();
  run.timeout_ms = job->parse_timeout_ms ? job->parse_timeout_ms : 750;
  run.deadline_ns = deadline_ns;
  run.job = job;
  run.cancel_token = cancel_token;
  AnvilMarkdownTree *tree = anvil_markdown_tree_parse_incremental_cached(
    snapshot,
    job->previous_result ? job->previous_result->markdown_tree : NULL,
    parser_cache,
    run.timeout_ms,
    treesitter_cancel_callback,
    &run,
    &error
  );
  uint64_t parse_ms = SDL_GetTicks() - run.started_ticks;
  if (!tree) {
    bool cancelled = worker_job_or_token_cancelled(job, cancel_token)
      || treesitter_run_deadline_passed(&run)
      || (error && strstr(error, "cancelled"));
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    if (cancelled) {
      *outcome = MARKDOWN_PARSE_CANCELLED;
    } else {
      *out_error = error ? pool_strdup(error) : pool_strdup("Markdown parse failed");
    }
    free(error);
    return NULL;
  }

  AnvilWorkerTreeSitterIndexResult *index_result = (AnvilWorkerTreeSitterIndexResult *) SDL_calloc(1, sizeof(*index_result));
  if (!index_result) {
    anvil_markdown_tree_free(tree);
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    *out_error = pool_strdup("out of memory allocating Markdown result");
    return NULL;
  }
  SDL_SetAtomicInt(&index_result->refcount, 1);
  index_result->language = pool_strdup("markdown");
  index_result->outline_query_source = pool_strdup(job->outline_query);
  index_result->usage_query_source = pool_strdup(job->usage_query);
  index_result->byte_len = snapshot->byte_len;
  index_result->line_count = snapshot->line_count;
  index_result->result_capabilities = job->result_capabilities;
  index_result->parse_ms = parse_ms;
  index_result->block_parse_ms = anvil_markdown_tree_block_parse_ms(tree);
  index_result->inline_parse_ms = anvil_markdown_tree_inline_parse_ms(tree);
  index_result->incremental = anvil_markdown_tree_was_incremental(tree);
  index_result->reused_inline_count = anvil_markdown_tree_reused_inline_count(tree);
  if (!index_result->language || (job->outline_query && !index_result->outline_query_source) ||
      (job->usage_query && !index_result->usage_query_source)) {
    anvil_worker_treesitter_index_result_free(index_result);
    anvil_markdown_tree_free(tree);
    anvil_worker_cancel_token_release(cancel_token);
    anvil_ts_snapshot_free(snapshot);
    *out_error = pool_strdup("out of memory storing Markdown result");
    return NULL;
  }
  const AnvilTSLanguage *block_language = anvil_ts_language_by_id("markdown");
  bool same_outline_query = job->previous_result && job->outline_query &&
    job->previous_result->outline_query_source &&
    strcmp(job->previous_result->outline_query_source, job->outline_query) == 0;
  index_result->outline_query_reusable = same_outline_query
    ? job->previous_result->outline_query_reusable
    : query_is_capture_local_structural(block_language, job->outline_query, (uint32_t)job->outline_query_len);
  char *fatal_error = NULL;
  TSInputEdit identity_edit = {0};
  bool have_identity_edit = anvil_markdown_tree_input_edit(tree, &identity_edit);
  const AnvilWorkerTreeSitterIndexResult *block_previous =
    index_result->outline_query_reusable &&
    markdown_query_reusable(job->previous_result, "outline", job->outline_query)
      ? job->previous_result : NULL;
  const AnvilWorkerTreeSitterIndexResult *inline_previous =
    markdown_query_reusable(job->previous_result, "usage", job->usage_query)
      ? job->previous_result : NULL;
  if (job->outline_query) {
    run_markdown_block_query(
      index_result,
      block_previous,
      block_language,
      job->outline_query,
      (uint32_t)job->outline_query_len,
      tree,
      snapshot,
      have_identity_edit ? &identity_edit : NULL,
      &run,
      *query_cursor,
      job->match_limit ? job->match_limit : 50000,
      job->max_captures ? job->max_captures : 50000,
      job->query_timeout_ms ? job->query_timeout_ms : 20,
      &fatal_error
    );
  }
  if (!fatal_error && job->usage_query) {
    run_markdown_inline_query(
      index_result,
      inline_previous,
      job->usage_query,
      (uint32_t)job->usage_query_len,
      tree,
      have_identity_edit ? &identity_edit : NULL,
      &run,
      *query_cursor,
      job->usage_match_limit ? job->usage_match_limit : (job->match_limit ? job->match_limit : 50000),
      job->usage_max_captures ? job->usage_max_captures : (job->max_captures ? job->max_captures : 50000),
      job->usage_query_timeout_ms ? job->usage_query_timeout_ms : (job->query_timeout_ms ? job->query_timeout_ms : 20)
    );
  }

  uint32_t exclusion_count = 0;
  AnvilMarkdownExclusion *exclusions = markdown_exclusions_build(index_result, &exclusion_count);
  index_result->markdown_footnote_definitions.count = 0;
  index_result->markdown_footnotes.count = 0;
  MarkdownExtensionCollector extension_collector = {
    .query = &index_result->usage,
    .index_result = index_result,
    .snapshot = snapshot,
    .max_captures = job->usage_max_captures
      ? job->usage_max_captures
      : (job->max_captures ? job->max_captures : 50000),
  };
  bool extensions_ok = false;
  AnvilWorkerTSParseRun extension_run = run;
  extension_run.started_ticks = SDL_GetTicks();
  extension_run.timeout_ms = job->usage_query_timeout_ms
    ? job->usage_query_timeout_ms
    : (job->query_timeout_ms ? job->query_timeout_ms : 20);
  extension_run.timed_out = false;
  extension_run.cancelled = false;
  bool scan_extensions = job->usage_query &&
    strcmp(anvil_worker_treesitter_index_result_status(index_result, "usage"), "ready") == 0;
  if (exclusion_count == UINT32_MAX) {
    fatal_error = pool_strdup("out of memory storing Markdown extension exclusions");
  } else if (scan_extensions) {
    extensions_ok = anvil_markdown_extensions_scan(
      snapshot,
      exclusions,
      exclusion_count,
      collect_markdown_extension_capture,
      &extension_collector,
      treesitter_deadline_callback,
      &extension_run
    );
  } else {
    extensions_ok = true;
  }
  SDL_free(exclusions);
  if (extension_collector.limit_reached) {
    SDL_free(index_result->usage.status);
    index_result->usage.status = pool_strdup("limit");
    index_result->usage.exceeded_match_limit = true;
  } else if (extension_collector.out_of_memory) {
    fatal_error = pool_strdup("out of memory storing Markdown extension captures");
  } else if (!extensions_ok && extension_run.timed_out) {
    SDL_free(index_result->usage.status);
    SDL_free(index_result->usage.error);
    index_result->usage.status = pool_strdup("timeout");
    index_result->usage.error = pool_strdup("Markdown extension scan timed out");
  } else if (!extensions_ok && (extension_run.cancelled ||
      worker_job_or_token_cancelled(job, cancel_token))) {
    SDL_free(index_result->usage.status);
    index_result->usage.status = pool_strdup("cancelled");
  } else if (!extensions_ok && !fatal_error) {
    fatal_error = pool_strdup("Markdown extension scan failed");
  }

  normalize_capture_order(
    &index_result->outline, index_result->reused_block_capture_count
  );
  normalize_capture_order(&index_result->usage, 0);
  if (!enforce_query_capture_limit(
      &index_result->outline, job->max_captures ? job->max_captures : 50000
    )) {
    pool_set_error(&fatal_error, "out of memory storing Markdown block limit status");
  }
  reconcile_markdown_query_identities(
    &index_result->outline,
    have_identity_edit && block_previous ? &block_previous->outline : NULL,
    have_identity_edit ? &identity_edit : NULL
  );
  reconcile_markdown_query_identities(
    &index_result->usage,
    have_identity_edit && inline_previous ? &inline_previous->usage : NULL,
    have_identity_edit ? &identity_edit : NULL
  );
  if ((job->result_capabilities & ANVIL_WORKER_TS_LINE_RANGE_LOOKUP) != 0) {
    build_query_line_index(&index_result->outline);
    build_query_line_index(&index_result->usage);
  } else {
    if (index_result->outline.count > 0) index_result->line_indexes_skipped++;
    if (index_result->usage.count > 0) index_result->line_indexes_skipped++;
  }
  build_markdown_line_masks(index_result);
  index_result->total_ms = SDL_GetTicks() - job_started;

  bool token_cancelled = anvil_worker_cancel_token_cancelled(cancel_token);
  anvil_worker_cancel_token_release(cancel_token);
  anvil_ts_snapshot_free(snapshot);
  bool cancelled = job_cancelled(job) || token_cancelled ||
    strcmp(anvil_worker_treesitter_index_result_status(index_result, "outline"), "cancelled") == 0 ||
    strcmp(anvil_worker_treesitter_index_result_status(index_result, "usage"), "cancelled") == 0;
  if (cancelled) {
    anvil_markdown_tree_free(tree);
    anvil_worker_treesitter_index_result_free(index_result);
    SDL_free(fatal_error);
    *outcome = MARKDOWN_PARSE_CANCELLED;
    return NULL;
  }
  if (fatal_error) {
    anvil_markdown_tree_free(tree);
    anvil_worker_treesitter_index_result_free(index_result);
    *out_error = fatal_error;
    return NULL;
  }

  index_result->markdown_tree = tree;
  *outcome = MARKDOWN_PARSE_OK;
  return index_result;
}

static void run_markdown_parse(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilWorkerPool *pool = context->pool;
  MarkdownParseOutcome outcome = MARKDOWN_PARSE_FAILED;
  char *error = NULL;
  AnvilWorkerTreeSitterIndexResult *index_result =
    execute_markdown_parse(job, &context->query_cursor, &context->markdown_parsers, 0, &outcome, &error);
  if (outcome == MARKDOWN_PARSE_CANCELLED) {
    SDL_free(error);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }
  if (!index_result) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = error ? error : pool_strdup("Markdown parse failed");
    else SDL_free(error);
    enqueue_result(pool, result);
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_worker_treesitter_index_result_free(index_result);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    enqueue_simple_result(pool, job, "error");
    return;
  }
  result->treesitter_index_result = index_result;
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

static SDL_InitState markdown_now_init;
static SDL_Mutex *markdown_now_mutex;
static TSQueryCursor *markdown_now_query_cursor;
static AnvilMarkdownParserCache markdown_now_parsers;

static SDL_Mutex *get_markdown_now_mutex(void) {
  if (SDL_ShouldInit(&markdown_now_init)) {
    markdown_now_mutex = SDL_CreateMutex();
    SDL_SetInitialized(&markdown_now_init, markdown_now_mutex != NULL);
  }
  return markdown_now_mutex;
}

AnvilWorkerTreeSitterIndexResult *anvil_worker_markdown_parse_now(
  const AnvilWorkerJobSpec *spec,
  uint32_t budget_ms,
  bool *over_budget,
  char **error
) {
  if (over_budget) *over_budget = false;
  if (error) *error = NULL;
  if (!spec || !spec->text || spec->text_len > UINT32_MAX ||
      spec->outline_query_len > UINT32_MAX || spec->usage_query_len > UINT32_MAX) {
    pool_set_error(error, "invalid Markdown parse input");
    return NULL;
  }
  uint64_t deadline_ns = SDL_GetTicksNS() + (uint64_t)budget_ms * SDL_NS_PER_MS;
  AnvilWorkerJob job;
  memset(&job, 0, sizeof(job));
  job.text_len = spec->text_len;
  job.text = pool_textdup(spec->text, spec->text_len);
  job.outline_query_len = spec->outline_query ? spec->outline_query_len : 0;
  job.usage_query_len = spec->usage_query ? spec->usage_query_len : 0;
  job.outline_query = spec->outline_query ? pool_memdup0(spec->outline_query, job.outline_query_len) : NULL;
  job.usage_query = spec->usage_query ? pool_memdup0(spec->usage_query, job.usage_query_len) : NULL;
  job.parse_timeout_ms = spec->parse_timeout_ms;
  job.query_timeout_ms = spec->query_timeout_ms;
  job.match_limit = spec->match_limit;
  job.max_captures = spec->max_captures;
  job.usage_query_timeout_ms = spec->usage_query_timeout_ms;
  job.usage_match_limit = spec->usage_match_limit;
  job.usage_max_captures = spec->usage_max_captures;
  job.result_capabilities = spec->result_capabilities_set
    ? spec->result_capabilities
    : (ANVIL_WORKER_TS_CAPTURE_PAGING | ANVIL_WORKER_TS_LINE_RANGE_LOOKUP);
  job.previous_result = spec->previous_result;
  MarkdownParseOutcome outcome = MARKDOWN_PARSE_FAILED;
  char *parse_error = NULL;
  AnvilWorkerTreeSitterIndexResult *result = NULL;
  if (!job.text || (spec->outline_query && !job.outline_query) ||
      (spec->usage_query && !job.usage_query)) {
    parse_error = pool_strdup("out of memory copying Markdown parse input");
  } else {
    SDL_Mutex *mutex = get_markdown_now_mutex();
    if (mutex) {
      SDL_LockMutex(mutex);
      result = execute_markdown_parse(
        &job, &markdown_now_query_cursor, &markdown_now_parsers, deadline_ns, &outcome, &parse_error
      );
      SDL_UnlockMutex(mutex);
    } else {
      TSQueryCursor *local_cursor = NULL;
      result = execute_markdown_parse(&job, &local_cursor, NULL, deadline_ns, &outcome, &parse_error);
      if (local_cursor) ts_query_cursor_delete(local_cursor);
    }
  }
  free(job.text);
  SDL_free(job.outline_query);
  SDL_free(job.usage_query);
  if (!result && outcome == MARKDOWN_PARSE_CANCELLED && over_budget) *over_budget = true;
  if (!result && error) {
    *error = parse_error ? parse_error : pool_strdup("Markdown parse exceeded its budget");
  } else {
    SDL_free(parse_error);
  }
  return result;
}

static AnvilWorkerTreeSitterIndexResult *execute_project_batch_file(
  AnvilWorkerContext *context,
  AnvilWorkerJob *job,
  const AnvilWorkerProjectBatchFileSpec *file,
  char **error,
  bool *cancelled
) {
  AnvilWorkerJob local = *job;
  local.cancel_parent = job;
  local.path = (char *)file->path;
  local.relpath = (char *)(file->relpath ? file->relpath : file->path);
  local.language = (char *)file->language;
  local.outline_query = (char *)file->outline_query;
  local.outline_query_len = file->outline_query_len;
  local.usage_query = (char *)file->usage_query;
  local.usage_query_len = file->usage_query_len;
  local.parse_timeout_ms = file->parse_timeout_ms;
  local.query_timeout_ms = file->query_timeout_ms;
  local.match_limit = file->match_limit;
  local.max_captures = file->max_captures;
  local.usage_query_timeout_ms = file->usage_query_timeout_ms;
  local.usage_match_limit = file->usage_match_limit;
  local.usage_max_captures = file->usage_max_captures;
  local.max_file_bytes = file->max_file_bytes;
  local.result_capabilities = ANVIL_WORKER_TS_COMPACT_PROJECT_RECORDS;
  return execute_treesitter_index_text(context, &local, error, cancelled);
}


typedef struct ProjectRunFile {
  char *path;
  char *relpath;
  char *fingerprint;
  uint64_t size;
  uint32_t language_index;
  uint32_t secondary_language_index;
} ProjectRunFile;

typedef struct ProjectRunPatternSet {
  pcre2_code **codes;
  uint32_t count;
} ProjectRunPatternSet;

typedef struct ProjectRunWalk {
  AnvilWorkerJob *job;
  ProjectRunPatternSet *languages;
  ProjectRunFile *files;
  uint32_t file_count;
  uint32_t file_capacity;
  uint32_t metadata_skipped;
  uint64_t path_bytes;
  char *error;
  char *first_skipped_path;
  char *first_skipped_reason;
} ProjectRunWalk;

static char *lua_pattern_to_regex(const char *pattern) {
  size_t length = strlen(pattern ? pattern : "");
  if (length > (SIZE_MAX - 8) / 4) return NULL;
  char *regex = (char *)SDL_malloc(length * 4 + 8);
  if (!regex) return NULL;
  size_t out = 0;
  for (size_t i = 0; i < length; i++) {
    char c = pattern[i];
    if (c == '%' && i + 1 < length) {
      char next = pattern[++i];
      const char *mapped = NULL;
      switch (next) {
        case 'a': mapped = "[A-Za-z]"; break;
        case 'd': mapped = "[0-9]"; break;
        case 'l': mapped = "[a-z]"; break;
        case 'u': mapped = "[A-Z]"; break;
        case 'w': mapped = "[A-Za-z0-9_]"; break;
        case 's': mapped = "\\s"; break;
        case 'x': mapped = "[A-Fa-f0-9]"; break;
        default: break;
      }
      if (mapped) {
        size_t mapped_len = strlen(mapped);
        memcpy(regex + out, mapped, mapped_len);
        out += mapped_len;
      } else {
        regex[out++] = '\\';
        regex[out++] = next;
      }
    } else if (c == '-') {
      regex[out++] = '*';
      regex[out++] = '?';
    } else {
      regex[out++] = c;
    }
  }
  regex[out] = '\0';
  return regex;
}

static void project_run_pattern_set_free(ProjectRunPatternSet *set) {
  if (!set) return;
  for (uint32_t i = 0; i < set->count; i++) pcre2_code_free(set->codes[i]);
  SDL_free(set->codes);
  memset(set, 0, sizeof(*set));
}

static bool project_run_pattern_set_compile(
  ProjectRunPatternSet *set,
  const char *const *patterns,
  uint32_t count,
  char **error
) {
  set->count = count;
  set->codes = count ? (pcre2_code **)SDL_calloc(count, sizeof(*set->codes)) : NULL;
  if (count && !set->codes) { if (error) *error = pool_strdup("out of memory compiling Project patterns"); return false; }
  for (uint32_t i = 0; i < count; i++) {
    char *regex = lua_pattern_to_regex(patterns[i]);
    if (!regex) { if (error) *error = pool_strdup("out of memory translating Project pattern"); return false; }
    int error_code = 0;
    PCRE2_SIZE error_offset = 0;
    set->codes[i] = pcre2_compile((PCRE2_SPTR)regex, PCRE2_ZERO_TERMINATED, PCRE2_UTF, &error_code, &error_offset, NULL);
    SDL_free(regex);
    if (!set->codes[i]) { if (error) *error = pool_strdup("invalid Project Lua pattern for native run"); return false; }
  }
  return true;
}

static int project_run_pattern_match(const ProjectRunPatternSet *set, const char *text) {
  int best = -1;
  size_t length = strlen(text ? text : "");
  for (uint32_t i = 0; i < set->count; i++) {
    pcre2_match_data *data = pcre2_match_data_create_from_pattern(set->codes[i], NULL);
    if (!data) continue;
    int rc = pcre2_match(set->codes[i], (PCRE2_SPTR)(text ? text : ""), length, 0, 0, data, NULL);
    if (rc >= 0) {
      PCRE2_SIZE *ovector = pcre2_get_ovector_pointer(data);
      PCRE2_SIZE match_length = ovector[1] - ovector[0];
      if (match_length > INT_MAX) match_length = INT_MAX;
      if ((int)match_length > best) best = (int)match_length;
    }
    pcre2_match_data_free(data);
  }
  return best;
}

static bool project_run_path_belongs(const char *path, const char *root) {
  size_t root_len = strlen(root ? root : "");
  if (!path || !root_len) return false;
#ifdef _WIN32
  if (SDL_strncasecmp(path, root, root_len) != 0) return false;
#else
  if (strncmp(path, root, root_len) != 0) return false;
#endif
  char boundary = path[root_len];
  return boundary == '\0' || boundary == '/' || boundary == '\\' || root[root_len - 1] == '/' || root[root_len - 1] == '\\';
}

static bool project_run_path_has_parent_component(const char *path) {
  if (!path) return false;
  while (*path) {
    while (*path == '/' || *path == '\\') path++;
    const char *segment = path;
    while (*path && *path != '/' && *path != '\\') path++;
    if (path - segment == 2 && segment[0] == '.' && segment[1] == '.') return true;
  }
  return false;
}

static void project_run_record_metadata_skip(ProjectRunWalk *walk, const char *path, const char *reason) {
  if (walk->metadata_skipped < UINT32_MAX) walk->metadata_skipped++;
  if (!walk->first_skipped_path) {
    walk->first_skipped_path = pool_strdup(path ? path : "");
    walk->first_skipped_reason = pool_strdup(reason && reason[0] ? reason : "native Project path metadata failed");
  }
}

static uint64_t project_run_language_fingerprint(const AnvilWorkerProjectRunLanguageSpec *language) {
  uint64_t hash = UINT64_C(1469598103934665603);
#define HASH_BYTES(value, length) do { \
    const unsigned char *bytes_ = (const unsigned char *)(value); \
    for (size_t byte_ = 0; byte_ < (length); byte_++) { hash ^= bytes_[byte_]; hash *= UINT64_C(1099511628211); } \
  } while (0)
  if (language->grammar) HASH_BYTES(language->grammar, strlen(language->grammar));
  hash ^= 0xff; hash *= UINT64_C(1099511628211);
  if (language->outline_query) HASH_BYTES(language->outline_query, language->outline_query_len);
  hash ^= 0xfe; hash *= UINT64_C(1099511628211);
  if (language->usage_query) HASH_BYTES(language->usage_query, language->usage_query_len);
  hash ^= 0xfd; hash *= UINT64_C(1099511628211);
  const uint32_t limits[] = {
    language->parse_timeout_ms, language->query_timeout_ms,
    language->match_limit, language->max_captures,
    language->usage_query_timeout_ms, language->usage_match_limit,
    language->usage_max_captures,
  };
  HASH_BYTES(limits, sizeof(limits));
#undef HASH_BYTES
  return hash;
}

static bool project_run_add_file(ProjectRunWalk *walk, const char *path, const SDL_PathInfo *info) {
  int best_length = -1;
  uint32_t language_index = UINT32_MAX;
  for (uint32_t i = walk->job->project_language_count; i > 0; i--) {
    int match_length = project_run_pattern_match(&walk->languages[i - 1], path);
    if (match_length > best_length) { best_length = match_length; language_index = i - 1; }
  }
  if (language_index == UINT32_MAX || best_length < 0) return true;
  size_t path_len = strlen(path);
  uint32_t secondary_index = UINT32_MAX;
  if (walk->job->project_mixed_headers && path_len >= 2 && SDL_strcasecmp(path + path_len - 2, ".h") == 0) {
    for (uint32_t i = 0; i < walk->job->project_language_count; i++) {
      const char *id = walk->job->project_languages[i].id;
      if (id && strcmp(id, "cpp") == 0) language_index = i;
      if (id && strcmp(id, "c") == 0) secondary_index = i;
    }
  }
  if (walk->file_count >= 1000000 || path_len > UINT64_MAX - walk->path_bytes ||
      walk->path_bytes + path_len > UINT64_C(536870912)) {
    if (!walk->error) walk->error = pool_strdup("native Project enumeration exceeds its bounded file metadata limit");
    return false;
  }
  if (walk->file_count == walk->file_capacity) {
    uint32_t next = walk->file_capacity ? walk->file_capacity * 2 : 256;
    if (next < walk->file_capacity || (size_t)next > SIZE_MAX / sizeof(*walk->files)) {
      if (!walk->error) walk->error = pool_strdup("native Project enumeration file table overflow");
      return false;
    }
    ProjectRunFile *grown = (ProjectRunFile *)SDL_realloc(walk->files, (size_t)next * sizeof(*walk->files));
    if (!grown) {
      if (!walk->error) walk->error = pool_strdup("out of memory growing native Project enumeration");
      return false;
    }
    walk->files = grown;
    walk->file_capacity = next;
  }
  ProjectRunFile *file = &walk->files[walk->file_count];
  memset(file, 0, sizeof(*file));
  file->path = pool_strdup(path);
  size_t root_len = strlen(walk->job->project_root);
  const char *relative = path + root_len;
  while (*relative == '/' || *relative == '\\') relative++;
  file->relpath = pool_strdup(relative);
  char fingerprint[128];
  uint64_t language_fingerprint = project_run_language_fingerprint(&walk->job->project_languages[language_index]);
  uint64_t secondary_fingerprint = secondary_index == UINT32_MAX ? 0
    : project_run_language_fingerprint(&walk->job->project_languages[secondary_index]);
  SDL_snprintf(fingerprint, sizeof(fingerprint), "%llu:%lld:%u:%llu:%llu",
    (unsigned long long)info->size, (long long)info->modify_time, language_index,
    (unsigned long long)language_fingerprint, (unsigned long long)secondary_fingerprint);
  file->fingerprint = pool_strdup(fingerprint);
  file->size = info->size;
  file->language_index = language_index;
  file->secondary_language_index = secondary_index;
  if (!file->path || !file->relpath || !file->fingerprint) {
    SDL_free(file->path);
    SDL_free(file->relpath);
    SDL_free(file->fingerprint);
    memset(file, 0, sizeof(*file));
    if (!walk->error) walk->error = pool_strdup("out of memory copying native Project file metadata");
    return false;
  }
  walk->path_bytes += path_len;
  walk->file_count++;
  return true;
}

static SDL_EnumerationResult SDLCALL project_run_walk_callback(void *userdata, const char *dirname, const char *fname) {
  ProjectRunWalk *walk = (ProjectRunWalk *)userdata;
  if (job_cancelled(walk->job)) return SDL_ENUM_SUCCESS;
  size_t dir_len = strlen(dirname), name_len = strlen(fname);
  if (dir_len > SIZE_MAX - name_len - 1) {
    if (!walk->error) walk->error = pool_strdup("native Project enumeration path overflow");
    return SDL_ENUM_FAILURE;
  }
  char *path = (char *)SDL_malloc(dir_len + name_len + 1);
  if (!path) {
    if (!walk->error) walk->error = pool_strdup("out of memory joining native Project path");
    return SDL_ENUM_FAILURE;
  }
  memcpy(path, dirname, dir_len);
  memcpy(path + dir_len, fname, name_len + 1);
  SDL_PathInfo info;
  if (!SDL_GetPathInfo(path, &info)) {
    project_run_record_metadata_skip(walk, path, SDL_GetError());
    SDL_free(path);
    return SDL_ENUM_CONTINUE;
  }
  if (job_cancelled(walk->job)) {
    SDL_free(path);
    return SDL_ENUM_SUCCESS;
  }
  bool ok = true;
  if (info.type == SDL_PATHTYPE_DIRECTORY) {
    bool enumerated = SDL_EnumerateDirectory(path, project_run_walk_callback, walk);
    if (job_cancelled(walk->job)) {
      SDL_free(path);
      return SDL_ENUM_SUCCESS;
    }
    if (!enumerated) {
      if (walk->error) ok = false;
      else project_run_record_metadata_skip(walk, path, SDL_GetError());
    }
  }
  else if (info.type == SDL_PATHTYPE_FILE && info.size <= walk->job->max_file_bytes) ok = project_run_add_file(walk, path, &info);
  SDL_free(path);
  return ok ? SDL_ENUM_CONTINUE : SDL_ENUM_FAILURE;
}

static bool project_run_scan_path(ProjectRunWalk *walk, const char *path) {
  if (job_cancelled(walk->job)) return true;
  if (!project_run_path_belongs(path, walk->job->project_root)) {
    if (!walk->error) walk->error = pool_strdup("native Project scan path is outside its root");
    return false;
  }
  SDL_PathInfo info;
  if (!SDL_GetPathInfo(path, &info)) {
    project_run_record_metadata_skip(walk, path, SDL_GetError());
    return true;
  }
  if (info.type == SDL_PATHTYPE_DIRECTORY) {
    bool enumerated = SDL_EnumerateDirectory(path, project_run_walk_callback, walk);
    if (enumerated) return true;
    if (walk->error) return false;
    project_run_record_metadata_skip(walk, path, SDL_GetError());
    return true;
  }
  if (info.type == SDL_PATHTYPE_FILE && info.size <= walk->job->max_file_bytes) {
    return project_run_add_file(walk, path, &info);
  }
  return true;
}

static int project_run_file_compare(const void *left, const void *right) {
  const ProjectRunFile *a = (const ProjectRunFile *)left;
  const ProjectRunFile *b = (const ProjectRunFile *)right;
#ifdef _WIN32
  return SDL_strcasecmp(a->path, b->path);
#else
  return strcmp(a->path, b->path);
#endif
}

static void project_run_walk_free(ProjectRunWalk *walk) {
  if (!walk) return;
  for (uint32_t i = 0; i < walk->file_count; i++) {
    SDL_free(walk->files[i].path);
    SDL_free(walk->files[i].relpath);
    SDL_free(walk->files[i].fingerprint);
  }
  SDL_free(walk->files);
  if (walk->languages) {
    for (uint32_t i = 0; i < walk->job->project_language_count; i++) project_run_pattern_set_free(&walk->languages[i]);
  }
  SDL_free(walk->languages);
  SDL_free(walk->error);
  SDL_free(walk->first_skipped_path);
  SDL_free(walk->first_skipped_reason);
  memset(walk, 0, sizeof(*walk));
}

static bool project_run_adopt_chunk(
  AnvilTSProjectBuilder *builder,
  AnvilWorkerTreeSitterIndexResult **results,
  const char **fingerprints,
  bool *usage_complete,
  uint32_t count,
  char **error
) {
  if (!count) return true;
  AnvilTSProjectFileResult **files = (AnvilTSProjectFileResult **)SDL_calloc(count, sizeof(*files));
  if (!files) { if (error) *error = pool_strdup("out of memory transferring Project run chunk"); return false; }
  for (uint32_t i = 0; i < count; i++) files[i] = anvil_worker_treesitter_index_result_take_project_file(results[i]);
  char *adopt_error = NULL;
  bool ok = anvil_ts_project_builder_adopt_batch(builder, files, fingerprints, usage_complete, count, &adopt_error);
  if (!ok) {
    for (uint32_t i = 0; i < count; i++) anvil_ts_project_file_free(files[i]);
    if (error) *error = adopt_error ? pool_strdup(adopt_error) : pool_strdup("native Project run adoption failed");
  }
  free(adopt_error);
  SDL_free(files);
  return ok;
}


typedef struct ProjectRunExecution {
  AnvilWorkerPool *pool;
  AnvilWorkerJob *job;
  ProjectRunWalk *walk;
  AnvilTSProjectBuilder *builder;
  SDL_Mutex *mutex;
  uint32_t completed;
  uint32_t skipped;
  uint32_t invalid_text_skipped;
  uint32_t io_skipped;
  uint32_t parse_skipped;
  uint32_t reused;
  uint64_t symbols;
  uint64_t usages;
  double parse_ms;
  double project_record_ms;
  uint32_t *file_usage_counts;
  bool *file_usage_retry;
  bool *file_skipped;
  char *fatal_error;
  char *first_skipped_path;
  char *first_skipped_reason;
  bool partial_published;
} ProjectRunExecution;

typedef enum ProjectRunFileSkipKind {
  PROJECT_RUN_FILE_FATAL = 0,
  PROJECT_RUN_FILE_IO,
  PROJECT_RUN_FILE_INVALID_TEXT,
  PROJECT_RUN_FILE_PARSE,
} ProjectRunFileSkipKind;

static ProjectRunFileSkipKind project_run_file_skip_kind(const char *error) {
  if (!error) return PROJECT_RUN_FILE_FATAL;
  if (strcmp(error, "Tree-sitter input contains embedded NUL") == 0 ||
      strcmp(error, "Tree-sitter input exceeds 4GB byte limit") == 0) {
    return PROJECT_RUN_FILE_INVALID_TEXT;
  }
  if (strcmp(error, "failed to open Tree-sitter index file") == 0 ||
      strcmp(error, "failed to seek Tree-sitter index file") == 0 ||
      strcmp(error, "failed to size Tree-sitter index file") == 0 ||
      strcmp(error, "failed to rewind Tree-sitter index file") == 0 ||
      strcmp(error, "failed to read Tree-sitter index file") == 0 ||
      strcmp(error, "Tree-sitter index file exceeds byte limit") == 0) {
    return PROJECT_RUN_FILE_IO;
  }
  if (strcmp(error, "Tree-sitter parse timed out") == 0 ||
      strcmp(error, "Tree-sitter parse failed") == 0) {
    return PROJECT_RUN_FILE_PARSE;
  }
  return PROJECT_RUN_FILE_FATAL;
}

static void project_run_record_file_skip(
  ProjectRunExecution *execution,
  uint32_t file_index,
  const char *path,
  const char *reason,
  ProjectRunFileSkipKind kind
) {
  SDL_LockMutex(execution->mutex);
  if (execution->file_skipped) execution->file_skipped[file_index] = true;
  if (kind == PROJECT_RUN_FILE_INVALID_TEXT) execution->invalid_text_skipped++;
  else if (kind == PROJECT_RUN_FILE_IO) execution->io_skipped++;
  else if (kind == PROJECT_RUN_FILE_PARSE) execution->parse_skipped++;
  if (!execution->first_skipped_path) {
    execution->first_skipped_path = pool_strdup(path ? path : "");
    execution->first_skipped_reason = pool_strdup(reason ? reason : "Project file indexing failed");
  }
  SDL_UnlockMutex(execution->mutex);
}

typedef struct ProjectRunThread {
  ProjectRunExecution *execution;
  uint32_t start;
  uint32_t end;
  uint32_t usage_budget;
} ProjectRunThread;

static void project_run_set_fatal(ProjectRunExecution *execution, char *error) {
  SDL_LockMutex(execution->mutex);
  if (!execution->fatal_error) execution->fatal_error = error ? error : pool_strdup("native Project run worker failed");
  else SDL_free(error);
  SDL_UnlockMutex(execution->mutex);
  SDL_SetAtomicInt(&execution->job->cancel, 1);
}

static SDL_Semaphore *project_run_parse_slots(void) {
  if (SDL_ShouldInit(&project_parse_slots_init)) {
    int cores = SDL_GetNumLogicalCPUCores();
    uint32_t slots = cores > 2 ? (uint32_t)(cores - 2) : 1;
    if (slots > 4) slots = 4;
    project_parse_slots = SDL_CreateSemaphore(slots);
    SDL_SetInitialized(&project_parse_slots_init, project_parse_slots != NULL);
  }
  return project_parse_slots;
}

static bool project_run_merge_header(
  AnvilWorkerContext *context, AnvilWorkerJob *job, const ProjectRunFile *file,
  const AnvilWorkerProjectBatchFileSpec *primary_spec, AnvilWorkerTreeSitterIndexResult *primary,
  uint32_t usage_budget, bool *usage_complete, char **error, bool *cancelled
) {
  if (file->secondary_language_index == UINT32_MAX) return true;
  const AnvilWorkerProjectRunLanguageSpec *language = &job->project_languages[file->secondary_language_index];
  AnvilWorkerProjectBatchFileSpec secondary_spec = *primary_spec;
  secondary_spec.language = language->grammar;
  secondary_spec.outline_query = language->outline_query;
  secondary_spec.outline_query_len = language->outline_query_len;
  secondary_spec.usage_query = language->usage_query;
  secondary_spec.usage_query_len = language->usage_query_len;
  secondary_spec.parse_timeout_ms = language->parse_timeout_ms;
  secondary_spec.query_timeout_ms = language->query_timeout_ms;
  secondary_spec.match_limit = language->match_limit;
  secondary_spec.max_captures = language->max_captures;
  secondary_spec.usage_query_timeout_ms = language->usage_query_timeout_ms;
  secondary_spec.usage_match_limit = language->usage_match_limit;
  secondary_spec.usage_max_captures = language->usage_max_captures;
  if (secondary_spec.usage_max_captures > usage_budget) secondary_spec.usage_max_captures = usage_budget;
  if (!secondary_spec.usage_max_captures) secondary_spec.usage_query = NULL;
  AnvilWorkerTreeSitterIndexResult *secondary = execute_project_batch_file(
    context, job, &secondary_spec, error, cancelled);
  if (!secondary) return false;
  const char *outline_status = anvil_worker_treesitter_index_result_status(secondary, "outline");
  bool ok = outline_status && (!strcmp(outline_status, "ready") || !strcmp(outline_status, "limit"));
  if (ok) {
    char *merge_error = NULL;
    ok = anvil_ts_project_file_merge(primary->project_file, secondary->project_file, &merge_error);
    if (!ok) *error = merge_error ? merge_error : pool_strdup("could not merge C and C++ header symbols");
    const char *usage_status = anvil_worker_treesitter_index_result_status(secondary, "usage");
    *usage_complete = *usage_complete && (!language->usage_query ||
      (secondary_spec.usage_query && usage_status && strcmp(usage_status, "ready") == 0));
    primary->parse_ns += secondary->parse_ns;
    primary->project_record_ns += secondary->project_record_ns;
  } else {
    *error = pool_strdup("C header outline query failed in mixed Project");
  }
  anvil_worker_treesitter_index_result_free(secondary);
  return ok;
}

static int SDLCALL project_run_thread_main(void *userdata) {
  ProjectRunThread *thread = (ProjectRunThread *)userdata;
  ProjectRunExecution *execution = thread->execution;
  AnvilWorkerJob *job = execution->job;
  AnvilWorkerContext context = { .pool = execution->pool };
  worker_diag_register(&context, job);
  worker_diag_phase(&context, "wait-parse-slot", NULL);
  SDL_Semaphore *parse_slots = project_run_parse_slots();
  if (!parse_slots) {
    project_run_set_fatal(execution, pool_strdup("failed to reserve native Project parse capacity"));
    worker_diag_unregister(&context);
    return 0;
  }
  SDL_WaitSemaphore(parse_slots);
  uint32_t usage_remaining = thread->usage_budget;
  AnvilWorkerTreeSitterIndexResult *chunk_results[64] = {0};
  const char *chunk_fingerprints[64] = {0};
  bool chunk_usage_complete[64] = {0};
  uint32_t chunk_count = 0, local_completed = 0, local_skipped = 0, local_reused = 0;
  uint64_t local_symbols = 0, local_usages = 0;
  double local_parse_ms = 0.0, local_record_ms = 0.0;
  for (uint32_t i = thread->start; !job_cancelled(job) && i < thread->end; i++) {
    ProjectRunFile *file = &execution->walk->files[i];
    worker_diag_phase(&context, "check-file-fingerprint", file->path);
    AnvilWorkerProjectRunLanguageSpec *language = &job->project_languages[file->language_index];
    if (anvil_ts_project_builder_fingerprint_matches(execution->builder, file->path, file->fingerprint)) {
      local_completed++;
      local_reused++;
      continue;
    }
    AnvilWorkerProjectBatchFileSpec spec = {
      .path = file->path, .relpath = file->relpath, .fingerprint = file->fingerprint,
      .language = language->grammar, .outline_query = language->outline_query,
      .outline_query_len = language->outline_query_len,
      .usage_query = language->usage_query, .usage_query_len = language->usage_query_len,
      .parse_timeout_ms = language->parse_timeout_ms, .query_timeout_ms = language->query_timeout_ms,
      .match_limit = language->match_limit, .max_captures = language->max_captures,
      .usage_query_timeout_ms = language->usage_query_timeout_ms,
      .usage_match_limit = language->usage_match_limit,
      .usage_max_captures = language->usage_max_captures ? language->usage_max_captures : 50000,
      .max_file_bytes = job->max_file_bytes,
    };
    if (spec.usage_query) {
      if (spec.usage_max_captures > usage_remaining) spec.usage_max_captures = usage_remaining;
      if (!spec.usage_max_captures) spec.usage_query = NULL;
    }
    char *file_error = NULL;
    bool file_cancelled = false;
    AnvilWorkerTreeSitterIndexResult *result = execute_project_batch_file(&context, job, &spec, &file_error, &file_cancelled);
    if (!result) {
      if (file_cancelled || job_cancelled(job)) { SDL_free(file_error); break; }
      ProjectRunFileSkipKind skip_kind = project_run_file_skip_kind(file_error);
      if (skip_kind != PROJECT_RUN_FILE_FATAL) {
        project_run_record_file_skip(execution, i, file->path, file_error, skip_kind);
        local_skipped++;
        SDL_free(file_error);
        continue;
      }
      project_run_set_fatal(execution, file_error ? file_error : pool_strdup("native Project file indexing failed"));
      break;
    }
    const char *outline_status = anvil_worker_treesitter_index_result_status(result, "outline");
    if (!outline_status || (strcmp(outline_status, "ready") && strcmp(outline_status, "limit"))) {
      const char *reason = anvil_worker_treesitter_index_result_error(result, "outline");
      project_run_record_file_skip(execution, i, file->path,
        reason ? reason : outline_status, PROJECT_RUN_FILE_PARSE);
      anvil_worker_treesitter_index_result_free(result);
      local_skipped++;
      continue;
    }
    const char *usage_status = anvil_worker_treesitter_index_result_status(result, "usage");
    bool usage_complete = !language->usage_query ||
      (spec.usage_query && usage_status && strcmp(usage_status, "ready") == 0);
    uint32_t primary_usages = anvil_worker_treesitter_index_result_project_usage_count(result);
    if (!project_run_merge_header(&context, job, file, &spec, result,
        primary_usages < usage_remaining ? usage_remaining - primary_usages : 0,
        &usage_complete, &file_error, &file_cancelled)) {
      anvil_worker_treesitter_index_result_free(result);
      if (file_cancelled || job_cancelled(job)) { SDL_free(file_error); break; }
      project_run_set_fatal(execution, file_error);
      break;
    }
    chunk_results[chunk_count] = result;
    chunk_fingerprints[chunk_count] = file->fingerprint;
    chunk_usage_complete[chunk_count] = usage_complete;
    chunk_count++;
    local_completed++;
    uint32_t result_symbols = anvil_worker_treesitter_index_result_project_symbol_count(result);
    uint32_t result_usages = anvil_worker_treesitter_index_result_project_usage_count(result);
    execution->file_usage_counts[i] = result_usages;
    execution->file_usage_retry[i] = !chunk_usage_complete[chunk_count - 1];
    local_symbols += result_symbols;
    local_usages += result_usages;
    usage_remaining = result_usages < usage_remaining ? usage_remaining - result_usages : 0;
    local_parse_ms += anvil_worker_treesitter_index_result_precise_parse_ms(result);
    local_record_ms += anvil_worker_treesitter_index_result_project_record_ms(result);
    uint32_t progress_files = job->project_progress_files ? job->project_progress_files : 64;
    if (progress_files > 64) progress_files = 64;
    if (chunk_count >= progress_files || i + 1 == thread->end) {
      worker_diag_phase(&context, "adopt-project-records", NULL);
      char *adopt_error = NULL;
      if (job_cancelled(job) || !project_run_adopt_chunk(execution->builder, chunk_results, chunk_fingerprints,
          chunk_usage_complete, chunk_count, &adopt_error)) {
        if (!job_cancelled(job)) project_run_set_fatal(execution, adopt_error); else SDL_free(adopt_error);
        break;
      }
      worker_diag_phase(&context, "free-adopted-results", NULL);
      for (uint32_t c = 0; c < chunk_count; c++) {
        anvil_worker_treesitter_index_result_free(chunk_results[c]);
        chunk_results[c] = NULL;
      }
      chunk_count = 0;
      SDL_LockMutex(execution->mutex);
      execution->completed += local_completed;
      execution->skipped += local_skipped;
      execution->reused += local_reused;
      execution->symbols += local_symbols;
      execution->usages += local_usages;
      execution->parse_ms += local_parse_ms;
      execution->project_record_ms += local_record_ms;
      local_completed = local_skipped = local_reused = 0;
      local_symbols = local_usages = 0;
      local_parse_ms = local_record_ms = 0.0;
      AnvilWorkerResult *progress = result_new(job, "progress");
      if (progress) {
        progress->files_completed = execution->completed;
        progress->files_skipped = execution->skipped;
        progress->files_reused = execution->reused;
        progress->symbols_found = execution->symbols > UINT32_MAX ? UINT32_MAX : (uint32_t)execution->symbols;
        progress->usages_found = execution->usages > UINT32_MAX ? UINT32_MAX : (uint32_t)execution->usages;
      }
      /* One early snapshot enables search without repeated full snapshot build and release work. */
      bool publish_partial = job->project_publish_partial_snapshots && !execution->partial_published;
      if (publish_partial) execution->partial_published = true;
      SDL_UnlockMutex(execution->mutex);
      if (progress && publish_partial) {
        worker_diag_phase(&context, "partial-project-snapshot", NULL);
        char *partial_error = NULL;
        progress->project_snapshot = anvil_ts_project_builder_snapshot_cancellable(
          execution->builder, "partial", false, project_snapshot_cancelled, job, &partial_error);
        SDL_free(partial_error);
      }
      if (progress) enqueue_result(context.pool, progress);
    }
  }
  if (chunk_count && !job_cancelled(job)) {
    worker_diag_phase(&context, "adopt-final-project-records", NULL);
    char *adopt_error = NULL;
    if (!project_run_adopt_chunk(execution->builder, chunk_results, chunk_fingerprints,
        chunk_usage_complete, chunk_count, &adopt_error)) {
      project_run_set_fatal(execution, adopt_error);
    }
  }
  worker_diag_phase(&context, "free-pending-results", NULL);
  for (uint32_t i = 0; i < chunk_count; i++) anvil_worker_treesitter_index_result_free(chunk_results[i]);
  SDL_LockMutex(execution->mutex);
  execution->completed += local_completed;
  execution->skipped += local_skipped;
  execution->reused += local_reused;
  execution->symbols += local_symbols;
  execution->usages += local_usages;
  execution->parse_ms += local_parse_ms;
  execution->project_record_ms += local_record_ms;
  SDL_UnlockMutex(execution->mutex);
  worker_diag_phase(&context, "project-parser-cleanup", NULL);
  if (context.query_cursor) ts_query_cursor_delete(context.query_cursor);
  if (context.parser) ts_parser_delete(context.parser);
  SDL_SignalSemaphore(parse_slots);
  worker_diag_unregister(&context);
  return 0;
}

static void run_treesitter_project_run(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  worker_diag_phase(context, "create-project-builder", job->project_root);
  uint64_t started = SDL_GetTicksNS();
  uint64_t builder_started = SDL_GetTicksNS();
  bool worker_created_builder = !job->project_builder && !job->project_builder_id;
  bool job_owns_builder = (job->project_builder && job->close_project_builder) || worker_created_builder;
  AnvilTSProjectBuilder *builder = job->project_builder ? job->project_builder
    : (job->project_builder_id ? anvil_ts_project_builder_open(job->project_builder_id)
      : anvil_ts_project_builder_create_from_snapshot(job->project_base_snapshot, job->project_usage_cap));
  double builder_ms = ticks_ns_to_ms(SDL_GetTicksNS() - builder_started);
  if (!builder) {
    AnvilTSProjectSnapshot *base_snapshot = job->project_base_snapshot;
    job->project_base_snapshot = NULL;
    anvil_ts_project_snapshot_release(base_snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = pool_strdup("native Project run builder is unavailable");
    enqueue_result(context->pool, result);
    return;
  }
  worker_diag_phase(context, "enumerate-project-files", NULL);
  ProjectRunWalk walk = { .job = job };
  walk.languages = job->project_language_count
    ? (ProjectRunPatternSet *)SDL_calloc(job->project_language_count, sizeof(*walk.languages)) : NULL;
  bool prepared = !job->project_language_count || walk.languages;
  for (uint32_t i = 0; prepared && i < job->project_language_count; i++) {
    prepared = project_run_pattern_set_compile(&walk.languages[i], job->project_languages[i].file_patterns,
      job->project_languages[i].file_pattern_count, &walk.error);
  }
  bool enumerated = prepared;
  if (enumerated && job->project_scoped) {
    for (uint32_t i = 0; enumerated && !job_cancelled(job) && i < job->project_scan_path_count; i++) {
      enumerated = project_run_scan_path(&walk, job->project_scan_paths[i]);
    }
  } else if (enumerated) {
    enumerated = SDL_EnumerateDirectory(job->project_root, project_run_walk_callback, &walk);
  }
  if (enumerated && walk.file_count > 1) {
    worker_diag_phase(context, "sort-project-files", NULL);
    qsort(walk.files, walk.file_count, sizeof(*walk.files), project_run_file_compare);
    uint32_t out = 1;
    for (uint32_t i = 1; i < walk.file_count; i++) {
      if (project_run_file_compare(&walk.files[out - 1], &walk.files[i]) == 0) {
        SDL_free(walk.files[i].path);
        SDL_free(walk.files[i].relpath);
        SDL_free(walk.files[i].fingerprint);
      } else {
        if (out != i) walk.files[out] = walk.files[i];
        out++;
      }
    }
    walk.file_count = out;
  }
  worker_diag_phase(context, "prepare-project-workers", NULL);
  ProjectRunExecution execution = {
    .pool = context->pool,
    .job = job,
    .walk = &walk,
    .builder = builder,
    .mutex = SDL_CreateMutex(),
    .skipped = walk.metadata_skipped,
    .io_skipped = walk.metadata_skipped,
    .file_usage_counts = walk.file_count ? (uint32_t *)SDL_calloc(walk.file_count, sizeof(uint32_t)) : NULL,
    .file_usage_retry = walk.file_count ? (bool *)SDL_calloc(walk.file_count, sizeof(bool)) : NULL,
    .file_skipped = walk.file_count ? (bool *)SDL_calloc(walk.file_count, sizeof(bool)) : NULL,
    .first_skipped_path = walk.first_skipped_path ? pool_strdup(walk.first_skipped_path) : NULL,
    .first_skipped_reason = walk.first_skipped_reason ? pool_strdup(walk.first_skipped_reason) : NULL,
  };
  if (!enumerated && !job_cancelled(job)) {
    execution.fatal_error = walk.error ? pool_strdup(walk.error) : pool_strdup(SDL_GetError());
  }
  uint32_t worker_count = 4; /* Fixed Project lane leaves capacity for interactive pool work. */
  if (worker_count > walk.file_count) worker_count = walk.file_count;
  if (!worker_count && walk.file_count) worker_count = 1;
  SDL_Thread **threads = worker_count ? (SDL_Thread **)SDL_calloc(worker_count, sizeof(*threads)) : NULL;
  ProjectRunThread *thread_data = worker_count ? (ProjectRunThread *)SDL_calloc(worker_count, sizeof(*thread_data)) : NULL;
  uint32_t *boundaries = worker_count ? (uint32_t *)SDL_calloc(worker_count + 1, sizeof(*boundaries)) : NULL;
  if (!execution.mutex || (walk.file_count && (!execution.file_usage_counts || !execution.file_usage_retry || !execution.file_skipped)) ||
      (worker_count && (!threads || !thread_data || !boundaries))) {
    execution.fatal_error = pool_strdup("out of memory starting native Project run workers");
  }
  /* Clear explicit replacement scopes before scanned files are adopted. This
     lets a caller reconcile a directory from an exact external file list. */
  if (!execution.fatal_error && !job_cancelled(job) && job->project_remove_path_count) {
    worker_diag_phase(context, "remove-project-scopes", NULL);
    char *remove_error = NULL;
    if (!anvil_ts_project_builder_remove_scope_missing(builder,
        (const char *const *)job->project_remove_paths, job->project_remove_path_count,
        NULL, 0, &remove_error)) {
      execution.fatal_error = remove_error ? pool_strdup(remove_error) :
        pool_strdup("native Project explicit scoped removal failed");
      free(remove_error);
    }
  }
  if (!execution.fatal_error && worker_count) {
    uint64_t total_cost = 0, consumed_cost = 0;
    for (uint32_t i = 0; i < walk.file_count; i++) {
      uint64_t cost = walk.files[i].size > UINT64_MAX - 16384 ? UINT64_MAX : walk.files[i].size + 16384;
      total_cost = total_cost > UINT64_MAX - cost ? UINT64_MAX : total_cost + cost;
    }
    boundaries[worker_count] = walk.file_count;
    uint32_t cursor = 0;
    for (uint32_t lane = 1; lane < worker_count; lane++) {
      uint64_t target = (total_cost / worker_count) * lane + ((total_cost % worker_count) * lane) / worker_count;
      uint32_t latest = walk.file_count - (worker_count - lane);
      while (cursor < latest) {
        uint64_t cost = walk.files[cursor].size > UINT64_MAX - 16384 ? UINT64_MAX : walk.files[cursor].size + 16384;
        uint64_t next_cost = consumed_cost > UINT64_MAX - cost ? UINT64_MAX : consumed_cost + cost;
        if (next_cost > target) break;
        consumed_cost = next_cost;
        cursor++;
      }
      if (cursor < lane) {
        uint64_t cost = walk.files[cursor].size > UINT64_MAX - 16384 ? UINT64_MAX : walk.files[cursor].size + 16384;
        consumed_cost = consumed_cost > UINT64_MAX - cost ? UINT64_MAX : consumed_cost + cost;
        cursor++;
      }
      boundaries[lane] = cursor;
    }
  }
  uint32_t created = 0;
  for (uint32_t i = 0; !execution.fatal_error && i < worker_count; i++) {
    uint32_t start_index = boundaries[i];
    uint32_t end_index = boundaries[i + 1];
    uint32_t budget = worker_count ? job->project_usage_cap / worker_count : 0;
    if (i < (worker_count ? job->project_usage_cap % worker_count : 0)) budget++;
    thread_data[i] = (ProjectRunThread) { &execution, start_index, end_index, budget };
    threads[i] = SDL_CreateThread(project_run_thread_main, "anvil-project-run", &thread_data[i]);
    if (!threads[i]) {
      execution.fatal_error = pool_strdup("failed to create native Project run worker");
      SDL_SetAtomicInt(&job->cancel, 1);
      break;
    }
    created++;
  }
  worker_diag_phase(context, "join-project-workers", NULL);
  for (uint32_t i = 0; i < created; i++) {
    anvil_shutdown_diag_log("Project worker join begin job=%llu lane=%u", (unsigned long long)job->id, i);
    SDL_WaitThread(threads[i], NULL);
    anvil_shutdown_diag_log("Project worker join end job=%llu lane=%u", (unsigned long long)job->id, i);
  }
  worker_diag_phase(context, "retry-project-usages", NULL);
  /* Deterministically spend capacity left unused by another lane. Replacing
     truncated files in sorted path order preserves the global usage cap
     without making results depend on worker completion order. */
  for (uint32_t i = 0; !execution.fatal_error && !job_cancelled(job) &&
       execution.usages < job->project_usage_cap && i < walk.file_count; i++) {
    if (!execution.file_usage_retry[i]) continue;
    ProjectRunFile *file = &walk.files[i];
    AnvilWorkerProjectRunLanguageSpec *language = &job->project_languages[file->language_index];
    uint32_t available = job->project_usage_cap - (uint32_t)execution.usages;
    uint64_t retry_limit = (uint64_t)execution.file_usage_counts[i] + available;
    if (retry_limit > 50000) retry_limit = 50000;
    AnvilWorkerProjectBatchFileSpec spec = {
      .path = file->path, .relpath = file->relpath, .fingerprint = file->fingerprint,
      .language = language->grammar, .outline_query = language->outline_query,
      .outline_query_len = language->outline_query_len,
      .usage_query = language->usage_query, .usage_query_len = language->usage_query_len,
      .parse_timeout_ms = language->parse_timeout_ms, .query_timeout_ms = language->query_timeout_ms,
      .match_limit = language->match_limit, .max_captures = language->max_captures,
      .usage_query_timeout_ms = language->usage_query_timeout_ms,
      .usage_match_limit = language->usage_match_limit,
      .usage_max_captures = (uint32_t)retry_limit, .max_file_bytes = job->max_file_bytes,
    };
    char *retry_error = NULL;
    bool retry_cancelled = false;
    AnvilWorkerTreeSitterIndexResult *retry = execute_project_batch_file(context, job, &spec, &retry_error, &retry_cancelled);
    if (!retry) {
      if (retry_cancelled || job_cancelled(job)) { SDL_free(retry_error); break; }
      ProjectRunFileSkipKind skip_kind = project_run_file_skip_kind(retry_error);
      if (skip_kind != PROJECT_RUN_FILE_FATAL) {
        SDL_free(retry_error);
        continue;
      }
      execution.fatal_error = retry_error ? retry_error : pool_strdup("native Project usage retry failed");
      break;
    }
    const char *outline_status = anvil_worker_treesitter_index_result_status(retry, "outline");
    if (!outline_status || (strcmp(outline_status, "ready") && strcmp(outline_status, "limit"))) {
      anvil_worker_treesitter_index_result_free(retry);
      continue;
    }
    const char *usage_status = anvil_worker_treesitter_index_result_status(retry, "usage");
    bool usage_complete = !language->usage_query || (usage_status && strcmp(usage_status, "ready") == 0);
    uint32_t primary_usages = anvil_worker_treesitter_index_result_project_usage_count(retry);
    if (!project_run_merge_header(context, job, file, &spec, retry,
        primary_usages < retry_limit ? (uint32_t)(retry_limit - primary_usages) : 0,
        &usage_complete, &retry_error, &retry_cancelled)) {
      anvil_worker_treesitter_index_result_free(retry);
      if (retry_cancelled || job_cancelled(job)) { SDL_free(retry_error); break; }
      execution.fatal_error = retry_error ? retry_error : pool_strdup("native Project header usage retry failed");
      break;
    }
    uint32_t new_count = anvil_worker_treesitter_index_result_project_usage_count(retry);
    AnvilWorkerTreeSitterIndexResult *retry_results[1] = { retry };
    const char *retry_fingerprints[1] = { file->fingerprint };
    bool retry_complete[1] = { usage_complete };
    char *adopt_error = NULL;
    if (!project_run_adopt_chunk(builder, retry_results, retry_fingerprints, retry_complete, 1, &adopt_error)) {
      execution.fatal_error = adopt_error ? adopt_error : pool_strdup("native Project usage retry adoption failed");
      anvil_worker_treesitter_index_result_free(retry);
      break;
    }
    execution.usages -= execution.file_usage_counts[i];
    execution.usages += new_count;
    execution.file_usage_counts[i] = new_count;
    execution.file_usage_retry[i] = !usage_complete;
    execution.parse_ms += anvil_worker_treesitter_index_result_precise_parse_ms(retry);
    execution.project_record_ms += anvil_worker_treesitter_index_result_project_record_ms(retry);
    anvil_worker_treesitter_index_result_free(retry);
  }
  /* A previously indexed file can later become unreadable, binary-like, or
     unparseable. Remove its retained record rather than publishing stale
     symbols merely because the path still exists in the scanned scope. */
  for (uint32_t i = 0; !execution.fatal_error && !job_cancelled(job) && i < walk.file_count; i++) {
    if (!execution.file_skipped[i]) continue;
    const char *skipped_path[1] = { walk.files[i].path };
    char *remove_error = NULL;
    if (!anvil_ts_project_builder_remove_scope_missing(builder,
        skipped_path, 1, NULL, 0, &remove_error)) {
      execution.fatal_error = remove_error ? pool_strdup(remove_error) :
        pool_strdup("native Project skipped-file removal failed");
      free(remove_error);
    }
  }
  if (!execution.fatal_error && !job_cancelled(job) && job->project_scoped && job->project_scan_path_count) {
    const char **seen_paths = walk.file_count ? (const char **)SDL_calloc(walk.file_count, sizeof(*seen_paths)) : NULL;
    if (walk.file_count && !seen_paths) {
      execution.fatal_error = pool_strdup("out of memory preparing native Project scoped publication");
    } else {
      for (uint32_t i = 0; i < walk.file_count; i++) seen_paths[i] = walk.files[i].path;
      char *remove_error = NULL;
      if (!anvil_ts_project_builder_remove_scope_missing(builder,
          (const char *const *)job->project_scan_paths, job->project_scan_path_count,
          seen_paths, walk.file_count, &remove_error)) {
        execution.fatal_error = remove_error ? pool_strdup(remove_error) :
          pool_strdup("native Project scoped removal failed");
        free(remove_error);
      }
    }
    SDL_free(seen_paths);
  }
  worker_diag_phase(context, "free-project-run-data", job->project_root);
  SDL_free(threads);
  SDL_free(thread_data);
  SDL_free(boundaries);
  SDL_free(execution.file_usage_counts);
  SDL_free(execution.file_usage_retry);
  SDL_free(execution.file_skipped);
  uint32_t completed = execution.completed, skipped = execution.skipped;
  uint32_t invalid_text_skipped = execution.invalid_text_skipped;
  uint32_t io_skipped = execution.io_skipped;
  uint32_t parse_skipped = execution.parse_skipped;
  uint64_t symbols = execution.symbols, usages = execution.usages;
  double parse_ms = execution.parse_ms, project_record_ms = execution.project_record_ms;
  char *fatal_error = execution.fatal_error;
  char *first_skipped_path = execution.first_skipped_path;
  char *first_skipped_reason = execution.first_skipped_reason;
  if (execution.mutex) SDL_DestroyMutex(execution.mutex);
  bool cancelled = job_cancelled(job);
  project_run_walk_free(&walk);
  if (fatal_error) {
    worker_diag_phase(context, "release-failed-project-builder", NULL);
    if (job_owns_builder) {
      job->project_builder = NULL;
      job->close_project_builder = false;
      anvil_ts_project_builder_close(builder);
    } else if (!job->project_builder) {
      anvil_ts_project_builder_release(builder);
    }
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = fatal_error; else SDL_free(fatal_error);
    SDL_free(first_skipped_path);
    SDL_free(first_skipped_reason);
    enqueue_result(context->pool, result);
    return;
  }
  if (cancelled) {
    worker_diag_phase(context, "release-cancelled-project-builder", NULL);
    if (job_owns_builder) {
      job->project_builder = NULL;
      job->close_project_builder = false;
      anvil_ts_project_builder_close(builder);
    } else if (!job->project_builder) {
      anvil_ts_project_builder_release(builder);
    }
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    SDL_free(first_skipped_path);
    SDL_free(first_skipped_reason);
    enqueue_simple_result(context->pool, job, "cancelled");
    return;
  }
  /* Seeding retained every shared file record needed by the builder. The old
   * immutable snapshot remains published by Lua, but the worker job no longer
   * needs to prolong its lifetime until Lua handle collection. */
  AnvilTSProjectSnapshot *base_snapshot = job->project_base_snapshot;
  job->project_base_snapshot = NULL;
  worker_diag_phase(context, "release-base-project-snapshot", NULL);
  anvil_ts_project_snapshot_release(base_snapshot);
  char *snapshot_error = NULL;
  uint64_t snapshot_started = SDL_GetTicksNS();
  worker_diag_phase(context, "final-project-snapshot", NULL);
  AnvilTSProjectSnapshot *snapshot = anvil_ts_project_builder_snapshot_cancellable(
    builder, "ready", true, project_snapshot_cancelled, job, &snapshot_error);
  double snapshot_ms = ticks_ns_to_ms(SDL_GetTicksNS() - snapshot_started);
  worker_diag_phase(context, "release-project-builder", NULL);
  if (!snapshot) {
    if (job_owns_builder) {
      job->project_builder = NULL;
      job->close_project_builder = false;
      anvil_ts_project_builder_close(builder);
    } else if (!job->project_builder) {
      anvil_ts_project_builder_release(builder);
    }
    bool snapshot_cancelled = job_cancelled(job);
    SDL_SetAtomicInt(&job->status, snapshot_cancelled
      ? ANVIL_WORKER_STATUS_CANCELLED : ANVIL_WORKER_STATUS_FAILED);
    SDL_free(first_skipped_path);
    SDL_free(first_skipped_reason);
    if (snapshot_cancelled) {
      SDL_free(snapshot_error);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      AnvilWorkerResult *error_result = result_new(job, "error");
      if (error_result) error_result->error = snapshot_error
        ? snapshot_error : pool_strdup("native Project snapshot failed");
      else SDL_free(snapshot_error);
      enqueue_result(context->pool, error_result);
    }
    return;
  }
  SDL_free(snapshot_error);
  cancelled = job_cancelled(job);
  if (job_owns_builder) {
    job->project_builder = NULL;
    job->close_project_builder = false;
    anvil_ts_project_builder_close(builder);
  } else if (!job->project_builder) {
    anvil_ts_project_builder_release(builder);
  }
  if (cancelled) {
    anvil_ts_project_snapshot_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    SDL_free(first_skipped_path);
    SDL_free(first_skipped_reason);
    enqueue_simple_result(context->pool, job, "cancelled");
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (result) {
    result->files_completed = completed;
    result->files_skipped = skipped;
    result->invalid_text_files_skipped = invalid_text_skipped;
    result->io_files_skipped = io_skipped;
    result->parse_files_skipped = parse_skipped;
    result->files_reused = execution.reused;
    result->first_skipped_path = first_skipped_path;
    result->first_skipped_reason = first_skipped_reason;
    result->symbols_found = symbols > UINT32_MAX ? UINT32_MAX : (uint32_t)symbols;
    result->usages_found = usages > UINT32_MAX ? UINT32_MAX : (uint32_t)usages;
    result->batch_total_ms = ticks_ns_to_ms(SDL_GetTicksNS() - started);
    result->batch_parse_ms = parse_ms;
    result->batch_project_record_ms = project_record_ms;
    result->project_builder_ms = builder_ms;
    result->project_snapshot_ms = snapshot_ms;
    result->project_snapshot = snapshot;
  } else {
    SDL_free(first_skipped_path);
    SDL_free(first_skipped_reason);
    anvil_ts_project_snapshot_release(snapshot);
  }
  enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(context->pool, job, "final");
}

static void run_treesitter_project_batch(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilWorkerPool *pool = context->pool;
  uint64_t batch_started_ns = SDL_GetTicksNS();
  AnvilTSProjectBuilder *builder = anvil_ts_project_builder_open(job->project_builder_id);
  if (!builder) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = pool_strdup("native Project builder is unavailable");
    enqueue_result(pool, result);
    return;
  }
  AnvilWorkerTreeSitterIndexResult **batch = job->project_file_count
    ? (AnvilWorkerTreeSitterIndexResult **)SDL_calloc(job->project_file_count, sizeof(*batch)) : NULL;
  bool *batch_usage_complete = job->project_file_count
    ? (bool *)SDL_calloc(job->project_file_count, sizeof(*batch_usage_complete)) : NULL;
  if (job->project_file_count && (!batch || !batch_usage_complete)) {
    SDL_free(batch);
    SDL_free(batch_usage_complete);
    anvil_ts_project_builder_release(builder);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = pool_strdup("out of memory allocating native Project batch result");
    enqueue_result(pool, result);
    return;
  }
  uint32_t completed = 0, skipped = 0;
  uint32_t usage_remaining = job->project_usage_cap;
  uint64_t symbols = 0, usages = 0;
  double parse_ms = 0.0, project_record_ms = 0.0;
  char *fatal_error = NULL;
  bool cancelled = false;
  for (uint32_t i = 0; i < job->project_file_count; i++) {
    if (job_cancelled(job)) { cancelled = true; break; }
    char *file_error = NULL;
    bool file_cancelled = false;
    AnvilWorkerProjectBatchFileSpec file_spec = job->project_files[i];
    if (file_spec.usage_query) {
      if (!file_spec.usage_max_captures) file_spec.usage_max_captures = 50000;
      file_spec.usage_max_captures = file_spec.usage_max_captures < usage_remaining
        ? file_spec.usage_max_captures : usage_remaining;
      if (!file_spec.usage_max_captures) file_spec.usage_query = NULL;
    }
    AnvilWorkerTreeSitterIndexResult *result = execute_project_batch_file(context, job, &file_spec, &file_error, &file_cancelled);
    if (!result) {
      if (file_cancelled || job_cancelled(job)) {
        cancelled = true;
        SDL_free(file_error);
        break;
      }
      if (file_error && (strcmp(file_error, "failed to open Tree-sitter index file") == 0 ||
          strcmp(file_error, "Tree-sitter index file exceeds byte limit") == 0)) {
        skipped++;
        SDL_free(file_error);
        continue;
      }
      fatal_error = file_error ? file_error : pool_strdup("native Project batch file failed");
      break;
    }
    const char *outline_status = anvil_worker_treesitter_index_result_status(result, "outline");
    if (!outline_status || (strcmp(outline_status, "ready") != 0 && strcmp(outline_status, "limit") != 0)) {
      anvil_worker_treesitter_index_result_free(result);
      skipped++;
      continue;
    }
    batch[i] = result;
    const char *usage_status = anvil_worker_treesitter_index_result_status(result, "usage");
    batch_usage_complete[i] = !job->project_files[i].usage_query ||
      (file_spec.usage_query && usage_status && strcmp(usage_status, "ready") == 0);
    completed++;
    symbols += anvil_worker_treesitter_index_result_project_symbol_count(result);
    uint32_t file_usages = anvil_worker_treesitter_index_result_project_usage_count(result);
    usages += file_usages;
    usage_remaining = file_usages < usage_remaining ? usage_remaining - file_usages : 0;
    parse_ms += anvil_worker_treesitter_index_result_precise_parse_ms(result);
    project_record_ms += anvil_worker_treesitter_index_result_project_record_ms(result);
  }
  if (!cancelled && job_cancelled(job)) cancelled = true;
  if (!cancelled && !fatal_error && (symbols > UINT32_MAX || usages > UINT32_MAX)) {
    fatal_error = pool_strdup("native Project batch record count exceeds uint32 range");
  }
  if (!cancelled && !fatal_error && completed) {
    AnvilTSProjectFileResult **project_files = (AnvilTSProjectFileResult **)SDL_calloc(completed, sizeof(*project_files));
    const char **fingerprints = (const char **)SDL_calloc(completed, sizeof(*fingerprints));
    bool *usage_complete = (bool *)SDL_calloc(completed, sizeof(*usage_complete));
    if (!project_files || !fingerprints || !usage_complete) {
      fatal_error = pool_strdup("out of memory preparing native Project batch transfer");
    } else if (job_cancelled(job)) {
      cancelled = true;
    } else {
      uint32_t transfer_index = 0;
      for (uint32_t i = 0; i < job->project_file_count; i++) {
        if (!batch[i]) continue;
        project_files[transfer_index] = anvil_worker_treesitter_index_result_take_project_file(batch[i]);
        fingerprints[transfer_index] = job->project_files[i].fingerprint;
        usage_complete[transfer_index] = batch_usage_complete[i];
        transfer_index++;
      }
      char *adopt_error = NULL;
      if (!anvil_ts_project_builder_adopt_batch(builder, project_files, fingerprints, usage_complete, completed, &adopt_error)) {
        for (uint32_t i = 0; i < completed; i++) anvil_ts_project_file_free(project_files[i]);
        fatal_error = adopt_error ? pool_strdup(adopt_error) : pool_strdup("native Project batch adoption failed");
        free(adopt_error);
      }
    }
    SDL_free(project_files);
    SDL_free(fingerprints);
    SDL_free(usage_complete);
  }
  for (uint32_t i = 0; i < job->project_file_count; i++) anvil_worker_treesitter_index_result_free(batch[i]);
  SDL_free(batch);
  SDL_free(batch_usage_complete);
  anvil_ts_project_builder_release(builder);

  if (cancelled) {
    SDL_free(fatal_error);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }
  if (fatal_error) {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) result->error = fatal_error; else SDL_free(fatal_error);
    enqueue_result(pool, result);
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (result) {
    result->files_completed = completed;
    result->files_skipped = skipped;
    result->symbols_found = (uint32_t)symbols;
    result->usages_found = (uint32_t)usages;
    result->batch_total_ms = ticks_ns_to_ms(SDL_GetTicksNS() - batch_started_ns);
    result->batch_parse_ms = parse_ms;
    result->batch_project_record_ms = project_record_ms;
  }
  enqueue_result(pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(pool, job, "final");
}

static bool project_symbol_query_cancelled(void *payload) {
  return job_cancelled((AnvilWorkerJob *)payload);
}

static void run_project_snapshot_query_symbols(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  uint64_t started = SDL_GetTicksNS();
  uint32_t *indices = NULL, count = 0, total = 0;
  bool has_more = false;
  bool ok = anvil_ts_project_snapshot_query_symbols(
    job->project_query_snapshot, job->value ? job->value : "",
    job->project_query_search_declaration,
    job->project_query_case_sensitive,
    job->project_query_offset, job->project_query_limit ? job->project_query_limit : 200,
    (const char *const *)job->project_query_kinds, job->project_query_kind_count,
    (const char *const *)job->project_query_parent_names, job->project_query_parent_name_count,
    (const char *const *)job->project_query_languages, job->project_query_language_count,
    (const char *const *)job->project_excluded_paths, job->project_excluded_path_count,
    (const char *const *)job->project_query_included_paths, job->project_query_included_path_count,
    &indices, &count, &total, &has_more, project_symbol_query_cancelled, job
  );
  if (!ok) {
    SDL_free(indices);
    if (job_cancelled(job)) {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *error = result_new(job, "error");
      if (error) error->error = pool_strdup("native Project symbol query failed");
      enqueue_result(context->pool, error);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    SDL_free(indices);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    return;
  }
  result->project_symbol_query = true;
  result->project_query_snapshot = job->project_query_snapshot;
  anvil_ts_project_snapshot_retain(result->project_query_snapshot);
  result->project_query_indices = indices;
  result->project_query_count = count;
  result->project_query_total = total;
  result->project_query_has_more = has_more;
  result->project_query_ms = ticks_ns_to_ms(SDL_GetTicksNS() - started);
  enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(context->pool, job, "final");
}

static bool git_status_job_cancelled(void *userdata) {
  return job_cancelled((AnvilWorkerJob *)userdata);
}

static void run_filetree_git_status_index(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilGitStatusBuildSpec spec = {
    .repository_root = job->repository_root,
    .status_text = job->status_text,
    .status_text_len = job->status_text_len,
    .numstat_text = job->numstat_text,
    .numstat_text_len = job->numstat_text_len,
    .case_insensitive_paths = job->case_insensitive_paths,
    .cancelled = git_status_job_cancelled,
    .cancel_userdata = job,
  };
  char *error = NULL;
  AnvilGitStatusSnapshot *snapshot = anvil_git_status_snapshot_build(&spec, &error);
  if (!snapshot) {
    if (job_cancelled(job) || (error && strcmp(error, "cancelled") == 0)) {
      SDL_free(error);
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = error ? error : pool_strdup("native Git status index failed");
      else SDL_free(error);
      enqueue_result(context->pool, result);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_git_status_snapshot_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *terminal = result_new(job, "error");
    if (terminal) terminal->error = pool_strdup("out of memory publishing native Git status snapshot");
    enqueue_result(context->pool, terminal);
    return;
  }
  result->git_status_snapshot = snapshot;
  enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(context->pool, job, "final");
}

static bool manifest_job_cancelled(void *userdata) {
  return job_cancelled((AnvilWorkerJob *)userdata);
}

static void run_project_file_manifest(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilProjectFileManifestBuildSpec spec = {
    .root = job->project_root,
    .previous = job->manifest_snapshot,
    .scan_paths = (const char *const *)job->project_scan_paths,
    .scan_path_count = job->project_scan_path_count,
    .remove_paths = (const char *const *)job->project_remove_paths,
    .remove_path_count = job->project_remove_path_count,
    .scoped = job->project_scoped,
    .show_unsupported_files = job->manifest_show_unsupported_files,
    .cancelled = manifest_job_cancelled,
    .cancel_userdata = job,
  };
  char *error = NULL;
  AnvilProjectFileManifestSnapshot *snapshot = anvil_project_file_manifest_build(&spec, &error);
  if (!snapshot) {
    if (job_cancelled(job) || (error && strcmp(error, "cancelled") == 0)) {
      SDL_free(error);
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = error ? error : pool_strdup("native Project file manifest failed");
      else SDL_free(error);
      enqueue_result(context->pool, result);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_project_file_manifest_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *terminal = result_new(job, "error");
    if (terminal) terminal->error = pool_strdup("out of memory publishing Project file manifest");
    enqueue_result(context->pool, terminal);
    return;
  }
  result->project_file_manifest = snapshot;
  enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(context->pool, job, "final");
}

static bool vault_job_cancelled(void *userdata) { return job_cancelled((AnvilWorkerJob *)userdata); }

static void run_markdown_vault_index(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilMarkdownVaultBuildSpec spec = {
    .manifest = job->manifest_snapshot,
    .previous = job->previous_markdown_vault_snapshot,
    .shallow_note_bytes = job->markdown_vault_shallow_bytes,
    .cancelled = vault_job_cancelled,
    .cancel_userdata = job,
  };
  char *error = NULL;
  AnvilMarkdownVaultSnapshot *snapshot = anvil_markdown_vault_snapshot_build(&spec, &error);
  if (!snapshot) {
    if (job_cancelled(job) || (error && strcmp(error, "cancelled") == 0)) {
      SDL_free(error); SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = error ? error : pool_strdup("native Markdown vault index failed"); else SDL_free(error);
      enqueue_result(context->pool, result);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_markdown_vault_snapshot_release(snapshot); SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *terminal = result_new(job, "error");
    if (terminal) terminal->error = pool_strdup("out of memory publishing native Markdown vault snapshot");
    enqueue_result(context->pool, terminal); return;
  }
  result->markdown_vault_snapshot = snapshot;
  enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
  enqueue_simple_result(context->pool, job, "final");
}

static void run_markdown_vault_overlay(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  char *error = NULL;
  AnvilMarkdownVaultSnapshot *snapshot = anvil_markdown_vault_overlay_build(
    job->path, job->relpath, job->text, job->text_len, job->markdown_vault_shallow_bytes,
    vault_job_cancelled, job, &error
  );
  if (!snapshot) {
    if (job_cancelled(job) || (error && strcmp(error, "cancelled") == 0)) {
      SDL_free(error); SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
      enqueue_simple_result(context->pool, job, "cancelled");
    } else {
      SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
      AnvilWorkerResult *result = result_new(job, "error");
      if (result) result->error = error ? error : pool_strdup("native Markdown vault overlay failed"); else SDL_free(error);
      enqueue_result(context->pool, result);
    }
    return;
  }
  AnvilWorkerResult *result = result_new(job, "result");
  if (!result) {
    anvil_markdown_vault_snapshot_release(snapshot); SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *terminal = result_new(job, "error");
    if (terminal) terminal->error = pool_strdup("out of memory publishing native Markdown vault overlay");
    enqueue_result(context->pool, terminal); return;
  }
  result->markdown_vault_snapshot = snapshot; enqueue_result(context->pool, result);
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE); enqueue_simple_result(context->pool, job, "final");
}

static void run_job(AnvilWorkerContext *context, AnvilWorkerJob *job) {
  AnvilWorkerPool *pool = context->pool;
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_RUNNING);
  if (job_cancelled(job)) {
    if (job->project_snapshot_to_release) {
      AnvilTSProjectSnapshot *snapshot = job->project_snapshot_to_release;
      job->project_snapshot_to_release = NULL;
      anvil_ts_project_snapshot_release(snapshot);
    }
    if (job->git_status_snapshot_to_release) {
      AnvilGitStatusSnapshot *snapshot = job->git_status_snapshot_to_release;
      job->git_status_snapshot_to_release = NULL;
      anvil_git_status_snapshot_release(snapshot);
    }
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    return;
  }

  const char *kind = job->kind ? job->kind : "";
  if (strcmp(kind, "test_echo") == 0) {
    run_test_echo(pool, job);
  } else if (strcmp(kind, "test_count") == 0) {
    run_test_count(pool, job);
  } else if (strcmp(kind, "test_fail") == 0) {
    run_test_fail(pool, job);
  } else if (strcmp(kind, "language_detect") == 0) {
    run_language_detect(pool, job);
  } else if (strcmp(kind, "image_decode") == 0) {
    run_image_decode(pool, job);
#ifdef _WIN32
  } else if (strcmp(kind, "terminal_snapshot_text") == 0) {
    run_terminal_snapshot_text(pool, job);
#endif
  } else if (strcmp(kind, "treesitter_index_text") == 0) {
    run_treesitter_index_text(context, job);
  } else if (strcmp(kind, "treesitter_project_run") == 0) {
    run_treesitter_project_run(context, job);
  } else if (strcmp(kind, "project_snapshot_query_symbols") == 0) {
    run_project_snapshot_query_symbols(context, job);
  } else if (strcmp(kind, "project_snapshot_release") == 0) {
    AnvilTSProjectSnapshot *snapshot = job->project_snapshot_to_release;
    job->project_snapshot_to_release = NULL;
    anvil_ts_project_snapshot_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
    enqueue_simple_result(context->pool, job, "final");
  } else if (strcmp(kind, "treesitter_project_batch") == 0) {
    run_treesitter_project_batch(context, job);
  } else if (strcmp(kind, "markdown_parse") == 0) {
    run_markdown_parse(context, job);
  } else if (strcmp(kind, "filetree_git_status_index") == 0) {
    run_filetree_git_status_index(context, job);
  } else if (strcmp(kind, "filetree_git_status_snapshot_release") == 0) {
    AnvilGitStatusSnapshot *snapshot = job->git_status_snapshot_to_release;
    job->git_status_snapshot_to_release = NULL;
    anvil_git_status_snapshot_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
    enqueue_simple_result(context->pool, job, "final");
  } else if (strcmp(kind, "project_file_manifest") == 0) {
    run_project_file_manifest(context, job);
  } else if (strcmp(kind, "markdown_vault_index") == 0) {
    run_markdown_vault_index(context, job);
  } else if (strcmp(kind, "markdown_vault_overlay") == 0) {
    run_markdown_vault_overlay(context, job);
  } else if (strcmp(kind, "markdown_vault_snapshot_release") == 0) {
    AnvilMarkdownVaultSnapshot *snapshot = job->markdown_vault_snapshot_to_release;
    job->markdown_vault_snapshot_to_release = NULL;
    anvil_markdown_vault_snapshot_release(snapshot);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_COMPLETE);
    enqueue_simple_result(context->pool, job, "final");
  } else {
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_FAILED);
    AnvilWorkerResult *result = result_new(job, "error");
    if (result) {
      char buffer[256];
      snprintf(buffer, sizeof(buffer), "unknown native worker job kind '%s'", kind);
      result->error = pool_strdup(buffer);
    }
    enqueue_result(pool, result);
  }
}

static bool is_project_run_job(const AnvilWorkerJob *job) {
  return job && job->kind && strcmp(job->kind, "treesitter_project_run") == 0;
}

static int worker_main(void *userdata) {
  AnvilWorkerContext *context = (AnvilWorkerContext *)userdata;
  AnvilWorkerPool *pool = context->pool;
  while (true) {
    SDL_LockMutex(pool->queue_mutex);
    AnvilWorkerJob **selected = NULL;
    while (!pool->terminate) {
      int selected_priority = INT_MIN;
      uint32_t background_limit = pool->worker_count > 1 ? (uint32_t)pool->worker_count - 1 : 1;
      for (AnvilWorkerJob **cursor = &pool->input_first; *cursor; cursor = &(*cursor)->next) {
        bool background_at_capacity = (*cursor)->priority < 0
          && pool->active_background_jobs >= background_limit;
        if (!is_project_run_job(*cursor) && !background_at_capacity
            && (*cursor)->priority > selected_priority) {
          selected = cursor; selected_priority = (*cursor)->priority;
        }
      }
      if (!selected && pool->active_project_runs == 0) {
        for (AnvilWorkerJob **cursor = &pool->input_first; *cursor; cursor = &(*cursor)->next) {
          if (is_project_run_job(*cursor)) { selected = cursor; break; }
        }
      }
      if (selected) break;
      SDL_WaitCondition(pool->queue_cond, pool->queue_mutex);
    }
    if (pool->terminate && !selected) {
      SDL_UnlockMutex(pool->queue_mutex);
      worker_diag_register(context, NULL);
      worker_diag_phase(context, "worker-parser-cleanup", NULL);
      if (context->query_cursor) ts_query_cursor_delete(context->query_cursor);
      if (context->parser) ts_parser_delete(context->parser);
      anvil_markdown_parser_cache_destroy(&context->markdown_parsers);
      context->query_cursor = NULL;
      context->parser = NULL;
      worker_diag_unregister(context);
      return 0;
    }
    AnvilWorkerJob *job = *selected;
    *selected = job->next;
    if (!job->next) pool->input_last = selected;
    job->next = NULL;
    bool project_run = is_project_run_job(job);
    bool background = !project_run && job->priority < 0;
    if (project_run) pool->active_project_runs++;
    if (background) pool->active_background_jobs++;
    running_add_locked(pool, job);
    SDL_UnlockMutex(pool->queue_mutex);

    worker_diag_register(context, job);
    run_job(context, job);
    anvil_shutdown_diag_log("native job returned pool=%s job=%llu kind=%s status=%s cancel_requested=%d",
      pool->name, (unsigned long long)job->id, job->kind,
      anvil_worker_job_status_string(job), job_cancelled(job));
    worker_diag_phase(context, "release-job", NULL);
    int status = SDL_GetAtomicInt(&job->status);
    SDL_LockMutex(pool->result_mutex);
    if (status == ANVIL_WORKER_STATUS_COMPLETE) pool->completed++;
    else if (status == ANVIL_WORKER_STATUS_CANCELLED) pool->cancelled++;
    else if (status == ANVIL_WORKER_STATUS_FAILED) pool->failed++;
    SDL_UnlockMutex(pool->result_mutex);
    SDL_LockMutex(pool->queue_mutex);
    running_remove_locked(pool, job);
    if (project_run && pool->active_project_runs) pool->active_project_runs--;
    if (background && pool->active_background_jobs) pool->active_background_jobs--;
    SDL_BroadcastCondition(pool->queue_cond);
    SDL_UnlockMutex(pool->queue_mutex);
    anvil_worker_job_release(job);
    worker_diag_unregister(context);
  }
}

AnvilWorkerPool *anvil_worker_pool_create(const char *name, int worker_count) {
  if (worker_count <= 0) worker_count = 1;
  if (worker_count > 64) worker_count = 64;
  AnvilWorkerPool *pool = (AnvilWorkerPool *)SDL_calloc(1, sizeof(*pool));
  if (!pool) return NULL;
  pool->name = pool_strdup(name ? name : "native-worker-pool");
  pool->worker_count = worker_count;
  pool->input_last = &pool->input_first;
  pool->result_last = &pool->result_first;
  pool->queue_mutex = SDL_CreateMutex();
  pool->queue_cond = SDL_CreateCondition();
  pool->result_mutex = SDL_CreateMutex();
  pool->diagnostic_mutex = SDL_CreateMutex();
  pool->workers = (SDL_Thread **)SDL_calloc((size_t)worker_count, sizeof(SDL_Thread *));
  pool->contexts = (AnvilWorkerContext *)SDL_calloc((size_t)worker_count, sizeof(*pool->contexts));
  if (!pool->name || !pool->queue_mutex || !pool->queue_cond || !pool->result_mutex || !pool->diagnostic_mutex || !pool->workers || !pool->contexts) {
    anvil_worker_pool_destroy(pool, true);
    return NULL;
  }
  for (int i = 0; i < worker_count; ++i) {
    char thread_name[64];
    snprintf(thread_name, sizeof(thread_name), "anvil-worker-%d", i + 1);
    pool->contexts[i].pool = pool;
    pool->workers[i] = SDL_CreateThread(worker_main, thread_name, &pool->contexts[i]);
    if (!pool->workers[i]) {
      anvil_worker_pool_destroy(pool, true);
      return NULL;
    }
  }
  return pool;
}

static AnvilWorkerJob *detach_queued_locked(AnvilWorkerPool *pool) {
  AnvilWorkerJob *job = pool->input_first;
  pool->input_first = NULL;
  pool->input_last = &pool->input_first;
  return job;
}

static void cancel_and_release_detached_queued(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  while (job) {
    AnvilWorkerJob *next = job->next;
    job->next = NULL;
    SDL_SetAtomicInt(&job->cancel, 1);
    SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_CANCELLED);
    enqueue_simple_result(pool, job, "cancelled");
    anvil_worker_job_release(job);
    job = next;
  }
}

void anvil_worker_pool_destroy(AnvilWorkerPool *pool, bool cancel_running) {
  if (!pool) return;
  Uint64 started = SDL_GetTicksNS();
  anvil_shutdown_diag_log("native pool shutdown begin pool=%s cancel_running=%d workers=%d",
    pool->name ? pool->name : "", cancel_running, pool->worker_count);
  worker_diag_dump(pool);
  AnvilWorkerJob *detached_queued = NULL;
  if (pool->queue_mutex) {
    anvil_shutdown_diag_log("native pool queue lock begin");
    SDL_LockMutex(pool->queue_mutex);
    pool->terminate = true;
    if (cancel_running) {
      detached_queued = detach_queued_locked(pool);
      cancel_running_locked(pool);
    }
    if (pool->queue_cond) SDL_BroadcastCondition(pool->queue_cond);
    SDL_UnlockMutex(pool->queue_mutex);
    anvil_shutdown_diag_log("native pool cancellation signalled");
  } else {
    pool->terminate = true;
  }

  anvil_shutdown_diag_log("native pool queued job cleanup begin");
  if (detached_queued) cancel_and_release_detached_queued(pool, detached_queued);
  anvil_shutdown_diag_log("native pool queued job cleanup end");

  for (int i = 0; i < pool->worker_count; ++i) {
    if (pool->workers && pool->workers[i]) {
      Uint64 join_started = SDL_GetTicksNS();
      anvil_shutdown_diag_log("native worker join begin pool=%s worker=%d thread=%llu",
        pool->name, i, (unsigned long long)SDL_GetThreadID(pool->workers[i]));
      SDL_WaitThread(pool->workers[i], NULL);
      anvil_shutdown_diag_log("native worker join end pool=%s worker=%d wait_ms=%.3f",
        pool->name, i, (double)(SDL_GetTicksNS() - join_started) / 1000000.0);
    }
  }

  AnvilWorkerResult *result = NULL;
  anvil_shutdown_diag_log("native pool result cleanup begin");
  if (pool->result_mutex) {
    while ((result = anvil_worker_pool_pop_result(pool)) != NULL) anvil_worker_result_free(result);
  } else {
    result = pool->result_first;
    while (result) {
      AnvilWorkerResult *next = result->next;
      anvil_worker_result_free(result);
      result = next;
    }
  }

  if (pool->queue_cond) SDL_DestroyCondition(pool->queue_cond);
  anvil_shutdown_diag_log("native pool result cleanup end");
  if (pool->queue_mutex) SDL_DestroyMutex(pool->queue_mutex);
  if (pool->result_mutex) SDL_DestroyMutex(pool->result_mutex);
  if (pool->diagnostic_mutex) SDL_DestroyMutex(pool->diagnostic_mutex);
  SDL_free(pool->workers);
  SDL_free(pool->contexts);
  anvil_shutdown_diag_log("native pool shutdown complete pool=%s total_ms=%.3f",
    pool->name ? pool->name : "", (double)(SDL_GetTicksNS() - started) / 1000000.0);
  SDL_free(pool->name);
  SDL_free(pool);
}

AnvilWorkerJob *anvil_worker_pool_submit(AnvilWorkerPool *pool, const AnvilWorkerJobSpec *spec, char **error) {
  if (error) *error = NULL;
  if (!pool || !spec || !spec->kind || !spec->kind[0]) {
    pool_set_error(error, "invalid worker job spec");
    return NULL;
  }
  if (spec->project_file_count > 4096 || spec->project_language_count > 256 ||
      spec->project_scan_path_count > 65536 || spec->project_remove_path_count > 65536 ||
      spec->project_excluded_path_count > 65536 ||
      spec->project_query_kind_count > 65536 ||
      spec->project_query_parent_name_count > 65536 ||
      spec->project_query_language_count > 65536 ||
      spec->project_query_included_path_count > 65536) {
    pool_set_error(error, "native Project job input exceeds its bounded table limit");
    return NULL;
  }
  if ((spec->project_scan_path_count && !spec->project_scan_paths) ||
      (spec->project_remove_path_count && !spec->project_remove_paths) ||
      (spec->project_excluded_path_count && !spec->project_excluded_paths) ||
      (spec->project_query_kind_count && !spec->project_query_kinds) ||
      (spec->project_query_parent_name_count && !spec->project_query_parent_names) ||
      (spec->project_query_language_count && !spec->project_query_languages) ||
      (spec->project_query_included_path_count && !spec->project_query_included_paths) ||
      (spec->project_language_count && !spec->project_languages)) {
    pool_set_error(error, "invalid native Project run tables");
    return NULL;
  }
  if (strcmp(spec->kind, "treesitter_project_run") == 0) {
    if (!spec->project_root || !spec->project_root[0]
        || project_run_path_has_parent_component(spec->project_root)) {
      pool_set_error(error, "native Project run requires a root");
      return NULL;
    }
    for (uint32_t i = 0; i < spec->project_scan_path_count; i++) {
      if (project_run_path_has_parent_component(spec->project_scan_paths[i])
          || !project_run_path_belongs(spec->project_scan_paths[i], spec->project_root)) {
        pool_set_error(error, "native Project scan path is outside its root");
        return NULL;
      }
    }
    for (uint32_t i = 0; i < spec->project_remove_path_count; i++) {
      if (project_run_path_has_parent_component(spec->project_remove_paths[i])
          || !project_run_path_belongs(spec->project_remove_paths[i], spec->project_root)) {
        pool_set_error(error, "native Project removal path is outside its root");
        return NULL;
      }
    }
  }
  if (strcmp(spec->kind, "project_snapshot_query_symbols") == 0 &&
      !spec->project_query_snapshot) {
    pool_set_error(error, "native Project symbol query requires a snapshot");
    return NULL;
  }
  if (spec->text_len > UINT32_MAX || spec->outline_query_len > UINT32_MAX || spec->usage_query_len > UINT32_MAX) {
    pool_set_error(error, "Tree-sitter worker input exceeds 4GB byte limit");
    return NULL;
  }
  if (strcmp(spec->kind, "project_file_manifest") == 0 &&
      (!spec->project_root || !spec->project_root[0]
        || project_run_path_has_parent_component(spec->project_root))) {
    pool_set_error(error, "Project file manifest requires a root");
    return NULL;
  }
  if (strcmp(spec->kind, "project_file_manifest") == 0) {
    for (uint32_t i = 0; i < spec->project_scan_path_count; i++) if (project_run_path_has_parent_component(spec->project_scan_paths[i])
        || !project_run_path_belongs(spec->project_scan_paths[i], spec->project_root)) {
      pool_set_error(error, "Project file manifest scan path is outside its root"); return NULL;
    }
    for (uint32_t i = 0; i < spec->project_remove_path_count; i++) if (project_run_path_has_parent_component(spec->project_remove_paths[i])
        || !project_run_path_belongs(spec->project_remove_paths[i], spec->project_root)) {
      pool_set_error(error, "Project file manifest removal path is outside its root"); return NULL;
    }
  }
  if (strcmp(spec->kind, "markdown_vault_index") == 0 && !spec->manifest_snapshot) {
    pool_set_error(error, "Markdown vault index requires a Project file manifest");
    return NULL;
  }
  if (strcmp(spec->kind, "markdown_vault_overlay") == 0 &&
      (!spec->path || !spec->path[0] || !spec->relpath || !spec->relpath[0] || !spec->text)) {
    pool_set_error(error, "Markdown vault overlay requires path, relative path, and text");
    return NULL;
  }
  if ((spec->status_text_len && !spec->status_text) || (spec->numstat_text_len && !spec->numstat_text) ||
      spec->status_text_len > UINT32_MAX || spec->numstat_text_len > UINT32_MAX) {
    pool_set_error(error, "Git status worker input exceeds 4GB byte limit");
    return NULL;
  }
  if (strcmp(spec->kind, "filetree_git_status_index") == 0 &&
      (!spec->repository_root || !spec->repository_root[0])) {
    pool_set_error(error, "Git status worker requires a repository root");
    return NULL;
  }
  size_t outline_query_len = spec->outline_query
    ? (spec->outline_query_len ? spec->outline_query_len : strlen(spec->outline_query)) : 0;
  size_t usage_query_len = spec->usage_query
    ? (spec->usage_query_len ? spec->usage_query_len : strlen(spec->usage_query)) : 0;
  if ((spec->outline_query && memchr(spec->outline_query, '\0', outline_query_len) != NULL) ||
      (spec->usage_query && memchr(spec->usage_query, '\0', usage_query_len) != NULL)) {
    pool_set_error(error, "Tree-sitter query contains embedded NUL");
    return NULL;
  }
  AnvilWorkerJob *job = (AnvilWorkerJob *)SDL_calloc(1, sizeof(*job));
  if (!job) {
    pool_set_error(error, "out of memory allocating worker job");
    return NULL;
  }
  SDL_SetAtomicInt(&job->refcount, 2); /* Lua handle + queue/worker ownership. */
  SDL_SetAtomicInt(&job->status, ANVIL_WORKER_STATUS_QUEUED);
  job->kind = pool_strdup(spec->kind);
  job->priority = spec->priority;
  job->value = pool_strdup(spec->value);
  job->count = spec->count;
  job->sleep_ms = spec->sleep_ms;
  job->image_width = spec->image_width;
  job->image_height = spec->image_height;
  job->path = pool_strdup(spec->path);
  job->relpath = pool_strdup(spec->relpath);
  job->language = pool_strdup(spec->language);
  job->text_len = spec->text ? (spec->text_len ? spec->text_len : strlen(spec->text)) : 0;
  job->outline_query_len = outline_query_len;
  job->usage_query_len = usage_query_len;
  job->text = spec->text ? pool_textdup(spec->text, job->text_len) : NULL;
  job->outline_query = spec->outline_query ? pool_memdup0(spec->outline_query, job->outline_query_len) : NULL;
  job->usage_query = spec->usage_query ? pool_memdup0(spec->usage_query, job->usage_query_len) : NULL;
  job->cancel_token = pool_strdup(spec->cancel_token);
  job->repository_root = pool_strdup(spec->repository_root);
  job->status_text_len = spec->status_text_len;
  job->status_text = spec->status_text ? pool_textdup(spec->status_text, spec->status_text_len) : NULL;
  job->numstat_text_len = spec->numstat_text_len;
  job->numstat_text = spec->numstat_text ? pool_textdup(spec->numstat_text, spec->numstat_text_len) : NULL;
  job->case_insensitive_paths = spec->case_insensitive_paths;
  job->git_status_snapshot_to_release = spec->git_status_snapshot_to_release;
  anvil_git_status_snapshot_retain(job->git_status_snapshot_to_release);
  job->parse_timeout_ms = spec->parse_timeout_ms;
  job->query_timeout_ms = spec->query_timeout_ms;
  job->match_limit = spec->match_limit;
  job->max_captures = spec->max_captures;
  job->usage_query_timeout_ms = spec->usage_query_timeout_ms;
  job->usage_match_limit = spec->usage_match_limit;
  job->usage_max_captures = spec->usage_max_captures;
  job->max_file_bytes = spec->max_file_bytes;
  job->result_capabilities = spec->result_capabilities_set
    ? spec->result_capabilities
    : (ANVIL_WORKER_TS_CAPTURE_PAGING | ANVIL_WORKER_TS_LINE_RANGE_LOOKUP);
  job->previous_result = spec->previous_result;
  anvil_worker_treesitter_index_result_retain(job->previous_result);
  job->project_builder_id = spec->project_builder_id;
  job->project_builder = spec->project_builder;
  anvil_ts_project_builder_retain(job->project_builder);
  job->project_base_snapshot = spec->project_base_snapshot;
  anvil_ts_project_snapshot_retain(job->project_base_snapshot);
  job->project_snapshot_to_release = spec->project_snapshot_to_release;
  anvil_ts_project_snapshot_retain(job->project_snapshot_to_release);
  job->project_query_snapshot = spec->project_query_snapshot;
  anvil_ts_project_snapshot_retain(job->project_query_snapshot);
  job->project_query_search_declaration = spec->project_query_search_declaration;
  job->project_query_case_sensitive = spec->project_query_case_sensitive;
  job->project_query_offset = spec->project_query_offset;
  job->project_query_limit = spec->project_query_limit;
  job->project_query_kind_count = spec->project_query_kind_count;
  job->project_query_parent_name_count = spec->project_query_parent_name_count;
  job->project_query_language_count = spec->project_query_language_count;
  job->project_query_included_path_count = spec->project_query_included_path_count;
  job->project_query_kinds = copy_string_array(spec->project_query_kinds, spec->project_query_kind_count);
  job->project_query_parent_names = copy_string_array(spec->project_query_parent_names, spec->project_query_parent_name_count);
  job->project_query_languages = copy_string_array(spec->project_query_languages, spec->project_query_language_count);
  job->project_query_included_paths = copy_string_array(spec->project_query_included_paths, spec->project_query_included_path_count);
  if ((job->project_query_kind_count && !job->project_query_kinds) ||
      (job->project_query_parent_name_count && !job->project_query_parent_names) ||
      (job->project_query_language_count && !job->project_query_languages) ||
      (job->project_query_included_path_count && !job->project_query_included_paths)) {
    anvil_worker_job_release(job); anvil_worker_job_release(job);
    pool_set_error(error, "out of memory copying native Project symbol query");
    return NULL;
  }
  job->project_usage_cap = spec->project_usage_cap;
  job->project_root = pool_strdup(spec->project_root);
  job->project_mixed_headers = spec->project_mixed_headers;
  job->project_scoped = spec->project_scoped;
  job->project_progress_files = spec->project_progress_files ? spec->project_progress_files : 64;
  job->project_publish_partial_snapshots = spec->project_publish_partial_snapshots;
  job->manifest_show_unsupported_files = spec->manifest_show_unsupported_files;
  job->manifest_snapshot = spec->manifest_snapshot;
  anvil_project_file_manifest_retain(job->manifest_snapshot);
  job->markdown_vault_shallow_bytes = spec->markdown_vault_shallow_bytes;
  job->previous_markdown_vault_snapshot = spec->previous_markdown_vault_snapshot;
  anvil_markdown_vault_snapshot_retain(job->previous_markdown_vault_snapshot);
  job->markdown_vault_snapshot_to_release = spec->markdown_vault_snapshot_to_release;
  anvil_markdown_vault_snapshot_retain(job->markdown_vault_snapshot_to_release);
  job->project_file_count = spec->project_file_count;
  if (job->project_file_count) {
    if (!spec->project_files || (size_t)job->project_file_count > SIZE_MAX / sizeof(*job->project_files)) {
      anvil_worker_job_release(job); anvil_worker_job_release(job);
      pool_set_error(error, "invalid native Project batch files");
      return NULL;
    }
    job->project_files = (AnvilWorkerProjectBatchFileSpec *)SDL_calloc(job->project_file_count, sizeof(*job->project_files));
    if (!job->project_files) {
      anvil_worker_job_release(job); anvil_worker_job_release(job);
      pool_set_error(error, "out of memory copying native Project batch files");
      return NULL;
    }
    for (uint32_t i = 0; i < job->project_file_count; i++) {
      const AnvilWorkerProjectBatchFileSpec *source = &spec->project_files[i];
      AnvilWorkerProjectBatchFileSpec *target = &job->project_files[i];
      size_t outline_len = source->outline_query ? (source->outline_query_len ? source->outline_query_len : strlen(source->outline_query)) : 0;
      size_t usage_len = source->usage_query ? (source->usage_query_len ? source->usage_query_len : strlen(source->usage_query)) : 0;
      if (outline_len > UINT32_MAX || usage_len > UINT32_MAX ||
          (source->outline_query && memchr(source->outline_query, '\0', outline_len)) ||
          (source->usage_query && memchr(source->usage_query, '\0', usage_len))) {
        anvil_worker_job_release(job); anvil_worker_job_release(job);
        pool_set_error(error, "invalid native Project batch query");
        return NULL;
      }
      target->path = pool_strdup(source->path);
      target->relpath = pool_strdup(source->relpath);
      target->fingerprint = pool_strdup(source->fingerprint);
      target->language = pool_strdup(source->language);
      target->outline_query = source->outline_query ? pool_memdup0(source->outline_query, outline_len) : NULL;
      target->outline_query_len = outline_len;
      target->usage_query = source->usage_query ? pool_memdup0(source->usage_query, usage_len) : NULL;
      target->usage_query_len = usage_len;
      target->parse_timeout_ms = source->parse_timeout_ms;
      target->query_timeout_ms = source->query_timeout_ms;
      target->match_limit = source->match_limit;
      target->max_captures = source->max_captures;
      target->usage_query_timeout_ms = source->usage_query_timeout_ms;
      target->usage_match_limit = source->usage_match_limit;
      target->usage_max_captures = source->usage_max_captures;
      target->max_file_bytes = source->max_file_bytes;
      if (!target->path || !target->language || !target->outline_query ||
          (source->relpath && !target->relpath) || (source->fingerprint && !target->fingerprint) ||
          (source->usage_query && !target->usage_query)) {
        anvil_worker_job_release(job); anvil_worker_job_release(job);
        pool_set_error(error, "out of memory copying native Project batch file");
        return NULL;
      }
    }
  }
  job->project_scan_path_count = spec->project_scan_path_count;
  if (job->project_scan_path_count) {
    job->project_scan_paths = (char **)SDL_calloc(job->project_scan_path_count, sizeof(*job->project_scan_paths));
    if (!job->project_scan_paths) goto project_run_copy_oom;
    for (uint32_t i = 0; i < job->project_scan_path_count; i++) {
      job->project_scan_paths[i] = pool_strdup(spec->project_scan_paths[i]);
      if (!job->project_scan_paths[i]) goto project_run_copy_oom;
    }
  }
  job->project_remove_path_count = spec->project_remove_path_count;
  if (job->project_remove_path_count) {
    job->project_remove_paths = (char **)SDL_calloc(job->project_remove_path_count, sizeof(*job->project_remove_paths));
    if (!job->project_remove_paths) goto project_run_copy_oom;
    for (uint32_t i = 0; i < job->project_remove_path_count; i++) {
      job->project_remove_paths[i] = pool_strdup(spec->project_remove_paths[i]);
      if (!job->project_remove_paths[i]) goto project_run_copy_oom;
    }
  }
  job->project_excluded_path_count = spec->project_excluded_path_count;
  if (job->project_excluded_path_count) {
    job->project_excluded_paths = (char **)SDL_calloc(job->project_excluded_path_count, sizeof(*job->project_excluded_paths));
    if (!job->project_excluded_paths) goto project_run_copy_oom;
    for (uint32_t i = 0; i < job->project_excluded_path_count; i++) {
      job->project_excluded_paths[i] = pool_strdup(spec->project_excluded_paths[i]);
      if (!job->project_excluded_paths[i]) goto project_run_copy_oom;
    }
  }
  job->project_language_count = spec->project_language_count;
  if (job->project_language_count) {
    job->project_languages = (AnvilWorkerProjectRunLanguageSpec *)SDL_calloc(job->project_language_count, sizeof(*job->project_languages));
    if (!job->project_languages) goto project_run_copy_oom;
    for (uint32_t i = 0; i < job->project_language_count; i++) {
      const AnvilWorkerProjectRunLanguageSpec *source = &spec->project_languages[i];
      AnvilWorkerProjectRunLanguageSpec *target = &job->project_languages[i];
      *target = *source;
      target->id = pool_strdup(source->id);
      target->grammar = pool_strdup(source->grammar);
      target->outline_query = source->outline_query ? pool_memdup0(source->outline_query,
        source->outline_query_len ? source->outline_query_len : strlen(source->outline_query)) : NULL;
      target->usage_query = source->usage_query ? pool_memdup0(source->usage_query,
        source->usage_query_len ? source->usage_query_len : strlen(source->usage_query)) : NULL;
      target->file_patterns = source->file_pattern_count
        ? (const char *const *)SDL_calloc(source->file_pattern_count, sizeof(*target->file_patterns)) : NULL;
      if (!target->id || !target->grammar || !target->outline_query ||
          (source->usage_query && !target->usage_query) || (source->file_pattern_count && !target->file_patterns)) goto project_run_copy_oom;
      for (uint32_t p = 0; p < source->file_pattern_count; p++) {
        ((char **)target->file_patterns)[p] = pool_strdup(source->file_patterns[p]);
        if (!target->file_patterns[p]) goto project_run_copy_oom;
      }
    }
  }
  if (!job->kind || (spec->value && !job->value) || (spec->path && !job->path) ||
      (spec->relpath && !job->relpath) || (spec->language && !job->language) || (spec->text && !job->text) ||
      (spec->outline_query && !job->outline_query) || (spec->usage_query && !job->usage_query) ||
      (spec->cancel_token && !job->cancel_token) || (spec->repository_root && !job->repository_root) ||
      (spec->status_text && !job->status_text) || (spec->numstat_text && !job->numstat_text) ||
      (spec->project_root && !job->project_root)) {
    anvil_worker_job_release(job);
    anvil_worker_job_release(job);
    pool_set_error(error, "out of memory copying worker job spec");
    return NULL;
  }
  goto project_run_copy_done;
project_run_copy_oom:
  anvil_worker_job_release(job);
  anvil_worker_job_release(job);
  pool_set_error(error, "out of memory copying native Project run spec");
  return NULL;
project_run_copy_done:

  /* Submission has completed all fallible copies. From this point the job may
   * own the caller's builder reference and will close it on every terminal
   * path, including cancellation before execution. */
  job->close_project_builder = spec->transfer_project_builder && job->project_builder != NULL;

  SDL_LockMutex(pool->queue_mutex);
  if (pool->terminate) {
    SDL_UnlockMutex(pool->queue_mutex);
    job->close_project_builder = false;
    anvil_worker_job_release(job);
    anvil_worker_job_release(job);
    pool_set_error(error, "worker pool is shutting down");
    return NULL;
  }
  job->id = ++pool->next_job_id;
  *pool->input_last = job;
  pool->input_last = &job->next;
  pool->submitted++;
  SDL_SignalCondition(pool->queue_cond);
  SDL_UnlockMutex(pool->queue_mutex);
  return job;
}

bool anvil_worker_pool_cancel(AnvilWorkerPool *pool, AnvilWorkerJob *job) {
  if (!job) return false;
  int status = SDL_GetAtomicInt(&job->status);
  if (status == ANVIL_WORKER_STATUS_COMPLETE || status == ANVIL_WORKER_STATUS_CANCELLED || status == ANVIL_WORKER_STATUS_FAILED) return false;
  anvil_shutdown_diag_log("native job cancellation requested job=%llu kind=%s status=%s",
    (unsigned long long)job->id, job->kind, anvil_worker_job_status_string(job));
  if (pool && anvil_shutdown_diag_enabled()) worker_diag_dump(pool);
  SDL_SetAtomicInt(&job->cancel, 1);
  return true;
}

AnvilWorkerResult *anvil_worker_pool_pop_result(AnvilWorkerPool *pool) {
  if (!pool || !pool->result_mutex) return NULL;
  SDL_LockMutex(pool->result_mutex);
  AnvilWorkerResult *result = pool->result_first;
  if (result) {
    pool->result_first = result->next;
    if (!pool->result_first) pool->result_last = &pool->result_first;
    result->next = NULL;
    if (pool->result_count > 0) pool->result_count--;
  }
  SDL_UnlockMutex(pool->result_mutex);
  return result;
}

void anvil_worker_result_free(AnvilWorkerResult *result) {
  if (!result) return;
  SDL_free(result->kind);
  SDL_free(result->type);
  SDL_free(result->value);
  SDL_free(result->error);
  SDL_free(result->first_skipped_path);
  SDL_free(result->first_skipped_reason);
  anvil_ts_project_snapshot_release(result->project_query_snapshot);
  SDL_free(result->project_query_indices);
  anvil_worker_treesitter_index_result_free(result->treesitter_index_result);
  anvil_ts_project_snapshot_release(result->project_snapshot);
  anvil_git_status_snapshot_release(result->git_status_snapshot);
  anvil_project_file_manifest_release(result->project_file_manifest);
  anvil_markdown_vault_snapshot_release(result->markdown_vault_snapshot);
  SDL_DestroySurface(result->image);
  SDL_free(result);
}

SDL_Surface *anvil_worker_result_steal_image(AnvilWorkerResult *result, int *covers_width, int *covers_height) {
  if (!result || !result->image) return NULL;
  SDL_Surface *out = result->image;
  result->image = NULL;
  *covers_width = result->image_covers_width;
  *covers_height = result->image_covers_height;
  return out;
}

AnvilWorkerTreeSitterIndexResult *anvil_worker_result_steal_treesitter_index_result(AnvilWorkerResult *result) {
  if (!result) return NULL;
  AnvilWorkerTreeSitterIndexResult *out = result->treesitter_index_result;
  result->treesitter_index_result = NULL;
  return out;
}

AnvilTSProjectSnapshot *anvil_worker_result_steal_project_snapshot(AnvilWorkerResult *result) {
  if (!result) return NULL;
  AnvilTSProjectSnapshot *out = result->project_snapshot;
  result->project_snapshot = NULL;
  return out;
}

AnvilGitStatusSnapshot *anvil_worker_result_steal_git_status_snapshot(AnvilWorkerResult *result) {
  if (!result) return NULL;
  AnvilGitStatusSnapshot *out = result->git_status_snapshot;
  result->git_status_snapshot = NULL;
  return out;
}

AnvilProjectFileManifestSnapshot *anvil_worker_result_steal_project_file_manifest(AnvilWorkerResult *result) {
  if (!result) return NULL;
  AnvilProjectFileManifestSnapshot *out = result->project_file_manifest;
  result->project_file_manifest = NULL;
  return out;
}

AnvilMarkdownVaultSnapshot *anvil_worker_result_steal_markdown_vault_snapshot(AnvilWorkerResult *result) {
  if (!result) return NULL;
  AnvilMarkdownVaultSnapshot *out = result->markdown_vault_snapshot;
  result->markdown_vault_snapshot = NULL;
  return out;
}

uint64_t anvil_worker_job_id(const AnvilWorkerJob *job) { return job ? job->id : 0; }
const char *anvil_worker_job_kind(const AnvilWorkerJob *job) { return job && job->kind ? job->kind : ""; }
bool anvil_worker_job_cancel_requested(const AnvilWorkerJob *job) { return job_cancelled(job); }

const char *anvil_worker_job_status_string(const AnvilWorkerJob *job) {
  switch (job ? SDL_GetAtomicInt((SDL_AtomicInt *)&job->status) : -1) {
    case ANVIL_WORKER_STATUS_QUEUED: return "queued";
    case ANVIL_WORKER_STATUS_RUNNING: return "running";
    case ANVIL_WORKER_STATUS_COMPLETE: return "complete";
    case ANVIL_WORKER_STATUS_CANCELLED: return "cancelled";
    case ANVIL_WORKER_STATUS_FAILED: return "failed";
    default: return "unknown";
  }
}

uint64_t anvil_worker_result_job_id(const AnvilWorkerResult *result) { return result ? result->job_id : 0; }
const char *anvil_worker_result_kind(const AnvilWorkerResult *result) { return result && result->kind ? result->kind : ""; }
const char *anvil_worker_result_type(const AnvilWorkerResult *result) { return result && result->type ? result->type : ""; }
const char *anvil_worker_result_value(const AnvilWorkerResult *result) { return result && result->value ? result->value : NULL; }
const char *anvil_worker_result_error(const AnvilWorkerResult *result) { return result && result->error ? result->error : NULL; }
int anvil_worker_result_index(const AnvilWorkerResult *result) { return result ? result->index : 0; }
bool anvil_worker_result_cancelled(const AnvilWorkerResult *result) { return result ? result->cancelled : false; }
uint32_t anvil_worker_result_files_completed(const AnvilWorkerResult *result) { return result ? result->files_completed : 0; }
uint32_t anvil_worker_result_files_skipped(const AnvilWorkerResult *result) { return result ? result->files_skipped : 0; }
uint32_t anvil_worker_result_invalid_text_files_skipped(const AnvilWorkerResult *result) { return result ? result->invalid_text_files_skipped : 0; }
uint32_t anvil_worker_result_io_files_skipped(const AnvilWorkerResult *result) { return result ? result->io_files_skipped : 0; }
uint32_t anvil_worker_result_parse_files_skipped(const AnvilWorkerResult *result) { return result ? result->parse_files_skipped : 0; }
const char *anvil_worker_result_first_skipped_path(const AnvilWorkerResult *result) { return result ? result->first_skipped_path : NULL; }
const char *anvil_worker_result_first_skipped_reason(const AnvilWorkerResult *result) { return result ? result->first_skipped_reason : NULL; }
uint32_t anvil_worker_result_files_reused(const AnvilWorkerResult *result) { return result ? result->files_reused : 0; }
uint32_t anvil_worker_result_symbols_found(const AnvilWorkerResult *result) { return result ? result->symbols_found : 0; }
uint32_t anvil_worker_result_usages_found(const AnvilWorkerResult *result) { return result ? result->usages_found : 0; }
bool anvil_worker_result_has_project_symbol_query(const AnvilWorkerResult *result) { return result && result->project_symbol_query; }
uint32_t anvil_worker_result_project_symbol_query_count(const AnvilWorkerResult *result) { return result ? result->project_query_count : 0; }
uint32_t anvil_worker_result_project_symbol_query_total(const AnvilWorkerResult *result) { return result ? result->project_query_total : 0; }
bool anvil_worker_result_project_symbol_query_has_more(const AnvilWorkerResult *result) { return result && result->project_query_has_more; }
double anvil_worker_result_project_symbol_query_ms(const AnvilWorkerResult *result) { return result ? result->project_query_ms : 0.0; }
bool anvil_worker_result_project_symbol_query_at(const AnvilWorkerResult *result, uint32_t index, AnvilTSProjectFileResult **file, uint32_t *file_symbol_index) {
  if (!result || !result->project_symbol_query || index >= result->project_query_count ||
      !result->project_query_snapshot || !result->project_query_indices) return false;
  return anvil_ts_project_snapshot_symbol_at(result->project_query_snapshot,
    result->project_query_indices[index], file, file_symbol_index);
}
double anvil_worker_result_batch_total_ms(const AnvilWorkerResult *result) { return result ? result->batch_total_ms : 0.0; }
double anvil_worker_result_batch_parse_ms(const AnvilWorkerResult *result) { return result ? result->batch_parse_ms : 0.0; }
double anvil_worker_result_batch_project_record_ms(const AnvilWorkerResult *result) { return result ? result->batch_project_record_ms : 0.0; }
double anvil_worker_result_project_builder_ms(const AnvilWorkerResult *result) { return result ? result->project_builder_ms : 0.0; }
double anvil_worker_result_project_snapshot_ms(const AnvilWorkerResult *result) { return result ? result->project_snapshot_ms : 0.0; }

uint64_t anvil_worker_pool_submitted_count(const AnvilWorkerPool *pool) {
  if (!pool) return 0;
  if (!pool->queue_mutex) return pool->submitted;
  SDL_LockMutex(pool->queue_mutex);
  uint64_t value = pool->submitted;
  SDL_UnlockMutex(pool->queue_mutex);
  return value;
}

uint64_t anvil_worker_pool_completed_count(const AnvilWorkerPool *pool) {
  if (!pool) return 0;
  if (!pool->result_mutex) return pool->completed;
  SDL_LockMutex(pool->result_mutex);
  uint64_t value = pool->completed;
  SDL_UnlockMutex(pool->result_mutex);
  return value;
}

uint64_t anvil_worker_pool_cancelled_count(const AnvilWorkerPool *pool) {
  if (!pool) return 0;
  if (!pool->result_mutex) return pool->cancelled;
  SDL_LockMutex(pool->result_mutex);
  uint64_t value = pool->cancelled;
  SDL_UnlockMutex(pool->result_mutex);
  return value;
}

uint64_t anvil_worker_pool_failed_count(const AnvilWorkerPool *pool) {
  if (!pool) return 0;
  if (!pool->result_mutex) return pool->failed;
  SDL_LockMutex(pool->result_mutex);
  uint64_t value = pool->failed;
  SDL_UnlockMutex(pool->result_mutex);
  return value;
}

uint64_t anvil_worker_pool_result_count(const AnvilWorkerPool *pool) {
  if (!pool) return 0;
  if (!pool->result_mutex) return pool->result_count;
  SDL_LockMutex(pool->result_mutex);
  uint64_t value = pool->result_count;
  SDL_UnlockMutex(pool->result_mutex);
  return value;
}

int anvil_worker_pool_worker_count(const AnvilWorkerPool *pool) { return pool ? pool->worker_count : 0; }
