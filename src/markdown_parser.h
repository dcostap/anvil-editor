#ifndef ANVIL_MARKDOWN_PARSER_H
#define ANVIL_MARKDOWN_PARSER_H

#include <stdbool.h>
#include <stdint.h>

#include <tree_sitter/api.h>

#include "treesitter/snapshot.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AnvilMarkdownTree AnvilMarkdownTree;
typedef bool (*AnvilMarkdownCancelCallback)(void *payload);

typedef struct AnvilMarkdownParserCache {
  TSParser *block_parser;
  TSParser *inline_parser;
} AnvilMarkdownParserCache;

void anvil_markdown_parser_cache_destroy(AnvilMarkdownParserCache *cache);

AnvilMarkdownTree *anvil_markdown_tree_parse(
  AnvilTSSnapshot *snapshot,
  uint32_t timeout_ms,
  AnvilMarkdownCancelCallback cancel_callback,
  void *cancel_payload,
  char **error
);
/* Parse only the block tree. The tree has no inline regions. */
AnvilMarkdownTree *anvil_markdown_tree_parse_blocks(
  AnvilTSSnapshot *snapshot,
  AnvilMarkdownCancelCallback cancel_callback,
  void *cancel_payload,
  char **error
);
AnvilMarkdownTree *anvil_markdown_tree_parse_incremental(
  AnvilTSSnapshot *snapshot,
  const AnvilMarkdownTree *previous,
  uint32_t timeout_ms,
  AnvilMarkdownCancelCallback cancel_callback,
  void *cancel_payload,
  char **error
);
AnvilMarkdownTree *anvil_markdown_tree_parse_incremental_cached(
  AnvilTSSnapshot *snapshot,
  const AnvilMarkdownTree *previous,
  AnvilMarkdownParserCache *cache,
  uint32_t timeout_ms,
  AnvilMarkdownCancelCallback cancel_callback,
  void *cancel_payload,
  char **error
);
void anvil_markdown_tree_free(AnvilMarkdownTree *tree);

const AnvilTSSnapshot *anvil_markdown_tree_snapshot(const AnvilMarkdownTree *tree);
TSTree *anvil_markdown_tree_block_tree(const AnvilMarkdownTree *tree);
uint32_t anvil_markdown_tree_inline_count(const AnvilMarkdownTree *tree);
/* Returns an owned tree in current source coordinates. Delete it after use. */
TSTree *anvil_markdown_tree_copy_inline_tree(const AnvilMarkdownTree *tree, uint32_t index);
/* Borrows the inline tree when its coordinates are unshifted; otherwise copies
 * into *owned_copy, which the caller must delete with ts_tree_delete. */
const TSTree *anvil_markdown_tree_borrow_inline_tree(
  const AnvilMarkdownTree *tree,
  uint32_t index,
  TSTree **owned_copy
);
TSRange anvil_markdown_tree_inline_source_range(const AnvilMarkdownTree *tree, uint32_t index);
bool anvil_markdown_tree_inline_was_reused(const AnvilMarkdownTree *tree, uint32_t index);
uint32_t anvil_markdown_tree_changed_range_count(const AnvilMarkdownTree *tree);
TSRange anvil_markdown_tree_changed_range(const AnvilMarkdownTree *tree, uint32_t index);
bool anvil_markdown_tree_was_incremental(const AnvilMarkdownTree *tree);
uint32_t anvil_markdown_tree_reused_inline_count(const AnvilMarkdownTree *tree);
uint64_t anvil_markdown_tree_block_parse_ms(const AnvilMarkdownTree *tree);
uint64_t anvil_markdown_tree_inline_parse_ms(const AnvilMarkdownTree *tree);
bool anvil_markdown_tree_input_edit(const AnvilMarkdownTree *tree, TSInputEdit *edit);

#ifdef __cplusplus
}
#endif

#endif
