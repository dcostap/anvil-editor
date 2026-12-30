#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <limits.h>

#include <SDL3/SDL_keyboard.h>
#include <SDL3/SDL_scancode.h>
#include <ghostty/vt.h>

#include "api.h"
#include "../custom_events.h"
#include "../renderer.h"
#include "../terminal_contrast.h"
#include "../terminal_model.h"
#include "../terminal_page.h"
#include "../memory_stats.h"
#include "../terminal_host.h"
#include "../process_identity.h"
#include "../session_end.h"
#include "../terminal_link.h"

#define TERMINAL_READ_BUDGET (128u * 1024u)
#define TERMINAL_READ_QUEUE_CAPACITY (4u * 1024u * 1024u)
#define TERMINAL_WRITE_QUEUE_CAPACITY (4u * 1024u * 1024u)
#define TERMINAL_CLIPBOARD_MAX_BYTES (1024u * 1024u)
#define TERMINAL_NOTIFICATION_MAX_BYTES (64u * 1024u)
#define TERMINAL_HYPERLINK_MAX_BYTES (32u * 1024u)
#define TERMINAL_SYNC_OUTPUT_TIMEOUT_MS 1000u
#define TERMINAL_CURSOR_HIDE_HOLD_MS 30u
#define TERMINAL_OUTPUT_EVENT "terminaloutput"
#define TERMINAL_FIND_MATCH_LIMIT 10000u
#define TERMINAL_FIND_SLICE_MS 4
/* Each page of an agent's read makes two cursors. */
#define TERMINAL_MARK_LIMIT 64u

typedef enum {
  TERMINAL_STATE_NEW,
  TERMINAL_STATE_RUNNING,
  TERMINAL_STATE_RECONNECTING,
  TERMINAL_STATE_DRAINING,
  TERMINAL_STATE_EXITED,
  TERMINAL_STATE_FAILED,
  TERMINAL_STATE_CLOSED,
} TerminalState;

typedef struct TerminalColors TerminalColors;
typedef struct ReconnectJob ReconnectJob;
typedef struct {
  uint32_t row;
  uint16_t col1;
  uint16_t col2;
} TerminalFindMatch;
/* A cursor on one line. `delivered` with `hash` tells that a reader has that text of the line. */
typedef struct {
  GhosttyTrackedGridRef ref;
  uint32_t id;
  bool delivered;
  uint64_t hash;
  GhosttyTerminalScreen screen;
} TerminalMark;
typedef struct {
  AnvilIPCPipe pipe;
  HANDLE process;
  DWORD host_pid, shell_pid;
  uint32_t client_id;
  uint64_t attached_at, replay_bytes;
  uint64_t attach_count;
  uint64_t typed_attach; /* The attachment that last carried typed input to a revived shell. */
  char id[ANVIL_TERMINAL_ID_LENGTH + 1];
  TerminalColors *colors;
  size_t scrollback_lines;
  bool has_scrollback_lines;
  ReconnectJob *reconnect;
  uint64_t reconnect_started, reconnect_at;
  DWORD reconnect_delay;
  bool initial_restore, preserve_grid, terminate_on_failure;
  /* A session on another Machine. Lua connects it through a Terminal link (`session:attach_remote`), and
     reconnects it after a fault. It has no host process on this PC. */
  bool remote;
  AnvilTerminalLink *link;
  uint8_t *replay;
  size_t replay_length, replay_capacity;
  volatile LONG64 replay_allocated;
  volatile LONG replay_complete;
  GhosttySnapshotDecoder decoder;
  bool replay_finished;
  bool detached, ended;
  bool revived, host_gone, prepared, activated_prepared;
  wchar_t *prepared_environment;
  volatile LONG host_exited;
  volatile LONG busy;
  volatile LONG editor_ready;
  LONG reported_busy;
  char agent_app[32], reported_agent_app[32]; /* Protected by read_lock while the reader runs. */
  char agent_state[16], reported_agent_state[16];
  char agent_model[257], reported_agent_model[257];
  HANDLE reader_thread;
  HANDLE writer_thread;
  CRITICAL_SECTION read_lock;
  CONDITION_VARIABLE read_ready;
  uint8_t *read_queue;
  size_t read_queue_head;
  size_t read_queue_count;
  volatile LONG closing;
  bool read_lock_initialized;
  CRITICAL_SECTION write_lock;
  CONDITION_VARIABLE write_ready;
  uint8_t *write_queue;
  size_t write_queue_head;
  size_t write_queue_count;
  uint8_t *snapshot_text;
  size_t snapshot_text_capacity;
  HANDLE vt_trace_file;
  uint64_t vt_trace_bytes;
  DWORD vt_trace_error;
  bool write_lock_initialized;
  bool transport_released;
  volatile LONG write_failed;
  volatile LONG read_failed;
  volatile LONG reader_done;
  DWORD read_error;
  DWORD write_error;
  DWORD exit_code;
  bool exit_code_known;
  bool mouse_button_pressed;
  GhosttyTerminal terminal;
  AnvilTerminalMemory memory;
  GhosttyAllocator allocator;
  uint64_t memory_id;
  GhosttyRenderState render_state;
  GhosttyRenderStateRowIterator row_iterator;
  GhosttyRenderStateRowCells row_cells;
  GhosttyKeyEncoder key_encoder;
  GhosttyKeyEvent key_event;
  GhosttyMouseEncoder mouse_encoder;
  GhosttyMouseEvent mouse_event;
  GhosttySelectionGesture selection_gesture;
  GhosttySelectionGestureEvent selection_press;
  GhosttySelectionGestureEvent selection_drag;
  GhosttySelectionGestureEvent selection_release;
  uint16_t cols;
  uint16_t rows;
  /* This View's own cell size in pixels, also for a Viewer. The host's size carries the Controller's. */
  uint32_t cell_width;
  uint32_t cell_height;
  /* The size of this View. A Viewer's screen keeps the Controller's size, so the View's own size waits here. */
  AnvilTerminalSize wanted;
  /* Control, from the host's ROLE records. The reader hands each ROLE to the UI thread in `role_next`, at its
     place in the output. It sends no more output until the UI thread takes it. Hosts without shared sessions
     send no ROLE, and their one Client controls. */
  AnvilTerminalRole role_next;
  bool role_ready;
  bool viewer, take_pending, focus_can_take;
  uint32_t control_generation;
  char controller_name[ANVIL_TERMINAL_NAME_LENGTH];
  uint32_t clients, views;
  char bound_pane[33];
  bool pane_attach;
  GhosttyColorScheme color_scheme;
  bool color_scheme_known;
  TerminalContrast contrast;
  uint32_t selection_background;
  uint8_t selection_alpha;
  bool closed;
  TerminalState state;
  uint64_t state_revision;
  volatile LONG64 output_bytes_read;
  uint64_t output_bytes_parsed;
  uint64_t input_bytes_queued;
  uint64_t read_queue_high_water;
  uint64_t write_queue_high_water;
  uint64_t rejected_writes;
  uint64_t render_generation;
  uint64_t synchronized_output_started_ms;
  uint64_t cursor_hide_started_ms;
  bool render_pending;
  bool cursor_visible_published;
  LONG bell_count;
  char *clipboard_text;
  size_t clipboard_text_length;
  bool clipboard_pending;
  bool clipboard_clear;
  char *notification_title;
  size_t notification_title_length;
  char *notification_body;
  size_t notification_body_length;
  bool notification_pending;
  size_t notification_count;
  char *find_query;
  size_t find_query_length;
  bool find_case_sensitive;
  bool find_scanning;
  bool find_has_result;
  bool find_limited;
  uint64_t find_generation;
  size_t find_next_row;
  size_t find_end_row;
  TerminalFindMatch *find_matches;
  size_t find_count;
  size_t find_capacity;
  GhosttyTrackedGridRef find_scan_anchor;
  uint32_t find_scan_anchor_row;
  GhosttyTrackedGridRef find_result_anchor;
  uint32_t find_result_anchor_row;
  TerminalMark marks[TERMINAL_MARK_LIMIT];
  size_t mark_next;
  /* Shell integration events in the output that this Client parsed. */
  uint64_t commands_started, commands_finished;
  int32_t command_exit;
  bool command_exit_known, command_running;
} TerminalSession;

struct TerminalColors {
  bool has_foreground;
  bool has_background;
  bool has_cursor;
  bool has_palette;
  bool has_minimum_contrast;
  bool has_color_vividness;
  bool has_selection_background;
  bool has_selection_alpha;
  double minimum_contrast;
  double color_vividness;
  GhosttyColorRgb selection_background;
  uint8_t selection_alpha;
  GhosttyColorRgb foreground;
  GhosttyColorRgb background;
  GhosttyColorRgb cursor;
  GhosttyColorRgb palette[16];
};

static void push_status(lua_State *L, TerminalSession *session);
static void set_integer_field(lua_State *L, const char *name, lua_Integer value);
static void set_boolean_field(lua_State *L, const char *name, bool value);
static uint32_t color_value(GhosttyColorRgb color);

/* Keep the last completed screen while the application repaints it.
   libghostty-vt tracks this mode, but the caller must pause publication. */
static GhosttyResult update_terminal_render_state(TerminalSession *session) {
  session->render_pending = true;
  GhosttyTerminalModeConfig mode = {
    .mode = GHOSTTY_MODE_SYNCHRONIZED_OUTPUT,
    .value = false,
  };
  GhosttyResult result = ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode
  );
  if (result != GHOSTTY_SUCCESS) return result;
  if (mode.value) {
    uint64_t now = GetTickCount64();
    if (!session->synchronized_output_started_ms) {
      session->synchronized_output_started_ms = now;
    }
    if (now - session->synchronized_output_started_ms < TERMINAL_SYNC_OUTPUT_TIMEOUT_MS &&
        session->state != TERMINAL_STATE_EXITED && session->state != TERMINAL_STATE_FAILED) {
      return GHOSTTY_SUCCESS;
    }
    /* A missing end marker must not leave the screen frozen. */
    mode.value = false;
    result = ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_MODE, &mode);
    if (result != GHOSTTY_SUCCESS) return result;
  }
  session->synchronized_output_started_ms = 0;

  /* ConPTY wraps each shell repaint in cursor hide and show writes that can
     reach the screen model in separate reads. Publishing between them draws a
     frame without a cursor. Hold a visible cursor's hide briefly so the matching
     show can arrive. An application that keeps the cursor hidden is published
     once the hold expires. */
  GhosttyTerminalModeConfig cursor_mode = {
    .mode = GHOSTTY_MODE_CURSOR_VISIBLE,
    .value = true,
  };
  result = ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &cursor_mode
  );
  if (result != GHOSTTY_SUCCESS) return result;
  if (!cursor_mode.value && session->cursor_visible_published &&
      session->state != TERMINAL_STATE_EXITED && session->state != TERMINAL_STATE_FAILED) {
    uint64_t now = GetTickCount64();
    if (!session->cursor_hide_started_ms) session->cursor_hide_started_ms = now;
    if (now - session->cursor_hide_started_ms < TERMINAL_CURSOR_HIDE_HOLD_MS) {
      return GHOSTTY_SUCCESS;
    }
  }
  session->cursor_hide_started_ms = 0;

  result = ghostty_render_state_update(session->render_state, session->terminal);
  if (result == GHOSTTY_SUCCESS) {
    session->render_pending = false;
    session->cursor_visible_published = cursor_mode.value;
  }
  return result;
}

static const char *terminal_state_name(TerminalState state) {
  switch (state) {
    case TERMINAL_STATE_NEW: return "new";
    case TERMINAL_STATE_RUNNING: return "running";
    case TERMINAL_STATE_RECONNECTING: return "reconnecting";
    case TERMINAL_STATE_DRAINING: return "draining";
    case TERMINAL_STATE_EXITED: return "exited";
    case TERMINAL_STATE_FAILED: return "failed";
    case TERMINAL_STATE_CLOSED: return "closed";
  }
  return "failed";
}

static void set_terminal_state(TerminalSession *session, TerminalState state) {
  if (session->state == state) return;
  session->state = state;
  session->state_revision++;
}

static void reset_find(TerminalSession *session);
static void free_marks(TerminalSession *session);

static bool terminal_is_live(const TerminalSession *session) {
  return session && session->state == TERMINAL_STATE_RUNNING;
}

static bool terminal_model_available(const TerminalSession *session) {
  return session && session->terminal && session->render_state &&
    session->state != TERMINAL_STATE_CLOSED;
}

/* A wake belongs to the event queue, not to a model update. All terminals share
   one wake. Polling a model cannot consume a queued event. */
static volatile LONG terminal_output_event_pending;
static void wake_for_terminal_output(TerminalSession *session) {
  (void)session;
  if (InterlockedCompareExchange(&terminal_output_event_pending, 1, 0) != 0) return;
  CustomEvent event = {0};
  if (!push_custom_event(TERMINAL_OUTPUT_EVENT, &event)) {
    InterlockedExchange(&terminal_output_event_pending, 0);
  }
}

static DWORD WINAPI terminal_reader_main(void *userdata) {
  TerminalSession *session = (TerminalSession *)userdata;
  uint8_t buffer[65536];

  bool replaying = true;
  while (InterlockedCompareExchange(&session->closing, 0, 0) == 0) {
    AnvilIPCHeader header;
    if (!anvil_ipc_pipe_read(&session->pipe, &header, buffer, sizeof(buffer))) {
      if (InterlockedCompareExchange(&session->closing, 0, 0) == 0 && !session->host_exited) {
        session->read_error = GetLastError();
        InterlockedExchange(&session->read_failed, 1);
      }
      break;
    }
    if (header.type == ANVIL_TERMINAL_REPLAY_END && replaying && !header.size) {
      if (!session->replay_length) {
        session->read_error = ERROR_INVALID_DATA;
        InterlockedExchange(&session->read_failed, 1);
        break;
      }
      replaying = false;
      InterlockedExchange(&session->replay_complete, 1);
      wake_for_terminal_output(session);
      continue;
    }
    if (header.type == ANVIL_TERMINAL_ROLE &&
        (header.size == sizeof(AnvilTerminalRole) || header.size == ANVIL_TERMINAL_BASE_ROLE_SIZE)) {
      AnvilTerminalRole role = {0}; memcpy(&role, buffer, header.size);
      if (role.controller > 1 || !role.clients || role.clients > 64 || role.views > role.clients ||
          !memchr(role.controller_name, 0, sizeof(role.controller_name))) {
        session->read_error = ERROR_INVALID_DATA; InterlockedExchange(&session->read_failed, 1); break;
      }
      EnterCriticalSection(&session->read_lock);
      while ((session->read_queue_count || session->role_ready) &&
             InterlockedCompareExchange(&session->closing, 0, 0) == 0)
        SleepConditionVariableCS(&session->read_ready, &session->read_lock, 200);
      session->role_next = role; session->role_ready = true;
      LeaveCriticalSection(&session->read_lock);
      wake_for_terminal_output(session);
      continue;
    }
    if (header.type == ANVIL_TERMINAL_EXITED && !replaying && header.size == sizeof(AnvilTerminalExited)) {
      /* An older host can report the shell's shutdown as an ordinary exit. Keep its View and
         recover after cancellation or restart, rather than saving an empty Pane. */
      if (anvil_session_end_pending()) {
        session->read_error = ERROR_PROCESS_ABORTED;
        InterlockedExchange(&session->read_failed, 1);
        break;
      }
      AnvilTerminalExited exited; memcpy(&exited, buffer, sizeof(exited));
      session->exit_code = exited.exit_code;
      session->exit_code_known = true;
      InterlockedExchange(&session->host_exited, 1);
      break;
    }
    if (header.type == ANVIL_TERMINAL_EDITOR_READY && !replaying && header.size == sizeof(uint32_t)) {
      uint32_t token; memcpy(&token, buffer, sizeof(token));
      EnterCriticalSection(&session->read_lock);
      InterlockedExchange(&session->busy, 0);
      InterlockedExchange(&session->editor_ready, (LONG)token);
      LeaveCriticalSection(&session->read_lock);
      wake_for_terminal_output(session);
      continue;
    }
    /* Detached hosts survive editor updates. Older hosts send only the busy field. */
    if (header.type == ANVIL_TERMINAL_STATUS && !replaying &&
        (header.size == sizeof(uint32_t) || header.size == offsetof(AnvilTerminalStatus, agent_model) ||
         header.size == ((offsetof(AnvilTerminalStatus, agent_state) + 3) & ~3u) ||
         header.size == sizeof(AnvilTerminalStatus))) {
      AnvilTerminalStatus status = {0}; memcpy(&status, buffer, header.size);
      /* The previous packet ends with alignment padding, not an agent state. */
      if (header.size != sizeof(status)) memset(status.agent_state, 0, sizeof(status.agent_state));
      if (status.busy > 1 || !memchr(status.agent_app, 0, sizeof(status.agent_app)) ||
          !memchr(status.agent_model, 0, sizeof(status.agent_model)) ||
          !memchr(status.agent_state, 0, sizeof(status.agent_state))) {
        session->read_error = ERROR_INVALID_DATA; InterlockedExchange(&session->read_failed, 1); break;
      }
      InterlockedExchange(&session->busy, status.busy);
      EnterCriticalSection(&session->read_lock);
      memcpy(session->agent_app, status.agent_app, sizeof(session->agent_app));
      memcpy(session->agent_model, status.agent_model, sizeof(session->agent_model));
      memcpy(session->agent_state, status.agent_state, sizeof(session->agent_state));
      LeaveCriticalSection(&session->read_lock);
      wake_for_terminal_output(session);
      continue;
    }
    if ((replaying && header.type != ANVIL_TERMINAL_REPLAY) ||
        (!replaying && header.type != ANVIL_TERMINAL_OUTPUT) || !header.size) {
      session->read_error = ERROR_INVALID_DATA;
      InterlockedExchange(&session->read_failed, 1);
      break;
    }
    DWORD read = header.size;
    if (replaying) {
      /* Collect the complete bounded snapshot on this worker. The UI decoder
         never sees temporary reader starvation as end-of-file. */
      if (read > ANVIL_TERMINAL_SNAPSHOT_LIMIT - session->replay_length) {
        session->read_error = ERROR_INVALID_DATA;
        InterlockedExchange(&session->read_failed, 1);
        break;
      }
      size_t required = session->replay_length + read;
      if (required > session->replay_capacity) {
        size_t capacity = session->replay_capacity ? session->replay_capacity : 65536;
        while (capacity < required) capacity *= 2;
        uint8_t *next = realloc(session->replay, capacity);
        if (!next) {
          session->read_error = ERROR_NOT_ENOUGH_MEMORY;
          InterlockedExchange(&session->read_failed, 1);
          break;
        }
        anvil_memory_account(ANVIL_MEMORY_TERMINAL_SNAPSHOTS,
          (int64_t)capacity - (int64_t)session->replay_capacity, session->replay ? 0 : 1);
        session->replay = next; session->replay_capacity = capacity;
        InterlockedExchange64(&session->replay_allocated, capacity);
      }
      memcpy(session->replay + session->replay_length, buffer, read);
      session->replay_length += read;
      InterlockedAdd64((LONG64 *)&session->replay_bytes, read);
      continue;
    }
    InterlockedAdd64(&session->output_bytes_read, (LONG64)read);

    size_t offset = 0;
    EnterCriticalSection(&session->read_lock);
    bool queue_was_empty = session->read_queue_count == 0;
    while (offset < read && InterlockedCompareExchange(&session->closing, 0, 0) == 0) {
      while ((session->read_queue_count == TERMINAL_READ_QUEUE_CAPACITY || session->role_ready) &&
             InterlockedCompareExchange(&session->closing, 0, 0) == 0) {
        SleepConditionVariableCS(&session->read_ready, &session->read_lock, 200);
        /* A full local queue must not hide a peer disconnect indefinitely. */
        if (!session->closing && !PeekNamedPipe(session->pipe.handle, NULL, 0, NULL, NULL, NULL)) {
          session->read_error = GetLastError();
          InterlockedExchange(&session->read_failed, 1);
          break;
        }
      }
      if (session->closing || session->read_failed) break;

      size_t tail = (session->read_queue_head + session->read_queue_count) %
        TERMINAL_READ_QUEUE_CAPACITY;
      size_t available = TERMINAL_READ_QUEUE_CAPACITY - session->read_queue_count;
      size_t contiguous = TERMINAL_READ_QUEUE_CAPACITY - tail;
      size_t amount = read - offset;
      if (amount > available) amount = available;
      if (amount > contiguous) amount = contiguous;
      memcpy(session->read_queue + tail, buffer + offset, amount);
      session->read_queue_count += amount;
      if (session->read_queue_count > session->read_queue_high_water) {
        session->read_queue_high_water = session->read_queue_count;
      }
      offset += amount;
    }
    LeaveCriticalSection(&session->read_lock);
    if (queue_was_empty && offset > 0) wake_for_terminal_output(session);
    if (session->read_failed) break;
  }
  InterlockedExchange(&session->reader_done, 1);
  wake_for_terminal_output(session);
  return 0;
}

static DWORD WINAPI terminal_writer_main(void *userdata) {
  TerminalSession *session = (TerminalSession *)userdata;
  uint8_t buffer[65536];

  while (InterlockedCompareExchange(&session->closing, 0, 0) == 0) {
    size_t amount = 0;
    EnterCriticalSection(&session->write_lock);
    while (session->write_queue_count == 0 &&
           InterlockedCompareExchange(&session->closing, 0, 0) == 0) {
      SleepConditionVariableCS(&session->write_ready, &session->write_lock, INFINITE);
    }
    if (session->write_queue_count > 0) {
      amount = session->write_queue_count;
      if (amount > sizeof(buffer)) amount = sizeof(buffer);
      size_t contiguous = TERMINAL_WRITE_QUEUE_CAPACITY - session->write_queue_head;
      if (amount > contiguous) amount = contiguous;
      memcpy(buffer, session->write_queue + session->write_queue_head, amount);
      session->write_queue_head = (session->write_queue_head + amount) %
        TERMINAL_WRITE_QUEUE_CAPACITY;
      session->write_queue_count -= amount;
    }
    LeaveCriticalSection(&session->write_lock);
    if (amount == 0) continue;

    if (!anvil_ipc_pipe_write_records(&session->pipe, buffer, amount)) {
      DWORD error = GetLastError();
      EnterCriticalSection(&session->write_lock);
      if (InterlockedCompareExchange(&session->closing, 0, 0) == 0 &&
          !session->host_exited) {
        session->write_error = error;
        InterlockedExchange(&session->write_failed, 1);
      }
      LeaveCriticalSection(&session->write_lock);
      wake_for_terminal_output(session);
      return 0;
    }
  }
  return 0;
}

static bool start_terminal_io(TerminalSession *session) {
  session->read_queue = (uint8_t *)HeapAlloc(
    GetProcessHeap(), 0, TERMINAL_READ_QUEUE_CAPACITY
  );
  session->write_queue = (uint8_t *)HeapAlloc(
    GetProcessHeap(), 0, TERMINAL_WRITE_QUEUE_CAPACITY
  );
  if (session->read_queue)
    anvil_memory_account(ANVIL_MEMORY_TERMINAL_QUEUES, TERMINAL_READ_QUEUE_CAPACITY, 1);
  if (session->write_queue)
    anvil_memory_account(ANVIL_MEMORY_TERMINAL_QUEUES, TERMINAL_WRITE_QUEUE_CAPACITY, 1);
  if (!session->read_queue || !session->write_queue) return false;
  InitializeCriticalSection(&session->read_lock);
  session->read_lock_initialized = true;
  InitializeConditionVariable(&session->read_ready);
  InitializeCriticalSection(&session->write_lock);
  session->write_lock_initialized = true;
  InitializeConditionVariable(&session->write_ready);
  session->reader_thread = CreateThread(NULL, 0, terminal_reader_main, session, 0, NULL);
  session->writer_thread = CreateThread(NULL, 0, terminal_writer_main, session, 0, NULL);
  return session->reader_thread != NULL && session->writer_thread != NULL;
}

static TerminalSession *check_session(lua_State *L, int index) {
  return (TerminalSession *)luaL_checkudata(L, index, API_TYPE_TERMINAL_SESSION);
}

/* Each Lua state lists only its own sessions. Weak keys never keep a shell alive. */
static char memory_sessions_key;
static volatile LONG64 memory_session_sequence;

static void register_memory_session(lua_State *L) {
  int session = lua_gettop(L);
  lua_pushlightuserdata(L, &memory_sessions_key);
  lua_rawget(L, LUA_REGISTRYINDEX);
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    lua_newtable(L);
    lua_newtable(L);
    lua_pushliteral(L, "k"); lua_setfield(L, -2, "__mode");
    lua_setmetatable(L, -2);
    lua_pushlightuserdata(L, &memory_sessions_key);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
  }
  lua_pushvalue(L, session);
  lua_pushboolean(L, true);
  lua_rawset(L, -3);
  lua_pop(L, 1);
}

static void close_handle(HANDLE *handle) {
  if (*handle && *handle != INVALID_HANDLE_VALUE) {
    CloseHandle(*handle);
    *handle = NULL;
  }
}

static wchar_t *utf8_to_wide(const char *text) {
  if (!text) return NULL;
  int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, NULL, 0);
  if (count <= 0) return NULL;
  wchar_t *wide = (wchar_t *)HeapAlloc(GetProcessHeap(), 0, (size_t)count * sizeof(wchar_t));
  if (!wide) return NULL;
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, wide, count)) {
    HeapFree(GetProcessHeap(), 0, wide);
    return NULL;
  }
  return wide;
}

static void push_windows_error(lua_State *L, const char *prefix, DWORD code) {
  char *message = NULL;
  FormatMessageA(
    FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM |
      FORMAT_MESSAGE_IGNORE_INSERTS,
    NULL, code, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
    (char *)&message, 0, NULL
  );
  if (message) {
    size_t length = strlen(message);
    while (length > 0 && (message[length - 1] == '\r' || message[length - 1] == '\n')) {
      message[--length] = '\0';
    }
    lua_pushfstring(L, "%s: %s", prefix, message);
    LocalFree(message);
  } else {
    lua_pushfstring(L, "%s: Windows error %d", prefix, (int)code);
  }
}

