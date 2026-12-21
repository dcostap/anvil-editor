#include "project_sidebar_scan.h"
#include "terminal_host.h"
#include "process_identity.h"
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(c)                                                                                   \
  do {                                                                                             \
    if (!(c)) {                                                                                    \
      fprintf(stderr, "FAIL: %s\n", #c);                                                           \
      exit(1);                                                                                     \
    }                                                                                              \
  } while (0)
bool anvil_terminal_id_valid(const char *id) {
  return strlen(id) == 32 && strspn(id, "0123456789abcdef") == 32;
}
static wchar_t *resolve(const char *path) {
  int n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  wchar_t *w = malloc(n * sizeof(*w));
  if (w)
    MultiByteToWideChar(CP_UTF8, 0, path, -1, w, n);
  return w;
}
int main(void) {
  CHECK(SDL_Init(SDL_INIT_EVENTS));
  char root[MAX_PATH], dir[MAX_PATH + 40], path[MAX_PATH + 100];
  CHECK(GetTempPathA(sizeof(root), root));
  snprintf(dir, sizeof(dir), "%sanvil-sidebar-scan-%lu", root, GetCurrentProcessId());
  CHECK(CreateDirectoryA(dir, NULL));
  for (char *p = dir; *p; p++)
    if (*p == '\\')
      *p = '/';
  snprintf(path, sizeof(path), "%s/terminal-sessions", dir);
  CHECK(CreateDirectoryA(path, NULL));
  for (unsigned i = 0; i < 32; i++) {
    snprintf(path, sizeof(path), "%s/terminal-sessions/%032x.lua", dir, i);
    FILE *f = fopen(path, "wb");
    CHECK(f);
    fputs("local garbage = {}; for i=1,390 do garbage[i]='", f);
    for (int j = 0; j < 6500; j++)
      fputc('x', f);
    /* Session 0 ran in a host whose ID now names the System process, which Anvil cannot open. */
    fprintf(f,
            "'..i end; return "
            "{version=1,session_id='%032x',project_path='%s',host_creation_time='0000000000000001',"
            "status='%s',host_pid=%d,cwd='%s',shell='fixture',title='Session %u',activity=%u}",
            i, dir, i ? "exited" : "running", i ? 1 : 4, dir, i, 1700000000u + i);
    fclose(f);
  }
  /* A closed Pane keeps its Terminal for Reopen, not as a lost Sidebar row. */
  snprintf(path, sizeof(path), "%s/terminal-sessions/%032x.closed", dir, 31);
  FILE *closed = fopen(path, "wb");
  CHECK(closed);
  fclose(closed);
  char source[32768];
  size_t used = 0;
  source[used++] = '{';
  for (int i = 0; i < 260; i++)
    used +=
        snprintf(source + used, sizeof(source) - used, "'%s%s%d',", dir, i ? "/Recent-" : "/", i);
  strcpy(source + used, "}");
  /* The source is larger than the list. The known runtime must also survive. */
  AnvilSidebarModel known = {0};
  const char *known_path = dir;
  CHECK(anvil_sidebar_merge_recents(&known, &known_path, 1));
  anvil_sidebar_set_runtime(&known, known.projects[0], 1, 1, 1, ANVIL_SIDEBAR_READY, true, false,
                            false);
  AnvilSidebarScan *job = anvil_sidebar_scan_start(dir, source, &known, resolve, false);
  CHECK(job);
  Uint64 deadline = SDL_GetTicks() + 10000;
  while (!anvil_sidebar_scan_done(job) && SDL_GetTicks() < deadline)
    SDL_Delay(1);
  CHECK(anvil_sidebar_scan_done(job));
  bool limited = true;
  const AnvilSidebarModel *result = anvil_sidebar_scan_result(job, &limited);
  CHECK(result && result->count == 256 && !limited);
  AnvilSidebarProject *project = anvil_sidebar_find(result, dir);
  CHECK(project && project->terminal_count == 31);
  /* The host's live title and last activity, not its shell command. */
  CHECK(!strcmp(project->terminals[3].title, "Session 3"));
  CHECK(project->terminals[3].activity == 1700000003);
  bool lost = false;
  for (unsigned i = 0; i < project->terminal_count; i++)
    if (!strcmp(project->terminals[i].title, "Session 0"))
      lost = project->terminals[i].state == ANVIL_SIDEBAR_TERMINAL_LOST;
  CHECK(lost);
  CHECK(anvil_sidebar_find(result, strcat(strcpy(path, dir), "/Recent-1")));
  CHECK(!anvil_sidebar_find(result, strcat(strcpy(path, dir), "/Recent-259")));
  anvil_sidebar_scan_free(job);
  anvil_sidebar_destroy(&known);
  snprintf(path, sizeof(path), "%s/terminal-sessions/%032x.closed", dir, 31);
  DeleteFileA(path);
  for (unsigned i = 0; i < 32; i++) {
    snprintf(path, sizeof(path), "%s/terminal-sessions/%032x.lua", dir, i);
    DeleteFileA(path);
  }
  snprintf(path, sizeof(path), "%s/terminal-sessions", dir);
  RemoveDirectoryA(path);
  RemoveDirectoryA(dir);
  SDL_Quit();
  puts("PASS newest paths, live titles, activity, and independent bounded record decodes");
  return 0;
}
