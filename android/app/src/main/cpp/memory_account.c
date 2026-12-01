#include "memory_stats.h"

/* The Companion uses the shared parser without the desktop memory reporter. */
void anvil_memory_account(AnvilMemoryCategory category, int64_t bytes, int64_t objects) {
  (void)category;
  (void)bytes;
  (void)objects;
}