static bool enqueue_record(TerminalSession *session, uint16_t type, const uint8_t *data, size_t length) {
  if (!terminal_is_live(session) || session->closed || !session->pipe.handle ||
      !session->write_lock_initialized) {
    return false;
  }
  if (length > TERMINAL_WRITE_QUEUE_CAPACITY - sizeof(AnvilIPCHeader)) {
    session->rejected_writes++;
    return false;
  }
  EnterCriticalSection(&session->write_lock);
  if (InterlockedCompareExchange(&session->write_failed, 0, 0) != 0 ||
      InterlockedCompareExchange(&session->closing, 0, 0) != 0 ||
      !session->pipe.handle) {
    LeaveCriticalSection(&session->write_lock);
    return false;
  }
  size_t records = length ? (length + ANVIL_TERMINAL_MAX_PAYLOAD - 1) / ANVIL_TERMINAL_MAX_PAYLOAD : 1;
  size_t framed_length = length + records * sizeof(AnvilIPCHeader);
  if (framed_length > TERMINAL_WRITE_QUEUE_CAPACITY - session->write_queue_count) {
    session->rejected_writes++;
    LeaveCriticalSection(&session->write_lock);
    return false;
  }
  size_t offset = 0;
  for (size_t index = 0; index < records; index++) {
    size_t count = length - offset;
    if (count > ANVIL_TERMINAL_MAX_PAYLOAD) count = ANVIL_TERMINAL_MAX_PAYLOAD;
    AnvilIPCHeader header = { count, type, ANVIL_TERMINAL_PROTOCOL_VERSION };
    const uint8_t *parts[] = { (const uint8_t *)&header, data ? data + offset : NULL };
    size_t lengths[] = { sizeof(header), count };
    for (size_t part = 0; part < 2; part++) {
      size_t done = 0;
      while (done < lengths[part]) {
        size_t tail = (session->write_queue_head + session->write_queue_count) % TERMINAL_WRITE_QUEUE_CAPACITY;
        size_t amount = lengths[part] - done;
        if (amount > TERMINAL_WRITE_QUEUE_CAPACITY - tail) amount = TERMINAL_WRITE_QUEUE_CAPACITY - tail;
        memcpy(session->write_queue + tail, parts[part] + done, amount);
        session->write_queue_count += amount; done += amount;
      }
    }
    offset += count;
  }
  if (session->write_queue_count > session->write_queue_high_water) session->write_queue_high_water = session->write_queue_count;
  if (type == ANVIL_TERMINAL_INPUT) session->input_bytes_queued += length;
  WakeConditionVariable(&session->write_ready);
  LeaveCriticalSection(&session->write_lock);
  return true;
}

static bool write_all(TerminalSession *session, const uint8_t *data, size_t length) {
  if (!length) return terminal_is_live(session) && !session->closed;
  return enqueue_record(session, ANVIL_TERMINAL_INPUT, data, length);
}

static AnvilTerminalSize wanted_size(const TerminalSession *session) {
  if (!session->preserve_grid && session->wanted.cols && session->wanted.rows) return session->wanted;
  return (AnvilTerminalSize){ session->cols, session->rows, session->cell_width, session->cell_height };
}

static bool request_control(TerminalSession *session) {
  if (!terminal_is_live(session) || !session->viewer || session->take_pending) return false;
  AnvilTerminalTake take = { session->control_generation, wanted_size(session) };
  session->take_pending = enqueue_record(session, ANVIL_TERMINAL_TAKE, (const uint8_t *)&take, sizeof(take));
  return session->take_pending;
}

/* Typed input. A Viewer first asks for control with the generation that it saw last. The input follows on the
   same pipe, so the host gives it to the program only when the request wins. */
static bool write_typed(TerminalSession *session, const uint8_t *data, size_t length) {
  if (session->viewer && !session->take_pending && length && !request_control(session)) return false;
  /* The host must not add a pending Pi resume to a line that the user started. It ignores this after a decision.
     A lost pipe can lose both records, so each attachment sends it again. */
  if (length && session->revived && session->typed_attach != session->attach_count) {
    if (!enqueue_record(session, ANVIL_TERMINAL_DEFER_AGENT, NULL, 0)) return false;
    session->typed_attach = session->attach_count;
  }
  return write_all(session, data, length);
}

/* Query answers. Only the Controller answers, as the host drops a Viewer's input. */
static void terminal_write_pty(
  GhosttyTerminal terminal, void *userdata, const uint8_t *data, size_t length
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  if (!session->viewer) write_all(session, data, length);
}

static void terminal_bell(GhosttyTerminal terminal, void *userdata) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  session->bell_count++;
}

static void terminal_semantic_prompt(
  GhosttyTerminal terminal, void *userdata, const GhosttyTerminalSemanticPrompt *event
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  if (event->kind == GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START) {
    session->commands_started++;
    session->command_running = true;
    session->command_exit_known = false;
  } else if (event->kind == GHOSTTY_SEMANTIC_PROMPT_COMMAND_END) {
    session->commands_finished++;
    session->command_running = false;
    session->command_exit = event->exit_code;
    session->command_exit_known = event->has_exit_code;
  } else if (event->kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START) {
    session->command_running = false;
  }
}

static GhosttyClipboardWriteResult terminal_clipboard_write(
  GhosttyTerminal terminal, void *userdata, const GhosttyClipboardWrite *write
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  /* A program's clipboard write goes to the Controller's clipboard only. */
  if (!write || write->location != GHOSTTY_CLIPBOARD_LOCATION_STANDARD || session->viewer) {
    return GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
  }
  if (write->contents_len == 0) {
    if (session->clipboard_text) HeapFree(GetProcessHeap(), 0, session->clipboard_text);
    session->clipboard_text = NULL;
    session->clipboard_text_length = 0;
    session->clipboard_clear = true;
    session->clipboard_pending = true;
    return GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
  }
  const GhosttyClipboardContent *plain = NULL;
  for (size_t index = 0; index < write->contents_len; index++) {
    GhosttyString mime = write->contents[index].mime;
    if (mime.len == 10 && memcmp(mime.ptr, "text/plain", 10) == 0) {
      plain = &write->contents[index];
      break;
    }
  }
  if (!plain) return GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
  if (plain->data.len > TERMINAL_CLIPBOARD_MAX_BYTES) {
    return GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
  }
  char *text = (char *)HeapAlloc(
    GetProcessHeap(), 0, plain->data.len ? plain->data.len : 1
  );
  if (!text) return GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR;
  if (plain->data.len) memcpy(text, plain->data.ptr, plain->data.len);
  if (session->clipboard_text) HeapFree(GetProcessHeap(), 0, session->clipboard_text);
  session->clipboard_text = text;
  session->clipboard_text_length = plain->data.len;
  session->clipboard_clear = false;
  session->clipboard_pending = true;
  return GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
}

static void terminal_desktop_notification(
  GhosttyTerminal terminal, void *userdata,
  const GhosttyTerminalDesktopNotification *notification
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  if (!notification ||
      notification->title.len > TERMINAL_NOTIFICATION_MAX_BYTES ||
      notification->body.len > TERMINAL_NOTIFICATION_MAX_BYTES) return;
  char *title = (char *)HeapAlloc(
    GetProcessHeap(), 0, notification->title.len ? notification->title.len : 1
  );
  char *body = (char *)HeapAlloc(
    GetProcessHeap(), 0, notification->body.len ? notification->body.len : 1
  );
  if (!title || !body) {
    if (title) HeapFree(GetProcessHeap(), 0, title);
    if (body) HeapFree(GetProcessHeap(), 0, body);
    return;
  }
  if (notification->title.len) {
    memcpy(title, notification->title.ptr, notification->title.len);
  }
  if (notification->body.len) memcpy(body, notification->body.ptr, notification->body.len);
  if (session->notification_title) {
    HeapFree(GetProcessHeap(), 0, session->notification_title);
  }
  if (session->notification_body) HeapFree(GetProcessHeap(), 0, session->notification_body);
  session->notification_title = title;
  session->notification_title_length = notification->title.len;
  session->notification_body = body;
  session->notification_body_length = notification->body.len;
  session->notification_pending = true;
  session->notification_count++;
}

static bool terminal_size(
  GhosttyTerminal terminal, void *userdata, GhosttySizeReportSize *out_size
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  if (!session || !out_size) return false;
  out_size->rows = session->rows;
  out_size->columns = session->cols;
  out_size->cell_width = session->cell_width;
  out_size->cell_height = session->cell_height;
  return true;
}

static bool terminal_color_scheme(
  GhosttyTerminal terminal, void *userdata, GhosttyColorScheme *out_scheme
) {
  (void)terminal;
  TerminalSession *session = (TerminalSession *)userdata;
  if (!session || !session->color_scheme_known || !out_scheme) return false;
  *out_scheme = session->color_scheme;
  return true;
}

static GhosttyString terminal_version(GhosttyTerminal terminal, void *userdata) {
  (void)terminal;
  (void)userdata;
  static const uint8_t version[] = "Anvil Terminal";
  return (GhosttyString){ .ptr = version, .len = sizeof(version) - 1 };
}

static bool terminal_device_attributes(
  GhosttyTerminal terminal, void *userdata, GhosttyDeviceAttributes *out_attributes
) {
  (void)terminal;
  (void)userdata;
  if (!out_attributes) return false;
  out_attributes->primary.conformance_level = GHOSTTY_DA_CONFORMANCE_VT220;
  out_attributes->primary.features[0] = GHOSTTY_DA_FEATURE_COLUMNS_132;
  out_attributes->primary.features[1] = GHOSTTY_DA_FEATURE_SELECTIVE_ERASE;
  out_attributes->primary.features[2] = GHOSTTY_DA_FEATURE_ANSI_COLOR;
  out_attributes->primary.num_features = 3;
  out_attributes->secondary.device_type = GHOSTTY_DA_DEVICE_TYPE_VT220;
  out_attributes->secondary.firmware_version = 1;
  out_attributes->secondary.rom_cartridge = 0;
  out_attributes->tertiary.unit_id = 0;
  return true;
}

static void free_terminal_objects(TerminalSession *session) {
  if (session->selection_release) {
    ghostty_selection_gesture_event_free(session->selection_release);
    session->selection_release = NULL;
  }
  if (session->selection_drag) {
    ghostty_selection_gesture_event_free(session->selection_drag);
    session->selection_drag = NULL;
  }
  if (session->selection_press) {
    ghostty_selection_gesture_event_free(session->selection_press);
    session->selection_press = NULL;
  }
  if (session->selection_gesture) {
    ghostty_selection_gesture_free(session->selection_gesture, session->terminal);
    session->selection_gesture = NULL;
  }
  if (session->mouse_event) {
    ghostty_mouse_event_free(session->mouse_event);
    session->mouse_event = NULL;
  }
  if (session->mouse_encoder) {
    ghostty_mouse_encoder_free(session->mouse_encoder);
    session->mouse_encoder = NULL;
  }
  if (session->key_event) {
    ghostty_key_event_free(session->key_event);
    session->key_event = NULL;
  }
  if (session->key_encoder) {
    ghostty_key_encoder_free(session->key_encoder);
    session->key_encoder = NULL;
  }
  if (session->row_cells) {
    ghostty_render_state_row_cells_free(session->row_cells);
    session->row_cells = NULL;
  }
  if (session->row_iterator) {
    ghostty_render_state_row_iterator_free(session->row_iterator);
    session->row_iterator = NULL;
  }
  if (session->render_state) {
    ghostty_render_state_free(session->render_state);
    session->render_state = NULL;
  }
  if (session->terminal) {
    ghostty_terminal_free(session->terminal);
    session->terminal = NULL;
  }
}

static void release_terminal_transport(TerminalSession *session) {
  if (!session || session->transport_released) return;
  session->transport_released = true;
  InterlockedExchange(&session->closing, 1);
  anvil_ipc_pipe_cancel(&session->pipe);
  if (session->read_lock_initialized) {
    EnterCriticalSection(&session->read_lock);
    WakeAllConditionVariable(&session->read_ready);
    LeaveCriticalSection(&session->read_lock);
  }
  if (session->write_lock_initialized) {
    EnterCriticalSection(&session->write_lock);
    WakeAllConditionVariable(&session->write_ready);
    LeaveCriticalSection(&session->write_lock);
  }
  if (session->reader_thread) CancelSynchronousIo(session->reader_thread);
  if (session->writer_thread) CancelSynchronousIo(session->writer_thread);
  if (session->reader_thread) {
    WaitForSingleObject(session->reader_thread, INFINITE);
    close_handle(&session->reader_thread);
  }
  if (session->writer_thread) {
    WaitForSingleObject(session->writer_thread, INFINITE);
    close_handle(&session->writer_thread);
  }
  anvil_ipc_pipe_close(&session->pipe);
  if (session->read_lock_initialized) {
    DeleteCriticalSection(&session->read_lock);
    session->read_lock_initialized = false;
  }
  if (session->read_queue) {
    HeapFree(GetProcessHeap(), 0, session->read_queue);
    anvil_memory_account(ANVIL_MEMORY_TERMINAL_QUEUES, -(int64_t)TERMINAL_READ_QUEUE_CAPACITY, -1);
    session->read_queue = NULL;
  }
  if (session->write_lock_initialized) {
    DeleteCriticalSection(&session->write_lock);
    session->write_lock_initialized = false;
  }
  if (session->write_queue) {
    HeapFree(GetProcessHeap(), 0, session->write_queue);
    anvil_memory_account(ANVIL_MEMORY_TERMINAL_QUEUES, -(int64_t)TERMINAL_WRITE_QUEUE_CAPACITY, -1);
    session->write_queue = NULL;
  }
}

typedef struct {
  HANDLE process;
  uint16_t type;
  DWORD host_pid;
  uint32_t client_id;
  char id[ANVIL_TERMINAL_ID_LENGTH + 1];
} FinalCommand;

static volatile LONG pending_close_commands;

/* Shutdown waits for the commands that end a host. */
static bool ends_host(uint16_t type) { return type == ANVIL_TERMINAL_CLOSE || type == ANVIL_TERMINAL_END; }

/* Called after Lua teardown, not from a normal UI update. One budget for all jobs. */
void anvil_terminal_wait_for_close(void) {
  uint64_t deadline = GetTickCount64() + 1000;
  while (InterlockedCompareExchange(&pending_close_commands, 0, 0) && GetTickCount64() < deadline)
    Sleep(5);
}

static DWORD WINAPI final_command_main(void *userdata) {
  FinalCommand *command = userdata;
  DWORD error;
  anvil_terminal_host_control(command->process, command->host_pid, command->id, command->type, command->client_id, &error);
  if (ends_host(command->type)) InterlockedDecrement(&pending_close_commands);
  if (command->process) CloseHandle(command->process);
  free(command);
  return 0;
}

static HANDLE retain_handle(HANDLE handle) {
  HANDLE retained = NULL;
  if (handle) DuplicateHandle(GetCurrentProcess(), handle, GetCurrentProcess(), &retained,
    0, FALSE, DUPLICATE_SAME_ACCESS);
  return retained;
}

static void send_final_command(TerminalSession *session, HANDLE process, uint16_t type) {
  if (!process || !session->attach_count) { if (process) CloseHandle(process); return; }
  FinalCommand *command = malloc(sizeof(*command));
  if (!command) { CloseHandle(process); return; }
  *command = (FinalCommand){ .process = process, .type = type, .host_pid = session->host_pid, .client_id = session->client_id };
  memcpy(command->id, session->id, sizeof(command->id));
  if (ends_host(type)) InterlockedIncrement(&pending_close_commands);
  HANDLE thread = CreateThread(NULL, 0, final_command_main, command, 0, NULL);
  if (thread) CloseHandle(thread);
  else {
    if (ends_host(type)) InterlockedDecrement(&pending_close_commands);
    CloseHandle(process); free(command);
  }
}

/* Reconnect owns no Lua or UI objects. Closing its view does not join this job. */
struct ReconnectJob {
  CRITICAL_SECTION lock;
  volatile LONG references, done;
  uint16_t final_type;
  AnvilIPCPipe pipe;
  HANDLE process;
  DWORD host_pid, shell_pid, error;
  uint32_t client_id, previous_client_id;
  char pane[33];
  bool pane_attach;
  AnvilTerminalSize size;
  char id[ANVIL_TERMINAL_ID_LENGTH + 1];
  bool connected, wait_for_exit;
  AnvilTerminalLaunch launch;
  char *userdir, *project, *shell, *cwd, *datadir;
  wchar_t *environment;
  size_t scrollback_lines;
  bool has_scrollback_lines;
};

static void release_reconnect(ReconnectJob *job) {
  if (!job || InterlockedDecrement(&job->references) != 0) return;
  anvil_ipc_pipe_close(&job->pipe);
  if (job->process) CloseHandle(job->process);
  free(job->userdir); free(job->project); free(job->shell); free(job->cwd); free(job->datadir);
  if (job->environment) HeapFree(GetProcessHeap(), 0, job->environment);
  DeleteCriticalSection(&job->lock);
  free(job);
}

/* This pipe has no UI writer. Order the final command after its Pane binding. */
static DWORD WINAPI finish_reconnect(void *userdata) {
  ReconnectJob *job = userdata;
  uint16_t type = job->final_type;
  if (job->connected) {
    job->pipe.timeout_ms = 5000;
    anvil_ipc_pipe_write(&job->pipe, type, NULL, 0, NULL, 0);
  } else {
    anvil_ipc_pipe_close(&job->pipe);
    anvil_terminal_host_control(job->process, job->host_pid, job->id, type, job->previous_client_id, &job->error);
  }
  if (ends_host(type)) InterlockedDecrement(&pending_close_commands);
  release_reconnect(job);
  return 0;
}

static DWORD WINAPI reconnect_main(void *userdata) {
  ReconnectJob *job = userdata;
  uint64_t replay_bytes = 0;
  bool connected = false;
  if (job->wait_for_exit) {
    /* Reopen can arrive before End's control connection has stopped the old host. Let Lua use
       normal disk revival after it exits, without attaching to a shell that is being stopped. */
    DWORD waited = WaitForSingleObject(job->process, 30000);
    job->error = waited == WAIT_OBJECT_0 ? ERROR_PROCESS_ABORTED
      : waited == WAIT_TIMEOUT ? ERROR_TIMEOUT : GetLastError();
  } else connected = job->userdir
    ? anvil_terminal_host_launch(&job->pipe, &job->process, &job->host_pid, &job->shell_pid,
        &replay_bytes, job->id, job->userdir, job->project, job->shell, job->cwd, job->datadir,
        job->environment, job->launch, &job->size,
        job->has_scrollback_lines ? &job->scrollback_lines : NULL, NULL, &job->client_id, &job->error)
    : anvil_terminal_host_connect(&job->pipe, job->process, job->host_pid,
        &job->shell_pid, job->id, &job->size, job->pane_attach ? job->pane : NULL, &job->client_id, &job->error);
  if (!connected && job->userdir && job->process) {
    TerminateProcess(job->process, 1);
    /* A new host can write its record before it answers. Nothing can revive its shell. */
    if (job->launch != ANVIL_HOST_REVIVE && WaitForSingleObject(job->process, 5000) == WAIT_OBJECT_0)
      anvil_terminal_host_discard(job->userdir, job->id);
  }
  if (connected && job->pane[0] && !job->pane_attach) {
    job->pipe.timeout_ms = 5000;
    connected = anvil_ipc_pipe_write(&job->pipe, ANVIL_TERMINAL_PANE, job->pane, 32, NULL, 0);
    if (!connected) job->error = GetLastError();
    job->pipe.timeout_ms = INFINITE;
  }
  EnterCriticalSection(&job->lock);
  job->connected = connected;
  uint16_t final_type = job->final_type;
  if (!final_type) InterlockedExchange(&job->done, 1);
  LeaveCriticalSection(&job->lock);
  if (final_type) return finish_reconnect(job);
  /* Reconnecting views request updates while this job runs. Do not access SDL:
     a cancelled job can outlive the editor's window and Lua state. */
  release_reconnect(job);
  return 0;
}

static bool start_reconnect(TerminalSession *session, bool wait_for_exit) {
  ReconnectJob *job = calloc(1, sizeof(*job));
  if (!job) return false;
  InitializeCriticalSection(&job->lock);
  job->references = 2;
  job->host_pid = session->host_pid;
  job->previous_client_id = session->client_id;
  job->pane_attach = session->pane_attach;
  memcpy(job->pane, session->bound_pane, sizeof(job->pane));
  job->wait_for_exit = wait_for_exit;
  job->size = wanted_size(session);
  if (session->preserve_grid) job->size.cols = job->size.rows = 0;
  memcpy(job->id, session->id, sizeof(job->id));
  DuplicateHandle(GetCurrentProcess(), session->process, GetCurrentProcess(), &job->process,
    0, FALSE, DUPLICATE_SAME_ACCESS);
  HANDLE thread = job->process ? CreateThread(NULL, 0, reconnect_main, job, 0, NULL) : NULL;
  if (!thread) { job->references = 1; release_reconnect(job); return false; }
  CloseHandle(thread);
  session->reconnect = job;
  return true;
}

/* A process keeps the PATH it started with, so a PATH change in Windows never reaches it.
   New shells read the PATH from the registry instead. Free the result with HeapFree. */
static wchar_t *registry_path(HKEY root, const wchar_t *subkey) {
  HKEY key;
  if (RegOpenKeyExW(root, subkey, 0, KEY_QUERY_VALUE, &key) != ERROR_SUCCESS) return NULL;
  DWORD type = 0, bytes = 0;
  wchar_t *raw = NULL, *expanded = NULL;
  if (RegQueryValueExW(key, L"Path", NULL, &type, NULL, &bytes) == ERROR_SUCCESS &&
      (type == REG_SZ || type == REG_EXPAND_SZ) && (raw = calloc(bytes / sizeof(wchar_t) + 1, sizeof(wchar_t))) &&
      RegQueryValueExW(key, L"Path", NULL, NULL, (BYTE *)raw, &bytes) == ERROR_SUCCESS) {
    DWORD chars = ExpandEnvironmentStringsW(raw, NULL, 0);
    expanded = chars ? calloc(chars, sizeof(wchar_t)) : NULL;
    if (expanded && !ExpandEnvironmentStringsW(raw, expanded, chars)) { free(expanded); expanded = NULL; }
  }
  free(raw);
  RegCloseKey(key);
  return expanded;
}

static wchar_t *terminal_launch_environment(void) {
  wchar_t *inherited = GetEnvironmentStringsW();
  if (!inherited) return NULL;
  wchar_t *machine = registry_path(HKEY_LOCAL_MACHINE,
    L"SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment");
  wchar_t *user = registry_path(HKEY_CURRENT_USER, L"Environment");
  bool replace_path = machine || user;
  size_t chars = 2 + 5 + (machine ? wcslen(machine) : 0) + (user ? wcslen(user) : 0) + 2;
  for (const wchar_t *entry = inherited; *entry; entry += wcslen(entry) + 1) chars += wcslen(entry) + 1;
  wchar_t *block = HeapAlloc(GetProcessHeap(), 0, chars * sizeof(wchar_t));
  if (block) {
    wchar_t *out = block;
    for (const wchar_t *entry = inherited; *entry; entry += wcslen(entry) + 1) {
      if (replace_path && _wcsnicmp(entry, L"Path=", 5) == 0) continue;
      size_t length = wcslen(entry) + 1;
      memcpy(out, entry, length * sizeof(wchar_t));
      out += length;
    }
    if (replace_path)
      out += _snwprintf(out, chars - (size_t)(out - block), L"Path=%ls%ls%ls",
        machine ? machine : L"", machine && user ? L";" : L"", user ? user : L"") + 1;
    *out = L'\0';
  }
  free(machine);
  free(user);
  FreeEnvironmentStringsW(inherited);
  return block;
}

static bool start_launch(TerminalSession *session, const char *id,
                         const char *userdir, const char *project, const char *shell,
                         const char *cwd, const char *datadir) {
  if (id && !anvil_terminal_id_valid(id)) return false;
  ReconnectJob *job = calloc(1, sizeof(*job));
  if (!job) return false;
  InitializeCriticalSection(&job->lock); job->references = 2;
  job->userdir = _strdup(userdir); job->project = _strdup(project);
  job->shell = _strdup(shell ? shell : ""); job->cwd = _strdup(cwd ? cwd : "");
  job->datadir = _strdup(datadir);
  job->launch = id ? ANVIL_HOST_REVIVE : session->prepared ? ANVIL_HOST_PREPARED : ANVIL_HOST_NEW;
  job->environment = terminal_launch_environment();
  job->size = (AnvilTerminalSize){ session->cols, session->rows, session->cell_width, session->cell_height };
  job->scrollback_lines = session->scrollback_lines; job->has_scrollback_lines = session->has_scrollback_lines;
  if (id) { memcpy(job->id, id, sizeof(job->id)); memcpy(session->id, id, sizeof(session->id)); }
  HANDLE thread = job->userdir && job->project && job->shell && job->cwd && job->datadir && job->environment
    ? CreateThread(NULL, 0, reconnect_main, job, 0, NULL) : NULL;
  if (!thread) { job->references = 1; release_reconnect(job); return false; }
  CloseHandle(thread); session->reconnect = job;
  session->revived = id != NULL;
  session->initial_restore = session->transport_released = true;
  session->reconnect_started = GetTickCount64(); session->reconnect_delay = 250;
  return true;
}

static bool cancel_reconnect(TerminalSession *session, uint16_t type) {
  ReconnectJob *job = session->reconnect;
  if (!job) return false;
  EnterCriticalSection(&job->lock);
  /* A new shell that no view accepted must not survive as an unnamed session. */
  if (job->userdir && job->launch != ANVIL_HOST_REVIVE) type = ANVIL_TERMINAL_CLOSE;
  bool owns_command = !job->done;
  if (owns_command) {
    /* An unaccepted restore does not own another client's shell. */
    if (session->initial_restore && !job->connected && !job->userdir) type = ANVIL_TERMINAL_DETACH;
    job->final_type = type;
    if (ends_host(type)) InterlockedIncrement(&pending_close_commands);
  } else if (job->connected && (job->userdir || session->attach_count)) {
    job->final_type = type;
    InterlockedIncrement(&job->references);
    if (ends_host(type)) InterlockedIncrement(&pending_close_commands);
    HANDLE thread = CreateThread(NULL, 0, finish_reconnect, job, 0, NULL);
    if (thread) { CloseHandle(thread); owns_command = true; }
    else {
      if (ends_host(type)) InterlockedDecrement(&pending_close_commands);
      release_reconnect(job);
    }
  }
  LeaveCriticalSection(&job->lock);
  session->reconnect = NULL;
  release_reconnect(job);
  return owns_command;
}

