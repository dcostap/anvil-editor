#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "terminal_host.h"
#include "conpty.h"
#include "terminal_model.h"
#include "terminal_snapshot.h"
#include "session_end.h"
#include "terminal_recovery.h"
#include "process_identity.h"
#include <winternl.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>

#define CLIENT_QUEUE_LIMIT (8u * 1024u * 1024u)
#define CLIENT_STALL_TIMEOUT_MS 10000u
/* One Controller and the Viewers. Control connections also take a slot for a moment. */
#define MAX_CLIENTS 8
/* A running host answers at once. A new host answers after it starts its shell,
   which takes seconds when the machine stalls. */
#define CONNECT_TIMEOUT_MS 5000u
#define LAUNCH_TIMEOUT_MS 30000u
#define ORPHAN_GRACE_MS (10u * 60u * 1000u)
/* The longest agent status text the registry keeps, in bytes. Program status messages can be 2048 bytes. */
#define ANVIL_TERMINAL_AGENT_TEXT_MAX 256
#define AGENT_MESSAGE_MAX 2048

typedef struct HostRecord {
  struct HostRecord *next;
  uint32_t length;
  uint16_t type;
  uint8_t bytes[];
} HostRecord;

/* One program status record (OSC 7501). An empty state means no record. */
typedef struct {
  char state[8], kind[16], app[32], message[ANVIL_TERMINAL_AGENT_TEXT_MAX + 1];
  int64_t since;
} AgentRecord;

typedef struct TerminalHost TerminalHost;

/* One connected Client. Its reader thread does the handshake and reads its messages; its writer thread sends
   its queue. The monitor reaps the slot after `stop`. Fields other than the threads change under the host lock. */
typedef struct {
  TerminalHost *host;
  AnvilIPCPipe pipe;
  HostRecord *head, *tail;
  /* Queued bytes. A snapshot may exceed the queue limit by its own length (`allowance`). */
  size_t queued, allowance;
  uint64_t writer_progress;
  volatile LONG stop;
  /* A local Client runs on this PC and sends a HELLO without a name. */
  bool used, attached, controller, view_only, local, status_pending;
  /* Changes with each connection in this slot, so late output and replies skip a new Client. */
  uint32_t epoch;
  uint32_t id, pid;
  char pane[33];
  HANDLE reader, writer;
  char name[ANVIL_TERMINAL_NAME_LENGTH];
} HostClient;

struct TerminalHost {
  AnvilConPTY pty;
  GhosttyTerminal model;
  AnvilTerminalSize size;
  /* The lock guards the model and the Clients. The input lock orders writes to the shell with control changes,
     so a late keystroke of an old Controller cannot reach the program. Take the input lock first. */
  CRITICAL_SECTION lock, input_lock;
  CONDITION_VARIABLE ready, space;
  HostClient clients[MAX_CLIENTS];
  /* A final local control connection can reuse the slot of the connection it just closed. */
  struct { uint32_t id, pid; char pane[33]; } departed[MAX_CLIENTS];
  /* The controlling slot or -1, and the control generation. Each grant makes a new generation. */
  int controller;
  uint32_t generation;
  uint32_t last_client_id;
  char computer[ANVIL_TERMINAL_NAME_LENGTH];
  HANDLE listen;
  bool busy, status_pending;
  volatile LONG backpressured, registry_requested, registry_failed;
  volatile LONG stop, reader_stop, reader_done;
  volatile LONG64 last_output, exit_sent_ms, last_input;
  HANDLE reader, console_close;
  const char *id, *pipe_name, *project, *shell, *cwd;
  /* The owning Project after a move. The client thread sets next_project under lock; the monitor applies it. */
  char moved_project[32768], next_project[32768];
  volatile LONG project_requested;
  char log_path[32768], record_path[32768], snapshot_path[32768];
  char last_cwd[32768], interrupted_command[16384], agent_report_path[32768];
  /* The busy child that interrupted_command came from. An agent report names it. */
  DWORD interrupted_pid;
  FILETIME interrupted_created;
  /* Recovery is separate from live state: sign-out can end Pi, then be canceled.
     Keep that interrupted command until it is still live or the user starts another command. */
  struct {
    AnvilTerminalRecovery saved;
    char agent_created[ANVIL_PROCESS_TIME_LENGTH + 1];
    unsigned long session_generation, command_generation;
    unsigned long resume_generation, resume_session_generation;
    DWORD resume_pid;
    HANDLE claim;
    char claim_name[64];
    bool held, starting, resuming, resume_ended;
    /* Pi's own process. Its exit code tells a quit from a crash; a resume command hides it from the shell. */
    HANDLE agent;
    char agent_watched[ANVIL_PROCESS_TIME_LENGTH + 1];
    /* This Pi showed its TUI, unlike `pi -p`. */
    bool agent_tui;
    /* Pi ended without a quit. The recovery copy waits, as after a restart, until Pi resumes or another command runs. */
    bool stopped;
  } recovery;
  unsigned long command_generation;
  /* The last older process that named the shell's reused ID as its parent. It is logged once. */
  DWORD ignored_child_pid;
  bool explicit_close, shell_ended;
  bool snapshot_frozen, shell_interrupted;
  bool prepared;
  uint64_t prepared_deadline;
  volatile LONG activate_requested;
  /* The live title the Project Sidebar shows, and the last activity in Unix seconds. */
  char title[1024];
  int64_t activity;
  uint64_t snapshot_at, snapshot_revision;
  volatile LONG64 model_revision;
  /* Shell integration: the nonce that authenticates the shell's OSC 133 marks,
     whether a command runs between its C and D marks, and the reader's OSC scanner. */
  char nonce[33];
  volatile LONG command_running;
  /* The token of an `anvil` request, and the Client that asked. */
  volatile LONG editor_request;
  int editor_client;
  uint32_t editor_epoch;
  int64_t command_started, command_finished;
  int command_exit;
  /* The line the shell submitted for the running command. Revival types it at the new prompt. */
  char interrupted_input[4096];
  int mark_state;
  size_t mark_length;
  bool mark_overflow;
  char mark[4096];
  /* An agent's program status: the root record and the step and model that Anvil's Pi extension sends.
     The reader thread changes them under lock; the monitor writes them to the registry. */
  AgentRecord agent, step;
  char agent_model[ANVIL_TERMINAL_AGENT_TEXT_MAX + 1];
  bool agent_messaged;
  volatile LONG agent_revision;
};

static wchar_t *wide_string(const char *text) {
  int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, NULL, 0);
  wchar_t *wide = count > 0 ? malloc(count * sizeof(wchar_t)) : NULL;
  if (wide) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, wide, count);
  return wide;
}

static void host_log(TerminalHost *host, const char *format, ...) {
  char text[1024];
  va_list args; va_start(args, format); vsnprintf(text, sizeof(text), format, args); va_end(args);
  wchar_t *path = wide_string(host->log_path);
  FILE *file = path ? _wfopen(path, L"ab") : NULL;
  free(path);
  if (!file) return;
  SYSTEMTIME time; GetLocalTime(&time);
  fprintf(file, "%04u-%02u-%02u %02u:%02u:%02u.%03u pid=%lu %s\n",
    time.wYear, time.wMonth, time.wDay, time.wHour, time.wMinute, time.wSecond,
    time.wMilliseconds, (unsigned long)GetCurrentProcessId(), text);
  fclose(file);
}

static bool random_bytes(uint8_t *bytes, ULONG count) {
  typedef BOOLEAN (WINAPI *RandomFunction)(void *, ULONG);
  HMODULE library = LoadLibraryW(L"advapi32.dll");
  RandomFunction random_function = library ? (RandomFunction)GetProcAddress(library, "SystemFunction036") : NULL;
  bool ok = random_function && random_function(bytes, count);
  if (library) FreeLibrary(library);
  return ok;
}

bool anvil_terminal_id_valid(const char *id) {
  if (!id || strlen(id) != ANVIL_TERMINAL_ID_LENGTH) return false;
  for (size_t i = 0; i < ANVIL_TERMINAL_ID_LENGTH; i++)
    if (!((id[i] >= '0' && id[i] <= '9') || (id[i] >= 'a' && id[i] <= 'f'))) return false;
  return true;
}

/* Registry strings use Lua decimal escapes, including quotes and backslashes. */
static void registry_string(FILE *file, const char *key, const char *text) {
  fprintf(file, "  %s = \"", key);
  for (const unsigned char *p = (const unsigned char *)text; *p; p++) {
    if (*p < 32 || *p == 127 || *p == '"' || *p == '\\') fprintf(file, "\\%03u", *p);
    else fputc(*p, file);
  }
  fputs("\",\n", file);
}

static HANDLE registry_lock(const char *id) {
  char name[96]; snprintf(name, sizeof(name), "Local\\AnvilTerminalRecord-%s", id);
  HANDLE mutex = CreateMutexA(NULL, FALSE, name);
  DWORD waited = mutex ? WaitForSingleObject(mutex, 5000) : WAIT_FAILED;
  if (waited == WAIT_OBJECT_0 || waited == WAIT_ABANDONED) return mutex;
  if (mutex) CloseHandle(mutex);
  return NULL;
}

static bool registry_host_live(TerminalHost *host) {
  wchar_t *path = wide_string(host->record_path);
  FILE *file = path ? _wfopen(path, L"rb") : NULL; free(path);
  if (!file) return false;
  char text[65536]; size_t count = fread(text, 1, sizeof(text) - 1, file); fclose(file); text[count] = 0;
  char *pid_field = strstr(text, "host_pid = "), *time_field = strstr(text, "host_creation_time = \"");
  unsigned long pid = 0; unsigned long long expected = 0;
  if (!pid_field || !time_field || sscanf(pid_field, "host_pid = %lu", &pid) != 1 ||
      sscanf(time_field, "host_creation_time = \"%llx", &expected) != 1) return true;
  char wanted[17]; snprintf(wanted, sizeof(wanted), "%016llx", expected);
  DWORD error;
  HANDLE process = anvil_process_open(pid, wanted, &error);
  if (process) CloseHandle(process);
  else if (error != ERROR_PROCESS_ABORTED)
    host_log(host, "revival: cannot verify previous host pid=%lu Windows error=%lu", pid, (unsigned long)error);
  return error != ERROR_PROCESS_ABORTED;
}

static char *read_text_at(const char *path, size_t limit, FILETIME *written) {
  wchar_t *wide = wide_string(path);
  HANDLE file = wide ? CreateFileW(wide, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
    NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL) : INVALID_HANDLE_VALUE;
  free(wide);
  if (file == INVALID_HANDLE_VALUE) return NULL;
  LARGE_INTEGER size;
  char *text = NULL;
  if ((!written || GetFileTime(file, NULL, NULL, written)) &&
      GetFileSizeEx(file, &size) && size.QuadPart >= 0 && (uint64_t)size.QuadPart < limit) {
    text = malloc((size_t)size.QuadPart + 1);
    DWORD got = 0;
    if (text && ReadFile(file, text, (DWORD)size.QuadPart, &got, NULL) && got == size.QuadPart && !memchr(text, 0, got))
      text[got] = 0;
    else { free(text); text = NULL; }
  }
  CloseHandle(file);
  return text;
}

static char *read_text(const char *path, size_t limit) { return read_text_at(path, limit, NULL); }

/* A report stays on disk after Pi exits. Its PID (or launcher's PID) can later name
   another child of this same shell. Only a report written during this command counts. */
static bool live_agent_matches(const TerminalHost *host, const char *report, const FILETIME *written) {
  const FILETIME *created = &host->interrupted_created;
  return report && (created->dwLowDateTime || created->dwHighDateTime) &&
    CompareFileTime(created, written) <= 0 && anvil_terminal_agent_matches(report, host->interrupted_pid);
}

/* A shell cannot exit by itself while Pi runs in it. A program such as a PowerShell Store update ended it. */
static bool pi_outlived_shell(const TerminalHost *host) {
  if (!host->interrupted_pid || host->recovery.saved.pid != host->interrupted_pid || !host->recovery.saved.agent[0])
    return false;
  char created[ANVIL_PROCESS_TIME_LENGTH + 1];
  DWORD error;
  snprintf(created, sizeof(created), "%08lx%08lx", host->interrupted_created.dwHighDateTime,
    host->interrupted_created.dwLowDateTime);
  HANDLE process = anvil_process_open(host->interrupted_pid, created, &error);
  if (!process) return false;
  bool running = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
  CloseHandle(process);
  return running;
}

/* Ownership is about Pi itself, not the host or a launcher that can outlive it. */
static void save_agent(TerminalHost *host, const char *report, const FILETIME *written) {
  if (!live_agent_matches(host, report, written)) return;
  if (host->recovery.agent_created[0] && !strcmp(host->recovery.saved.agent, report)) return;
  strcpy(host->recovery.saved.agent, report);
  host->recovery.agent_created[0] = 0;
  DWORD pid;
  if (sscanf(report, "pid=%lu", &pid) != 1) return;
  FILETIME created = host->interrupted_created;
  if (pid != host->interrupted_pid) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    FILETIME unused;
    if (!process) return;
    bool ok = GetProcessTimes(process, &created, &unused, &unused, &unused) != FALSE;
    CloseHandle(process);
    if (!ok || CompareFileTime(&created, written) > 0) return;
  }
  snprintf(host->recovery.agent_created, sizeof(host->recovery.agent_created), "%08lx%08lx",
    created.dwHighDateTime, created.dwLowDateTime);
}

/* Keep the exact report used by the process probe. Reopening the report during
   the next registry write can fail after the probe has released recovery. */
static void checkpoint_command(TerminalHost *host, const char *report, const FILETIME *written) {
  if (host->recovery.saved.pid != host->interrupted_pid ||
      host->recovery.command_generation != host->command_generation) host->recovery.saved.agent[0] = 0;
  strcpy(host->recovery.saved.command, host->interrupted_command);
  strcpy(host->recovery.saved.input, host->interrupted_input);
  host->recovery.saved.pid = host->interrupted_pid;
  host->recovery.command_generation = host->command_generation;
  save_agent(host, report, written);
}

/* A scan cannot see another automatic launch until its first process probe. Keep a
   named object across that gap, including while the editor disconnects. Windows
   drops it on host death. A hash collision only serializes two unrelated scans. */
static void claim_name(TerminalHost *host, const char *report) {
  static const char key[] = "\nsession=";
  const char *session = report ? strstr(report, key) : NULL;
  if (!session) return;
  uint64_t hash = UINT64_C(14695981039346656037);
  for (const unsigned char *p = (const unsigned char *)session + strlen(key); *p && *p != '\r' && *p != '\n'; p++) {
    unsigned c = *p == '/' ? '\\' : *p;
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    hash = (hash ^ c) * UINT64_C(1099511628211);
  }
  snprintf(host->recovery.claim_name, sizeof(host->recovery.claim_name),
    "Local\\AnvilPiResume-%016llx", (unsigned long long)hash);
}

static bool try_claim(TerminalHost *host) {
  if (!host->recovery.claim_name[0] || host->recovery.claim) return false;
  HANDLE claim = CreateEventA(NULL, TRUE, FALSE, host->recovery.claim_name);
  if (!claim) return false;
  if (GetLastError() == ERROR_ALREADY_EXISTS) { CloseHandle(claim); return false; }
  host->recovery.claim = claim;
  return true;
}

