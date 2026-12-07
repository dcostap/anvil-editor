#include "git_status_index.h"

#include <SDL3/SDL.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #expr); return 1; } } while (0)

static bool write_file(const char *path) {
  FILE *file = fopen(path, "wb");
  if (!file) return false;
  fclose(file);
  return true;
}

static bool make_tree(const char *root, const char *const *paths) {
  char path[700];
  if (!SDL_CreateDirectory(root)) return false;
  for (; *paths; paths++) {
    size_t len = strlen(*paths);
    SDL_snprintf(path, sizeof(path), "%s/%s", root, *paths);
    if ((*paths)[len - 1] == '/' ? !SDL_CreateDirectory(path) : !write_file(path)) return false;
  }
  return true;
}

static void remove_tree(const char *root, const char *const *paths) {
  char path[700];
  size_t count = 0;
  while (paths[count]) count++;
  while (count--) {
    SDL_snprintf(path, sizeof(path), "%s/%s", root, paths[count]);
    SDL_RemovePath(path);
  }
  SDL_RemovePath(root);
}

static int cancel_checks;
static bool cancel_after_first(void *userdata) {
  (void)userdata;
  cancel_checks++;
  return cancel_checks > 1;
}

int main(void) {
  CHECK(SDL_Init(0));

  static const char status[] =
    " M src/app.lua\0"
    "A  src/new.lua\0"
    "!! build/\0"
    "?? scratch/\0"
    "R  src/renamed.lua\0src/old.lua\0"
    "UU conflict.lua\0"
    " M src/conflict/modified.lua\0"
    "UU src/conflict/unmerged.lua\0"
    "!! ignored/cache/\0";
  static const char numstat[] =
    "5\t2\tsrc/app.lua\0"
    "1\t0\tsrc/new.lua\0"
    "3\t4\t\0src/old.lua\0src/renamed.lua\0";
  AnvilGitStatusBuildSpec spec = {
    .repository_root = "C:/repo",
    .status_text = status,
    .status_text_len = sizeof(status) - 1,
    .numstat_text = numstat,
    .numstat_text_len = sizeof(numstat) - 1,
    .case_insensitive_paths = true,
  };
  char *error = NULL;
  AnvilGitStatusSnapshot *snapshot = anvil_git_status_snapshot_build(&spec, &error);
  CHECK(snapshot != NULL);
  CHECK(error == NULL);

  AnvilGitStatusLookup lookup;
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "SRC/APP.LUA", strlen("SRC/APP.LUA"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_MODIFIED);
  CHECK(lookup.has_numstat && lookup.additions == 5 && lookup.deletions == 2);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "src", strlen("src"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNMERGED);
  CHECK(lookup.has_numstat && lookup.additions == 9 && lookup.deletions == 6);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "build/cache/object.o", strlen("build/cache/object.o"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "scratch/new/note.md", strlen("scratch/new/note.md"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNTRACKED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "src/renamed.lua", strlen("src/renamed.lua"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_RENAMED);
  CHECK(lookup.has_numstat && lookup.additions == 3 && lookup.deletions == 4);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "conflict.lua", strlen("conflict.lua"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNMERGED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "src/conflict", strlen("src/conflict"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNMERGED);
  CHECK(!anvil_git_status_snapshot_lookup(snapshot, "ignored", strlen("ignored"), true, &lookup));
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "ignored/cache/file.txt", strlen("ignored/cache/file.txt"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "", 0, true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNMERGED);
  CHECK(lookup.has_numstat && lookup.additions == 9 && lookup.deletions == 6);

  AnvilGitStatusSummary summary;
  anvil_git_status_snapshot_summary(snapshot, &summary);
  CHECK(summary.status_records == 9);
  CHECK(summary.numstat_records == 3);
  CHECK(summary.subtree_summaries == 3);
  CHECK(summary.parent_edges > 0);
  CHECK(summary.entry_count >= 7);

  anvil_git_status_snapshot_retain(snapshot);
  anvil_git_status_snapshot_release(snapshot);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "src/app.lua", strlen("src/app.lua"), false, &lookup));
  anvil_git_status_snapshot_release(snapshot);

  /* Git can collapse untracked files while listing ignored paths inside them. */
  static const char nested_ignored[] =
    "?? scratch/\0"
    "!! scratch/cache.tmp\0"
    "!! scratch/cache/\0";
  spec.status_text = nested_ignored;
  spec.status_text_len = sizeof(nested_ignored) - 1;
  spec.numstat_text = NULL;
  spec.numstat_text_len = 0;
  snapshot = anvil_git_status_snapshot_build(&spec, &error);
  CHECK(snapshot != NULL);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "scratch/cache.tmp", strlen("scratch/cache.tmp"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "scratch/cache", strlen("scratch/cache"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "scratch/cache/deep/file.tmp", strlen("scratch/cache/deep/file.tmp"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "scratch/new.txt", strlen("scratch/new.txt"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_UNTRACKED);
  anvil_git_status_snapshot_release(snapshot);

  static const char malformed[] =
    " M ../escape.lua\0"
    " M /absolute.lua\0"
    " M safe.lua\0";
  spec.status_text = malformed;
  spec.status_text_len = sizeof(malformed) - 1;
  spec.numstat_text = NULL;
  spec.numstat_text_len = 0;
  snapshot = anvil_git_status_snapshot_build(&spec, &error);
  CHECK(snapshot != NULL);
  anvil_git_status_snapshot_summary(snapshot, &summary);
  CHECK(summary.status_records == 1);
  CHECK(summary.rejected_records == 2);
  CHECK(!anvil_git_status_snapshot_lookup(snapshot, "../escape.lua", strlen("../escape.lua"), false, &lookup));
  anvil_git_status_snapshot_release(snapshot);

  /* `--ignored=matching` lists the contents of a folder that holds only ignored paths.
     The snapshot reads such folders and reports them as ignored, like the default mode. */
  static const char *const tree[] = {
    "cache/", "cache/.gitignore", "cache/data.bin", "cache/v1/", "cache/v1/blob",
    "outer/", "outer/inner/", "outer/inner/a.tmp",
    "mixed/", "mixed/keep.c", "mixed/a.log",
    NULL,
  };
  static const char matching[] =
    "!! cache/.gitignore\0"
    "!! cache/data.bin\0"
    "!! cache/v1/\0"
    "!! outer/inner/a.tmp\0"
    "!! mixed/a.log\0";
  char tree_root[256];
  SDL_snprintf(tree_root, sizeof(tree_root), "git-status-test-%llu", (unsigned long long)SDL_GetTicksNS());
  CHECK(make_tree(tree_root, tree));
  spec.repository_root = tree_root;
  spec.status_text = matching;
  spec.status_text_len = sizeof(matching) - 1;
  snapshot = anvil_git_status_snapshot_build(&spec, &error);
  remove_tree(tree_root, tree);
  CHECK(snapshot != NULL);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "cache", strlen("cache"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "outer/inner", strlen("outer/inner"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "OUTER", strlen("OUTER"), true, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  CHECK(!anvil_git_status_snapshot_lookup(snapshot, "mixed", strlen("mixed"), true, &lookup));
  CHECK(!anvil_git_status_snapshot_lookup(snapshot, "mixed/keep.c", strlen("mixed/keep.c"), false, &lookup));
  CHECK(anvil_git_status_snapshot_lookup(snapshot, "mixed/a.log", strlen("mixed/a.log"), false, &lookup));
  CHECK(lookup.kind == ANVIL_GIT_STATUS_IGNORED);
  anvil_git_status_snapshot_release(snapshot);
  spec.repository_root = "C:/repo";

  cancel_checks = 0;
  spec.status_text = status;
  spec.status_text_len = sizeof(status) - 1;
  spec.cancelled = cancel_after_first;
  spec.cancel_userdata = NULL;
  snapshot = anvil_git_status_snapshot_build(&spec, &error);
  CHECK(snapshot == NULL);
  CHECK(error && strcmp(error, "cancelled") == 0);
  SDL_free(error);

  SDL_Quit();
  return 0;
}
