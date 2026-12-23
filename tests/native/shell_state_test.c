#include "shell_state.h"
#include "shell_adoption.h"
#include "shell_launch.h"
#include <SDL3/SDL.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(cond, message) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", message); failures++; } } while (0)

static AnvilShellWindowState sample[] = {
  {3, -8, 40, 1200, 800, true, "C:\\Projects\\Front Project"},
  {1, 100, 120, 900, 700, false, NULL},
  {7, 30, 30, 640, 480, false, "D:\\x\\\xc3\xa9t\xc3\xa9"},
};

static AnvilShellProjectActivity activity[] = {
  {"C:\\Projects\\Front Project", 1760000000},
  {"D:\\x\\\xc3\xa9t\xc3\xa9", 1750000000},
};

static void loaded_projects(void) {
  char *background[] = {"C:\\Projects\\Background", "D:\\x\\\xc3\xa9t\xc3\xa9"};
  AnvilShellWindowState windows[] = {
    {3, 0, 0, 900, 700, false, "C:\\Projects\\Selected", background, 2},
    {7, 0, 0, 900, 700, false, "C:\\Projects\\Other"},
  };
  AnvilShellState state = {windows, 2, activity, 2}, decoded = {0};
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded), "loaded Projects did not round-trip");
  CHECK(decoded.count == 2 && decoded.windows[0].project_count == 2,
        "the Window lost its background Projects");
  if (decoded.count == 2) {
    CHECK(!strcmp(decoded.windows[0].path, "C:\\Projects\\Selected"), "Selected Project changed");
    CHECK(decoded.windows[1].project_count == 0, "background Projects moved to another Window");
    for (size_t i = 0; i < decoded.windows[0].project_count && i < 2; i++)
      CHECK(!strcmp(decoded.windows[0].projects[i], background[i]), "background Project path changed");
  }
  anvil_shell_state_free(&decoded);
  free(data);
  const char *old = "anvil-shell-windows 4\nwindow 1 0 0 10 10 0 3 abc\n";
  CHECK(anvil_shell_state_decode(old, strlen(old), &decoded) && decoded.count == 1 &&
        decoded.windows[0].project_count == 0 && !strcmp(decoded.windows[0].path, "abc"),
        "existing Selected Project state did not restore");
  anvil_shell_state_free(&decoded);
}

/* The Project Sidebar groups Projects by the last time the user worked in them. */
static void project_activity(void) {
  AnvilShellState state = {sample, 3, activity, 2}, decoded;
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded), "Project activity did not round-trip");
  CHECK(decoded.count == 3 && decoded.project_count == 2, "Project activity count changed");
  for (size_t i = 0; i < 2 && i < decoded.project_count; i++)
    CHECK(!strcmp(decoded.projects[i].path, activity[i].path) && decoded.projects[i].activity == activity[i].activity,
          "Project activity changed");
  anvil_shell_state_free(&decoded);
  free(data);
  /* The lines keep the Sidebar order, also for a Project without activity. */
  AnvilShellProjectActivity ordered[] = {{"C:\\Older", 1750000000}, {"C:\\Unused", 0}, {"C:\\Newer", 1760000000}};
  state = (AnvilShellState){sample, 3, ordered, 3};
  data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded) && decoded.project_count == 3,
        "A Project without activity lost its place");
  for (size_t i = 0; i < 3 && i < decoded.project_count; i++)
    CHECK(!strcmp(decoded.projects[i].path, ordered[i].path) && decoded.projects[i].activity == ordered[i].activity,
          "The saved Sidebar order changed");
  anvil_shell_state_free(&decoded);
  free(data);
  /* A file from before Project activity still restores its Windows. */
  const char *old = "anvil-shell-windows 2\nwindow 1 0 0 10 10 0 3 abc\n";
  CHECK(anvil_shell_state_decode(old, strlen(old), &decoded) && decoded.count == 1 && decoded.project_count == 0,
        "Window state without Project activity rejected");
  anvil_shell_state_free(&decoded);
}