/* Watches the process of the Pi in the recovery copy. Caller holds lock. */
static void watch_agent(TerminalHost *host) {
  if (!host->recovery.agent || strcmp(host->recovery.agent_watched, host->recovery.agent_created)) {
    DWORD pid, error;
    if (!host->recovery.agent_created[0] || sscanf(host->recovery.saved.agent, "pid=%lu", &pid) != 1) return;
    HANDLE process = anvil_process_open(pid, host->recovery.agent_created, &error);
    if (!process) return;
    if (host->recovery.agent) CloseHandle(host->recovery.agent);
    host->recovery.agent = process;
    strcpy(host->recovery.agent_watched, host->recovery.agent_created);
    host->recovery.agent_tui = false;
  }
  if (!strcmp(host->agent.app, "pi")) host->recovery.agent_tui = true;
}

/* Only the user ends a Pi: a quit exits with 0. After any other end, such as Windows out of memory, keep Pi's
   conversation, title and status, so that its Pane stays a task and resumes it. Returns true when Pi stopped since the
   last check. Caller holds lock. */
static bool check_agent_stopped(TerminalHost *host) {
  if (!host->recovery.agent || WaitForSingleObject(host->recovery.agent, 0) != WAIT_OBJECT_0) return false;
  /* Sign-out ends Pi too. It has its own recovery, until Windows cancels it. */
  if (anvil_session_end_pending()) return false;
  DWORD code = 0;
  bool ok = GetExitCodeProcess(host->recovery.agent, &code) != FALSE;
  CloseHandle(host->recovery.agent);
  host->recovery.agent = NULL;
  if (!ok || !code || !host->recovery.agent_tui || !host->recovery.saved.agent[0]) return false;
  host->recovery.held = host->recovery.starting = host->recovery.stopped = true;
  host->recovery.resuming = host->recovery.resume_ended = false;
  host->recovery.resume_pid = 0;
  host->recovery.command_generation = host->command_generation;
  host->recovery.session_generation = anvil_session_end_generation();
  claim_name(host, host->recovery.saved.agent);
  host->agent = (AgentRecord){ .since = (int64_t)time(NULL) };
  strcpy(host->agent.state, "error"); strcpy(host->agent.app, "pi"); strcpy(host->agent.message, "Pi stopped");
  host->step = (AgentRecord){0};
  host->status_pending = true;
  InterlockedIncrement(&host->agent_revision);
  host_log(host, "Pi ended with exit code 0x%lx and no quit; keep its conversation", (unsigned long)code);
  return true;
}