static void clear_replay(TerminalSession *session) {
  if (session->decoder) ghostty_snapshot_decoder_free(session->decoder);
  session->decoder = NULL;
  if (session->replay) anvil_memory_account(ANVIL_MEMORY_TERMINAL_SNAPSHOTS, -(int64_t)session->replay_capacity, -1);
  free(session->replay); session->replay = NULL;
  session->replay_length = session->replay_capacity = 0;
  InterlockedExchange64(&session->replay_allocated, 0);
}

static void terminate_terminal_process(TerminalSession *session) {
  release_terminal_transport(session);
  /* Never wait for a host on the UI thread. Its kill job owns shell cleanup. */
  if (session->process && session->state == TERMINAL_STATE_FAILED && session->terminate_on_failure)
    TerminateProcess(session->process, 1);
  close_handle(&session->process);
}

static void close_session(TerminalSession *session) {
  if (!session || session->closed) return;
  session->closed = true;
  if (session->prepared_environment) HeapFree(GetProcessHeap(), 0, session->prepared_environment);
  session->prepared_environment = NULL;
  uint16_t final_type = session->prepared ? ANVIL_TERMINAL_CLOSE : session->ended ? ANVIL_TERMINAL_END
    : session->detached ? ANVIL_TERMINAL_DETACH : ANVIL_TERMINAL_CLOSE;
  /* Lua sends a remote session's last record to its Machine after the pipe closes. */
  if (session->link) {
    anvil_terminal_link_finish(session->link, final_type);
    release_terminal_transport(session);
    anvil_terminal_link_release(session->link);
    session->link = NULL;
  }
  HANDLE process = retain_handle(session->process);
  bool job_owns_command = cancel_reconnect(session, final_type);
  if (session->vt_trace_file) {
    FlushFileBuffers(session->vt_trace_file);
    close_handle(&session->vt_trace_file);
  }
  terminate_terminal_process(session);
  /* Use a fresh control connection: a cancelled write may leave a partial frame.
     No final write, connect, or host wait runs on the UI thread. */
  if (job_owns_command) { if (process) CloseHandle(process); }
  else send_final_command(session, process, final_type);
  set_terminal_state(session, TERMINAL_STATE_CLOSED);
  clear_replay(session);
  free_terminal_objects(session);
  free(session->colors); session->colors = NULL;
  if (session->snapshot_text) {
    HeapFree(GetProcessHeap(), 0, session->snapshot_text);
    anvil_memory_account(ANVIL_MEMORY_TERMINAL_SNAPSHOTS, -(int64_t)session->snapshot_text_capacity, -1);
    session->snapshot_text = NULL;
    session->snapshot_text_capacity = 0;
  }
  reset_find(session);
  free_marks(session);
  if (session->find_query) {
    HeapFree(GetProcessHeap(), 0, session->find_query);
    session->find_query = NULL;
  }
  if (session->find_matches) {
    HeapFree(GetProcessHeap(), 0, session->find_matches);
    session->find_matches = NULL;
    session->find_capacity = 0;
  }
  if (session->clipboard_text) {
    HeapFree(GetProcessHeap(), 0, session->clipboard_text);
    session->clipboard_text = NULL;
  }
  if (session->notification_title) {
    HeapFree(GetProcessHeap(), 0, session->notification_title);
    session->notification_title = NULL;
  }
  if (session->notification_body) {
    HeapFree(GetProcessHeap(), 0, session->notification_body);
    session->notification_body = NULL;
  }
}

static bool set_terminal_colors(TerminalSession *session, const TerminalColors *colors) {
  if (session->colors && session->colors != colors) {
#define SAVE_COLOR(flag, field) if (colors->flag) { session->colors->flag = true; \
    memcpy(&session->colors->field, &colors->field, sizeof(colors->field)); }
    SAVE_COLOR(has_foreground, foreground)
    SAVE_COLOR(has_background, background)
    SAVE_COLOR(has_cursor, cursor)
    SAVE_COLOR(has_palette, palette)
    SAVE_COLOR(has_minimum_contrast, minimum_contrast)
    SAVE_COLOR(has_color_vividness, color_vividness)
    SAVE_COLOR(has_selection_background, selection_background)
    SAVE_COLOR(has_selection_alpha, selection_alpha)
#undef SAVE_COLOR
  }
  if (colors->has_minimum_contrast) {
    session->contrast.minimum = colors->minimum_contrast;
  }
  if (colors->has_color_vividness) {
    session->contrast.vividness = colors->color_vividness;
  }
  if (colors->has_minimum_contrast || colors->has_color_vividness) {
    memset(session->contrast.entries, 0, sizeof(session->contrast.entries));
  }
  if (colors->has_selection_background) {
    session->selection_background = color_value(colors->selection_background);
  }
  if (colors->has_selection_alpha) session->selection_alpha = colors->selection_alpha;
  if (colors->has_foreground && ghostty_terminal_set(
      session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &colors->foreground
    ) != GHOSTTY_SUCCESS) return false;
  if (colors->has_background && ghostty_terminal_set(
      session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &colors->background
    ) != GHOSTTY_SUCCESS) return false;
  if (colors->has_background) {
    unsigned int brightness = 299u * colors->background.r +
      587u * colors->background.g + 114u * colors->background.b;
    session->color_scheme = brightness >= 128000u ?
      GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK;
    session->color_scheme_known = true;
  }
  if (colors->has_cursor && ghostty_terminal_set(
      session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &colors->cursor
    ) != GHOSTTY_SUCCESS) return false;
  if (colors->has_palette) {
    GhosttyColorRgb palette[256];
    ghostty_color_palette_default(palette);
    memcpy(palette, colors->palette, sizeof(colors->palette));
    if (ghostty_terminal_set(
        session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette
      ) != GHOSTTY_SUCCESS) return false;
  }
  return true;
}

static bool configure_terminal_model(TerminalSession *session, const TerminalColors *colors,
                                     const size_t *scrollback_max_lines);

static bool initialize_terminal(
  TerminalSession *session, const TerminalColors *colors,
  const size_t *scrollback_max_lines
) {
  if (!anvil_terminal_model_new(
    &session->terminal, session->cols, session->rows,
    session->cell_width, session->cell_height, scrollback_max_lines, &session->allocator
  )) {
    return false;
  }
  if (ghostty_render_state_new(
    &session->allocator, &session->render_state
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_render_state_row_iterator_new(
    &session->allocator, &session->row_iterator
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_render_state_row_cells_new(
    &session->allocator, &session->row_cells
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_key_encoder_new(
    &session->allocator, &session->key_encoder
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_key_event_new(
    &session->allocator, &session->key_event
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_mouse_encoder_new(
    &session->allocator, &session->mouse_encoder
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_mouse_event_new(
    &session->allocator, &session->mouse_event
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_selection_gesture_new(
    &session->allocator, &session->selection_gesture
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_selection_gesture_event_new(
    &session->allocator, &session->selection_press,
    GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_selection_gesture_event_new(
    &session->allocator, &session->selection_drag,
    GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG
  ) != GHOSTTY_SUCCESS) return false;
  if (ghostty_selection_gesture_event_new(
    &session->allocator, &session->selection_release,
    GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE
  ) != GHOSTTY_SUCCESS) return false;

  return configure_terminal_model(session, colors, scrollback_max_lines);
}

static bool configure_terminal_model(TerminalSession *session, const TerminalColors *colors,
                                     const size_t *scrollback_max_lines) {
  if (!anvil_terminal_model_options(session->terminal, scrollback_max_lines)) return false;
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, session);
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)terminal_write_pty
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_SIZE, (const void *)terminal_size
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
    (const void *)terminal_color_scheme
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_XTVERSION, (const void *)terminal_version
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
    (const void *)terminal_device_attributes
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_BELL, (const void *)terminal_bell
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
    (const void *)terminal_clipboard_write
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
    (const void *)terminal_desktop_notification
  );
  ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, (const void *)terminal_semantic_prompt
  );
  if (!set_terminal_colors(session, colors)) return false;
  session->render_pending = false;
  session->cursor_visible_published = false;
  /* The command can have ended while no Client was attached. The host's busy state still tells. */
  session->command_running = false;
  return ghostty_render_state_update(session->render_state, session->terminal) == GHOSTTY_SUCCESS;
}

static GhosttyColorRgb unpack_color(lua_Integer value) {
  uint32_t color = (uint32_t)value;
  return (GhosttyColorRgb) {
    .r = (uint8_t)(color >> 16),
    .g = (uint8_t)(color >> 8),
    .b = (uint8_t)color,
  };
}

static bool read_color_field(
  lua_State *L, int table_index, const char *name, GhosttyColorRgb *color
) {
  lua_getfield(L, table_index, name);
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return false;
  }
  lua_Integer value = luaL_checkinteger(L, -1);
  luaL_argcheck(
    L, value >= 0 && value <= 0xffffff, table_index, "terminal color is out of range"
  );
  *color = unpack_color(value);
  lua_pop(L, 1);
  return true;
}

static TerminalColors read_terminal_colors(lua_State *L, int table_index) {
  TerminalColors colors = {0};
  colors.has_foreground = read_color_field(L, table_index, "foreground", &colors.foreground);
  colors.has_background = read_color_field(L, table_index, "background", &colors.background);
  colors.has_cursor = read_color_field(L, table_index, "cursor_color", &colors.cursor);
  colors.has_selection_background = read_color_field(
    L, table_index, "selection_background", &colors.selection_background
  );
  lua_getfield(L, table_index, "minimum_contrast");
  if (!lua_isnil(L, -1)) {
    colors.minimum_contrast = luaL_checknumber(L, -1);
    luaL_argcheck(L, isfinite(colors.minimum_contrast) && colors.minimum_contrast >= 1 &&
      colors.minimum_contrast <= 21, table_index, "terminal contrast must be between 1 and 21");
    colors.has_minimum_contrast = true;
  }
  lua_pop(L, 1);
  lua_getfield(L, table_index, "color_vividness");
  if (!lua_isnil(L, -1)) {
    colors.color_vividness = luaL_checknumber(L, -1);
    luaL_argcheck(L, isfinite(colors.color_vividness) && colors.color_vividness >= 0 &&
      colors.color_vividness <= 100, table_index, "terminal vividness must be between 0 and 100");
    colors.has_color_vividness = true;
  }
  lua_pop(L, 1);
  lua_getfield(L, table_index, "selection_alpha");
  if (!lua_isnil(L, -1)) {
    lua_Integer alpha = luaL_checkinteger(L, -1);
    luaL_argcheck(L, alpha >= 0 && alpha <= 255, table_index, "selection alpha is out of range");
    colors.selection_alpha = (uint8_t)alpha;
    colors.has_selection_alpha = true;
  }
  lua_pop(L, 1);

  lua_getfield(L, table_index, "palette");
  if (!lua_isnil(L, -1)) {
    luaL_checktype(L, -1, LUA_TTABLE);
    luaL_argcheck(
      L, lua_rawlen(L, -1) == 16, table_index, "terminal palette must have 16 colors"
    );
    for (int index = 0; index < 16; index++) {
      lua_rawgeti(L, -1, index + 1);
      lua_Integer value = luaL_checkinteger(L, -1);
      luaL_argcheck(
        L, value >= 0 && value <= 0xffffff, table_index, "terminal color is out of range"
      );
      colors.palette[index] = unpack_color(value);
      lua_pop(L, 1);
    }
    colors.has_palette = true;
  }
  lua_pop(L, 1);
  return colors;
}

static void report_terminal_color_scheme(TerminalSession *session) {
  if (session->viewer || !session->color_scheme_known) return;
  GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_REPORT_COLOR_SCHEME };
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode)
      != GHOSTTY_SUCCESS || !mode.value) return;
  uint8_t report[32];
  size_t length = 0;
  if (ghostty_color_scheme_report_encode(session->color_scheme, report,
      sizeof(report), &length) == GHOSTTY_SUCCESS) {
    terminal_write_pty(session->terminal, session, (const uint8_t *)report, length);
  }
}

static int f_terminal_set_colors(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  TerminalColors colors = read_terminal_colors(L, 2);
  bool had_color_scheme = session->color_scheme_known;
  GhosttyColorScheme previous_scheme = session->color_scheme;
  bool ok = terminal_model_available(session) && set_terminal_colors(session, &colors) &&
    update_terminal_render_state(session) == GHOSTTY_SUCCESS;
  if (ok) {
    GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_set(session->render_state, GHOSTTY_RENDER_STATE_OPT_DIRTY, &dirty);
    /* Programs must query the complete new palette, not the previous theme's colors. */
    if (had_color_scheme && previous_scheme != session->color_scheme) {
      report_terminal_color_scheme(session);
    }
  }
  lua_pushboolean(L, ok);
  return 1;
}

static int f_terminal_new(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  TerminalColors colors = read_terminal_colors(L, 1);
  size_t scrollback_max_lines = 0;
  bool has_scrollback_max_lines = false;
  lua_getfield(L, 1, "scrollback_lines");
  if (!lua_isnil(L, -1)) {
    lua_Integer value = luaL_checkinteger(L, -1);
    luaL_argcheck(L, value >= 0, 1, "terminal scrollback line limit is out of range");
    scrollback_max_lines = (size_t)value;
    has_scrollback_max_lines = true;
  }
  lua_pop(L, 1);
  TerminalSession *session = (TerminalSession *)lua_newuserdata(L, sizeof(*session));
  memset(session, 0, sizeof(*session));
  session->allocator = anvil_terminal_allocator(&session->memory);
  session->memory_id = InterlockedIncrement64(&memory_session_sequence);
  session->state = TERMINAL_STATE_NEW;
  session->state_revision = 1;
  session->busy = session->reported_busy = -1;
  luaL_setmetatable(L, API_TYPE_TERMINAL_SESSION);
  register_memory_session(L);
  session->has_scrollback_lines = has_scrollback_max_lines;
  session->scrollback_lines = scrollback_max_lines;
  session->colors = malloc(sizeof(colors));
  if (!session->colors) {
    lua_pop(L, 1); lua_pushnil(L); lua_pushliteral(L, "Could not allocate terminal colors"); return 2;
  }
  *session->colors = colors;

  lua_getfield(L, 1, "cols");
  bool has_size = !lua_isnil(L, -1);
  session->cols = (uint16_t)luaL_optinteger(L, -1, 80);
  lua_pop(L, 1);
  lua_getfield(L, 1, "rows");
  has_size = has_size || !lua_isnil(L, -1);
  session->rows = (uint16_t)luaL_optinteger(L, -1, 24);
  lua_pop(L, 1);
  lua_getfield(L, 1, "cell_width");
  session->cell_width = (uint32_t)luaL_optinteger(L, -1, 8);
  lua_pop(L, 1);
  lua_getfield(L, 1, "cell_height");
  session->cell_height = (uint32_t)luaL_optinteger(L, -1, 16);
  lua_pop(L, 1);
  if (session->cols == 0) session->cols = 1;
  if (session->rows == 0) session->rows = 1;
  if (session->cell_width == 0) session->cell_width = 1;
  if (session->cell_height == 0) session->cell_height = 1;
  session->wanted = (AnvilTerminalSize){ session->cols, session->rows, session->cell_width, session->cell_height };

  lua_getfield(L, 1, "cwd");
  const char *cwd = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
  lua_getfield(L, 1, "shell");
  const char *shell = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;

  DWORD error = ERROR_SUCCESS;
  lua_getglobal(L, "USERDIR");
  const char *userdir = lua_tostring(L, -1);
  lua_getfield(L, 1, "project_path");
  const char *project = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
  lua_getfield(L, 1, "session_id");
  const char *id = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
  lua_getfield(L, 1, "revive_session_id");
  const char *revive_id = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
  lua_getfield(L, 1, "remote");
  session->remote = lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_getfield(L, 1, "pane_attach");
  session->pane_attach = !id || lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_getfield(L, 1, "shared_id");
  const char *pane = lua_tostring(L, -1);
  if (id && anvil_terminal_id_valid(pane)) memcpy(session->bound_pane, pane, sizeof(session->bound_pane));
  lua_pop(L, 1);
  bool started = false;
  if (session->remote) {
    /* Lua attaches it through its Machine. */
    session->preserve_grid = !has_size;
    started = true;
    session->transport_released = true;
  } else if (id) {
    lua_getfield(L, 1, "host_pid");
    lua_Integer pid = lua_isnumber(L, -1) ? lua_tointeger(L, -1) : 0;
    lua_getfield(L, 1, "host_creation_time");
    const char *created = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
    lua_getfield(L, 1, "pipe_name");
    const char *name = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
    char expected[128]; snprintf(expected, sizeof(expected), "\\\\.\\pipe\\anvil-terminal-%s", id);
    if (anvil_terminal_id_valid(id) && pid > 0 && (uint64_t)pid <= UINT32_MAX &&
        name && strcmp(name, expected) == 0) {
      session->process = anvil_process_open((DWORD)pid, created, &error);
      if (session->process) {
        /* Keep the verified handle while requesting optional termination rights. */
        HANDLE full = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE,
          FALSE, (DWORD)pid);
        if (full) {
          if (anvil_process_identity(full, (DWORD)pid, created)) {
            close_handle(&session->process); session->process = full;
          } else CloseHandle(full);
        }
        session->host_pid = (DWORD)pid;
        memcpy(session->id, id, sizeof(session->id));
        lua_getfield(L, 1, "resume_pending");
        session->revived = lua_toboolean(L, -1);
        lua_pop(L, 1);
        session->initial_restore = true;
        session->preserve_grid = !has_size;
        started = true; /* The worker authenticates the pipe and waits for WELCOME. */
      }
    } else error = ERROR_INVALID_DATA;
  } else {
    lua_getglobal(L, "DATADIR");
    const char *datadir = luaL_checkstring(L, -1);
    lua_getfield(L, 1, "prepared");
    session->prepared = !revive_id && lua_toboolean(L, -1); lua_pop(L, 1);
    started = start_launch(session, revive_id, userdir ? userdir : ".", project, shell, cwd, datadir);
    if (!started) error = revive_id ? ERROR_INVALID_DATA : ERROR_NOT_ENOUGH_MEMORY;
  }
  lua_settop(L, 2);
  if (!started) {
    if (!id) { session->terminate_on_failure = true; set_terminal_state(session, TERMINAL_STATE_FAILED); }
    close_session(session);
    lua_pop(L, 1);
    lua_pushnil(L);
    push_windows_error(L, id ? "Could not attach to Terminal Session" : "Could not start Terminal Session process", error);
    lua_pushinteger(L, error);
    return 3;
  }
  set_terminal_state(session, TERMINAL_STATE_RECONNECTING);
  session->attached_at = GetTickCount64();
  session->attach_count = 0;

  if (!initialize_terminal(
      session, &colors,
      has_scrollback_max_lines ? &scrollback_max_lines : NULL
    )) {
    session->detached = id != NULL;
    close_session(session);
    lua_pop(L, 1);
    lua_pushnil(L);
    lua_pushliteral(L, "Could not initialize libghostty-vt");
    return 2;
  }
  if (id) {
    session->transport_released = true;
    session->reconnect_started = GetTickCount64();
    session->reconnect_delay = 250;
    lua_getfield(L, 1, "wait_for_exit");
    bool wait_for_exit = lua_toboolean(L, -1); lua_pop(L, 1);
    if (!start_reconnect(session, wait_for_exit)) {
      close_session(session); lua_pop(L, 1); lua_pushnil(L);
      lua_pushliteral(L, "Could not start Terminal Session attach worker"); return 2;
    }
  }
  return 1;
}

static bool output_drained(TerminalSession *session) {
  if (!session->read_lock_initialized || !session->pipe.handle) return true;
  bool empty = true;
  EnterCriticalSection(&session->read_lock);
  empty = session->read_queue_count == 0;
  LeaveCriticalSection(&session->read_lock);
  return empty && InterlockedCompareExchange(&session->reader_done, 0, 0) != 0;
}

static void push_status(lua_State *L, TerminalSession *session) {
  char agent_state[sizeof(session->agent_state)];
  char app[sizeof(session->agent_app)], model[sizeof(session->agent_model)];
  if (session->read_lock_initialized) EnterCriticalSection(&session->read_lock);
  LONG editor_ready = InterlockedExchange(&session->editor_ready, 0);
  LONG busy = InterlockedCompareExchange(&session->busy, 0, 0);
  memcpy(app, session->agent_app, sizeof(app));
  memcpy(model, session->agent_model, sizeof(model));
  memcpy(agent_state, session->agent_state, sizeof(agent_state));
  if (session->read_lock_initialized) LeaveCriticalSection(&session->read_lock);
  if (busy != session->reported_busy) { session->reported_busy = busy; session->state_revision++; }
  if (strcmp(agent_state, session->reported_agent_state)) {
    memcpy(session->reported_agent_state, agent_state, sizeof(agent_state));
    session->state_revision++;
  }
  if (strcmp(app, session->reported_agent_app)) {
    memcpy(session->reported_agent_app, app, sizeof(app));
    session->state_revision++;
  }
  if (strcmp(model, session->reported_agent_model)) {
    memcpy(session->reported_agent_model, model, sizeof(model));
    session->state_revision++;
  }
  bool read_failed = InterlockedCompareExchange(&session->read_failed, 0, 0) != 0;
  bool write_failed = InterlockedCompareExchange(&session->write_failed, 0, 0) != 0;
  lua_createtable(L, 0, 5);
  lua_pushstring(L, terminal_state_name(session->state));
  lua_setfield(L, -2, "kind");
  set_boolean_field(L, "host_gone", session->host_gone);
  set_boolean_field(L, "revived", session->revived);
  set_integer_field(L, "revision", (lua_Integer)session->state_revision);
  set_integer_field(L, "attach_count", session->attach_count);
  /* Attached Clients of the host, this one included, or 0 before the first ROLE. */
  set_integer_field(L, "clients", session->state == TERMINAL_STATE_RUNNING ? session->clients : 0);
  if (session->state == TERMINAL_STATE_RUNNING && session->views != session->clients)
    set_integer_field(L, "views", session->views);
  set_boolean_field(L, "render_pending", session->render_pending ||
    session->state == TERMINAL_STATE_RECONNECTING ||
    (session->state == TERMINAL_STATE_RUNNING && !session->replay_finished));
  set_boolean_field(L, "replaying", !session->replay_finished);
  if (session->viewer) {
    set_boolean_field(L, "viewer", true);
    lua_pushstring(L, session->controller_name);
    lua_setfield(L, -2, "controller");
  }
  set_integer_field(L, "editor_ready", (uint32_t)editor_ready);
  if (busy >= 0) set_boolean_field(L, "busy", busy != 0);
  if (agent_state[0] && session->state == TERMINAL_STATE_RUNNING) {
    lua_pushstring(L, agent_state);
    lua_setfield(L, -2, "agent_state");
  }
  if (app[0] && session->state == TERMINAL_STATE_RUNNING) {
    lua_pushstring(L, app);
    lua_setfield(L, -2, "agent_app");
  }
  if (model[0] && session->state == TERMINAL_STATE_RUNNING) {
    lua_pushstring(L, model);
    lua_setfield(L, -2, "agent_model");
  }
  if (session->state == TERMINAL_STATE_EXITED && session->exit_code_known) {
    lua_pushinteger(L, session->exit_code);
    lua_setfield(L, -2, "exit_code");
  }
  if (session->state == TERMINAL_STATE_FAILED && (read_failed || write_failed)) {
    DWORD error = read_failed ? session->read_error : session->write_error;
    const char *message = "The Terminal Session process ended unexpectedly";
    if (error == ERROR_INVALID_DATA) message = "The Terminal Session snapshot or protocol is invalid";
    else if (error == ERROR_PIPE_BUSY) message = "The Terminal Session already has a client";
    else if (error == ERROR_ACCESS_DENIED) message = "Cannot access the Terminal Session";
    else if (error == ERROR_TIMEOUT) message = "The Terminal Session did not respond in time";
    lua_pushstring(L, message);
    lua_setfield(L, -2, "error");
    set_integer_field(L, "transport_error", read_failed ? session->read_error : session->write_error);
  }
}

static void fail_transport(TerminalSession *session, DWORD error) {
  session->host_gone = session->process && WaitForSingleObject(session->process, 0) == WAIT_OBJECT_0;
  cancel_reconnect(session, ANVIL_TERMINAL_DETACH);
  session->terminate_on_failure = session->attach_count &&
    (error == ERROR_INVALID_DATA || error == ERROR_NOT_ENOUGH_MEMORY);
  session->read_error = error;
  InterlockedExchange(&session->read_failed, 1);
  set_terminal_state(session, TERMINAL_STATE_FAILED);
  terminate_terminal_process(session);
  clear_replay(session);
}

/* Starts the reader and writer on a connection whose host sent WELCOME. The snapshot follows. */
static bool start_attached(TerminalSession *session, HANDLE handle) {
  session->read_queue_head = session->read_queue_count = 0;
  session->write_queue_head = session->write_queue_count = 0;
  /* The new connection's ROLE says who controls. An older host sends none, and this Client controls. */
  session->role_ready = session->take_pending = false;
  if (session->remote) session->bound_pane[0] = 0;
  session->views = session->clients = 0;
  if (session->viewer) { session->viewer = false; session->state_revision++; }
  session->read_error = session->write_error = 0;
  InterlockedExchange(&session->read_failed, 0); InterlockedExchange(&session->write_failed, 0);
  InterlockedExchange(&session->reader_done, 0); InterlockedExchange(&session->closing, 0);
  InterlockedExchange64((LONG64 *)&session->replay_bytes, 0);
  session->transport_released = false;
  if (!anvil_ipc_pipe_init(&session->pipe, handle, ANVIL_TERMINAL_PROTOCOL_VERSION,
                          ANVIL_TERMINAL_MAX_PAYLOAD) || !start_terminal_io(session)) return false;
  session->attached_at = GetTickCount64(); session->attach_count++;
  session->initial_restore = false;
  set_terminal_state(session, TERMINAL_STATE_RUNNING);
  return true;
}