/* Windows share a Sidebar width, but save their visibility independently. */
static void sidebar_layout(void) {
  AnvilShellWindowState windows[] = {sample[0], sample[1], sample[2]};
  windows[0].sidebar_hidden = true;
  windows[2].sidebar_hidden = true;
  AnvilShellState state = {windows, 3, NULL, 0, 320, 42}, decoded;
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded), "Sidebar layout did not round-trip");
  CHECK(decoded.count == 3 && decoded.sidebar_points == 320,
        "Sidebar layout changed");
  CHECK(decoded.last_window_id == 42, "Closed Window identities could be reused for another Window's folds");
  if (decoded.count == 3)
    CHECK(decoded.windows[0].sidebar_hidden && !decoded.windows[1].sidebar_hidden && decoded.windows[2].sidebar_hidden,
          "Windows lost their independent Sidebar visibility");
  anvil_shell_state_free(&decoded);
  free(data);
  /* A file from before the Sidebar layout keeps its Windows and uses the default layout. */
  const char *old = "anvil-shell-windows 3\nwindow 1 0 0 10 10 0 3 abc\nproject 5 3 abc\n";
  CHECK(anvil_shell_state_decode(old, strlen(old), &decoded) && decoded.count == 1 && decoded.project_count == 1 &&
            decoded.sidebar_points == 0 && !decoded.windows[0].sidebar_hidden,
        "Window state without a Sidebar layout rejected");
  anvil_shell_state_free(&decoded);
  /* Existing saved Windows retain their old shared visibility, including an empty Window. */
  const char *legacy[] = {
    "anvil-shell-windows 4\nsidebar 320 0\nwindow 1 0 0 10 10 0 3 abc\nwindow 2 0 0 10 10 0 0 \n",
    "anvil-shell-windows 5\nwindow 1 0 0 10 10 0 3 abc\nloaded 1 3 def\nwindow 2 0 0 10 10 0 0 \nsidebar 320 1\n",
  };
  for (size_t i = 0; i < SDL_arraysize(legacy); i++) {
    CHECK(anvil_shell_state_decode(legacy[i], strlen(legacy[i]), &decoded) && decoded.count == 2,
          "existing Sidebar layout did not load");
    if (decoded.count == 2)
      CHECK(decoded.sidebar_points == 320 && decoded.windows[0].sidebar_hidden == (i == 1) &&
            decoded.windows[1].sidebar_hidden == (i == 1), "existing Windows lost their Sidebar visibility");
    anvil_shell_state_free(&decoded);
  }
}

/* Alt Navigation stays on after a restart. A file without it, from before or with the mode off, keeps it off. */
static void alt_navigation(void) {
  for (int on = 0; on < 2; on++) {
    AnvilShellState state = {sample, 3, NULL, 0, 0, 0, on == 1}, decoded;
    size_t size = 0;
    char *data = anvil_shell_state_encode(&state, &size);
    CHECK(data && anvil_shell_state_decode(data, size, &decoded), "Alt Navigation state did not round-trip");
    CHECK(decoded.count == 3 && decoded.alt_navigation == (on == 1), "Alt Navigation state changed");
    anvil_shell_state_free(&decoded);
    free(data);
  }
  AnvilShellState decoded;
  const char *old = "anvil-shell-windows 7\nsequence 1\nwindow 1 0 0 10 10 0 0 3 abc\n";
  CHECK(anvil_shell_state_decode(old, strlen(old), &decoded) && decoded.count == 1 && !decoded.alt_navigation,
        "Window state without Alt Navigation rejected");
  anvil_shell_state_free(&decoded);
}