static bool write_registry(TerminalHost *host) {
  /* Windows can end Pi before its shell. The resulting idle prompt is not a user exit.
     Keep the last running identity until Windows cancels sign-out or ends this host. */
  if (host->prepared) return true;
  char temporary[32772], created[17];
  if (!anvil_process_creation_time(GetCurrentProcess(), created)) { InterlockedExchange(&host->registry_failed, 1); return false; }
  HANDLE mutex = registry_lock(host->id);
  if (!mutex) { InterlockedExchange(&host->registry_failed, 1); return false; }
  snprintf(temporary, sizeof(temporary), "%s.tmp", host->record_path);
  wchar_t *path = wide_string(host->record_path), *temp = wide_string(temporary);
  FILE *file = temp ? _wfopen(temp, L"wb") : NULL;
  bool ok = path && file, claiming = false;
  if (ok) {
    /* A detach is complete only after reap_client saved the screen. The client
       thread clears attached first, and a title or busy write before the reap
       would otherwise report a detach whose snapshot is still old. */
    bool attached = false;
    for (int i = 0; i < MAX_CLIENTS; i++) attached = attached || host->clients[i].attached || host->clients[i].writer;
    fprintf(file, "return {\n  version = 1,\n  host_pid = %lu,\n  attached = %s,\n",
      (unsigned long)GetCurrentProcessId(), attached ? "true" : "false");
    fprintf(file, "  busy = %s,\n", host->busy ? "true" : "false");
    registry_string(file, "session_id", host->id);
    registry_string(file, "host_creation_time", created);
    registry_string(file, "pipe_name", host->pipe_name);
    registry_string(file, "project_path", host->project);
    fputs("  movable = true,\n  shared = true,\n  pane_identity = true,\n  pane_attach = true,\n", file);
    registry_string(file, "shell", host->shell);
    registry_string(file, "cwd", host->last_cwd);
    registry_string(file, "title", host->title);
    fprintf(file, "  activity = %lld,\n", (long long)host->activity);
    registry_string(file, "status", host->shell_ended ? "exited" : "running");
    registry_string(file, "snapshot_path", host->snapshot_path);
    FILETIME written;
    char *report = read_text_at(host->agent_report_path, sizeof(host->recovery.saved.agent), &written);
    EnterCriticalSection(&host->lock);
    unsigned long generation = anvil_session_end_generation();
    if (anvil_session_end_pending() || generation != host->recovery.session_generation) host->recovery.held = true;
    host->recovery.session_generation = generation;
    if (!host->recovery.held) checkpoint_command(host, report, &written);
    registry_string(file, "interrupted_command", host->recovery.saved.command);
    fprintf(file, "  interrupted_pid = %lu,\n", (unsigned long)host->recovery.saved.pid);
    registry_string(file, "recovery_agent", host->recovery.saved.agent);
    if (host->recovery.saved.agent[0] && host->recovery.agent_created[0])
      registry_string(file, "agent_created", host->recovery.agent_created);
    claiming = host->recovery.starting && host->recovery.claim_name[0];
    if (claiming && !host->recovery.resuming) fputs("  resume_pending = true,\n", file);
    if (host->recovery.starting) fprintf(file, "  resume_claimed = %s,\n", claiming && host->recovery.claim ? "true" : "false");
    AgentRecord agent = host->agent, step = host->step;
    char model[sizeof(host->agent_model)];
    memcpy(model, host->agent_model, sizeof(model));
    bool messaged = host->agent_messaged;
    registry_string(file, "interrupted_input", host->recovery.saved.input);
    fprintf(file, "  command_started = %lld,\n  command_finished = %lld,\n  command_exit = %d,\n",
      (long long)host->command_started, (long long)host->command_finished, host->command_exit);
    LeaveCriticalSection(&host->lock);
    free(report);
    if (agent.state[0]) {
      registry_string(file, "agent_state", agent.state);
      registry_string(file, "agent_kind", agent.kind);
      registry_string(file, "agent_app", agent.app);
      registry_string(file, "agent_message", agent.message);
      fprintf(file, "  agent_since = %lld,\n", (long long)agent.since);
    }
    if (step.state[0]) {
      registry_string(file, "agent_step", step.message);
      fprintf(file, "  agent_step_since = %lld,\n", (long long)step.since);
    }
    if (model[0]) registry_string(file, "agent_model", model);
    if (messaged) fprintf(file, "  agent_messaged = true,\n");
    fputs("}\n", file);
    /* The rename can reach the disk before the contents. Without this flush, a Windows crash then leaves a
       record of zeros, and the Terminal cannot restore. */
    ok = !ferror(file) && fflush(file) == 0 && _commit(_fileno(file)) == 0;
  }
  if (file && fclose(file) != 0) ok = false;
  if (ok) {
    /* Antivirus scanners open the record right after each write. A replace during
       that scan is denied, and the caller does not repeat a lost change. */
    static const DWORD retry_delays_ms[] = { 5, 10, 20, 40, 75, 100 };
    ok = MoveFileExW(temp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
    for (size_t i = 0; !ok && i < sizeof(retry_delays_ms) / sizeof(retry_delays_ms[0]); i++) {
      DWORD error = GetLastError();
      if (error != ERROR_ACCESS_DENIED && error != ERROR_SHARING_VIOLATION && error != ERROR_LOCK_VIOLATION) break;
      Sleep(retry_delays_ms[i]);
      ok = MoveFileExW(temp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
    }
  }
  if (!ok && temp) DeleteFileW(temp);
  free(path); free(temp);
  /* Do not let the next check start until it can see this host's new identity on disk. */
  if (ok && !claiming && host->recovery.claim) {
    CloseHandle(host->recovery.claim);
    host->recovery.claim = NULL;
  }
  LONG failed_before = InterlockedExchange(&host->registry_failed, ok ? 0 : 1);
  if (!ok && !failed_before) host_log(host, "failure: registry write Windows error=%lu", (unsigned long)GetLastError());
  else if (ok && failed_before) host_log(host, "registry writes resumed");
  ReleaseMutex(mutex); CloseHandle(mutex);
  return ok;
}

static void delete_registry(TerminalHost *host) {
  HANDLE mutex = registry_lock(host->id);
  if (!mutex) return;
  wchar_t *path = wide_string(host->record_path);
  if (path) DeleteFileW(path);
  free(path);
  path = wide_string(host->snapshot_path);
  if (path) DeleteFileW(path);
  free(path);
  path = wide_string(host->agent_report_path);
  if (path) DeleteFileW(path);
  free(path);
  ReleaseMutex(mutex); CloseHandle(mutex);
}

static int client_index(HostClient *client) { return (int)(client - client->host->clients); }

/* Transport failure is a detach, never a shell failure. Caller may hold lock. */
static void stop_client(HostClient *client) {
  TerminalHost *host = client->host;
  EnterCriticalSection(&host->lock);
  if (client->attached && client->local && client->pane[0]) {
    unsigned i = client->id % MAX_CLIENTS;
    host->departed[i].id = client->id;
    host->departed[i].pid = client->pid;
    memcpy(host->departed[i].pane, client->pane, sizeof(client->pane));
  }
  client->attached = client->controller = false;
  if (host->controller == client_index(client)) host->controller = -1;
  InterlockedExchange(&client->stop, 1);
  WakeAllConditionVariable(&host->ready);
  WakeAllConditionVariable(&host->space);
  LeaveCriticalSection(&host->lock);
  anvil_ipc_pipe_cancel(&client->pipe);
}

static void stop_host(TerminalHost *host) {
  InterlockedExchange(&host->stop, 1);
  for (int i = 0; i < MAX_CLIENTS; i++)
    if (host->clients[i].used) stop_client(&host->clients[i]);
}

static bool any_attached(TerminalHost *host) {
  for (int i = 0; i < MAX_CLIENTS; i++) if (host->clients[i].attached) return true;
  return false;
}

/* True when the record fits without a wait. The monitor never waits for a Client. */
static bool queue_room(HostClient *client, uint32_t length) {
  return client->attached && !client->stop &&
    client->queued + sizeof(HostRecord) + length <= CLIENT_QUEUE_LIMIT + client->allowance;
}

/* Caller holds lock. Accounting includes the record being written. The Controller's full queue waits for its
   writer, so the shell's output keeps its pace. A Viewer's full queue drops that Viewer; it attaches again with
   a snapshot. So a slow Viewer never stalls the Controller. */
static bool queue_record(HostClient *client, uint16_t type, const void *bytes, uint32_t length) {
  TerminalHost *host = client->host;
  uint64_t progress = client->writer_progress, stalled_since = GetTickCount64();
  bool waited = false;
  while (client->queued + sizeof(HostRecord) + length > CLIENT_QUEUE_LIMIT + client->allowance) {
    if (!client->attached || host->stop || (type == ANVIL_TERMINAL_OUTPUT && host->reader_stop)) break;
    if (!client->controller) {
      host_log(host, "viewer queue full; drop viewer, keep shell");
      stop_client(client); break;
    }
    if (!waited) {
      host_log(host, "client queue full; wait for writer progress");
      waited = true; InterlockedExchange(&host->backpressured, 1);
    }
    if (client->writer_progress != progress) {
      progress = client->writer_progress; stalled_since = GetTickCount64();
    }
    uint64_t elapsed = GetTickCount64() - stalled_since;
    if (elapsed >= CLIENT_STALL_TIMEOUT_MS) {
      host_log(host, "client writer made no progress; detach, keep shell");
      stop_client(client); break;
    }
    SleepConditionVariableCS(&host->space, &host->lock, (DWORD)(CLIENT_STALL_TIMEOUT_MS - elapsed));
  }
  if (waited) InterlockedExchange(&host->backpressured, 0);
  if (!client->attached || host->stop || (type == ANVIL_TERMINAL_OUTPUT && host->reader_stop)) return false;
  if (waited) host_log(host, "client writer resumed; continue output");
  HostRecord *record = malloc(sizeof(*record) + length);
  if (!record) { stop_client(client); return false; }
  record->next = NULL; record->type = type; record->length = length;
  if (length) memcpy(record->bytes, bytes, length);
  if (client->tail) client->tail->next = record; else client->head = record;
  client->tail = record; client->queued += sizeof(*record) + length;
  WakeAllConditionVariable(&host->ready);
  return true;
}

/* Caller holds lock. Sends output that is already in the model to the Clients that are attached now. A queue
   wait releases the lock, and a Client that attaches meanwhile has the output in its snapshot. So the list of
   Clients is fixed first, and the Controller comes last. */
static void broadcast_output(TerminalHost *host, const uint8_t *bytes, uint32_t length) {
  uint32_t epochs[MAX_CLIENTS]; bool to[MAX_CLIENTS];
  for (int i = 0; i < MAX_CLIENTS; i++) {
    to[i] = host->clients[i].attached; epochs[i] = host->clients[i].epoch;
  }
  for (int pass = 0; pass < 2; pass++) {
    for (int i = 0; i < MAX_CLIENTS; i++) {
      HostClient *client = &host->clients[i];
      if (!to[i] || client->epoch != epochs[i] || client->controller != (pass == 1)) continue;
      queue_record(client, ANVIL_TERMINAL_OUTPUT, bytes, length);
    }
  }
}

/* Unbound attachments each represent an independent View. The caller holds the host lock. */
static bool same_view(const HostClient *a, const HostClient *b) {
  return a == b || (a && b && a->pane[0] && !strcmp(a->pane, b->pane));
}

static bool another_view(TerminalHost *host, const char *pane, HostClient *origin) {
  for (int i = 0; i < MAX_CLIENTS; i++)
    if (host->clients[i].attached && origin != &host->clients[i] &&
        (!pane || !*pane || strcmp(pane, host->clients[i].pane))) return true;
  return false;
}

static void fill_role(TerminalHost *host, HostClient *client, AnvilTerminalRole *role) {
  memset(role, 0, sizeof(*role));
  role->generation = host->generation;
  role->controller = client->controller;
  role->size = host->size;
  for (int i = 0; i < MAX_CLIENTS; i++) {
    if (!host->clients[i].attached) continue;
    role->clients++;
    bool seen = false;
    for (int j = 0; j < i; j++)
      if (host->clients[j].attached && same_view(&host->clients[i], &host->clients[j])) seen = true;
    if (!seen) role->views++;
  }
  if (host->controller >= 0)
    memcpy(role->controller_name, host->clients[host->controller].name, sizeof(role->controller_name));
}

static void fill_status(TerminalHost *host, AnvilTerminalStatus *status) {
  memset(status, 0, sizeof(*status));
  status->busy = host->busy;
  snprintf(status->agent_app, sizeof(status->agent_app), "%s", host->agent.app);
  snprintf(status->agent_state, sizeof(status->agent_state), "%s", host->agent.state);
  snprintf(status->agent_model, sizeof(status->agent_model), "%s", host->agent_model);
}

/* Standard base64 with optional padding. Returns the decoded length, or -1. */
static int base64_decode(const char *text, size_t length, char *out, size_t capacity) {
  uint32_t bits = 0; int count = 0; size_t used = 0;
  for (size_t i = 0; i < length; i++) {
    char ch = text[i]; int value;
    if (ch >= 'A' && ch <= 'Z') value = ch - 'A';
    else if (ch >= 'a' && ch <= 'z') value = ch - 'a' + 26;
    else if (ch >= '0' && ch <= '9') value = ch - '0' + 52;
    else if (ch == '+') value = 62;
    else if (ch == '/') value = 63;
    else if (ch == '=') break;
    else return -1;
    bits = (bits << 6) | (uint32_t)value; count += 6;
    if (count >= 8) {
      count -= 8;
      if (used >= capacity) return -1;
      out[used++] = (char)((bits >> count) & 0xff);
    }
  }
  return (int)used;
}

/* Agent records end when the program that sent them ends. Caller holds lock. */
static void clear_agent(TerminalHost *host) {
  if (!host->agent.state[0] && !host->step.state[0] && !host->agent_model[0] && !host->agent_messaged) return;
  host->agent_messaged = false;
  host->agent = (AgentRecord){0}; host->step = (AgentRecord){0};
  host->agent_model[0] = 0;
  host->status_pending = true;
  InterlockedIncrement(&host->agent_revision);
}

/* Applies one Program Status Protocol report (OSC 7501): key=value pairs joined by ':'. A malformed report
   changes nothing. Pi reports the root record; Anvil's Pi extension reports the "step" and "model" records. */
static void apply_status(TerminalHost *host, const char *pairs) {
  char state[8] = "", kind[16] = "", app[32] = "", id[33] = "", message[ANVIL_TERMINAL_AGENT_TEXT_MAX + 1] = "";
  int64_t since = 0;
  for (const char *pair = pairs; *pair;) {
    size_t length = strcspn(pair, ":");
    const char *equals = memchr(pair, '=', length);
    if (equals) {
      size_t key = (size_t)(equals - pair), size = length - key - 1;
      const char *value = equals + 1;
      if (size > (AGENT_MESSAGE_MAX + 2) / 3 * 4) return;
      for (size_t i = 0; i < size; i++)
        if (!strchr("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.,+/=-", value[i])) return;
      if (key == 5 && !memcmp(pair, "state", 5) && size < sizeof(state)) {
        memcpy(state, value, size); state[size] = 0;
      } else if (key == 4 && !memcmp(pair, "kind", 4) && size < sizeof(kind)) {
        memcpy(kind, value, size); kind[size] = 0;
      } else if (key == 3 && !memcmp(pair, "app", 3)) {
        if (size >= sizeof(app)) return;
        memcpy(app, value, size); app[size] = 0;
      } else if (key == 5 && !memcmp(pair, "since", 5)) {
        /* The state's start time in Unix seconds, for a program that resumes a state that began earlier. */
        if (!size || size > 12 || strspn(value, "0123456789") < size) return;
        since = _strtoi64(value, NULL, 10);
      } else if (key == 2 && !memcmp(pair, "id", 2)) {
        if (size >= sizeof(id)) return;
        memcpy(id, value, size); id[size] = 0;
      } else if (key == 3 && !memcmp(pair, "msg", 3)) {
        char decoded[AGENT_MESSAGE_MAX + 3];
        int count = base64_decode(value, size, decoded, sizeof(decoded));
        if (count < 0) return;
        /* One line of text: no C0 or C1 controls. */
        for (int i = 0; i < count; i++) {
          unsigned char ch = (unsigned char)decoded[i];
          if (ch < 32 || ch == 127 || (ch == 0xc2 && i + 1 < count && (unsigned char)decoded[i + 1] < 0xa0)) return;
        }
        size_t keep = (size_t)count < ANVIL_TERMINAL_AGENT_TEXT_MAX ? (size_t)count : ANVIL_TERMINAL_AGENT_TEXT_MAX;
        while (keep < (size_t)count && keep && ((unsigned char)decoded[keep] & 0xc0) == 0x80) keep--;
        memcpy(message, decoded, keep); message[keep] = 0;
      }
    }
    pair += length;
    if (*pair == ':') pair++;
  }
  bool root = !id[0], step = !strcmp(id, "step"), model = !strcmp(id, "model"), clear = !strcmp(state, "clear");
  if (!clear && strcmp(state, "idle") && strcmp(state, "working") && strcmp(state, "done") &&
      strcmp(state, "blocked") && strcmp(state, "error")) return;
  bool messaged = !strcmp(id, "messaged");
  if (!root && !step && !model && !messaged) return;
  EnterCriticalSection(&host->lock);
  if (messaged) {
    if (host->agent_messaged != !clear) {
      host->agent_messaged = !clear;
      InterlockedIncrement(&host->agent_revision);
    }
  } else if (model) {
    const char *name = clear ? "" : message;
    if (strcmp(host->agent_model, name)) {
      snprintf(host->agent_model, sizeof(host->agent_model), "%s", name);
      host->status_pending = true;
      InterlockedIncrement(&host->agent_revision);
    }
  } else if (clear && root) clear_agent(host);
  else {
    AgentRecord *record = root ? &host->agent : &host->step, next = {0};
    if (!clear) {
      snprintf(next.state, sizeof(next.state), "%s", state);
      if (root) snprintf(next.app, sizeof(next.app), "%s", app);
      if (!root || !strcmp(state, "blocked")) snprintf(next.kind, sizeof(next.kind), "%s", kind);
      snprintf(next.message, sizeof(next.message), "%s", message);
      /* A reported start time wins unless it lies in the future. Otherwise a repeated state keeps its start time,
         and a step starts again when its text changes. */
      int64_t now = (int64_t)time(NULL);
      bool same = !strcmp(record->state, next.state) && (root || !strcmp(record->message, next.message));
      next.since = since > 0 && since <= now ? since : same ? record->since : now;
    }
    if (strcmp(record->state, next.state) || strcmp(record->kind, next.kind) || strcmp(record->app, next.app) ||
        strcmp(record->message, next.message) || record->since != next.since) {
      *record = next;
      if (root) host->status_pending = true;
      InterlockedIncrement(&host->agent_revision);
    }
    /* A step belongs to a run. It ends when the agent rests, even if the agent did not clear it. A "waiting" step
       names work that starts the next run, such as a session move, so only the agent ends it. */
    if (root && host->step.state[0] && strcmp(host->step.kind, "waiting") && (!strcmp(state, "idle") || !strcmp(state, "done") || !strcmp(state, "error"))) {
      host->step = (AgentRecord){0};
      InterlockedIncrement(&host->agent_revision);
    }
  }
  LeaveCriticalSection(&host->lock);
}

/* A trusted prompt mark ends a working or blocked program, but its result stays. Caller holds lock. */
static void end_running_agent(TerminalHost *host) {
  if (host->agent_model[0] || host->agent_messaged) {
    host->agent_messaged = false;
    host->agent_model[0] = 0;
    host->status_pending = true;
    InterlockedIncrement(&host->agent_revision);
  }
  AgentRecord *records[] = { &host->agent, &host->step };
  for (size_t i = 0; i < 2; i++)
    if (!strcmp(records[i]->state, "working") || !strcmp(records[i]->state, "blocked")) {
      *records[i] = (AgentRecord){0};
      host->status_pending = true;
      InterlockedIncrement(&host->agent_revision);
    }
}

/* Only marks that carry this session's nonce count. A nested shell or a TUI
   cannot fake the integrated shell's prompt and hide a running command. */
static void apply_mark(TerminalHost *host) {
  const char *text = host->mark;
  if (host->mark_overflow) return;
  if (!strncmp(text, "7501;", 5)) {
    if (text[5] != '?') apply_status(host, text + 5);
    return;
  }
  /* cmd.exe has no OSC 133 integration. Its resume line emits this after the
     program exits, including when a failed startup fits between two probes. */
  if (!strncmp(text, "7502;", 5) && !strcmp(text + 5, host->id)) {
    EnterCriticalSection(&host->lock);
    if (host->recovery.resuming) host->recovery.resume_ended = true;
    LeaveCriticalSection(&host->lock);
    return;
  }
  if (!host->pty.shell_integration || strncmp(text, "133;", 4) || !strchr("ABCD", text[4]) || !text[4] ||
      (text[5] && text[5] != ';')) return;
  char tag[48]; int tag_length = snprintf(tag, sizeof(tag), "anvil=%s", host->nonce);
  bool trusted = false;
  const char *cmdline = NULL;
  size_t cmdline_length = 0;
  for (const char *field = text + 5; *field == ';';) {
    field++;
    size_t length = strcspn(field, ";");
    if (length == (size_t)tag_length && !memcmp(field, tag, length)) trusted = true;
    else if (length > 12 && !memcmp(field, "cmdline_url=", 12)) { cmdline = field + 12; cmdline_length = length - 12; }
    field += length;
  }
  if (!trusted) return;
  if (text[4] == 'C' || (text[4] == 'D' && host->command_running)) {
    EnterCriticalSection(&host->lock);
    if (text[4] == 'C') {
      host->command_generation++;
      host->command_started = (int64_t)time(NULL);
      host->command_finished = 0;
      host->command_exit = 0;
      clear_agent(host);
      /* Percent-decode the submitted line. A malformed escape drops it. */
      size_t count = 0;
      for (size_t i = 0; cmdline && i < cmdline_length; i++) {
        unsigned ch = (unsigned char)cmdline[i];
        if (ch == '%' && (i + 2 >= cmdline_length || sscanf(cmdline + i + 1, "%2x", &ch) != 1)) { count = 0; break; }
        if (cmdline[i] == '%') i += 2;
        host->interrupted_input[count++] = (char)ch;
      }
      host->interrupted_input[count] = 0;
    } else {
      host->command_finished = (int64_t)time(NULL);
      host->command_exit = atoi(text + 6);
      host->interrupted_input[0] = 0;
    }
    InterlockedIncrement(&host->agent_revision);
    LeaveCriticalSection(&host->lock);
  }
  if (text[4] == 'A') {
    EnterCriticalSection(&host->lock);
    end_running_agent(host);
    LeaveCriticalSection(&host->lock);
  }
  LONG running = text[4] == 'C';
  if (InterlockedExchange(&host->command_running, running) != running)
    host_log(host, running ? "shell integration: command started" : "shell integration: command finished");
}

/* Finds OSC strings across split reads. ESC \ or BEL ends one; CAN or SUB cancels it. */
static void scan_marks(TerminalHost *host, const uint8_t *bytes, DWORD count) {
  enum { TEXT, ESCAPE, OSC, OSC_ESCAPE };
  for (DWORD i = 0; i < count; i++) {
    uint8_t ch = bytes[i];
    if (host->mark_state == OSC_ESCAPE) {
      if (ch == '\\') { host->mark[host->mark_length] = 0; apply_mark(host); host->mark_state = TEXT; continue; }
      host->mark_state = ESCAPE;
    }
    if (host->mark_state == TEXT) { if (ch == 0x1b) host->mark_state = ESCAPE; }
    else if (host->mark_state == ESCAPE) {
      if (ch == ']') { host->mark_state = OSC; host->mark_length = 0; host->mark_overflow = false; }
      else if (ch != 0x1b) host->mark_state = TEXT;
    } else if (ch == 7) { host->mark[host->mark_length] = 0; apply_mark(host); host->mark_state = TEXT; }
    else if (ch == 0x1b) host->mark_state = OSC_ESCAPE;
    else if (ch == 0x18 || ch == 0x1a) host->mark_state = TEXT;
    else if (host->mark_length + 1 < sizeof(host->mark)) host->mark[host->mark_length++] = (char)ch;
    else host->mark_overflow = true;
  }
}

static DWORD WINAPI host_reader(void *userdata) {
  TerminalHost *host = userdata;
  uint8_t bytes[65536];
  while (!InterlockedCompareExchange(&host->reader_stop, 0, 0)) {
    DWORD read = 0;
    if (!ReadFile(host->pty.output_read, bytes, sizeof(bytes), &read, NULL) || !read) break;
    scan_marks(host, bytes, read);
    EnterCriticalSection(&host->lock);
    if (host->reader_stop) { LeaveCriticalSection(&host->lock); break; }
    /* Only the Controller answers terminal queries. Detached queries go unanswered.
       ConPTY itself answers cursor-position DSR requests. */
    ghostty_terminal_vt_write(host->model, bytes, read);
    InterlockedIncrement64(&host->model_revision);
    if (!host->stop) broadcast_output(host, bytes, read);
    InterlockedExchange64(&host->last_output, GetTickCount64());
    LeaveCriticalSection(&host->lock);
  }
  InterlockedExchange(&host->reader_done, 1);
  return 0;
}

static DWORD WINAPI host_writer(void *userdata) {
  HostClient *client = userdata;
  TerminalHost *host = client->host;
  while (!InterlockedCompareExchange(&client->stop, 0, 0)) {
    EnterCriticalSection(&host->lock);
    while (!client->head && !client->stop)
      SleepConditionVariableCS(&host->ready, &host->lock, INFINITE);
    HostRecord *record = client->head;
    if (record) { client->head = record->next; if (!client->head) client->tail = NULL; }
    LeaveCriticalSection(&host->lock);
    if (!record) continue;
    bool ok = anvil_ipc_pipe_write(&client->pipe, record->type, record->bytes, record->length, NULL, 0);
    EnterCriticalSection(&host->lock);
    client->queued -= sizeof(*record) + record->length;
    if (ok) {
      client->writer_progress++;
      if (record->type == ANVIL_TERMINAL_EXITED) InterlockedExchange64(&host->exit_sent_ms, GetTickCount64());
    }
    WakeAllConditionVariable(&host->space);
    LeaveCriticalSection(&host->lock);
    free(record);
    if (!ok) { stop_client(client); break; }
  }
  return 0;
}

static bool apply_size(TerminalHost *host, AnvilTerminalSize size) {
  if (!size.cols || !size.rows || size.cols > 32767 || size.rows > 32767 ||
      !size.cell_width || !size.cell_height) return false;
  if ((size.cols != host->size.cols || size.rows != host->size.rows) &&
      FAILED(anvil_conpty_resize(host->pty.pseudoconsole, (COORD){size.cols, size.rows}))) return false;
  if (ghostty_terminal_resize(host->model, size.cols, size.rows,
      size.cell_width, size.cell_height) != GHOSTTY_SUCCESS) return false;
  host->size = size;
  InterlockedIncrement64(&host->model_revision);
  return true;
}

/* Caller holds the input lock. Writes typed input to the shell. */
static void write_input(HostClient *client, const uint8_t *bytes, uint32_t length) {
  TerminalHost *host = client->host;
  InterlockedExchange64(&host->last_input, GetTickCount64());
  DWORD offset = 0;
  while (offset < length && !client->stop) {
    DWORD written = 0;
    if (!WriteFile(host->pty.input_write, bytes + offset, length - offset, &written, NULL) || !written) {
      /* A terminal reply can arrive after a short command exits. Keep the client
         connected so the output drain can send that command's exit status. */
      if (WaitForSingleObject(host->pty.process, 0) == WAIT_OBJECT_0)
        host_log(host, "input arrived after shell exit; keep client for output drain");
      else stop_client(client);
      break;
    }
    offset += written;
  }
}

/* Caller holds lock. Tells each Client its role, the Controller, the size and the number of Clients, at this exact
   place in the output. A Client resizes its own screen there, as the host's model did. ConPTY then repaints the new
   grid. `except` gets its role later, or NULL. */
static void send_roles(TerminalHost *host, HostClient *except) {
  for (int i = 0; i < MAX_CLIENTS; i++) {
    HostClient *other = &host->clients[i];
    if (!other->attached || other == except) continue;
    AnvilTerminalRole role; fill_role(host, other, &role);
    queue_record(other, ANVIL_TERMINAL_ROLE, &role, other->pane[0] ? sizeof(role) : ANVIL_TERMINAL_BASE_ROLE_SIZE);
  }
}

/* A TAKE with the current generation makes this Client the Controller at its size, with a new generation. The
   ROLE records come before any output of the new generation. The keystroke that took control follows the TAKE
   as normal input on the same pipe, so it reaches the program only when the TAKE wins. A refused TAKE does
   nothing: the newer ROLE is already on its way to that Client, which can ask again. */
static void take_control(HostClient *client, const uint8_t *bytes, uint32_t length) {
  TerminalHost *host = client->host;
  (void)length;
  AnvilTerminalTake take; memcpy(&take, bytes, sizeof(take));
  EnterCriticalSection(&host->input_lock);
  EnterCriticalSection(&host->lock);
  bool granted = client->attached && !client->view_only && take.generation == host->generation;
  uint32_t current = host->generation;
  if (granted) {
    if (host->controller >= 0) host->clients[host->controller].controller = false;
    host->generation++;
    host->controller = client_index(client);
    client->controller = true;
    if (!apply_size(host, take.size)) host_log(host, "take: keep the size; the requested size is not valid");
    send_roles(host, NULL);
    host_log(host, "control granted: generation=%lu slot=%d", (unsigned long)host->generation, client_index(client));
  }
  LeaveCriticalSection(&host->lock);
  LeaveCriticalSection(&host->input_lock);
  if (!granted)
    host_log(host, "control refused: generation=%lu current=%lu", (unsigned long)take.generation, (unsigned long)current);
}

/* Reads the HELLO and attaches the Client. Returns false for a control connection or a failure. */
static bool attach_client(HostClient *client);

static DWORD WINAPI host_client(void *userdata) {
  HostClient *client = userdata;
  TerminalHost *host = client->host;
  if (!attach_client(client)) { stop_client(client); return 0; }
  AnvilIPCHeader header; uint8_t bytes[ANVIL_TERMINAL_MAX_PAYLOAD];
  while (anvil_ipc_pipe_read(&client->pipe, &header, bytes, sizeof(bytes))) {
    if (header.type == ANVIL_TERMINAL_DEFER_AGENT && !header.size) {
      EnterCriticalSection(&host->lock);
      if (client->controller && host->recovery.starting && !host->recovery.resuming) {
        host->recovery.claim_name[0] = 0;
        InterlockedExchange(&host->registry_requested, 1);
      }
      LeaveCriticalSection(&host->lock);
    } else if ((header.type == ANVIL_TERMINAL_INPUT && header.size) || header.type == ANVIL_TERMINAL_RESUME_AGENT) {
      /* Input of a Viewer, such as a late query answer, never reaches the program. */
      EnterCriticalSection(&host->input_lock);
      if (client->controller) {
        if (header.type == ANVIL_TERMINAL_RESUME_AGENT) {
          EnterCriticalSection(&host->lock);
          if (host->recovery.starting && !host->recovery.resuming &&
              (!header.size || (host->recovery.claim_name[0] && host->recovery.claim))) {
            host->recovery.resuming = header.size != 0;
            if (header.size) {
              host->recovery.resume_generation = host->command_generation + 1;
              host->recovery.resume_session_generation = anvil_session_end_generation();
            } else {
              host->recovery.starting = false;
              host->recovery.saved.pid = 0;
              host->recovery.saved.command[0] = host->recovery.saved.agent[0] = host->recovery.saved.input[0] = 0;
            }
          } else header.size = 0; /* A late decision must not run inside a new command. */
          LeaveCriticalSection(&host->lock);
          InterlockedExchange(&host->registry_requested, 1);
        }
        if (header.size) write_input(client, bytes, header.size);
      }
      LeaveCriticalSection(&host->input_lock);
    } else if (header.type == ANVIL_TERMINAL_RESIZE && header.size == sizeof(AnvilTerminalSize)) {
      AnvilTerminalSize size; memcpy(&size, bytes, sizeof(size));
      EnterCriticalSection(&host->lock);
      AnvilTerminalSize before = host->size;
      bool ok = !client->controller || apply_size(host, size);
      if (ok && (before.cols != host->size.cols || before.rows != host->size.rows)) send_roles(host, NULL);
      LeaveCriticalSection(&host->lock);
      if (!ok) break;
    } else if (header.type == ANVIL_TERMINAL_TAKE && header.size == sizeof(AnvilTerminalTake)) {
      take_control(client, bytes, header.size);
    } else if (header.type == ANVIL_TERMINAL_EDITOR_REQUEST && header.size == sizeof(uint32_t)) {
      uint32_t token; memcpy(&token, bytes, sizeof(token));
      EnterCriticalSection(&host->lock);
      host->editor_client = client_index(client); host->editor_epoch = client->epoch;
      InterlockedExchange(&host->editor_request, (LONG)token);
      LeaveCriticalSection(&host->lock);
      host_log(host, "editor request: wait for a fresh idle probe");
    } else if (header.type == ANVIL_TERMINAL_ACTIVATE && !header.size) {
      InterlockedExchange(&host->activate_requested, 1);
    } else if (header.type == ANVIL_TERMINAL_PROJECT && header.size && header.size < sizeof(host->next_project) &&
               !memchr(bytes, 0, header.size)) {
      EnterCriticalSection(&host->lock);
      memcpy(host->next_project, bytes, header.size);
      host->next_project[header.size] = 0;
      LeaveCriticalSection(&host->lock);
      InterlockedExchange(&host->project_requested, 1);
    } else if (header.type == ANVIL_TERMINAL_PANE && header.size == 32) {
      bytes[32] = 0;
      if (strspn((char *)bytes, "0123456789abcdef") != 32) break;
      EnterCriticalSection(&host->lock);
      memcpy(client->pane, bytes, sizeof(client->pane));
      send_roles(host, NULL);
      LeaveCriticalSection(&host->lock);
    } else if ((header.type == ANVIL_TERMINAL_CLOSE || header.type == ANVIL_TERMINAL_END) && !header.size) {
      /* A Pane Close ends its mirrors, not another independent View's shell. */
      EnterCriticalSection(&host->lock);
      bool others = another_view(host, client->pane, client);
      LeaveCriticalSection(&host->lock);
      if (others) {
        host_log(host, "%s requested; another View remains, so detach this Client",
          header.type == ANVIL_TERMINAL_CLOSE ? "close" : "end");
        break;
      }
      if (header.type == ANVIL_TERMINAL_CLOSE) {
        host->explicit_close = true;
        host_log(host, "close requested");
      } else {
        host_log(host, "end requested; keep the record for revival");
      }
      stop_host(host); return 0;
    } else if (header.type == ANVIL_TERMINAL_CLEAR && !header.size) {
      static const uint8_t clear[] = "\033[2J\033[3J\033[H";
      EnterCriticalSection(&host->lock);
      if (client->controller && !host->stop) {
        ghostty_terminal_vt_write(host->model, clear, sizeof(clear) - 1);
        InterlockedIncrement64(&host->model_revision);
        broadcast_output(host, clear, sizeof(clear) - 1);
      }
      LeaveCriticalSection(&host->lock);
    } else if (header.type == ANVIL_TERMINAL_DETACH && !header.size) {
      InterlockedExchange(&host->activate_requested, 1);
      host_log(host, "detach requested"); break;
    } else break;
  }
  stop_client(client);
  return 0;
}

static void join_thread(HANDLE *thread) {
  if (!*thread) return;
  do { CancelSynchronousIo(*thread); } while (WaitForSingleObject(*thread, 10) == WAIT_TIMEOUT);
  CloseHandle(*thread); *thread = NULL;
}

static bool save_snapshot(TerminalHost *host, bool final);

/* Monitor only. Ends a stopped slot's threads and frees it for the next connection. */
static void reap_client(HostClient *client) {
  TerminalHost *host = client->host;
  join_thread(&client->reader); join_thread(&client->writer);
  EnterCriticalSection(&host->lock);
  while (client->head) { HostRecord *next = client->head->next; free(client->head); client->head = next; }
  client->tail = NULL; client->queued = client->allowance = 0;
  if (host->editor_client == client_index(client) && host->editor_epoch == client->epoch) {
    InterlockedExchange(&host->editor_request, 0); host->editor_client = -1;
  }
  bool attached = any_attached(host);
  if (!attached && host->recovery.claim && host->recovery.starting && !host->recovery.resuming) {
    CloseHandle(host->recovery.claim);
    host->recovery.claim = NULL;
  }
  /* The others learn that this Client left. */
  if (attached && !host->stop) send_roles(host, NULL);
  client->used = false;
  WakeAllConditionVariable(&host->space);
  LeaveCriticalSection(&host->lock);
  anvil_ipc_pipe_close(&client->pipe);
  memset(&client->pipe, 0, sizeof(client->pipe));
  if (attached) return;
  /* A claim can arrive just before the pipe closes. The monitor applies it before its deadline check. Allow the
     final control connection to complete an activation whose queued message was cancelled. */
  if (host->prepared) host->prepared_deadline = GetTickCount64() + 10000;
  host_log(host, host->stop ? "client closed; end host" : "detached; shell remains live");
  if (!host->stop && host->model) save_snapshot(host, false);
}

static bool attach_client(HostClient *client) {
  TerminalHost *host = client->host;
  ULONG actual_pid = 0;
  AnvilIPCHeader header;
  struct { AnvilTerminalHello hello; AnvilTerminalClientInfo info; char pane[32]; } message;
  AnvilTerminalHello *hello = &message.hello;
  memset(&message, 0, sizeof(message));
  client->pipe.timeout_ms = 5000;
  if (!GetNamedPipeClientProcessId(client->pipe.handle, &actual_pid) ||
      !anvil_ipc_pipe_read(&client->pipe, &header, &message, sizeof(message)) ||
      header.type != ANVIL_TERMINAL_HELLO ||
      (header.size != sizeof(*hello) && header.size != sizeof(*hello) + 32 &&
       header.size != sizeof(*hello) + sizeof(message.info) && header.size != sizeof(message)) ||
      memcmp(hello->id, host->id, ANVIL_TERMINAL_ID_LENGTH + 1) != 0 || hello->client_pid != actual_pid ||
      (hello->replay != 0 && hello->replay != 1 && hello->replay != (1 | ANVIL_TERMINAL_REPLAY_CLIENT_ID))) {
    host_log(host, "rejected client: HELLO identity or protocol mismatch"); return false;
  }
  bool has_info = header.size >= sizeof(*hello) + sizeof(message.info);
  if (header.size == sizeof(*hello) + 32 || header.size == sizeof(message)) {
    memcpy(client->pane, (const char *)&message + header.size - 32, 32);
    if (!anvil_terminal_id_valid(client->pane)) return false;
  }
  client->pid = actual_pid;
  if (!hello->replay) {
    /* A close must work even when snapshot encoding is unavailable. */
    AnvilTerminalWelcome welcome = { GetCurrentProcessId(), GetProcessId(host->pty.process), 1, host->size };
    uint32_t origin = 0;
    if (anvil_ipc_pipe_write(&client->pipe, ANVIL_TERMINAL_WELCOME, &welcome, sizeof(welcome), NULL, 0) &&
        anvil_ipc_pipe_read(&client->pipe, &header, &origin, sizeof(origin)) &&
        (header.size == 0 || header.size == sizeof(origin))) {
      EnterCriticalSection(&host->lock);
      /* The old pipe can close before its reader observes the disconnect. Name that exact Client,
         not every Client in the process: another Pane in this process can still show the shell. */
      HostClient *closing = NULL;
      if (origin && (header.type == ANVIL_TERMINAL_CLOSE || header.type == ANVIL_TERMINAL_END)) {
        for (int i = 0; i < MAX_CLIENTS; i++) {
          HostClient *old = &host->clients[i];
          if (old->local && old->id == origin && old->pid == actual_pid) {
            closing = old;
            if (old->attached) stop_client(old);
          }
        }
      }
      unsigned slot = origin % MAX_CLIENTS;
      const char *pane = closing ? closing->pane : origin && host->departed[slot].id == origin &&
        host->departed[slot].pid == actual_pid ? host->departed[slot].pane : NULL;
      bool shown = another_view(host, pane, closing);
      LeaveCriticalSection(&host->lock);
      if ((header.type == ANVIL_TERMINAL_CLOSE || header.type == ANVIL_TERMINAL_END) && shown) {
        /* Another device shows the session. The closing View was not attached, so nothing changes. */
        host_log(host, "close or end through control connection ignored: a Client is attached");
      } else if (header.type == ANVIL_TERMINAL_CLOSE) {
        host->explicit_close = true;
        host_log(host, "close requested through control connection"); stop_host(host);
      } else if (header.type == ANVIL_TERMINAL_END) {
        host_log(host, "end requested through control connection; keep the record for revival"); stop_host(host);
      } else if (header.type == ANVIL_TERMINAL_DETACH) {
        /* Unused clients send CLOSE. DETACH means a view accepted this shell. The monitor applies it. */
        InterlockedExchange(&host->activate_requested, 1);
        host_log(host, "detach requested through control connection");
      }
    }
    return false;
  }
  client->pipe.timeout_ms = INFINITE;
  if (has_info && memchr(message.info.name, 0, sizeof(message.info.name)) && message.info.name[0])
    memcpy(client->name, message.info.name, sizeof(client->name));
  else memcpy(client->name, host->computer, sizeof(client->name));
  client->view_only = has_info && (message.info.flags & ANVIL_TERMINAL_VIEW_ONLY);
  client->local = !has_info;
  uint8_t *snapshot = NULL; size_t length = 0;
  EnterCriticalSection(&host->input_lock);
  EnterCriticalSection(&host->lock);
  /* An attach takes control when the session has no Controller. A local Client also takes it from a local
     Controller: one PC has one user, and a Pane move attaches before the old View's detach arrives. A remote
     Controller keeps control until someone types. A Viewer keeps the Controller's size. */
  int previous = host->controller;
  bool control = !client->view_only && !host->stop &&
    (previous < 0 || (client->local && host->clients[previous].local));
  AnvilTerminalSize size = hello->size;
  /* A restored View has no layout yet. Keep the live grid, not a temporary 80x24
     grid that makes ConPTY repaint its old physical screen over a cleared model. */
  if (!size.cols && !size.rows) { size.cols = host->size.cols; size.rows = host->size.rows; }
  bool ok = !host->stop && host->last_client_id != UINT32_MAX && (!control || apply_size(host, size)) &&
    anvil_terminal_snapshot_encode(host->model, &snapshot, &length);
  if (ok) {
    client->writer = CreateThread(NULL, 0, host_writer, client, 0, NULL);
    ok = client->writer != NULL;
  }
  if (ok) {
    client->attached = true;
    client->id = ++host->last_client_id;
    client->epoch++;
    /* The snapshot goes out whole. Later output waits behind it, within the normal queue limit. */
    client->allowance = length + (length / ANVIL_TERMINAL_MAX_PAYLOAD + 4) * sizeof(HostRecord) + 1024;
    if (control) {
      if (previous >= 0) host->clients[previous].controller = false;
      host->generation++;
      host->controller = client_index(client);
      client->controller = true;
    }
    /* The others learn the new generation, size and number of Clients before any output at that size. */
    send_roles(host, client);
    AnvilTerminalWelcomeClient welcome = {{ GetCurrentProcessId(), GetProcessId(host->pty.process), 1, host->size }, client->id};
    ok = queue_record(client, ANVIL_TERMINAL_WELCOME, &welcome,
      hello->replay & ANVIL_TERMINAL_REPLAY_CLIENT_ID ? sizeof(welcome) : sizeof(welcome.welcome));
    AnvilTerminalRole role; fill_role(host, client, &role);
    ok = ok && queue_record(client, ANVIL_TERMINAL_ROLE, &role, client->pane[0] ? sizeof(role) : ANVIL_TERMINAL_BASE_ROLE_SIZE);
    for (size_t offset = 0; ok && offset < length;) {
      size_t count = length - offset;
      if (count > ANVIL_TERMINAL_MAX_PAYLOAD) count = ANVIL_TERMINAL_MAX_PAYLOAD;
      ok = queue_record(client, ANVIL_TERMINAL_REPLAY, snapshot + offset, (uint32_t)count);
      offset += count;
    }
    ok = ok && queue_record(client, ANVIL_TERMINAL_REPLAY_END, NULL, 0);
    /* Prepared clients need Pi's live status, but still have no saved session record. */
    AnvilTerminalStatus status; fill_status(host, &status);
    ok = ok && queue_record(client, ANVIL_TERMINAL_STATUS, &status, sizeof(status));
    client->status_pending = false;
  }
  LeaveCriticalSection(&host->lock);
  LeaveCriticalSection(&host->input_lock);
  free(snapshot);
  if (!ok) { host_log(host, "attach failed; keep shell"); return false; }
  InterlockedExchange(&host->registry_requested, 1);
  host_log(host, "attach client=%lu slot=%d %s generation=%lu shell=%lu snapshot=%zu", (unsigned long)actual_pid,
    client_index(client), control ? "controller" : "viewer", (unsigned long)host->generation,
    (unsigned long)GetProcessId(host->pty.process), length);
  return true;
}

static DWORD WINAPI close_console(void *userdata) {
  TerminalHost *host = userdata;
  anvil_conpty_close_console(host->pty.pseudoconsole);
  return 0;
}

static void join_reader(TerminalHost *host) {
  EnterCriticalSection(&host->lock);
  InterlockedExchange(&host->reader_stop, 1); WakeAllConditionVariable(&host->space);
  LeaveCriticalSection(&host->lock);
  join_thread(&host->reader);
}

/* A probe that cannot see every process cannot tell which command runs. It reports busy and keeps the
   last known command, so recovery does not lose the interrupted command. */
static bool keep_known_command(TerminalHost *host, char *command, size_t capacity, DWORD *command_pid) {
  snprintf(command, capacity, "%s", host->interrupted_command);
  *command_pid = host->interrupted_pid;
  return true;
}

/* Unknown process state is busy: do not end a shell on a failed probe. */
static bool shell_busy(TerminalHost *host, char *command, size_t capacity, DWORD *command_pid,
                       const char *report, const FILETIME *written) {
  command[0] = 0; *command_pid = 0;
  DWORD pid = GetProcessId(host->pty.process);
  FILETIME shell_created, unused;
  bool shell_time = GetProcessTimes(host->pty.process, &shell_created, &unused, &unused, &unused) != FALSE;
  typedef LONG (WINAPI *QueryProcess)(HANDLE, ULONG, void *, ULONG, ULONG *);
  QueryProcess query = (QueryProcess)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationProcess");
  if (!query || !host->pty.job) return keep_known_command(host, command, capacity, command_pid);
  /* The kill job holds the shell and each process that it starts. Reading its short list costs
     microseconds; a snapshot of each process on the system costs about 6 ms of CPU. */
  ULONG_PTR ids[2 + 256], *grown = NULL;
  JOBOBJECT_BASIC_PROCESS_ID_LIST *list = (JOBOBJECT_BASIC_PROCESS_ID_LIST *)ids;
  BOOL listed = QueryInformationJobObject(host->pty.job, JobObjectBasicProcessIdList, ids, sizeof(ids), NULL);
  /* A large build can start more processes than the short list holds. The failed call gives their count. */
  for (int attempt = 0; !listed && GetLastError() == ERROR_MORE_DATA && attempt < 3; attempt++) {
    size_t count = 2 + (size_t)list->NumberOfAssignedProcesses + 64;
    ULONG_PTR *larger = realloc(grown, count * sizeof(ULONG_PTR));
    if (!larger) break;
    grown = larger;
    list = (JOBOBJECT_BASIC_PROCESS_ID_LIST *)grown;
    listed = QueryInformationJobObject(host->pty.job, JobObjectBasicProcessIdList, grown,
      (DWORD)(count * sizeof(ULONG_PTR)), NULL);
  }
  if (!listed) {
    free(grown);
    return keep_known_command(host, command, capacity, command_pid);
  }
  /* `ProcessIdList` is declared with one element. Index past it through a plain pointer. */
  const ULONG_PTR *members = (const ULONG_PTR *)((const char *)list + offsetof(JOBOBJECT_BASIC_PROCESS_ID_LIST, ProcessIdList));
  bool busy = false, unknown = false;
  /* Prefer a verified Pi or its launcher over arbitrary background children. Store PowerShell
     can start Pi outside its job. A failed report read must not demote a still-live Pi. */
  DWORD reported = 0, launcher = 0, hint_pid = 0;
  if (report && sscanf(report, "pid=%lu\nppid=%lu", &reported, &launcher) == 2) hint_pid = reported;
  DWORD count = list->NumberOfProcessIdsInList;
  for (DWORD index = 0; index < count + 3; index++) {
    bool hint = index < 2, known = index == 2;
    DWORD child = known ? host->interrupted_pid : hint ? hint_pid : (DWORD)members[index - 3];
    if (hint) hint_pid = 0;
    if (!child || child == pid) continue;
    HANDLE process;
    if (known && (host->interrupted_created.dwLowDateTime || host->interrupted_created.dwHighDateTime)) {
      /* Even a protected process can reuse the last command's PID. */
      char expected[17]; DWORD error;
      snprintf(expected, sizeof(expected), "%08lx%08lx", host->interrupted_created.dwHighDateTime,
        host->interrupted_created.dwLowDateTime);
      process = anvil_process_open(child, expected, &error);
      if (!process) { if (error != ERROR_PROCESS_ABORTED) unknown = true; continue; }
    } else {
      process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | (hint || known ? SYNCHRONIZE : 0), FALSE, child);
      /* A member that ended after the list was read is gone. Any other failure hides a possible child. */
      if (!process) { if (!hint && GetLastError() != ERROR_INVALID_PARAMETER) unknown = true; continue; }
    }
    FILETIME created;
    bool have_time = GetProcessTimes(process, &created, &unused, &unused, &unused) != FALSE;
    if ((hint && (!shell_time || !have_time || CompareFileTime(&created, written) > 0 ||
                  WaitForSingleObject(process, 0) != WAIT_TIMEOUT)) ||
        (known && WaitForSingleObject(process, 0) != WAIT_TIMEOUT)) {
      CloseHandle(process);
      continue;
    }
    struct { LONG_PTR exit_status; void *peb; ULONG_PTR affinity; LONG_PTR priority; ULONG_PTR id, parent; } basic;
    if (query(process, 0 /* ProcessBasicInformation */, &basic, sizeof(basic), NULL) < 0) {
      if (!hint) unknown = true;
      CloseHandle(process);
      continue;
    }
    if (basic.parent != pid) {
      if (hint && child == reported && basic.parent == launcher) hint_pid = launcher;
      CloseHandle(process);
      continue;
    }
    wchar_t image[MAX_PATH] = L"";
    DWORD image_length = MAX_PATH;
    if (!QueryFullProcessImageNameW(process, 0, image, &image_length)) image[0] = 0;
    const wchar_t *exe = wcsrchr(image, L'\\') ? wcsrchr(image, L'\\') + 1 : image;
    /* Windows reuses process IDs. A process whose parent ended before the shell
       started can name the shell's ID as its parent. A child is never older. */
    if (shell_time && have_time &&
        CompareFileTime(&created, &shell_created) < 0) {
      if (host->ignored_child_pid != child) {
        host->ignored_child_pid = child;
        host_log(host, "ignored process %lu: it predates the shell whose reused ID it names as parent",
          (unsigned long)child);
      }
      CloseHandle(process);
      continue;
    }
    busy = true;
    /* A prompt helper is a child, but not a command worth offering again.
       Keep scanning: another child can hold the interrupted command. */
    if (!_wcsicmp(exe, L"oh-my-posh.exe") || !_wcsicmp(exe, L"starship.exe")) {
      CloseHandle(process);
      continue;
    }
    *command_pid = child;
    host->interrupted_created = have_time ? created : (FILETIME){0};
    ULONG needed = 0;
    query(process, 60 /* ProcessCommandLineInformation */, NULL, 0, &needed);
    uint8_t *buffer = needed && needed <= 32768 ? malloc(needed) : NULL;
    if (buffer && query(process, 60, buffer, needed, &needed) >= 0) {
      struct { USHORT length, maximum; wchar_t *buffer; } *text = (void *)buffer;
      uintptr_t start = (uintptr_t)buffer, ptr = (uintptr_t)text->buffer;
      if (ptr >= start && ptr - start <= needed && text->length <= needed - (ptr - start)) {
        int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text->buffer, text->length / 2,
          command, (int)capacity - 1, NULL, NULL);
        if (count > 0) command[count] = 0;
      }
    }
    free(buffer);
    CloseHandle(process);
    break;
  }
  free(grown);
  if (unknown && !*command_pid) return keep_known_command(host, command, capacity, command_pid);
  return busy || unknown;
}