static bool service_transport(TerminalSession *session) {
  bool fault = session->read_failed || (session->write_failed && session->reader_done && !session->host_exited);
  if (session->remote) {
    /* Lua attaches the session again, with a new snapshot. A protocol fault ends it. */
    if (session->state == TERMINAL_STATE_RUNNING && fault) {
      if (session->read_error == ERROR_INVALID_DATA || session->read_error == ERROR_NOT_ENOUGH_MEMORY) {
        fail_transport(session, session->read_error);
        return false;
      }
      release_terminal_transport(session);
      if (session->link) { anvil_terminal_link_release(session->link); session->link = NULL; }
      clear_replay(session);
      session->replay_finished = false;
      InterlockedExchange(&session->replay_complete, 0);
      set_terminal_state(session, TERMINAL_STATE_RECONNECTING);
    }
    return session->state != TERMINAL_STATE_RECONNECTING && !session->transport_released;
  }
  if (session->state == TERMINAL_STATE_RUNNING && fault) {
    if (session->prepared) {
      send_final_command(session, retain_handle(session->process), ANVIL_TERMINAL_CLOSE);
      fail_transport(session, session->read_error ? session->read_error : session->write_error);
      return false;
    }
    if (session->read_error == ERROR_INVALID_DATA || session->read_error == ERROR_NOT_ENOUGH_MEMORY ||
        !session->process || WaitForSingleObject(session->process, 0) != WAIT_TIMEOUT) {
      fail_transport(session, session->read_error ? session->read_error : session->write_error);
      return false;
    }
    release_terminal_transport(session);
    clear_replay(session);
    session->replay_finished = false;
    InterlockedExchange(&session->replay_complete, 0);
    set_terminal_state(session, TERMINAL_STATE_RECONNECTING);
    session->reconnect_started = GetTickCount64();
    session->reconnect_delay = 250;
    session->reconnect_at = 0;
    if (!start_reconnect(session, false)) fail_transport(session, ERROR_NOT_ENOUGH_MEMORY);
  }
  if (session->state == TERMINAL_STATE_RECONNECTING) {
    uint64_t now = GetTickCount64();
    if (now - session->reconnect_started >= 30000) {
      fail_transport(session, ERROR_TIMEOUT); return false;
    }
    ReconnectJob *job = session->reconnect;
    if (!job) {
      if (now >= session->reconnect_at && !start_reconnect(session, false))
        fail_transport(session, ERROR_NOT_ENOUGH_MEMORY);
      return false;
    }
    if (!InterlockedCompareExchange(&job->done, 0, 0)) return false;
    EnterCriticalSection(&job->lock);
    bool connected = job->connected;
    DWORD error = job->error;
    HANDLE handle = NULL;
    if (connected) {
      if (job->userdir) {
        close_handle(&session->process);
        DuplicateHandle(GetCurrentProcess(), job->process, GetCurrentProcess(), &session->process,
          0, FALSE, DUPLICATE_SAME_ACCESS);
        session->host_pid = job->host_pid;
        memcpy(session->id, job->id, sizeof(session->id));
        if (session->prepared) {
          session->prepared_environment = job->environment;
          job->environment = NULL;
        }
      }
      handle = job->pipe.handle; job->pipe.handle = NULL;
      session->shell_pid = job->shell_pid;
      session->client_id = job->client_id;
      session->cols = job->size.cols; session->rows = job->size.rows;
    }
    LeaveCriticalSection(&job->lock);
    session->reconnect = NULL; release_reconnect(job);
    if (!connected) {
      if (session->initial_restore || WaitForSingleObject(session->process, 0) != WAIT_TIMEOUT ||
          error == ERROR_INVALID_DATA || error == ERROR_ACCESS_DENIED) fail_transport(session, error);
      else {
        session->reconnect_at = now + session->reconnect_delay;
        session->reconnect_delay = session->reconnect_delay < 2000 ? session->reconnect_delay * 2 : 2000;
      }
      return false;
    }
    if (!start_attached(session, handle)) { fail_transport(session, ERROR_NOT_ENOUGH_MEMORY); return false; }
    if (session->activated_prepared && !enqueue_record(session, ANVIL_TERMINAL_ACTIVATE, NULL, 0)) {
      fail_transport(session, ERROR_BROKEN_PIPE); return false;
    }
  }
  return !session->transport_released;
}

static bool resize_model(TerminalSession *session, AnvilTerminalSize size) {
  if (ghostty_terminal_resize(session->terminal, size.cols, size.rows, size.cell_width, size.cell_height)
      != GHOSTTY_SUCCESS) return false;
  session->cols = size.cols; session->rows = size.rows;
  session->cell_width = size.cell_width; session->cell_height = size.cell_height;
  update_terminal_render_state(session);
  session->render_generation++;
  return true;
}

/* UI thread, at the ROLE's place in the output. A Viewer's screen follows the host's size there. A Controller
   sets the size itself, so it ignores the size, except in the ROLE that makes it the Controller. */
static void apply_role(TerminalSession *session, const AnvilTerminalRole *role) {
  bool was_viewer = session->viewer;
  session->viewer = !role->controller;
  /* A refused TAKE always meets a newer generation. A ROLE that only counts Clients keeps the request. */
  if (role->generation != session->control_generation) session->take_pending = false;
  session->control_generation = role->generation;
  session->clients = role->clients;
  session->views = role->views ? role->views : role->clients;
  bool name_changed = strcmp(session->controller_name, role->controller_name) != 0;
  memcpy(session->controller_name, role->controller_name, sizeof(session->controller_name));
  if (was_viewer != session->viewer || (session->viewer && name_changed)) session->state_revision++;
  AnvilTerminalSize size = { role->size.cols, role->size.rows, session->cell_width, session->cell_height };
  if ((session->viewer || was_viewer) && size.cols && size.rows && size.cols <= 32767 && size.rows <= 32767 &&
      (size.cols != session->cols || size.rows != session->rows)) resize_model(session, size);
  /* The View can change size while it waits for control. */
  AnvilTerminalSize wanted = wanted_size(session);
  if (!session->viewer && was_viewer && (wanted.cols != session->cols || wanted.rows != session->rows) &&
      enqueue_record(session, ANVIL_TERMINAL_RESIZE, (const uint8_t *)&wanted, sizeof(wanted)))
    resize_model(session, wanted);
}

/* READY is one published update. History uses bounded page steps afterward. */
static bool service_replay(TerminalSession *session, bool *changed) {
  if (session->replay_finished) return true;
  if (!InterlockedCompareExchange(&session->replay_complete, 0, 0)) return false;
  if (!session->decoder) {
    GhosttyTerminal restored = NULL;
    GhosttyRenderState render = NULL;
    GhosttySelectionGesture gesture = NULL;
    size_t continuation = ANVIL_TERMINAL_CONTINUATION_LIMIT;
    if (ghostty_snapshot_decoder_new_buf(&session->allocator, &session->decoder,
        session->replay, session->replay_length) != GHOSTTY_SUCCESS ||
        ghostty_snapshot_decoder_set(session->decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES,
          &continuation) != GHOSTTY_SUCCESS ||
        ghostty_snapshot_decoder_ready(session->decoder, &restored) != GHOSTTY_SUCCESS ||
        ghostty_render_state_new(&session->allocator, &render) != GHOSTTY_SUCCESS ||
        ghostty_selection_gesture_new(&session->allocator, &gesture) != GHOSTTY_SUCCESS) {
      clear_replay(session);
      if (gesture) ghostty_selection_gesture_free(gesture, restored);
      if (render) ghostty_render_state_free(render);
      if (restored) ghostty_terminal_free(restored);
      fail_transport(session, ERROR_INVALID_DATA); return false;
    }
    /* Gesture pins belong to the old model. Release them before that model. */
    ghostty_selection_gesture_free(session->selection_gesture, session->terminal);
    ghostty_render_state_free(session->render_state);
    ghostty_terminal_free(session->terminal);
    session->terminal = restored; session->render_state = render;
    session->selection_gesture = gesture;
    session->synchronized_output_started_ms = session->cursor_hide_started_ms = 0;
    if (!configure_terminal_model(session, session->colors,
        session->has_scrollback_lines ? &session->scrollback_lines : NULL)) {
      fail_transport(session, ERROR_INVALID_DATA); return false;
    }
    session->render_generation++;
    *changed = true;
    /* The attach ROLE comes before the snapshot. It applies with the snapshot, so a key typed when the screen
       shows goes out with its role. */
    EnterCriticalSection(&session->read_lock);
    bool role = session->role_ready;
    AnvilTerminalRole next = session->role_next;
    if (role) { session->role_ready = false; WakeConditionVariable(&session->read_ready); }
    LeaveCriticalSection(&session->read_lock);
    if (role) {
      apply_role(session, &next);
      /* Focus can arrive before the attach ROLE. Later role changes are not focus events. */
      if (session->focus_can_take) request_control(session);
    }
    return false;
  }
  uint64_t deadline = GetTickCount64() + 2;
  for (unsigned pages = 0; pages < 4; pages++) {
    GhosttyResult result = ghostty_snapshot_decoder_next(session->decoder);
    if (result == GHOSTTY_NO_VALUE) {
      size_t consumed = 0;
      if (ghostty_snapshot_decoder_get(session->decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET,
          &consumed) != GHOSTTY_SUCCESS || consumed != session->replay_length) {
        fail_transport(session, ERROR_INVALID_DATA); return false;
      }
      clear_replay(session); session->replay_finished = true;
      ghostty_terminal_resize(session->terminal, session->cols, session->rows,
        session->cell_width, session->cell_height);
      /* The program kept running while detached. Its last appearance can differ from this Client's.
         Wait for the restored subscription, palette and Controller role before sending the report. */
      report_terminal_color_scheme(session);
      session->render_pending = true;
      return true;
    }
    if (result != GHOSTTY_SUCCESS) { fail_transport(session, ERROR_INVALID_DATA); return false; }
    session->render_pending = true;
    if (GetTickCount64() >= deadline) break;
  }
  if (update_terminal_render_state(session) == GHOSTTY_SUCCESS && !session->render_pending) {
    session->render_generation++; *changed = true;
  }
  return false;
}

static int f_terminal_update(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (session->closed) {
    lua_pushboolean(L, false);
    push_status(L, session);
    return 2;
  }
  bool changed = false;
  if (!service_transport(session) || !service_replay(session, &changed)) {
    lua_pushboolean(L, changed);
    push_status(L, session);
    return 2;
  }

  uint8_t buffer[65536];
  size_t total = 0;
  while (total < TERMINAL_READ_BUDGET) {
    size_t amount = 0;
    bool role = false;
    AnvilTerminalRole next;
    EnterCriticalSection(&session->read_lock);
    if (session->role_ready) {
      /* The reader set this only with an empty queue, and holds later output until this point. */
      role = true; next = session->role_next; session->role_ready = false;
      WakeConditionVariable(&session->read_ready);
    } else if (session->read_queue_count > 0) {
      amount = session->read_queue_count;
      if (amount > sizeof(buffer)) amount = sizeof(buffer);
      if (amount > TERMINAL_READ_BUDGET - total) amount = TERMINAL_READ_BUDGET - total;
      size_t contiguous = TERMINAL_READ_QUEUE_CAPACITY - session->read_queue_head;
      if (amount > contiguous) amount = contiguous;
      memcpy(buffer, session->read_queue + session->read_queue_head, amount);
      session->read_queue_head = (session->read_queue_head + amount) %
        TERMINAL_READ_QUEUE_CAPACITY;
      session->read_queue_count -= amount;
      WakeConditionVariable(&session->read_ready);
    }
    LeaveCriticalSection(&session->read_lock);
    if (role) { apply_role(session, &next); changed = true; continue; }
    if (amount == 0) break;
    if (session->vt_trace_file) {
      DWORD written = 0;
      BOOL write_ok = WriteFile(
        session->vt_trace_file, buffer, (DWORD)amount, &written, NULL
      );
      if (!write_ok || written != (DWORD)amount) {
        session->vt_trace_error = write_ok ? ERROR_WRITE_FAULT : GetLastError();
        close_handle(&session->vt_trace_file);
      } else {
        session->vt_trace_bytes += written;
      }
    }
    ghostty_terminal_vt_write(session->terminal, buffer, amount);
    session->output_bytes_parsed += amount;
    total += amount;
    changed = true;
  }

  if (changed) session->render_pending = true;
  changed = false;
  if (session->render_pending) {
    if (update_terminal_render_state(session) == GHOSTTY_SUCCESS && !session->render_pending) {
      changed = true;
      session->render_generation++;
    }
  }
  bool output_remains = false;
  EnterCriticalSection(&session->read_lock);
  output_remains = session->read_queue_count > 0 || session->role_ready;
  LeaveCriticalSection(&session->read_lock);
  if (output_remains) wake_for_terminal_output(session);
  bool host_exited = InterlockedCompareExchange(&session->host_exited, 0, 0) != 0;
  bool was_draining = session->state == TERMINAL_STATE_DRAINING;
  if (session->state == TERMINAL_STATE_RUNNING && host_exited) {
    set_terminal_state(session, TERMINAL_STATE_DRAINING);
  }
  bool read_failed = InterlockedCompareExchange(&session->read_failed, 0, 0) != 0;
  bool write_failed = InterlockedCompareExchange(&session->write_failed, 0, 0) != 0;
  if (session->state == TERMINAL_STATE_DRAINING &&
      (read_failed || (write_failed && session->reader_done && !host_exited))) {
    fail_transport(session, read_failed ? session->read_error : session->write_error);
  }
  /* Publish draining once, even when EXITED arrives with an empty local queue. */
  if (was_draining && session->state == TERMINAL_STATE_DRAINING && output_drained(session)) {
    terminate_terminal_process(session);
    set_terminal_state(session, TERMINAL_STATE_EXITED);
  }
  if (session->render_pending &&
      (session->state == TERMINAL_STATE_EXITED || session->state == TERMINAL_STATE_FAILED) &&
      update_terminal_render_state(session) == GHOSTTY_SUCCESS && !session->render_pending) {
    changed = true;
    session->render_generation++;
  }
  lua_pushboolean(L, changed);
  push_status(L, session);
  return 2;
}

static int f_terminal_write(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t length = 0;
  const char *text = luaL_checklstring(L, 2, &length);
  uint64_t rejected_before = session->rejected_writes;
  bool ok = write_typed(session, (const uint8_t *)text, length);
  lua_pushboolean(L, ok);
  if (ok) return 1;
  if (session->rejected_writes != rejected_before) {
    lua_pushliteral(L, "queue_full");
    return 2;
  }
  lua_pushstring(L, terminal_state_name(session->state));
  return 2;
}

static int f_terminal_resume_agent(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t length = 0;
  const char *text = luaL_optlstring(L, 2, "", &length);
  lua_pushboolean(L, session->revived && !session->viewer &&
    enqueue_record(session, ANVIL_TERMINAL_RESUME_AGENT, (const uint8_t *)text, length));
  return 1;
}

static int f_terminal_defer_agent(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  lua_pushboolean(L, session->revived && !session->viewer &&
    enqueue_record(session, ANVIL_TERMINAL_DEFER_AGENT, NULL, 0));
  return 1;
}

static int f_terminal_trace(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (lua_isnoneornil(L, 2)) {
    if (!session->vt_trace_file) {
      lua_pushboolean(L, false);
      lua_pushinteger(L, (lua_Integer)session->vt_trace_bytes);
      if (session->vt_trace_error != ERROR_SUCCESS) {
        push_windows_error(L, "Terminal VT trace failed", session->vt_trace_error);
      } else {
        lua_pushliteral(L, "Terminal VT trace is not active");
      }
      return 3;
    }
    if (!FlushFileBuffers(session->vt_trace_file) &&
        session->vt_trace_error == ERROR_SUCCESS) {
      session->vt_trace_error = GetLastError();
    }
    close_handle(&session->vt_trace_file);
    lua_pushboolean(L, session->vt_trace_error == ERROR_SUCCESS);
    lua_pushinteger(L, (lua_Integer)session->vt_trace_bytes);
    if (session->vt_trace_error != ERROR_SUCCESS) {
      push_windows_error(L, "Terminal VT trace failed", session->vt_trace_error);
      return 3;
    }
    return 2;
  }

  const char *path = luaL_checkstring(L, 2);
  if (session->closed || !terminal_model_available(session)) {
    lua_pushboolean(L, false);
    lua_pushliteral(L, "Terminal session is closed");
    return 2;
  }
  if (session->vt_trace_file) {
    lua_pushboolean(L, false);
    lua_pushliteral(L, "Terminal VT trace is already active");
    return 2;
  }
  if (!path[0]) {
    lua_pushboolean(L, false);
    lua_pushliteral(L, "Terminal VT trace path is empty");
    return 2;
  }

  wchar_t *wide_path = utf8_to_wide(path);
  if (!wide_path) {
    lua_pushboolean(L, false);
    lua_pushliteral(L, "Terminal VT trace path is not valid UTF-8");
    return 2;
  }
  HANDLE file = CreateFileW(
    wide_path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_DELETE,
    NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL
  );
  HeapFree(GetProcessHeap(), 0, wide_path);
  if (file == INVALID_HANDLE_VALUE) {
    DWORD error = GetLastError();
    lua_pushboolean(L, false);
    push_windows_error(L, "Could not start terminal VT trace", error);
    return 2;
  }
  session->vt_trace_file = file;
  session->vt_trace_bytes = 0;
  session->vt_trace_error = ERROR_SUCCESS;
  lua_pushboolean(L, true);
  return 1;
}

static int f_terminal_paste(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t length = 0;
  const char *text = luaL_checklstring(L, 2, &length);
  bool allow_unsafe = lua_toboolean(L, 3) != 0;
  if (!terminal_is_live(session)) {
    lua_pushboolean(L, false);
    lua_pushstring(L, terminal_state_name(session->state));
    return 2;
  }
  bool safe = ghostty_paste_is_safe(text, length);
  if (!safe && !allow_unsafe) {
    lua_pushboolean(L, false);
    lua_pushliteral(L, "unsafe");
    return 2;
  }

  GhosttyTerminalModeConfig mode = {
    .mode = GHOSTTY_MODE_BRACKETED_PASTE,
    .value = false,
  };
  ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode);

  size_t capacity = length + 16;
  char *input = (char *)HeapAlloc(GetProcessHeap(), 0, length ? length : 1);
  uint8_t *encoded = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, capacity);
  if (!input || !encoded) {
    if (input) HeapFree(GetProcessHeap(), 0, input);
    if (encoded) HeapFree(GetProcessHeap(), 0, encoded);
    lua_pushboolean(L, false);
    lua_pushliteral(L, "out_of_memory");
    return 2;
  }
  if (length) memcpy(input, text, length);

  size_t written = 0;
  GhosttyResult result = ghostty_paste_encode(
    input, length, mode.value, encoded, capacity, &written
  );
  uint64_t rejected_before = session->rejected_writes;
  bool ok = result == GHOSTTY_SUCCESS && write_typed(
    session, (const uint8_t *)encoded, written
  );
  HeapFree(GetProcessHeap(), 0, input);
  HeapFree(GetProcessHeap(), 0, encoded);
  lua_pushboolean(L, ok);
  if (!ok) lua_pushstring(L,
    session->rejected_writes != rejected_before ? "queue_full" : "write_failed");
  return ok ? 1 : 2;
}

static void push_terminal_stats(lua_State *L, TerminalSession *session) {
  uint64_t read_queue_high_water = 0;
  size_t read_queue_bytes = 0, write_queue_bytes = 0;
  if (session->read_lock_initialized) {
    EnterCriticalSection(&session->read_lock);
    read_queue_high_water = session->read_queue_high_water;
    read_queue_bytes = session->read_queue_count;
    LeaveCriticalSection(&session->read_lock);
  } else read_queue_high_water = session->read_queue_high_water;
  if (session->write_lock_initialized) {
    EnterCriticalSection(&session->write_lock);
    write_queue_bytes = session->write_queue_count;
    LeaveCriticalSection(&session->write_lock);
  }
  lua_createtable(L, 0, 30);
  set_integer_field(L, "memory_id", session->memory_id);
  set_integer_field(L, "model_bytes", session->memory.bytes);
  set_integer_field(L, "model_peak_bytes", session->memory.peak_bytes);
  set_integer_field(L, "model_objects", session->memory.objects);
  set_integer_field(L, "read_queue_capacity", session->read_queue ? TERMINAL_READ_QUEUE_CAPACITY : 0);
  set_integer_field(L, "write_queue_capacity", session->write_queue ? TERMINAL_WRITE_QUEUE_CAPACITY : 0);
  set_integer_field(L, "read_queue_bytes", read_queue_bytes);
  set_integer_field(L, "write_queue_bytes", write_queue_bytes);
  set_integer_field(L, "replay_capacity", InterlockedCompareExchange64(&session->replay_allocated, 0, 0));
  set_integer_field(L, "snapshot_text_capacity", session->snapshot_text_capacity);
  lua_pushboolean(L, session->prepared); lua_setfield(L, -2, "prepared");
  lua_pushboolean(L, session->remote); lua_setfield(L, -2, "remote");
  lua_pushstring(L, terminal_state_name(session->state)); lua_setfield(L, -2, "state");
  set_integer_field(L, "output_bytes_read", (lua_Integer)InterlockedCompareExchange64(
    &session->output_bytes_read, 0, 0));
  set_integer_field(L, "output_bytes_parsed", (lua_Integer)session->output_bytes_parsed);
  set_integer_field(L, "input_bytes_queued", (lua_Integer)session->input_bytes_queued);
  set_integer_field(L, "read_queue_high_water", (lua_Integer)read_queue_high_water);
  set_integer_field(L, "write_queue_high_water", (lua_Integer)session->write_queue_high_water);
  set_integer_field(L, "rejected_writes", (lua_Integer)session->rejected_writes);
  set_integer_field(L, "render_generation", (lua_Integer)session->render_generation);
  set_integer_field(L, "host_pid", session->host_pid);
  set_integer_field(L, "shell_pid", session->shell_pid);
  set_integer_field(L, "attached_at", session->attached_at);
  set_integer_field(L, "replay_bytes", InterlockedCompareExchange64((LONG64 *)&session->replay_bytes, 0, 0));
  lua_pushstring(L, session->id); lua_setfield(L, -2, "session_id");
  set_integer_field(L, "attach_count", session->attach_count);
}

static int f_terminal_stats(lua_State *L) {
  push_terminal_stats(L, check_session(L, 1));
  return 1;
}

static int f_memory_stats(lua_State *L) {
  lua_newtable(L);
  int result = lua_gettop(L), count = 0;
  lua_pushlightuserdata(L, &memory_sessions_key);
  lua_rawget(L, LUA_REGISTRYINDEX);
  if (lua_istable(L, -1)) {
    lua_pushnil(L);
    while (lua_next(L, -2)) {
      TerminalSession *session = lua_touserdata(L, -2);
      lua_pop(L, 1);
      if (!session->closed) {
        push_terminal_stats(L, session);
        lua_rawseti(L, result, ++count);
      }
    }
  }
  lua_pop(L, 1);
  return 1;
}

static int f_terminal_activate(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  /* The launch job owns an immutable environment until the UI accepts its result. */
  bool starting = session->state == TERMINAL_STATE_RECONNECTING && session->reconnect &&
    session->reconnect->launch == ANVIL_HOST_PREPARED;
  const wchar_t *environment = starting ? session->reconnect->environment : session->prepared_environment;
  wchar_t *current = terminal_launch_environment();
  bool same_environment = current && environment;
  if (same_environment) {
    const wchar_t *a = current, *b = environment;
    while (*a || *b) {
      if (wcscmp(a, b)) { same_environment = false; break; }
      a += wcslen(a) + 1; b += wcslen(b) + 1;
    }
  }
  if (current) HeapFree(GetProcessHeap(), 0, current);
  bool ok = session->prepared && same_environment && (starting ||
    (session->state == TERMINAL_STATE_RUNNING && !session->transport_released &&
     enqueue_record(session, ANVIL_TERMINAL_ACTIVATE, NULL, 0)));
  if (ok) {
    session->prepared = false;
    session->activated_prepared = true;
    HeapFree(GetProcessHeap(), 0, session->prepared_environment); session->prepared_environment = NULL;
  }
  lua_pushboolean(L, ok);
  return 1;
}

static int f_terminal_resize(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint16_t cols = (uint16_t)luaL_checkinteger(L, 2);
  uint16_t rows = (uint16_t)luaL_checkinteger(L, 3);
  uint32_t cell_width = (uint32_t)luaL_checkinteger(L, 4);
  uint32_t cell_height = (uint32_t)luaL_checkinteger(L, 5);
  if (!terminal_is_live(session) || session->transport_released || !session->pipe.handle ||
      cols == 0 || rows == 0 || cols > 32767 || rows > 32767 ||
      cell_width == 0 || cell_height == 0) {
    lua_pushboolean(L, false);
    return 1;
  }

  AnvilTerminalSize size = { cols, rows, cell_width, cell_height };
  session->wanted = size;
  session->preserve_grid = false;
  /* A Viewer keeps the Controller's grid, but draws it with its own cells. Its size goes with its request for
     control. */
  if (session->viewer) {
    session->cell_width = cell_width; session->cell_height = cell_height;
    if (session->replay_finished)
      resize_model(session, (AnvilTerminalSize){ session->cols, session->rows, cell_width, cell_height });
    lua_pushboolean(L, true);
    return 1;
  }
  if (!enqueue_record(session, ANVIL_TERMINAL_RESIZE, (const uint8_t *)&size, sizeof(size))) {
    lua_pushboolean(L, false);
    return 1;
  }
  if (session->replay_finished && ghostty_terminal_resize(
    session->terminal, cols, rows, cell_width, cell_height
  ) != GHOSTTY_SUCCESS) {
    lua_pushboolean(L, false);
    return 1;
  }
  session->cols = cols;
  session->rows = rows;
  session->cell_width = cell_width;
  session->cell_height = cell_height;
  update_terminal_render_state(session);
  session->render_generation++;
  lua_pushboolean(L, true);
  return 1;
}