/* Reopen Closed Window restores a closed Window with its placement and Projects. Closed Windows never open at startup. */
static void closed_windows(void) {
  char *background[] = {"C:\\Projects\\Background"};
  AnvilShellWindowState closed[] = {
    {9, 50, 60, 1000, 700, true, "C:\\Projects\\Closed", background, 1, true},
    {4, 0, 0, 800, 600, false, NULL},
  };
  AnvilShellState state = {sample, 1, NULL, 0, 0, 0, false, closed, 2}, decoded;
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded), "closed Windows did not round-trip");
  CHECK(decoded.count == 1 && decoded.windows[0].id == 3 && decoded.windows[0].project_count == 0,
        "closed Windows changed the open Windows");
  CHECK(decoded.closed_count == 2, "closed Window count changed");
  CHECK(decoded.last_window_id == 9, "a closed Window's ID could be reused");
  if (decoded.closed_count == 2) {
    AnvilShellWindowState *newest = &decoded.closed[0];
    CHECK(newest->id == 9 && newest->x == 50 && newest->y == 60 && newest->w == 1000 && newest->h == 700 &&
          newest->maximized && newest->sidebar_hidden, "closed Window placement changed");
    CHECK(newest->path && !strcmp(newest->path, "C:\\Projects\\Closed") && newest->project_count == 1 &&
          !strcmp(newest->projects[0], background[0]), "closed Window lost its Projects");
    CHECK(decoded.closed[1].id == 4 && !decoded.closed[1].path, "closed Windows changed order");
  }
  anvil_shell_state_free(&decoded);
  free(data);
  AnvilShellWindowState many[ANVIL_SHELL_STATE_MAX_CLOSED + 1] = {0};
  for (size_t i = 0; i < SDL_arraysize(many); i++) many[i].id = (uint32_t)i + 10, many[i].w = many[i].h = 10;
  AnvilShellState too_many = {sample, 1, NULL, 0, 0, 0, false, many, SDL_arraysize(many)};
  CHECK(!anvil_shell_state_encode(&too_many, &size), "closed Window bound not enforced");
}

static void round_trip(void) {
  AnvilShellState state = {sample, 3}, decoded;
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data, "encode failed");
  CHECK(anvil_shell_state_decode(data, size, &decoded), "decode failed");
  CHECK(decoded.count == 3, "Window count changed");
  CHECK(decoded.last_window_id == 7, "The allocation sequence did not include the largest saved Window ID");
  for (size_t i = 0; i < 3 && i < decoded.count; i++) {
    AnvilShellWindowState *a = &sample[i], *b = &decoded.windows[i];
    CHECK(a->id == b->id, "Window id changed");
    CHECK(a->x == b->x && a->y == b->y && a->w == b->w && a->h == b->h && a->maximized == b->maximized,
          "Window placement changed");
    CHECK((!a->path && !b->path) || (a->path && b->path && !strcmp(a->path, b->path)), "Selected Project changed");
  }
  anvil_shell_state_free(&decoded);
  /* A write cut short restores nothing rather than a guess. */
  for (size_t cut = 1; cut < size; cut++)
    if (data[cut - 1] != '\n') {
      CHECK(!anvil_shell_state_decode(data, cut, &decoded), "partial file decoded");
      anvil_shell_state_free(&decoded);
    }
  free(data);
}