static void capture_cwd(TerminalHost *host, GhosttyTerminal snapshot) {
  GhosttyString pwd = {0};
  if (ghostty_terminal_get(snapshot, GHOSTTY_TERMINAL_DATA_PWD, &pwd) != GHOSTTY_SUCCESS ||
      !pwd.ptr || !pwd.len || pwd.len >= sizeof(host->last_cwd)) return;
  char text[32768]; memcpy(text, pwd.ptr, pwd.len); text[pwd.len] = 0;
  char *path = text;
  /* ConEmu OSC 9;9 can quote a filesystem path. It is not a URI. */
  if (pwd.len >= 2 && path[0] == '"' && path[pwd.len - 1] == '"') {
    path[pwd.len - 1] = 0;
    path++;
  }
  bool uri = !strncmp(path, "file://", 7);
  if (!strncmp(path, "file://localhost/", 17)) path += 16;
  else if (!strncmp(path, "file:///", 8)) path += 7;
  if (path[0] == '/' && path[1] && path[2] == ':') path++;
  char decoded[32768]; size_t count = 0;
  for (; *path; path++) {
    unsigned ch = (unsigned char)*path;
    if (uri && ch == '%' && path[1] && path[2]) {
      unsigned hex = 0;
      if (sscanf(path + 1, "%2x", &hex) != 1) return;
      ch = hex; path += 2;
    }
    if (ch < 32 || ch == 127) return;
    decoded[count++] = (char)ch;
  }
  decoded[count] = 0;
  if (!(count > 2 && decoded[1] == ':') && strncmp(decoded, "\\\\", 2)) return;
  wchar_t *wide = wide_string(decoded);
  DWORD attrs = wide ? GetFileAttributesW(wide) : INVALID_FILE_ATTRIBUTES;
  free(wide);
  if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY)) strcpy(host->last_cwd, decoded);
}