/* `session:attach_remote {session_id, shell_pid, cols, rows}` connects a remote session after its
   Machine attached it to the host. It returns the Terminal link whose records Lua carries to the Machine, or
   nil and an error. The snapshot and the output then arrive through the link. */
static int f_terminal_attach_remote(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  if (!session->remote || session->closed || session->state != TERMINAL_STATE_RECONNECTING) {
    lua_pushnil(L); lua_pushliteral(L, "The session is not waiting for its Machine"); return 2;
  }
  lua_Integer values[3];
  const char *names[] = { "shell_pid", "cols", "rows" };
  for (int i = 0; i < 3; i++) {
    lua_getfield(L, 2, names[i]);
    values[i] = luaL_checkinteger(L, -1);
    lua_pop(L, 1);
    if (values[i] < 1 || values[i] > (i == 0 ? UINT32_MAX : 32767))
      return luaL_error(L, "%s is out of range", names[i]);
  }
  lua_getfield(L, 2, "session_id");
  const char *id = luaL_checkstring(L, -1);
  if (!anvil_terminal_id_valid(id)) return luaL_error(L, "session_id is not valid");
  memcpy(session->id, id, sizeof(session->id));
  lua_pop(L, 1);
  HANDLE handle = NULL; DWORD error = 0;
  AnvilTerminalLink *link = anvil_terminal_link_pair(&handle, &error);
  if (!link) {
    lua_pushnil(L);
    push_windows_error(L, "Could not connect the Terminal Session", error);
    return 2;
  }
  if (session->link) anvil_terminal_link_release(session->link);
  session->link = link;
  session->shell_pid = (DWORD)values[0];
  session->cols = (uint16_t)values[1]; session->rows = (uint16_t)values[2];
  if (!start_attached(session, handle)) {
    fail_transport(session, ERROR_NOT_ENOUGH_MEMORY);
    lua_pushnil(L); lua_pushliteral(L, "Could not connect the Terminal Session"); return 2;
  }
  anvil_terminal_link_push(L, link);
  return 1;
}

/* Returns the View's own size: cols, rows, cell width and cell height. A Viewer shows another size. Returns
   nothing for a closed session. */
static int f_terminal_wanted_size(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (session->closed) return 0;
  AnvilTerminalSize size = wanted_size(session);
  lua_pushinteger(L, size.cols); lua_pushinteger(L, size.rows);
  lua_pushinteger(L, size.cell_width); lua_pushinteger(L, size.cell_height);
  lua_pushboolean(L, session->preserve_grid);
  return 5;
}

/* Takes control without input. Returns false for a Controller or a closed session. */
static int f_terminal_bind_pane(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t length;
  const char *id = luaL_checklstring(L, 2, &length);
  luaL_argcheck(L, length == 32 && strspn(id, "0123456789abcdef") == length, 2, "invalid shared Pane ID");
  if (session->state == TERMINAL_STATE_RUNNING && strcmp(id, session->bound_pane) &&
      enqueue_record(session, ANVIL_TERMINAL_PANE, (const uint8_t *)id, length))
    memcpy(session->bound_pane, id, length + 1);
  return 0;
}

static int f_terminal_take_control(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  lua_pushboolean(L, request_control(session));
  return 1;
}

static int f_terminal_request_editor(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  lua_Integer value = luaL_checkinteger(L, 2);
  luaL_argcheck(L, value > 0 && value <= UINT32_MAX, 2, "invalid editor request token");
  uint32_t token = (uint32_t)value;
  lua_pushboolean(L, terminal_is_live(session) && session->replay_finished &&
    enqueue_record(session, ANVIL_TERMINAL_EDITOR_REQUEST, (const uint8_t *)&token, sizeof(token)));
  return 1;
}

/* Makes the host record `path` as the session's Project. A moved Pane's new Project sends it. */
static int f_terminal_set_project(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t length = 0;
  const char *path = luaL_checklstring(L, 2, &length);
  luaL_argcheck(L, length && length < 32768 && !memchr(path, 0, length), 2, "invalid Project path");
  lua_pushboolean(L, terminal_is_live(session) &&
    enqueue_record(session, ANVIL_TERMINAL_PROJECT, (const uint8_t *)path, (uint32_t)length));
  return 1;
}

static int f_terminal_clear(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!terminal_is_live(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  static const uint8_t clear_sequence[] = "\x1b[2J\x1b[3J\x1b[H";
  if (!enqueue_record(session, ANVIL_TERMINAL_CLEAR, NULL, 0)) { lua_pushboolean(L, false); return 1; }
  if (!session->replay_finished) { lua_pushboolean(L, true); return 1; }
  ghostty_terminal_vt_write(
    session->terminal, clear_sequence, sizeof(clear_sequence) - 1
  );
  update_terminal_render_state(session);
  session->render_generation++;
  lua_pushboolean(L, true);
  return 1;
}

static GhosttyKey key_from_name(const char *name, uint32_t *codepoint, bool *printable) {
  *codepoint = 0;
  *printable = false;
  if (!name || !name[0]) return GHOSTTY_KEY_UNIDENTIFIED;
  if (name[1] == '\0' && name[0] >= 'a' && name[0] <= 'z') {
    *codepoint = (uint32_t)name[0];
    *printable = true;
    return (GhosttyKey)(GHOSTTY_KEY_A + (name[0] - 'a'));
  }
  if (name[1] == '\0' && name[0] >= '0' && name[0] <= '9') {
    *codepoint = (uint32_t)name[0];
    *printable = true;
    return (GhosttyKey)(GHOSTTY_KEY_DIGIT_0 + (name[0] - '0'));
  }
  if (name[0] == 'f' && name[1] >= '1' && name[1] <= '9') {
    char *end = NULL;
    long number = strtol(name + 1, &end, 10);
    if (end && *end == '\0' && number >= 1 && number <= 25) {
      return (GhosttyKey)(GHOSTTY_KEY_F1 + number - 1);
    }
  }

  struct KeyName { const char *name; GhosttyKey key; uint32_t codepoint; bool printable; };
  static const struct KeyName names[] = {
    { "return", GHOSTTY_KEY_ENTER, 0, false },
    { "enter", GHOSTTY_KEY_ENTER, 0, false },
    { "backspace", GHOSTTY_KEY_BACKSPACE, 0, false },
    { "delete", GHOSTTY_KEY_DELETE, 0, false },
    { "escape", GHOSTTY_KEY_ESCAPE, 0, false },
    { "tab", GHOSTTY_KEY_TAB, 0, false },
    { "left", GHOSTTY_KEY_ARROW_LEFT, 0, false },
    { "right", GHOSTTY_KEY_ARROW_RIGHT, 0, false },
    { "up", GHOSTTY_KEY_ARROW_UP, 0, false },
    { "down", GHOSTTY_KEY_ARROW_DOWN, 0, false },
    { "home", GHOSTTY_KEY_HOME, 0, false },
    { "end", GHOSTTY_KEY_END, 0, false },
    { "pageup", GHOSTTY_KEY_PAGE_UP, 0, false },
    { "pagedown", GHOSTTY_KEY_PAGE_DOWN, 0, false },
    { "insert", GHOSTTY_KEY_INSERT, 0, false },
    { "space", GHOSTTY_KEY_SPACE, ' ', true },
    { "-", GHOSTTY_KEY_MINUS, '-', true },
    { "=", GHOSTTY_KEY_EQUAL, '=', true },
    { "[", GHOSTTY_KEY_BRACKET_LEFT, '[', true },
    { "]", GHOSTTY_KEY_BRACKET_RIGHT, ']', true },
    { "\\", GHOSTTY_KEY_BACKSLASH, '\\', true },
    { ";", GHOSTTY_KEY_SEMICOLON, ';', true },
    { "'", GHOSTTY_KEY_QUOTE, '\'', true },
    { ",", GHOSTTY_KEY_COMMA, ',', true },
    { ".", GHOSTTY_KEY_PERIOD, '.', true },
    { "/", GHOSTTY_KEY_SLASH, '/', true },
    { "`", GHOSTTY_KEY_BACKQUOTE, '`', true },
  };
  for (size_t index = 0; index < sizeof(names) / sizeof(names[0]); index++) {
    if (strcmp(name, names[index].name) == 0) {
      *codepoint = names[index].codepoint;
      *printable = names[index].printable;
      return names[index].key;
    }
  }
  return GHOSTTY_KEY_UNIDENTIFIED;
}

static GhosttyKey key_from_scancode(lua_Integer value) {
  SDL_Scancode scancode = (SDL_Scancode)value;
  if (scancode >= SDL_SCANCODE_A && scancode <= SDL_SCANCODE_Z) {
    return (GhosttyKey)(GHOSTTY_KEY_A + scancode - SDL_SCANCODE_A);
  }
  if (scancode >= SDL_SCANCODE_1 && scancode <= SDL_SCANCODE_9) {
    return (GhosttyKey)(GHOSTTY_KEY_DIGIT_1 + scancode - SDL_SCANCODE_1);
  }
  if (scancode == SDL_SCANCODE_0) return GHOSTTY_KEY_DIGIT_0;
  if (scancode >= SDL_SCANCODE_F1 && scancode <= SDL_SCANCODE_F12) {
    return (GhosttyKey)(GHOSTTY_KEY_F1 + scancode - SDL_SCANCODE_F1);
  }
  if (scancode >= SDL_SCANCODE_F13 && scancode <= SDL_SCANCODE_F24) {
    return (GhosttyKey)(GHOSTTY_KEY_F13 + scancode - SDL_SCANCODE_F13);
  }

  struct ScanKey { SDL_Scancode scancode; GhosttyKey key; };
  static const struct ScanKey keys[] = {
    { SDL_SCANCODE_RETURN, GHOSTTY_KEY_ENTER },
    { SDL_SCANCODE_ESCAPE, GHOSTTY_KEY_ESCAPE },
    { SDL_SCANCODE_BACKSPACE, GHOSTTY_KEY_BACKSPACE },
    { SDL_SCANCODE_TAB, GHOSTTY_KEY_TAB },
    { SDL_SCANCODE_SPACE, GHOSTTY_KEY_SPACE },
    { SDL_SCANCODE_MINUS, GHOSTTY_KEY_MINUS },
    { SDL_SCANCODE_EQUALS, GHOSTTY_KEY_EQUAL },
    { SDL_SCANCODE_LEFTBRACKET, GHOSTTY_KEY_BRACKET_LEFT },
    { SDL_SCANCODE_RIGHTBRACKET, GHOSTTY_KEY_BRACKET_RIGHT },
    { SDL_SCANCODE_BACKSLASH, GHOSTTY_KEY_BACKSLASH },
    { SDL_SCANCODE_NONUSHASH, GHOSTTY_KEY_INTL_BACKSLASH },
    { SDL_SCANCODE_SEMICOLON, GHOSTTY_KEY_SEMICOLON },
    { SDL_SCANCODE_APOSTROPHE, GHOSTTY_KEY_QUOTE },
    { SDL_SCANCODE_GRAVE, GHOSTTY_KEY_BACKQUOTE },
    { SDL_SCANCODE_COMMA, GHOSTTY_KEY_COMMA },
    { SDL_SCANCODE_PERIOD, GHOSTTY_KEY_PERIOD },
    { SDL_SCANCODE_SLASH, GHOSTTY_KEY_SLASH },
    { SDL_SCANCODE_PRINTSCREEN, GHOSTTY_KEY_PRINT_SCREEN },
    { SDL_SCANCODE_SCROLLLOCK, GHOSTTY_KEY_SCROLL_LOCK },
    { SDL_SCANCODE_PAUSE, GHOSTTY_KEY_PAUSE },
    { SDL_SCANCODE_INSERT, GHOSTTY_KEY_INSERT },
    { SDL_SCANCODE_HOME, GHOSTTY_KEY_HOME },
    { SDL_SCANCODE_PAGEUP, GHOSTTY_KEY_PAGE_UP },
    { SDL_SCANCODE_DELETE, GHOSTTY_KEY_DELETE },
    { SDL_SCANCODE_END, GHOSTTY_KEY_END },
    { SDL_SCANCODE_PAGEDOWN, GHOSTTY_KEY_PAGE_DOWN },
    { SDL_SCANCODE_RIGHT, GHOSTTY_KEY_ARROW_RIGHT },
    { SDL_SCANCODE_LEFT, GHOSTTY_KEY_ARROW_LEFT },
    { SDL_SCANCODE_DOWN, GHOSTTY_KEY_ARROW_DOWN },
    { SDL_SCANCODE_UP, GHOSTTY_KEY_ARROW_UP },
    { SDL_SCANCODE_NUMLOCKCLEAR, GHOSTTY_KEY_NUM_LOCK },
    { SDL_SCANCODE_KP_DIVIDE, GHOSTTY_KEY_NUMPAD_DIVIDE },
    { SDL_SCANCODE_KP_MULTIPLY, GHOSTTY_KEY_NUMPAD_MULTIPLY },
    { SDL_SCANCODE_KP_MINUS, GHOSTTY_KEY_NUMPAD_SUBTRACT },
    { SDL_SCANCODE_KP_PLUS, GHOSTTY_KEY_NUMPAD_ADD },
    { SDL_SCANCODE_KP_ENTER, GHOSTTY_KEY_NUMPAD_ENTER },
    { SDL_SCANCODE_KP_1, GHOSTTY_KEY_NUMPAD_1 },
    { SDL_SCANCODE_KP_2, GHOSTTY_KEY_NUMPAD_2 },
    { SDL_SCANCODE_KP_3, GHOSTTY_KEY_NUMPAD_3 },
    { SDL_SCANCODE_KP_4, GHOSTTY_KEY_NUMPAD_4 },
    { SDL_SCANCODE_KP_5, GHOSTTY_KEY_NUMPAD_5 },
    { SDL_SCANCODE_KP_6, GHOSTTY_KEY_NUMPAD_6 },
    { SDL_SCANCODE_KP_7, GHOSTTY_KEY_NUMPAD_7 },
    { SDL_SCANCODE_KP_8, GHOSTTY_KEY_NUMPAD_8 },
    { SDL_SCANCODE_KP_9, GHOSTTY_KEY_NUMPAD_9 },
    { SDL_SCANCODE_KP_0, GHOSTTY_KEY_NUMPAD_0 },
    { SDL_SCANCODE_KP_PERIOD, GHOSTTY_KEY_NUMPAD_DECIMAL },
  };
  for (size_t index = 0; index < sizeof(keys) / sizeof(keys[0]); index++) {
    if (keys[index].scancode == scancode) return keys[index].key;
  }
  return GHOSTTY_KEY_UNIDENTIFIED;
}

static bool table_bool(lua_State *L, int index, const char *name) {
  lua_getfield(L, index, name);
  bool value = lua_toboolean(L, -1) != 0;
  lua_pop(L, 1);
  return value;
}

static int f_terminal_key(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  const char *name = luaL_checkstring(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  if (!terminal_is_live(session)) {
    lua_pushboolean(L, false);
    return 1;
  }

  GhosttyMods mods = 0;
  lua_getfield(L, 3, "raw");
  if (lua_isnumber(L, -1)) {
    SDL_Keymod raw = (SDL_Keymod)lua_tointeger(L, -1);
    if (raw & SDL_KMOD_SHIFT) mods |= GHOSTTY_MODS_SHIFT;
    if (raw & SDL_KMOD_CTRL) mods |= GHOSTTY_MODS_CTRL;
    if (raw & SDL_KMOD_ALT) mods |= GHOSTTY_MODS_ALT;
    if (raw & SDL_KMOD_GUI) mods |= GHOSTTY_MODS_SUPER;
    if (raw & SDL_KMOD_CAPS) mods |= GHOSTTY_MODS_CAPS_LOCK;
    if (raw & SDL_KMOD_NUM) mods |= GHOSTTY_MODS_NUM_LOCK;
    if (raw & SDL_KMOD_RSHIFT) mods |= GHOSTTY_MODS_SHIFT_SIDE;
    if (raw & SDL_KMOD_RCTRL) mods |= GHOSTTY_MODS_CTRL_SIDE;
    if (raw & SDL_KMOD_RALT) mods |= GHOSTTY_MODS_ALT_SIDE;
    if (raw & SDL_KMOD_RGUI) mods |= GHOSTTY_MODS_SUPER_SIDE;
  } else {
    if (table_bool(L, 3, "shift")) mods |= GHOSTTY_MODS_SHIFT;
    if (table_bool(L, 3, "ctrl")) mods |= GHOSTTY_MODS_CTRL;
    if (table_bool(L, 3, "alt")) mods |= GHOSTTY_MODS_ALT;
    if (table_bool(L, 3, "super")) mods |= GHOSTTY_MODS_SUPER;
  }
  lua_pop(L, 1);

  uint32_t codepoint = 0;
  bool printable = false;
  GhosttyKey key = key_from_name(name, &codepoint, &printable);
  const char *event_text = printable ? name : NULL;
  size_t event_text_length = printable ? strlen(name) : 0;
  uint32_t unshifted_codepoint = codepoint;
  GhosttyMods consumed_mods = 0;
  if (lua_istable(L, 5)) {
    lua_getfield(L, 5, "scancode");
    if (lua_isnumber(L, -1)) {
      GhosttyKey physical = key_from_scancode(lua_tointeger(L, -1));
      if (physical != GHOSTTY_KEY_UNIDENTIFIED) key = physical;
    }
    lua_pop(L, 1);
    lua_getfield(L, 5, "text");
    if (lua_isstring(L, -1)) event_text = lua_tolstring(L, -1, &event_text_length);
    lua_pop(L, 1);
    lua_getfield(L, 5, "unshifted_codepoint");
    if (lua_isnumber(L, -1)) unshifted_codepoint = (uint32_t)lua_tointeger(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 5, "consumed_modifiers");
    if (lua_isnumber(L, -1)) {
      SDL_Keymod consumed = (SDL_Keymod)lua_tointeger(L, -1);
      if (consumed & SDL_KMOD_SHIFT) consumed_mods |= GHOSTTY_MODS_SHIFT;
      if (consumed & SDL_KMOD_CTRL) consumed_mods |= GHOSTTY_MODS_CTRL;
      if (consumed & (SDL_KMOD_ALT | SDL_KMOD_MODE)) consumed_mods |= GHOSTTY_MODS_ALT;
      if (consumed & SDL_KMOD_GUI) consumed_mods |= GHOSTTY_MODS_SUPER;
      if (consumed & SDL_KMOD_CAPS) consumed_mods |= GHOSTTY_MODS_CAPS_LOCK;
      if (consumed & SDL_KMOD_NUM) consumed_mods |= GHOSTTY_MODS_NUM_LOCK;
    }
    lua_pop(L, 1);
  }
  GhosttyKeyAction action = GHOSTTY_KEY_ACTION_PRESS;
  const char *action_name = luaL_optstring(L, 4, "press");
  if (strcmp(action_name, "repeat") == 0) action = GHOSTTY_KEY_ACTION_REPEAT;
  else if (strcmp(action_name, "release") == 0) action = GHOSTTY_KEY_ACTION_RELEASE;
  /* The Terminal View pairs a text key with its text input before it calls
   * this function, so event text is the text that the key typed. */
  if (key == GHOSTTY_KEY_UNIDENTIFIED) {
    lua_pushboolean(L, false);
    return 1;
  }

  ghostty_key_encoder_set_from_terminal(session->key_encoder, session->terminal);
  ghostty_key_event_set_action(session->key_event, action);
  ghostty_key_event_set_key(session->key_event, key);
  ghostty_key_event_set_mods(session->key_event, mods);
  ghostty_key_event_set_consumed_mods(session->key_event, consumed_mods);
  ghostty_key_event_set_composing(session->key_event, false);
  ghostty_key_event_set_utf8(session->key_event,
    (GhosttyString){ .ptr = (const uint8_t *)event_text, .len = event_text_length });
  ghostty_key_event_set_unshifted_codepoint(session->key_event, unshifted_codepoint);

  uint8_t encoded[128];
  size_t written = 0;
  GhosttyResult result = ghostty_key_encoder_encode(
    session->key_encoder, session->key_event, encoded, sizeof(encoded), &written
  );
  uint64_t rejected_before = session->rejected_writes;
  bool ok = result == GHOSTTY_SUCCESS && written > 0 &&
    write_typed(session, (const uint8_t *)encoded, written);
  lua_pushboolean(L, ok);
  if (!ok && session->rejected_writes != rejected_before) {
    lua_pushliteral(L, "queue_full");
    return 2;
  }
  return 1;
}

static bool viewport_ref(
  TerminalSession *session, uint16_t x, uint32_t y, GhosttyGridRef *out_ref
);

static int f_terminal_scroll(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttyTerminalScrollViewport viewport = { .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA };
  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *kind = lua_tostring(L, 2);
    if (strcmp(kind, "top") == 0) viewport.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP;
    else if (strcmp(kind, "bottom") == 0) viewport.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
    else if (strcmp(kind, "row") == 0) {
      viewport.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
      viewport.value.row = (size_t)luaL_checkinteger(L, 3);
    } else {
      viewport.value.delta = (intptr_t)luaL_checkinteger(L, 3);
    }
  } else {
    viewport.value.delta = (intptr_t)luaL_checkinteger(L, 2);
  }
  ghostty_terminal_scroll_viewport(session->terminal, viewport);
  update_terminal_render_state(session);
  lua_pushboolean(L, true);
  return 1;
}

static int f_terminal_selection_gesture(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  const char *kind = luaL_checkstring(L, 2);
  uint16_t col = (uint16_t)luaL_checkinteger(L, 3);
  uint32_t row = (uint32_t)luaL_checkinteger(L, 4);
  double pixel_x = luaL_checknumber(L, 5);
  double pixel_y = luaL_checknumber(L, 6);
  (void)luaL_optinteger(L, 7, 1);
  bool rectangle = lua_toboolean(L, 8) != 0;
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttyGridRef ref = {0};
  if (!viewport_ref(session, col, row, &ref)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttySelectionGestureEvent event = session->selection_drag;
  if (strcmp(kind, "press") == 0) event = session->selection_press;
  else if (strcmp(kind, "release") == 0) event = session->selection_release;
  ghostty_selection_gesture_event_set(
    event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref
  );
  if (event != session->selection_release) {
    GhosttySurfacePosition position = { .x = pixel_x, .y = pixel_y };
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position
    );
  }
  if (event == session->selection_press) {
    uint64_t now_ns = GetTickCount64() * 1000000ull;
    uint64_t repeat_ns = 500000000ull;
    double repeat_distance = 5.0;
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_TIME_NS, &now_ns
    );
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_INTERVAL_NS, &repeat_ns
    );
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_DISTANCE, &repeat_distance
    );
  } else if (event == session->selection_drag) {
    GhosttySelectionGestureGeometry geometry = {
      .columns = session->cols,
      .cell_width = session->cell_width,
      .padding_left = 0,
      .screen_height = session->rows * session->cell_height,
    };
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry
    );
    ghostty_selection_gesture_event_set(
      event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, &rectangle
    );
  }
  GhosttySelection selection = {0};
  GhosttyResult result = ghostty_selection_gesture_event(
    session->selection_gesture, session->terminal, event, &selection
  );
  bool ok = result == GHOSTTY_SUCCESS || result == GHOSTTY_NO_VALUE;
  if (event == session->selection_press && result == GHOSTTY_NO_VALUE) {
    ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
  }
  if (result == GHOSTTY_SUCCESS) {
    ok = ghostty_terminal_set(
      session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection
    ) == GHOSTTY_SUCCESS;
  }
  if (ok) update_terminal_render_state(session);
  lua_pushboolean(L, ok);
  GhosttySelectionGestureAutoscroll autoscroll = GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_NONE;
  if (ghostty_selection_gesture_get(
    session->selection_gesture, session->terminal,
    GHOSTTY_SELECTION_GESTURE_DATA_AUTOSCROLL, &autoscroll
  ) == GHOSTTY_SUCCESS) {
    lua_pushstring(L, autoscroll == GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_UP ? "up" :
      autoscroll == GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_DOWN ? "down" : "none");
    return 2;
  }
  return 1;
}

static bool viewport_ref(
  TerminalSession *session, uint16_t x, uint32_t y, GhosttyGridRef *out_ref
) {
  GhosttyPoint point = {
    .tag = GHOSTTY_POINT_TAG_VIEWPORT,
    .value = { .coordinate = { .x = x, .y = y } },
  };
  return ghostty_terminal_grid_ref(session->terminal, point, out_ref) == GHOSTTY_SUCCESS;
}

static int f_terminal_select(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint16_t start_x = (uint16_t)luaL_checkinteger(L, 2);
  uint32_t start_y = (uint32_t)luaL_checkinteger(L, 3);
  uint16_t end_x = (uint16_t)luaL_checkinteger(L, 4);
  uint32_t end_y = (uint32_t)luaL_checkinteger(L, 5);
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttySelection selection = {0};
  selection.rectangle = lua_toboolean(L, 6) != 0;
  bool ok = viewport_ref(session, start_x, start_y, &selection.start) &&
    viewport_ref(session, end_x, end_y, &selection.end) &&
    ghostty_terminal_set(
      session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection
    ) == GHOSTTY_SUCCESS &&
    update_terminal_render_state(session) == GHOSTTY_SUCCESS;
  lua_pushboolean(L, ok);
  return 1;
}

static int f_terminal_clear_selection(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttyResult result = ghostty_terminal_set(
    session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL
  );
  if (result == GHOSTTY_SUCCESS) {
    update_terminal_render_state(session);
  }
  lua_pushboolean(L, result == GHOSTTY_SUCCESS);
  return 1;
}

static int f_terminal_reset_selection_gesture(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  ghostty_selection_gesture_reset(session->selection_gesture, session->terminal);
  lua_pushboolean(L, true);
  return 1;
}