/* Snap keeps an unsnapped normal rectangle. Both rectangles must survive save, Close, and reload. */
static void screen_rectangles(void) {
  const char *saved = "anvil-shell-windows 9\n"
    "window 1 100 100 800 600 0 0 0 \n"
    "screen 1 -1920 40 960 1040\n"
    "closed 2 120 150 900 700 1 0 0 \n"
    "screen 2 2560 -1440 2560 1440\n";
  AnvilShellState state = {0}, decoded = {0};
  CHECK(anvil_shell_state_decode(saved, strlen(saved), &state), "visible placement did not load");
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  CHECK(data && anvil_shell_state_decode(data, size, &decoded), "visible placement did not round-trip");
  CHECK(decoded.count == 1 && decoded.closed_count == 1, "visible placement changed the Window lists");
  if (decoded.count == 1 && decoded.closed_count == 1) {
    AnvilShellWindowState *open = &decoded.windows[0], *closed = &decoded.closed[0];
    CHECK(open->x == 100 && open->y == 100 && open->w == 800 && open->h == 600 &&
          open->screen_x == -1920 && open->screen_y == 40 && open->screen_w == 960 && open->screen_h == 1040,
          "snapped Window lost its separate visible and normal rectangles");
    CHECK(closed->maximized && closed->screen_x == 2560 && closed->screen_y == -1440 &&
          closed->screen_w == 2560 && closed->screen_h == 1440 && closed->w == 900 && closed->h == 700,
          "closed maximized Window lost its screen or normal size");
  }
  free(data);
  anvil_shell_state_free(&state);
  anvil_shell_state_free(&decoded);
  const char *old = "anvil-shell-windows 8\nwindow 1 100 100 800 600 1 0 0 \n";
  CHECK(anvil_shell_state_decode(old, strlen(old), &decoded) && decoded.count == 1 &&
        !decoded.windows[0].screen_w && decoded.windows[0].maximized,
        "existing Window placement did not load");
  anvil_shell_state_free(&decoded);
}

static void rejects(void) {
  AnvilShellState decoded;
  const char *bad[] = {
    "anvil-shell-windows 1\nwindow 0 0 10 10 0 0 \n",
    "anvil-shell-windows 10\n",
    "anvil-shell-windows 9\nscreen 1 0 0 100 100\n",
    "anvil-shell-windows 9\nwindow 1 0 0 100 100 0 0 0 \nscreen 1 0 0 0 100\n",
    "anvil-shell-windows 9\nwindow 1 0 0 100 100 0 0 0 \nscreen 1 2147483647 0 100 100\n",
    "anvil-shell-windows 9\nwindow 1 0 0 100 100 0 0 0 \nscreen 1 0 0 100 100\nscreen 1 0 0 100 100\n",
    "anvil-shell-windows 7\nclosed 1 0 0 10 10 0 0 0 \n",
    "anvil-shell-windows 8\nwindow 1 0 0 10 10 0 0 0 \nclosed 1 0 0 10 10 0 0 0 \n",
    "anvil-shell-windows 8\nclosed 1 0 0 10 10 0 0 0 \nloaded 2 3 abc\n",
    "anvil-shell-windows 7\nsequence -1\n",
    "anvil-shell-windows 7\nsequence 2\nsequence 3\n",
    "anvil-shell-windows 7\nalt-navigation\nalt-navigation\n",
    "anvil-shell-windows 7\nalt-navigation 1\n",
    "anvil-shell-windows 6\nalt-navigation\n",
    "anvil-shell-windows 7\nsequence 2147483648\n",
    "anvil-shell-windows 7\nwindow 1 0 0 10 10 0 0 0 \nwindow 1 0 0 10 10 0 0 0 \n",
    "anvil-shell-windows 6\nwindow 1 0 0 10 10 0 2 0 \n",
    "anvil-shell-windows 6\nwindow 1 0 0 10 10 0 0 \n",
    "anvil-shell-windows 6\nsidebar 320 1\n",
    "anvil-shell-windows 6\nsidebar 0\n",
    "anvil-shell-windows 6\nsidebar 240\nsidebar 240\n",
    "anvil-shell-windows 5\nloaded 1 3 abc\n",
    "anvil-shell-windows 5\nwindow 1 0 0 10 10 0 3 abc\nloaded 2 3 def\n",
    "anvil-shell-windows 5\nwindow 1 0 0 10 10 0 3 abc\nloaded 1 0 \n",
    "anvil-shell-windows 4\nsidebar 0 0\n",
    "anvil-shell-windows 4\nsidebar 240 2\n",
    "anvil-shell-windows 4\nsidebar 240 0\nsidebar 240 0\n",
    "anvil-shell-windows 3\nsidebar 240 0\n",
    "anvil-shell-windows 3\nproject -1 3 abc\n",
    "anvil-shell-windows 3\nproject 5 0 \n",
    "anvil-shell-windows 2\nwindow 0 0 0 10 10 0 0 \n",
    "anvil-shell-windows 2\nwindow 1 0 0 0 10 0 0 \n",
    "anvil-shell-windows 2\nwindow 1 0 0 10 10 2 0 \n",
    "anvil-shell-windows 2\nwindow 1 0 0 10 10 0 5 abc\n",
    "anvil-shell-windows 2\nwindow 1 0 0 10 10 0 3 abc\ngarbage\n",
  };
  for (size_t i = 0; i < SDL_arraysize(bad); i++) {
    CHECK(!anvil_shell_state_decode(bad[i], strlen(bad[i]), &decoded), "malformed file decoded");
    anvil_shell_state_free(&decoded);
  }
  CHECK(anvil_shell_state_decode("anvil-shell-windows 2\n", 22, &decoded) && decoded.count == 0,
        "empty state rejected");
  anvil_shell_state_free(&decoded);
  AnvilShellWindowState many[ANVIL_SHELL_STATE_MAX_WINDOWS + 1] = {0};
  for (size_t i = 0; i < SDL_arraysize(many); i++) many[i].id = 1, many[i].w = many[i].h = 10;
  AnvilShellState too_many = {many, SDL_arraysize(many)};
  size_t size;
  CHECK(!anvil_shell_state_encode(&too_many, &size), "Window bound not enforced");
}