/* Runs in the host, never in the editor's UI thread. */
static bool save_snapshot(TerminalHost *host, bool final) {
  if (host->prepared || host->snapshot_frozen) return true;
  uint8_t *bytes = NULL; size_t length = 0;
  EnterCriticalSection(&host->lock);
  uint64_t started = GetTickCount64();
  uint64_t revision = InterlockedCompareExchange64(&host->model_revision, 0, 0);
  /* Capture once. Decode, trim, validate metadata, and publish after unlock. */
  bool ok = anvil_terminal_snapshot_encode(host->model, &bytes, &length);
  uint64_t capture_ms = GetTickCount64() - started;
  LeaveCriticalSection(&host->lock);
  size_t captured = length;
  GhosttyTerminal copy = NULL;
  if (ok) ok = anvil_terminal_disk_snapshot_prepare(&bytes, &length, &copy);
  if (ok) capture_cwd(host, copy);
  if (copy) ghostty_terminal_free(copy);
  DWORD error = ERROR_INVALID_DATA;
  if (ok) ok = anvil_terminal_snapshot_store(host->snapshot_path, host->project, host->id, bytes, length, final, &error);
  free(bytes);
  host->snapshot_at = GetTickCount64();
  if (ok) { host->snapshot_revision = revision; write_registry(host); }
  host_log(host, "disk snapshot %s: captured=%zu bytes=%zu capture_ms=%llu total_ms=%llu final=%d Windows error=%lu",
    ok ? "saved" : "failed", captured, length, (unsigned long long)capture_ms,
    (unsigned long long)(GetTickCount64() - started), final, (unsigned long)error);
  return ok;
}

static bool prepare_revival(GhosttyTerminal model, uint16_t rows) {
  uint8_t *alternate = NULL; size_t length = 0;
  GhosttyTerminalScreen screen;
  if (ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS) return false;
  if (screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE) {
    GhosttyFormatter formatter = NULL;
    GhosttyFormatterFormat emit = GHOSTTY_FORMATTER_FORMAT_VT;
    GhosttyFormatterExtras extras = GHOSTTY_FORMATTER_EXTRAS_NONE;
    /* Ghostty's NULL default allocator crashes the host; use the allocator that owns the model. */
    bool ok = ghostty_formatter_terminal_new(&terminal_allocator, &formatter, model) == GHOSTTY_SUCCESS &&
      ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit) == GHOSTTY_SUCCESS &&
      ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EXTRAS, &extras) == GHOSTTY_SUCCESS;
    GhosttyResult result = ok ? ghostty_formatter_format_buf(formatter, NULL, 0, &length) : GHOSTTY_INVALID_VALUE;
    ok = (result == GHOSTTY_SUCCESS || result == GHOSTTY_OUT_OF_SPACE) &&
      length <= ANVIL_TERMINAL_DISK_SNAPSHOT_LIMIT;
    if (ok) alternate = malloc(length ? length : 1);
    ok = ok && alternate && ghostty_formatter_format_buf(formatter, alternate, length, &length) == GHOSTTY_SUCCESS;
    ghostty_formatter_free(formatter);
    if (!ok) { free(alternate); return false; }
  }
  /* Reset parser and app modes. Keep primary history. Do not replay binary bytes as VT.
     The new shell did not ask for reports, so turn off each mode that makes the terminal send input. */
  char reset[256];
  int n = snprintf(reset, sizeof(reset), "\030\033\\\033[?2026l\033[?1049l\033[!p"
    "\033[?9;1000;1002;1003;1004;1005;1006;1015;1016;2004;2031;2048l\033[>0u\033[0m\033[r\033[%u;1H\r\n", rows);
  ghostty_terminal_vt_write(model, (const uint8_t *)reset, n);
  if (alternate) {
    for (unsigned i = 0; i < rows; i++) ghostty_terminal_vt_write(model, (const uint8_t *)"\r\n", 2);
    /* Copy the last visible alternate screen into primary history before the marker. */
    ghostty_terminal_vt_write(model, alternate, length);
    ghostty_terminal_vt_write(model, (const uint8_t *)"\r\n", 2);
    free(alternate);
  }
  const char *marker = "--- Restored session; the previous shell ended ---\r\n";
  ghostty_terminal_vt_write(model, (const uint8_t *)marker, strlen(marker));
  for (unsigned i = 0; i < rows; i++) ghostty_terminal_vt_write(model, (const uint8_t *)"\r\n", 2);
  /* The new ConPTY starts with its cursor at the top left of a blank screen.
     The model must agree, or the shell's cursor moves land on other rows. */
  ghostty_terminal_vt_write(model, (const uint8_t *)"\033[H", 3);
  return true;
}

