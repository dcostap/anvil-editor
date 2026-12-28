#ifndef ANVIL_TERMINAL_MODEL_H
#define ANVIL_TERMINAL_MODEL_H
#include <windows.h>
#include <ghostty/vt.h>
extern const GhosttyAllocator terminal_allocator;
/* Read on the model's owner thread. The owner must outlive all its allocations. */
typedef struct { uint64_t bytes, peak_bytes, objects; } AnvilTerminalMemory;
GhosttyAllocator anvil_terminal_allocator(AnvilTerminalMemory *memory);
/* Bound parser continuation and the complete encoded checkpoint independently. */
#define ANVIL_TERMINAL_CONTINUATION_LIMIT (65u * 1024u * 1024u)
#define ANVIL_TERMINAL_SNAPSHOT_LIMIT (128u * 1024u * 1024u)
#define ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT (8u * 1024u * 1024u)
bool anvil_terminal_model_options(GhosttyTerminal model, const size_t *scrollback_lines);
bool anvil_terminal_model_new(GhosttyTerminal *model, uint16_t cols, uint16_t rows,
                              uint32_t cell_width, uint32_t cell_height,
                              const size_t *scrollback_lines, const GhosttyAllocator *allocator);

/* Caller holds the model lock. Free the result with free(). */
bool anvil_terminal_snapshot_encode(GhosttyTerminal model, uint8_t **bytes, size_t *length);
/* Decode through FINISH. Reject trailing bytes. The caller owns the model. */
bool anvil_terminal_snapshot_decode(const uint8_t *bytes, size_t length, GhosttyTerminal *model);
/* Prepare an owned plain encoding; trim a copy, never the live model.
   A large active screen or continuation can fail.
   The caller frees the decoded copy, if requested. */
bool anvil_terminal_disk_snapshot_prepare(uint8_t **bytes, size_t *length, GhosttyTerminal *decoded);
/* The plain text of the screen and its scrollback, one line for each row. Free the text with free(). */
bool anvil_terminal_model_text(GhosttyTerminal model, uint8_t **text, size_t *length);
/* The same text from screen row `first_row` on, with each wrapped line joined again. */
bool anvil_terminal_model_lines(GhosttyTerminal model, size_t first_row, uint8_t **text, size_t *length);
#endif