static void writer(void) {
  wchar_t dir[MAX_PATH], file[MAX_PATH];
  GetTempPathW(MAX_PATH, dir);
  _snwprintf(file, MAX_PATH, L"%lsanvil-shell-state-test-%lu.state", dir, GetCurrentProcessId());
  DeleteFileW(file);
  AnvilShellState decoded;
  CHECK(!anvil_shell_state_load(file, &decoded), "missing file loaded");
  CHECK(anvil_shell_state_writer_start(file), "writer did not start");
  size_t size;
  AnvilShellState first = {sample, 1}, last = {sample, 3};
  char *data = anvil_shell_state_encode(&first, &size);
  anvil_shell_state_submit(data, size);
  data = anvil_shell_state_encode(&last, &size);
  anvil_shell_state_submit(data, size);
  CHECK(anvil_shell_state_writer_stop(5000), "writer did not finish");
  CHECK(anvil_shell_state_load(file, &decoded) && decoded.count == 3, "latest state was not written");
  anvil_shell_state_free(&decoded);
  CHECK(anvil_shell_file_replace(file, "\0\0\0\0", 4), "test could not damage the state");
  CHECK(anvil_shell_state_load(file, &decoded) && decoded.count == 3, "a damaged state lost the Windows");
  anvil_shell_state_free(&decoded);
  DeleteFileW(file);
  CHECK(!anvil_shell_state_load(file, &decoded), "a missing state loaded its backup");
  wcscat(file, L".bak");
  DeleteFileW(file);
}