/* The option goes first. An Anvil that a Terminal Session started inherits that session's preload, and the
   runtime runs preloads in order. The first preload claims Pi, so this Anvil's own preload must run first. */
static void prepend_environment_option(const wchar_t *name, const wchar_t *option) {
  static wchar_t current[32768], value[32768];
  DWORD length = GetEnvironmentVariableW(name, current, 32768);
  if (length >= 32768) return;
  if (!length) current[0] = 0;
  /* Older hosts used the space form. Leaving it in BUN_OPTIONS breaks Bun subcommands,
     even when this host puts an equals-form preload first. Keep all inherited preloads. */
  bool bun = !wcscmp(name, L"BUN_OPTIONS");
  if (bun) {
    for (wchar_t *p = current; (p = wcsstr(p, L"--preload ")) != NULL; p += 10)
      if (p == current || p[-1] == L' ') p[9] = L'=';
  }
  if (wcsstr(current, option)) {
    if (bun) SetEnvironmentVariableW(name, current);
    return;
  }
  int count = _snwprintf(value, 32768, current[0] ? L"%ls %ls" : L"%ls%ls", option, current);
  if (count > 0 && count < 32768) SetEnvironmentVariableW(name, value);
}

/* Node and Bun load Anvil's agent preload into each program the shell starts.
   In Pi, it reports the session file Pi writes, so revival can resume that Agent Session. */
static void set_agent_environment(TerminalHost *host, const char *datadir) {
  static wchar_t option[32800], short_path[32768];
  char script[32768];
  /* Pi sends program status (OSC 7501) only to a terminal that answers its query, and only the editor answers
     queries. The host reads the reports, so Pi may send them without asking. A value the user set stays. */
  if (!GetEnvironmentVariableW(L"PI_PROGRAM_STATUS", NULL, 0)) SetEnvironmentVariableW(L"PI_PROGRAM_STATUS", L"1");
  /* Pi sends OSC 8 hyperlinks only to terminals that it knows. Without them, it prints each link's URL after
     its label. The Terminal View opens OSC 8 links. */
  if (!GetEnvironmentVariableW(L"PI_HYPERLINKS", NULL, 0)) SetEnvironmentVariableW(L"PI_HYPERLINKS", L"1");
  /* Pi copies to the clipboard of its own PC, and sends OSC 52 only over SSH. With OSC 52, the editor gives the
     copy to the Controller's clipboard, also when the Controller uses the session from another Machine. */
  if (!GetEnvironmentVariableW(L"PI_CLIPBOARD_OSC52", NULL, 0)) SetEnvironmentVariableW(L"PI_CLIPBOARD_OSC52", L"1");
  /* Pi does not recognize Anvil's image support. Keep any explicit user choice. */
  wchar_t image_protocol[2];
  if (!GetEnvironmentVariableW(L"PI_IMAGE_PROTOCOL", image_protocol, 2))
    SetEnvironmentVariableW(L"PI_IMAGE_PROTOCOL", L"kitty");
  snprintf(script, sizeof(script), "%s/tools/agent-sessions/pi.cjs", datadir);
  wchar_t *report = wide_string(host->agent_report_path), *path = wide_string(script);
  DWORD attrs = path ? GetFileAttributesW(path) : INVALID_FILE_ATTRIBUTES;
  if (!report || attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY)) {
    host_log(host, "agent preload: unavailable at %s", script);
  } else {
    SetEnvironmentVariableW(L"ANVIL_TERMINAL_AGENT_REPORT", report);
    /* A Pi that started Anvil is not the Pi of this terminal. */
    SetEnvironmentVariableW(L"ANVIL_TERMINAL_AGENT_OWNER", NULL);
    /* Both option parsers treat a backslash as an escape. Both runtimes accept forward slashes. */
    DWORD length = GetShortPathNameW(path, short_path, 32768);
    for (wchar_t *p = path; *p; p++) if (*p == L'\\') *p = L'/';
    for (wchar_t *p = short_path; length && length < 32768 && *p; p++) if (*p == L'\\') *p = L'/';
    if (_snwprintf(option, 32800, L"--require \"%ls\"", path) > 0) prepend_environment_option(L"NODE_OPTIONS", option);
    /* Bun needs '=' for subcommands. It splits BUN_OPTIONS at spaces without quoting, so keep the short path. */
    if (length && length < 32768 && !wcschr(short_path, L' ') &&
        _snwprintf(option, 32800, L"--preload=%ls", short_path) > 0) prepend_environment_option(L"BUN_OPTIONS", option);
    else host_log(host, "agent preload: no path without spaces; Bun agents are not tracked");
  }
  free(report); free(path);
}

/* A saved screen is optional. Only adopt its grid after the whole screen is ready. */
static void restore_screen(TerminalHost *host, const size_t *lines) {
  GhosttyTerminal model = NULL;
  DWORD error;
  if (!anvil_terminal_snapshot_load(host->snapshot_path, host->project, host->id, &model, &error)) {
    host_log(host, "revival: no usable disk screen; start blank (error=%lu)", (unsigned long)error);
    return;
  }
  uint16_t cols = 0, rows = 0;
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_COLS, &cols);
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_ROWS, &rows);
  if (!cols || !rows || cols > 32767 || rows > 32767 ||
      !anvil_terminal_model_options(model, lines) || !prepare_revival(model, rows)) {
    ghostty_terminal_free(model);
    host_log(host, "revival: cannot prepare disk screen; start blank");
    return;
  }
  host->model = model;
  host->size.cols = cols; host->size.rows = rows;
  host_log(host, "revival: restored disk screen; start new shell");
}