static int f_terminal_selected_text(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!terminal_model_available(session)) {
    lua_pushnil(L);
    return 1;
  }
  GhosttySelection selection = {0};
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_SELECTION,
      &selection) != GHOSTTY_SUCCESS) {
    lua_pushnil(L);
    return 1;
  }
  GhosttyFormatter formatter = NULL;
  bool unwrap = true;
  uint8_t *buffer = NULL;
  size_t length = 0;
  bool ok = ghostty_formatter_terminal_new(&session->allocator, &formatter,
      session->terminal) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS &&
    ghostty_formatter_format_alloc(formatter, &session->allocator, &buffer, &length) == GHOSTTY_SUCCESS;
  ghostty_formatter_free(formatter);
  if (ok) lua_pushlstring(L, buffer ? (const char *)buffer : "", length);
  else lua_pushnil(L);
  ghostty_free(&session->allocator, buffer, length);
  return 1;
}

static int push_capture_error(lua_State *L, const char *message) {
  lua_pushnil(L);
  lua_pushstring(L, message);
  return 2;
}

static size_t utf8_length_for_codepoint(uint32_t codepoint) {
  if (codepoint <= 0x7f) return 1;
  if (codepoint <= 0x7ff) return 2;
  if (codepoint <= 0xffff) return 3;
  return codepoint <= 0x10ffff ? 4 : 0;
}

static size_t terminal_cursor_byte_offset(
  TerminalSession *session, size_t screen_row, uint16_t cursor_x, bool pending_wrap
) {
  size_t offset = 0;
  uint16_t end = cursor_x;
  if (pending_wrap && end < session->cols) end++;
  for (uint16_t col = 0; col < end && col < session->cols; col++) {
    GhosttyGridRef ref = {0};
    GhosttyPoint point = {
      .tag = GHOSTTY_POINT_TAG_SCREEN,
      .value = { .coordinate = { .x = col, .y = (uint32_t)screen_row } },
    };
    if (ghostty_terminal_grid_ref(session->terminal, point, &ref) != GHOSTTY_SUCCESS) {
      continue;
    }
    GhosttyCell cell = 0;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    if (ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS) {
      ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    }
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ||
        wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;
    uint32_t graphemes[16];
    size_t grapheme_count = 0;
    if (ghostty_grid_ref_graphemes(
        &ref, graphemes, 16, &grapheme_count
      ) == GHOSTTY_SUCCESS && grapheme_count > 0) {
      for (size_t index = 0; index < grapheme_count; index++) {
        offset += utf8_length_for_codepoint(graphemes[index]);
      }
    } else {
      offset++;
    }
  }
  return offset;
}

static size_t capture_line_length(
  const uint8_t *text, size_t length, size_t target_line
) {
  size_t start = 0;
  size_t line = 1;
  while (line < target_line && start < length) {
    const uint8_t *newline = memchr(text + start, '\n', length - start);
    if (!newline) {
      start = length;
      break;
    }
    start = (size_t)(newline - text) + 1;
    line++;
  }
  size_t end = start;
  while (end < length && text[end] != '\n') end++;
  if (end > start && text[end - 1] == '\r') end--;
  return end - start;
}

typedef struct {
  size_t start_offset;
  size_t end_offset;
  uint32_t foreground;
  uint32_t background;
  uint32_t underline_color;
  uint8_t alpha;
  int underline;
  bool active;
  bool has_background;
  bool has_underline_color;
  bool bold;
  bool italic;
  bool faint;
  bool strikethrough;
} TerminalCaptureStyleRun;

static GhosttyColorRgb capture_style_color(
  GhosttyStyleColor color, GhosttyColorRgb fallback,
  const GhosttyRenderStateColors *colors
) {
  if (color.tag == GHOSTTY_STYLE_COLOR_RGB) return color.value.rgb;
  if (color.tag == GHOSTTY_STYLE_COLOR_PALETTE) {
    return colors->palette[color.value.palette];
  }
  return fallback;
}

static void read_capture_style(
  TerminalSession *session, const GhosttyGridRef *ref, const GhosttyRenderStateColors *colors,
  TerminalCaptureStyleRun *run
) {
  GhosttyStyle style = {0};
  if (ghostty_grid_ref_style(ref, &style) != GHOSTTY_SUCCESS) {
    ghostty_style_default(&style);
  }
  GhosttyColorRgb foreground = capture_style_color(
    style.fg_color, colors->foreground, colors
  );
  GhosttyColorRgb background = capture_style_color(
    style.bg_color, colors->background, colors
  );
  run->has_background = style.bg_color.tag != GHOSTTY_STYLE_COLOR_NONE;
  if ((style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0) {
    GhosttyColorRgb swap = foreground;
    foreground = background;
    background = swap;
    run->has_background = true;
  }
  run->background = color_value(background);
  GhosttyCell cell = 0;
  uint32_t codepoint = 0;
  if (ghostty_grid_ref_cell(ref, &cell) == GHOSTTY_SUCCESS) {
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint);
  }
  TerminalInk ink = terminal_contrast_ink(
    &session->contrast, color_value(foreground), run->background,
    (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0 ? 0 : (style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0 ? 140 : 255, codepoint
  );
  run->foreground = ink.foreground;
  run->alpha = ink.alpha;
  run->bold = (style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0;
  run->italic = (style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0;
  run->faint = (style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0;
  run->underline = GHOSTTY_STYLE_UNDERLINE(style);
  run->strikethrough = (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0;
  if (style.underline_color.tag != GHOSTTY_STYLE_COLOR_NONE) {
    run->has_underline_color = true;
    uint32_t underline_color = color_value(capture_style_color(
      style.underline_color, foreground, colors
    ));
    run->underline_color = terminal_contrast_ink(
      &session->contrast, underline_color, run->background, 255, codepoint
    ).foreground;
  }
}

static bool same_capture_style(
  const TerminalCaptureStyleRun *left, const TerminalCaptureStyleRun *right
) {
  return left->foreground == right->foreground &&
    left->alpha == right->alpha &&
    left->has_background == right->has_background &&
    (!left->has_background || left->background == right->background) &&
    left->bold == right->bold && left->italic == right->italic &&
    left->faint == right->faint && left->underline == right->underline &&
    left->strikethrough == right->strikethrough &&
    left->has_underline_color == right->has_underline_color &&
    (!left->has_underline_color ||
      left->underline_color == right->underline_color);
}

static void flush_capture_style(
  lua_State *L, int line_styles_index, int *run_count,
  TerminalCaptureStyleRun *run
) {
  if (!run->active || run->end_offset <= run->start_offset) return;
  lua_createtable(L, 0, 11);
  set_integer_field(L, "col1", (lua_Integer)run->start_offset + 1);
  set_integer_field(L, "col2", (lua_Integer)run->end_offset + 1);
  set_integer_field(L, "fg", run->foreground);
  set_integer_field(L, "alpha", run->alpha);
  if (run->has_background) {
    set_integer_field(L, "background", run->background);
  }
  if (run->bold) set_boolean_field(L, "bold", true);
  if (run->italic) set_boolean_field(L, "italic", true);
  if (run->faint) set_boolean_field(L, "faint", true);
  if (run->underline) set_integer_field(L, "underline", run->underline);
  if (run->strikethrough) set_boolean_field(L, "strikethrough", true);
  if (run->has_underline_color) {
    set_integer_field(L, "underline_color", run->underline_color);
  }
  lua_rawseti(L, line_styles_index, ++*run_count);
  run->active = false;
}

/* An OSC 8 link run on one capture line, in byte offsets of the line. */
typedef struct {
  uint8_t *uri;
  size_t uri_length;
  size_t start_offset;
  size_t end_offset;
} TerminalCaptureLinkRun;

static void flush_capture_link(
  lua_State *L, int links_index, size_t row, int *line_links_index,
  int *link_count, TerminalCaptureLinkRun *run
) {
  if (run->uri_length == 0 || run->end_offset <= run->start_offset) {
    run->uri_length = 0;
    return;
  }
  if (*line_links_index == 0) {
    lua_createtable(L, 1, 0);
    lua_pushvalue(L, -1);
    lua_rawseti(L, links_index, (lua_Integer)row + 1);
    *line_links_index = lua_absindex(L, -1);
  }
  lua_createtable(L, 0, 3);
  set_integer_field(L, "col1", (lua_Integer)run->start_offset + 1);
  set_integer_field(L, "col2", (lua_Integer)run->end_offset + 1);
  lua_pushlstring(L, (const char *)run->uri, run->uri_length);
  lua_setfield(L, -2, "uri");
  lua_rawseti(L, *line_links_index, ++*link_count);
  run->uri_length = 0;
}

/* Reads the cell's OSC 8 URI into `buffer`. Returns its length, or 0 for a cell without a link. */
static size_t read_capture_link(const GhosttyGridRef *ref, uint8_t *buffer) {
  size_t length = 0;
  if (ghostty_grid_ref_hyperlink_uri(ref, NULL, 0, &length) != GHOSTTY_OUT_OF_SPACE ||
      length == 0 || length > TERMINAL_HYPERLINK_MAX_BYTES) return 0;
  if (ghostty_grid_ref_hyperlink_uri(ref, buffer, length, &length) != GHOSTTY_SUCCESS) return 0;
  return length;
}

/* Fills the style runs and the OSC 8 links of each capture line. */
static bool push_capture_styles(
  lua_State *L, TerminalSession *session,
  const GhosttyRenderStateColors *colors,
  const uint8_t *text, size_t length, size_t total_rows,
  int styles_index, int links_index
) {
  uint8_t *link_uri = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, TERMINAL_HYPERLINK_MAX_BYTES);
  uint8_t *cell_uri = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, TERMINAL_HYPERLINK_MAX_BYTES);
  if (!link_uri || !cell_uri) {
    if (link_uri) HeapFree(GetProcessHeap(), 0, link_uri);
    if (cell_uri) HeapFree(GetProcessHeap(), 0, cell_uri);
    return false;
  }
  size_t text_offset = 0;

  for (size_t row = 0; row < total_rows; row++) {
    size_t line_start = text_offset;
    const uint8_t *newline = line_start < length
      ? memchr(text + line_start, '\n', length - line_start) : NULL;
    size_t line_end = newline ? (size_t)(newline - text) : length;
    if (line_end > line_start && text[line_end - 1] == '\r') line_end--;
    size_t line_length = line_end - line_start;
    text_offset = newline ? (size_t)(newline - text) + 1 : length;
    if (line_length == 0) continue;

    lua_createtable(L, 4, 0);
    int line_styles_index = lua_absindex(L, -1);
    TerminalCaptureStyleRun active = {0};
    int run_count = 0;
    TerminalCaptureLinkRun link = { .uri = link_uri };
    int line_links_index = 0;
    int link_count = 0;
    size_t byte_offset = 0;

    for (uint16_t col = 0;
         col < session->cols && byte_offset < line_length; col++) {
      GhosttyGridRef ref = {0};
      GhosttyPoint point = {
        .tag = GHOSTTY_POINT_TAG_SCREEN,
        .value = { .coordinate = { .x = col, .y = (uint32_t)row } },
      };
      if (ghostty_terminal_grid_ref(
          session->terminal, point, &ref
        ) != GHOSTTY_SUCCESS) continue;

      GhosttyCell cell = 0;
      GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
      if (ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS) {
        ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
      }
      if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ||
          wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;

      uint32_t graphemes[16];
      size_t grapheme_count = 0;
      size_t cell_length = 0;
      if (ghostty_grid_ref_graphemes(
          &ref, graphemes, 16, &grapheme_count
        ) == GHOSTTY_SUCCESS && grapheme_count > 0) {
        for (size_t index = 0; index < grapheme_count; index++) {
          cell_length += utf8_length_for_codepoint(graphemes[index]);
        }
      } else {
        cell_length = 1;
      }
      if (cell_length > line_length - byte_offset) {
        cell_length = line_length - byte_offset;
      }

      TerminalCaptureStyleRun current = {
        .start_offset = byte_offset,
        .end_offset = byte_offset + cell_length,
        .active = true,
      };
      read_capture_style(session, &ref, colors, &current);
      if (!active.active || !same_capture_style(&active, &current)) {
        flush_capture_style(
          L, line_styles_index, &run_count, &active
        );
        active = current;
      } else {
        active.end_offset = current.end_offset;
      }
      size_t uri_length = read_capture_link(&ref, cell_uri);
      if (uri_length > 0 && link.uri_length == uri_length &&
          link.end_offset == byte_offset &&
          memcmp(link.uri, cell_uri, uri_length) == 0) {
        link.end_offset = byte_offset + cell_length;
      } else {
        flush_capture_link(L, links_index, row, &line_links_index, &link_count, &link);
        if (uri_length > 0) {
          memcpy(link.uri, cell_uri, uri_length);
          link.uri_length = uri_length;
          link.start_offset = byte_offset;
          link.end_offset = byte_offset + cell_length;
        }
      }
      byte_offset += cell_length;
    }
    flush_capture_style(L, line_styles_index, &run_count, &active);
    flush_capture_link(L, links_index, row, &line_links_index, &link_count, &link);
    if (line_links_index != 0) lua_pop(L, 1);
    lua_rawseti(L, styles_index, (lua_Integer)row + 1);
  }
  HeapFree(GetProcessHeap(), 0, link_uri);
  HeapFree(GetProcessHeap(), 0, cell_uri);
  return true;
}

static int f_terminal_text_capture(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (session->closed || !session->terminal) {
    return push_capture_error(L, "Terminal session is closed");
  }

  size_t total_rows = 0;
  size_t scrollback_rows = 0;
  uint16_t cursor_x = 0;
  uint16_t cursor_y = 0;
  bool pending_wrap = false;
  GhosttyTerminalScrollbar scrollbar = {0};
  GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
  if (ghostty_terminal_get(
      session->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total_rows
    ) != GHOSTTY_SUCCESS || total_rows == 0 ||
      ghostty_terminal_get(
        session->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows
      ) != GHOSTTY_SUCCESS ||
      ghostty_terminal_get(
        session->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x
      ) != GHOSTTY_SUCCESS ||
      ghostty_terminal_get(
        session->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y
      ) != GHOSTTY_SUCCESS ||
      ghostty_terminal_get(
        session->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending_wrap
      ) != GHOSTTY_SUCCESS ||
      ghostty_terminal_get(
        session->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar
      ) != GHOSTTY_SUCCESS ||
      ghostty_render_state_get(
        session->render_state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors
      ) != GHOSTTY_SUCCESS) {
    return push_capture_error(L, "Could not read terminal capture state");
  }

  uint8_t *text = NULL;
  size_t length = 0;
  if (!anvil_terminal_model_text(session->terminal, &text, &length)) {
    return push_capture_error(L, "Could not format terminal text");
  }

  size_t cursor_screen_row = scrollback_rows + cursor_y;
  if (cursor_screen_row >= total_rows) cursor_screen_row = total_rows - 1;
  bool cursor_in_viewport = cursor_screen_row >= scrollbar.offset &&
    cursor_screen_row < scrollbar.offset + scrollbar.len;
  size_t capture_cursor_row = cursor_in_viewport
    ? cursor_screen_row : (size_t)scrollbar.offset;
  uint16_t capture_cursor_x = cursor_in_viewport ? cursor_x : 0;
  size_t line_length = capture_line_length(
    text ? text : (const uint8_t *)"", length, capture_cursor_row + 1
  );
  size_t cursor_offset = terminal_cursor_byte_offset(
    session, capture_cursor_row, capture_cursor_x,
    cursor_in_viewport && pending_wrap
  );
  if (cursor_offset > line_length) cursor_offset = line_length;

  lua_createtable(L, 0, 10);
  int capture_index = lua_absindex(L, -1);
  lua_pushlstring(L, text ? (const char *)text : "", length);
  lua_setfield(L, -2, "text");
  set_integer_field(L, "foreground", color_value(colors.foreground));
  set_integer_field(L, "background", color_value(colors.background));
  set_integer_field(L, "cursor_line", (lua_Integer)capture_cursor_row + 1);
  set_integer_field(L, "cursor_col", (lua_Integer)cursor_offset + 1);
  set_integer_field(L, "viewport_line", (lua_Integer)scrollbar.offset + 1);
  set_integer_field(L, "columns", session->cols);
  set_integer_field(L, "rows", session->rows);
  set_integer_field(L, "total_rows", (lua_Integer)total_rows);
  lua_createtable(L, 0, 0);
  int styles_index = lua_absindex(L, -1);
  lua_createtable(L, 0, 0);
  int links_index = lua_absindex(L, -1);
  bool styled = push_capture_styles(
    L, session, &colors, text ? text : (const uint8_t *)"", length,
    total_rows, styles_index, links_index
  );
  free(text);
  if (!styled) return luaL_error(L, "Could not allocate terminal capture links");
  lua_setfield(L, capture_index, "links");
  lua_setfield(L, capture_index, "styles");
  return 1;
}

/* The plain text of the screen and its scrollback, one line for each row, without the styles of a capture. */
static int f_terminal_plain_text(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint8_t *text = NULL;
  size_t length = 0;
  if (session->closed || !session->terminal || !anvil_terminal_model_text(session->terminal, &text, &length)) {
    lua_pushnil(L);
    return 1;
  }
  lua_pushlstring(L, (const char *)text, length);
  free(text);
  return 1;
}

/* Cursors for reading the text of a Terminal in parts. A cursor names a line, not a row number, so it stays on its
 * line when output prunes old rows or a resize wraps the text again. */
static void free_marks(TerminalSession *session) {
  for (size_t i = 0; i < TERMINAL_MARK_LIMIT; i++) {
    if (session->marks[i].ref) ghostty_tracked_grid_ref_free(session->marks[i].ref);
    session->marks[i] = (TerminalMark){0};
  }
}

static bool active_screen(TerminalSession *session, GhosttyTerminalScreen *screen) {
  return ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, screen) == GHOSTTY_SUCCESS;
}

/* True when `row` ends inside a line that continues on the next row. */
static bool row_wraps(TerminalSession *session, size_t row) {
  GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value = { .coordinate = { .x = 0, .y = (uint32_t)row } } };
  GhosttyGridRef ref = {0};
  GhosttyRow value = 0;
  bool wraps = false;
  return ghostty_terminal_grid_ref(session->terminal, point, &ref) == GHOSTTY_SUCCESS &&
    ghostty_grid_ref_row(&ref, &value) == GHOSTTY_SUCCESS &&
    ghostty_row_get(value, GHOSTTY_ROW_DATA_WRAP, &wraps) == GHOSTTY_SUCCESS && wraps;
}

static TerminalMark *find_mark(TerminalSession *session, lua_Integer id) {
  for (size_t i = 0; i < TERMINAL_MARK_LIMIT; i++) {
    if (session->marks[i].ref && (lua_Integer)session->marks[i].id == id) return &session->marks[i];
  }
  return NULL;
}

/* The first row of the marked line, or false when its text is gone or on the other screen. */
static bool mark_row(TerminalSession *session, const TerminalMark *mark, size_t *row) {
  GhosttyTerminalScreen screen;
  GhosttyPointCoordinate point = {0};
  if (!active_screen(session, &screen) || screen != mark->screen ||
      ghostty_tracked_grid_ref_point(mark->ref, GHOSTTY_POINT_TAG_SCREEN, &point) != GHOSTTY_SUCCESS) return false;
  *row = point.y;
  while (*row && row_wraps(session, *row - 1)) (*row)--;
  return true;
}

/* Pushes the ID of a new cursor at `row`, or nil. The oldest cursor makes room. */
static void push_mark(lua_State *L, TerminalSession *session, size_t row, bool delivered, uint64_t hash) {
  static uint32_t next_id;
  /* An ID from an earlier process must not name another line in this one. */
  if (!next_id) next_id = GetTickCount() | 1u;
  GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value = { .coordinate = { .x = 0, .y = (uint32_t)row } } };
  TerminalMark mark = { .id = next_id, .delivered = delivered, .hash = hash };
  if (!active_screen(session, &mark.screen) ||
      ghostty_terminal_grid_ref_track(session->terminal, point, &mark.ref) != GHOSTTY_SUCCESS) {
    lua_pushnil(L);
    return;
  }
  TerminalMark *slot = &session->marks[session->mark_next++ % TERMINAL_MARK_LIMIT];
  if (slot->ref) ghostty_tracked_grid_ref_free(slot->ref);
  *slot = mark;
  next_id++;
  lua_pushinteger(L, mark.id);
}

static lua_Integer integer_option(lua_State *L, const char *name, lua_Integer fallback) {
  lua_getfield(L, 2, name);
  lua_Integer value = luaL_optinteger(L, -1, fallback);
  lua_pop(L, 1);
  return value;
}

/* Reads a part of the screen and its scrollback, with wrapped lines joined.
 * Options: `after` and `before` (cursors), `query`, `context`, `max_bytes` (0 only counts matches), `from_start`.
 * Returns {text, first, last, matches, older, newer, lost}. `first` and `last` are cursors for the next pages.
 * `lost` tells that the text at `after` is gone, so the page starts at the oldest text.
 * A line that was the newest one at the `after` cursor repeats only if it changed. Returns nil and an error for an
 * unknown cursor. */
static int f_terminal_page(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_Integer after = integer_option(L, "after", 0), before = integer_option(L, "before", 0);
  AnvilTerminalPageOptions options = {
    .context = (size_t)integer_option(L, "context", 0),
    .max_bytes = (size_t)integer_option(L, "max_bytes", 0),
    .from_start = table_bool(L, 2, "from_start"),
  };
  lua_getfield(L, 2, "query"); /* Stays on the stack while the page uses it. */
  options.query = luaL_optlstring(L, -1, NULL, &options.query_length);
  if (!terminal_model_available(session)) return push_capture_error(L, "Terminal session is closed");

  size_t total_rows = 0, base = 0, end_row = 0;
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total_rows) != GHOSTTY_SUCCESS ||
      !total_rows) return push_capture_error(L, "Could not read the terminal text");
  TerminalMark *start = after ? find_mark(session, after) : NULL;
  TerminalMark *end = before ? find_mark(session, before) : NULL;
  if ((after && !start) || (before && !end)) {
    return push_capture_error(L, "This cursor has expired. Read again without it.");
  }
  bool lost = start && !mark_row(session, start, &base);
  if (lost) { start = NULL; base = 0; }
  if (end && !mark_row(session, end, &end_row)) {
    return push_capture_error(L, "The text before this cursor is gone. Read again without it.");
  }

  uint8_t *text = NULL;
  size_t length = 0;
  AnvilTextLines lines = {0};
  AnvilTerminalPage page = {0};
  size_t *rows = malloc((total_rows - base) * sizeof(*rows));
  bool ok = rows && anvil_terminal_model_lines(session->terminal, base, &text, &length) &&
    anvil_text_lines_init(&lines, (const char *)text, length);
  if (ok) {
    /* Each line starts after a row that does not wrap. */
    size_t count = 0;
    for (size_t row = base; row < total_rows && count < lines.count; row++) {
      if (row == base || !row_wraps(session, row - 1)) rows[count++] = row;
    }
    if (lines.count > count) lines.count = count;
    options.first = start && start->delivered && start->hash == anvil_text_line_hash(&lines, 0) ? 1 : 0;
    options.last = lines.count;
    if (end) {
      size_t line = 0;
      while (line < lines.count && rows[line] < end_row) line++;
      options.last = line + (end->delivered && line < lines.count);
      if (end_row < base) options.last = 0;
    }
    ok = anvil_terminal_page(&lines, &options, &page);
  }
  if (!ok) {
    free(rows); free(text); anvil_text_lines_free(&lines);
    return push_capture_error(L, "Could not read the terminal text");
  }

  lua_createtable(L, 0, 7);
  set_integer_field(L, "matches", (lua_Integer)page.matches);
  if (options.max_bytes) {
    lua_pushlstring(L, page.text ? page.text : "", page.length);
    lua_setfield(L, -2, "text");
    size_t newest = lines.count - 1;
    size_t first = page.first < newest ? page.first : newest;
    push_mark(L, session, rows[first], page.first > newest, anvil_text_line_hash(&lines, first));
    lua_setfield(L, -2, "first");
    size_t last = page.last < newest ? page.last : newest;
    push_mark(L, session, rows[last], page.last > newest, anvil_text_line_hash(&lines, last));
    lua_setfield(L, -2, "last");
    /* A filter that scanned to an end found everything there. */
    bool filtered = options.query_length > 0;
    set_boolean_field(L, "older", options.from_start || !page.stopped
      ? !filtered && (base > 0 || page.first > 0) : true);
    set_boolean_field(L, "newer", (options.from_start && page.stopped) || options.last < lines.count);
  }
  if (lost) set_boolean_field(L, "lost", true);
  free(page.text); free(rows); free(text); anvil_text_lines_free(&lines);
  return 1;
}

/* What the shell reported about its commands with OSC 133, in order with its output:
 * {started, finished, running, exit_code, prompt}. The counters count reports since this Client attached. `prompt` is "empty"
 * when the cursor is at a prompt without typed text, "typed" when text waits there, else nil. */
static int f_terminal_command(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  lua_createtable(L, 0, 4);
  set_integer_field(L, "started", (lua_Integer)session->commands_started);
  set_integer_field(L, "finished", (lua_Integer)session->commands_finished);
  set_boolean_field(L, "running", session->command_running);
  if (session->command_exit_known) set_integer_field(L, "exit_code", session->command_exit);
  uint16_t cursor_x = 0, cursor_y = 0;
  if (session->command_running || !terminal_model_available(session) ||
      ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x) != GHOSTTY_SUCCESS ||
      ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y) != GHOSTTY_SUCCESS) return 1;
  bool prompt = false, typed = false;
  /* A shell can draw a suggestion after the cursor. It is not typed text. */
  for (uint16_t col = 0; col < cursor_x; col++) {
    GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_ACTIVE, .value = { .coordinate = { .x = col, .y = cursor_y } } };
    GhosttyGridRef ref = {0};
    GhosttyCell cell = 0;
    GhosttyCellSemanticContent content = GHOSTTY_CELL_SEMANTIC_OUTPUT;
    if (ghostty_terminal_grid_ref(session->terminal, point, &ref) != GHOSTTY_SUCCESS ||
        ghostty_grid_ref_cell(&ref, &cell) != GHOSTTY_SUCCESS ||
        ghostty_cell_get(cell, GHOSTTY_CELL_DATA_SEMANTIC_CONTENT, &content) != GHOSTTY_SUCCESS) continue;
    if (content == GHOSTTY_CELL_SEMANTIC_PROMPT) prompt = true;
    if (content == GHOSTTY_CELL_SEMANTIC_INPUT) typed = true;
  }
  if (prompt || typed) {
    lua_pushstring(L, typed ? "typed" : "empty");
    lua_setfield(L, -2, "prompt");
  }
  return 1;
}