/* An adoption record names one Project process. A damaged record adopts nothing. */
static void adoption_records(void) {
  AnvilAdoptionRecord record = {4242, 0x01dc1234abcd5678ull, 9, "C:\\Projects\\R\xc3\xa9" "cord"}, decoded;
  size_t size = 0;
  char *data = anvil_adoption_encode(&record, &size);
  CHECK(data, "record encode failed");
  CHECK(data && anvil_adoption_decode(data, size, &decoded), "record decode failed");
  CHECK(decoded.pid == record.pid && decoded.created == record.created && decoded.window_id == record.window_id &&
        decoded.path && !strcmp(decoded.path, record.path), "record changed");
  anvil_adoption_free(&decoded);
  for (size_t cut = 0; data && cut < size; cut++) {
    CHECK(!anvil_adoption_decode(data, cut, &decoded), "partial record decoded");
    anvil_adoption_free(&decoded);
  }
  free(data);
  const char *bad[] = {
    "anvil-adoption 2\n1 1 1 1 a\n",
    "anvil-adoption 1\n0 1 1 1 a\n",
    "anvil-adoption 1\n1 1 1 0 \n",
    "anvil-adoption 1\n4294967296 1 1 1 a\n",
    "anvil-adoption 1\n1 1 1 1 ab\n",
    "anvil-adoption 1\n1 1 1 1 a\nextra",
  };
  for (size_t i = 0; i < SDL_arraysize(bad); i++) {
    CHECK(!anvil_adoption_decode(bad[i], strlen(bad[i]), &decoded), "malformed record decoded");
    anvil_adoption_free(&decoded);
  }
  AnvilAdoptionRecord empty = {1, 1, 1, NULL};
  CHECK(!anvil_adoption_encode(&empty, &size), "record without a Project encoded");
}

static bool run_wait(wchar_t *command, DWORD *exit_code) {
  STARTUPINFOW startup = {sizeof(startup)};
  PROCESS_INFORMATION process;
  if (!CreateProcessW(NULL, command, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &startup, &process))
    return false;
  WaitForSingleObject(process.hProcess, 10000);
  GetExitCodeProcess(process.hProcess, exit_code);
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  return true;
}

/* C:\Projects can be a link to D:\Projects. Both spellings of one install share one shell. */
static void linked_spellings(void) {
  wchar_t exe[MAX_PATH], dir[MAX_PATH], temp[MAX_PATH], link[MAX_PATH], linked_exe[MAX_PATH], command[MAX_PATH * 3];
  GetModuleFileNameW(NULL, exe, MAX_PATH);
  wcscpy(dir, exe);
  wchar_t *slash = wcsrchr(dir, L'\\');
  CHECK(slash, "test executable has no folder");
  if (!slash) return;
  *slash = 0;
  GetTempPathW(MAX_PATH, temp);
  _snwprintf(link, MAX_PATH, L"%lsanvil-shell-link-%lu", temp, GetCurrentProcessId());
  _snwprintf(linked_exe, MAX_PATH, L"%ls\\%ls", link, wcsrchr(exe, L'\\') + 1);
  _snwprintf(command, SDL_arraysize(command), L"cmd.exe /D /C mklink /J \"%ls\" \"%ls\" >NUL", link, dir);
  DWORD code = 1;
  CHECK(run_wait(command, &code) && code == 0, "could not create the folder link");
  if (code) return;
  CHECK(anvil_shell_launch_key(exe, dir) == anvil_shell_launch_key(linked_exe, link),
        "linked spelling has another shell key");
  /* A launcher started through the link checks the shell that runs from the resolved folder. */
  _snwprintf(command, SDL_arraysize(command), L"\"%ls\" identity %lu", linked_exe, GetCurrentProcessId());
  code = 1;
  CHECK(run_wait(command, &code), "could not start the test executable through the link");
  CHECK(code == 0, "linked spelling is not the same shell identity");
  /* Removes the link only, never the folder it points to. */
  CHECK(RemoveDirectoryW(link), "could not remove the folder link");
}

int main(int argc, char **argv) {
  loaded_projects();
  if (argc > 2 && !strcmp(argv[1], "identity"))
    return anvil_shell_same_identity(strtoul(argv[2], NULL, 10)) ? 0 : 1;
  round_trip();
  screen_rectangles();
  project_activity();
  sidebar_layout();
  alt_navigation();
  closed_windows();
  rejects();
  writer();
  adoption_records();
  linked_spellings();
  if (failures) return 1;
  printf("shell state: ok\n");
  return 0;
}