int anvil_terminal_host_main(int argc, char **argv) {
  if ((argc != 14 && argc != 15) || !anvil_terminal_id_valid(argv[2]) || strlen(argv[4]) > 32000) return 1;
  bool revive = argc == 15 && !strcmp(argv[14], "--revive");
  if (argc == 15 && !revive && strcmp(argv[14], "--prepared")) return 1;
  char expected_pipe[128]; snprintf(expected_pipe, sizeof(expected_pipe), "\\\\.\\pipe\\anvil-terminal-%s", argv[2]);
  if (strcmp(argv[3], expected_pipe) != 0) return 1;
  TerminalHost host = { .busy = true, .id = argv[2], .pipe_name = argv[3], .shell = argv[5],
    .cwd = argv[6], .project = argv[12], .activity = (int64_t)time(NULL), .prepared = argc == 15 && !revive };
  InitializeCriticalSection(&host.lock); InitializeCriticalSection(&host.input_lock);
  InitializeConditionVariable(&host.ready); InitializeConditionVariable(&host.space);
  host.controller = host.editor_client = -1;
  for (int i = 0; i < MAX_CLIENTS; i++) host.clients[i].host = &host;
  DWORD computer_size = sizeof(host.computer);
  if (!GetComputerNameA(host.computer, &computer_size)) snprintf(host.computer, sizeof(host.computer), "This PC");
  const char *directories[] = { "logs", "terminal-sessions" };
  for (size_t i = 0; i < 2; i++) {
    char dir[32768]; snprintf(dir, sizeof(dir), "%s/%s", argv[4], directories[i]);
    wchar_t *wide = wide_string(dir);
    if (wide) CreateDirectoryW(wide, NULL);
    free(wide);
  }
  snprintf(host.log_path, sizeof(host.log_path), "%s/logs/terminal-session-%s.log", argv[4], argv[2]);
  snprintf(host.record_path, sizeof(host.record_path), "%s/terminal-sessions/%s.lua", argv[4], argv[2]);
  snprintf(host.snapshot_path, sizeof(host.snapshot_path), "%s/terminal-sessions/%s.snapshot", argv[4], argv[2]);
  snprintf(host.agent_report_path, sizeof(host.agent_report_path), "%s/terminal-sessions/%s.agent", argv[4], argv[2]);
  snprintf(host.last_cwd, sizeof(host.last_cwd), "%s", host.cwd);
  uint8_t nonce[16];
  if (random_bytes(nonce, sizeof(nonce)))
    for (size_t i = 0; i < sizeof(nonce); i++) snprintf(host.nonce + i * 2, 3, "%02x", nonce[i]);
  host_log(&host, "start");
  host_log(&host, "ConPTY runtime: %s/conpty", argv[13]);
  set_agent_environment(&host, argv[13]);
  /* Overwrite inherited context when an Anvil Terminal starts another Anvil. */
  SetEnvironmentVariableA("ANVIL_TERMINAL_ID", host.id);
  char host_pid[16];
  snprintf(host_pid, sizeof(host_pid), "%lu", (unsigned long)GetCurrentProcessId());
  SetEnvironmentVariableA("ANVIL_TERMINAL_HOST_PID", host_pid);
  wchar_t *terminal_project = wide_string(host.project);
  SetEnvironmentVariableW(L"ANVIL_TERMINAL_PROJECT", terminal_project);
  free(terminal_project);
  BOOL in_job = FALSE;
  if (IsProcessInJob(GetCurrentProcess(), NULL, &in_job) && in_job)
    host_log(&host, "breakaway unavailable: host remains in parent job");
  host.size = (AnvilTerminalSize){ (uint16_t)atoi(argv[7]), (uint16_t)atoi(argv[8]),
    (uint32_t)strtoul(argv[9], NULL, 10), (uint32_t)strtoul(argv[10], NULL, 10) };
  size_t lines = (size_t)strtoull(argv[11], NULL, 10);
  const size_t *scrollback = strcmp(argv[11], "-1") == 0 ? NULL : &lines;
  DWORD error = 0, exit_code = 1;
  HANDLE revival_lock = NULL;
  bool ever_running = false;
  /* The first instance proves that this host owns the name. Each Client then gets its own instance. */
  const DWORD pipe_mode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS;
  host.listen = CreateNamedPipeA(argv[3], PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED |
    FILE_FLAG_FIRST_PIPE_INSTANCE, pipe_mode, MAX_CLIENTS, 65536, 65536, 0, NULL);
  if (host.listen == INVALID_HANDLE_VALUE) host.listen = NULL;
  OVERLAPPED accept = {0}; bool accepting = false, connected = false;
  accept.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!host.listen || !accept.hEvent) goto cleanup;
  if (revive) {
    revival_lock = registry_lock(host.id);
    if (!revival_lock || registry_host_live(&host)) { error = ERROR_PIPE_BUSY; goto cleanup; }
    char *record = read_text(host.record_path, 1024 * 1024);
    bool recovery_ok = record && anvil_terminal_recovery_parse(record, &host.recovery.saved);
    bool legacy_pi = recovery_ok && !host.recovery.saved.pid && strstr(record, "\n  busy = true,") &&
      strstr(record, "\n  agent_app = \"pi\",");
    free(record);
    if (!recovery_ok) { error = ERROR_INVALID_DATA; goto cleanup; }
    char *report = read_text(host.agent_report_path, sizeof(host.recovery.saved.agent));
    /* Preserve the legacy selection across another host death or Client detach.
       The replacement shell has no live Pi status to authorize a second fallback. */
    DWORD pid;
    if (legacy_pi && report && sscanf(report, "pid=%lu", &pid) == 1) host.recovery.saved.pid = pid;
    if (report && (legacy_pi || !host.recovery.saved.has_agent || anvil_terminal_agent_newer(host.recovery.saved.agent, report))) {
      strcpy(host.recovery.saved.agent, report);
    }
    if (!anvil_terminal_agent_matches(host.recovery.saved.agent, host.recovery.saved.pid)) host.recovery.saved.agent[0] = 0;
    if (host.recovery.saved.agent[0]) claim_name(&host, host.recovery.saved.agent);
    free(report);
    if (host.recovery.claim_name[0]) {
      char marker[64];
      snprintf(marker, sizeof(marker), "\033]7502;%s\007", host.id);
      SetEnvironmentVariableA("ANVIL_PI_RESUME_END", marker);
    }
    try_claim(&host);
    host.recovery.held = host.recovery.starting = true;
    host.recovery.session_generation = anvil_session_end_generation();
    restore_screen(&host, scrollback);
  }
  AnvilTerminalSize size = host.size;
  if (!host.model && !anvil_terminal_model_new(&host.model, size.cols, size.rows, size.cell_width,
        size.cell_height, scrollback, &terminal_allocator)) goto cleanup;
  host_log(&host, "screen resize: keep scrollback outside the live ConPTY grid");
  /* A revived shell starts at the restored screen size, which client resizes compare against. */
  host.pty.cols = size.cols; host.pty.rows = size.rows;
  if (!size.cols || !size.rows || size.cols > 32767 || size.rows > 32767 || !size.cell_width || !size.cell_height ||
      !anvil_conpty_start(&host.pty, argv[5], argv[6], argv[13], host.nonce, &error)) goto cleanup;
  anvil_session_end_watch_process(host.pty.process);
  if (!write_registry(&host)) goto cleanup;
  if (revival_lock) { ReleaseMutex(revival_lock); CloseHandle(revival_lock); revival_lock = NULL; }
  host_log(&host, "shell integration: %s", host.pty.shell_integration ? "on" : "off");
  host.reader = CreateThread(NULL, 0, host_reader, &host, 0, NULL);
  if (!host.reader) goto cleanup;
  ever_running = true;
  exit_code = 0;
  uint64_t exited_at = 0, drain_started = 0, idle_since = GetTickCount64(), busy_probe_at = 0;
  /* Title changes reach the record at most once a second, and typing at most once a minute. */
  uint64_t title_probe_at = 0, title_written_at = 0, input_seen = 0, registry_retry_at = 0;
  int64_t activity_written = host.activity;
  bool title_pending = false;
  /* Agent status reaches the record at most every 200 ms. */
  LONG agent_written = 0;
  uint64_t agent_written_at = 0;
  char agent_logged[sizeof(host.agent.state)] = "";
  bool exit_queued = false, final_snapshot_saved = false;
  bool session_ending = false;
  host.prepared_deadline = GetTickCount64() + 30000;
  while (!host.stop) {
    bool ending = anvil_session_end_pending();
    if (ending != session_ending) {
      session_ending = ending;
      host_log(&host, "Windows session end: %s", ending ? "protect recovery record" : "canceled; resume writes");
      /* Save the screen before shutdown output replaces it. On cancellation, publish the live record again. */
      if (ending) {
        save_snapshot(&host, false);
        host.snapshot_frozen = true;
      } else {
        busy_probe_at = 0;
        if (!host.shell_interrupted) {
          host.snapshot_frozen = false;
          save_snapshot(&host, false);
        }
      }
    }
    if (InterlockedExchange(&host.project_requested, 0)) {
      /* The screen file names its Project, and revival compares it with the record. Save both. */
      EnterCriticalSection(&host.lock);
      strcpy(host.moved_project, host.next_project);
      LeaveCriticalSection(&host.lock);
      host.project = host.moved_project;
      host_log(&host, "moved to another Project");
      if (!save_snapshot(&host, false)) write_registry(&host);
    }
    /* DETACH also confirms adoption of a prepared shell. An ordinary live host
       already has a record: a blocked replacement must retry, not kill Pi. */
    if (InterlockedExchange(&host.activate_requested, 0) && host.prepared) {
      host.prepared = false;
      busy_probe_at = 0;
      EnterCriticalSection(&host.lock); host.status_pending = true; LeaveCriticalSection(&host.lock);
      host_log(&host, "prepared shell activated");
      if (!write_registry(&host)) { host.explicit_close = true; break; }
    }
    uint64_t now = GetTickCount64();
    for (int i = 0; i < MAX_CLIENTS; i++) {
      HostClient *client = &host.clients[i];
      if (client->used && InterlockedCompareExchange(&client->stop, 0, 0)) {
        reap_client(client); write_registry(&host); idle_since = now;
      }
    }
    bool registry_requested = InterlockedExchange(&host.registry_requested, 0) != 0;
    if (registry_requested || (InterlockedCompareExchange(&host.registry_failed, 0, 0) && now >= registry_retry_at)) {
      write_registry(&host);
      registry_retry_at = GetTickCount64() + 1000;
      if (registry_requested) idle_since = 0;
    }
    EnterCriticalSection(&host.lock);
    bool attached = any_attached(&host);
    LeaveCriticalSection(&host.lock);
    int free_slot = -1, used = 0;
    for (int i = MAX_CLIENTS - 1; i >= 0; i--) {
      if (host.clients[i].used) used++; else free_slot = i;
    }
    if (host.prepared && !used && now >= host.prepared_deadline) {
      host.explicit_close = true;
      host_log(&host, "unused prepared shell had no client");
      break;
    }
    if (free_slot >= 0 && !accepting && !connected && !exited_at) {
      /* All instances can be busy for a moment, until the monitor reaps a stopped Client. */
      if (!host.listen) host.listen = CreateNamedPipeA(argv[3], PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
        pipe_mode, MAX_CLIENTS, 65536, 65536, 0, NULL);
      if (host.listen == INVALID_HANDLE_VALUE) host.listen = NULL;
      if (host.listen) {
        ResetEvent(accept.hEvent);
        BOOL ok = ConnectNamedPipe(host.listen, &accept);
        DWORD connect_error = ok ? ERROR_SUCCESS : GetLastError();
        accepting = !ok && connect_error == ERROR_IO_PENDING;
        connected = ok || connect_error == ERROR_PIPE_CONNECTED;
        if (!accepting && !connected) { CloseHandle(host.listen); host.listen = NULL; }
      }
    }
    if (accepting && WaitForSingleObject(accept.hEvent, 0) == WAIT_OBJECT_0) {
      DWORD done = 0;
      connected = GetOverlappedResult(host.listen, &accept, &done, FALSE) != FALSE;
      accepting = false;
      if (!connected) { CloseHandle(host.listen); host.listen = NULL; }
    }
    if (connected && free_slot >= 0) {
      /* The Client's thread reads its HELLO, so a slow Client cannot stall the shell or the other Clients. */
      connected = false;
      HostClient *client = &host.clients[free_slot];
      EnterCriticalSection(&host.lock);
      uint32_t epoch = client->epoch;
      memset(client, 0, sizeof(*client));
      client->host = &host; client->epoch = epoch; client->used = true;
      LeaveCriticalSection(&host.lock);
      /* The pipe owns the handle, also when its setup fails. */
      bool ok = anvil_ipc_pipe_init(&client->pipe, host.listen, ANVIL_TERMINAL_PROTOCOL_VERSION,
        ANVIL_TERMINAL_MAX_PAYLOAD);
      host.listen = NULL;
      if (ok) client->reader = CreateThread(NULL, 0, host_client, client, 0, NULL);
      if (!client->reader) InterlockedExchange(&client->stop, 1);
      idle_since = 0;
    }
    bool shell_exited = WaitForSingleObject(host.pty.process, 0) == WAIT_OBJECT_0;
    /* Check after blocking saves and Client cleanup. The notifier observes the shell at cancellation,
       so an exit typed after cancellation is not mistaken for an interrupted shell. */
    EnterCriticalSection(&host.lock);
    if (shell_exited) check_agent_stopped(&host);
    bool stopped = host.recovery.stopped && host.command_generation == host.recovery.command_generation;
    LeaveCriticalSection(&host.lock);
    bool killed = shell_exited && !ending && !exited_at && !host.shell_interrupted && (stopped || pi_outlived_shell(&host));
    if (killed) host_log(&host, "the shell ended with its Pi; treat it as interrupted");
    if (!exited_at && !host.shell_interrupted && (killed || anvil_session_end_interrupted())) {
      EnterCriticalSection(&host.lock);
      host.recovery.held = true;
      host.recovery.session_generation = anvil_session_end_generation();
      LeaveCriticalSection(&host.lock);
      host.shell_interrupted = true;
      if (!host.snapshot_at) save_snapshot(&host, false);
      host.snapshot_frozen = true;
      host_log(&host, "the shell was interrupted; preserve its recovery record");
    }
    ending = anvil_session_end_pending();
    if (!ending && host.shell_interrupted) {
      host_log(&host, "the shell is lost; keep the Pane for revival");
      break;
    }
    if (!ending && !exited_at && shell_exited) {
      /* An intentional shell exit must not leave an older Pi waiting for revival. A revived shell that ends
         before any command of its own, such as one that a PowerShell Store update ends, keeps the copy for
         the next revival. Only the resume command itself may have started. */
      EnterCriticalSection(&host.lock);
      bool keep = host.recovery.held && host.recovery.starting && host.command_generation <=
        (host.recovery.resuming ? host.recovery.resume_generation : host.recovery.command_generation);
      if (!keep) host.recovery.held = host.recovery.starting = host.recovery.resuming = host.recovery.stopped = false;
      host.interrupted_pid = 0;
      host.interrupted_command[0] = host.interrupted_input[0] = 0;
      LeaveCriticalSection(&host.lock);
      host.shell_ended = true;
      exited_at = now; GetExitCodeProcess(host.pty.process, &exit_code); drain_started = now;
      host.console_close = CreateThread(NULL, 0, close_console, &host, 0, NULL);
      host_log(&host, "shell exit code=%lu; drain", (unsigned long)exit_code);
      if (keep) host_log(&host, "revived shell ended before its first command; keep the recovery copy");
    }
    if (!ending && !exited_at && host.reader_done) {
      host_log(&host, "failure: ConPTY output ended while shell was running"); break;
    }
    if (!anvil_session_end_pending() && exited_at && !exit_queued) {
      uint64_t last = InterlockedCompareExchange64(&host.last_output, 0, 0);
      bool backpressured = host.backpressured != 0;
      if (backpressured) drain_started = now;
      if ((now - exited_at >= ANVIL_TERMINAL_DRAIN_QUIET_MS &&
           now - last >= ANVIL_TERMINAL_DRAIN_QUIET_MS && host.reader_done) ||
          (!backpressured && now - drain_started >= ANVIL_TERMINAL_DRAIN_MAX_MS)) {
        join_reader(&host);
        if (!host.explicit_close) final_snapshot_saved = save_snapshot(&host, true);
        AnvilTerminalExited exited = { exit_code };
        EnterCriticalSection(&host.lock);
        bool queued = false;
        for (int i = 0; i < MAX_CLIENTS; i++)
          if (host.clients[i].attached)
            queued = queue_record(&host.clients[i], ANVIL_TERMINAL_EXITED, &exited, sizeof(exited)) || queued;
        LeaveCriticalSection(&host.lock);
        exit_queued = true;
        if (!queued) break;
      }
    }
    uint64_t sent_at = InterlockedCompareExchange64(&host.exit_sent_ms, 0, 0);
    if (exit_queued && (!attached || (sent_at && now - sent_at > 3000))) break;
    /* Unused shells need no process scans. A prepared program needs them to clear stale agent status. */
    if ((!host.prepared || InterlockedCompareExchange(&host.agent_revision, 0, 0)) &&
        !exited_at && now >= busy_probe_at) {
      busy_probe_at = now + (attached ? 500 : 2000);
      /* Take the request before the snapshot. A cached idle status cannot release it. */
      LONG editor_request = InterlockedExchange(&host.editor_request, 0);
      char command[16384];
      DWORD command_pid = 0;
      /* A child process covers any shell. The integrated shell's marks also cover
         commands that run inside the shell, such as PowerShell's Start-Sleep. */
      FILETIME written;
      char *report = read_text_at(host.agent_report_path, sizeof(host.recovery.saved.agent), &written);
      FILETIME previous = host.interrupted_created;
      bool busy = shell_busy(&host, command, sizeof(command), &command_pid, report, &written);
      busy = busy || InterlockedCompareExchange(&host.command_running, 0, 0);
      bool reused = command_pid && command_pid == host.interrupted_pid && CompareFileTime(&previous, &host.interrupted_created);
      bool command_changed = reused || strcmp(command, host.interrupted_command) != 0 || command_pid != host.interrupted_pid;
      if (command_changed) { strcpy(host.interrupted_command, command); host.interrupted_pid = command_pid; }
      EnterCriticalSection(&host.lock);
      if (check_agent_stopped(&host)) command_changed = true;
      if (reused && !host.recovery.held) host.recovery.saved.agent[0] = 0;
      /* A launcher can outlive the Pi that stopped. */
      bool reported = live_agent_matches(&host, report, &written) &&
        !(host.recovery.stopped && !strcmp(report, host.recovery.saved.agent));
      /* Use this fresh process probe, not cached busy state, when a canceled shutdown releases recovery. */
      bool release = command_pid || host.command_running || host.command_generation != host.recovery.command_generation;
      if (host.recovery.starting) {
        if (attached && try_claim(&host)) command_changed = true;
        release = reported || host.command_generation != host.recovery.command_generation;
        if (host.recovery.resuming) {
          bool completed = host.command_generation >= host.recovery.resume_generation &&
            !host.command_running && host.command_finished > 0;
          if ((host.recovery.resume_pid || host.recovery.resume_ended) && !command_pid && !busy) completed = true;
          release = reported || host.command_generation > host.recovery.resume_generation;
          /* A prompt after a failed launch is not evidence that Pi opened and closed
             the conversation. Keep it until the user starts a different command. */
          if (!release && completed && anvil_session_end_generation() == host.recovery.resume_session_generation) {
            host.recovery.resuming = false;
            host.recovery.claim_name[0] = 0;
            host.recovery.command_generation = host.command_generation;
            command_changed = true;
            host_log(&host, "Pi resume command ended without a verified report; keep recovery");
          }
          if (command_pid && !host.recovery.resume_pid &&
              (!host.pty.shell_integration || host.command_generation >= host.recovery.resume_generation))
            host.recovery.resume_pid = command_pid;
        }
      }
      if (!anvil_session_end_pending() && host.recovery.held && release) {
        host.recovery.held = host.recovery.starting = host.recovery.resuming = host.recovery.stopped = false;
        host.recovery.session_generation = anvil_session_end_generation();
        command_changed = true;
        host_log(&host, "Windows session recovery: live or new command released the interrupted command");
      }
      if (!host.recovery.held && reported && (strcmp(report, host.recovery.saved.agent) || !host.recovery.agent_created[0])) {
        checkpoint_command(&host, report, &written);
        command_changed = true;
      }
      if (!host.recovery.held && reported) watch_agent(&host);
      bool busy_changed = host.busy != busy;
      if (busy_changed) {
        host.busy = busy;
        host.status_pending = true;
      }
      /* The agent's records end with the program, as at a prompt. Pi clears them when it quits normally. */
      if (!busy && !host.recovery.stopped) clear_agent(&host);
      if (editor_request) {
        /* The answer goes to the Client that asked, while it stays connected. */
        uint32_t token = (uint32_t)editor_request;
        HostClient *asker = host.editor_client >= 0 ? &host.clients[host.editor_client] : NULL;
        bool live = asker && asker->attached && asker->epoch == host.editor_epoch;
        if (!busy && live && queue_room(asker, sizeof(token)) &&
            queue_record(asker, ANVIL_TERMINAL_EDITOR_READY, &token, sizeof(token))) {
          host_log(&host, "editor request: command ended, ready");
        } else if (live) {
          InterlockedCompareExchange(&host.editor_request, editor_request, 0);
        }
      }
      LeaveCriticalSection(&host.lock);
      free(report);
      if (busy_changed) host.activity = (int64_t)time(NULL);
      if (command_changed || busy_changed) {
        write_registry(&host);
        activity_written = host.activity;
      }
      if (attached || busy) idle_since = 0;
      else if (!idle_since) idle_since = now;
      uint64_t last = InterlockedCompareExchange64(&host.last_output, 0, 0);
      if (idle_since && now - idle_since >= ORPHAN_GRACE_MS && now >= last && now - last >= ORPHAN_GRACE_MS) {
        host_log(&host, "idle orphan grace expired"); break;
      }
    }
    EnterCriticalSection(&host.lock);
    /* Never block the monitor on a full client queue. Send the latest status later. */
    if (host.status_pending) {
      for (int i = 0; i < MAX_CLIENTS; i++) if (host.clients[i].attached) host.clients[i].status_pending = true;
      host.status_pending = false;
    }
    for (int i = 0; i < MAX_CLIENTS; i++) {
      HostClient *client = &host.clients[i];
      if (!client->status_pending || !queue_room(client, sizeof(AnvilTerminalStatus))) continue;
      AnvilTerminalStatus status; fill_status(&host, &status);
      if (queue_record(client, ANVIL_TERMINAL_STATUS, &status, sizeof(status))) client->status_pending = false;
    }
    LeaveCriticalSection(&host.lock);
    if (!exited_at && now >= title_probe_at) {
      title_probe_at = now + 250;
      char title[sizeof(host.title)] = "";
      EnterCriticalSection(&host.lock);
      GhosttyString text = {0};
      if (ghostty_terminal_get(host.model, GHOSTTY_TERMINAL_DATA_TITLE, &text) == GHOSTTY_SUCCESS && text.ptr) {
        size_t length = text.len < sizeof(title) ? text.len : sizeof(title) - 1;
        memcpy(title, text.ptr, length);
        title[length] = 0;
      }
      /* The shell can set its own title as soon as Pi ends. Keep Pi's title when Pi stopped. */
      check_agent_stopped(&host);
      if (host.recovery.stopped) strcpy(title, host.title);
      LeaveCriticalSection(&host.lock);
      /* The Tab animates these ten frames locally. Publish one stable frame. */
      if ((unsigned char)title[0] == 0xe2 && (unsigned char)title[1] == 0xa0 && title[2] &&
          strchr("\x8b\x99\xb9\xb8\xbc\xb4\xa6\xa7\x87\x8f", (unsigned char)title[2]))
        title[2] = (char)0x8b;
      if (strcmp(title, host.title)) {
        strcpy(host.title, title);
        host.activity = (int64_t)time(NULL);
        title_pending = true;
      }
      uint64_t input = (uint64_t)InterlockedCompareExchange64(&host.last_input, 0, 0);
      if (input != input_seen) {
        input_seen = input;
        host.activity = (int64_t)time(NULL);
      }
      if ((title_pending && now - title_written_at >= 1000) || host.activity - activity_written >= 60) {
        write_registry(&host);
        title_pending = false;
        title_written_at = now;
        activity_written = host.activity;
      }
    }
    LONG agent_revision = InterlockedCompareExchange(&host.agent_revision, 0, 0);
    if (agent_revision != agent_written && now - agent_written_at >= 200) {
      agent_written = agent_revision;
      agent_written_at = now;
      write_registry(&host);
      EnterCriticalSection(&host.lock);
      char state[sizeof(host.agent.state)]; strcpy(state, host.agent.state);
      LeaveCriticalSection(&host.lock);
      if (strcmp(state, agent_logged)) {
        host_log(&host, "agent status: %s", state[0] ? state : "none");
        strcpy(agent_logged, state);
      }
    }
    uint64_t revision = InterlockedCompareExchange64(&host.model_revision, 0, 0);
    if (!host.prepared && host.model && revision != host.snapshot_revision && now - host.snapshot_at >= 20000)
      save_snapshot(&host, false);
    /* A Client connection wakes the loop at once. Output reaches Clients without this loop. The status and
       registry flags that other threads set need a short tick only while the shell has recent output or input. */
    uint64_t output_at = (uint64_t)InterlockedCompareExchange64(&host.last_output, 0, 0);
    uint64_t input_at = (uint64_t)InterlockedCompareExchange64(&host.last_input, 0, 0);
    uint64_t recent = output_at > input_at ? output_at : input_at;
    DWORD tick = recent + 1000 > now || exited_at ? 10 : 50;
    if (accepting) WaitForSingleObject(accept.hEvent, tick);
    else Sleep(tick);
  }