static size_t append_utf8(uint8_t *buffer, size_t capacity, size_t length, uint32_t codepoint) {
  if (codepoint <= 0x7f && length + 1 <= capacity) buffer[length++] = (uint8_t)codepoint;
  else if (codepoint <= 0x7ff && length + 2 <= capacity) {
    buffer[length++] = (uint8_t)(0xc0 | (codepoint >> 6));
    buffer[length++] = (uint8_t)(0x80 | (codepoint & 0x3f));
  } else if (codepoint <= 0xffff && length + 3 <= capacity) {
    buffer[length++] = (uint8_t)(0xe0 | (codepoint >> 12));
    buffer[length++] = (uint8_t)(0x80 | ((codepoint >> 6) & 0x3f));
    buffer[length++] = (uint8_t)(0x80 | (codepoint & 0x3f));
  } else if (codepoint <= 0x10ffff && length + 4 <= capacity) {
    buffer[length++] = (uint8_t)(0xf0 | (codepoint >> 18));
    buffer[length++] = (uint8_t)(0x80 | ((codepoint >> 12) & 0x3f));
    buffer[length++] = (uint8_t)(0x80 | ((codepoint >> 6) & 0x3f));
    buffer[length++] = (uint8_t)(0x80 | (codepoint & 0x3f));
  }
  return length;
}

static int f_terminal_row_text(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint32_t row = (uint32_t)luaL_checkinteger(L, 2);
  if (!terminal_model_available(session) || row >= session->rows) {
    lua_pushnil(L);
    return 1;
  }
  size_t capacity = (size_t)session->cols * 64u;
  if (capacity > 65536u) capacity = 65536u;
  uint8_t *text = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, capacity ? capacity : 1);
  uint16_t *columns = (uint16_t *)HeapAlloc(
    GetProcessHeap(), 0, (capacity ? capacity : 1) * sizeof(*columns)
  );
  if (!text || !columns) {
    if (text) HeapFree(GetProcessHeap(), 0, text);
    if (columns) HeapFree(GetProcessHeap(), 0, columns);
    return luaL_error(L, "Could not allocate a terminal row query");
  }
  size_t length = 0;
  for (uint16_t col = 0; col < session->cols && length < capacity; col++) {
    GhosttyGridRef ref = {0};
    if (!viewport_ref(session, col, row, &ref)) continue;
    GhosttyCell cell = 0;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    if (ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS) {
      ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    }
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ||
        wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;
    size_t start = length;
    uint32_t graphemes[16];
    size_t count = 0;
    if (ghostty_grid_ref_graphemes(
        &ref, graphemes, 16, &count
      ) == GHOSTTY_SUCCESS && count > 0) {
      for (size_t index = 0; index < count; index++) {
        length = append_utf8(text, capacity, length, graphemes[index]);
      }
    } else if (length < capacity) {
      text[length++] = ' ';
    }
    for (size_t index = start; index < length; index++) columns[index] = col;
  }
  while (length > 0 && text[length - 1] == ' ') length--;
  lua_createtable(L, 0, 3);
  lua_pushlstring(L, (const char *)text, length);
  lua_setfield(L, -2, "text");
  lua_createtable(L, (int)length, 0);
  for (size_t index = 0; index < length; index++) {
    lua_pushinteger(L, columns[index]);
    lua_rawseti(L, -2, (lua_Integer)index + 1);
  }
  lua_setfield(L, -2, "columns");
  set_integer_field(L, "generation", (lua_Integer)session->render_generation);
  HeapFree(GetProcessHeap(), 0, text);
  HeapFree(GetProcessHeap(), 0, columns);
  return 1;
}

static void free_find_anchor(GhosttyTrackedGridRef *anchor) {
  ghostty_tracked_grid_ref_free(*anchor);
  *anchor = NULL;
}

static void reset_find(TerminalSession *session) {
  session->find_scanning = false;
  session->find_has_result = false;
  session->find_count = 0;
  free_find_anchor(&session->find_scan_anchor);
  free_find_anchor(&session->find_result_anchor);
}

/* Rows that left the top of the screen since the anchor was at `row`. Output prunes old rows, so a row of that
 * frame is now `shift` rows higher. False when the anchor row itself is gone. */
static bool find_anchor_shift(GhosttyTrackedGridRef anchor, uint32_t row, int64_t *shift) {
  GhosttyPointCoordinate point = { 0 };
  if (!anchor || ghostty_tracked_grid_ref_point(anchor, GHOSTTY_POINT_TAG_SCREEN, &point) != GHOSTTY_SUCCESS) {
    return false;
  }
  *shift = (int64_t)row - (int64_t)point.y;
  return true;
}

static void start_find_scan(TerminalSession *session) {
  free_find_anchor(&session->find_scan_anchor);
  session->find_generation = session->render_generation;
  size_t total_rows = 0;
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total_rows) != GHOSTTY_SUCCESS ||
      total_rows == 0 || total_rows > UINT32_MAX) {
    return;
  }
  GhosttyPoint last = {
    .tag = GHOSTTY_POINT_TAG_SCREEN,
    .value = { .coordinate = { .x = 0, .y = (uint32_t)(total_rows - 1) } },
  };
  if (ghostty_terminal_grid_ref_track(session->terminal, last, &session->find_scan_anchor) != GHOSTTY_SUCCESS) {
    session->find_scan_anchor = NULL;
    return;
  }
  session->find_scan_anchor_row = (uint32_t)(total_rows - 1);
  session->find_next_row = 0;
  session->find_end_row = total_rows;
  session->find_count = 0;
  session->find_limited = false;
  session->find_scanning = true;
}

static bool add_find_match(TerminalSession *session, uint32_t row, uint16_t col1, uint16_t col2) {
  if (session->find_count == session->find_capacity) {
    size_t capacity = session->find_capacity ? session->find_capacity * 2 : 64;
    if (capacity > TERMINAL_FIND_MATCH_LIMIT) capacity = TERMINAL_FIND_MATCH_LIMIT;
    TerminalFindMatch *matches = session->find_matches
      ? (TerminalFindMatch *)HeapReAlloc(GetProcessHeap(), 0, session->find_matches, capacity * sizeof(*matches))
      : (TerminalFindMatch *)HeapAlloc(GetProcessHeap(), 0, capacity * sizeof(*matches));
    if (!matches) return false;
    session->find_matches = matches;
    session->find_capacity = capacity;
  }
  session->find_matches[session->find_count++] = (TerminalFindMatch){ row, col1, col2 };
  return true;
}

static uint8_t fold_ascii(uint8_t byte, bool case_sensitive) {
  return !case_sensitive && byte >= 'A' && byte <= 'Z' ? (uint8_t)(byte + 32) : byte;
}

/* Adds each match in one screen row. `frame_row` is the same row in the frame where the scan started.
 * False when the scan must stop. */
static bool find_in_row(
  TerminalSession *session, uint32_t screen_row, uint32_t frame_row,
  uint8_t *text, uint16_t *starts, uint16_t *ends, size_t capacity
) {
  size_t length = 0;
  for (uint16_t col = 0; col < session->cols; col++) {
    GhosttyGridRef ref = {0};
    GhosttyPoint point = {
      .tag = GHOSTTY_POINT_TAG_SCREEN,
      .value = { .coordinate = { .x = col, .y = screen_row } },
    };
    if (ghostty_terminal_grid_ref(session->terminal, point, &ref) != GHOSTTY_SUCCESS) continue;
    GhosttyCell cell = 0;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    if (ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS) {
      ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    }
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;
    uint32_t grapheme[16];
    size_t grapheme_length = 0;
    size_t cell_start = length;
    GhosttyResult result = ghostty_grid_ref_graphemes(&ref, grapheme, 16, &grapheme_length);
    if (result == GHOSTTY_SUCCESS && grapheme_length > 0) {
      for (size_t index = 0; index < grapheme_length; index++) {
        length = append_utf8(text, capacity, length, grapheme[index]);
      }
    } else if (result == GHOSTTY_SUCCESS && length < capacity) {
      text[length++] = ' ';
    }
    uint16_t end = (uint16_t)(col + (wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1));
    for (size_t index = cell_start; index < length; index++) {
      text[index] = fold_ascii(text[index], session->find_case_sensitive);
      starts[index] = col;
      ends[index] = end;
    }
  }
  const char *query = session->find_query;
  size_t query_length = session->find_query_length;
  for (size_t index = 0; index + query_length <= length;) {
    if (memcmp(text + index, query, query_length) != 0) { index++; continue; }
    if (session->find_count >= TERMINAL_FIND_MATCH_LIMIT) {
      session->find_limited = true;
      return false;
    }
    if (!add_find_match(session, frame_row, starts[index], ends[index + query_length - 1])) return false;
    index += query_length;
  }
  return true;
}

static void push_find_matches(lua_State *L, TerminalSession *session) {
  lua_createtable(L, (int)session->find_count, 1);
  for (size_t index = 0; index < session->find_count; index++) {
    TerminalFindMatch *match = &session->find_matches[index];
    lua_createtable(L, 0, 3);
    set_integer_field(L, "row", match->row);
    set_integer_field(L, "col1", match->col1);
    set_integer_field(L, "col2", match->col2);
    lua_rawseti(L, -2, (lua_Integer)index + 1);
  }
  lua_pushboolean(L, session->find_limited);
  lua_setfield(L, -2, "limited");
}

/* Finds each match of `query` in the screen and its scrollback, for a few milliseconds in each call.
 * Call it each frame while the find card is open. A content change starts a new scan.
 * 1. The complete match list when a scan ends, else nil. Rows are screen rows when that scan started.
 *    Columns are cells; col2 is the cell after the match.
 * 2. True while the matches are not current.
 * 3. The rows that output pruned since that scan started, or nil when those rows are gone. */
static int f_terminal_find(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  size_t query_length = 0;
  const char *query = luaL_checklstring(L, 2, &query_length);
  bool case_sensitive = lua_toboolean(L, 3) != 0;
  if (!terminal_model_available(session) || query_length == 0) {
    reset_find(session);
    lua_pushnil(L);
    lua_pushboolean(L, false);
    lua_pushnil(L);
    return 3;
  }
  char *folded = (char *)HeapAlloc(GetProcessHeap(), 0, query_length);
  if (!folded) return luaL_error(L, "Could not allocate the terminal find query");
  for (size_t index = 0; index < query_length; index++) {
    folded[index] = (char)fold_ascii((uint8_t)query[index], case_sensitive);
  }
  if (!session->find_query || session->find_query_length != query_length ||
      session->find_case_sensitive != case_sensitive ||
      memcmp(session->find_query, folded, query_length) != 0) {
    if (session->find_query) HeapFree(GetProcessHeap(), 0, session->find_query);
    session->find_query = folded;
    session->find_query_length = query_length;
    session->find_case_sensitive = case_sensitive;
    reset_find(session);
  } else {
    HeapFree(GetProcessHeap(), 0, folded);
  }
  if (!session->find_scanning &&
      (!session->find_has_result || session->find_generation != session->render_generation)) {
    start_find_scan(session);
  }
  bool delivered = false;
  if (session->find_scanning) {
    size_t capacity = (size_t)session->cols * 64;
    uint8_t *text = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, capacity);
    uint16_t *starts = (uint16_t *)HeapAlloc(GetProcessHeap(), 0, capacity * sizeof(*starts));
    uint16_t *ends = (uint16_t *)HeapAlloc(GetProcessHeap(), 0, capacity * sizeof(*ends));
    if (!text || !starts || !ends) {
      if (text) HeapFree(GetProcessHeap(), 0, text);
      if (starts) HeapFree(GetProcessHeap(), 0, starts);
      if (ends) HeapFree(GetProcessHeap(), 0, ends);
      return luaL_error(L, "Could not allocate a terminal find row");
    }
    LARGE_INTEGER frequency, started, now;
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&started);
    int64_t budget = frequency.QuadPart * TERMINAL_FIND_SLICE_MS / 1000;
    int64_t shift = 0;
    bool anchored = find_anchor_shift(session->find_scan_anchor, session->find_scan_anchor_row, &shift);
    bool complete = false;
    while (anchored) {
      size_t frame_row = session->find_next_row;
      if (frame_row >= session->find_end_row) { complete = true; break; }
      session->find_next_row++;
      int64_t screen_row = (int64_t)frame_row - shift;
      if (screen_row >= 0 &&
          !find_in_row(session, (uint32_t)screen_row, (uint32_t)frame_row, text, starts, ends, capacity)) {
        complete = true;
        break;
      }
      if ((session->find_next_row & 15) == 0) {
        QueryPerformanceCounter(&now);
        if (now.QuadPart - started.QuadPart >= budget) break;
      }
    }
    HeapFree(GetProcessHeap(), 0, text);
    HeapFree(GetProcessHeap(), 0, starts);
    HeapFree(GetProcessHeap(), 0, ends);
    if (!anchored) {
      /* Output pruned every row of this scan. The next call starts again. */
      session->find_scanning = false;
      free_find_anchor(&session->find_scan_anchor);
      session->find_generation = session->render_generation - 1;
    } else if (complete) {
      session->find_scanning = false;
      free_find_anchor(&session->find_result_anchor);
      session->find_result_anchor = session->find_scan_anchor;
      session->find_result_anchor_row = session->find_scan_anchor_row;
      session->find_scan_anchor = NULL;
      session->find_has_result = true;
      delivered = true;
    }
  }
  if (delivered) push_find_matches(L, session);
  else lua_pushnil(L);
  lua_pushboolean(L, session->find_scanning || session->find_generation != session->render_generation);
  int64_t shift = 0;
  if (session->find_has_result &&
      find_anchor_shift(session->find_result_anchor, session->find_result_anchor_row, &shift)) {
    lua_pushinteger(L, (lua_Integer)shift);
  } else {
    lua_pushnil(L);
  }
  return 3;
}

static GhosttyMouseButton mouse_button_from_name(const char *name) {
  if (strcmp(name, "left") == 0) return GHOSTTY_MOUSE_BUTTON_LEFT;
  if (strcmp(name, "right") == 0) return GHOSTTY_MOUSE_BUTTON_RIGHT;
  if (strcmp(name, "middle") == 0) return GHOSTTY_MOUSE_BUTTON_MIDDLE;
  if (strcmp(name, "four") == 0) return GHOSTTY_MOUSE_BUTTON_FOUR;
  if (strcmp(name, "five") == 0) return GHOSTTY_MOUSE_BUTTON_FIVE;
  return GHOSTTY_MOUSE_BUTTON_UNKNOWN;
}

static bool terminal_mode(TerminalSession *session, GhosttyMode id) {
  GhosttyTerminalModeConfig mode = { .mode = id };
  return ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode)
    == GHOSTTY_SUCCESS && mode.value;
}

/* SGR cell reports have no leave event. A move to the cell past the last column and row tells a program
   that the pointer is over none of its screen. Ghostty's encoder drops or clamps such a move. */
static size_t encode_mouse_leave(TerminalSession *session, char *encoded, size_t capacity) {
  if (!terminal_mode(session, GHOSTTY_MODE_MOUSE_EVENT_ANY)
      || !terminal_mode(session, GHOSTTY_MODE_MOUSE_FORMAT_SGR)
      || terminal_mode(session, GHOSTTY_MODE_MOUSE_FORMAT_SGR_PIXELS)) return 0;
  return (size_t)snprintf(encoded, capacity, "\x1b[<35;%u;%uM",
    (unsigned)session->cols + 1, (unsigned)session->rows + 1);
}

/* The "leave" action ignores the button, the position and the modifiers. */
static int f_terminal_mouse(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  const char *action_name = luaL_checkstring(L, 2);
  const char *button_name = luaL_optstring(L, 3, "");
  float x = (float)luaL_checknumber(L, 4);
  float y = (float)luaL_checknumber(L, 5);
  luaL_checktype(L, 6, LUA_TTABLE);
  if (!terminal_is_live(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  if (strcmp(action_name, "leave") == 0) {
    char leave[32];
    size_t length = encode_mouse_leave(session, leave, sizeof(leave));
    lua_pushboolean(L, length == 0 || session->viewer
      || write_all(session, (const uint8_t *)leave, length));
    lua_pushboolean(L, length > 0);
    return 2;
  }

  GhosttyMouseAction action = GHOSTTY_MOUSE_ACTION_MOTION;
  if (strcmp(action_name, "press") == 0) action = GHOSTTY_MOUSE_ACTION_PRESS;
  else if (strcmp(action_name, "release") == 0) action = GHOSTTY_MOUSE_ACTION_RELEASE;
  GhosttyMouseButton button = mouse_button_from_name(button_name);

  GhosttyMods mods = 0;
  if (table_bool(L, 6, "shift")) mods |= GHOSTTY_MODS_SHIFT;
  if (table_bool(L, 6, "ctrl")) mods |= GHOSTTY_MODS_CTRL;
  if (table_bool(L, 6, "alt")) mods |= GHOSTTY_MODS_ALT;
  if (table_bool(L, 6, "super")) mods |= GHOSTTY_MODS_SUPER;

  GhosttyMouseEncoderSize size = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
  size.screen_width = session->cols * session->cell_width;
  size.screen_height = session->rows * session->cell_height;
  size.cell_width = session->cell_width;
  size.cell_height = session->cell_height;
  ghostty_mouse_encoder_set_from_terminal(session->mouse_encoder, session->terminal);
  bool wheel = button == GHOSTTY_MOUSE_BUTTON_FOUR || button == GHOSTTY_MOUSE_BUTTON_FIVE;
  if (!wheel && action == GHOSTTY_MOUSE_ACTION_PRESS) session->mouse_button_pressed = true;
  if (!wheel && action == GHOSTTY_MOUSE_ACTION_RELEASE) session->mouse_button_pressed = false;
  ghostty_mouse_encoder_set(
    session->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size
  );
  ghostty_mouse_encoder_set(
    session->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED,
    &session->mouse_button_pressed
  );
  ghostty_mouse_event_set_action(session->mouse_event, action);
  if (button == GHOSTTY_MOUSE_BUTTON_UNKNOWN) ghostty_mouse_event_clear_button(session->mouse_event);
  else ghostty_mouse_event_set_button(session->mouse_event, button);
  ghostty_mouse_event_set_mods(session->mouse_event, mods);
  ghostty_mouse_event_set_position(
    session->mouse_event, (GhosttyMousePosition){ .x = x, .y = y }
  );

  uint8_t encoded[128];
  size_t written = 0;
  GhosttyResult result = ghostty_mouse_encoder_encode(
    session->mouse_encoder, session->mouse_event, encoded, sizeof(encoded), &written
  );
  /* Mouse reports of a Viewer do not take control. */
  bool ok = result == GHOSTTY_SUCCESS && (written == 0 || session->viewer || write_all(
    session, (const uint8_t *)encoded, written
  ));
  lua_pushboolean(L, ok);
  lua_pushboolean(L, written > 0);
  return 2;
}

static int f_terminal_hyperlink(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint16_t col = (uint16_t)luaL_checkinteger(L, 2);
  uint32_t row = (uint32_t)luaL_checkinteger(L, 3);
  if (!terminal_model_available(session)) {
    lua_pushnil(L);
    return 1;
  }
  GhosttyGridRef ref = {0};
  if (!viewport_ref(session, col, row, &ref)) {
    lua_pushnil(L);
    return 1;
  }
  size_t length = 0;
  GhosttyResult result = ghostty_grid_ref_hyperlink_uri(&ref, NULL, 0, &length);
  if (result != GHOSTTY_OUT_OF_SPACE || length == 0 ||
      length > TERMINAL_HYPERLINK_MAX_BYTES) {
    lua_pushnil(L);
    return 1;
  }
  uint8_t *buffer = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, length);
  if (!buffer) return luaL_error(L, "Could not allocate terminal hyperlink");
  result = ghostty_grid_ref_hyperlink_uri(&ref, buffer, length, &length);
  if (result == GHOSTTY_SUCCESS) lua_pushlstring(L, (const char *)buffer, length);
  else lua_pushnil(L);
  HeapFree(GetProcessHeap(), 0, buffer);
  return 1;
}

static int f_terminal_focus(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  bool focused = lua_toboolean(L, 2) != 0;
  session->focus_can_take = focused && lua_toboolean(L, 3);
  if (session->focus_can_take) request_control(session);
  if (!terminal_model_available(session)) {
    lua_pushboolean(L, false);
    return 1;
  }
  GhosttyTerminalModeConfig mode = {
    .mode = GHOSTTY_MODE_FOCUS_EVENT,
    .value = false,
  };
  GhosttyResult result = ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode
  );
  bool ok = result == GHOSTTY_SUCCESS;
  if (ok && mode.value && (!session->viewer || (session->focus_can_take && session->take_pending))) {
    static const uint8_t focus_in[] = "\x1b[I";
    static const uint8_t focus_out[] = "\x1b[O";
    ok = focused
      ? write_all(session, focus_in, sizeof(focus_in) - 1)
      : write_all(session, focus_out, sizeof(focus_out) - 1);
  }
  lua_pushboolean(L, ok);
  return 1;
}

static uint32_t color_value(GhosttyColorRgb color) {
  return ((uint32_t)color.r << 16) | ((uint32_t)color.g << 8) | color.b;
}

static void set_integer_field(lua_State *L, const char *name, lua_Integer value) {
  lua_pushinteger(L, value);
  lua_setfield(L, -2, name);
}

static void set_boolean_field(lua_State *L, const char *name, bool value) {
  lua_pushboolean(L, value);
  lua_setfield(L, -2, name);
}

static void push_cursor(lua_State *L, TerminalSession *session, GhosttyRenderStateColors *colors) {
  bool visible = false;
  bool in_viewport = false;
  bool blinking = false;
  uint16_t x = 0;
  uint16_t y = 0;
  GhosttyCursorStyle style = GHOSTTY_CURSOR_STYLE_BLOCK;
  ghostty_render_state_get(session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &visible);
  ghostty_render_state_get(
    session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &in_viewport
  );
  if (in_viewport) {
    ghostty_render_state_get(session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &x);
    ghostty_render_state_get(session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &y);
  }
  ghostty_render_state_get(
    session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE, &style
  );
  ghostty_render_state_get(
    session->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR_BLINKING, &blinking
  );

  lua_createtable(L, 0, 5);
  set_boolean_field(L, "visible", visible && in_viewport);
  set_boolean_field(L, "blinking", blinking);
  set_integer_field(L, "x", x);
  set_integer_field(L, "y", y);
  set_integer_field(L, "color", color_value(colors->cursor_has_value ? colors->cursor : colors->foreground));
  const char *style_name = "block";
  if (style == GHOSTTY_CURSOR_STYLE_BAR) style_name = "bar";
  else if (style == GHOSTTY_CURSOR_STYLE_UNDERLINE) style_name = "underline";
  else if (style == GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW) style_name = "hollow";
  lua_pushstring(L, style_name);
  lua_setfield(L, -2, "style");
}

typedef struct {
  uint8_t utf8[128];
  size_t text_length;
  uint32_t foreground;
  uint32_t background;
  uint32_t block;
  int underline;
  uint8_t alpha;
  uint8_t columns;
  bool has_text;
  bool has_background;
  bool selected;
  bool bold;
  bool italic;
  bool faint;
  bool blink;
  bool overline;
  bool invisible;
  bool strikethrough;
  bool underline_color_has_value;
  uint32_t underline_color;
} TerminalRenderCell;

typedef struct {
  uint8_t *text;
  size_t text_length;
  /* Each cell's grapheme byte length and column count, for cell text. */
  uint8_t *cells;
  size_t cell_count;
  int start_col;
  int end_col;
  uint32_t foreground;
  uint32_t block;
  uint8_t alpha;
  int underline;
  bool active;
  bool bold;
  bool italic;
  bool faint;
  bool blink;
  bool overline;
  bool strikethrough;
  bool underline_color_has_value;
  uint32_t underline_color;
} TerminalTextRun;

typedef struct {
  int start_col;
  uint32_t color;
  bool active;
  bool selected;
} TerminalBackgroundSpan;