cleanup:
  if (revival_lock) { ReleaseMutex(revival_lock); CloseHandle(revival_lock); }
  host_log(&host, "exit Windows error=%lu", (unsigned long)error);
  stop_host(&host);
  if (accepting) {
    CancelIoEx(host.listen, &accept);
    DWORD done; GetOverlappedResult(host.listen, &accept, &done, TRUE);
  }
  if (accept.hEvent) CloseHandle(accept.hEvent);
  if (host.explicit_close || host.prepared) delete_registry(&host);
  /* Keep draining until ClosePseudoConsole releases its output sink. */
  anvil_conpty_kill(&host.pty);
  if (host.pty.pseudoconsole && !host.console_close)
    host.console_close = CreateThread(NULL, 0, close_console, &host, 0, NULL);
  if (host.console_close && WaitForSingleObject(host.console_close, 5000) == WAIT_TIMEOUT) {
    host_log(&host, "failure: ConPTY close timeout; end host"); ExitProcess(1);
  }
  join_reader(&host);
  if (!host.explicit_close && ever_running && (!final_snapshot_saved ||
      host.snapshot_revision != (uint64_t)InterlockedCompareExchange64(&host.model_revision, 0, 0)))
    save_snapshot(&host, true);
  for (int i = 0; i < MAX_CLIENTS; i++) if (host.clients[i].used) reap_client(&host.clients[i]);
  if (host.console_close) { CloseHandle(host.console_close); host.pty.pseudoconsole = NULL; }
  anvil_session_end_watch_process(NULL);
  anvil_conpty_close(&host.pty);
  if (host.recovery.claim) CloseHandle(host.recovery.claim);
  if (host.recovery.agent) CloseHandle(host.recovery.agent);
  if (host.listen) CloseHandle(host.listen);
  if (host.model) ghostty_terminal_free(host.model);
  DeleteCriticalSection(&host.lock); DeleteCriticalSection(&host.input_lock);
  if (host.prepared && host.explicit_close) {
    wchar_t *path = wide_string(host.log_path);
    if (path) { DeleteFileW(path); free(path); }
  }
  return (int)exit_code;
}

/* Windows argv quoting, including quotes and trailing backslashes. */
static size_t quote_arg(wchar_t *out, const wchar_t *arg) {
  size_t n = 0; out[n++] = L'"';
  while (*arg) {
    size_t slashes = 0; while (*arg == L'\\') { slashes++; arg++; }
    size_t count = (*arg == L'"' || !*arg) ? slashes * 2 : slashes;
    while (count--) out[n++] = L'\\';
    if (*arg == L'"') out[n++] = L'\\';
    if (*arg) out[n++] = *arg++;
  }
  out[n++] = L'"'; return n;
}

static bool host_connect(AnvilIPCPipe *pipe, HANDLE process, DWORD host_pid,
                         DWORD *shell_pid, const char *id, AnvilTerminalSize *size,
                         const AnvilTerminalClientInfo *info, const char *pane, bool replay, uint32_t *client_id,
                         DWORD timeout_ms, DWORD *error) {
  if (client_id) *client_id = 0;
  if (!anvil_terminal_id_valid(id)) { *error = ERROR_INVALID_DATA; return false; }
  char name[128]; snprintf(name, sizeof(name), "\\\\.\\pipe\\anvil-terminal-%s", id);
  uint64_t deadline = GetTickCount64() + timeout_ms;
  HANDLE handle = INVALID_HANDLE_VALUE;
  *error = ERROR_PIPE_NOT_CONNECTED;
  while (GetTickCount64() < deadline && WaitForSingleObject(process, 0) == WAIT_TIMEOUT) {
    handle = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
      FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, NULL);
    if (handle != INVALID_HANDLE_VALUE) break;
    *error = GetLastError();
    if (*error != ERROR_PIPE_BUSY && *error != ERROR_FILE_NOT_FOUND) return false;
    WaitNamedPipeA(name, 20); Sleep(1);
  }
  if (handle == INVALID_HANDLE_VALUE) {
    /* A running host that did not open its pipe in time is slow, not taken by another client. */
    if ((*error == ERROR_PIPE_BUSY || *error == ERROR_FILE_NOT_FOUND) && WaitForSingleObject(process, 0) == WAIT_TIMEOUT)
      *error = ERROR_TIMEOUT;
    return false;
  }
  ULONG server = 0;
  if (!GetNamedPipeServerProcessId(handle, &server) || server != host_pid ||
      WaitForSingleObject(process, 0) != WAIT_TIMEOUT) {
    CloseHandle(handle); *error = ERROR_ACCESS_DENIED; return false;
  }
  if (!anvil_ipc_pipe_init(pipe, handle, ANVIL_TERMINAL_PROTOCOL_VERSION, ANVIL_TERMINAL_MAX_PAYLOAD)) {
    *error = ERROR_NOT_ENOUGH_MEMORY; return false;
  }
  pipe->timeout_ms = timeout_ms;
  AnvilTerminalHello hello = { .size = *size, .client_pid = GetCurrentProcessId(), .replay = replay };
  if (replay && client_id) hello.replay |= ANVIL_TERMINAL_REPLAY_CLIENT_ID;
  memcpy(hello.id, id, sizeof(hello.id));
  char extra[sizeof(AnvilTerminalClientInfo) + 32];
  uint32_t length = 0;
  if (info) { memcpy(extra, info, sizeof(*info)); length += sizeof(*info); }
  if (pane && *pane) { memcpy(extra + length, pane, 32); length += 32; }
  if (!anvil_ipc_pipe_write(pipe, ANVIL_TERMINAL_HELLO, &hello, sizeof(hello), extra, length)) {
    *error = GetLastError(); return false;
  }
  AnvilIPCHeader header; AnvilTerminalWelcomeClient response = {0};
  if (!anvil_ipc_pipe_read(pipe, &header, &response, sizeof(response))) {
    *error = GetLastError();
    if (!*error) *error = ERROR_PIPE_NOT_CONNECTED;
    /* Detached hosts keep their old executable. They reject the optional HELLO flag. */
    if (replay && client_id && (*error == ERROR_BROKEN_PIPE || *error == ERROR_PIPE_NOT_CONNECTED || *error == ERROR_NO_DATA)) {
      anvil_ipc_pipe_close(pipe);
      return host_connect(pipe, process, host_pid, shell_pid, id, size, info, pane, replay, NULL, timeout_ms, error);
    }
    return false;
  }
  AnvilTerminalWelcome welcome = response.welcome;
  if (header.type != ANVIL_TERMINAL_WELCOME ||
      (header.size != sizeof(welcome) && (!client_id || header.size != sizeof(response) || !response.client_id)) ||
      welcome.host_pid != host_pid || !welcome.shell_pid || welcome.state != 1 ||
      !welcome.size.cols || !welcome.size.rows || welcome.size.cols > 32767 || welcome.size.rows > 32767 ||
      !welcome.size.cell_width || !welcome.size.cell_height) {
    *error = ERROR_INVALID_DATA; return false;
  }
  *shell_pid = welcome.shell_pid; pipe->timeout_ms = INFINITE;
  if (client_id) *client_id = response.client_id;
  *size = welcome.size;
  *error = ERROR_SUCCESS; return true;
}

bool anvil_terminal_host_connect(AnvilIPCPipe *pipe, HANDLE process, DWORD host_pid,
                                 DWORD *shell_pid, const char *id, AnvilTerminalSize *size, const char *pane, uint32_t *client_id, DWORD *error) {
  return host_connect(pipe, process, host_pid, shell_pid, id, size, NULL, pane, true, client_id, CONNECT_TIMEOUT_MS, error);
}

bool anvil_terminal_host_connect_as(AnvilIPCPipe *pipe, HANDLE process, DWORD host_pid, DWORD *shell_pid,
                                    const char *id, AnvilTerminalSize *size, const AnvilTerminalClientInfo *info,
                                    const char *pane, DWORD *error) {
  return host_connect(pipe, process, host_pid, shell_pid, id, size, info, pane, true, NULL, CONNECT_TIMEOUT_MS, error);
}

bool anvil_terminal_host_control(HANDLE process, DWORD host_pid, const char *id,
                                 uint16_t type, uint32_t client_id, DWORD *error) {
  AnvilIPCPipe pipe = {0}; DWORD shell_pid; AnvilTerminalSize size = {0};
  bool ok = host_connect(&pipe, process, host_pid, &shell_pid, id, &size, NULL, NULL, false, NULL, CONNECT_TIMEOUT_MS, error);
  if (ok) {
    pipe.timeout_ms = 5000;
    ok = anvil_ipc_pipe_write(&pipe, type, client_id ? &client_id : NULL, client_id ? sizeof(client_id) : 0, NULL, 0);
    if (!ok) *error = GetLastError();
  }
  anvil_ipc_pipe_close(&pipe);
  return ok;
}

bool anvil_terminal_host_launch(AnvilIPCPipe *pipe, HANDLE *process,
                                DWORD *host_pid, DWORD *shell_pid, uint64_t *replay_bytes,
                                char id[ANVIL_TERMINAL_ID_LENGTH + 1],
                                const char *userdir, const char *project, const char *shell, const char *cwd,
                                const char *datadir,
                                const wchar_t *environment, AnvilTerminalLaunch launch,
                                AnvilTerminalSize *size, const size_t *scrollback_lines,
                                const AnvilTerminalClientInfo *client, uint32_t *client_id, DWORD *error) {
  uint8_t random[16]; char name[128];
  if (launch == ANVIL_HOST_REVIVE) {
    if (!anvil_terminal_id_valid(id)) { *error = ERROR_INVALID_DATA; return false; }
  } else {
    if (!random_bytes(random, sizeof(random))) { *error = ERROR_GEN_FAILURE; return false; }
    for (size_t i = 0; i < sizeof(random); i++) snprintf(id + i * 2, 3, "%02x", random[i]);
  }
  snprintf(name, sizeof(name), "\\\\.\\pipe\\anvil-terminal-%s", id);
  wchar_t exe[32768]; DWORD exe_len = GetModuleFileNameW(NULL, exe, 32768);
  if (!exe_len || exe_len * 2 + 3 >= 32768) { *error = ERROR_FILENAME_EXCED_RANGE; return false; }
  char cols[16], rows[16], cw[16], ch[16], lines[32];
  snprintf(cols, sizeof(cols), "%u", size->cols); snprintf(rows, sizeof(rows), "%u", size->rows);
  snprintf(cw, sizeof(cw), "%u", size->cell_width); snprintf(ch, sizeof(ch), "%u", size->cell_height);
  if (scrollback_lines) snprintf(lines, sizeof(lines), "%zu", *scrollback_lines); else strcpy(lines, "-1");
  const char *args[] = { "--terminal-session", id, name, userdir, shell ? shell : "",
    cwd ? cwd : "", cols, rows, cw, ch, lines, project ? project : "", datadir,
    launch == ANVIL_HOST_REVIVE ? "--revive" : "--prepared" };
  wchar_t *command = calloc(32768, sizeof(wchar_t));
  if (!command) { *error = ERROR_NOT_ENOUGH_MEMORY; return false; }
  size_t n = quote_arg(command, exe);
  bool valid = true;
  size_t arg_count = sizeof(args) / sizeof(args[0]) - (launch == ANVIL_HOST_NEW);
  for (size_t i = 0; i < arg_count; i++) {
    wchar_t *arg = wide_string(args[i]);
    if (!arg || n + wcslen(arg) * 2 + 4 >= 32768) { free(arg); valid = false; break; }
    command[n++] = L' '; n += quote_arg(command + n, arg); free(arg);
  }
  STARTUPINFOW startup = { .cb = sizeof(startup) }; PROCESS_INFORMATION info = {0};
  DWORD flags = CREATE_BREAKAWAY_FROM_JOB | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT;
  wchar_t *first_command = _wcsdup(command);
  BOOL created = valid && first_command && CreateProcessW(exe, first_command, NULL, NULL, FALSE, flags,
    (void *)environment, NULL, &startup, &info);
  DWORD launch_error = GetLastError(); free(first_command);
  if (!created && valid && launch_error == ERROR_ACCESS_DENIED) {
    created = CreateProcessW(exe, command, NULL, NULL, FALSE, CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
      (void *)environment, NULL, &startup, &info);
    launch_error = GetLastError();
  }
  *error = valid ? launch_error : ERROR_INVALID_PARAMETER; free(command);
  if (!created) return false;
  CloseHandle(info.hThread); *process = info.hProcess; *host_pid = info.dwProcessId;
  *replay_bytes = 0;
  if (launch == ANVIL_HOST_REVIVE) { size->cols = 0; size->rows = 0; }
  return host_connect(pipe, *process, *host_pid, shell_pid, id, size, client, NULL, true, client_id, LAUNCH_TIMEOUT_MS, error);
}

void anvil_terminal_host_discard(const char *userdir, const char *id) {
  if (!anvil_terminal_id_valid(id)) return;
  HANDLE mutex = registry_lock(id);
  if (!mutex) return;
  static const char *extensions[] = { "lua", "snapshot", "agent" };
  for (size_t i = 0; i < sizeof(extensions) / sizeof(extensions[0]); i++) {
    char path[32800]; snprintf(path, sizeof(path), "%s/terminal-sessions/%s.%s", userdir, id, extensions[i]);
    wchar_t *wide = wide_string(path);
    if (wide) DeleteFileW(wide);
    free(wide);
  }
  ReleaseMutex(mutex); CloseHandle(mutex);
}