static void read_render_cell(
  TerminalSession *session, GhosttyRenderStateColors *colors, TerminalRenderCell *cell
) {
  memset(cell, 0, sizeof(*cell));
  uint8_t utf8[128];
  GhosttyBuffer grapheme = { .ptr = utf8, .cap = sizeof(utf8), .len = 0 };
  GhosttyColorRgb foreground = colors->foreground;
  GhosttyColorRgb background = colors->background;
  GhosttyStyle style = {0};
  GhosttyCell raw_cell = 0;
  uint32_t codepoint = 0;
  GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;

  GhosttyResult text_result = ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &grapheme
  );
  GhosttyResult fg_result = ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground
  );
  GhosttyResult bg_result = ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &background
  );
  ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style
  );
  if (ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw_cell
  ) == GHOSTTY_SUCCESS && raw_cell) {
    ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint);
  }

  cell->has_text = text_result == GHOSTTY_SUCCESS && grapheme.len > 0;
  cell->has_background = bg_result == GHOSTTY_SUCCESS;
  if (fg_result != GHOSTTY_SUCCESS) foreground = colors->foreground;
  if (bg_result != GHOSTTY_SUCCESS) background = colors->background;
  if ((style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0) {
    GhosttyColorRgb swap = foreground;
    foreground = background;
    background = swap;
    cell->has_background = true;
  }
  if (cell->has_text) {
    memcpy(cell->utf8, utf8, grapheme.len);
    cell->text_length = grapheme.len;
  }
  cell->foreground = color_value(foreground);
  cell->background = color_value(background);
  cell->bold = (style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0;
  cell->italic = (style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0;
  cell->faint = (style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0;
  cell->blink = (style.flags & GHOSTTY_STYLE_FLAG_BLINK) != 0;
  cell->overline = (style.flags & GHOSTTY_STYLE_FLAG_OVERLINE) != 0;
  cell->invisible = (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0;
  cell->strikethrough = (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0;
  cell->underline = GHOSTTY_STYLE_UNDERLINE(style);
  if (style.underline_color.tag == GHOSTTY_STYLE_COLOR_RGB) {
    cell->underline_color_has_value = true;
    cell->underline_color = color_value(style.underline_color.value.rgb);
  } else if (style.underline_color.tag == GHOSTTY_STYLE_COLOR_PALETTE) {
    cell->underline_color_has_value = true;
    cell->underline_color = color_value(colors->palette[style.underline_color.value.palette]);
  }
  cell->columns = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1;
  /* Only standalone Block Elements use cell geometry. Keep combined
     graphemes on the font path so their marks remain visible. */
  if (codepoint >= 0x2580 && codepoint <= 0x259f && grapheme.len == 3
      && cell->columns == 1) {
    cell->block = codepoint;
  }
  if (ghostty_render_state_row_cells_get(
    session->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &cell->selected
  ) != GHOSTTY_SUCCESS) cell->selected = false;
  if (cell->selected) {
    cell->background = terminal_color_blend(
      session->selection_background, cell->background, session->selection_alpha
    );
  }
  TerminalInk ink = terminal_contrast_ink(
    &session->contrast, cell->foreground, cell->background,
    (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0 ? 0 : (style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0 ? 140 : 255, codepoint
  );
  cell->foreground = ink.foreground;
  cell->alpha = ink.alpha;
  if (cell->underline_color_has_value) {
    cell->underline_color = terminal_contrast_ink(
      &session->contrast, cell->underline_color, cell->background, 255, codepoint
    ).foreground;
  }
}

static bool same_text_run(const TerminalTextRun *run, const TerminalRenderCell *cell) {
  return run->block == cell->block &&
    run->foreground == cell->foreground && run->bold == cell->bold &&
    run->alpha == cell->alpha &&
    run->italic == cell->italic && run->underline == cell->underline &&
    run->strikethrough == cell->strikethrough && run->faint == cell->faint &&
    run->blink == cell->blink && run->overline == cell->overline &&
    run->underline_color_has_value == cell->underline_color_has_value &&
    (!run->underline_color_has_value || run->underline_color == cell->underline_color);
}

static void flush_text_run(
  lua_State *L, int runs_index, int *run_count, TerminalTextRun *run
) {
  if (!run->active) return;
  lua_createtable(L, 0, 8);
  lua_pushlstring(L, (const char *)run->text, run->text_length);
  lua_setfield(L, -2, "text");
  lua_pushlstring(
    L, (const char *)run->cells, run->cell_count * REN_TEXT_CELL_BYTES
  );
  lua_setfield(L, -2, "cells");
  set_integer_field(L, "col", run->start_col);
  set_integer_field(L, "columns", run->end_col - run->start_col);
  set_integer_field(L, "fg", run->foreground);
  set_integer_field(L, "alpha", run->alpha);
  if (run->block) set_integer_field(L, "block", run->block);
  if (run->bold) set_boolean_field(L, "bold", true);
  if (run->italic) set_boolean_field(L, "italic", true);
  if (run->faint) set_boolean_field(L, "faint", true);
  if (run->blink) set_boolean_field(L, "blink", true);
  if (run->overline) set_boolean_field(L, "overline", true);
  if (run->underline) set_integer_field(L, "underline", run->underline);
  if (run->strikethrough) set_boolean_field(L, "strikethrough", true);
  if (run->underline_color_has_value) {
    set_integer_field(L, "underline_color", run->underline_color);
  }
  lua_rawseti(L, runs_index, ++*run_count);
  run->active = false;
  run->text_length = 0;
  run->cell_count = 0;
}

static void flush_background_span(
  lua_State *L, int backgrounds_index, int *span_count,
  TerminalBackgroundSpan *span, int end_col
) {
  if (!span->active) return;
  lua_createtable(L, 0, 4);
  set_integer_field(L, "col", span->start_col);
  set_integer_field(L, "columns", end_col - span->start_col);
  if (span->selected) set_boolean_field(L, "selected", true);
  set_integer_field(L, "color", span->color);
  lua_rawseti(L, backgrounds_index, ++*span_count);
  span->active = false;
}

/* The row buffer holds the text, then REN_TEXT_CELL_BYTES for each cell. */
static size_t snapshot_text_bytes(uint16_t cols) {
  return (size_t)cols * sizeof(((TerminalRenderCell *)0)->utf8);
}

static void push_render_row(
  lua_State *L, TerminalSession *session, GhosttyRenderStateColors *colors, uint16_t cols
) {
  lua_createtable(L, 0, 2);
  int row_index = lua_absindex(L, -1);
  lua_createtable(L, 8, 0);
  int runs_index = lua_absindex(L, -1);
  lua_createtable(L, 8, 0);
  int backgrounds_index = lua_absindex(L, -1);

  TerminalTextRun run = {
    .text = session->snapshot_text,
    .cells = session->snapshot_text + snapshot_text_bytes(cols),
  };
  TerminalBackgroundSpan span = {0};
  int run_count = 0;
  int span_count = 0;
  int col = 0;
  while (ghostty_render_state_row_cells_next(session->row_cells)) {
    TerminalRenderCell cell;
    read_render_cell(session, colors, &cell);

    bool draw_background = cell.selected || cell.has_background;
    uint32_t background_color = cell.background;
    if (!draw_background || (span.active &&
        (span.selected != cell.selected || span.color != background_color))) {
      flush_background_span(L, backgrounds_index, &span_count, &span, col);
    }
    if (draw_background && !span.active) {
      span.active = true;
      span.selected = cell.selected;
      span.color = background_color;
      span.start_col = col;
    }

    bool draw_text = cell.has_text && !cell.invisible;
    if (draw_text) {
      if (!run.active || col != run.end_col || !same_text_run(&run, &cell)) {
        flush_text_run(L, runs_index, &run_count, &run);
        run.active = true;
        run.start_col = col;
        run.end_col = col;
        run.foreground = cell.foreground;
        run.block = cell.block;
        run.alpha = cell.alpha;
        run.bold = cell.bold;
        run.italic = cell.italic;
        run.faint = cell.faint;
        run.blink = cell.blink;
        run.overline = cell.overline;
        run.underline = cell.underline;
        run.strikethrough = cell.strikethrough;
        run.underline_color_has_value = cell.underline_color_has_value;
        run.underline_color = cell.underline_color;
      }
      memcpy(run.text + run.text_length, cell.utf8, cell.text_length);
      run.text_length += cell.text_length;
      run.cells[run.cell_count * REN_TEXT_CELL_BYTES] = (uint8_t)cell.text_length;
      run.cells[run.cell_count * REN_TEXT_CELL_BYTES + 1] = cell.columns;
      run.cell_count++;
      run.end_col = col + cell.columns;
    } else if (run.active && col >= run.end_col) {
      flush_text_run(L, runs_index, &run_count, &run);
    }
    col++;
  }
  flush_text_run(L, runs_index, &run_count, &run);
  flush_background_span(L, backgrounds_index, &span_count, &span, col);

  lua_setfield(L, row_index, "backgrounds");
  lua_setfield(L, row_index, "text_runs");
}

static bool ensure_snapshot_text(TerminalSession *session, uint16_t cols) {
  size_t capacity = snapshot_text_bytes(cols) + (size_t)cols * REN_TEXT_CELL_BYTES;
  if (session->snapshot_text_capacity >= capacity) return true;
  uint8_t *text = session->snapshot_text
    ? (uint8_t *)HeapReAlloc(GetProcessHeap(), 0, session->snapshot_text, capacity)
    : (uint8_t *)HeapAlloc(GetProcessHeap(), 0, capacity);
  if (!text) return false;
  anvil_memory_account(ANVIL_MEMORY_TERMINAL_SNAPSHOTS,
    (int64_t)capacity - (int64_t)session->snapshot_text_capacity, session->snapshot_text ? 0 : 1);
  session->snapshot_text = text;
  session->snapshot_text_capacity = capacity;
  return true;
}

/* Push the source rectangle of an image as a new canvas. */
static bool push_terminal_image(lua_State *L, GhosttyKittyGraphicsImage image,
    uint32_t source_x, uint32_t source_y, uint32_t source_width, uint32_t source_height) {
  uint32_t width = 0, height = 0;
  GhosttyKittyImageFormat format;
  GhosttyString pixels = {0};
  GhosttyKittyGraphicsImageData keys[] = {
    GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT,
    GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS,
  };
  void *values[] = { &width, &height, &format, &pixels };
  if (ghostty_kitty_graphics_image_get_multi(image, 4, keys, values, NULL) != GHOSTTY_SUCCESS)
    return false;
  unsigned channels = format == GHOSTTY_KITTY_IMAGE_FORMAT_RGBA ? 4 :
    format == GHOSTTY_KITTY_IMAGE_FORMAT_RGB ? 3 :
    format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA ? 2 :
    format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY ? 1 : 0;
  if (!channels || !width || !height || width > INT_MAX / 4 || height > INT_MAX ||
      (uint64_t)width * height * channels != pixels.len ||
      source_x > width || source_width > width - source_x ||
      source_y > height || source_height > height - source_y) return false;
  /* Crop before scaling so filtering cannot sample outside the source region. */
  SDL_Surface *surface = SDL_CreateSurface(source_width, source_height, SDL_PIXELFORMAT_RGBA32);
  if (!surface) return false;
  for (uint32_t y = 0; y < source_height; y++) {
    uint8_t *dst = (uint8_t *)surface->pixels + (size_t)y * surface->pitch;
    const uint8_t *src = pixels.ptr + ((size_t)(y + source_y) * width + source_x) * channels;
    for (uint32_t x = 0; x < source_width; x++, src += channels, dst += 4) {
      dst[0] = src[0];
      dst[1] = channels < 3 ? src[0] : src[1];
      dst[2] = channels < 3 ? src[0] : src[2];
      dst[3] = channels == 4 ? src[3] : channels == 2 ? src[1] : 255;
    }
  }
  if (api_canvas_push_image(L, surface) == 1) return true;
  lua_pop(L, 2);
  return false;
}

/* Snapshot owns copied canvases, never pointers into Ghostty's mutable storage.
 * Retain only visible images, and reuse pixels across placement/scroll changes. */
static void push_terminal_images(lua_State *L, TerminalSession *session) {
  int snapshot = lua_gettop(L);
  lua_getfield(L, snapshot, "_image_canvases");
  int previous = lua_gettop(L);
  lua_newtable(L);
  int cache = lua_gettop(L);
  lua_newtable(L);
  int placements = lua_gettop(L), count = 0;
  size_t canvas_bytes = 0;
  GhosttyKittyGraphics graphics = NULL;
  GhosttyKittyGraphicsPlacementIterator iterator = NULL;
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
        &graphics) != GHOSTTY_SUCCESS ||
      ghostty_kitty_graphics_placement_iterator_new(&session->allocator, &iterator) != GHOSTTY_SUCCESS)
    goto done;
  if (ghostty_kitty_graphics_get(graphics, GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR,
        &iterator) != GHOSTTY_SUCCESS) goto done;
  while (ghostty_kitty_graphics_placement_next(iterator)) {
    uint32_t id = 0, placement_id = 0, offset_x = 0, offset_y = 0;
    int32_t z = 0;
    ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IMAGE_ID, &id);
    GhosttyKittyGraphicsImage image = ghostty_kitty_graphics_image(graphics, id);
    GhosttyKittyGraphicsPlacementRenderInfo info = GHOSTTY_INIT_SIZED(GhosttyKittyGraphicsPlacementRenderInfo);
    if (!image || ghostty_kitty_graphics_placement_render_info(iterator, image, session->terminal,
        &info) != GHOSTTY_SUCCESS || !info.viewport_visible || !info.source_width || !info.source_height)
      continue;
    uint64_t generation = 0;
    ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_GENERATION, &generation);
    char key[128];
    snprintf(key, sizeof(key), "%llu:%u:%u:%u:%u", (unsigned long long)generation,
      info.source_x, info.source_y, info.source_width, info.source_height);
    lua_getfield(L, cache, key);
    bool retained = !lua_isnil(L, -1);
    size_t bytes = (size_t)info.source_width * info.source_height * 4;
    if (!retained && bytes > 64u * 1024u * 1024u - canvas_bytes) {
      lua_pop(L, 1);
      continue;
    }
    if (lua_isnil(L, -1) && lua_istable(L, previous)) {
      lua_pop(L, 1);
      lua_getfield(L, previous, key);
    }
    if (lua_isnil(L, -1)) {
      lua_pop(L, 1);
      if (!push_terminal_image(L, image, info.source_x, info.source_y,
          info.source_width, info.source_height)) continue;
    }
    if (!retained) canvas_bytes += bytes;
    lua_pushvalue(L, -1);
    lua_setfield(L, cache, key);
    lua_createtable(L, 0, 8);
    lua_pushvalue(L, -2);
    lua_setfield(L, -2, "canvas");
    ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_PLACEMENT_ID, &placement_id);
    ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_X_OFFSET, &offset_x);
    ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_Y_OFFSET, &offset_y);
    ghostty_kitty_graphics_placement_get(iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_Z, &z);
    set_integer_field(L, "id", id);
    set_integer_field(L, "placement_id", placement_id);
    set_integer_field(L, "z", z);
    set_integer_field(L, "x", (lua_Integer)info.viewport_col * session->cell_width + offset_x);
    set_integer_field(L, "y", (lua_Integer)info.viewport_row * session->cell_height + offset_y);
    set_integer_field(L, "width", info.pixel_width);
    set_integer_field(L, "height", info.pixel_height);
    lua_rawseti(L, placements, ++count);
    lua_pop(L, 1); /* canvas */
  }
done:
  if (iterator) ghostty_kitty_graphics_placement_iterator_free(iterator);
  lua_setfield(L, snapshot, "images");
  lua_setfield(L, snapshot, "_image_canvases");
  lua_pop(L, 1); /* previous cache */
}

/* Programs can crop a placement to its visible rows. Previews need the complete image. */
static int f_terminal_image(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  uint32_t id = (uint32_t)luaL_checkinteger(L, 2);
  GhosttyKittyGraphics graphics = NULL;
  GhosttyKittyGraphicsImage image = NULL;
  uint32_t width = 0, height = 0;
  if (terminal_model_available(session) &&
      ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
        &graphics) == GHOSTTY_SUCCESS &&
      (image = ghostty_kitty_graphics_image(graphics, id)) &&
      ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &width) == GHOSTTY_SUCCESS &&
      ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &height) == GHOSTTY_SUCCESS &&
      push_terminal_image(L, image, 0, 0, width, height))
    return 1;
  lua_pushnil(L);
  return 1;
}

static int f_terminal_snapshot(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  if (!session->render_state) {
    lua_pushnil(L);
    return 1;
  }

  GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
  /* Replay and synchronized output can retain rows at the old size after a
   * resize request. Allocate and describe those rows using their published size. */
  uint16_t cols = 0, rows = 0;
  GhosttyRenderStateData keys[] = {
    GHOSTTY_RENDER_STATE_DATA_COLORS, GHOSTTY_RENDER_STATE_DATA_COLS, GHOSTTY_RENDER_STATE_DATA_ROWS,
  };
  void *values[] = { &colors, &cols, &rows };
  if (ghostty_render_state_get_multi(session->render_state, 3, keys, values, NULL) != GHOSTTY_SUCCESS) {
    lua_pushnil(L);
    return 1;
  }

  bool reuse = lua_istable(L, 2);
  bool include_rows = lua_isnoneornil(L, 3) || lua_toboolean(L, 3) != 0;
  if (reuse) lua_pushvalue(L, 2);
  else lua_createtable(L, 0, 9);
  set_integer_field(L, "cols", cols);
  set_integer_field(L, "row_count", rows);
  set_integer_field(L, "foreground", color_value(colors.foreground));
  set_integer_field(L, "background", color_value(colors.background));
  set_boolean_field(L, "running", session->state == TERMINAL_STATE_RUNNING);
  lua_pushstring(L, terminal_state_name(session->state));
  lua_setfield(L, -2, "state");
  set_integer_field(L, "generation", (lua_Integer)session->render_generation);
  bool mouse_tracking = false;
  ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &mouse_tracking
  );
  set_boolean_field(L, "mouse_tracking", mouse_tracking);

  GhosttyString title = {0};
  if (ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title
  ) == GHOSTTY_SUCCESS && title.ptr && title.len > 0) {
    lua_pushlstring(L, (const char *)title.ptr, title.len);
    lua_setfield(L, -2, "title");
  }
  GhosttyString pwd = {0};
  if (ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_PWD, &pwd
  ) == GHOSTTY_SUCCESS && pwd.ptr && pwd.len > 0) {
    lua_pushlstring(L, (const char *)pwd.ptr, pwd.len);
    lua_setfield(L, -2, "pwd");
  } else {
    lua_pushnil(L);
    lua_setfield(L, -2, "pwd");
  }
  lua_createtable(L, (session->bell_count > 0 ? 1 : 0) +
    (session->clipboard_pending ? 1 : 0) + (session->notification_pending ? 1 : 0), 0);
  int event_count = 0;
  if (session->bell_count > 0) {
    lua_createtable(L, 0, 2);
    lua_pushliteral(L, "bell");
    lua_setfield(L, -2, "type");
    set_integer_field(L, "count", session->bell_count);
    lua_rawseti(L, -2, ++event_count);
    session->bell_count = 0;
  }
  if (session->clipboard_pending) {
    lua_createtable(L, 0, 2);
    lua_pushliteral(L, "clipboard");
    lua_setfield(L, -2, "type");
    lua_pushlstring(
      L, session->clipboard_text ? session->clipboard_text : "",
      session->clipboard_text_length
    );
    lua_setfield(L, -2, "text");
    if (session->clipboard_clear) set_boolean_field(L, "clear", true);
    lua_rawseti(L, -2, ++event_count);
    session->clipboard_pending = false;
  }
  if (session->notification_pending) {
    lua_createtable(L, 0, 3);
    lua_pushliteral(L, "notification");
    lua_setfield(L, -2, "type");
    lua_pushlstring(
      L, session->notification_title, session->notification_title_length
    );
    lua_setfield(L, -2, "title");
    lua_pushlstring(L, session->notification_body, session->notification_body_length);
    lua_setfield(L, -2, "body");
    set_integer_field(L, "count", (lua_Integer)session->notification_count);
    lua_rawseti(L, -2, ++event_count);
    session->notification_pending = false;
    session->notification_count = 0;
  }
  lua_setfield(L, -2, "events");
  GhosttyTerminalScrollbar scrollbar = {0};
  if (ghostty_terminal_get(
    session->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar
  ) == GHOSTTY_SUCCESS) {
    lua_createtable(L, 0, 3);
    set_integer_field(L, "total", (lua_Integer)scrollbar.total);
    set_integer_field(L, "offset", (lua_Integer)scrollbar.offset);
    set_integer_field(L, "len", (lua_Integer)scrollbar.len);
    lua_setfield(L, -2, "scrollbar");
  }

  push_cursor(L, session, &colors);
  lua_setfield(L, -2, "cursor");

  if (include_rows) {
    push_terminal_images(L, session);
    GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_get(
      session->render_state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty
    );
    if (reuse) lua_getfield(L, -1, "rows");
    if (!reuse || !lua_istable(L, -1)) {
      if (reuse) lua_pop(L, 1);
      lua_createtable(L, rows, 0);
    }
    if ((!reuse || dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE) &&
        ghostty_render_state_get(
          session->render_state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
          &session->row_iterator
        ) == GHOSTTY_SUCCESS) {
      if (!ensure_snapshot_text(session, cols)) {
        return luaL_error(L, "Could not allocate a terminal text row");
      }
      int row_index = 1;
      while (ghostty_render_state_row_iterator_next(session->row_iterator)) {
        bool row_dirty = true;
        ghostty_render_state_row_get(
          session->row_iterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &row_dirty
        );
        if (!reuse || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL || row_dirty) {
          if (ghostty_render_state_row_get(
            session->row_iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
            &session->row_cells
          ) == GHOSTTY_SUCCESS) {
            push_render_row(L, session, &colors, cols);
          } else lua_createtable(L, 0, 0);
          lua_rawseti(L, -2, row_index);
        }
        bool clean = false;
        ghostty_render_state_row_set(
          session->row_iterator, GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY, &clean
        );
        row_index++;
      }
    }
    int existing_rows = (int)lua_rawlen(L, -1);
    for (int row_index = rows + 1; row_index <= existing_rows; row_index++) {
      lua_pushnil(L);
      lua_rawseti(L, -2, row_index);
    }
    lua_setfield(L, -2, "rows");
    GhosttyRenderStateDirty clean = GHOSTTY_RENDER_STATE_DIRTY_FALSE;
    ghostty_render_state_set(
      session->render_state, GHOSTTY_RENDER_STATE_OPT_DIRTY, &clean
    );
  }
  return 1;
}

static int f_terminal_close(lua_State *L) {
  close_session(check_session(L, 1));
  return 0;
}

static int f_terminal_detach(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  session->detached = true;
  close_session(session);
  return 0;
}

/* Ends the shell, but the host keeps its record and screen, so the session can revive later. */
static int f_terminal_stop(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  session->ended = true;
  close_session(session);
  return 0;
}

/* External transport fault injection; tests assert recovery, not worker details. */
static int f_break_transport_for_tests(lua_State *L) {
  TerminalSession *session = check_session(L, 1);
  anvil_ipc_pipe_cancel(&session->pipe);
  return 0;
}

static const luaL_Reg terminal_methods[] = {
  { "update", f_terminal_update },
  { "write", f_terminal_write },
  { "resume_agent", f_terminal_resume_agent },
  { "defer_agent", f_terminal_defer_agent },
  { "trace", f_terminal_trace },
  { "paste", f_terminal_paste },
  { "resize", f_terminal_resize },
  { "take_control", f_terminal_take_control },
  { "bind_pane", f_terminal_bind_pane },
  { "attach_remote", f_terminal_attach_remote },
  { "wanted_size", f_terminal_wanted_size },
  { "clear", f_terminal_clear },
  { "request_editor", f_terminal_request_editor },
  { "set_project", f_terminal_set_project },
  { "key", f_terminal_key },
  { "scroll", f_terminal_scroll },
  { "selection_gesture", f_terminal_selection_gesture },
  { "select", f_terminal_select },
  { "clear_selection", f_terminal_clear_selection },
  { "reset_selection_gesture", f_terminal_reset_selection_gesture },
  { "selected_text", f_terminal_selected_text },
  { "text_capture", f_terminal_text_capture },
  { "plain_text", f_terminal_plain_text },
  { "page", f_terminal_page },
  { "command", f_terminal_command },
  { "find", f_terminal_find },
  { "row_text", f_terminal_row_text },
  { "mouse", f_terminal_mouse },
  { "hyperlink", f_terminal_hyperlink },
  { "focus", f_terminal_focus },
  { "set_colors", f_terminal_set_colors },
  { "snapshot", f_terminal_snapshot },
  { "image", f_terminal_image },
  { "stats", f_terminal_stats },
  { "close", f_terminal_close },
  { "activate", f_terminal_activate },
  { "detach", f_terminal_detach },
  { "stop", f_terminal_stop },
  /* A fatal Project error also finalizes every Client. Only an explicit
     Close may discard an accepted shell and its recovery record. */
  { "__gc", f_terminal_detach },
  { NULL, NULL },
};

/* Shutdown-only API. Normal view close stays asynchronous. */
static int f_finish_close_commands(lua_State *L) {
  anvil_terminal_wait_for_close();
  lua_pushinteger(L, InterlockedCompareExchange(&pending_close_commands, 0, 0));
  return 1;
}

static int f_read_session_record(lua_State *L) {
  const char *id = luaL_checkstring(L, 1);
  DWORD error = ERROR_INVALID_DATA;
  char *bytes = NULL; DWORD length = 0;
  if (anvil_terminal_id_valid(id)) {
    lua_getglobal(L, "USERDIR");
    const char *userdir = luaL_checkstring(L, -1);
    char path[32768]; snprintf(path, sizeof(path), "%s/terminal-sessions/%s.lua", userdir, id);
    wchar_t *wide = utf8_to_wide(path);
    HANDLE file = wide ? CreateFileW(wide, GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL)
      : INVALID_HANDLE_VALUE;
    error = GetLastError();
    if (wide) HeapFree(GetProcessHeap(), 0, wide);
    if (file != INVALID_HANDLE_VALUE) {
      LARGE_INTEGER size;
      if (GetFileSizeEx(file, &size) && size.QuadPart >= 0 && size.QuadPart <= 1024 * 1024) {
        bytes = malloc((size_t)size.QuadPart + 1);
        if (!bytes || !ReadFile(file, bytes, (DWORD)size.QuadPart, &length, NULL) || length != size.QuadPart) {
          error = bytes ? GetLastError() : ERROR_NOT_ENOUGH_MEMORY;
          free(bytes); bytes = NULL;
        }
      } else error = ERROR_INVALID_DATA;
      CloseHandle(file);
    }
  }
  if (bytes) { lua_pushlstring(L, bytes, length); free(bytes); return 1; }
  lua_pushnil(L); lua_pushinteger(L, error); return 2;
}

static const luaL_Reg terminal_module[] = {
  { "new", f_terminal_new },
  { "memory_stats", f_memory_stats },
  { "finish_close_commands", f_finish_close_commands },
  { "read_session_record", f_read_session_record },
  { "_break_transport_for_tests", f_break_transport_for_tests },
  { NULL, NULL },
};

static int terminal_output_event_callback(lua_State *L, SDL_Event *event) {
  (void)event;
  InterlockedExchange(&terminal_output_event_pending, 0);
  lua_pushliteral(L, TERMINAL_OUTPUT_EVENT);
  return 1;
}

int luaopen_terminal_native(lua_State *L) {
  if (!register_custom_event(TERMINAL_OUTPUT_EVENT, terminal_output_event_callback)) {
    return luaL_error(L, "Could not register terminal output event: %s", SDL_GetError());
  }
  luaL_newmetatable(L, API_TYPE_TERMINAL_SESSION);
  luaL_setfuncs(L, terminal_methods, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaL_newlib(L, terminal_module);
  return 1;
}
