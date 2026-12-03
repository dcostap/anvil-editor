#include "anvil_shell.h"

#ifdef _WIN32

#include "surface_protocol.h"
#include "input_latency_probe.h"
#include "cli_args.h"
#include "win32_frame_hwnd.h"
#include "project_sidebar.h"
#include "project_sidebar_scan.h"
#include "sidebar_registry_watch.h"
#include "process_exit.h"
#include "shell_launch.h"
#include "shell_state.h"
#include "shell_adoption.h"
#include "shell_compose_shader.h"
#include "alt_navigation.h"
#include "display_scale.h"
#include "prepared_projects.h"
#include "file_drag.h"

#include <windowsx.h>
#include <commctrl.h>
#include <d3d11_1.h>
#include <dxgi1_3.h>
#include <dwmapi.h>
#include <stdio.h>
#include <time.h>
#include <stdlib.h>
#include <string.h>

#ifndef SAFE_RELEASE
#define SAFE_RELEASE(p) do { if (p) { (p)->lpVtbl->Release(p); (p) = NULL; } } while (0)
#endif

/* The shell owns the Sidebar region, including its native Restart action. */
#define SHELL_SIDEBAR_POINTS 240
/* A drag on the Sidebar's edge sets its width within these bounds, in points. Every Window shares the width. */
#define SHELL_SIDEBAR_MIN_POINTS 160
#define SHELL_SIDEBAR_MAX_POINTS 480
/* A wider Sidebar leaves the Project area at least this width, in points. */
#define SHELL_PROJECT_MIN_POINTS 240
/* How far from the Sidebar's edge, in points, the pointer grabs it. */
#define SHELL_SIDEBAR_GRIP_POINTS 4
/* The Sidebar slides open or closed over this time. */
#define SHELL_SIDEBAR_SLIDE_MS 100
#define SHELL_CONNECT_TIMEOUT_MS 30000
/* A launch with files waits this long at most for the first Sidebar list. Without it, files route only by folder. */
#define SHELL_LAUNCH_LIST_WAIT_MS 5000
#define SHELL_SIDEBAR_HEALTHY_MS 60000
#define SHELL_WRITE_QUEUE_LIMIT (8u * 1024u * 1024u)
#define SHELL_SYNC_TIMEOUT_MS 0
#define SHELL_PIPE_BUFFER (64u * 1024u)
/* How long one resize step waits for a surface frame of the new size. */
#define SHELL_RESIZE_WAIT_MS 50
/* A newly selected Project's first frame replaces the previous Project's frame. If it takes longer than this,
 * the shell stops showing the old Project. A Project that is not loaded yet usually presents within a second. */
#define SHELL_SELECTION_HOLD_MS 1500
#define SHELL_SELECTION_HOLD_TIMER 0x8100u
/* Peek transitions. A new target that does not present in SHELL_PEEK_WAIT_MS shows as a row without content. An
 * activation that does not select within SHELL_PEEK_COMMIT_MS ends the Peek. */
#define SHELL_PEEK_FADE_MS 190
#define SHELL_PEEK_LENS_MS 220
#define SHELL_PEEK_DRIFT_POINTS 22
#define SHELL_PEEK_WAIT_MS 250
#define SHELL_PEEK_COMMIT_MS 1500
#define SHELL_PEEK_WAIT_TIMER 0x8106u
#define SHELL_PEEK_COMMIT_TIMER 0x8107u
#define SHELL_NOTICE_MS 5000
#define SHELL_NOTICE_TIMER 0x8103u
/* Forwarded input carries a ping. A Project whose UI thread has not answered after this time is not responding:
 * its modal overlay stops covering the Sidebar, so the other Projects stay reachable. */
#define SHELL_UNRESPONSIVE_MS 2000
#define SHELL_LIVENESS_TIMER 0x8104u
/* A new Window stays cloaked until it can show its Project, Sidebar and Color Theme. If they take longer than this,
 * it shows what it has. */
#define SHELL_REVEAL_MS 2000
#define SHELL_REVEAL_TIMER 0x8101u
/* A driver update or reset removes the GPU device. The shell rebuilds a failed Window's presentation after this
 * delay. A failure soon after a rebuild doubles the delay, up to the maximum. */
#define SHELL_GPU_REBUILD_MS 1000
#define SHELL_GPU_REBUILD_MAX_MS 60000
#define SHELL_GPU_REBUILD_TIMER 0x8105u
#define SHELL_CLOSE_TIMEOUT_MS 5000
/* Covers the Project's shell-loss save, which can take up to its 5 s deadline. */
#define SHELL_ADOPTION_REQUEST_MS 8000

/* Owned-window fault actions. These require the isolated test environment. */
#define SHELL_FAULT_MESSAGE (WM_APP + 0x4b)
#define SHELL_CONTROL_MESSAGE (WM_APP + 0x4c)
#define SHELL_MODEL_MESSAGE (WM_APP + 0x4d)
#define SHELL_PICKER_MESSAGE (WM_APP + 0x50)
/* Probe only: save the next composed frame as ANVIL_SHELL_CAPTURE_DIR/capture-<wparam>.bmp. */
#define SHELL_CAPTURE_MESSAGE (WM_APP + 0x52)
/* Starts the queued file drag outside the shell's event callbacks. */
#define SHELL_FILE_DRAG_MESSAGE (WM_APP + 0x53)
#define SHELL_FILE_DRAG_TIMER 0x8008u
#define SHELL_MENU_NEW_WINDOW 0xe010
#define SHELL_MENU_OPEN_PROJECT 0xe020
enum {
  FAULT_ALLOC = 1,
  FAULT_EVENT,
  FAULT_OPEN,
  FAULT_ACQUIRE,
  FAULT_PRESENT,
  FAULT_RESIZE,
  FAULT_WRITE,
  FAULT_PIPE,
  FAULT_BUSY,
  FAULT_BLOCK_WRITE,
  FAULT_RELEASE,
  FAULT_SELECT_ALLOC
};
static SDL_AtomicInt probe_fault;
static bool take_fault(int point) { return SDL_CompareAndSwapAtomicInt(&probe_fault, point, 0); }

typedef struct ShellMessage {
  struct ShellMessage *next;
  struct ShellProject *owner;
  uint16_t type;
  uint32_t size;
  uint8_t payload[];
} ShellMessage;

/* SDL user event codes posted by the shell's pipe threads. */
enum {
  SHELL_EVENT_CONNECTED = 1,
  SHELL_EVENT_MESSAGE,
  SHELL_EVENT_FRAME,
  SHELL_EVENT_EXITED,
  SHELL_EVENT_DISCONNECTED,
  SHELL_EVENT_DIALOG_RESULT,
  SHELL_EVENT_CLOSE_TIMEOUT,
  SHELL_EVENT_FORCE_RESULT,
  SHELL_EVENT_START_TIMEOUT,
  SHELL_EVENT_LAUNCHED,
  SHELL_EVENT_PICKER_RESULT,
  SHELL_EVENT_EXTERNAL,
  SHELL_EVENT_PRESENT_READY,
  SHELL_EVENT_RETIRED,
};

typedef enum { SHELL_STARTING, SHELL_READY, SHELL_CLOSING, SHELL_FAILED, SHELL_DORMANT } ShellState;
typedef struct PendingPane {
  struct PendingPane *next;
  char *text;
  uint64_t request;
} PendingPane;
typedef struct DormantProject {
  struct DormantProject *next;
  Uint32 id;
  char *path, *title;
  wchar_t *identity;
} DormantProject;
typedef struct ShellWindow ShellWindow;
typedef struct ShellDialog ShellDialog;
typedef struct ProjectLaunch ProjectLaunch;
typedef struct ProjectResolve ProjectResolve;
typedef struct ShellPicker ShellPicker;

typedef struct ShellProject {
  Uint32 window_id;
  struct ShellProject *next;
  Uint32 id;
  char *title;
  UINT_PTR startup_timer;
  PROCESS_INFORMATION process;
  HANDLE exit_wait_stop;
  SDL_Thread *reader, *writer;
  SDL_Thread *launcher;
  ProjectLaunch *launch;
  unsigned launch_attempt;
  bool writer_stop;
  bool intentional_exit;
  bool exit_announced;
  bool failed_close;
  bool unloading;
  DormantProject *dormant;
  char *restart_path, *project_path;
  wchar_t *identity;
  bool resolving;
  /* A restored Project waits for its turn to start. Rank 0 is the frontmost saved Window. */
  bool restore_waiting;
  int restore_rank;
  /* A running Project from the shell that ended. Its first start asks it to connect instead of creating a
   * process. */
  DWORD adopt_pid;
  uint64_t adopt_created;
  AnvilIPCPipe pipe;
  bool connected;
  Uint32 connection;
  bool text_active;
  /* At most one ping is in flight. */
  bool ping_pending;
  Uint32 ping_serial;
  Uint64 ping_sent;
  bool unresponsive;
  SDL_Mutex *lock;
  SDL_Condition *queue_cond;
  ShellMessage *queue_head, *queue_tail;
  size_t queue_bytes;
  AnvilSurfaceFrame latest_frame;
  bool frame_pending;
  SDL_Condition *frame_cond;
  AnvilSurfaceConfigure last_config;
  /* The next configure starts a new epoch with the same layout, so the surface draws a complete frame. */
  bool repaint;
  AnvilSurfaceHitTest hit;
  AnvilSurfaceShellColors shell_colors;
  bool has_shell_colors;
  int child_cursor;
  Uint64 close_requested_ns;
  SDL_TimerID close_timer;
  Uint32 close_serial;
  bool close_prompt;
  bool close_waiting;
  uint32_t dialogs[ANVIL_SURFACE_DIALOG_LIMIT];
  ShellDialog *deferred_dialogs[ANVIL_SURFACE_DIALOG_LIMIT];
  SDL_AtomicInt dialog_failure;
  SDL_AtomicInt references;
  SDL_AtomicInt transport_failure, inbound_bytes, reader_done, writer_done;
  ShellState state;
  /* Startup can finish without a frame: an unselected Project does not render.
   * `state` keeps the first-frame guards; the Sidebar reports runtime readiness separately. */
  bool runtime_ready;
  uint32_t preparation_eligible, preparation_allowed;
  bool sidebar;
  /* The Project's latest Pane report, or NULL before its first one. */
  char *panes;
  PendingPane *pending_panes;
  uint64_t pane_request;
  uint64_t sidebar_pane_request;
  /* The Pane number that a Peek shows, sent in each configuration. */
  uint32_t peek_pane;
} ShellProject;

/* A value that eases from `from` to `to` over `ms` from `start`. */
typedef struct {
  float from, to;
  Uint64 start;
  Uint32 ms;
} ShellTween;

typedef struct {
  ID3D11Texture2D *surface, *shared;
  IDXGIKeyedMutex *shared_mutex;
  int surface_w, surface_h; /* the last frame's size within the private texture */
  int texture_w, texture_h; /* private texture capacity; it grows with slack */
  bool have_surface, busy;
  /* The surface still shows the previously selected Project until the selected one presents. The held frame
   * keeps that Project's layout: a starting Project has none yet. */
  bool held;
  Uint64 held_since;
  AnvilSurfaceConfigure held_config;
  /* Screen position of the last frame that matched its configuration. A stale frame stays there during a live
   * resize, so a left- or top-edge drag does not move the content. */
  POINT anchor;
  bool anchored;
  /* Where the last frame's Project area starts. The shell moves a frame that starts left of a docked Sidebar's edge
   * to that edge, so a Project that has not drawn its new layout yet shows no content under the Sidebar. */
  int content_x;
  /* The last frame has premultiplied alpha; the shell blends it instead of copying it. */
  bool transparent;
  /* The last Sidebar frame also drew the Window's backdrop, because no Project frame covers the Window. */
  bool backdrop;
  /* The last frame's areas that the shell shows above the other layer, in surface pixels: a Project's modal UI
   * above the Sidebar, or a Sidebar popup above the Project. */
  RECT raised[ANVIL_SURFACE_RAISED_MAX];
  ID3D11ShaderResourceView *view; /* for blending; follows the private texture */
  ID3D11Texture2D *view_texture;
  char shared_name[ANVIL_SURFACE_NAME_MAX];
  HANDLE memory_mapping, memory_mutex;
  const uint8_t *memory_view;
  size_t memory_size;
  char memory_name[ANVIL_SURFACE_NAME_MAX];
} ShellPresentation;

struct ShellWindow {
  ShellWindow *next;
  bool sidebar;
  Uint32 id;
  ShellProject *selected, *empty;
  ShellProject *sidebar_client; /* Surface state only; the shared record owns the transport. */
  bool closing;
  AnvilSurfaceTerminalQuit terminal_quit_choice;
  Uint64 close_started_ns;
  bool removing;
  bool picker_pending;
  /* Front-to-back order for App State. A larger value was activated later. */
  uint64_t activated;
  /* The Window's App State entry when its Close began. A Close changes the selection as it ends Projects. */
  bool close_entry_valid;
  AnvilShellWindowState close_entry;
  /* Every Project of the closing Window has decided. Close All Windows then closes the next Window. */
  bool close_settled;
  char notice[256];
  Uint64 notice_until;
  RECT notice_rect; /* the notice toast, from the last UI draw */
  unsigned resolve_revision;
  uint64_t close_generation;
  ShellPresentation project_presentation, sidebar_presentation;
  /* Peek: the Sidebar's keyboard cursor shows its row in the Project area. `peek` renders like a Selected Project,
   * but gets no input or focus, and its frames go to peek_presentation. Its `peek_pane` shows that Pane's group.
   * project_presentation keeps the Selected Project's frame, so the Peek ends at once. A row without content, such
   * as a Dormant Project, dims the Selected Project's frame (`peek_blank`). */
  ShellProject *peek;
  bool peek_blank;
  bool peek_shown;      /* the Project area shows peek_presentation, drawn with peek_config */
  bool peek_waiting;    /* the new target has not presented yet */
  bool peek_stalled;    /* ... and did not present in SHELL_PEEK_WAIT_MS */
  bool peek_committing; /* the Sidebar activates a row: the next selection keeps the shown frame */
  int peek_direction;
  ShellPresentation peek_presentation;
  AnvilSurfaceConfigure peek_config;
  AnvilSurfaceArea peek_pane_area; /* the Peek Pane in peek_presentation's frame; empty for the whole frame */
  /* Peek transitions. fade_last copies each composed Project area; a change fades fade_from out over the new
   * content, with a short drift against the cursor's move. The lens frames the Project area, and the bead joins
   * it to the cursor row. */
  ID3D11Texture2D *fade_last, *fade_from;
  ID3D11ShaderResourceView *fade_view;
  int fade_w, fade_h;
  bool fade_ready;
  int fade_direction;
  Uint64 fade_start;
  ShellTween lens, veil;
  float bead_top, bead_bottom;
  SDL_Window *window;
  HWND hwnd;
  WNDPROC sdl_wndproc;
  /* Keep the last visible rectangle when Windows moves a minimized Window off screen. */
  RECT screen_bounds;

  ID3D11Device *device;
  ID3D11Device1 *device1;
  ID3D11DeviceContext *context;
  IDXGISwapChain1 *swapchain;
  ID3D11Texture2D *backbuffer;
  ID3D11RenderTargetView *rtv;
  bool render_failed;
  const char *gpu_failure;
  Uint64 gpu_rebuild_attempt;
  Uint32 gpu_rebuild_delay_ms;
  int buffer_w, buffer_h;

  /* Frames coalesce: the main thread composites only the newest one. */

  /* Resize steps present only after the surface catches up to the new size.
   * A step that times out stops that wait until a matching frame arrives, so
   * a slow surface process can not make every step wait. */
  bool live_resize;
  bool resize_wait_disabled;
  /* The selected Project's frame background, R | G << 8 | B << 16 | A << 24. Exposed areas use it. */
  uint32_t background;
  /* The Project's modal overlay dim, in the same format; the shell extends it over the Sidebar. */
  uint32_t overlay;
  /* Blending for transparent layers. Without it, layers are copied. */
  ID3D11VertexShader *compose_vs;
  ID3D11PixelShader *compose_ps;
  ID3D11Buffer *compose_constants;
  ID3D11BlendState *compose_blend;
  ID3D11RasterizerState *compose_raster;
  bool compose_failed;
  unsigned capture; /* probe capture index of the next composed frame, or zero */

  float scale;
  /* The shown Sidebar width. While the Sidebar slides it is less than sidebar_full_w, the width of the Sidebar's
   * strip in its surface. The surface covers the whole client area, so a popup can extend over the Project. */
  int sidebar_w, sidebar_full_w;
  int sidebar_drawn_w; /* the strip width of the Sidebar's last frame of its current configuration */
  float sidebar_open; /* 0 hidden, 1 shown */
  bool sidebar_hidden;
  float sidebar_slide_from;
  Uint64 sidebar_slide_start;
  unsigned sidebar_slide_steps; /* shown widths of the current slide, for diagnostics */
  bool sidebar_sliding;
  /* Focus shows the hidden Sidebar opaque over the Project, without a change to the Project's layout. */
  bool sidebar_floating;
  bool sidebar_grip_hover, sidebar_dragging;
  float sidebar_drag_offset;
  Uint32 surface_buttons, sidebar_buttons;
  float pointer_x, pointer_y;
  bool pointer_in_surface;
  bool pointer_in_sidebar; /* the Sidebar surface received motion and needs a leave */
  bool sidebar_focused;
  /* Cumulative input counts. Native callbacks count only; snapshots run during SDL event handling. */
  Uint64 native_keys, native_chars, input_keys, input_texts;
  Uint64 next_display_sample_ms;
  bool traced_key, traced_text;
  Uint64 sidebar_input_ns;  /* first Sidebar input since its last frame, for the input-to-frame diagnostic */
  bool shown;
  /* DWM does not draw the shown Window until its content is ready. It stays visible to Windows and its Projects. */
  bool revealing;
  Uint64 reveal_since;
  ID3D11Texture2D *ui;
  ID3D11ShaderResourceView *ui_view;
  int ui_w, ui_h;               /* layer capacity */
  int ui_layout_w, ui_layout_h; /* the size the layer was last painted for */
  bool ui_dirty;
  bool ui_hover_dirty;
  HDC ui_dc;
  HBITMAP ui_bitmap;
  HGDIOBJ ui_old_bitmap;
  void *ui_pixels;
  bool frame_busy;
  bool frame_present_pending;
  HANDLE present_ready_event;
  HANDLE present_wait;
  bool present_ready;
  /* Presents that took no signal from present_ready_event. */
  unsigned present_debt;
  uint64_t frame_input_seq;
  SDL_TimerID retry_timer;
  int hovered_control, pressed_control;
  /* The colours of the drawn controls layer; a change repaints it. */
  AnvilSurfaceShellColors ui_colors;
  bool ui_focused;
  RECT controls, restart_button, close_button;
  RECT lifecycle_card, logged_card;
};

typedef struct {
  ShellProject *projects;
  ShellProject *retiring;
  DormantProject *dormants;
  Uint32 next_connection, next_project;
  uint64_t next_pane_request;
  ProjectResolve *resolvers;
  UINT_PTR resolve_timer;
  UINT_PTR state_timer;
  bool state_enabled;
  UINT_PTR restore_timer;
  Uint32 restore_active;
  Uint64 restore_active_since;
  uint64_t activation;
  AnvilPreparedProjects prepared_projects;
  UINT_PTR retire_timer;
  AnvilSidebarModel sidebar;
  /* The Color Theme is global. The latest colours from any Project or the Sidebar draw what no Project covers. */
  AnvilSurfaceShellColors theme_colors;
  bool has_theme_colors;
  /* The Project whose unsaved Color Theme the Sidebar draws, or 0. */
  Uint32 theme_preview_project;
  /* The Project Sidebar's width in points. Every Window shares it. */
  int sidebar_points;
  /* Alt Navigation applies to every Window. A held key whose press Alt Navigation replaced sends no release. */
  bool alt_navigation;
  bool alt_navigation_held[SDL_SCANCODE_COUNT];
  AnvilSidebarScan *sidebar_scan;
  char *sidebar_userdir, *sidebar_recents;
  /* The Scratch Project's canonical folder, USERDIR\scratch. Every Project Sidebar lists it. */
  char *scratch_path;
  /* Saved Project activity for Projects the Project Sidebar does not list yet. */
  AnvilShellProjectActivity saved_activity[ANVIL_SHELL_STATE_MAX_PROJECTS];
  size_t saved_activity_count;
  /* The saved Project Sidebar order. It applies after the first scan lists the recent Projects. */
  AnvilShellProjectActivity saved_order[ANVIL_SHELL_STATE_MAX_PROJECTS];
  size_t saved_order_count;
  UINT_PTR sidebar_timer;
  AnvilSidebarWatch *sidebar_watch;
  uint64_t sidebar_notified_revision;
  UINT_PTR sidebar_restart_timer;
  unsigned sidebar_restart_attempts;
  bool sidebar_restart_limited;
  Uint64 sidebar_failure_since;
  bool sidebar_waiting_exit;
  UINT_PTR sidebar_healthy_timer;
  Uint64 sidebar_healthy_since;
  Uint32 sidebar_healthy_connection;
  unsigned sidebar_source_revision, sidebar_scan_revision, sidebar_jobs;
  bool sidebar_seeded, sidebar_scan_requested;
  ShellProject *sidebar_process;
  ShellWindow *windows;
  Uint32 next_window, sidebar_window_id;
  HWND service_hwnd;
  /* A Project's file drag waits for the service window, then runs the Windows drag loop. */
  Uint32 file_drag_window;
  char *file_drag_list;
  size_t file_drag_size;
  bool shutting_down;
  bool updating;
  /* Close All Windows closes one Window at a time, front first, so one Cancel keeps the other Windows.
   * App State keeps every Window as it was when Close All began. */
  bool closing_all;
  bool restarting_all;
  bool closing_all_saves;
  AnvilSurfaceTerminalQuit close_all_choice;
  /* Reopen Closed Window. Newest first. */
  AnvilShellWindowState closed[ANVIL_SHELL_STATE_MAX_CLOSED];
  size_t closed_count;
  ShellPicker *pickers;
  Uint32 event_type;
  SDL_Cursor *cursors[ANVIL_SURFACE_CURSOR_COUNT];
} Shell;

static Shell shell;
_Static_assert(sizeof(uintptr_t) == 8, "Shell timer tags require 64-bit uintptr_t");
/* Window lookup runs only on the native UI thread. Async users carry IDs. */
/* `_Exit` skips atexit hooks. The shell's own D3D11 device also owns idle-priority driver threads. */
static _Noreturn void shell_exit(int code) {
  anvil_process_prepare_exit();
  _Exit(code);
}
static ShellWindow *window_for_id(Uint32 id) {
  for (ShellWindow *window = shell.windows; window; window = window->next)
    if (window->id == id) return window;
  return NULL;
}
static bool start_project(ShellProject *project, int argc, char **argv);
static void composite_and_present(ShellWindow *window);
static void reveal_when_ready(ShellWindow *window);
static void request_close(ShellProject *project);
static bool mark_unloading(ShellProject *project);
static void cancel_input(ShellWindow *window);
static void set_state(ShellProject *project, ShellState state);
static void shell_send(ShellProject *project, uint16_t type, const void *payload, uint32_t size,
                       const void *tail, uint32_t tail_size);
static void check_transport_failure(ShellProject *project);
static void check_gpu_failure(ShellWindow *window);
static void close_memory_frame(ShellPresentation *surface);
static void release_presentation(ShellPresentation *surface);
static void release_fade(ShellWindow *window);
static bool select_project_path(ShellWindow *window, const char *path);
static bool select_terminal_path(ShellWindow *window, const char *path, const char *id);
static bool select_pane_path(ShellWindow *window, const char *path, const char *text, uint32_t size);
static void select_project(ShellProject *project, bool keep_sidebar_focus);
static void select_after_close(ShellProject *project);
static bool is_scratch(const ShellProject *project);
static void forget_peek(ShellProject *project);

/* A Dormant, failed or absent Project has no process to take keys. */
static bool takes_keyboard(const ShellProject *project) {
  return project->state != SHELL_DORMANT && project->state != SHELL_FAILED;
}
static bool move_project(ShellWindow *requester, uint32_t project_id, uint32_t target_id, bool keep_source);
static void open_new_window(ShellWindow *requester);
static void close_all_windows(bool restart);
static void close_current_window(ShellWindow *window);
static void advance_close_all(void);
static void reopen_closed_window(ShellWindow *requester);
static void present_deferred_dialogs(ShellProject *project);
static void finish_launch(ShellProject *project);
static void finish_resolutions(void);
static bool queue_resolution(ShellWindow *window, const char *path, int argc, char **argv, bool initial, bool unload,
                             bool new_window, AnvilShellLaunchRequest *external);
static bool unload_project_path(ShellWindow *window, const char *path);
static bool load_project_path(ShellWindow *window, const char *path);
static void begin_unload(ShellProject *project);
static bool drain_retired_projects(void);
static void service_sidebar(void);
static void notify_sidebar_changes(void);
static void reorder_project(const AnvilSurfaceReorderProject *request);
static void broadcast_color_theme(ShellProject *source);
static void broadcast_zoom(ShellProject *source, const AnvilSurfaceZoom *zoom);
static void broadcast_simple_mode(ShellProject *source, int enabled);
static void preview_color_theme(ShellProject *source, const char *preview, uint32_t size);
static void end_color_theme_preview(ShellProject *source);
static void sidebar_source(const AnvilSurfaceSidebarSource *source, uint32_t size);
static void sync_sidebar_model(void);
static AnvilSidebarProject *sidebar_project(const char *path);
static void probe_sidebar_model(ShellWindow *window, WPARAM action, LPARAM value);
static void start_sidebar(void);
static void set_sidebar_hidden(ShellWindow *window, bool hidden);
static bool sidebar_shown(ShellWindow *window);
static void focus_sidebar(ShellWindow *window, bool focused);
static void schedule_sidebar_restart(void);
static ShellWindow *create_window(const AnvilShellWindowState *placement, bool show_sidebar);
static bool destroy_window(ShellWindow *window);
static bool save_windows(bool final);
static void advance_restore(void);
static void retire_failed_placeholder(ShellProject *project);
static bool open_project_window(ShellWindow *window, const char *path);
static void show_project_picker(ShellWindow *window);
static void finish_project_picker(ShellPicker *picker);
static void probe_project_picker(WPARAM action, LPARAM window_id);
static void check_picker_failures(void);
/* The swapchain background shows where Windows grows the window before the next present. */
static void apply_swapchain_background(ShellWindow *window) {
  if (!window->swapchain) return;
  uint32_t c = window->background;
  DXGI_RGBA rgba = {(c & 0xff) / 255.0f, (c >> 8 & 0xff) / 255.0f, (c >> 16 & 0xff) / 255.0f, 1.0f};
  window->swapchain->lpVtbl->SetBackgroundColor(window->swapchain, &rgba);
}
/* The Project frame's background fills exposed areas, the native UI and the DWM caption. */
static void apply_background(ShellWindow *window, uint32_t background) {
  background |= 0xffu << 24;
  if (window->background == background) return;
  window->background = background;
  apply_swapchain_background(window);
  COLORREF color = background & 0xffffff;
  if (window->hwnd) win32_frame_hwnd_update_dwm(window->hwnd, true, &color);
  window->ui_dirty = true;
  SDL_Log("Shell Window background: id=%u color=%06x", window->id, (unsigned)color);
}
static void clear_window_notice(ShellWindow *window) {
  KillTimer(window->hwnd, SHELL_NOTICE_TIMER);
  window->notice_until = 0;
  if (!window->notice[0]) return;
  window->notice[0] = 0;
  window->ui_dirty = true;
  SDL_Log("Shell Window status cleared: id=%u", window->id);
  if (window->shown) composite_and_present(window);
}
static void window_notice(ShellWindow *window, const char *text) {
  SDL_strlcpy(window->notice, text, sizeof(window->notice));
  window->notice_until = SDL_GetTicks() + SHELL_NOTICE_MS;
  SetTimer(window->hwnd, SHELL_NOTICE_TIMER, SHELL_NOTICE_MS, NULL);
  window->ui_dirty = true;
  SDL_Log("Shell Window status: id=%u %s", window->id, text);
  if (window->shown) composite_and_present(window);
}
/* The Sidebar's last frame shows a popup, such as a menu, which can extend over the Project. The popup shows above
 * everything and takes all pointer input in the Window until the Sidebar closes it. */
static bool sidebar_popup_shown(ShellWindow *window) {
  const ShellPresentation *sidebar = &window->sidebar_presentation;
  if (!sidebar->have_surface || window->sidebar_w <= 0 || !shell.sidebar_process ||
      !shell.sidebar_process->connected || shell.sidebar_process->state == SHELL_FAILED)
    return false;
  for (int i = 0; i < ANVIL_SURFACE_RAISED_MAX; i++)
    if (!IsRectEmpty(&sidebar->raised[i])) return true;
  return false;
}

/* A Project that is not responding keeps its overlay dim, but the overlay no longer covers the Sidebar. */
static bool overlay_covers_sidebar(ShellWindow *window) {
  return (window->overlay >> 24) && !(window->selected && window->selected->unresponsive);
}
static const char unresponsive_notice[] = "Project not responding";
/* Stays until the Project answers or another Project is selected. */
static void show_unresponsive_notice(ShellWindow *window) {
  window_notice(window, unresponsive_notice);
  KillTimer(window->hwnd, SHELL_NOTICE_TIMER);
  window->notice_until = 0;
}
static void set_responsive(ShellProject *project) {
  project->ping_pending = false;
  if (!project->unresponsive) return;
  project->unresponsive = false;
  SDL_Log("Shell Project responding again: id=%u after %.1f s", project->id,
          (double)(SDL_GetTicks() - project->ping_sent) / 1000.0);
  ShellWindow *window = window_for_id(project->window_id);
  if (!window || window->selected != project) return;
  if (!strcmp(window->notice, unresponsive_notice)) clear_window_notice(window);
  window->ui_dirty = true;
  if (window->shown) composite_and_present(window);
}
static void project_answered(ShellProject *project, int serial) {
  if (project->ping_pending && (Uint32)serial == project->ping_serial) set_responsive(project);
}
static void check_liveness(ShellWindow *window) {
  Uint64 now = SDL_GetTicks(), next = 0;
  for (ShellProject *project = shell.projects; project; project = project->next) {
    if (project->window_id != window->id || !project->ping_pending || project->unresponsive) continue;
    Uint64 waited = now - project->ping_sent;
    if (waited < SHELL_UNRESPONSIVE_MS) {
      Uint64 left = SHELL_UNRESPONSIVE_MS - waited;
      if (!next || left < next) next = left;
      continue;
    }
    project->unresponsive = true;
    SDL_Log("Shell Project not responding: id=%u waited=%llu ms overlay=%d", project->id,
            (unsigned long long)waited, project == window->selected && (window->overlay >> 24) != 0);
    if (project != window->selected) continue;
    /* Input held by the Project, such as a press on its dimmed Sidebar, ends here. */
    cancel_input(window);
    show_unresponsive_notice(window);
    window->ui_dirty = true;
    if (window->shown) composite_and_present(window);
  }
  if (next) SetTimer(window->hwnd, SHELL_LIVENESS_TIMER, (UINT)next, NULL);
}
static void window_entry(ShellWindow *window, AnvilShellWindowState *entry);
static bool window_snapshot(ShellWindow *window, AnvilShellWindowState *entry);
static void windows_changed(void);
static void begin_window_close(ShellWindow *window) {
  if (!window->closing) {
    anvil_shell_window_state_free(&window->close_entry);
    window->close_entry_valid = window_snapshot(window, &window->close_entry);
    if (!window->close_entry_valid) SDL_Log("Shell could not save the closing Window's loaded Projects");
    window->closing = true;
    window->close_settled = false;
    window->terminal_quit_choice = ANVIL_SURFACE_TERMINAL_QUIT_ASK;
    window->close_started_ns = SDL_GetTicksNS();
    SDL_Log("Shell Window Close begin: Window=%u", window->id);
    window->close_generation++;
    window->resolve_revision++;
  }
}
static void reset_unload(ShellProject *project) {
  project->unloading = false;
  free(project->dormant);
  project->dormant = NULL;
}
static ShellProject *project_for_connection(Uint32 connection) {
  if (shell.sidebar_process && shell.sidebar_process->connection == connection)
    return shell.sidebar_process;
  for (ShellProject *project = shell.projects; project; project = project->next)
    if (project->connection == connection)
      return project;
  return NULL;
}
static ShellProject *allocate_project(ShellWindow *window) {
  ShellProject *project = calloc(1, sizeof(*project));
  if (!project)
    return NULL;
  project->lock = SDL_CreateMutex();
  project->queue_cond = SDL_CreateCondition();
  project->frame_cond = SDL_CreateCondition();
  project->exit_wait_stop = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!project->lock || !project->queue_cond || !project->frame_cond || !project->exit_wait_stop) {
    SDL_DestroyMutex(project->lock);
    SDL_DestroyCondition(project->queue_cond);
    SDL_DestroyCondition(project->frame_cond);
    if (project->exit_wait_stop) CloseHandle(project->exit_wait_stop);
    free(project);
    return NULL;
  }
  project->window_id = window->id;
  SDL_SetAtomicInt(&project->references, 1);
  project->child_cursor = ANVIL_SURFACE_CURSOR_ARROW;
  return project;
}
static ShellProject *new_project(ShellWindow *window) {
  ShellProject *project = allocate_project(window);
  if (!project)
    return NULL;
  project->id = ++shell.next_project;
  project->next = shell.projects;
  shell.projects = project;
  return project;
}

static ShellProject *retain_project(ShellProject *project) {
  SDL_AddAtomicInt(&project->references, 1);
  return project;
}

static void clear_pending_panes(ShellProject *project) {
  project->sidebar_pane_request = 0;
  project->pane_request = project->last_config.pane_request = 0;
  while (project->pending_panes) {
    PendingPane *pending = project->pending_panes;
    project->pending_panes = pending->next;
    free(pending->text);
    free(pending);
  }
}

/* The registry owns one reference until all transport threads have been joined.
 * Packets and dialog callbacks can retain it after removal from that registry. */
static void release_project(ShellProject *project) {
  if (SDL_AddAtomicInt(&project->references, -1) != 1)
    return;
  SDL_Log("Shell freed Project runtime: id=%u connection=%u", project->id, project->connection);
  anvil_ipc_pipe_close(&project->pipe);
  if (project->process.hThread)
    CloseHandle(project->process.hThread);
  if (project->process.hProcess)
    CloseHandle(project->process.hProcess);
  CloseHandle(project->exit_wait_stop);
  SDL_DestroyCondition(project->frame_cond);
  SDL_DestroyCondition(project->queue_cond);
  SDL_DestroyMutex(project->lock);
  free(project->title);
  free(project->panes);
  free(project->restart_path);
  free(project->project_path);
  free(project->identity);
  free(project->dormant);
  clear_pending_panes(project);
  free(project);
}

static void free_message(ShellMessage *message) {
  if (message->owner)
    release_project(message->owner);
  free(message);
}
enum { FAILURE_ALLOC = 1, FAILURE_EVENT, FAILURE_PACKET, FAILURE_OVERFLOW };
static void report_transport_failure(ShellProject *project, int reason, const char *stage,
                                      uint16_t type, size_t bytes) {
  if (SDL_CompareAndSwapAtomicInt(&project->transport_failure, 0, reason))
    SDL_Log("Shell transport failure: Project=%u connection=%u pid=%lu Sidebar=%d stage=%s reason=%d "
            "type=%u bytes=%llu inbound_bytes=%d queue_limit=%u SDL=%s",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, project->sidebar,
            stage, reason, type, (unsigned long long)bytes, SDL_GetAtomicInt(&project->inbound_bytes),
            SHELL_WRITE_QUEUE_LIMIT, reason == FAILURE_EVENT ? SDL_GetError() : "not-applicable");
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_FRAME;
  event.user.windowID = project->connection;
  SDL_PushEvent(&event);
}
static void stop_close_timer(ShellProject *project) {
  if (project->close_timer)
    SDL_RemoveTimer(project->close_timer);
  project->close_timer = 0;
}
static Uint32 SDLCALL close_timeout(void *data, SDL_TimerID timer, Uint32 interval) {
  (void)timer;
  (void)interval;
  uintptr_t tag = (uintptr_t)data;
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_CLOSE_TIMEOUT;
  event.user.windowID = (Uint32)tag;
  event.user.data2 = (void *)(tag >> 32);
  SDL_PushEvent(&event);
  return 0;
}
static void arm_close_timer(ShellProject *project) {
  stop_close_timer(project);
  project->close_waiting = false;
  uintptr_t tag = ((uintptr_t)project->close_serial << 32) | project->connection;
  project->close_timer = SDL_AddTimer(SHELL_CLOSE_TIMEOUT_MS, close_timeout, (void *)tag);
}
static void fail_connection(ShellProject *project, const char *cause) {
  if (project->sidebar && project != shell.sidebar_process) {
    if (shell.sidebar_process) fail_connection(shell.sidebar_process, cause);
    return;
  }
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  SDL_Log("Shell connection failed: %s; Project=%u connection=%u", cause, project->id,
          project->connection);
  if (project->state != SHELL_FAILED) {
    DWORD code = 0;
    bool known = project->process.hProcess && GetExitCodeProcess(project->process.hProcess, &code);
    DWORD status = project->process.hProcess ? WaitForSingleObject(project->process.hProcess, 0) : WAIT_FAILED;
    SDL_LockMutex(project->lock);
    size_t outbound = project->queue_bytes;
    bool frame_pending = project->frame_pending;
    SDL_UnlockMutex(project->lock);
    SDL_Log("Shell failure context: Project=%u connection=%u pid=%lu Window=%u Sidebar=%d state=%d "
            "connected=%d runtime_ready=%d intentional_exit=%d exit_announced=%d closing=%d "
            "process_wait=%lu exit_known=%d exit_hex=0x%08lx inbound_bytes=%d outbound_bytes=%llu "
            "frame_pending=%d configuration=%llu render_enabled=%u reader_done=%d writer_done=%d path=%s",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, project->window_id,
            project->sidebar, project->state, project->connected, project->runtime_ready,
            project->intentional_exit, project->exit_announced, project->close_requested_ns != 0,
            (unsigned long)status, known, (unsigned long)code, SDL_GetAtomicInt(&project->inbound_bytes),
            (unsigned long long)outbound, frame_pending, (unsigned long long)project->last_config.configuration,
            project->last_config.render_enabled, SDL_GetAtomicInt(&project->reader_done),
            SDL_GetAtomicInt(&project->writer_done), project->project_path ? project->project_path : "Sidebar");
  }
  project->connected = false;
  stop_close_timer(project);
  if (project == window->selected)
    cancel_input(window);
  anvil_ipc_pipe_cancel(&project->pipe);
  if (project->pipe.handle)
    DisconnectNamedPipe(project->pipe.handle);
  set_state(project, SHELL_FAILED);
  /* Connection loss cannot cancel a pending Close's Wait/Force close choice. */
  if (project->close_requested_ns) arm_close_timer(project);
  if (project == window->selected) {
    SDL_SetWindowTitle(window->window, "Anvil - Project failed");
    composite_and_present(window);
  }
}
static void check_transport_failure(ShellProject *project) {
  int reason = SDL_GetAtomicInt(&project->transport_failure);
  if (!reason || project->state == SHELL_FAILED)
    return;
  static const char *causes[] = {"", "inbound allocation failed", "inbound notification failed",
                                 "invalid surface packet", "inbound queue overflow"};
  fail_connection(project, causes[reason]);
}
static Uint32 SDLCALL retry_frame(void *data, SDL_TimerID timer, Uint32 interval) {
  (void)timer;
  uintptr_t tag = (uintptr_t)data;
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_FRAME;
  event.user.windowID = (Uint32)tag;
  event.user.data2 = (void *)(tag >> 32);
  SDL_PushEvent(&event);
  return interval;
}

static void set_frame_busy(ShellWindow *window, bool busy) {
  window->frame_busy = busy;
  if (busy && !window->retry_timer) {
    uintptr_t tag = ((uintptr_t)window->id << 32) | window->selected->connection;
    window->retry_timer = SDL_AddTimer(16, retry_frame, (void *)tag);
    SDL_Log("Shell frame retry started; last safe frame=%s",
            window->project_presentation.have_surface ? "retained" : "none");
  } else if (!busy && window->retry_timer) {
    SDL_RemoveTimer(window->retry_timer);
    window->retry_timer = 0;
    SDL_Log("Shell frame retry stopped");
  }
}
static void set_surface_busy(ShellWindow *window, ShellPresentation *surface, bool busy) {
  surface->busy = busy;
  set_frame_busy(window, window->project_presentation.busy || window->sidebar_presentation.busy ||
                         window->peek_presentation.busy);
}

static void deliver_pending_panes(ShellProject *project) {
  if (!project->connected || !project->runtime_ready ||
      (project->state != SHELL_READY && project->state != SHELL_STARTING)) return;
  AnvilSurfacePaneDelivery delivery = {-1, -1};
  while (project->pending_panes) {
    PendingPane *pending = project->pending_panes;
    project->pending_panes = pending->next;
    delivery.request = pending->request;
    shell_send(project, ANVIL_SURFACE_MSG_PANE_ACTION, &delivery, sizeof(delivery), pending->text, strlen(pending->text));
    free(pending->text);
    free(pending);
  }
}

static void set_state(ShellProject *project, ShellState state) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->state == state)
    return;
  project->state = state;
  if (state != SHELL_READY && state != SHELL_STARTING) forget_peek(project);
  if (!project->sidebar) {
    /* A new runtime reports its own Panes. A failed one drops a focus request it cannot serve. */
    if (state == SHELL_STARTING) {
      free(project->panes);
      project->panes = NULL;
    }
    if (state == SHELL_FAILED || state == SHELL_DORMANT) {
      if (project->pending_panes) SDL_Log("Shell dropped pending Pane requests: Project=%u is unavailable", project->id);
      clear_pending_panes(project);
    }
    deliver_pending_panes(project);
  }
  if (project == shell.sidebar_process) {
    for (ShellWindow *item = shell.windows; item; item = item->next) {
      item->ui_dirty = true;
      if (item->sidebar_client && state != SHELL_READY) {
        item->sidebar_client->state = state;
        set_surface_busy(item, &item->sidebar_presentation, false);
      }
    }
  }
  if (project->sidebar)
    window->ui_dirty = true;
  if (project->sidebar && (state == SHELL_STARTING || state == SHELL_FAILED))
    set_surface_busy(window, &window->sidebar_presentation, false);
  if (state != SHELL_STARTING && project->startup_timer) {
    KillTimer(project->sidebar ? shell.service_hwnd : window->hwnd, project->startup_timer);
    project->startup_timer = 0;
  }
  if (project == window->selected) {
    window->ui_dirty = true;
    if (state == SHELL_STARTING || state == SHELL_FAILED)
      set_surface_busy(window, &window->project_presentation, false);
  }
  /* The Sidebar takes the keyboard from a Project that loses its process, and again when the Sidebar returns. */
  if (!takes_keyboard(window->selected) && (project == window->selected || (project->sidebar && state == SHELL_READY)))
    focus_sidebar(window, true);
  static const char *names[] = {"Starting", "Ready", "Closing", "Failed", "Dormant"};
  if (project->sidebar && project != shell.sidebar_process)
    SDL_Log("Shell Sidebar surface state: Window=%u %s connection=%u", window->id, names[state], project->connection);
  else SDL_Log("Shell state: %s Project=%u connection=%u", names[state], project->id,
               project->connection);
}

static void controls_geometry(ShellWindow *window) {
  int width = SDL_min(SDL_max(1, window->buffer_w - window->sidebar_w), (int)(138 * window->scale));
  int height = SDL_min(window->buffer_h, SDL_max(1, (int)(32 * window->scale)));
  RECT rect = {window->buffer_w - width, 0, window->buffer_w, height};
  if (memcmp(&rect, &window->controls, sizeof(rect))) {
    window->controls = rect;
    window->ui_dirty = true;
    SDL_Log("Shell controls: x=%ld y=%ld w=%ld h=%ld sidebar=%d", rect.left, rect.top,
            rect.right - rect.left, rect.bottom - rect.top, window->sidebar_w);
  }
}

/* ------------------------------------------------------------------------ */
/* Child process                                                            */

static size_t append_quoted_arg(char *out, const char *arg) {
  size_t n = 0;
  bool quote = arg[0] == '\0' || strpbrk(arg, " \t\n\v\"") != NULL;
  if (!quote) {
    size_t len = strlen(arg);
    memcpy(out, arg, len);
    return len;
  }
  out[n++] = '"';
  for (const char *p = arg;; p++) {
    size_t slashes = 0;
    while (*p == '\\') { slashes++; p++; }
    if (*p == '\0') {
      for (size_t i = 0; i < slashes * 2; i++) out[n++] = '\\';
      break;
    }
    if (*p == '"') {
      for (size_t i = 0; i < slashes * 2 + 1; i++) out[n++] = '\\';
    } else {
      for (size_t i = 0; i < slashes; i++) out[n++] = '\\';
    }
    out[n++] = *p;
  }
  out[n++] = '"';
  return n;
}

static wchar_t *build_child_command_line(ShellProject *project, const wchar_t *exe,
                                         const char *pipe_arg, int argc, char **argv) {
  int exe_len = WideCharToMultiByte(CP_UTF8, 0, exe, -1, NULL, 0, NULL, NULL);
  size_t capacity =
      (size_t)exe_len * 2 + strlen(pipe_arg) * 2 +
      (project->project_path ? strlen(project->project_path) * 2 : 0) + 128;
  for (int i = 2; i < argc; i++) capacity += strlen(argv[i]) * 2 + 4;
  char *exe_utf8 = malloc((size_t)exe_len);
  char *line = malloc(capacity);
  wchar_t *wide = NULL;
  if (exe_utf8 && line) {
    WideCharToMultiByte(CP_UTF8, 0, exe, -1, exe_utf8, exe_len, NULL, NULL);
    size_t n = append_quoted_arg(line, exe_utf8);
    if (!project->sidebar) {
      line[n++] = ' '; n += append_quoted_arg(line + n, ANVIL_PROJECT_ARG);
      line[n++] = ' ';
      n += append_quoted_arg(line + n, project->project_path);
    }
    line[n++] = ' ';
    n += append_quoted_arg(line + n, pipe_arg);
    if (project->sidebar) {
      line[n++] = ' ';
      n += append_quoted_arg(line + n, "--internal-sidebar");
    }
    if (project->restart_path) {
      line[n++] = ' ';
      n += append_quoted_arg(line + n, ANVIL_PROJECT_RESTART_ARG);
    }
    if (argc > 2) { line[n++] = ' '; n += append_quoted_arg(line + n, ANVIL_PROJECT_ARGUMENTS_ARG); }
    for (int i = 2; i < argc; i++) {
      line[n++] = ' ';
      n += append_quoted_arg(line + n, argv[i]);
    }
    line[n] = '\0';
    int wide_len = MultiByteToWideChar(CP_UTF8, 0, line, -1, NULL, 0);
    wide = wide_len > 0 ? malloc(sizeof(wchar_t) * (size_t)wide_len) : NULL;
    if (wide) MultiByteToWideChar(CP_UTF8, 0, line, -1, wide, wide_len);
  }
  free(exe_utf8);
  free(line);
  return wide;
}

struct ProjectLaunch {
  ShellProject *project;
  Uint32 connection;
  DWORD adopt_pid;
  uint64_t adopt_created;
  char pipe_name[128];
  wchar_t exe[MAX_PATH * 4];
  wchar_t *command_line;
  PROCESS_INFORMATION process;
  SDL_AtomicInt done;
  DWORD error;
  bool taken;
};

static int SDLCALL launch_thread(void *data) {
  ProjectLaunch *launch = data;
  ShellProject *project = launch->project;
  const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  const char *fault = SDL_getenv("ANVIL_SURFACE_FAULT_STARTUP");
  if (probe && !strcmp(probe, "1") && fault && !strcmp(fault, "selection-launch") &&
      project->id == 2) {
    SDL_Log("Shell paused the owned Project launch worker: Project=%u", project->id);
    SDL_Delay(7000);
  }
  if (launch->adopt_pid) {
    DWORD pid = launch->adopt_pid;
    AnvilAdoptionRecord record = {.pid = pid, .created = launch->adopt_created};
    HANDLE process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE, FALSE, pid);
    if (process && anvil_adoption_request(&record, launch->pipe_name, SHELL_ADOPTION_REQUEST_MS)) {
      launch->process = (PROCESS_INFORMATION){.hProcess = process, .dwProcessId = pid};
      SDL_Log("Shell foreground grant to Project pid=%lu allowed=%d", (unsigned long)pid,
              AllowSetForegroundWindow(pid) != 0);
      SDL_Log("Shell adopted Project pid=%lu path=%s", (unsigned long)pid, project->project_path);
      goto launched;
    }
    /* Never two runtimes for one Project. The Project saved when it lost its shell. */
    if (process && WaitForSingleObject(process, 0) == WAIT_TIMEOUT) {
      TerminateProcess(process, 1);
      WaitForSingleObject(process, 2000);
      SDL_Log("Shell ended a Project that did not accept adoption: pid=%lu", (unsigned long)pid);
    }
    if (process) CloseHandle(process);
    SDL_Log("Shell starts a new runtime instead of adopting pid=%lu", (unsigned long)pid);
  }
  STARTUPINFOW startup = {.cb = sizeof(startup)};
  if (!CreateProcessW(launch->exe, launch->command_line, NULL, NULL, FALSE, CREATE_SUSPENDED, NULL,
                      NULL, &startup, &launch->process)) {
    launch->error = GetLastError();
    SDL_Log("Shell process creation failed: Project=%u connection=%u error=%lu path=%s",
            project->id, launch->connection, (unsigned long)launch->error,
            project->project_path ? project->project_path : "Sidebar");
  } else {
    SDL_Log("Shell foreground grant to Project pid=%lu allowed=%d",
            (unsigned long)launch->process.dwProcessId,
            AllowSetForegroundWindow(launch->process.dwProcessId) != 0);
    ResumeThread(launch->process.hThread);
    SDL_Log("Shell started Project pid=%lu path=%s Project=%u connection=%u pipe=%s",
            (unsigned long)launch->process.dwProcessId,
            project->project_path ? project->project_path : "Sidebar (no Project)",
            project->id, launch->connection, launch->pipe_name);
  }
launched:
  SDL_SetAtomicInt(&launch->done, 1);
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_LAUNCHED;
  event.user.windowID = launch->connection;
  if (!SDL_PushEvent(&event))
    report_transport_failure(project, FAILURE_EVENT, "launch-notification", 0, 0);
  return 0;
}

static bool launch_child(ShellProject *project, int argc, char **argv, const char *pipe_name) {
  ProjectLaunch *launch = calloc(1, sizeof(*launch));
  if (!launch)
    return false;
  project->launch = launch;
  launch->project = retain_project(project);
  launch->connection = project->connection;
  /* Adoption is tried once. A later restart creates a process. */
  launch->adopt_pid = project->adopt_pid;
  launch->adopt_created = project->adopt_created;
  project->adopt_pid = 0;
  SDL_strlcpy(launch->pipe_name, pipe_name, sizeof(launch->pipe_name));
  DWORD exe_len = GetModuleFileNameW(NULL, launch->exe, (DWORD)SDL_arraysize(launch->exe));
  if (!exe_len || exe_len >= SDL_arraysize(launch->exe))
    goto failed;

  char pipe_arg[sizeof(ANVIL_SURFACE_PIPE_ARG) + 256];
  snprintf(pipe_arg, sizeof(pipe_arg), "%s%s", ANVIL_SURFACE_PIPE_ARG, pipe_name);
  launch->command_line = build_child_command_line(project, launch->exe, pipe_arg, argc, argv);
  if (!launch->command_line)
    goto failed;
  project->launcher = SDL_CreateThread(launch_thread, "anvil-shell-launch", launch);
  if (project->launcher)
    return true;
failed:
  SDL_Log("Shell launch setup failed: Project=%u connection=%u command_line=%d SDL=%s",
          project->id, project->connection, launch->command_line != NULL, SDL_GetError());
  project->launch = NULL;
  free(launch->command_line);
  release_project(launch->project);
  free(launch);
  return false;
}

/* ------------------------------------------------------------------------ */
/* Pipe threads                                                             */

static bool push_shell_event(ShellProject *project, int code, void *data, int value) {
  SDL_Event event;
  SDL_zero(event);
  event.type = shell.event_type;
  event.user.code = code;
  event.user.data1 = data;
  event.user.data2 = (void *)(intptr_t)value;
  event.user.windowID = project->connection;
  if (!take_fault(FAULT_EVENT) && SDL_PushEvent(&event))
    return true;
  if (code == SHELL_EVENT_MESSAGE) {
    ShellMessage *message = data;
    SDL_AddAtomicInt(&project->inbound_bytes, -(int)(sizeof(*message) + message->size));
    free_message(message);
  }
  SDL_Log("Shell event notification failed: Project=%u connection=%u event=%d SDL=%s",
          project->id, project->connection, code, SDL_GetError());
  report_transport_failure(project, FAILURE_EVENT, "event-notification", 0, 0);
  return false;
}

/* Compare reported paths without filesystem work on the event thread. */
static bool pane_project_path_equal(const char *a, const char *b) {
  size_t na = strlen(a), nb = strlen(b);
  while (na > 3 && (a[na - 1] == '/' || a[na - 1] == '\\')) na--;
  while (nb > 3 && (b[nb - 1] == '/' || b[nb - 1] == '\\')) nb--;
  if (na != nb) return false;
  for (size_t i = 0; i < na; i++) {
    unsigned char ca = a[i] == '\\' ? '/' : (unsigned char)a[i];
    unsigned char cb = b[i] == '\\' ? '/' : (unsigned char)b[i];
    if (SDL_tolower(ca) != SDL_tolower(cb)) return false;
  }
  return true;
}

static bool valid_terminal_id(const char *id) {
  for (int i = 0; i < ANVIL_SURFACE_TERMINAL_ID_LEN; i++)
    if (!strchr("0123456789abcdef", id[i]) || !id[i]) return false;
  return true;
}

static bool valid_project_message(uint16_t type, const void *payload, uint32_t size) {
  switch (type) {
  case ANVIL_SURFACE_MSG_SIDEBAR_SURFACE: {
    if (size < sizeof(AnvilSidebarSurfacePacket)) return false;
    const AnvilSidebarSurfacePacket *packet = payload;
    if (!packet->window_id || packet->type == ANVIL_SURFACE_MSG_SIDEBAR_SURFACE) return false;
    switch (packet->type) {
    case ANVIL_SURFACE_MSG_FRAME: case ANVIL_SURFACE_MSG_CURSOR: case ANVIL_SURFACE_MSG_HIT_TEST:
    case ANVIL_SURFACE_MSG_SELECT_PROJECT: case ANVIL_SURFACE_MSG_UNLOAD_PROJECT:
    case ANVIL_SURFACE_MSG_MOVE_PROJECT: case ANVIL_SURFACE_MSG_SELECT_TERMINAL: case ANVIL_SURFACE_MSG_OPEN_PROJECT_WINDOW:
    case ANVIL_SURFACE_MSG_REORDER_PROJECT: case ANVIL_SURFACE_MSG_SIDEBAR_PEEK:
    case ANVIL_SURFACE_MSG_PANE_REQUEST: case ANVIL_SURFACE_MSG_SIDEBAR_QUERY: case ANVIL_SURFACE_MSG_SIDEBAR_REFRESH:
    case ANVIL_SURFACE_MSG_TEXT_INPUT: case ANVIL_SURFACE_MSG_TITLE: case ANVIL_SURFACE_MSG_SIDEBAR_FOCUS:
    case ANVIL_SURFACE_MSG_VISIBLE: case ANVIL_SURFACE_MSG_SET_BOUNDS: case ANVIL_SURFACE_MSG_BORDERED:
      return valid_project_message(packet->type, packet + 1, size - sizeof(*packet));
    default: return false;
    }
  }
  case ANVIL_SURFACE_MSG_FRAME: {
    if (size != sizeof(AnvilSurfaceFrame))
      return false;
    const AnvilSurfaceFrame *frame = payload;
    return frame->generation && frame->configuration && frame->width > 0 && frame->height > 0 &&
           frame->width <= 32768 && frame->height <= 32768 && frame->name[0] &&
           memchr(frame->name, 0, sizeof(frame->name)) &&
           (frame->kind == ANVIL_SURFACE_FRAME_D3D11 ||
            frame->kind == ANVIL_SURFACE_FRAME_SHARED_MEMORY);
  }
  case ANVIL_SURFACE_MSG_TIMING_CAPTURE:
    return size >= 1 && size < 32700 && !((const char *)payload)[size - 1] &&
           !memchr(payload, 0, size - 1);
  case ANVIL_SURFACE_MSG_CURSOR:
  case ANVIL_SURFACE_MSG_SIDEBAR_FOCUS:
  case ANVIL_SURFACE_MSG_WINDOW_MODE:
  case ANVIL_SURFACE_MSG_BORDERED:
  case ANVIL_SURFACE_MSG_VISIBLE:
  case ANVIL_SURFACE_MSG_FLASH:
  case ANVIL_SURFACE_MSG_CLOSE_DECISION:
  case ANVIL_SURFACE_MSG_PONG:
    return size == sizeof(AnvilSurfaceInt);
  case ANVIL_SURFACE_MSG_TERMINAL_QUIT_QUERY:
    return size == 0;
  case ANVIL_SURFACE_MSG_FILE_DRAG:
    return anvil_file_drag_list_valid(payload, size);
  case ANVIL_SURFACE_MSG_TERMINAL_QUIT_CHOICE:
    return size == sizeof(AnvilSurfaceInt) &&
      (((const AnvilSurfaceInt *)payload)->value == ANVIL_SURFACE_TERMINAL_QUIT_KEEP ||
       ((const AnvilSurfaceInt *)payload)->value == ANVIL_SURFACE_TERMINAL_QUIT_END);
  case ANVIL_SURFACE_MSG_NEW_WINDOW:
  case ANVIL_SURFACE_MSG_OPEN_PROJECT_PICKER:
    return size == sizeof(uint32_t) && *(const uint32_t *)payload != 0;
  case ANVIL_SURFACE_MSG_MOVE_PROJECT:
    return size == sizeof(AnvilSurfaceMoveProject) && ((const AnvilSurfaceMoveProject *)payload)->project_id;
  case ANVIL_SURFACE_MSG_REORDER_PROJECT:
    return size == sizeof(AnvilSurfaceReorderProject) && ((const AnvilSurfaceReorderProject *)payload)->after <= 1;
  case ANVIL_SURFACE_MSG_SIDEBAR_PEEK: {
    const AnvilSurfacePeek *peek = payload;
    return size == sizeof(AnvilSurfacePeek) && (peek->commit == 0 || peek->commit == 1) && peek->direction >= -1 &&
           peek->direction <= 1;
  }
  case ANVIL_SURFACE_MSG_OPEN_PROJECT_WINDOW:
    return size > sizeof(uint32_t) + 1 && size < 32768 && *(const uint32_t *)payload &&
           ((const char *)payload)[size - 1] == 0 &&
           !memchr((const char *)payload + sizeof(uint32_t), 0, size - sizeof(uint32_t) - 1);
  case ANVIL_SURFACE_MSG_SIDEBAR_QUERY:
    return size == sizeof(AnvilSurfaceInt) && ((const AnvilSurfaceInt *)payload)->value >= 0 &&
           ((const AnvilSurfaceInt *)payload)->value <=
               ANVIL_SIDEBAR_PROJECT_LIMIT * (ANVIL_SIDEBAR_TERMINAL_LIMIT + 1);
  case ANVIL_SURFACE_MSG_SIDEBAR_SOURCE: {
    if (size < sizeof(AnvilSurfaceSidebarSource) + 4)
      return false;
    uint32_t directory_size = ((const AnvilSurfaceSidebarSource *)payload)->userdir_size;
    const char *text = (const char *)payload + sizeof(AnvilSurfaceSidebarSource);
    uint32_t bytes = size - sizeof(AnvilSurfaceSidebarSource);
    return directory_size > 1 && directory_size < 32768 && directory_size < bytes - 1 &&
           !text[directory_size - 1] && !memchr(text, 0, directory_size - 1) && !text[bytes - 1] &&
           !memchr(text + directory_size, 0, bytes - directory_size - 1);
  }
  case ANVIL_SURFACE_MSG_TEXT_INPUT:
    return size == sizeof(AnvilSurfaceTextInput);
  case ANVIL_SURFACE_MSG_TERMINAL_PREPARATION:
    return size == sizeof(AnvilSurfaceInt) &&
      !(((const AnvilSurfaceInt *)payload)->value & ~ANVIL_PREPARED_ALL);
  case ANVIL_SURFACE_MSG_CLEAR_IME:
    return size == sizeof(uint64_t);
  case ANVIL_SURFACE_MSG_HIT_TEST:
    return size == sizeof(AnvilSurfaceHitTest);
  case ANVIL_SURFACE_MSG_SHELL_COLORS:
    return size == sizeof(AnvilSurfaceShellColors);
  case ANVIL_SURFACE_MSG_SET_BOUNDS:
    return size == sizeof(AnvilSurfaceBounds);
  case ANVIL_SURFACE_MSG_OPACITY:
    return size == sizeof(float);
  case ANVIL_SURFACE_MSG_ZOOM_SAVED:
    return size == sizeof(AnvilSurfaceZoom);
  case ANVIL_SURFACE_MSG_SIMPLE_MODE_SAVED:
    return size == sizeof(AnvilSurfaceInt);
  case ANVIL_SURFACE_MSG_RAISE:
  case ANVIL_SURFACE_MSG_SIDEBAR_REFRESH:
  case ANVIL_SURFACE_MSG_EXIT_INTENT:
  case ANVIL_SURFACE_MSG_HAND_OFF:
  case ANVIL_SURFACE_MSG_RESTART:
  case ANVIL_SURFACE_MSG_COLOR_THEME_SAVED:
  case ANVIL_SURFACE_MSG_TOGGLE_SIDEBAR:
  case ANVIL_SURFACE_MSG_TOGGLE_ALT_NAVIGATION:
  case ANVIL_SURFACE_MSG_CLOSE_CURRENT_WINDOW:
  case ANVIL_SURFACE_MSG_CLOSE_ALL_WINDOWS:
  case ANVIL_SURFACE_MSG_RESTART_ALL_WINDOWS:
  case ANVIL_SURFACE_MSG_REOPEN_CLOSED_WINDOW:
  case ANVIL_SURFACE_MSG_RUNTIME_READY:
    return size == 0;
  case ANVIL_SURFACE_MSG_TITLE:
    return !memchr(payload, 0, size);
  case ANVIL_SURFACE_MSG_COLOR_THEME_PREVIEW:
    return size >= 1 && ((const char *)payload)[size - 1] == 0 && !memchr(payload, 0, size - 1);
  case ANVIL_SURFACE_MSG_SELECT_PROJECT:
  case ANVIL_SURFACE_MSG_UNLOAD_PROJECT:
  case ANVIL_SURFACE_MSG_LOAD_PROJECT:
    return size > 1 && size < 32768 && ((const char *)payload)[size - 1] == 0 &&
           !memchr(payload, 0, size - 1);
  case ANVIL_SURFACE_MSG_DIALOG:
    return size >= sizeof(AnvilSurfaceDialog);
  case ANVIL_SURFACE_MSG_PANES:
    return size > sizeof(AnvilSurfacePaneReport) && size <= sizeof(AnvilSurfacePaneReport) + ANVIL_SURFACE_PANES_MAX &&
           !((const char *)payload)[size - 1] &&
           !memchr((const char *)payload + sizeof(AnvilSurfacePaneReport), 0, size - sizeof(AnvilSurfacePaneReport) - 1);
  case ANVIL_SURFACE_MSG_PANE_REQUEST:
    return anvil_surface_pane_request_valid(payload, size);
  case ANVIL_SURFACE_MSG_SELECT_TERMINAL: {
    const char *text = payload;
    uint32_t path = ANVIL_SURFACE_TERMINAL_ID_LEN + 1;
    return size > path + 1 && size - path < 32768 && valid_terminal_id(text) && !text[path - 1] &&
           !text[size - 1] && !memchr(text + path, 0, size - path - 1);
  }
  default:
    return false;
  }
}

static bool wait_for_child_connection(ShellProject *project) {
  HANDLE connect_event = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!connect_event) {
    SDL_Log("Shell pipe connect failed: Project=%u connection=%u stage=event error=%lu",
            project->id, project->connection, (unsigned long)GetLastError());
    return false;
  }
  bool connected = false;
  for (;;) {
    OVERLAPPED overlapped;
    ZeroMemory(&overlapped, sizeof(overlapped));
    overlapped.hEvent = connect_event;
    ResetEvent(connect_event);
    DWORD error =
        ConnectNamedPipe(project->pipe.handle, &overlapped) ? ERROR_PIPE_CONNECTED : GetLastError();
    if (error == ERROR_IO_PENDING) {
      HANDLE waits[3] = {connect_event, project->process.hProcess, project->pipe.stop_event};
      DWORD done = 0;
      DWORD waited = WaitForMultipleObjects(3, waits, FALSE, SHELL_CONNECT_TIMEOUT_MS);
      if (waited != WAIT_OBJECT_0) {
        DWORD wait_error = waited == WAIT_FAILED ? GetLastError() : ERROR_SUCCESS;
        SDL_Log("Shell pipe connect wait ended: Project=%u connection=%u pid=%lu wait=%lu error=%lu timeout_ms=%u "
                "cause=%s", project->id, project->connection, (unsigned long)project->process.dwProcessId,
                (unsigned long)waited, (unsigned long)wait_error, SHELL_CONNECT_TIMEOUT_MS,
                waited == WAIT_OBJECT_0 + 1 ? "process-exited" : waited == WAIT_OBJECT_0 + 2 ? "cancelled"
                : waited == WAIT_TIMEOUT ? "timeout" : "wait-failed");
        CancelIoEx(project->pipe.handle, &overlapped);
        GetOverlappedResult(project->pipe.handle, &overlapped, &done, TRUE);
        break;
      }
      error = GetOverlappedResult(project->pipe.handle, &overlapped, &done, FALSE)
                  ? ERROR_PIPE_CONNECTED
                  : GetLastError();
    }
    if (error != ERROR_PIPE_CONNECTED) {
      SDL_Log("Shell pipe connect failed: Project=%u connection=%u stage=connect error=%lu",
              project->id, project->connection, (unsigned long)error);
      break;
    }
    /* Only the process this shell started may drive its window. */
    ULONG client = 0;
    if (GetNamedPipeClientProcessId(project->pipe.handle, &client) &&
        client == project->process.dwProcessId) {
      connected = true;
      break;
    }
    SDL_Log("Anvil shell rejected a pipe client with pid %lu: Project=%u connection=%u expected_pid=%lu",
            (unsigned long)client, project->id, project->connection, (unsigned long)project->process.dwProcessId);
    DisconnectNamedPipe(project->pipe.handle);
  }
  CloseHandle(connect_event);
  return connected;
}

static int reader_loop(void *data) {
  ShellProject *project = data;
  uint8_t *payload = malloc(ANVIL_SURFACE_MAX_PAYLOAD);
  AnvilIPCHeader header = {0};
  if (!payload) {
    report_transport_failure(project, FAILURE_ALLOC, "read-buffer", 0, ANVIL_SURFACE_MAX_PAYLOAD);
    goto disconnected;
  }
  if (!wait_for_child_connection(project)) goto disconnected;
  if (!anvil_ipc_pipe_read(&project->pipe, &header, payload, ANVIL_SURFACE_MAX_PAYLOAD)) {
    SDL_Log("Shell handshake read failed: Project=%u connection=%u pid=%lu error=%lu",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, (unsigned long)GetLastError());
    goto disconnected;
  }
  if (header.type != ANVIL_SURFACE_MSG_HELLO || header.size != sizeof(AnvilSurfaceHello) ||
      ((AnvilSurfaceHello *)payload)->pid != project->process.dwProcessId) {
    SDL_Log("Shell handshake rejected: Project=%u connection=%u expected_pid=%lu type=%u bytes=%u reported_pid=%lu",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, header.type, header.size,
            header.size == sizeof(AnvilSurfaceHello) ? (unsigned long)((AnvilSurfaceHello *)payload)->pid : 0ul);
    goto disconnected;
  }
  {
    SDL_Log("Shell handshake accepted: Project=%u connection=%u pid=%lu handle=%p",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, (void *)project->pipe.handle);
    push_shell_event(project, SHELL_EVENT_CONNECTED, NULL, 0);
    for (;;) {
      if (!anvil_ipc_pipe_read(&project->pipe, &header, payload, ANVIL_SURFACE_MAX_PAYLOAD)) {
        SDL_Log("Shell pipe read ended: Project=%u connection=%u pid=%lu error=%lu",
                project->id, project->connection, (unsigned long)project->process.dwProcessId, (unsigned long)GetLastError());
        break;
      }
      if (!valid_project_message(header.type, payload, header.size) ||
          (header.type == ANVIL_SURFACE_MSG_SIDEBAR_SURFACE && !project->sidebar)) {
        SDL_Log("Shell rejected pipe message: Project=%u connection=%u pid=%lu Sidebar=%d type=%u bytes=%lu",
                project->id, project->connection, (unsigned long)project->process.dwProcessId,
                project->sidebar, header.type, (unsigned long)header.size);
        report_transport_failure(project, FAILURE_PACKET, "packet-validation", header.type, header.size);
        break;
      }
      if (header.type == ANVIL_SURFACE_MSG_FRAME) {
        anvil_timing_note("frame-received", ((AnvilSurfaceFrame *)payload)->generation, project->id, 0);
        SDL_LockMutex(project->lock);
        memcpy(&project->latest_frame, payload, sizeof(AnvilSurfaceFrame));
        bool notify = !project->frame_pending;
        project->frame_pending = true;
        SDL_BroadcastCondition(project->frame_cond);
        SDL_UnlockMutex(project->lock);
        if (notify)
          push_shell_event(project, SHELL_EVENT_FRAME, NULL, 0);
        continue;
      }
      if (header.type == ANVIL_SURFACE_MSG_SIDEBAR_SURFACE) {
        const AnvilSidebarSurfacePacket *packet = (const void *)payload;
        if (packet->type == ANVIL_SURFACE_MSG_FRAME)
          anvil_timing_note("sidebar-frame-received", ((const AnvilSurfaceFrame *)(packet + 1))->generation,
                            packet->window_id, 1);
      }
      ShellMessage *message =
          take_fault(FAULT_ALLOC) ? NULL : malloc(sizeof(ShellMessage) + header.size);
      if (!message) {
        report_transport_failure(project, FAILURE_ALLOC, "inbound-message", header.type, header.size);
        break;
      }
      message->next = NULL;
      message->owner = retain_project(project);
      message->type = header.type;
      message->size = header.size;
      memcpy(message->payload, payload, header.size);
      int bytes = (int)(sizeof(*message) + header.size);
      if ((size_t)SDL_AddAtomicInt(&project->inbound_bytes, bytes) + bytes >
          SHELL_WRITE_QUEUE_LIMIT) {
        SDL_AddAtomicInt(&project->inbound_bytes, -bytes);
        free_message(message);
        report_transport_failure(project, FAILURE_OVERFLOW, "inbound-queue", header.type, header.size);
        break;
      }
      if (!push_shell_event(project, SHELL_EVENT_MESSAGE, message, 0))
        break;
    }
  }
disconnected:
  free(payload);

  push_shell_event(project, SHELL_EVENT_DISCONNECTED, NULL, 0);
  /* A broken pipe ends transport, not process ownership. Only runtime teardown
   * may stop this wait before the Project exits. */
  HANDLE waits[] = {project->process.hProcess, project->exit_wait_stop};
  DWORD waited = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
  if (waited == WAIT_FAILED)
    SDL_Log("Shell process exit wait failed: Project=%u connection=%u pid=%lu error=%lu",
            project->id, project->connection, (unsigned long)project->process.dwProcessId, (unsigned long)GetLastError());
  if (WaitForSingleObject(project->process.hProcess, 0) == WAIT_OBJECT_0) {
    DWORD exit_code = 1;
    GetExitCodeProcess(project->process.hProcess, &exit_code);
    push_shell_event(project, SHELL_EVENT_EXITED, NULL, (int)exit_code);
  }
  SDL_SetAtomicInt(&project->reader_done, 1);
  return 0;
}

static int writer_loop(void *data) {
  ShellProject *project = data;
  for (;;) {
    SDL_LockMutex(project->lock);
    while (!project->queue_head && !project->writer_stop)
      SDL_WaitCondition(project->queue_cond, project->lock);
    if (project->writer_stop) {
      SDL_UnlockMutex(project->lock);
      SDL_SetAtomicInt(&project->writer_done, 1);
      return 0;
    }
    ShellMessage *message = project->queue_head;
    project->queue_head = message->next;
    if (!project->queue_head)
      project->queue_tail = NULL;
    project->queue_bytes -= sizeof(*message) + message->size;
    SDL_UnlockMutex(project->lock);
    if (take_fault(FAULT_BLOCK_WRITE))
      WaitForSingleObject(project->pipe.stop_event, INFINITE);
    bool injected = take_fault(FAULT_WRITE);
    bool written =
        !injected && anvil_ipc_pipe_write(&project->pipe, message->type,
                                                         message->payload, message->size, NULL, 0);
    if (!written) {
      DWORD error = injected ? ERROR_SUCCESS : GetLastError();
      SDL_Log("Shell pipe write ended: Project=%u connection=%u pid=%lu type=%u bytes=%u error=%lu injected=%d",
              project->id, project->connection, (unsigned long)project->process.dwProcessId,
              message->type, message->size, (unsigned long)error, injected);
    }
    free(message);
    if (!written) {
      push_shell_event(project, SHELL_EVENT_DISCONNECTED, NULL, 0);
      SDL_SetAtomicInt(&project->writer_done, 1);
      return 1;
    }
  }
  return 0;
}

static int SDLCALL reader_thread(void *data) {
  int result = reader_loop(data);
  release_project(data);
  return result;
}

static int SDLCALL writer_thread(void *data) {
  int result = writer_loop(data);
  release_project(data);
  return result;
}

static SDL_Thread *start_transport_thread(SDL_ThreadFunction function, const char *name,
                                          ShellProject *project) {
  retain_project(project);
  SDL_Thread *thread = SDL_CreateThread(function, name, project);
  if (!thread)
    SDL_Log("Shell transport thread creation failed: Project=%u connection=%u thread=%s SDL=%s",
            project->id, project->connection, name, SDL_GetError());
  if (!thread)
    release_project(project);
  return thread;
}

/* Main-thread sends never block on the pipe. A hung surface process can not
 * stall the shell window. Queue failure ends the connection, not just one key. */
static void shell_send(ShellProject *project, uint16_t type, const void *payload, uint32_t size,
                       const void *tail, uint32_t tail_size) {
  uint32_t window_id = project->window_id;
  uint32_t prefix = project->sidebar && project != shell.sidebar_process ? sizeof(AnvilSidebarSurfacePacket) : 0;
  uint16_t inner_type = type;
  if (prefix) {
    project = shell.sidebar_process;
    if (!project) return;
    type = ANVIL_SURFACE_MSG_SIDEBAR_SURFACE;
  }
  if (!project->connected)
    return;
  uint32_t total = size + tail_size + prefix;
  if (total > ANVIL_SURFACE_MAX_PAYLOAD) {
    SDL_Log("Shell outbound packet rejected: Project=%u connection=%u type=%u inner_type=%u bytes=%u limit=%u",
            project->id, project->connection, type, inner_type, total, ANVIL_SURFACE_MAX_PAYLOAD);
    fail_connection(project, "outbound packet too large");
    return;
  }
  ShellMessage *message = malloc(sizeof(ShellMessage) + total);
  if (!message) {
    SDL_Log("Shell outbound allocation failed: Project=%u connection=%u type=%u bytes=%u",
            project->id, project->connection, type, total);
    fail_connection(project, "outbound allocation failed");
    return;
  }
  message->next = NULL;
  message->owner = NULL;
  message->type = type;
  message->size = total;
  if (prefix) *(AnvilSidebarSurfacePacket *)message->payload = (AnvilSidebarSurfacePacket){window_id, inner_type};
  if (size) memcpy(message->payload + prefix, payload, size);
  if (tail_size) memcpy(message->payload + prefix + size, tail, tail_size);

  SDL_LockMutex(project->lock);
  ShellMessage *previous = project->queue_tail;
  bool replace = previous && previous->type == type && previous->size == total &&
    type == ANVIL_SURFACE_MSG_CONFIGURE;
  if (previous && previous->type == ANVIL_SURFACE_MSG_INPUT && type == ANVIL_SURFACE_MSG_INPUT &&
      previous->size == total && total == sizeof(AnvilSurfaceInput)) {
    AnvilSurfaceInput *old = (AnvilSurfaceInput *)previous->payload;
    AnvilSurfaceInput *next = (AnvilSurfaceInput *)message->payload;
    if (old->configuration == next->configuration && old->event.type == SDL_EVENT_MOUSE_MOTION &&
        next->event.type == SDL_EVENT_MOUSE_MOTION) {
      next->event.motion.xrel += old->event.motion.xrel;
      next->event.motion.yrel += old->event.motion.yrel;
      replace = true;
    }
  }
  if (replace) {
    memcpy(previous->payload, message->payload, total);
    SDL_UnlockMutex(project->lock);
    free(message);
    return;
  }
  if (project->queue_bytes + sizeof(*message) + total > SHELL_WRITE_QUEUE_LIMIT) {
    size_t queued = project->queue_bytes;
    SDL_UnlockMutex(project->lock);
    SDL_Log("Shell outbound queue overflow: Project=%u connection=%u type=%u bytes=%u queued=%llu limit=%u",
            project->id, project->connection, type, total, (unsigned long long)queued, SHELL_WRITE_QUEUE_LIMIT);
    free(message);
    fail_connection(project, "outbound queue overflow");
    return;
  }
  if (project->queue_tail)
    project->queue_tail->next = message;
  else
    project->queue_head = message;
  project->queue_tail = message;
  project->queue_bytes += sizeof(*message) + total;
  SDL_SignalCondition(project->queue_cond);
  SDL_UnlockMutex(project->lock);
}

static void shell_send_int(ShellProject *project, uint16_t type, int value) {
  if (type == ANVIL_SURFACE_MSG_FOCUS)
    SDL_Log("Shell focus send: Window=%u Project=%u Sidebar=%d connection=%u connected=%d focused=%d",
            project->window_id, project->id, project->sidebar, project->connection, project->connected, value);
  AnvilSurfaceInt message = { value };
  shell_send(project, type, &message, sizeof(message), NULL, 0);
}

/* ------------------------------------------------------------------------ */
/* Layout and configuration                                                 */

/* Sets the Window's Sidebar widths from the shared width and the Window's slide. Returns whether they changed. */
static bool layout_sidebar(ShellWindow *window) {
  int full = window->sidebar ? (int)(shell.sidebar_points * window->scale + 0.5f) : 0;
  int shown = (int)(full * window->sidebar_open + 0.5f);
  bool changed = full != window->sidebar_full_w || shown != window->sidebar_w;
  window->sidebar_full_w = full;
  window->sidebar_w = shown;
  return changed;
}

static void update_scale(ShellWindow *window) {
  float previous = window->scale;
  float reported = SDL_GetWindowDisplayScale(window->window);
  window->scale = anvil_display_scale(window->window, previous);
  if (window->scale != previous || reported != window->scale) {
    SDL_Log("Shell display scale: Window=%u reported=%g previous=%g applied=%g",
            window->id, reported, previous, window->scale);
  }
  layout_sidebar(window);
}

static AnvilSurfaceWindowMode current_window_mode(ShellWindow *window) {
  SDL_WindowFlags flags = SDL_GetWindowFlags(window->window);
  if (flags & SDL_WINDOW_FULLSCREEN) return ANVIL_SURFACE_WINDOW_FULLSCREEN;
  if (flags & SDL_WINDOW_MINIMIZED) return ANVIL_SURFACE_WINDOW_MINIMIZED;
  if (flags & SDL_WINDOW_MAXIMIZED) return ANVIL_SURFACE_WINDOW_MAXIMIZED;
  return ANVIL_SURFACE_WINDOW_NORMAL;
}

static float current_refresh_rate(ShellWindow *window) {
  SDL_DisplayID display = SDL_GetDisplayForWindow(window->window);
  const SDL_DisplayMode *mode = display ? SDL_GetCurrentDisplayMode(display) : NULL;
  if (!mode || mode->refresh_rate <= 0) mode = display ? SDL_GetDesktopDisplayMode(display) : NULL;
  return mode && mode->refresh_rate > 0 ? mode->refresh_rate : 0.0f;
}

/* Inside the Win32 sizing loop SDL's cached size can trail the real client
 * rect by one message, so read the HWND directly. */
static void client_pixel_size(ShellWindow *window, int *width, int *height) {
  RECT rect = { 0 };
  GetClientRect(window->hwnd, &rect);
  *width = (int)(rect.right - rect.left);
  *height = (int)(rect.bottom - rect.top);
}

static void send_configure(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (window->sidebar_client && project == window->selected && shell.sidebar_process)
    send_configure(window->sidebar_client);
  /* The Peek's target follows the Selected Project's geometry. */
  if (project == window->selected && window->peek && window->peek != project) send_configure(window->peek);
  if (!project->connected)
    return;
  AnvilSurfaceConfigure config = project->last_config;
  config.pane_request = project->pane_request;
  config.window_id = window->id;
  config.window_mode = current_window_mode(window);
  config.live_resize = window->live_resize;
  config.render_enabled = (project == window->selected || project == window->peek ||
                           (project->sidebar && window->sidebar_w > 0)) &&
                          IsWindowVisible(window->hwnd) && !IsIconic(window->hwnd);
  config.peek_pane = project->sidebar ? 0 : project->peek_pane;
  if (config.window_mode != ANVIL_SURFACE_WINDOW_MINIMIZED) {
    /* A minimized window keeps the last surface size. */
    int pixel_w = 0, pixel_h = 0;
    client_pixel_size(window, &pixel_w, &pixel_h);
    config.pixel_w = SDL_max(1, pixel_w);
    config.pixel_h = SDL_max(1, pixel_h);
    RECT rect;
    if (GetWindowRect(window->hwnd, &rect)) {
      config.window_x = rect.left;
      config.window_y = rect.top;
      config.window_w = rect.right - rect.left;
      config.window_h = rect.bottom - rect.top;
    }
  } else if (project->last_config.window_id != window->id) {
    /* A newly assigned surface has no prior geometry in this minimized Window. Use the restored bounds. */
    config.pixel_w = SDL_max(1, window->buffer_w);
    config.pixel_h = SDL_max(1, window->buffer_h);
    WINDOWPLACEMENT placement = {.length = sizeof(placement)};
    if (GetWindowPlacement(window->hwnd, &placement)) {
      RECT bounds = placement.rcNormalPosition;
      config.window_x = bounds.left;
      config.window_y = bounds.top;
      config.window_w = bounds.right - bounds.left;
      config.window_h = bounds.bottom - bounds.top;
    }
  }
  config.display_scale = window->scale;
  config.origin_x = 0;
  config.origin_y = 0;
  /* Both surfaces cover the whole client area. A Project lays out its UI right of content_x; the Sidebar lays out
   * its strip left of it and draws only popups beyond it. */
  /* A docked Sidebar keeps its space in the Project during its whole slide. It slides over the Project's backdrop. */
  bool docked = !window->sidebar_floating && (window->sidebar_sliding || sidebar_shown(window));
  int project_x = docked ? window->sidebar_full_w : 0;
  config.content_x = SDL_min(project->sidebar ? window->sidebar_full_w : project_x, SDL_max(0, config.pixel_w - 1));
  /* A Window without a Project has no process to draw its wallpaper, so its Sidebar draws it. */
  config.backdrop = project->sidebar && window->selected == window->empty;
  config.terminal_preparation = project->preparation_allowed;
  config.refresh_hz = current_refresh_rate(window);
  typedef UINT(WINAPI * DpiForWindow)(HWND);
  typedef int(WINAPI * MetricForDpi)(int, UINT);
  HMODULE user32 = GetModuleHandleW(L"user32.dll");
  DpiForWindow dpi_for_window = (DpiForWindow)GetProcAddress(user32, "GetDpiForWindow");
  MetricForDpi metric = (MetricForDpi)GetProcAddress(user32, "GetSystemMetricsForDpi");
  UINT dpi = dpi_for_window ? dpi_for_window(window->hwnd) : 96;
  config.button_width = metric ? metric(SM_CXSIZE, dpi) : GetSystemMetrics(SM_CXSIZE);
  config.title_height = metric ? metric(SM_CYSIZE, dpi) : GetSystemMetrics(SM_CYSIZE);
  config.resize_border =
      metric ? metric(SM_CXSIZEFRAME, dpi) + metric(SM_CXPADDEDBORDER, dpi)
             : GetSystemMetrics(SM_CXSIZEFRAME) + GetSystemMetrics(SM_CXPADDEDBORDER);
  controls_geometry(window);
  config.controls_x = SDL_max(0, window->controls.left);
  config.controls_y = 0;
  config.controls_w = window->controls.right - window->controls.left;
  config.controls_h = window->controls.bottom;
  if (project->sidebar && config.render_enabled != project->last_config.render_enabled)
    SDL_Log("Shell Sidebar rendering enabled=%u Window=%u", config.render_enabled, window->id);
  if (project->sidebar)
    config.controls_x = config.controls_y = config.controls_w = config.controls_h = 0;
  if (memcmp(&config, &project->last_config, sizeof(config)) == 0 && project->last_config.pixel_w &&
      !project->repaint)
    return;
  if (!config.configuration || project->repaint || anvil_surface_layout_changed(&project->last_config, &config)) {
    project->repaint = false;
    config.configuration++;
    if (project == window->selected)
      SDL_ClearComposition(window->window);
    project->hit = (AnvilSurfaceHitTest){0};
  }
  /* A Project that starts hidden draws nothing. Its first-frame deadline starts when the shell shows it. */
  if (config.render_enabled && !project->last_config.render_enabled && project->state == SHELL_STARTING &&
      project->startup_timer)
    SetTimer(project->sidebar ? shell.service_hwnd : window->hwnd, project->startup_timer, SHELL_CONNECT_TIMEOUT_MS,
             NULL);
  project->last_config = config;
  if (!config.render_enabled && project == window->selected)
    set_surface_busy(window, &window->project_presentation, false);
  if (!config.render_enabled && project == window->peek)
    set_surface_busy(window, &window->peek_presentation, false);
  if (!config.render_enabled && project->sidebar)
    set_surface_busy(window, &window->sidebar_presentation, false);
  shell_send(project, ANVIL_SURFACE_MSG_CONFIGURE, &config, sizeof(config), NULL, 0);
}

static void update_preparation_grants(void) {
  for (ShellProject *item = shell.projects; item; item = item->next) {
    uint32_t allowed = anvil_prepared_projects_contains(&shell.prepared_projects, item->id)
      ? item->preparation_eligible : 0;
    if (allowed == item->preparation_allowed) continue;
    item->preparation_allowed = allowed;
    SDL_Log("Shell Terminal preparation: Project=%u eligible=%u allowed=%u", item->id,
            item->preparation_eligible, allowed);
    send_configure(item);
  }
}

static void visit_prepared_project(ShellProject *project) {
  if (!project->preparation_eligible || project->sidebar || project->unloading) return;
  anvil_prepared_projects_visit(&shell.prepared_projects, project->id);
  update_preparation_grants();
}

/* ------------------------------------------------------------------------ */
/* Rendering                                                                */

static bool create_backbuffer_view(ShellWindow *window) {
  HRESULT hr = window->swapchain->lpVtbl->GetBuffer(window->swapchain, 0, &IID_ID3D11Texture2D,
                                                  (void **)&window->backbuffer);
  if (SUCCEEDED(hr)) {
    hr = window->device->lpVtbl->CreateRenderTargetView(window->device, (ID3D11Resource *)window->backbuffer,
                                                      NULL, &window->rtv);
  }
  return SUCCEEDED(hr);
}

static bool init_d3d11(ShellWindow *window) {
  D3D_FEATURE_LEVEL levels[] = {
    D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0,
  };
  UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, flags, levels,
                                 (UINT)SDL_arraysize(levels), D3D11_SDK_VERSION,
                                 &window->device, NULL, &window->context);
  if (FAILED(hr)) {
    hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, flags, levels,
                           (UINT)SDL_arraysize(levels), D3D11_SDK_VERSION,
                           &window->device, NULL, &window->context);
  }
  if (FAILED(hr)) return false;
  hr = window->device->lpVtbl->QueryInterface(window->device, &IID_ID3D11Device1, (void **)&window->device1);
  if (FAILED(hr)) return false;

  IDXGIDevice1 *dxgi_device = NULL;
  IDXGIAdapter *adapter = NULL;
  IDXGIFactory2 *factory = NULL;
  hr = window->device->lpVtbl->QueryInterface(window->device, &IID_IDXGIDevice1, (void **)&dxgi_device);
  if (SUCCEEDED(hr)) {
    hr = dxgi_device->lpVtbl->GetAdapter(dxgi_device, &adapter);
  }
  if (SUCCEEDED(hr)) hr = adapter->lpVtbl->GetParent(adapter, &IID_IDXGIFactory2, (void **)&factory);

  HWND hwnd = window->hwnd;
  int pixel_w = 0, pixel_h = 0;
  client_pixel_size(window, &pixel_w, &pixel_h);
  if (SUCCEEDED(hr) && hwnd) {
    DXGI_SWAP_CHAIN_DESC1 desc;
    ZeroMemory(&desc, sizeof(desc));
    desc.Width = (UINT)SDL_max(1, pixel_w);
    desc.Height = (UINT)SDL_max(1, pixel_h);
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_NONE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    desc.AlphaMode = DXGI_ALPHA_MODE_UNSPECIFIED;
    desc.Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
    hr = factory->lpVtbl->CreateSwapChainForHwnd(factory, (IUnknown *)window->device, hwnd, &desc,
                                                 NULL, NULL, &window->swapchain);
    if (SUCCEEDED(hr)) {
      IDXGISwapChain2 *paced = NULL;
      hr = window->swapchain->lpVtbl->QueryInterface(window->swapchain, &IID_IDXGISwapChain2, (void **)&paced);
      if (SUCCEEDED(hr)) {
        hr = paced->lpVtbl->SetMaximumFrameLatency(paced, 1);
        if (SUCCEEDED(hr)) {
          window->present_ready_event = paced->lpVtbl->GetFrameLatencyWaitableObject(paced);
          if (!window->present_ready_event) hr = E_FAIL;
          else SDL_Log("Shell presentation uses waitable capacity: Window=%u latency=1", window->id);
        }
        SAFE_RELEASE(paced);
      }
      factory->lpVtbl->MakeWindowAssociation(factory, hwnd, DXGI_MWA_NO_ALT_ENTER);
      apply_swapchain_background(window);
    }
    window->buffer_w = (int)desc.Width;
    window->buffer_h = (int)desc.Height;
  } else if (SUCCEEDED(hr)) {
    hr = E_FAIL;
  }
  SAFE_RELEASE(factory);
  SAFE_RELEASE(adapter);
  SAFE_RELEASE(dxgi_device);
  return SUCCEEDED(hr) && create_backbuffer_view(window);
}

static void release_d3d11(ShellWindow *window) {
  /* The callback reads the Window. Join it before closing the handle or freeing the Window. */
  if (window->present_wait) {
    UnregisterWaitEx(window->present_wait, INVALID_HANDLE_VALUE);
    window->present_wait = NULL;
  }
  if (window->present_ready_event) CloseHandle(window->present_ready_event);
  window->present_ready_event = NULL;
  window->present_ready = false;
  window->present_debt = 0;
  if (window->context)
    window->context->lpVtbl->ClearState(window->context);
  SAFE_RELEASE(window->project_presentation.shared_mutex);
  SAFE_RELEASE(window->project_presentation.shared);
  SAFE_RELEASE(window->project_presentation.surface);
  SAFE_RELEASE(window->ui_view);
  SAFE_RELEASE(window->ui);
  SAFE_RELEASE(window->compose_vs);
  SAFE_RELEASE(window->compose_ps);
  SAFE_RELEASE(window->compose_constants);
  SAFE_RELEASE(window->compose_blend);
  SAFE_RELEASE(window->compose_raster);
  window->compose_failed = false;
  SAFE_RELEASE(window->project_presentation.view);
  SAFE_RELEASE(window->sidebar_presentation.view);
  window->project_presentation.view_texture = window->sidebar_presentation.view_texture = NULL;
  SAFE_RELEASE(window->rtv);
  SAFE_RELEASE(window->backbuffer);
  SAFE_RELEASE(window->swapchain);
  SAFE_RELEASE(window->context);
  SAFE_RELEASE(window->device1);
  SAFE_RELEASE(window->device);
  close_memory_frame(&window->project_presentation);
  window->project_presentation.have_surface = false;
  window->project_presentation.held = false;
  window->project_presentation.shared_name[0] = 0;
  SAFE_RELEASE(window->sidebar_presentation.shared_mutex);
  SAFE_RELEASE(window->sidebar_presentation.shared);
  SAFE_RELEASE(window->sidebar_presentation.surface);
  close_memory_frame(&window->sidebar_presentation);
  window->sidebar_presentation.have_surface = false;
  window->project_presentation.busy = window->sidebar_presentation.busy = false;
  release_presentation(&window->peek_presentation);
  window->peek_shown = false;
  release_fade(window);
  set_frame_busy(window, false);
}

static void fail_gpu(ShellWindow *window, const char *operation, HRESULT error) {
  ShellProject *project = window->selected;
  if (window->render_failed)
    return;
  window->render_failed = true;
  SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
               "Shell GPU failure: %s HRESULT=0x%08lx; native OS actions remain available",
               operation, (unsigned long)error);
  /* Native paint and resize can run inside SDL's event pump. Finish SDL
   * cleanup in the main callback, not inside a nested window procedure. */
  window->gpu_failure = operation;
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_FRAME;
  event.user.windowID = project->connection;
  SDL_PushEvent(&event);
  InvalidateRect(window->hwnd, NULL, FALSE);
}

static void arm_gpu_rebuild(ShellWindow *window) {
  bool recent = window->gpu_rebuild_delay_ms &&
                SDL_GetTicks() - window->gpu_rebuild_attempt < SHELL_GPU_REBUILD_MAX_MS;
  window->gpu_rebuild_delay_ms =
      recent ? SDL_min(window->gpu_rebuild_delay_ms * 2, SHELL_GPU_REBUILD_MAX_MS) : SHELL_GPU_REBUILD_MS;
  SDL_Log("Shell GPU rebuild scheduled: Window=%u in %u ms", window->id, window->gpu_rebuild_delay_ms);
  SetTimer(window->hwnd, SHELL_GPU_REBUILD_TIMER, window->gpu_rebuild_delay_ms, NULL);
}

/* The Projects keep running while the Window has no GPU presentation. After the rebuild, each visible surface
 * draws a complete frame for the new device. */
static bool rebuild_gpu(ShellWindow *window) {
  KillTimer(window->hwnd, SHELL_GPU_REBUILD_TIMER);
  if (!window->render_failed) return true;
  window->gpu_rebuild_attempt = SDL_GetTicks();
  if (!init_d3d11(window)) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Shell GPU rebuild failed: Window=%u", window->id);
    release_d3d11(window);
    arm_gpu_rebuild(window);
    InvalidateRect(window->hwnd, NULL, FALSE);
    return false;
  }
  window->render_failed = false;
  SDL_Log("Shell rebuilt GPU presentation: Window=%u", window->id);
  window->selected->repaint = true;
  if (window->sidebar_client) window->sidebar_client->repaint = true;
  send_configure(window->selected);
  composite_and_present(window);
  return true;
}

static void check_gpu_failure(ShellWindow *window) {
  if (!window->gpu_failure)
    return;
  window->gpu_failure = NULL;
  release_d3d11(window);
  arm_gpu_rebuild(window);
}

static void resize_buffers(ShellWindow *window) {
  int pixel_w = 0, pixel_h = 0;
  client_pixel_size(window, &pixel_w, &pixel_h);
  if (pixel_w <= 0 || pixel_h <= 0) return;
  if (pixel_w == window->buffer_w && pixel_h == window->buffer_h) return;
  if (window->render_failed) { window->buffer_w = pixel_w; window->buffer_h = pixel_h; return; }
  window->context->lpVtbl->OMSetRenderTargets(window->context, 0, NULL, NULL);
  SAFE_RELEASE(window->rtv);
  SAFE_RELEASE(window->backbuffer);
  HRESULT hr = window->swapchain->lpVtbl->ResizeBuffers(window->swapchain, 0, (UINT)pixel_w, (UINT)pixel_h,
                                                      DXGI_FORMAT_UNKNOWN, DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT);
  if (take_fault(FAULT_RESIZE)) hr = DXGI_ERROR_DEVICE_REMOVED;
  if (FAILED(hr) || !create_backbuffer_view(window)) {
    fail_gpu(window, "swapchain resize failed", FAILED(hr) ? hr : E_FAIL);
    return;
  }
  window->buffer_w = pixel_w;
  window->buffer_h = pixel_h;
}

/* Grows the private texture with slack, so a live resize reuses it. The last frame survives growth, so a
 * stale step can still show it. The caller sets surface_w and surface_h after it copies a frame. */
static bool ensure_surface_texture(ShellWindow *window, ShellPresentation *surface, int width, int height) {
  if (surface->surface && width <= surface->texture_w && height <= surface->texture_h)
    return true;
  int capacity_w = width + width / 4, capacity_h = height + height / 4;
  ID3D11Texture2D *previous = surface->surface;
  surface->surface = NULL;
  D3D11_TEXTURE2D_DESC desc;
  ZeroMemory(&desc, sizeof(desc));
  desc.Width = (UINT)capacity_w;
  desc.Height = (UINT)capacity_h;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
  HRESULT hr = window->device->lpVtbl->CreateTexture2D(window->device, &desc, NULL, &surface->surface);
  if (FAILED(hr)) {
    SDL_Log("Shell private surface creation failed: 0x%08lx", (unsigned long)hr);
    SAFE_RELEASE(previous);
    surface->have_surface = false;
    surface->texture_w = surface->texture_h = 0;
    return false;
  }
  if (previous && surface->have_surface) {
    D3D11_BOX box = {0, 0, 0, (UINT)surface->surface_w, (UINT)surface->surface_h, 1};
    window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)surface->surface, 0, 0, 0,
                                                 0, (ID3D11Resource *)previous, 0, &box);
  }
  SAFE_RELEASE(previous);
  surface->texture_w = capacity_w;
  surface->texture_h = capacity_h;
  return true;
}

static bool load_d3d11_frame(ShellProject *project, ShellPresentation *surface,
                             const AnvilSurfaceFrame *frame) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return false;
  if (strcmp(frame->name, surface->shared_name) != 0 || !surface->shared) {
    SAFE_RELEASE(surface->shared_mutex);
    SAFE_RELEASE(surface->shared);
    surface->shared_name[0] = '\0';
    wchar_t name[ANVIL_SURFACE_NAME_MAX];
    MultiByteToWideChar(CP_UTF8, 0, frame->name, -1, name, ANVIL_SURFACE_NAME_MAX);
    HRESULT hr =
        take_fault(FAULT_OPEN)
            ? E_ACCESSDENIED
            : window->device1->lpVtbl->OpenSharedResourceByName(
                  window->device1, name, DXGI_SHARED_RESOURCE_READ | DXGI_SHARED_RESOURCE_WRITE,
                  &IID_ID3D11Texture2D, (void **)&surface->shared);
    if (SUCCEEDED(hr)) {
      hr = surface->shared->lpVtbl->QueryInterface(surface->shared, &IID_IDXGIKeyedMutex,
                                                   (void **)&surface->shared_mutex);
    }
    if (FAILED(hr)) {
      SDL_Log("Anvil shell could not open surface %s: 0x%08lx", frame->name, (unsigned long)hr);
      SAFE_RELEASE(surface->shared);
      return false;
    }
    SDL_strlcpy(surface->shared_name, frame->name, sizeof(surface->shared_name));
    SDL_Log("Shell opened surface %s: Window=%u Project=%u", frame->name, window->id, project->id);
  }
  D3D11_TEXTURE2D_DESC desc;
  surface->shared->lpVtbl->GetDesc(surface->shared, &desc);
  if (desc.Width < (UINT)frame->width || desc.Height < (UINT)frame->height ||
      desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM) return false;
  if (!ensure_surface_texture(window, surface, frame->width, frame->height))
    return false;
  HRESULT acquired = take_fault(FAULT_ACQUIRE) ? WAIT_ABANDONED
                     : SDL_GetAtomicInt(&probe_fault) == FAULT_BUSY
                         ? WAIT_TIMEOUT
                         : surface->shared_mutex->lpVtbl->AcquireSync(surface->shared_mutex, 0,
                                                                      SHELL_SYNC_TIMEOUT_MS);
  if (acquired != S_OK) {
    if (acquired == WAIT_TIMEOUT || acquired == DXGI_ERROR_WAIT_TIMEOUT)
      surface->busy = true;
    else {
      SDL_Log("Shell shared mutex failed: 0x%08lx", (unsigned long)acquired);
      fail_connection(project, "shared surface mutex failed");
    }
    return false;
  }
  D3D11_BOX box = {0, 0, 0, (UINT)frame->width, (UINT)frame->height, 1};
  window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)surface->surface, 0, 0, 0, 0,
                                               (ID3D11Resource *)surface->shared, 0, &box);
  surface->surface_w = frame->width;
  surface->surface_h = frame->height;
  HRESULT released = surface->shared_mutex->lpVtbl->ReleaseSync(surface->shared_mutex, 0);
  if (take_fault(FAULT_RELEASE)) released = E_FAIL;
  if (released != S_OK) {
    fail_gpu(window, "surface mutex release failed", released);
    return false;
  }
  return true;
}

static void close_memory_frame(ShellPresentation *surface) {
  if (surface->memory_view)
    UnmapViewOfFile(surface->memory_view);
  if (surface->memory_mapping)
    CloseHandle(surface->memory_mapping);
  if (surface->memory_mutex)
    CloseHandle(surface->memory_mutex);
  surface->memory_view = NULL;
  surface->memory_mapping = NULL;
  surface->memory_mutex = NULL;
  surface->memory_size = 0;
  surface->memory_name[0] = '\0';
}

static bool load_memory_frame(ShellProject *project, ShellPresentation *surface,
                              const AnvilSurfaceFrame *frame) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return false;
  if (strcmp(frame->name, surface->memory_name) != 0 || !surface->memory_view) {
    close_memory_frame(surface);
    char lock_name[ANVIL_SURFACE_NAME_MAX + 8];
    snprintf(lock_name, sizeof(lock_name), "%s%s", frame->name, ANVIL_SURFACE_LOCK_SUFFIX);
    surface->memory_mapping =
        take_fault(FAULT_OPEN) ? NULL : OpenFileMappingA(FILE_MAP_READ, FALSE, frame->name);
    surface->memory_mutex = OpenMutexA(SYNCHRONIZE | MUTEX_MODIFY_STATE, FALSE, lock_name);
    if (surface->memory_mapping) {
      surface->memory_view = MapViewOfFile(surface->memory_mapping, FILE_MAP_READ, 0, 0, 0);
    }
    MEMORY_BASIC_INFORMATION info;
    if (!surface->memory_view || !surface->memory_mutex ||
        !VirtualQuery(surface->memory_view, &info, sizeof(info))) {
      SDL_Log("Anvil shell could not open surface memory %s", frame->name);
      close_memory_frame(surface);
      return false;
    }
    surface->memory_size = info.RegionSize;
    SDL_strlcpy(surface->memory_name, frame->name, sizeof(surface->memory_name));
  }
  DWORD wait = take_fault(FAULT_ACQUIRE) ? WAIT_FAILED
               : SDL_GetAtomicInt(&probe_fault) == FAULT_BUSY
                   ? WAIT_TIMEOUT
                   : WaitForSingleObject(surface->memory_mutex, SHELL_SYNC_TIMEOUT_MS);
  if (wait != WAIT_OBJECT_0) {
    if (wait == WAIT_TIMEOUT)
      surface->busy = true;
    else {
      if (wait == WAIT_ABANDONED)
        ReleaseMutex(surface->memory_mutex);
      fail_connection(project, "shared memory mutex failed");
    }
    return false;
  }
  const AnvilSurfaceMemoryHeader *header = (const AnvilSurfaceMemoryHeader *)surface->memory_view;
  bool ok =
      header->width == frame->width && header->height == frame->height &&
      header->configuration == frame->configuration && header->generation >= frame->generation &&
      header->width > 0 && header->height > 0 && header->stride >= header->width * 4 &&
      sizeof(*header) + (size_t)header->stride * (size_t)header->height <= surface->memory_size &&
      ensure_surface_texture(window, surface, header->width, header->height);
  if (ok) {
    D3D11_BOX box = {0, 0, 0, (UINT)header->width, (UINT)header->height, 1};
    window->context->lpVtbl->UpdateSubresource(window->context, (ID3D11Resource *)surface->surface, 0,
                                             &box, surface->memory_view + sizeof(*header),
                                             (UINT)header->stride, 0);
    surface->surface_w = header->width;
    surface->surface_h = header->height;
  }
  BOOL released = ReleaseMutex(surface->memory_mutex);
  if (take_fault(FAULT_RELEASE)) {
    released = FALSE;
    SetLastError(ERROR_NOT_OWNER);
  }
  if (!released) {
    SDL_Log("Shell memory mutex release failed: %lu", (unsigned long)GetLastError());
    fail_connection(project, "shared memory mutex release failed");
    return false;
  }
  return ok;
}

static void ui_fill(HDC dc, RECT rect, COLORREF color) {
  HBRUSH brush = CreateSolidBrush(color);
  FillRect(dc, &rect, brush);
  DeleteObject(brush);
}

static COLORREF ui_mix(COLORREF base, COLORREF ink, unsigned alpha) {
  return RGB((GetRValue(base) * (255 - alpha) + GetRValue(ink) * alpha) / 255,
             (GetGValue(base) * (255 - alpha) + GetGValue(ink) * alpha) / 255,
             (GetBValue(base) * (255 - alpha) + GetBValue(ink) * alpha) / 255);
}

/* A Color Theme colour with alpha, drawn over an opaque colour. */
static COLORREF ui_over(COLORREF base, uint32_t color) {
  return ui_mix(base & 0xffffff, color & 0xffffff, color >> 24);
}

/* The shell draws its text in the Sidebar's typeface. The executable carries the font, so a standalone build needs
 * no data folder. Without it, the shell uses Segoe UI. */
static const wchar_t *ui_face(void) {
  static const wchar_t *face;
  if (face) return face;
  HRSRC resource = FindResourceW(NULL, L"ANVIL_UI_FONT", MAKEINTRESOURCEW(10));
  HGLOBAL data = resource ? LoadResource(NULL, resource) : NULL;
  void *bytes = data ? LockResource(data) : NULL;
  DWORD fonts = 0;
  bool loaded = bytes && AddFontMemResourceEx(bytes, SizeofResource(NULL, resource), NULL, &fonts) && fonts;
  SDL_Log("Shell UI font: %s", loaded ? "Fira Sans" : "Segoe UI, because the Fira Sans resource is unavailable");
  face = loaded ? L"Fira Sans" : L"Segoe UI";
  return face;
}

static HFONT ui_font(ShellWindow *window, int size, int weight) {
  return CreateFontW(-(int)(size * window->scale + 0.5f), 0, 0, 0, weight, FALSE, FALSE, FALSE,
                     DEFAULT_CHARSET, OUT_TT_PRECIS, CLIP_DEFAULT_PRECIS,
                     ANTIALIASED_QUALITY, DEFAULT_PITCH, ui_face());
}

/* How much of the pixel at (x, y) lies inside a rounded rect, from 0 to 1. */
static float rounded_coverage(float x, float y, float left, float top, float right, float bottom, float radius) {
  float cx = SDL_clamp(x, left + radius, right - radius), cy = SDL_clamp(y, top + radius, bottom - radius);
  float d = SDL_sqrtf((x - cx) * (x - cx) + (y - cy) * (y - cy));
  return SDL_clamp(radius - d + 0.5f, 0.0f, 1.0f);
}

/* A rounded rect with a one-point border. The border's alpha blends it over the pixels below. GDI's RoundRect draws
 * jagged corners, so the shell's own layer gets antialiased edges. Other device contexts, such as a GPU-failure
 * paint, use RoundRect. */
static void ui_box(ShellWindow *window, HDC dc, RECT rect, COLORREF fill, uint32_t border, int radius) {
  fill &= 0xffffff;
  float border_alpha = (border >> 24) / 255.0f;
  if (dc != window->ui_dc || !window->ui_pixels) {
    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, ui_over(fill, border));
    HGDIOBJ old_brush = SelectObject(dc, brush), old_pen = SelectObject(dc, pen);
    RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, radius * 2, radius * 2);
    SelectObject(dc, old_brush);
    SelectObject(dc, old_pen);
    DeleteObject(brush);
    DeleteObject(pen);
    return;
  }
  GdiFlush();
  float width = SDL_max(1.0f, SDL_floorf(window->scale)), r = (float)radius;
  for (int y = SDL_max(0, (int)rect.top); y < SDL_min((int)rect.bottom, window->buffer_h); y++) {
    uint8_t *row = (uint8_t *)window->ui_pixels + (size_t)y * window->ui_w * 4;
    for (int x = SDL_max(0, (int)rect.left); x < SDL_min((int)rect.right, window->buffer_w); x++) {
      float px = x + 0.5f, py = y + 0.5f;
      float outer = rounded_coverage(px, py, rect.left, rect.top, rect.right, rect.bottom, r);
      if (outer <= 0.0f) continue;
      float inner = rounded_coverage(px, py, rect.left + width, rect.top + width, rect.right - width,
                                     rect.bottom - width, SDL_max(0.0f, r - width));
      float ring = (outer - inner) * border_alpha, rest = 1.0f - inner - ring;
      uint8_t *pixel = row + x * 4;
      pixel[0] = (uint8_t)(GetBValue(fill) * inner + GetBValue(border) * ring + pixel[0] * rest + 0.5f);
      pixel[1] = (uint8_t)(GetGValue(fill) * inner + GetGValue(border) * ring + pixel[1] * rest + 0.5f);
      pixel[2] = (uint8_t)(GetRValue(fill) * inner + GetRValue(border) * ring + pixel[2] * rest + 0.5f);
      pixel[3] = (uint8_t)(255.0f * (inner + ring) + pixel[3] * rest + 0.5f);
    }
  }
}

/* How far a card's shadow reaches past its edges. */
static int ui_shadow_extent(ShellWindow *window) {
  return (int)SDL_ceilf(13 * window->scale);
}

/* The editor's card shadow (core.card): three soft layers, a little below the card. */
static void ui_shadow(ShellWindow *window, HDC dc, RECT rect, int radius, uint32_t shadow) {
  if (dc != window->ui_dc || !window->ui_pixels) return;
  GdiFlush();
  int extent = ui_shadow_extent(window);
  for (int layer = 3; layer >= 1; layer--) {
    float spread = layer * 3 * window->scale, drop = 4 * window->scale;
    float left = rect.left - spread, top = rect.top - spread + drop, right = rect.right + spread,
          bottom = rect.bottom + spread + drop, alpha = (shadow >> 24) / 255.0f * (4 - layer) / 6.0f;
    for (int y = SDL_max(0, (int)rect.top - extent); y < SDL_min((int)rect.bottom + extent, window->buffer_h); y++) {
      uint8_t *row = (uint8_t *)window->ui_pixels + (size_t)y * window->ui_w * 4;
      for (int x = SDL_max(0, (int)rect.left - extent); x < SDL_min((int)rect.right + extent, window->buffer_w);
           x++) {
        float a = alpha * rounded_coverage(x + 0.5f, y + 0.5f, left, top, right, bottom, radius + spread);
        if (a <= 0.0f) continue;
        uint8_t *pixel = row + x * 4;
        pixel[0] = (uint8_t)(pixel[0] * (1.0f - a) + GetBValue(shadow) * a + 0.5f);
        pixel[1] = (uint8_t)(pixel[1] * (1.0f - a) + GetGValue(shadow) * a + 0.5f);
        pixel[2] = (uint8_t)(pixel[2] * (1.0f - a) + GetRValue(shadow) * a + 0.5f);
        pixel[3] = (uint8_t)(pixel[3] * (1.0f - a) + 255.0f * a + 0.5f);
      }
    }
  }
}

static wchar_t *ui_wide(const char *text) {
  return text ? (wchar_t *)SDL_iconv_string("UTF-16LE", "UTF-8", text, strlen(text) + 1) : NULL;
}

static int ui_text_width(HDC dc, const wchar_t *text) {
  SIZE size = {0};
  GetTextExtentPoint32W(dc, text, (int)wcslen(text), &size);
  return size.cx;
}

/* The Sidebar's name for a Project: Scratch, or else its folder's name. Free the result with SDL_free. */
static wchar_t *project_name(const ShellProject *project) {
  const char *name = project->project_path;
  if (!name) return NULL;
  if (is_scratch(project)) return ui_wide("Scratch");
  for (const char *p = name; *p; p++)
    if ((*p == '/' || *p == '\\') && p[1]) name = p + 1;
  if (anvil_is_machine_project(project->project_path)) {
    /* A ready Project publishes its tagged Window title. Before startup, only its Machine ID is known. */
    const char *id = project->project_path + sizeof(ANVIL_MACHINE_PROJECT_PREFIX) - 1;
    if (project->title && strstr(project->title, " @ ")) return ui_wide(project->title);
    char *tagged = NULL;
    SDL_asprintf(&tagged, "%.*s @ Machine %.*s", (int)strcspn(name, "/\\"), name,
                 (int)SDL_min(strcspn(id, "/"), 8), id);
    wchar_t *result = ui_wide(tagged);
    SDL_free(tagged);
    return result;
  }
  wchar_t *wide = ui_wide(name);
  size_t length = wide ? wcslen(wide) : 0;
  while (length && (wide[length - 1] == L'\\' || wide[length - 1] == L'/')) wide[--length] = 0;
  return wide;
}

/* Recovery replaces only the visible button's caption area. The rest still drags the Window. */
static bool sidebar_restart_offered(void) {
  return shell.sidebar_restart_limited || !shell.sidebar_process || shell.sidebar_process->state == SHELL_FAILED;
}

static RECT sidebar_restart_rect(ShellWindow *window) {
  int w = SDL_min((int)(180 * window->scale), window->sidebar_w - (int)(24 * window->scale));
  int x = (window->sidebar_w - w) / 2, pad = (int)(4 * window->scale);
  return (RECT){x, pad, x + SDL_max(0, w), window->controls.bottom - pad};
}

/* A stopped Project cannot serve its old Tabs or Sidebar toggle. Do not show dead controls. */
static bool lifecycle_titlebar(ShellWindow *window) {
  return window->selected->state == SHELL_FAILED || window->selected->state == SHELL_DORMANT ||
         !window->project_presentation.have_surface;
}

static void draw_lifecycle_titlebar(ShellWindow *window, HDC dc, const AnvilSurfaceShellColors *colors) {
  if (!lifecycle_titlebar(window)) return;
  RECT bar = {window->sidebar_w, 0, window->controls.left, window->controls.bottom};
  ui_fill(dc, bar, colors->background & 0xffffff);
  bar.left += (LONG)(20 * window->scale);
  bar.right -= (LONG)(12 * window->scale);
  SetTextColor(dc, colors->inactive_text & 0xffffff);
  wchar_t *name = project_name(window->selected);
  if (name) DrawTextW(dc, name, -1, &bar, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
  SDL_free(name);
  SetTextColor(dc, colors->text & 0xffffff);
}

/* A button like the editor's dialog buttons, drawn over `base`. The primary button uses the accent colour. */
static void draw_native_button(ShellWindow *window, HDC dc, const AnvilSurfaceShellColors *colors, COLORREF base,
                               RECT rect, int control, const wchar_t *label, bool primary) {
  bool hovered = window->hovered_control == control;
  bool pressed = hovered && window->pressed_control == control;
  COLORREF fill = primary ? colors->accent & 0xffffff : ui_over(base, colors->card_button);
  if (hovered) fill = ui_over(fill, pressed ? colors->pressed : colors->hover);
  ui_fill(dc, rect, base & 0xffffff);
  ui_box(window, dc, rect, fill, fill | 0xff000000u, (int)(6 * window->scale));
  SetTextColor(dc, (primary ? colors->accent_text : colors->text) & 0xffffff);
  DrawTextW(dc, label, -1, &rect, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
  SetTextColor(dc, colors->text & 0xffffff);
}

/* A notice is a pill-shaped toast at the top of the Project area. update_ui rounds its corners. */
static void draw_notice(ShellWindow *window, HDC dc, const AnvilSurfaceShellColors *colors) {
  window->notice_rect = (RECT){0};
  if (!window->notice[0]) return;
  int pad = (int)(16 * window->scale), h = (int)(32 * window->scale), gap = (int)(10 * window->scale);
  int area_w = window->buffer_w - window->sidebar_w;
  RECT measure = {0};
  DrawTextA(dc, window->notice, -1, &measure, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
  int w = SDL_min((int)measure.right + pad * 2, area_w - gap * 2);
  if (w <= h) return;
  int x = window->sidebar_w + (area_w - w) / 2, y = window->controls.bottom + gap;
  RECT toast = window->notice_rect = (RECT){x, y, x + w, y + h};
  ui_fill(dc, toast, colors->button & 0xffffff);
  RECT label = {x + pad, y, x + w - pad, y + h};
  DrawTextA(dc, window->notice, -1, &label, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
}

/* The card's layer has premultiplied alpha, so it can blend over a failed Project's last frame. GDI text clears
 * alpha, so the inside of the card becomes opaque again after its text. */
static void ui_card_alpha(ShellWindow *window, HDC dc, RECT layer, RECT card, int radius, bool clear) {
  if (dc != window->ui_dc || !window->ui_pixels) return;
  GdiFlush();
  RECT rect = clear ? layer : card;
  for (int y = SDL_max(0, (int)rect.top); y < SDL_min((int)rect.bottom, window->buffer_h); y++) {
    uint8_t *row = (uint8_t *)window->ui_pixels + (size_t)y * window->ui_w * 4;
    for (int x = SDL_max(0, (int)rect.left); x < SDL_min((int)rect.right, window->buffer_w); x++) {
      if (clear)
        memset(row + x * 4, 0, 4);
      else if (rounded_coverage(x + 0.5f, y + 0.5f, card.left, card.top, card.right, card.bottom, radius) >= 1.0f)
        row[x * 4 + 3] = 255;
    }
  }
}

static bool project_area_covered(ShellWindow *window);

static void draw_lifecycle(ShellWindow *window, HDC dc, const AnvilSurfaceShellColors *colors) {
  ShellProject *project = window->selected;
  window->restart_button = (RECT){0};
  window->close_button = (RECT){0};
  window->lifecycle_card = (RECT){0};
  draw_notice(window, dc, colors);
  /* A Window without a Project shows an empty area. Its Sidebar lists the Projects to select. */
  if (project->state != SHELL_STARTING && project->state != SHELL_FAILED) return;
  RECT area = {window->sidebar_w, window->controls.bottom, window->buffer_w, window->buffer_h};
  if (project->state == SHELL_STARTING) {
    wchar_t *name = project_name(project), label[512];
    _snwprintf(label, SDL_arraysize(label), L"Starting %ls\x2026", name ? name : L"Project");
    label[SDL_arraysize(label) - 1] = 0;
    SDL_free(name);
    SetTextColor(dc, colors->inactive_text & 0xffffff);
    DrawTextW(dc, label, -1, &area, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
    SetTextColor(dc, colors->text & 0xffffff);
    return;
  }
  /* Sizes follow the editor's dialog (core.nagview), which uses the same font at the same size. */
  float s = window->scale;
  TEXTMETRICW metrics = {0};
  GetTextMetricsW(dc, &metrics);
  int pad = (int)(20 * s), gap = (int)(8 * s), button_h = metrics.tmHeight + (int)(14 * s + 0.5f);
  int button_pad = (int)(14 * s), button_min = (int)(76 * s), radius = (int)(10 * s);
  /* The card names the failed Project. Its actions sit at the lower right, the primary action first. */
  const wchar_t *load = L"Restart Project", *close = L"Unload Project";
  int load_w = SDL_max(button_min, ui_text_width(dc, load) + 2 * button_pad);
  int close_w = SDL_max(button_min, ui_text_width(dc, close) + 2 * button_pad);
  HFONT title = ui_font(window, 14, FW_BOLD);
  HGDIOBJ old_font = SelectObject(dc, title);
  GetTextMetricsW(dc, &metrics);
  int title_h = (int)(metrics.tmHeight * 1.2f + 0.5f);
  /* A long name loses its end, not the state. */
  const wchar_t *state = L" failed";
  wchar_t *name = project_name(project), fitted[512];
  _snwprintf(fitted, SDL_arraysize(fitted) - 4, L"%ls", name ? name : L"Project");
  fitted[SDL_arraysize(fitted) - 5] = 0;
  SDL_free(name);
  int state_w = ui_text_width(dc, state);
  int w = SDL_max(SDL_min(ui_text_width(dc, fitted) + state_w + 2 * pad, (int)(560 * s)),
                  SDL_max((int)(380 * s), load_w + gap + close_w + 2 * pad));
  w = SDL_min(w, area.right - area.left - 2 * pad);
  int h = 2 * pad + title_h + (int)(6 * s) + (int)(18 * s) + button_h;
  int x = (area.left + area.right - w) / 2, y = area.top + SDL_max(0, (area.bottom - area.top - h) * 2 / 5);
  RECT card = {x, y, x + w, y + h};
  int extent = ui_shadow_extent(window);
  window->lifecycle_card = (RECT){x - extent, y - extent, x + w + extent, y + h + extent};
  if (!project_area_covered(window)) ui_card_alpha(window, dc, window->lifecycle_card, card, radius, true);
  ui_shadow(window, dc, card, radius, colors->card_shadow);
  ui_box(window, dc, card, colors->card, colors->card_border, radius);
  RECT text = {x + pad, y + pad, x + w - pad, y + pad + title_h};
  RECT name_rect = text;
  name_rect.right = SDL_max(text.left, text.right - state_w);
  DrawTextW(dc, fitted, -1, &name_rect,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_MODIFYSTRING | DT_NOPREFIX);
  text.left += ui_text_width(dc, fitted);
  DrawTextW(dc, state, -1, &text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
  SelectObject(dc, old_font);
  DeleteObject(title);
  /* A narrow Window shrinks both buttons alike. */
  int room = w - 2 * pad - gap;
  if (load_w + close_w > room) {
    load_w = room / 2;
    close_w = room - load_w;
  }
  int button_y = card.bottom - pad - button_h, button_x = card.right - pad - load_w - gap - close_w;
  window->restart_button = (RECT){button_x, button_y, button_x + load_w, button_y + button_h};
  window->close_button = (RECT){button_x + load_w + gap, button_y, card.right - pad, button_y + button_h};
  draw_native_button(window, dc, colors, colors->card, window->restart_button, 3, load, true);
  draw_native_button(window, dc, colors, colors->card, window->close_button, 4, close, false);
  ui_card_alpha(window, dc, window->lifecycle_card, card, radius, false);
  if (memcmp(&card, &window->logged_card, sizeof(card))) {
    window->logged_card = card;
    SDL_Log("Shell lifecycle card: Window=%u primary=%ld,%ld,%ld,%ld secondary=%ld,%ld,%ld,%ld", window->id,
            window->restart_button.left, window->restart_button.top, window->restart_button.right,
            window->restart_button.bottom, window->close_button.left, window->close_button.top,
            window->close_button.right, window->close_button.bottom);
  }
}

/* A new Window shows once it has the Color Theme, the selected Project's first frame or its card, and the
 * Sidebar's first frame. */
static bool reveal_ready(ShellWindow *window) {
  ShellProject *project = window->selected;
  bool theme = shell.has_theme_colors || project->has_shell_colors;
  bool area = window->project_presentation.have_surface || project->state == SHELL_FAILED ||
              (!project->resolving && project->state != SHELL_STARTING);
  bool sidebar = !window->sidebar || !window->sidebar_w || window->sidebar_presentation.have_surface ||
                 shell.sidebar_restart_limited ||
                 (shell.sidebar_process && shell.sidebar_process->state == SHELL_FAILED);
  return theme && area && sidebar;
}

static void reveal_window(ShellWindow *window, const char *reason) {
  KillTimer(window->hwnd, SHELL_REVEAL_TIMER);
  if (!window->revealing) return;
  window->revealing = false;
  composite_and_present(window);
  BOOL cloak = FALSE;
  DwmSetWindowAttribute(window->hwnd, DWMWA_CLOAK, &cloak, sizeof(cloak));
  RECT bounds = {0};
  GetWindowRect(window->hwnd, &bounds);
  MONITORINFO monitor = {.cbSize = sizeof(monitor)};
  GetMonitorInfoW(MonitorFromWindow(window->hwnd, MONITOR_DEFAULTTONEAREST), &monitor);
  SDL_Log("Shell Window shown: id=%u %s after %.1f ms screen=%ld,%ld %ldx%ld max=%d minimized=%d "
          "monitor=%ld,%ld %ldx%ld", window->id, reason,
          (double)(SDL_GetTicksNS() - window->reveal_since) / SDL_NS_PER_MS,
          bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top,
          IsZoomed(window->hwnd) != 0, IsIconic(window->hwnd) != 0, monitor.rcMonitor.left, monitor.rcMonitor.top,
          monitor.rcMonitor.right - monitor.rcMonitor.left, monitor.rcMonitor.bottom - monitor.rcMonitor.top);
}

static void reveal_when_ready(ShellWindow *window) {
  if (window->revealing && reveal_ready(window)) reveal_window(window, "ready");
}

/* The selected Project's Color Theme colours what the shell draws. Before it reports them, the latest colours
 * from another Project or the Sidebar do: the Color Theme is global. Before any report, the dark theme's. */
static AnvilSurfaceShellColors shell_colors(ShellWindow *window) {
  ShellProject *project = window->selected;
  if (project && project->has_shell_colors) return project->shell_colors;
  if (shell.has_theme_colors) return shell.theme_colors;
  return (AnvilSurfaceShellColors){0xff1c1717u, 0xff3e3737u, 0xffe1dcdcu, 0xff8c8c8cu, 0x12ffffffu,
                                   0x20ffffffu, 0xff1c2bc4u, 0xff201f99u, 0xffffffffu, 0xff37322fu,
                                   0x14ffffffu, 0x78000000u, 0x10ffffffu, 0xfffaa059u, 0xffffffffu};
}

/* Without a Project frame, the Project area shows the Color Theme's background. */
static void sync_backdrop(ShellWindow *window) {
  if (window->project_presentation.have_surface) return;
  apply_background(window, shell_colors(window).background);
}

static RECT control_rect(ShellWindow *window, int index) {
  int width = (window->controls.right - window->controls.left) / 3;
  return (RECT){window->controls.left + index * width, 0,
                index == 2 ? window->controls.right : window->controls.left + (index + 1) * width,
                window->controls.bottom};
}

/* Windows 11 draws its caption buttons with Segoe Fluent Icons at 10 px. Windows 10 has the same glyphs in
 * Segoe MDL2 Assets. Each glyph's ink is centred in its button, as Windows does. */
static void draw_window_controls(ShellWindow *window, HDC dc, COLORREF color) {
  static const wchar_t *faces[] = {L"Segoe Fluent Icons", L"Segoe MDL2 Assets"};
  int size = SDL_max(1, (int)(10 * window->scale + 0.5f));
  HFONT font = NULL;
  HGDIOBJ old_font = NULL;
  for (int i = 0; i < 2 && !font; i++) {
    font = CreateFontW(-size, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                       CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY, DEFAULT_PITCH, faces[i]);
    if (!font) continue;
    old_font = SelectObject(dc, font);
    wchar_t face[LF_FACESIZE];
    if (i == 0 && (!GetTextFaceW(dc, LF_FACESIZE, face) || wcscmp(face, faces[0]))) {
      SelectObject(dc, old_font);
      DeleteObject(font);
      font = NULL;
    }
  }
  if (!font) return;
  COLORREF old_color = SetTextColor(dc, color);
  UINT old_align = SetTextAlign(dc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
  bool maximized = current_window_mode(window) == ANVIL_SURFACE_WINDOW_MAXIMIZED;
  wchar_t glyphs[] = {0xE921, maximized ? 0xE923 : 0xE922, 0xE8BB};
  for (int i = 0; i < 3; i++) {
    RECT rect = control_rect(window, i);
    GLYPHMETRICS metrics;
    MAT2 identity = {{0, 1}, {0, 0}, {0, 0}, {0, 1}};
    if (GetGlyphOutlineW(dc, glyphs[i], GGO_METRICS, &metrics, 0, NULL, &identity) == GDI_ERROR) continue;
    int x = rect.left + (rect.right - rect.left - (int)metrics.gmBlackBoxX) / 2 - metrics.gmptGlyphOrigin.x;
    int y = rect.top + (rect.bottom - rect.top - (int)metrics.gmBlackBoxY) / 2 + metrics.gmptGlyphOrigin.y;
    TextOutW(dc, x, y, &glyphs[i], 1);
  }
  SetTextAlign(dc, old_align);
  SetTextColor(dc, old_color);
  SelectObject(dc, old_font);
  DeleteObject(font);
}

static void paint_failed_window(ShellWindow *window, HDC dc) {
  client_pixel_size(window, &window->buffer_w, &window->buffer_h);
  controls_geometry(window);
  sync_backdrop(window);
  AnvilSurfaceShellColors colors = shell_colors(window);
  RECT client = {0, 0, window->buffer_w, window->buffer_h};
  ui_fill(dc, client, window->background & 0xffffff);
  SetBkMode(dc, TRANSPARENT);
  SetTextColor(dc, colors.text & 0xffffff);
  HFONT font = ui_font(window, 14, FW_NORMAL);
  HGDIOBJ old = SelectObject(dc, font);
  draw_lifecycle(window, dc, &colors);
  draw_lifecycle_titlebar(window, dc, &colors);
  if (sidebar_restart_offered())
    draw_native_button(window, dc, &colors, colors.background, sidebar_restart_rect(window), 5, L"Restart Sidebar",
                       false);
  draw_window_controls(window, dc, colors.text & 0xffffff);
  SelectObject(dc, old);
  DeleteObject(font);
}

/* The Project area shows the native starting text, empty area or failed card while no Project frame covers it. A held
 * frame of the previous Project covers it until the selected Project presents. */
/* In a Window without a Project, the Sidebar's whole frame is the Window: its wallpaper, strip and popups. */
static bool sidebar_backdrop_shown(ShellWindow *window) {
  ShellPresentation *sidebar = &window->sidebar_presentation;
  return window->selected == window->empty && sidebar->have_surface && sidebar->backdrop && shell.sidebar_process &&
         shell.sidebar_process->state != SHELL_FAILED;
}

static bool project_area_covered(ShellWindow *window) {
  ShellProject *project = window->selected;
  ShellPresentation *content = &window->project_presentation;
  if (project->state == SHELL_FAILED) return !content->have_surface || content->held;
  if (content->held) return false;
  if (project == window->empty) return !sidebar_backdrop_shown(window);
  return project->state == SHELL_STARTING;
}

static void end_selection_hold(ShellWindow *window) {
  ShellPresentation *content = &window->project_presentation;
  if (!content->held) return;
  content->held = content->have_surface = false;
  window->ui_dirty = true;
  SDL_Log("Shell stopped showing the previous Project's frame: Window=%u Project=%u waited %.1f ms", window->id,
          window->selected->id, (double)(SDL_GetTicksNS() - content->held_since) / SDL_NS_PER_MS);
  if (window->shown) composite_and_present(window);
}

static bool window_focused(ShellWindow *window) {
  return window->window && (SDL_GetWindowFlags(window->window) & SDL_WINDOW_INPUT_FOCUS) != 0;
}

static void log_input_state(ShellWindow *window, const char *reason, const SDL_Event *event) {
  ShellProject *project = window->selected;
  bool popup = sidebar_popup_shown(window);
  char display[192] = "";
  if (event && event->type == SDL_EVENT_MOUSE_BUTTON_DOWN) {
    Uint64 now = SDL_GetTicks();
    if (now >= window->next_display_sample_ms) {
      window->next_display_sample_ms = now + 1000;
      UINT submitted = 0;
      DXGI_FRAME_STATISTICS stats;
      IDXGISwapChain1 *chain = window->swapchain;
      bool have_count = chain && SUCCEEDED(chain->lpVtbl->GetLastPresentCount(chain, &submitted));
      bool have_stats = chain && SUCCEEDED(chain->lpVtbl->GetFrameStatistics(chain, &stats));
      SDL_snprintf(display, sizeof(display), " dxgi_submitted=%lld dxgi_shown=%lld present_pending=%d wait_armed=%d "
                   "project_busy=%d sidebar_busy=%d held=%d", have_count ? (long long)submitted : -1LL,
                   have_stats ? (long long)stats.PresentCount : -1LL, window->frame_present_pending,
                   window->present_wait != NULL, window->project_presentation.busy, window->sidebar_presentation.busy,
                   window->project_presentation.held);
    }
  }
  SDL_Log("Shell input state: reason=%s Window=%u Project=%u connection=%u state=%d connected=%d "
          "sidebar=%d popup=%d foreground=%d native_focus=%d sdl_focus=%d text_requested=%d text_active=%d "
          "native_keys=%llu native_chars=%llu sdl_keys=%llu sdl_texts=%llu "
          "ctrl=%d shift=%d alt=%d sdl_mod=0x%x event=%u event_ns=%llu event_mod=0x%x%s",
          reason, window->id, project->id, project->connection, project->state, project->connected,
          window->sidebar_focused, popup, GetForegroundWindow() == window->hwnd, GetFocus() == window->hwnd,
          window_focused(window), project->text_active, SDL_TextInputActive(window->window),
          (unsigned long long)window->native_keys, (unsigned long long)window->native_chars,
          (unsigned long long)window->input_keys, (unsigned long long)window->input_texts,
          (GetKeyState(VK_CONTROL) & 0x8000) != 0, (GetKeyState(VK_SHIFT) & 0x8000) != 0,
          (GetKeyState(VK_MENU) & 0x8000) != 0, SDL_GetModState(), event ? event->type : 0,
          (unsigned long long)(event ? event->common.timestamp : 0),
          event && (event->type == SDL_EVENT_KEY_DOWN || event->type == SDL_EVENT_KEY_UP) ? event->key.mod : 0, display);
}

static void set_text_input(ShellWindow *window, bool active, const char *reason) {
  bool before = SDL_TextInputActive(window->window);
  bool ok = active ? SDL_StartTextInput(window->window) : SDL_StopTextInput(window->window);
  bool after = SDL_TextInputActive(window->window);
  if (!ok || before != after) {
    SDL_Log("Shell text input: Window=%u Project=%u reason=%s requested=%d before=%d after=%d ok=%d error=%s",
            window->id, window->selected->id, reason, active, before, after, ok, ok ? "none" : SDL_GetError());
    window->traced_key = window->traced_text = false;
  }
}

/* GDI draws white coverage on black. This turns a rect of it into the premultiplied colour. */
static void tint_coverage(ShellWindow *window, RECT rect, uint32_t color) {
  unsigned r = color & 0xff, g = color >> 8 & 0xff, b = color >> 16 & 0xff, a = color >> 24;
  for (int y = SDL_max(0, rect.top); y < SDL_min(rect.bottom, window->buffer_h); y++) {
    uint8_t *row = (uint8_t *)window->ui_pixels + (size_t)y * window->ui_w * 4;
    for (int x = SDL_max(0, rect.left); x < SDL_min(rect.right, window->buffer_w); x++) {
      uint8_t *pixel = row + x * 4;
      unsigned coverage = SDL_max(pixel[0], SDL_max(pixel[1], pixel[2])) * a / 255;
      pixel[0] = (uint8_t)(b * coverage / 255);
      pixel[1] = (uint8_t)(g * coverage / 255);
      pixel[2] = (uint8_t)(r * coverage / 255);
      pixel[3] = (uint8_t)coverage;
    }
  }
}

static void round_notice(ShellWindow *window, const AnvilSurfaceShellColors *colors, bool opaque) {
  RECT r = window->notice_rect;
  float radius = (r.bottom - r.top) / 2.0f, border = SDL_max(1.0f, SDL_floorf(window->scale));
  COLORREF edge = ui_mix(colors->button & 0xffffff, colors->text & 0xffffff, 40);
  unsigned bg = window->background;
  for (int y = SDL_max(0, (int)r.top); y < SDL_min((int)r.bottom, window->buffer_h); y++) {
    uint8_t *row = (uint8_t *)window->ui_pixels + (size_t)y * window->ui_w * 4;
    for (int x = SDL_max(0, (int)r.left); x < SDL_min((int)r.right, window->buffer_w); x++) {
      uint8_t *pixel = row + x * 4;
      float px = x + 0.5f, py = y + 0.5f;
      float outer = rounded_coverage(px, py, r.left, r.top, r.right, r.bottom, radius);
      float inner = rounded_coverage(px, py, r.left + border, r.top + border, r.right - border, r.bottom - border,
                                     radius - border);
      float ring = outer - inner;
      float b = GetBValue(edge) * ring + pixel[0] * inner, g = GetGValue(edge) * ring + pixel[1] * inner,
            red = GetRValue(edge) * ring + pixel[2] * inner, a = outer * 255.0f;
      if (opaque) {
        b += (bg >> 16 & 0xff) * (1.0f - outer);
        g += (bg >> 8 & 0xff) * (1.0f - outer);
        red += (bg & 0xff) * (1.0f - outer);
        a = 255.0f;
      }
      pixel[0] = (uint8_t)(b + 0.5f);
      pixel[1] = (uint8_t)(g + 0.5f);
      pixel[2] = (uint8_t)(red + 0.5f);
      pixel[3] = (uint8_t)(a + 0.5f);
    }
  }
}

static void update_ui(ShellWindow *window) {
  ShellProject *project = window->selected;
  controls_geometry(window);
  sync_backdrop(window);
  AnvilSurfaceShellColors colors = shell_colors(window);
  bool focused = window_focused(window);
  if (memcmp(&colors, &window->ui_colors, sizeof(colors)) || focused != window->ui_focused) {
    window->ui_colors = colors;
    window->ui_focused = focused;
    window->ui_hover_dirty = true;
  }
  if (!window->ui_dirty && !window->ui_hover_dirty && window->ui && window->ui_layout_w == window->buffer_w &&
      window->ui_layout_h == window->buffer_h)
    return;
  if (window->buffer_w <= 0 || window->buffer_h <= 0)
    return;
  if (window->ui_layout_w != window->buffer_w || window->ui_layout_h != window->buffer_h) {
    window->ui_layout_w = window->buffer_w;
    window->ui_layout_h = window->buffer_h;
    window->ui_dirty = true;
  }
  /* The layer grows with slack, so a live resize repaints it without reallocating. */
  if (!window->ui || window->ui_w < window->buffer_w || window->ui_h < window->buffer_h) {
    int capacity_w = window->buffer_w + window->buffer_w / 4, capacity_h = window->buffer_h + window->buffer_h / 4;
    SAFE_RELEASE(window->ui);
    if (window->ui_dc) {
      SelectObject(window->ui_dc, window->ui_old_bitmap);
      DeleteObject(window->ui_bitmap);
      DeleteDC(window->ui_dc);
    }
    window->ui_dc = CreateCompatibleDC(NULL);
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = capacity_w;
    info.bmiHeader.biHeight = -capacity_h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    window->ui_bitmap =
        CreateDIBSection(window->ui_dc, &info, DIB_RGB_COLORS, &window->ui_pixels, NULL, 0);
    if (!window->ui_dc || !window->ui_bitmap)
      return;
    window->ui_old_bitmap = SelectObject(window->ui_dc, window->ui_bitmap);
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = capacity_w;
    desc.Height = capacity_h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    SAFE_RELEASE(window->ui_view);
    HRESULT hr = window->device->lpVtbl->CreateTexture2D(window->device, &desc, NULL, &window->ui);
    if (SUCCEEDED(hr))
      hr = window->device->lpVtbl->CreateShaderResourceView(window->device, (ID3D11Resource *)window->ui, NULL,
                                                            &window->ui_view);
    if (FAILED(hr)) {
      fail_gpu(window, "native UI texture creation failed", hr);
      return;
    }
    window->ui_w = capacity_w;
    window->ui_h = capacity_h;
    window->ui_dirty = true;
  }
  HDC dc = window->ui_dc;
  RECT all = {0, 0, window->buffer_w, window->buffer_h};
  RECT titlebar = {window->sidebar_w, 0, window->controls.left, window->controls.bottom};
  RECT dirty[] = {{0, 0, window->sidebar_w, window->buffer_h}, window->controls, window->lifecycle_card, titlebar};
  bool full = window->ui_dirty;
  int dirty_count = (project->state == SHELL_FAILED || project->state == SHELL_DORMANT) ? 4 : 2;
  /* The composite reads the full Project area only while no Project frame covers it, and the notice toast. */
  bool cover = project_area_covered(window);
  HRGN clip = CreateRectRgn(0, 0, 0, 0);
  if (!full) {
    for (int i = 0; i < dirty_count; i++) {
      HRGN part = CreateRectRgnIndirect(&dirty[i]);
      CombineRgn(clip, clip, part, RGN_OR);
      DeleteObject(part);
    }
    SelectClipRgn(dc, clip);
  } else
    SelectClipRgn(dc, NULL);
  ui_fill(dc, all, window->background & 0xffffff);
  RECT strip = {0, 0, window->sidebar_w, window->controls.bottom};
  ui_fill(dc, strip, 0);
  ui_fill(dc, window->controls, 0);
  HFONT font = ui_font(window, 14, FW_NORMAL);
  HGDIOBJ old_font = SelectObject(dc, font);
  SetBkMode(dc, TRANSPARENT);
  /* The recovery button is opaque. The rest of the strip stays transparent. */
  if (sidebar_restart_offered())
    draw_native_button(window, dc, &colors, colors.background, sidebar_restart_rect(window), 5, L"Restart Sidebar",
                       false);
  SetTextColor(dc, colors.text & 0xffffff);
  RECT status = {0, window->buffer_h - (LONG)(40 * window->scale), window->sidebar_w, window->buffer_h};
  DrawTextW(dc,
            shell.sidebar_process && shell.sidebar_process->state == SHELL_FAILED
                ? L"Sidebar failed"
            : project->state == SHELL_FAILED  ? L"!"
            : project->state == SHELL_CLOSING ? L"..."
                                              : L"\x2022",
            -1, &status, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
  /* Glyphs are white coverage here, and tint_coverage colours them. The composite draws hover backgrounds. */
  draw_window_controls(window, dc, RGB(255, 255, 255));
  draw_lifecycle(window, dc, &colors);
  draw_lifecycle_titlebar(window, dc, &colors);
  GdiFlush();
  if (full && window->notice_rect.right > window->notice_rect.left) round_notice(window, &colors, cover);
  /* A state change can create the card for the first time. Upload its new bounds, not the old empty rect. */
  dirty[2] = window->lifecycle_card;
  /* Window controls use premultiplied coverage. Cards and the Sidebar recovery button are opaque copies. */
  if (!sidebar_restart_offered()) tint_coverage(window, strip, colors.text);
  for (int i = 0; i < 3; i++) {
    bool hot = window->hovered_control == i || window->pressed_control == i;
    tint_coverage(window, control_rect(window, i),
                  i == 2 && hot ? colors.close_text : focused ? colors.text : colors.inactive_text);
  }
  RECT uploads[5];
  int upload_count = 0;
  if (full && cover) {
    uploads[upload_count++] = all;
  } else {
    for (int i = 0; i < dirty_count; i++) uploads[upload_count++] = dirty[i];
    if (full) uploads[upload_count++] = window->notice_rect;
  }
  if (full && dirty_count < 4 && lifecycle_titlebar(window)) uploads[upload_count++] = titlebar;
  for (int i = 0; i < upload_count; i++) {
    RECT rect = uploads[i];
    rect.right = SDL_min(rect.right, window->buffer_w);
    rect.bottom = SDL_min(rect.bottom, window->buffer_h);
    if (rect.right <= rect.left || rect.bottom <= rect.top)
      continue;
    D3D11_BOX box = {rect.left, rect.top, 0, rect.right, rect.bottom, 1};
    const uint8_t *pixels = (uint8_t *)window->ui_pixels + ((size_t)rect.top * window->ui_w + rect.left) * 4;
    window->context->lpVtbl->UpdateSubresource(window->context, (ID3D11Resource *)window->ui, 0, &box, pixels,
                                             window->ui_w * 4, 0);
  }
  if (!full) SDL_Log("Shell UI hover upload: regions=%d", dirty_count);
  SelectObject(dc, old_font);
  DeleteObject(font);
  SelectClipRgn(dc, NULL);
  DeleteObject(clip);
  window->ui_dirty = false;
  window->ui_hover_dirty = false;
}

typedef struct {
  float dst[4], src[4], color[4];
  float viewport[2], mode, opacity;
  float lens[4];
} ShellComposeConstants;

enum { COMPOSE_LAYER, COMPOSE_SOLID, COMPOSE_FADE, COMPOSE_LENS, COMPOSE_PILL };

static bool compose_ready(ShellWindow *window) {
  if (window->compose_vs) return true;
  if (window->compose_failed) return false;
  ID3D11Device *device = window->device;
  HRESULT hr = device->lpVtbl->CreateVertexShader(device, shell_compose_vertex_shader,
                                                  sizeof(shell_compose_vertex_shader), NULL, &window->compose_vs);
  if (SUCCEEDED(hr))
    hr = device->lpVtbl->CreatePixelShader(device, shell_compose_pixel_shader, sizeof(shell_compose_pixel_shader),
                                           NULL, &window->compose_ps);
  if (SUCCEEDED(hr)) {
    D3D11_BUFFER_DESC desc = {sizeof(ShellComposeConstants), D3D11_USAGE_DEFAULT, D3D11_BIND_CONSTANT_BUFFER, 0, 0, 0};
    hr = device->lpVtbl->CreateBuffer(device, &desc, NULL, &window->compose_constants);
  }
  if (SUCCEEDED(hr)) {
    D3D11_BLEND_DESC desc = {0};
    desc.RenderTarget[0].BlendEnable = TRUE;
    desc.RenderTarget[0].SrcBlend = desc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    desc.RenderTarget[0].DestBlend = desc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    desc.RenderTarget[0].BlendOp = desc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    desc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    hr = device->lpVtbl->CreateBlendState(device, &desc, &window->compose_blend);
  }
  if (SUCCEEDED(hr)) {
    D3D11_RASTERIZER_DESC desc = {0};
    desc.FillMode = D3D11_FILL_SOLID;
    desc.CullMode = D3D11_CULL_NONE;
    desc.DepthClipEnable = TRUE;
    hr = device->lpVtbl->CreateRasterizerState(device, &desc, &window->compose_raster);
  }
  if (FAILED(hr)) {
    SAFE_RELEASE(window->compose_vs);
    SAFE_RELEASE(window->compose_ps);
    SAFE_RELEASE(window->compose_constants);
    SAFE_RELEASE(window->compose_blend);
    SAFE_RELEASE(window->compose_raster);
    window->compose_failed = true;
    SDL_Log("Shell blending unavailable: 0x%08lx; transparent layers are copied", (unsigned long)hr);
    return false;
  }
  return true;
}

/* Draws one rect into dst: a premultiplied layer, a solid premultiplied colour, a layer as opaque at `opacity`,
 * or the Peek lens with `lens` = {inner radius, frame width, glow depth, glow strength} in `color`. */
static void compose_draw(ShellWindow *window, int mode, ID3D11ShaderResourceView *view, RECT dst, int src_x,
                         int src_y, const float color[4], float opacity, const float lens[4]) {
  dst.right = SDL_min(dst.right, window->buffer_w);
  dst.bottom = SDL_min(dst.bottom, window->buffer_h);
  if (dst.right <= dst.left || dst.bottom <= dst.top || !compose_ready(window)) return;
  ID3D11DeviceContext *context = window->context;
  ShellComposeConstants constants = {
      {(float)dst.left, (float)dst.top, (float)dst.right, (float)dst.bottom},
      {(float)src_x, (float)src_y, 0, 0},
      {color ? color[0] : 0, color ? color[1] : 0, color ? color[2] : 0, color ? color[3] : 0},
      {(float)window->buffer_w, (float)window->buffer_h},
      (float)mode,
      opacity,
      {lens ? lens[0] : 0, lens ? lens[1] : 0, lens ? lens[2] : 0, lens ? lens[3] : 0}};
  context->lpVtbl->UpdateSubresource(context, (ID3D11Resource *)window->compose_constants, 0, NULL, &constants, 0,
                                     0);
  D3D11_VIEWPORT viewport = {0, 0, (float)window->buffer_w, (float)window->buffer_h, 0, 1};
  context->lpVtbl->OMSetRenderTargets(context, 1, &window->rtv, NULL);
  context->lpVtbl->OMSetBlendState(context, window->compose_blend, NULL, 0xffffffff);
  context->lpVtbl->RSSetViewports(context, 1, &viewport);
  context->lpVtbl->RSSetState(context, window->compose_raster);
  context->lpVtbl->IASetInputLayout(context, NULL);
  context->lpVtbl->IASetPrimitiveTopology(context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
  context->lpVtbl->VSSetShader(context, window->compose_vs, NULL, 0);
  context->lpVtbl->VSSetConstantBuffers(context, 0, 1, &window->compose_constants);
  context->lpVtbl->PSSetShader(context, window->compose_ps, NULL, 0);
  context->lpVtbl->PSSetConstantBuffers(context, 0, 1, &window->compose_constants);
  context->lpVtbl->PSSetShaderResources(context, 0, 1, &view);
  context->lpVtbl->Draw(context, 4, 0);
  ID3D11ShaderResourceView *none = NULL;
  context->lpVtbl->PSSetShaderResources(context, 0, 1, &none);
}

/* Blends a premultiplied layer, or a solid premultiplied colour when view is NULL, into dst. */
static void compose_rect(ShellWindow *window, ID3D11ShaderResourceView *view, RECT dst, int src_x, int src_y,
                         const float color[4]) {
  compose_draw(window, view ? COMPOSE_LAYER : COMPOSE_SOLID, view, dst, src_x, src_y, color, 1.0f, NULL);
}

static ID3D11ShaderResourceView *presentation_view(ShellWindow *window, ShellPresentation *surface) {
  if (surface->view && surface->view_texture == surface->surface) return surface->view;
  SAFE_RELEASE(surface->view);
  surface->view_texture = NULL;
  if (!surface->surface) return NULL;
  HRESULT hr = window->device->lpVtbl->CreateShaderResourceView(window->device, (ID3D11Resource *)surface->surface,
                                                                NULL, &surface->view);
  if (FAILED(hr)) {
    SDL_Log("Shell layer view creation failed: 0x%08lx", (unsigned long)hr);
    return NULL;
  }
  surface->view_texture = surface->surface;
  return surface->view;
}

static void copy_ui(ShellWindow *window, RECT rect);
static void blend_ui(ShellWindow *window, RECT rect) {
  if (window->ui_view && compose_ready(window))
    compose_rect(window, window->ui_view, rect, rect.left, rect.top, NULL);
  else
    copy_ui(window, rect);
}

static void copy_ui(ShellWindow *window, RECT rect) {
  if (!window->ui || rect.right <= rect.left || rect.bottom <= rect.top)
    return;
  D3D11_BOX box = {rect.left, rect.top, 0, rect.right, rect.bottom, 1};
  window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)window->backbuffer, 0,
                                               rect.left, rect.top, 0, (ID3D11Resource *)window->ui,
                                               0, &box);
}

/* Writes the composed backbuffer for an isolated probe. */
static void capture_backbuffer(ShellWindow *window) {
  unsigned index = window->capture;
  window->capture = 0;
  const char *directory = SDL_getenv("ANVIL_SHELL_CAPTURE_DIR");
  if (!directory) return;
  D3D11_TEXTURE2D_DESC desc;
  window->backbuffer->lpVtbl->GetDesc(window->backbuffer, &desc);
  desc.Usage = D3D11_USAGE_STAGING;
  desc.BindFlags = 0;
  desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  desc.MiscFlags = 0;
  ID3D11Texture2D *staging = NULL;
  if (FAILED(window->device->lpVtbl->CreateTexture2D(window->device, &desc, NULL, &staging))) return;
  window->context->lpVtbl->CopyResource(window->context, (ID3D11Resource *)staging,
                                        (ID3D11Resource *)window->backbuffer);
  D3D11_MAPPED_SUBRESOURCE mapped;
  if (SUCCEEDED(window->context->lpVtbl->Map(window->context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0,
                                             &mapped))) {
    char path[MAX_PATH];
    SDL_snprintf(path, sizeof(path), "%s\\capture-%u.bmp", directory, index);
    FILE *file = fopen(path, "wb");
    if (file) {
      BITMAPFILEHEADER header = {0x4d42, 0, 0, 0, sizeof(BITMAPFILEHEADER) + sizeof(BITMAPINFOHEADER)};
      BITMAPINFOHEADER info = {sizeof(info), (LONG)desc.Width, -(LONG)desc.Height, 1, 32, BI_RGB};
      header.bfSize = header.bfOffBits + desc.Width * desc.Height * 4;
      fwrite(&header, sizeof(header), 1, file);
      fwrite(&info, sizeof(info), 1, file);
      for (UINT y = 0; y < desc.Height; y++)
        fwrite((uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch, 4, desc.Width, file);
      fclose(file);
      SDL_Log("Shell probe capture written: %s", path);
    }
    window->context->lpVtbl->Unmap(window->context, (ID3D11Resource *)staging, 0);
  }
  SAFE_RELEASE(staging);
}

static VOID CALLBACK presentation_ready(void *context, BOOLEAN timed_out) {
  (void)timed_out;
  ShellWindow *window = context;
  SDL_Event event = {0};
  event.type = shell.event_type;
  event.user.code = SHELL_EVENT_PRESENT_READY;
  /* Queued notifications can outlive the Window. Never send its pointer to the UI thread. */
  event.user.windowID = window->id;
  SDL_PushEvent(&event);
}

static float ease_out(float t) {
  t = 1.0f - t;
  return 1.0f - t * t * t;
}

static float tween_value(const ShellTween *tween, Uint64 now) {
  if (!tween->start) return tween->to;
  float t = (float)(now - tween->start) / ((float)tween->ms * SDL_NS_PER_MS);
  return t >= 1.0f ? tween->to : tween->from + (tween->to - tween->from) * ease_out(SDL_max(0.0f, t));
}

static bool tween_running(const ShellTween *tween, Uint64 now) {
  return tween->start && now - tween->start < (Uint64)tween->ms * SDL_NS_PER_MS;
}

static void tween_to(ShellTween *tween, float to, Uint32 ms) {
  if (tween->to == to) return;
  Uint64 now = SDL_GetTicksNS();
  tween->from = tween_value(tween, now);
  tween->to = to;
  tween->start = now;
  tween->ms = ms;
}

static bool peek_active(const ShellWindow *window) {
  return window->peek || window->peek_blank;
}

static bool peek_animating(ShellWindow *window) {
  Uint64 now = SDL_GetTicksNS();
  return window->fade_start || tween_running(&window->lens, now) || tween_running(&window->veil, now);
}

/* The Project area that the user sees: right of the Sidebar. */
static RECT peek_area(ShellWindow *window) {
  return (RECT){window->sidebar_w, 0, window->buffer_w, window->buffer_h};
}

static void release_fade(ShellWindow *window) {
  SAFE_RELEASE(window->fade_view);
  SAFE_RELEASE(window->fade_from);
  SAFE_RELEASE(window->fade_last);
  window->fade_w = window->fade_h = 0;
  window->fade_ready = false;
  window->fade_start = 0;
}

static bool ensure_fade(ShellWindow *window) {
  if (window->fade_last && window->fade_w == window->buffer_w && window->fade_h == window->buffer_h) return true;
  release_fade(window);
  if (window->buffer_w <= 0 || window->buffer_h <= 0) return false;
  D3D11_TEXTURE2D_DESC desc = {0};
  desc.Width = (UINT)window->buffer_w;
  desc.Height = (UINT)window->buffer_h;
  desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
  ID3D11Device *device = window->device;
  HRESULT hr = device->lpVtbl->CreateTexture2D(device, &desc, NULL, &window->fade_last);
  if (SUCCEEDED(hr)) hr = device->lpVtbl->CreateTexture2D(device, &desc, NULL, &window->fade_from);
  if (SUCCEEDED(hr))
    hr = device->lpVtbl->CreateShaderResourceView(device, (ID3D11Resource *)window->fade_from, NULL,
                                                  &window->fade_view);
  if (FAILED(hr)) {
    SDL_Log("Shell Peek transitions unavailable: 0x%08lx", (unsigned long)hr);
    release_fade(window);
    return false;
  }
  window->fade_w = window->buffer_w;
  window->fade_h = window->buffer_h;
  return true;
}

/* Keeps the composed Project area while a Peek can start or shows, so the next change fades from it. */
static void keep_peek_frame(ShellWindow *window) {
  if (!window->sidebar_focused && !peek_active(window) && !window->fade_start) {
    window->fade_ready = false;
    return;
  }
  if (!ensure_fade(window)) return;
  RECT area = peek_area(window);
  if (area.right <= area.left || area.bottom <= area.top) return;
  D3D11_BOX box = {(UINT)area.left, (UINT)area.top, 0, (UINT)area.right, (UINT)area.bottom, 1};
  window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)window->fade_last, 0,
                                                 (UINT)area.left, (UINT)area.top, 0,
                                                 (ID3D11Resource *)window->backbuffer, 0, &box);
  window->fade_ready = true;
}

static void continue_slide(ShellWindow *window);

/* Fades the last composed Project area out over the next content. It drifts against the cursor's move, so the
 * new row's content seems to come from where the cursor went. */
static void start_peek_fade(ShellWindow *window, int direction) {
  window->frame_present_pending = true;
  if (window->shown && !window->render_failed) continue_slide(window);
  if (!window->fade_ready || !window->fade_from || window->render_failed) return;
  window->context->lpVtbl->CopyResource(window->context, (ID3D11Resource *)window->fade_from,
                                        (ID3D11Resource *)window->fade_last);
  window->fade_direction = direction;
  window->fade_start = SDL_GetTicksNS();
}

static float color_channel(uint32_t c, int shift, float alpha) {
  return (float)(c >> shift & 0xff) / 255.0f * alpha;
}

/* The Peek's layers over the Project area: the dim of a row without content, the fading previous content, the lens
 * and the bead. The lens is an accent frame with a glow that tells the user that the area shows a Peek. The bead
 * joins it to the Sidebar's cursor row, and follows the cursor. */
static void compose_peek(ShellWindow *window, POINT content_at) {
  Uint64 now = SDL_GetTicksNS();
  RECT area = peek_area(window);
  if (area.right <= area.left || area.bottom <= area.top) return;
  float veil = tween_value(&window->veil, now) * 0.62f;
  if (veil > 0.0f) {
    uint32_t c = window->background;
    float dim[4] = {color_channel(c, 0, veil), color_channel(c, 8, veil), color_channel(c, 16, veil), veil};
    compose_rect(window, NULL, area, 0, 0, dim);
  }
  if (window->fade_start) {
    float t = (float)(now - window->fade_start) / ((float)SHELL_PEEK_FADE_MS * SDL_NS_PER_MS);
    if (t >= 1.0f) {
      window->fade_start = 0;
    } else {
      float eased = ease_out(t);
      int drift = (int)(-window->fade_direction * SHELL_PEEK_DRIFT_POINTS * window->scale * eased);
      RECT dst = area;
      int src_y = area.top;
      if (drift < 0) {
        dst.bottom += drift;
        src_y -= drift;
      } else {
        dst.top += drift;
      }
      compose_draw(window, COMPOSE_FADE, window->fade_view, dst, area.left, src_y, NULL, 1.0f - eased, NULL);
    }
  }
  keep_peek_frame(window);
  float lens = tween_value(&window->lens, now);
  if (lens <= 0.0f) return;
  uint32_t c = window->ui_colors.accent;
  float a = lens * (c >> 24) / 255.0f;
  float color[4] = {color_channel(c, 0, a), color_channel(c, 8, a), color_channel(c, 16, a), a};
  float scale = window->scale;
  float frame = SDL_max(1.0f, SDL_floorf(2.0f * scale + 0.5f));
  /* The lens frames the Peek Pane when the frame names one, and the group's other Panes dim. The bead stays at the
   * Sidebar's edge, beside the cursor row. */
  RECT lens_area = area;
  AnvilSurfaceArea pane = window->peek_pane_area;
  if (pane.w > 0 && pane.h > 0) {
    RECT mark = {content_at.x + pane.x, content_at.y + pane.y, content_at.x + pane.x + pane.w,
                 content_at.y + pane.y + pane.h};
    if (!IntersectRect(&lens_area, &area, &mark)) lens_area = area;
  }
  if (!EqualRect(&lens_area, &area)) {
    uint32_t back = window->background;
    float alpha = 0.4f * lens;
    float dim[4] = {color_channel(back, 0, alpha), color_channel(back, 8, alpha), color_channel(back, 16, alpha),
                    alpha};
    RECT around[4] = {{area.left, area.top, area.right, lens_area.top},
                      {area.left, lens_area.bottom, area.right, area.bottom},
                      {area.left, lens_area.top, lens_area.left, lens_area.bottom},
                      {lens_area.right, lens_area.top, area.right, lens_area.bottom}};
    for (int k = 0; k < 4; k++)
      if (around[k].right > around[k].left && around[k].bottom > around[k].top)
        compose_rect(window, NULL, around[k], 0, 0, dim);
  }
  /* The glow grows in from the edges as the lens appears. */
  float shape[4] = {14.0f * scale, frame, 72.0f * scale * lens, 0.22f};
  compose_draw(window, COMPOSE_LENS, NULL, lens_area, 0, 0, color, 1.0f, shape);
  float top = window->bead_top, bottom = window->bead_bottom;
  if (bottom - top < 2.0f * scale) return;
  float glow = 6.0f * scale, width = 2.0f * frame;
  RECT bead = {area.left - (LONG)glow, (LONG)(top - glow), area.left + (LONG)(width + glow), (LONG)(bottom + glow)};
  float pill[4] = {width * 0.5f, glow, 0, 0.5f};
  compose_draw(window, COMPOSE_PILL, NULL, bead, 0, 0, color, 1.0f, pill);
}

/* Each Present must take one signal from the frame latency waitable. A Present without one, as in a live
 * resize, leaves a spare signal for the life of the swapchain. Frames then queue behind each other for several
 * refreshes, and typing shows late. Spare signals pay that debt first. */
static bool take_present_signal(ShellWindow *window) {
  while (WaitForSingleObject(window->present_ready_event, 0) == WAIT_OBJECT_0) {
    if (!window->present_debt) return true;
    window->present_debt--;
  }
  return false;
}

static void composite_and_present(ShellWindow *window) {
  ShellProject *project = window->selected;
  if (window->render_failed) { InvalidateRect(window->hwnd, NULL, FALSE); return; }
  if (!window->rtv)
    return;
  /* Keep collecting input and surfaces while DXGI waits for presentation capacity.
   * Compose only when ready, so the queued frame contains the newest surfaces. */
  bool paired = window->present_ready || (!window->present_wait && take_present_signal(window));
  if (!paired && !window->live_resize) {
    window->frame_present_pending = true;
    if (!window->present_wait &&
        !RegisterWaitForSingleObject(&window->present_wait, window->present_ready_event,
                                     presentation_ready, window, INFINITE, WT_EXECUTEONLYONCE))
      fail_gpu(window, "presentation wait failed", HRESULT_FROM_WIN32(GetLastError()));
    return;
  }
  window->present_ready = false;
  window->frame_present_pending = false;
  anvil_timing_note("compose-begin", window->id, 0, 0);
  sync_backdrop(window);
  uint32_t background = window->background;
  const FLOAT clear[4] = {(background & 0xff) / 255.0f, (background >> 8 & 0xff) / 255.0f,
                          (background >> 16 & 0xff) / 255.0f, 1.0f};
  window->context->lpVtbl->ClearRenderTargetView(window->context, window->rtv, clear);
  /* A Peek shows its target's frame in place of the Selected Project's frame. */
  bool peeking = window->peek_shown && window->peek_presentation.have_surface;
  ShellPresentation *content = peeking ? &window->peek_presentation : &window->project_presentation;
  /* Where the Project's frame lies in the backbuffer, and the backbuffer area it covers. */
  POINT content_at = {0, 0};
  RECT content_area = {0, 0, 0, 0};
  if (content->have_surface) {
    const AnvilSurfaceConfigure *config = peeking ? &window->peek_config
                                          : content->held ? &content->held_config : &project->last_config;
    /* A frame of the current size anchors the content. While a live resize waits for one, the old frame keeps
     * its screen position and the Project background fills the rest. */
    POINT origin = {config->origin_x, config->origin_y};
    ClientToScreen(window->hwnd, &origin);
    int x = config->origin_x, y = config->origin_y;
    bool current = content->surface_w == config->pixel_w && content->surface_h == config->pixel_h;
    if (current || !window->live_resize || !content->anchored) {
      content->anchor = origin;
      content->anchored = current;
    } else {
      x += content->anchor.x - origin.x;
      y += content->anchor.y - origin.y;
    }
    x += SDL_max(0, (window->sidebar_floating ? 0 : window->sidebar_w) - content->content_x);
    /* Clip to the Project area of the backbuffer. */
    int left = SDL_max(x, config->origin_x), top = SDL_max(y, config->origin_y);
    int right = SDL_min(x + content->surface_w, config->origin_x + config->pixel_w);
    int bottom = SDL_min(y + content->surface_h, config->origin_y + config->pixel_h);
    right = SDL_min(right, window->buffer_w);
    bottom = SDL_min(bottom, window->buffer_h);
    content_at = (POINT){x, y};
    content_area = (RECT){left, top, right, bottom};
    if (right > left && bottom > top) {
      D3D11_BOX box = {(UINT)(left - x), (UINT)(top - y), 0, (UINT)(right - x), (UINT)(bottom - y), 1};
      window->context->lpVtbl->CopySubresourceRegion(
          window->context, (ID3D11Resource *)window->backbuffer, 0, (UINT)left, (UINT)top, 0,
          (ID3D11Resource *)content->surface, 0, &box);
    }
  }
  update_ui(window);
  /* Layers: the Project backdrop and UI, the Sidebar, the Project's overlay dim over the Sidebar, then the
   * native strip and window controls. A transparent Sidebar shows the Project's wallpaper under it. */
  ShellPresentation *sidebar = &window->sidebar_presentation;
  bool sidebar_backdrop = sidebar_backdrop_shown(window);
  if (sidebar_backdrop) {
    D3D11_BOX box = {0, 0, 0, (UINT)SDL_min(window->buffer_w, sidebar->surface_w),
                     (UINT)SDL_min(window->buffer_h, sidebar->surface_h), 1};
    window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)window->backbuffer, 0, 0, 0,
                                                   0, (ID3D11Resource *)sidebar->surface, 0, &box);
  } else if (sidebar->have_surface && shell.sidebar_process && shell.sidebar_process->state != SHELL_FAILED) {
    /* A sliding Sidebar moves left. Its surface keeps the open width, and the Window shows its right part. */
    int slide = window->sidebar_full_w - window->sidebar_w;
    RECT rect = {0, 0, SDL_min(window->sidebar_w, sidebar->surface_w - slide),
                 SDL_min(window->buffer_h, sidebar->surface_h)};
    ID3D11ShaderResourceView *view = sidebar->transparent ? presentation_view(window, sidebar) : NULL;
    if (rect.right <= 0 || rect.bottom <= 0) {
    } else if (view && compose_ready(window)) {
      if (window->sidebar_floating) {
        float opaque[4] = {(background & 0xff) / 255.0f, (background >> 8 & 0xff) / 255.0f,
                           (background >> 16 & 0xff) / 255.0f, 1.0f};
        compose_rect(window, NULL, rect, 0, 0, opaque);
      }
      compose_rect(window, view, rect, slide, 0, NULL);
    } else {
      D3D11_BOX box = {(UINT)slide, 0, 0, (UINT)(slide + rect.right), (UINT)rect.bottom, 1};
      window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)window->backbuffer, 0,
                                                     0, 0, 0, (ID3D11Resource *)sidebar->surface, 0, &box);
    }
  } else {
    copy_ui(window, (RECT){0, window->controls.bottom, window->sidebar_w, window->buffer_h});
  }
  compose_peek(window, content_at);
  if (overlay_covers_sidebar(window)) {
    uint32_t c = window->overlay;
    float a = (c >> 24) / 255.0f;
    float dim[4] = {(c & 0xff) / 255.0f * a, (c >> 8 & 0xff) / 255.0f * a, (c >> 16 & 0xff) / 255.0f * a, a};
    compose_rect(window, NULL, (RECT){0, 0, window->sidebar_w, window->buffer_h}, 0, 0, dim);
    /* Modal UI that extends over the Sidebar, such as a popup and a warning bar, shows above it and its dim. The
     * Project draws each area's own dim. A held frame belongs to the previous Project, so its areas do not apply. */
    RECT sidebar_area = {0, 0, window->sidebar_w, window->buffer_h};
    for (int i = 0; i < ANVIL_SURFACE_RAISED_MAX && !content->held && !peeking; i++) {
      RECT raised = {content->raised[i].left + content_at.x, content->raised[i].top + content_at.y,
                     content->raised[i].right + content_at.x, content->raised[i].bottom + content_at.y}, shown;
      if (!IntersectRect(&shown, &raised, &sidebar_area) || !IntersectRect(&shown, &shown, &content_area)) continue;
      D3D11_BOX box = {(UINT)(shown.left - content_at.x), (UINT)(shown.top - content_at.y), 0,
                       (UINT)(shown.right - content_at.x), (UINT)(shown.bottom - content_at.y), 1};
      window->context->lpVtbl->CopySubresourceRegion(
          window->context, (ID3D11Resource *)window->backbuffer, 0, (UINT)shown.left, (UINT)shown.top, 0,
          (ID3D11Resource *)content->surface, 0, &box);
    }
  }
  if (sidebar_restart_offered())
    copy_ui(window, sidebar_restart_rect(window));
  else
    blend_ui(window, (RECT){0, 0, window->sidebar_w, window->controls.bottom});
  if (lifecycle_titlebar(window) && !sidebar_backdrop && !peeking)
    copy_ui(window, (RECT){window->sidebar_w, 0, window->controls.left, window->controls.bottom});
  int hot = window->pressed_control >= 0 ? window->pressed_control : window->hovered_control;
  if (hot >= 0 && hot < 3) {
    AnvilSurfaceShellColors colors = window->ui_colors;
    uint32_t c = window->pressed_control >= 0 ? (hot == 2 ? colors.close_pressed : colors.pressed)
                                              : (hot == 2 ? colors.close_hover : colors.hover);
    float a = (c >> 24) / 255.0f;
    float fill[4] = {(c & 0xff) / 255.0f * a, (c >> 8 & 0xff) / 255.0f * a, (c >> 16 & 0xff) / 255.0f * a, a};
    compose_rect(window, NULL, control_rect(window, hot), 0, 0, fill);
  }
  blend_ui(window, window->controls);
  if (peeking) {
  } else if (project_area_covered(window))
    copy_ui(window, (RECT){window->sidebar_w, window->controls.bottom, window->buffer_w, window->buffer_h});
  else if (project->state == SHELL_FAILED)
    blend_ui(window, window->lifecycle_card);
  if (window->notice[0] && !project_area_covered(window)) blend_ui(window, window->notice_rect);
  /* A Sidebar popup, such as a menu, shows above everything. */
  if (sidebar_popup_shown(window)) {
    int slide = window->sidebar_full_w - window->sidebar_w;
    RECT client = {0, 0, window->buffer_w, window->buffer_h};
    ID3D11ShaderResourceView *view = sidebar->transparent ? presentation_view(window, sidebar) : NULL;
    for (int i = 0; i < ANVIL_SURFACE_RAISED_MAX; i++) {
      RECT raised = {sidebar->raised[i].left - slide, sidebar->raised[i].top, sidebar->raised[i].right - slide,
                     sidebar->raised[i].bottom}, shown;
      if (!IntersectRect(&shown, &raised, &client)) continue;
      shown.right = SDL_min(shown.right, sidebar->surface_w - slide);
      shown.bottom = SDL_min(shown.bottom, sidebar->surface_h);
      if (shown.right <= shown.left || shown.bottom <= shown.top) continue;
      if (view && compose_ready(window)) {
        compose_rect(window, view, shown, shown.left + slide, shown.top, NULL);
      } else {
        D3D11_BOX box = {(UINT)(shown.left + slide), (UINT)shown.top, 0, (UINT)(shown.right + slide),
                         (UINT)shown.bottom, 1};
        window->context->lpVtbl->CopySubresourceRegion(window->context, (ID3D11Resource *)window->backbuffer, 0,
                                                       (UINT)shown.left, (UINT)shown.top, 0,
                                                       (ID3D11Resource *)sidebar->surface, 0, &box);
      }
    }
  }
  if (window->capture) capture_backbuffer(window);
  anvil_latency_probe_stage("present-begin");
  anvil_timing_note("present-begin", window->id, 0, 0);
  /* Like a direct window, a live resize step does not wait for vertical blank. */
  HRESULT hr = window->swapchain->lpVtbl->Present(window->swapchain, window->live_resize ? 0 : 1, 0);
  anvil_latency_probe_stage("present-end");
  anvil_timing_note("present-end", window->id, (uint32_t)hr, 0);
  if (take_fault(FAULT_PRESENT))
    hr = DXGI_ERROR_DEVICE_REMOVED;
  if (FAILED(hr)) {
    fail_gpu(window, "presentation failed", hr);
    return;
  }
  if (!paired) window->present_debt++;
  if (anvil_latency_probe_enabled()) {
    UINT count = 0;
    window->swapchain->lpVtbl->GetLastPresentCount(window->swapchain, &count);
    anvil_latency_probe_presented(window->frame_input_seq, count);
  }
}

static void note_latency_probe_shown(ShellWindow *window) {
  DXGI_FRAME_STATISTICS stats;
  if (window->swapchain && SUCCEEDED(window->swapchain->lpVtbl->GetFrameStatistics(window->swapchain, &stats)))
    anvil_latency_probe_shown(stats.PresentCount, (uint64_t)stats.SyncQPCTime.QuadPart);
}

static void finish_latency_probe(void) {
  for (ShellProject *project = shell.projects; project; project = project->next)
    if (project->process.hProcess) anvil_process_terminate(project->process.hProcess, 0);
  if (shell.sidebar_process && shell.sidebar_process->process.hProcess)
    anvil_process_terminate(shell.sidebar_process->process.hProcess, 0);
  shell_exit(anvil_latency_probe_succeeded() ? 0 : 1);
}

/* Copies the newest published frame into the private surface texture. */
static void leave_sidebar(ShellWindow *window);

static bool load_pending_frame(ShellProject *project, ShellPresentation *surface,
                               AnvilSurfaceFrame *frame) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return false;
  SDL_LockMutex(project->lock);
  bool pending = project->frame_pending;
  *frame = project->latest_frame;
  project->frame_pending = false;
  SDL_UnlockMutex(project->lock);
  if (window->render_failed || project->state == SHELL_FAILED || !project->last_config.render_enabled)
    return false;
  if (!pending) return false;
  anvil_timing_note("frame-load-begin", frame->generation, project->id, project->sidebar);
  if (!anvil_surface_frame_matches(&project->last_config, frame)) {
    set_surface_busy(window, surface, false);
    /* A slow Project trails every configure during a drag. Its frames still show it is responsive. */
    if (surface == &window->project_presentation && window->live_resize)
      window->resize_wait_disabled = false;
    SDL_Log("Shell discarded stale frame: configuration=%llu current=%llu Pane_request=%llu required=%llu; last safe frame=%s",
            (unsigned long long)frame->configuration,
            (unsigned long long)project->last_config.configuration,
            (unsigned long long)frame->pane_request,
            (unsigned long long)project->last_config.pane_request,
            surface->have_surface ? "retained" : "none");
    return false;
  }
  char prefix[80];
  SDL_snprintf(prefix, sizeof(prefix),
               frame->kind == ANVIL_SURFACE_FRAME_D3D11 ? "Local\\AnvilSurface-%lu-"
                                                        : "Local\\AnvilSurfaceMemory-%lu-",
               project->process.dwProcessId);
  size_t prefix_length = strlen(prefix);
  if (strncmp(frame->name, prefix, prefix_length) || !frame->name[prefix_length] ||
      strspn(frame->name + prefix_length, "0123456789") != strlen(frame->name + prefix_length)) {
    fail_connection(project, "unowned frame resource name");
    return false;
  }
  surface->busy = false;
  bool loaded = frame->kind == ANVIL_SURFACE_FRAME_D3D11 ? load_d3d11_frame(project, surface, frame)
                : frame->kind == ANVIL_SURFACE_FRAME_SHARED_MEMORY
                    ? load_memory_frame(project, surface, frame)
                    : false;
  if (!loaded) {
    anvil_timing_note("frame-load-deferred", frame->generation, project->id, surface->busy);
    set_surface_busy(window, surface, surface->busy);
    if (surface->busy) {
      SDL_LockMutex(project->lock);
      if (project->latest_frame.generation == frame->generation)
        project->frame_pending = true;
      SDL_UnlockMutex(project->lock);
    } else if (project->state != SHELL_FAILED && !window->render_failed) {
      HRESULT removed = window->device->lpVtbl->GetDeviceRemovedReason(window->device);
      if (FAILED(removed))
        fail_gpu(window, "surface device failed", removed);
      else
        fail_connection(project, "surface resource unavailable or invalid");
    }
    return false;
  }
  set_surface_busy(window, surface, false);
  anvil_timing_note("frame-load-end", frame->generation, project->id, project->sidebar);
  surface->have_surface = true;
  surface->content_x = project->last_config.content_x;
  if (project->pane_request) {
    SDL_Log("Shell presented Pane request: Project=%u request=%llu", project->id,
            (unsigned long long)project->pane_request);
    project->pane_request = project->last_config.pane_request = 0;
  }
  if (surface->held) {
    surface->held = false;
    KillTimer(window->hwnd, SHELL_SELECTION_HOLD_TIMER);
    SDL_Log("Shell replaced the previous Project's frame: Window=%u Project=%u after %.1f ms", window->id,
            project->id, (double)(SDL_GetTicksNS() - surface->held_since) / SDL_NS_PER_MS);
  }
  if (surface == &window->project_presentation && frame->background)
    apply_background(window, frame->background);
  bool transparent = frame->kind == ANVIL_SURFACE_FRAME_D3D11 && (frame->background >> 24) == 0;
  if (surface == &window->sidebar_presentation && transparent != surface->transparent)
    SDL_Log("Shell Sidebar layer: Window=%u transparent=%d", window->id, transparent);
  surface->transparent = transparent;
  if (surface == &window->sidebar_presentation && surface->backdrop != (bool)project->last_config.backdrop) {
    surface->backdrop = project->last_config.backdrop;
    window->ui_dirty = true;
    SDL_Log("Shell Sidebar backdrop: Window=%u shown=%d", window->id, surface->backdrop);
  }
  bool popup = sidebar_popup_shown(window);
  for (int i = 0; i < ANVIL_SURFACE_RAISED_MAX; i++) {
    const AnvilSurfaceArea *area = &frame->raised[i];
    surface->raised[i] = (RECT){area->x, area->y, area->x + SDL_max(0, area->w), area->y + SDL_max(0, area->h)};
  }
  if (popup != sidebar_popup_shown(window))
    SDL_Log("Shell Sidebar popup: Window=%u shown=%d", window->id, !popup);
  if (surface == &window->project_presentation) {
    if (!(window->overlay >> 24) != !(frame->overlay >> 24))
      SDL_Log("Shell Window overlay: id=%u shown=%d", window->id, (frame->overlay >> 24) != 0);
    window->overlay = frame->overlay;
    if (overlay_covers_sidebar(window)) leave_sidebar(window);
  }
  /* A fresh Project frame shows the Project is responsive again, so resize steps wait for it once more.
   * During a drag frames trail the window size, so requiring an exact match kept waiting off for the rest
   * of the drag and presented stale content. */
  if (surface == &window->project_presentation &&
      (window->live_resize || (surface->surface_w == window->buffer_w && surface->surface_h == window->buffer_h))) {
    window->resize_wait_disabled = false;
  }
  return true;
}

static bool wait_for_surface_size(ShellWindow *window, int width, int height) {
  ShellProject *project = window->selected;
  Uint64 deadline = SDL_GetTicksNS() + SHELL_RESIZE_WAIT_MS * SDL_NS_PER_MS;
  bool matched = false;
  SDL_LockMutex(project->lock);
  for (;;) {
    if (project->frame_pending && project->latest_frame.width == width &&
        project->latest_frame.height == height) {
      matched = true;
      break;
    }
    Uint64 now = SDL_GetTicksNS();
    if (now >= deadline) break;
    SDL_WaitConditionTimeout(project->frame_cond, project->lock,
                             (Sint32)SDL_max(1, (deadline - now) / SDL_NS_PER_MS));
  }
  SDL_UnlockMutex(project->lock);
  return matched;
}

/* Runs inside WM_SIZE, so Windows shows the new window size only together
 * with surface content of that size. This is how the direct window stays
 * smooth during live resize. */
static void resize_step(ShellWindow *window) {
  ShellProject *project = window->selected;
  resize_buffers(window);
  send_configure(project);
  if (window->sidebar && shell.sidebar_process)
    send_configure(window->sidebar_client);
  int width = window->buffer_w, height = window->buffer_h;
  bool stale = !window->project_presentation.have_surface || window->project_presentation.held ||
               window->project_presentation.surface_w != width ||
               window->project_presentation.surface_h != height;
  Uint64 started = SDL_GetTicksNS();
  bool waited = stale && project->connected && window->shown && !window->resize_wait_disabled;
  if (waited && !wait_for_surface_size(window, width, height)) {
    window->resize_wait_disabled = true;
    SDL_Log("Anvil shell resize to %dx%d timed out waiting for the surface", width, height);
  }
  AnvilSurfaceFrame frame;
  load_pending_frame(window->selected, &window->project_presentation, &frame);
  if (window->shown) composite_and_present(window);
  if (window->live_resize)
    SDL_Log("Shell resize step: Window=%u target=%dx%d presented=%dx%d matched=%d waited=%d wait_ms=%.1f",
            window->id, width, height, window->project_presentation.surface_w,
            window->project_presentation.surface_h,
            window->project_presentation.surface_w == width && window->project_presentation.surface_h == height,
            waited, (double)(SDL_GetTicksNS() - started) / SDL_NS_PER_MS);
}

static void handle_peek_frame(ShellWindow *window);

static void handle_frame(ShellWindow *window) {
  ShellProject *project = window->selected;
  /* The Selected Project's frames show its Peek while it draws one. */
  if (window->peek_presentation.busy || window->peek == project) handle_peek_frame(window);
  if (window->peek == project) return;
  AnvilSurfaceFrame frame;
  if (!load_pending_frame(window->selected, &window->project_presentation, &frame))
    return;
  if (project->state == SHELL_STARTING) {
    SDL_Log("Anvil shell showing its first %s frame %dx%d",
            frame.kind == ANVIL_SURFACE_FRAME_D3D11 ? "d3d11" : "memory",
            window->project_presentation.surface_w, window->project_presentation.surface_h);
    set_state(project, SHELL_READY);
  }
  /* SDL drains callback events before it polls Windows input again. Presenting here can keep that drain
   * busy for several refresh intervals while the Project and Sidebar publish more frames. */
  window->frame_present_pending = true;
  window->frame_input_seq = frame.input_seq;
  if (project->state == SHELL_READY && !project->close_requested_ns)
    anvil_latency_probe_start(window->window, finish_latency_probe);
}
/* ------------------------------------------------------------------------ */
/* Peek                                                                     */

static void release_presentation(ShellPresentation *surface) {
  SAFE_RELEASE(surface->view);
  SAFE_RELEASE(surface->shared_mutex);
  SAFE_RELEASE(surface->shared);
  SAFE_RELEASE(surface->surface);
  close_memory_frame(surface);
  memset(surface, 0, sizeof(*surface));
}

static void animate_peek(ShellWindow *window) {
  window->frame_present_pending = true;
  if (window->shown && !window->render_failed && window->rtv && window->present_ready_event) continue_slide(window);
}

static void update_peek_tweens(ShellWindow *window) {
  tween_to(&window->lens, peek_active(window) ? 1.0f : 0.0f, SHELL_PEEK_LENS_MS);
  tween_to(&window->veil, window->peek_blank || window->peek_stalled ? 1.0f : 0.0f, SHELL_PEEK_FADE_MS);
  animate_peek(window);
}

/* Stops the Peek's target. A Project that the Window does not select stops rendering. */
static void release_peek_target(ShellWindow *window) {
  ShellProject *target = window->peek;
  window->peek = NULL;
  window->peek_waiting = window->peek_stalled = false;
  KillTimer(window->hwnd, SHELL_PEEK_WAIT_TIMER);
  if (!target) return;
  target->peek_pane = 0;
  set_surface_busy(window, &window->peek_presentation, false);
  send_configure(target);
}

/* The Project area shows the Selected Project again. */
static void end_peek(ShellWindow *window, const char *reason) {
  if (window->peek_committing) KillTimer(window->hwnd, SHELL_PEEK_COMMIT_TIMER);
  window->peek_committing = false;
  if (!peek_active(window) && !window->peek_shown) return;
  SDL_Log("Shell Peek ended: Window=%u reason=%s", window->id, reason);
  start_peek_fade(window, 0);
  release_peek_target(window);
  window->peek_blank = window->peek_shown = false;
  update_peek_tweens(window);
}

/* A Project that closes, fails, unloads or moves cannot show a Peek. */
static void forget_peek(ShellProject *project) {
  for (ShellWindow *window = shell.windows; window; window = window->next)
    if (window->peek == project) end_peek(window, "the Project is unavailable");
}

static bool can_peek(ShellWindow *window, ShellProject *project) {
  return project && project->window_id == window->id && project != window->empty && !project->sidebar &&
         project->connected && !project->unloading && !project->close_requested_ns && !project->exit_announced &&
         (project->state == SHELL_READY || (project->state == SHELL_STARTING && project->runtime_ready));
}

/* The Sidebar sends its cursor highlight's place in each frame of its glide, so the bead moves with it. */
static void move_bead(ShellWindow *window, const AnvilSurfacePeek *request) {
  window->bead_top = (float)request->row_top;
  window->bead_bottom = (float)SDL_max(request->row_top, request->row_bottom);
}

static void show_peek(ShellWindow *window, const AnvilSurfacePeek *request) {
  if (request->commit) {
    /* Only a shown frame can stay. A row without content selects as usual. */
    if (!window->peek_shown || window->peek_waiting) {
      end_peek(window, "activation");
      return;
    }
    window->peek_committing = true;
    SetTimer(window->hwnd, SHELL_PEEK_COMMIT_TIMER, SHELL_PEEK_COMMIT_MS, NULL);
    return;
  }
  if (window->peek_committing) {
    KillTimer(window->hwnd, SHELL_PEEK_COMMIT_TIMER);
    window->peek_committing = false;
  }
  ShellProject *target = NULL;
  bool blank = false;
  uint32_t pane = request->pane;
  bool selected = !request->project_id || (request->project_id == window->selected->id && !pane);
  if (window->sidebar_focused && !selected) {
    for (ShellProject *item = shell.projects; item; item = item->next)
      if (item->id == request->project_id) { target = item; break; }
    if (!can_peek(window, target)) {
      target = NULL;
      blank = true;
    }
  }
  if (!target && !blank) {
    end_peek(window, "the cursor shows the Selected Project");
    return;
  }
  move_bead(window, request);
  if (target == window->peek && blank == window->peek_blank && (!target || target->peek_pane == pane)) {
    animate_peek(window);
    return;
  }
  window->peek_direction = request->direction;
  if (window->peek != target) release_peek_target(window);
  window->peek_blank = blank;
  if (blank) {
    window->peek_pane_area = (AnvilSurfaceArea){0};
    start_peek_fade(window, request->direction);
    window->peek_shown = false;
  } else {
    window->peek = target;
    target->peek_pane = pane;
    window->peek_waiting = true;
    window->peek_stalled = false;
    SetTimer(window->hwnd, SHELL_PEEK_WAIT_TIMER, SHELL_PEEK_WAIT_MS, NULL);
    send_configure(target);
  }
  SDL_Log("Shell Peek: Window=%u Project=%u Pane=%u blank=%d", window->id, target ? target->id : 0, pane, blank);
  update_peek_tweens(window);
}

/* The target did not present soon. The previous content stays under the dim until it does. */
static void stall_peek(ShellWindow *window) {
  KillTimer(window->hwnd, SHELL_PEEK_WAIT_TIMER);
  if (!window->peek_waiting) return;
  window->peek_stalled = true;
  SDL_Log("Shell Peek waits for its first frame: Window=%u Project=%u", window->id,
          window->peek ? window->peek->id : 0);
  update_peek_tweens(window);
}

static void handle_peek_frame(ShellWindow *window) {
  ShellProject *target = window->peek;
  if (!target) return;
  AnvilSurfaceFrame frame;
  if (!load_pending_frame(target, &window->peek_presentation, &frame)) return;
  window->peek_config = target->last_config;
  window->peek_pane_area = frame.peek;
  if (window->peek_waiting) {
    start_peek_fade(window, window->peek_direction);
    window->peek_waiting = window->peek_stalled = false;
    KillTimer(window->hwnd, SHELL_PEEK_WAIT_TIMER);
    SDL_Log("Shell Peek shown: Window=%u Project=%u", window->id, target->id);
    window->peek_shown = true;
    update_peek_tweens(window);
  }
  window->frame_present_pending = true;
}

/* An activation of the peeked row keeps its frame until the selection presents, as a selection keeps the previous
 * Project's frame. The Peek then ends without a transition. */
static void commit_peek(ShellWindow *window, ShellProject *project) {
  if (!window->peek_committing) return;
  KillTimer(window->hwnd, SHELL_PEEK_COMMIT_TIMER);
  window->peek_committing = false;
  if (window->peek != project || window->selected != project || !window->peek_shown ||
      !window->peek_presentation.have_surface) {
    end_peek(window, "another selection");
    return;
  }
  ShellPresentation *content = &window->project_presentation;
  ShellPresentation previous = *content;
  *content = window->peek_presentation;
  window->peek_presentation = previous;
  release_presentation(&window->peek_presentation);
  content->held = true;
  content->held_since = SDL_GetTicksNS();
  content->held_config = window->peek_config;
  SetTimer(window->hwnd, SHELL_SELECTION_HOLD_TIMER, SHELL_SELECTION_HOLD_MS, NULL);
  window->peek_shown = window->peek_blank = false;
  window->fade_start = 0;
  release_peek_target(window);
  SDL_Log("Shell Peek committed: Window=%u Project=%u", window->id, project->id);
  update_peek_tweens(window);
}

static void handle_sidebar_frame(ShellWindow *window) {
  ShellProject *project = window->sidebar_client;
  if (!project)
    return;
  AnvilSurfaceFrame frame;
  if (load_pending_frame(project, &window->sidebar_presentation, &frame)) {
    /* The Sidebar lays out its strip left of the configured content_x. A frame of an older configuration can show
     * the strip at its old width. */
    int drawn_w = project->last_config.content_x;
    if (frame.configuration == project->last_config.configuration && drawn_w != window->sidebar_drawn_w) {
      window->sidebar_drawn_w = drawn_w;
      if (project->state != SHELL_STARTING)
        SDL_Log("Shell Sidebar frame width: Window=%u width=%d configured=%d", window->id, drawn_w,
                window->sidebar_full_w);
    }
    if (project->state == SHELL_STARTING) {
      set_state(project, SHELL_READY);
      SDL_Log("Shell Sidebar surface Ready: Window=%u connection=%u size=%dx%d", window->id,
              project->connection, frame.width, frame.height);
      if (shell.sidebar_process && shell.sidebar_process->state == SHELL_STARTING)
        set_state(shell.sidebar_process, SHELL_READY);
      if (shell.sidebar_restart_attempts && !shell.sidebar_healthy_timer) {
        shell.sidebar_healthy_since = SDL_GetTicks();
        shell.sidebar_healthy_connection = project->connection;
        shell.sidebar_healthy_timer = SetTimer(shell.service_hwnd, 0x8004, SHELL_SIDEBAR_HEALTHY_MS, NULL);
        if (!shell.sidebar_healthy_timer)
          SDL_Log("Shell Sidebar recovery-budget timer failed; manual Restart remains available");
      }
    }
    if (window->sidebar_input_ns) {
      SDL_Log("Shell Sidebar input frame: input_to_frame_ms=%.1f",
              (double)(SDL_GetTicksNS() - window->sidebar_input_ns) / SDL_NS_PER_MS);
      window->sidebar_input_ns = 0;
    }
    if (window->shown)
      window->frame_present_pending = true;
    else
      reveal_when_ready(window);
  }
}

/* ------------------------------------------------------------------------ */
/* Messages from the surface process                                        */

static void apply_cursor(int cursor) {
  static const SDL_SystemCursor system_cursors[ANVIL_SURFACE_CURSOR_COUNT] = {
      SDL_SYSTEM_CURSOR_DEFAULT,   SDL_SYSTEM_CURSOR_TEXT,    SDL_SYSTEM_CURSOR_EW_RESIZE,
      SDL_SYSTEM_CURSOR_NS_RESIZE, SDL_SYSTEM_CURSOR_POINTER, SDL_SYSTEM_CURSOR_CROSSHAIR,
      SDL_SYSTEM_CURSOR_MOVE,      SDL_SYSTEM_CURSOR_MOVE,    SDL_SYSTEM_CURSOR_NWSE_RESIZE,
  };
  if (cursor < 0 || cursor >= ANVIL_SURFACE_CURSOR_COUNT)
    cursor = ANVIL_SURFACE_CURSOR_ARROW;
  if (!shell.cursors[cursor])
    shell.cursors[cursor] = SDL_CreateSystemCursor(system_cursors[cursor]);
  SDL_SetCursor(shell.cursors[cursor]);
}

static void apply_window_mode(ShellWindow *window, int mode) {
  bool fullscreen = (SDL_GetWindowFlags(window->window) & SDL_WINDOW_FULLSCREEN) != 0;
  if (mode != ANVIL_SURFACE_WINDOW_FULLSCREEN && fullscreen)
    SDL_SetWindowFullscreen(window->window, false);
  switch (mode) {
  case ANVIL_SURFACE_WINDOW_MINIMIZED:
    SDL_MinimizeWindow(window->window);
    break;
  case ANVIL_SURFACE_WINDOW_MAXIMIZED:
    SDL_MaximizeWindow(window->window);
    break;
  case ANVIL_SURFACE_WINDOW_FULLSCREEN:
    SDL_SetWindowFullscreen(window->window, true);
    break;
  default:
    SDL_RestoreWindow(window->window);
    break;
  }
}

struct ShellDialog {
  ShellProject *project;
  Uint32 connection, event_type;
  uint32_t size;
  void *result;
  SDL_DialogFileFilter filters[ANVIL_SURFACE_DIALOG_FILTER_LIMIT];
  SDL_PropertiesID props;
  uint8_t packet[];
};

/* Native picker callbacks hold copied results and IDs, never Window pointers. */
struct ShellPicker {
  ShellPicker *next;
  Uint32 window_id, event_type;
  uint64_t close_generation;
  uint32_t size;
  void *result;
  bool probe;
  SDL_AtomicInt notification_failed;
};

static void free_picker(ShellPicker *picker) {
  ShellPicker **link = &shell.pickers;
  while (*link != picker) link = &(*link)->next;
  *link = picker->next;
  free(picker->result);
  free(picker);
}

static void SDLCALL project_picker_finished(void *userdata, const char *const *paths, int filter) {
  ShellPicker *picker = userdata;
  picker->result = anvil_surface_dialog_result(picker->window_id, paths, filter, &picker->size);
  SDL_Event event = {.type = picker->event_type};
  event.user.code = SHELL_EVENT_PICKER_RESULT;
  event.user.windowID = picker->window_id;
  event.user.data1 = picker;
  if (!picker->result || !SDL_PushEvent(&event)) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Shell Open Project picker result notification failed");
    SDL_SetAtomicInt(&picker->notification_failed, 1);
    PostMessageW(shell.service_hwnd, WM_APP + 0x51, 0, 0);
  }
}

static void show_project_picker(ShellWindow *window) {
  if (window->closing || window->picker_pending) return;
  unsigned pending = 0;
  for (ShellPicker *item = shell.pickers; item; item = item->next) pending++;
  if (pending >= 64) { window_notice(window, "Too many folder pickers are open"); return; }
  ShellPicker *picker = calloc(1, sizeof(*picker));
  SDL_PropertiesID props = SDL_CreateProperties();
  if (!picker || !props ||
      !SDL_SetPointerProperty(props, SDL_PROP_FILE_DIALOG_WINDOW_POINTER, window->window) ||
      !SDL_SetStringProperty(props, SDL_PROP_FILE_DIALOG_TITLE_STRING, "Open Project")) {
    free(picker);
    if (props) SDL_DestroyProperties(props);
    window_notice(window, "Cannot open the folder picker");
    return;
  }
  picker->window_id = window->id;
  picker->close_generation = window->close_generation;
  picker->event_type = shell.event_type;
  picker->next = shell.pickers;
  shell.pickers = picker;
  window->picker_pending = true;
  cancel_input(window);
  const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  const char *picker_probe = SDL_getenv("ANVIL_SHELL_PICKER_PROBE");
  picker->probe = probe && !strcmp(probe, "1") && picker_probe && !strcmp(picker_probe, "1");
  SDL_Log("Shell Open Project picker started: Window=%u parent=%p probe=%d", window->id,
          (void *)window->hwnd, picker->probe);
  if (!picker->probe)
    SDL_ShowFileDialogWithProperties(SDL_FILEDIALOG_OPENFOLDER, project_picker_finished, picker, props);
  SDL_DestroyProperties(props);
}

static void finish_project_picker(ShellPicker *picker) {
  ShellWindow *window = window_for_id(picker->window_id);
  if (window) window->picker_pending = false;
  if (!window || window->closing || picker->close_generation != window->close_generation) {
    SDL_Log("Shell discarded an Open Project picker result for removed or closing Window=%u", picker->window_id);
  } else if (!picker->result || !anvil_surface_dialog_result_valid(picker->result, picker->size)) {
    window_notice(window, "Cannot read the chosen folder");
  } else {
    const AnvilSurfaceDialogResult *result = picker->result;
    if (result->status == ANVIL_SURFACE_DIALOG_ACCEPT) {
      const char *path = (const char *)(result + 1);
      /* Projects load beside each other; only the explicit command opens another Window. */
      if (!select_project_path(window, path)) window_notice(window, "Cannot open Project");
    } else if (result->status == ANVIL_SURFACE_DIALOG_ERROR)
      window_notice(window, "The folder picker failed");
    else SDL_Log("Shell Open Project picker cancelled: Window=%u", window->id);
  }
  free_picker(picker);
}

static void check_picker_failures(void) {
  for (ShellPicker *picker = shell.pickers, *next; picker; picker = next) {
    next = picker->next;
    if (!SDL_GetAtomicInt(&picker->notification_failed)) continue;
    ShellWindow *window = window_for_id(picker->window_id);
    if (window) {
      window->picker_pending = false;
      window_notice(window, "Cannot open the chosen folder");
    }
    free_picker(picker);
  }
}

/* Only the owned test process can replace this nondeterministic platform boundary. */
static void probe_project_picker(WPARAM action, LPARAM window_id) {
  const char *enabled = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  if (!enabled || strcmp(enabled, "1")) return;
  for (ShellPicker *picker = shell.pickers; picker; picker = picker->next) {
    if (!picker->probe || picker->window_id != (Uint32)window_id || picker->result) continue;
    if (action == 3) {
      const char *paths[] = {NULL};
      project_picker_finished(picker, paths, 0);
    } else if (action == 1 || action == 2) {
      const char *root = SDL_getenv("ANVIL_PROJECT_PROBE_ROOT");
      char path[32768];
      if (!root || SDL_snprintf(path, sizeof(path), "%s/%s", root,
                                action == 1 ? "Replacement" : "Project") >= sizeof(path)) return;
      const char *paths[] = {path, NULL};
      project_picker_finished(picker, paths, 0);
    }
    return;
  }
}

static void free_dialog(ShellDialog *dialog) {
  if (dialog->props)
    SDL_DestroyProperties(dialog->props);
  free(dialog->result);
  release_project(dialog->project);
  free(dialog);
}

static void fail_dialog_notification(ShellProject *project, Uint32 connection) {
  int previous = SDL_GetAtomicInt(&project->dialog_failure);
  while (connection > (Uint32)previous) {
    if (SDL_CompareAndSwapAtomicInt(&project->dialog_failure, previous, (int)connection))
      return;
    previous = SDL_GetAtomicInt(&project->dialog_failure);
  }
}

static void SDLCALL dialog_finished(void *userdata, const char *const *paths, int filter) {
  ShellDialog *dialog = userdata;
  ShellProject *project = dialog->project;
  dialog->result = anvil_surface_dialog_result(((AnvilSurfaceDialog *)dialog->packet)->id, paths,
                                               filter, &dialog->size);
  SDL_Event event = {0};
  event.type = dialog->event_type;
  event.user.code = SHELL_EVENT_DIALOG_RESULT;
  event.user.windowID = dialog->connection;
  event.user.data1 = dialog;
  if (!dialog->result || !SDL_PushEvent(&event)) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Shell could not retain a file dialog result");
    fail_dialog_notification(project, dialog->connection);
    free_dialog(dialog);
  }
}

static void present_dialog(ShellDialog *dialog) {
  ShellWindow *window = window_for_id(dialog->project->window_id);
  if (!window) { free_dialog(dialog); return; }
  ShellProject *project = dialog->project;
  const AnvilSurfaceDialog *request = (const AnvilSurfaceDialog *)dialog->packet;
  SDL_Log("Shell file dialog started: id=%u type=%u connection=%u", request->id, request->type,
          project->connection);
  cancel_input(window);
  SDL_ClearComposition(window->window);
  SDL_PropertiesID props = dialog->props;
  dialog->props = 0;
  SDL_ShowFileDialogWithProperties(request->type, dialog_finished, dialog, props);
  SDL_DestroyProperties(props);
}
static void present_deferred_dialogs(ShellProject *project) {
  if (!project->connected || project->state == SHELL_FAILED)
    return;
  for (size_t i = 0; i < SDL_arraysize(project->deferred_dialogs); i++) {
    ShellDialog *dialog = project->deferred_dialogs[i];
    project->deferred_dialogs[i] = NULL;
    if (dialog)
      present_dialog(dialog);
  }
}
static void discard_deferred_dialogs(ShellProject *project) {
  for (size_t i = 0; i < SDL_arraysize(project->deferred_dialogs); i++) {
    ShellDialog *dialog = project->deferred_dialogs[i];
    if (!dialog)
      continue;
    free_dialog(dialog);
    project->deferred_dialogs[i] = NULL;
    project->dialogs[i] = 0;
  }
}
static void show_dialog(ShellProject *project, const ShellMessage *message) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (message->size < sizeof(AnvilSurfaceDialog)) {
    fail_connection(project, "invalid file dialog request");
    return;
  }
  const AnvilSurfaceDialog *request = (const AnvilSurfaceDialog *)message->payload;
  size_t slot = SDL_arraysize(project->dialogs);
  for (size_t i = 0; i < SDL_arraysize(project->dialogs); i++) {
    if (project->dialogs[i] == request->id) {
      fail_connection(project, "duplicate file dialog ID");
      return;
    }
    if (!project->dialogs[i])
      slot = i;
  }
  if (slot == SDL_arraysize(project->dialogs)) {
    fail_connection(project, "file dialog request limit");
    return;
  }
  ShellDialog *dialog = calloc(1, sizeof(*dialog) + message->size);
  if (!dialog) {
    fail_connection(project, "file dialog allocation failed");
    return;
  }
  dialog->project = project;
  dialog->connection = project->connection;
  dialog->event_type = shell.event_type;
  memcpy(dialog->packet, message->payload, message->size);
  SDL_PropertiesID props =
      anvil_surface_dialog_decode(dialog->packet, message->size, dialog->filters);
  if (!props) {
    free(dialog);
    fail_connection(project, "invalid file dialog options");
    return;
  }
  if (!SDL_SetPointerProperty(props, SDL_PROP_FILE_DIALOG_WINDOW_POINTER, window->window)) {
    SDL_DestroyProperties(props);
    free(dialog);
    fail_connection(project, "file dialog parent allocation failed");
    return;
  }
  project->dialogs[slot] = request->id;
  retain_project(project);
  dialog->props = props;
  if (project == window->selected)
    present_dialog(dialog);
  else {
    project->deferred_dialogs[slot] = dialog;
    SDL_Log("Shell deferred an unselected Project file dialog: id=%u Project=%u", request->id,
            project->id);
  }
}

static void finish_dialog(ShellProject *project, ShellDialog *dialog) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  AnvilSurfaceDialogResult *result = dialog->result;
  size_t slot = 0;
  while (slot < SDL_arraysize(project->dialogs) && project->dialogs[slot] != result->id)
    slot++;
  if (slot < SDL_arraysize(project->dialogs)) {
    project->dialogs[slot] = 0;
    if (project->connected) {
      SDL_Log("Shell file dialog finished: id=%u status=%d filter=%d", result->id, result->status,
              result->filter);
      shell_send(project, ANVIL_SURFACE_MSG_DIALOG_RESULT, result, dialog->size, NULL, 0);
      if (project == window->selected && project->text_active)
        set_text_input(window, true, "dialog-finished");
    }
  }
  free_dialog(dialog);
}

typedef struct {
  ShellProject *project;
  HWND parent;
  HANDLE process;
  Uint32 connection, serial, event_type;
  wchar_t *instruction, *content;
  bool force;
} ForceCloseDialog;

static void free_force_dialog(ForceCloseDialog *dialog) {
  CloseHandle(dialog->process);
  SDL_free(dialog->instruction);
  SDL_free(dialog->content);
  release_project(dialog->project);
  free(dialog);
}

static int SDLCALL force_close_dialog(void *userdata) {
  ForceCloseDialog *dialog = userdata;
  ShellProject *project = dialog->project;
  int answer = IDNO;
  HMODULE controls = LoadLibraryW(L"comctl32.dll");
  typedef HRESULT(WINAPI * TaskDialogFn)(const TASKDIALOGCONFIG *, int *, int *, BOOL *);
  TaskDialogFn task_dialog =
      controls ? (TaskDialogFn)GetProcAddress(controls, "TaskDialogIndirect") : NULL;
  TASKDIALOG_BUTTON buttons[] = {{IDNO, L"Wait"}, {IDYES, L"Force close"}};
  TASKDIALOGCONFIG config = {0};
  config.cbSize = sizeof(config);
  config.hwndParent = dialog->parent;
  config.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT;
  config.pszWindowTitle = L"Anvil - Project not responding";
  config.pszMainInstruction = dialog->instruction;
  config.pszContent = dialog->content;
  config.pszMainIcon = TD_WARNING_ICON;
  config.cButtons = SDL_arraysize(buttons);
  config.pButtons = buttons;
  config.nDefaultButton = IDNO;
  if (!task_dialog || FAILED(task_dialog(&config, &answer, NULL, NULL))) {
    size_t size = wcslen(dialog->instruction) + wcslen(dialog->content) +
                  SDL_arraysize(L"\n\n\n\nYes: Force close\nNo: Wait");
    wchar_t *message = SDL_malloc(size * sizeof(*message));
    if (message) {
      swprintf(message, size, L"%ls\n\n%ls\n\nYes: Force close\nNo: Wait",
               dialog->instruction, dialog->content);
      answer = MessageBoxW(dialog->parent, message, config.pszWindowTitle,
                           MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2);
      SDL_free(message);
    }
  }
  if (controls)
    FreeLibrary(controls);
  dialog->force = answer == IDYES;
  SDL_Event event = {0};
  event.type = dialog->event_type;
  event.user.code = SHELL_EVENT_FORCE_RESULT;
  event.user.windowID = dialog->connection;
  event.user.data1 = dialog;
  if (!SDL_PushEvent(&event)) {
    fail_dialog_notification(project, dialog->connection);
    free_force_dialog(dialog);
  }
  return 0;
}

static void offer_force_close(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->close_prompt || !project->process.hProcess ||
      WaitForSingleObject(project->process.hProcess, 0) != WAIT_TIMEOUT)
    return;
  ForceCloseDialog *dialog = calloc(1, sizeof(*dialog));
  if (!dialog) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Unable to allocate close warning");
    return;
  }
  if (!DuplicateHandle(GetCurrentProcess(), project->process.hProcess, GetCurrentProcess(),
                       &dialog->process, 0, FALSE, DUPLICATE_SAME_ACCESS)) {
    free(dialog);
    return;
  }
  dialog->parent = window->hwnd;
  dialog->project = retain_project(project);
  dialog->connection = project->connection;
  dialog->serial = project->close_serial;
  dialog->event_type = shell.event_type;
  /* Copy the identity before the dialog thread starts. Selection can change while it is open. */
  wchar_t *name = project_name(project), *path = ui_wide(project->project_path);
  if (name && path) {
    size_t instruction_size = wcslen(name) + SDL_arraysize(L"Force close Project \"\"?");
    size_t content_size = wcslen(path) + SDL_arraysize(L"\n\nUnsaved changes can be lost.");
    dialog->instruction = SDL_malloc(instruction_size * sizeof(*dialog->instruction));
    dialog->content = SDL_malloc(content_size * sizeof(*dialog->content));
    if (dialog->instruction && dialog->content) {
      swprintf(dialog->instruction, instruction_size, L"Force close Project \"%ls\"?", name);
      swprintf(dialog->content, content_size, L"%ls\n\nUnsaved changes can be lost.", path);
    }
  }
  SDL_free(name);
  SDL_free(path);
  if (!dialog->instruction || !dialog->content) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Unable to allocate Project close warning text");
    free_force_dialog(dialog);
    return;
  }
  SDL_Thread *thread = SDL_CreateThread(force_close_dialog, "AnvilCloseWarning", dialog);
  if (!thread) {
    free_force_dialog(dialog);
    return;
  }
  project->close_prompt = true;
  SDL_DetachThread(thread);
}

static BOOL CALLBACK dismiss_close_warning(HWND window, LPARAM parent) {
  DWORD pid = 0;
  GetWindowThreadProcessId(window, &pid);
  if (pid == GetCurrentProcessId() && GetWindow(window, GW_OWNER) == (HWND)parent) {
    wchar_t title[96];
    GetWindowTextW(window, title, SDL_arraysize(title));
    if (!wcscmp(title, L"Anvil - Project not responding"))
      PostMessageW(window, WM_CLOSE, 0, 0);
  }
  return TRUE;
}

static void close_decision(ShellProject *project, int decision) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (decision < ANVIL_SURFACE_CLOSE_PENDING || decision > ANVIL_SURFACE_CLOSE_ACCEPTED) {
    fail_connection(project, "invalid close decision");
    return;
  }
  if (decision == ANVIL_SURFACE_CLOSE_CANCELLED) {
    if (shell.closing_all && window->closing && !project->unloading) {
      /* Windows that closed before the Cancel stay closed, and Reopen Closed Window lists them. */
      shell.closing_all = false;
      shell.state_enabled = shell.closing_all_saves;
      SDL_Log("Shell %s All Windows cancelled: Window=%u", shell.restarting_all ? "Restart" : "Close", window->id);
      shell.restarting_all = false;
      windows_changed();
    }
    if (shell.updating) {
      shell.updating = false;
      shell.state_enabled = true;
      SDL_Log("Shell update cancelled; keep the editor and all Terminal Sessions");
    }
    if (project == window->selected)
      window->closing = false;
    if (project->intentional_exit)
      return;
    stop_close_timer(project);
    project->close_requested_ns = 0;
    project->close_serial++;
    project->close_prompt = false;
    project->close_waiting = false;
    project->unloading = false;
    free(project->dormant);
    project->dormant = NULL;
    EnumWindows(dismiss_close_warning, (LPARAM)window->hwnd);
    set_state(project, SHELL_READY);
    SDL_Log("Shell close decision: cancelled; Ready; request reset");
  } else {
    if (project == window->selected && !project->unloading)
      begin_window_close(window);
    if (!project->close_requested_ns) {
      project->close_requested_ns = SDL_GetTicksNS();
      project->close_serial++;
    }
    set_state(project, SHELL_CLOSING);
    if (decision == ANVIL_SURFACE_CLOSE_WAITING) {
      /* The Close choice needs the keyboard, also when the Sidebar has it. */
      select_project(project, false);
      stop_close_timer(project);
      project->close_waiting = true;
      project->close_serial++;
      project->close_prompt = false;
      EnumWindows(dismiss_close_warning, (LPARAM)window->hwnd);
      if (!IsWindowVisible(window->hwnd) || IsIconic(window->hwnd)) {
        if (IsIconic(window->hwnd)) SDL_RestoreWindow(window->window);
        else SDL_ShowWindow(window->window);
        window->shown = true;
        send_configure(project);
        SDL_RaiseWindow(window->window);
        SDL_Log("Shell restored its Window for the pending Close choice");
      }
    } else
      arm_close_timer(project);
    if (decision == ANVIL_SURFACE_CLOSE_ACCEPTED)
      project->intentional_exit = true;
    SDL_Log("Shell close decision: %s", decision == ANVIL_SURFACE_CLOSE_WAITING ? "waiting for user"
                                        : decision == ANVIL_SURFACE_CLOSE_ACCEPTED ? "accepted"
                                                                                   : "pending");
  }
  composite_and_present(window);
}

/* Projects and the Sidebar send the global Color Theme's colours. The Sidebar's have no Window. */
static void apply_shell_colors(ShellProject *project, const AnvilSurfaceShellColors *payload) {
  AnvilSurfaceShellColors colors;
  memcpy(&colors, payload, sizeof(colors));
  if (!project->sidebar) {
    project->shell_colors = colors;
    project->has_shell_colors = true;
  }
  shell.theme_colors = colors;
  shell.has_theme_colors = true;
  SDL_Log("Shell colours: %s=%u background=%08x text=%08x hover=%08x", project->sidebar ? "Sidebar" : "Project",
          project->id, (unsigned)colors.background, (unsigned)colors.text, (unsigned)colors.hover);
  /* Windows without the selected Project's own colours, or without its frame, now use these. */
  for (ShellWindow *item = shell.windows; item; item = item->next) {
    item->ui_dirty = true;
    if (item->render_failed) InvalidateRect(item->hwnd, NULL, FALSE);
    else if (item->shown) composite_and_present(item);
    reveal_when_ready(item);
  }
}

/* A file drag starts only while the left button that pressed on the selected Project is still down. */
static bool file_drag_button_down(ShellWindow *window) {
  int button = GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
  return (window->surface_buttons & SDL_BUTTON_LMASK) && (GetAsyncKeyState(button) & 0x8000);
}

static void queue_file_drag(ShellWindow *window, ShellProject *project, const void *list, uint32_t size) {
  if (project != window->selected || shell.file_drag_list || !file_drag_button_down(window)) {
    SDL_Log("Shell ignored a file drag: Window=%u Project=%u selected=%d busy=%d", window->id, project->id,
            project == window->selected, shell.file_drag_list != NULL);
    return;
  }
  shell.file_drag_list = malloc(size);
  if (!shell.file_drag_list) return;
  memcpy(shell.file_drag_list, list, size);
  shell.file_drag_size = size;
  shell.file_drag_window = window->id;
  PostMessageW(shell.service_hwnd, SHELL_FILE_DRAG_MESSAGE, 0, 0);
}

static void handle_message(ShellProject *project, ShellMessage *message) {
  if (message->type == ANVIL_SURFACE_MSG_SIDEBAR_SURFACE) {
    AnvilSidebarSurfacePacket packet = *(AnvilSidebarSurfacePacket *)message->payload;
    ShellWindow *target = window_for_id(packet.window_id);
    /* A live Close choice rejects Move with status. Other closing-surface requests stay discarded. */
    if (!target || target->removing || !target->sidebar_client || project != shell.sidebar_process ||
        (target->closing && packet.type != ANVIL_SURFACE_MSG_MOVE_PROJECT)) {
      SDL_Log("Shell ignored stale Sidebar surface request: Window=%u type=%u", packet.window_id, packet.type);
      return;
    }
    message->type = packet.type;
    message->size -= sizeof(packet);
    memmove(message->payload, message->payload + sizeof(packet), message->size);
    handle_message(target->sidebar_client, message);
    return;
  }
  if (message->type == ANVIL_SURFACE_MSG_SHELL_COLORS) {
    apply_shell_colors(project, (const AnvilSurfaceShellColors *)message->payload);
    return;
  }
  /* Projects and the Sidebar process publish the source. Neither belongs to a Window. */
  if (message->type == ANVIL_SURFACE_MSG_SIDEBAR_SOURCE) {
    sidebar_source((const AnvilSurfaceSidebarSource *)message->payload, message->size);
    return;
  }
  if (message->type == ANVIL_SURFACE_MSG_PONG) {
    project_answered(project, ((const AnvilSurfaceInt *)message->payload)->value);
    return;
  }
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->state == SHELL_FAILED)
    return;
  if (message->type == ANVIL_SURFACE_MSG_RUNTIME_READY && !project->sidebar) {
    if (!project->runtime_ready) {
      project->runtime_ready = true;
      SDL_Log("Shell Project runtime ready: Project=%u background=%d", project->id, project != window->selected);
      notify_sidebar_changes();
    }
    deliver_pending_panes(project);
    return;
  }
  const void *payload = message->payload;
  if ((message->type == ANVIL_SURFACE_MSG_NEW_WINDOW ||
       message->type == ANVIL_SURFACE_MSG_OPEN_PROJECT_WINDOW ||
       message->type == ANVIL_SURFACE_MSG_OPEN_PROJECT_PICKER) &&
      *(const uint32_t *)payload != window->id) {
    SDL_Log("Shell ignored stale Window request: type=%u requested=%u connection_Window=%u connection=%u",
            message->type, *(const uint32_t *)payload, window->id, project->connection);
    return;
  }
  int value =
      message->size == sizeof(AnvilSurfaceInt) ? ((const AnvilSurfaceInt *)payload)->value : 0;
  if (project->sidebar && message->type != ANVIL_SURFACE_MSG_SIDEBAR_QUERY &&
      message->type != ANVIL_SURFACE_MSG_SIDEBAR_FOCUS &&
      message->type != ANVIL_SURFACE_MSG_SIDEBAR_REFRESH &&
      message->type != ANVIL_SURFACE_MSG_SELECT_PROJECT &&
      message->type != ANVIL_SURFACE_MSG_UNLOAD_PROJECT &&
      message->type != ANVIL_SURFACE_MSG_MOVE_PROJECT &&
      message->type != ANVIL_SURFACE_MSG_REORDER_PROJECT &&
      message->type != ANVIL_SURFACE_MSG_SIDEBAR_PEEK &&
      message->type != ANVIL_SURFACE_MSG_SELECT_TERMINAL &&
      message->type != ANVIL_SURFACE_MSG_PANE_REQUEST &&
      message->type != ANVIL_SURFACE_MSG_OPEN_PROJECT_WINDOW &&
      message->type != ANVIL_SURFACE_MSG_FRAME &&
      message->type != ANVIL_SURFACE_MSG_EXIT_INTENT && message->type != ANVIL_SURFACE_MSG_CURSOR &&
      message->type != ANVIL_SURFACE_MSG_HIT_TEST)
    return;
  if (project != window->selected) {
    switch (message->type) {
    case ANVIL_SURFACE_MSG_VISIBLE:
    case ANVIL_SURFACE_MSG_OPACITY:
    case ANVIL_SURFACE_MSG_WINDOW_MODE:
    case ANVIL_SURFACE_MSG_FLASH:
    case ANVIL_SURFACE_MSG_BORDERED:
    case ANVIL_SURFACE_MSG_SET_BOUNDS:
    case ANVIL_SURFACE_MSG_CLEAR_IME:
    case ANVIL_SURFACE_MSG_TOGGLE_SIDEBAR:
      SDL_Log("Shell ignored an unselected Project Window request: id=%u type=%u", project->id,
              message->type);
      return;
    default:
      break;
    }
  }
  switch (message->type) {
  case ANVIL_SURFACE_MSG_TERMINAL_PREPARATION:
    if (!project->sidebar) {
      project->preparation_eligible = ((const AnvilSurfaceInt *)message->payload)->value;
      if (!project->preparation_eligible)
        anvil_prepared_projects_remove(&shell.prepared_projects, project->id);
      else if (window->selected == project)
        anvil_prepared_projects_visit(&shell.prepared_projects, project->id);
      update_preparation_grants();
    }
    break;
  case ANVIL_SURFACE_MSG_SIDEBAR_FOCUS:
    if (!window->closing && (project->sidebar || project == window->selected))
      focus_sidebar(window, value != 0);
    break;
  case ANVIL_SURFACE_MSG_MOVE_PROJECT: {
    const AnvilSurfaceMoveProject *request = payload;
    move_project(window, request->project_id, request->target_window_id, false);
    break;
  }
  case ANVIL_SURFACE_MSG_REORDER_PROJECT:
    if (project->sidebar) reorder_project(payload);
    break;
  case ANVIL_SURFACE_MSG_SIDEBAR_PEEK:
    if (project->sidebar && !window->closing) show_peek(window, payload);
    break;
  case ANVIL_SURFACE_MSG_TIMING_CAPTURE: {
    const char *base = payload;
    char path[32768];
    if (!*base && shell.sidebar_process && shell.sidebar_process->connected)
      shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_TIMING_CAPTURE, "", 1, NULL, 0);
    SDL_snprintf(path, sizeof(path), "%s%s", base, *base ? "_shell.csv" : "");
    if (!anvil_timing_capture(path)) {
      SDL_Log("Shell timing capture request failed");
      break;
    }
    if (*base && shell.sidebar_process && shell.sidebar_process->connected) {
      SDL_snprintf(path, sizeof(path), "%s%s", base, *base ? "_sidebar.csv" : "");
      shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_TIMING_CAPTURE, path,
                 (uint32_t)strlen(path) + 1, NULL, 0);
    }
    break;
  }
  case ANVIL_SURFACE_MSG_FRAME:
    memcpy(&project->latest_frame, payload, sizeof(project->latest_frame));
    project->frame_pending = true;
    handle_sidebar_frame(window);
    break;
  case ANVIL_SURFACE_MSG_NEW_WINDOW:
    if (*(const uint32_t *)payload == window->id && !window->closing) open_new_window(window);
    break;
  case ANVIL_SURFACE_MSG_OPEN_PROJECT_WINDOW:
    if (*(const uint32_t *)payload == window->id && !window->closing)
      open_project_window(window, (const char *)payload + sizeof(uint32_t));
    break;
  case ANVIL_SURFACE_MSG_OPEN_PROJECT_PICKER:
    if (*(const uint32_t *)payload == window->id && !window->closing)
      show_project_picker(window);
    break;
  case ANVIL_SURFACE_MSG_COLOR_THEME_SAVED:
    broadcast_color_theme(project);
    break;
  case ANVIL_SURFACE_MSG_ZOOM_SAVED:
    broadcast_zoom(project, (const AnvilSurfaceZoom *)payload);
    break;
  case ANVIL_SURFACE_MSG_SIMPLE_MODE_SAVED:
    broadcast_simple_mode(project, value);
    break;
  case ANVIL_SURFACE_MSG_COLOR_THEME_PREVIEW:
    preview_color_theme(project, (const char *)payload, message->size);
    break;
  case ANVIL_SURFACE_MSG_SIDEBAR_QUERY: {
    sync_sidebar_model();
    char *snapshot = anvil_sidebar_snapshot(&shell.sidebar, (size_t)value);
    const char *reply =
        snapshot
            ? snapshot
            : "return {error=\"Project Sidebar snapshot exceeds its bound or allocation failed\"}";
    shell_send(project, ANVIL_SURFACE_MSG_SIDEBAR_MODEL, reply, (uint32_t)strlen(reply) + 1, NULL,
               0);
    free(snapshot);
    break;
  }
  case ANVIL_SURFACE_MSG_SIDEBAR_REFRESH:
    shell.sidebar_scan_requested = true;
    service_sidebar();
    break;
  case ANVIL_SURFACE_MSG_SELECT_PROJECT:
    if (project->sidebar) focus_sidebar(window, false);
    SDL_Log("Shell Project selection requested: Window=%u from=%s closing=%d", window->id,
            project->sidebar ? "Sidebar" : "Project", window->closing);
    if (!window->closing)
      select_project_path(window, payload);
    break;
  case ANVIL_SURFACE_MSG_UNLOAD_PROJECT:
    if (!window->closing)
      unload_project_path(window, payload);
    break;
  case ANVIL_SURFACE_MSG_LOAD_PROJECT:
    SDL_Log("Shell background Project load requested: Window=%u", window->id);
    if (!window->closing && !load_project_path(window, payload)) window_notice(window, "Cannot open Project");
    break;
  case ANVIL_SURFACE_MSG_SELECT_TERMINAL: {
    if (project->sidebar) focus_sidebar(window, false);
    const char *path = (const char *)payload + ANVIL_SURFACE_TERMINAL_ID_LEN + 1;
    SDL_Log("Shell Terminal Session selection requested: Window=%u session=%s closing=%d", window->id,
            (const char *)payload, window->closing);
    if (project->sidebar && !window->closing) select_terminal_path(window, path, payload);
    break;
  }
  case ANVIL_SURFACE_MSG_PANE_REQUEST: {
    const AnvilSurfacePaneRequest *request = payload;
    const char *bytes = (const char *)(request + 1);
    char path[32768];
    memcpy(path, bytes, request->path_size);
    path[request->path_size] = 0;
    const char *text = bytes + request->path_size;
    uint32_t text_size = message->size - sizeof(*request) - request->path_size;
    if (request->route == ANVIL_SURFACE_PANE_ROUTE_SIDEBAR) {
      AnvilSurfacePaneDelivery delivery = {-1, -1};
      if (!window->closing && !project->sidebar && shell.sidebar_process && shell.sidebar_process->connected)
        shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_PANE_ACTION, &delivery, sizeof(delivery), text, text_size);
      else SDL_Log("Shell dropped a Sidebar Pane request: Sidebar unavailable");
      break;
    }
    if (request->route == ANVIL_SURFACE_PANE_ROUTE_SELECT && !window->closing) {
      if (!select_pane_path(window, path, text, text_size)) SDL_Log("Shell dropped a Pane selection request");
      break;
    }
    ShellProject *target = NULL;
    AnvilSurfacePaneDelivery delivery = {-1, -1};
    if (request->route == ANVIL_SURFACE_PANE_ROUTE_DIRECT) {
      for (ShellProject *item = shell.projects; item; item = item->next)
        if (!item->sidebar && item->project_path && pane_project_path_equal(item->project_path, path)) {
          target = item;
          break;
        }
    } else if (request->route == ANVIL_SURFACE_PANE_ROUTE_POINTER && window->selected) {
      target = window->selected;
      int origin_x = project->sidebar ? window->sidebar_w - window->sidebar_full_w : project->last_config.origin_x;
      int origin_y = project->sidebar ? 0 : project->last_config.origin_y;
      delivery.x = (int32_t)SDL_clamp((int64_t)request->x + origin_x - target->last_config.origin_x, INT32_MIN, INT32_MAX);
      delivery.y = (int32_t)SDL_clamp((int64_t)request->y + origin_y - target->last_config.origin_y, INT32_MIN, INT32_MAX);
    }
    /* A background Project has no first frame, so it stays Starting. Its ready runtime takes direct requests, as a
     * selection's pending Panes. A pointer request needs the frame's origin. */
    bool ready = target && (target->state == SHELL_READY ||
                            (target->state == SHELL_STARTING && request->route == ANVIL_SURFACE_PANE_ROUTE_DIRECT));
    if (!window->closing && ready && target->connected && target->runtime_ready)
      shell_send(target, ANVIL_SURFACE_MSG_PANE_ACTION, &delivery, sizeof(delivery), text, text_size);
    else SDL_Log("Shell dropped a Pane request: route=%u Project is not Ready", request->route);
    break;
  }
  case ANVIL_SURFACE_MSG_TOGGLE_SIDEBAR:
    SDL_Log("Shell Sidebar toggle requested: Window=%u", window->id);
    if (!window->closing) set_sidebar_hidden(window, sidebar_shown(window));
    break;
  case ANVIL_SURFACE_MSG_CLOSE_CURRENT_WINDOW:
    close_current_window(window);
    break;
  case ANVIL_SURFACE_MSG_CLOSE_ALL_WINDOWS:
  case ANVIL_SURFACE_MSG_RESTART_ALL_WINDOWS:
    close_all_windows(message->type == ANVIL_SURFACE_MSG_RESTART_ALL_WINDOWS);
    break;
  case ANVIL_SURFACE_MSG_REOPEN_CLOSED_WINDOW:
    reopen_closed_window(window);
    break;
  case ANVIL_SURFACE_MSG_TOGGLE_ALT_NAVIGATION:
    shell.alt_navigation = !shell.alt_navigation;
    SDL_Log("Shell Alt Navigation: %s Project=%u", shell.alt_navigation ? "on" : "off", project->id);
    shell_send_int(project, ANVIL_SURFACE_MSG_ALT_NAVIGATION, shell.alt_navigation);
    windows_changed();
    break;
  case ANVIL_SURFACE_MSG_PANES: {
    const AnvilSurfacePaneReport *report = payload;
    const char *text = (const char *)(report + 1);
    if (project->sidebar) break;
    bool completed = project->sidebar_pane_request && report->request >= project->sidebar_pane_request;
    if (!completed && project->panes && !strcmp(project->panes, text)) break;
    char *panes = _strdup(text);
    if (!panes) {
      SDL_Log("Shell dropped a Pane report: Project=%u allocation failed", project->id);
      break;
    }
    free(project->panes);
    project->panes = panes;
    if (completed) {
      SDL_Log("Shell Sidebar Pane selection completed: Project=%u request=%llu", project->id,
              (unsigned long long)project->sidebar_pane_request);
      project->sidebar_pane_request = 0;
    }
    notify_sidebar_changes();
    break;
  }
  case ANVIL_SURFACE_MSG_DIALOG:
    show_dialog(project, message);
    break;
  case ANVIL_SURFACE_MSG_CLOSE_DECISION:
    if (message->size != sizeof(AnvilSurfaceInt))
      fail_connection(project, "invalid close decision size");
    else
      close_decision(project, value);
    break;
  case ANVIL_SURFACE_MSG_TERMINAL_QUIT_QUERY:
    if (!project->sidebar && project->close_requested_ns) {
      AnvilSurfaceTerminalQuit choice =
        window->closing && !project->unloading ? window->terminal_quit_choice : ANVIL_SURFACE_TERMINAL_QUIT_PROJECT;
      if (choice == ANVIL_SURFACE_TERMINAL_QUIT_ASK && shell.closing_all) choice = shell.close_all_choice;
      shell_send_int(project, ANVIL_SURFACE_MSG_TERMINAL_QUIT_CONTEXT, choice);
    }
    break;
  case ANVIL_SURFACE_MSG_TERMINAL_QUIT_CHOICE:
    if (!project->sidebar && window->closing && !project->unloading && project->close_requested_ns) {
      window->terminal_quit_choice = value;
      if (shell.closing_all) shell.close_all_choice = value;
      SDL_Log("Shell Window Terminal choice: Window=%u choice=%s all=%d", window->id,
              value == ANVIL_SURFACE_TERMINAL_QUIT_KEEP ? "keep" : "end", shell.closing_all);
    }
    break;
  case ANVIL_SURFACE_MSG_EXIT_INTENT:
    if (!message->size) {
      project->intentional_exit = project->exit_announced = true;
      if (!project->unloading) begin_window_close(window);
      else select_after_close(project);
      SDL_Log("Project exit accepted by shell: Project=%u Window=%u close_ms=%.3f; cleanup pending",
              project->id, window->id, project->close_requested_ns
                ? (SDL_GetTicksNS() - project->close_requested_ns) / 1000000.0 : 0.0);
    }
    break;
  case ANVIL_SURFACE_MSG_HAND_OFF:
    /* Another instance shows this Project. It becomes Dormant here, and its Window keeps its other Projects. */
    project->intentional_exit = project->exit_announced = true;
    if (!project->unloading && project->identity && project->project_path) mark_unloading(project);
    SDL_Log("Project handed off to another instance: id=%u Dormant=%d", project->id, project->unloading);
    break;
  case ANVIL_SURFACE_MSG_RESTART:
    /* A Project restarts as itself. Its current directory follows the focused file and can be another folder. */
    if (project->project_path) {
      free(project->restart_path);
      project->restart_path = _strdup(project->project_path);
      project->intentional_exit = true;
    }
    break;
  case ANVIL_SURFACE_MSG_VISIBLE:
    if (message->size == sizeof(AnvilSurfaceInt)) {
      if (value) {
        SDL_ShowWindow(window->window);
        window->shown = true;
      } else if (!value) {
        SDL_HideWindow(window->window);
        window->shown = false;
      }
      send_configure(project);
    }
    break;
  case ANVIL_SURFACE_MSG_OPACITY:
    if (message->size == sizeof(float)) {
      float opacity;
      memcpy(&opacity, payload, sizeof(opacity));
      if (opacity >= 0 && opacity <= 1)
        SDL_SetWindowOpacity(window->window, opacity);
    }
    break;
  case ANVIL_SURFACE_MSG_CURSOR:
    project->child_cursor = value;
    if ((project == window->selected && (window->pointer_in_surface || window->surface_buttons)) ||
        (project == window->sidebar_client && (window->pointer_in_sidebar || window->sidebar_buttons)))
      apply_cursor(value);
    break;
  case ANVIL_SURFACE_MSG_TEXT_INPUT: {
    if (message->size != sizeof(AnvilSurfaceTextInput))
      break;
    const AnvilSurfaceTextInput *input = payload;
    if (input->configuration != project->last_config.configuration) {
      if (input->active >= 0)
        SDL_Log("Shell text input rejected: Window=%u Project=%u reason=configuration received=%llu current=%llu",
                window->id, project->id, (unsigned long long)input->configuration,
                (unsigned long long)project->last_config.configuration);
      break;
    }
    if (input->active >= 0) {
      project->text_active = input->active != 0;
      if (project != window->selected || window->sidebar_focused)
        break;
      if (project->text_active)
        set_text_input(window, true, "project-request");
      else {
        SDL_ClearComposition(window->window);
        set_text_input(window, false, "project-request");
      }
    } else {
      if (project != window->selected || window->sidebar_focused)
        break;
      SDL_Rect rect;
      int cursor;
      if (anvil_surface_text_area(&project->last_config, input, &rect, &cursor)) {
        int point_w, point_h;
        SDL_GetWindowSize(window->window, &point_w, &point_h);
        float sx = (float)point_w / window->buffer_w;
        float sy = (float)point_h / window->buffer_h;
        rect = (SDL_Rect){(int)(rect.x * sx), (int)(rect.y * sy), SDL_max(1, (int)(rect.w * sx)),
                          SDL_max(1, (int)(rect.h * sy))};
        SDL_SetTextInputArea(window->window, &rect, SDL_clamp((int)(cursor * sx), 0, rect.w));
      }
    }
    break;
  }
  case ANVIL_SURFACE_MSG_CLEAR_IME:
    if (message->size == sizeof(uint64_t) &&
        *(uint64_t *)payload == project->last_config.configuration)
      SDL_ClearComposition(window->window);
    break;
  case ANVIL_SURFACE_MSG_WINDOW_MODE:
    apply_window_mode(window, value);
    break;
  case ANVIL_SURFACE_MSG_TITLE: {
    char *title = malloc((size_t)message->size + 1);
    if (!title)
      break;
    memcpy(title, payload, message->size);
    title[message->size] = '\0';
    free(project->title);
    project->title = title;
    if (project == window->selected)
      SDL_SetWindowTitle(window->window, title);
    break;
  }
  case ANVIL_SURFACE_MSG_HIT_TEST:
    if (message->size == sizeof(AnvilSurfaceHitTest) &&
        ((AnvilSurfaceHitTest *)payload)->configuration == project->last_config.configuration) {
      memcpy(&project->hit, payload, sizeof(project->hit));
      project->hit.title_height = SDL_clamp(project->hit.title_height, 0, (int)(96 * window->scale));
      controls_geometry(window);
      int available = SDL_max(0, window->controls.left);
      project->hit.client_x = SDL_clamp(project->hit.client_x, 0, available);
      project->hit.client_width =
          SDL_clamp(project->hit.client_width, 0, available - project->hit.client_x);
      project->hit.client2_x = SDL_clamp(project->hit.client2_x, 0, available);
      project->hit.client2_width =
          SDL_clamp(project->hit.client2_width, 0, available - project->hit.client2_x);
      send_configure(project);
    }
    break;
  case ANVIL_SURFACE_MSG_RAISE:
    if (project != window->selected) {
      if (window->closing)
        break;
      select_project(project, false);
    }
    if (window->shown) {
      if (current_window_mode(window) == ANVIL_SURFACE_WINDOW_MINIMIZED)
        SDL_RestoreWindow(window->window);
      SDL_RaiseWindow(window->window);
      SDL_Log("Shell forwarded raise: foreground=%d", GetForegroundWindow() == window->hwnd);
    }
    break;
  case ANVIL_SURFACE_MSG_FLASH:
    SDL_FlashWindow(window->window, (SDL_FlashOperation)value);
    break;
  case ANVIL_SURFACE_MSG_FILE_DRAG:
    queue_file_drag(window, project, payload, message->size);
    break;
  case ANVIL_SURFACE_MSG_SET_BOUNDS: {
    if (message->size != sizeof(AnvilSurfaceBounds))
      break;
    const AnvilSurfaceBounds *bounds = payload;
    if (bounds->w <= 0 || bounds->h <= 0)
      break;
    SetWindowPos(window->hwnd, NULL, bounds->x, bounds->y, bounds->w, bounds->h,
                 SWP_NOZORDER | SWP_NOACTIVATE);
    break;
  }
  case ANVIL_SURFACE_MSG_BORDERED:
    /* The shell window is always borderless. */
    break;
  default:
    break;
  }
}

static void apply_saved_order(void) {
  if (!shell.saved_order_count) return;
  const char *paths[ANVIL_SHELL_STATE_MAX_PROJECTS];
  for (size_t i = 0; i < shell.saved_order_count; i++) paths[i] = shell.saved_order[i].path;
  uint32_t revision = shell.sidebar.revision;
  anvil_sidebar_apply_order(&shell.sidebar, paths, shell.saved_order_count);
  SDL_Log("Shell Project Sidebar order restored: saved=%u listed=%u changed=%d", (unsigned)shell.saved_order_count,
          (unsigned)shell.sidebar.count, shell.sidebar.revision != revision);
  for (size_t i = 0; i < shell.saved_order_count; i++) free(shell.saved_order[i].path);
  shell.saved_order_count = 0;
}

static AnvilSidebarProject *sidebar_row(uint32_t row_id) {
  for (size_t i = 0; i < shell.sidebar.count; i++)
    if (shell.sidebar.projects[i]->row_id == row_id) return shell.sidebar.projects[i];
  return NULL;
}

/* A Sidebar drag places a Project before or after another Project. All Windows share the order. */
static void reorder_project(const AnvilSurfaceReorderProject *request) {
  AnvilSidebarProject *project = sidebar_row(request->row_id), *anchor = sidebar_row(request->anchor_row_id);
  bool moved = project && anchor && anvil_sidebar_move(&shell.sidebar, project, anchor, request->after != 0);
  SDL_Log("Shell Project Sidebar reorder: row=%u anchor=%u after=%u moved=%d", request->row_id,
          request->anchor_row_id, request->after, moved);
  if (!moved) return;
  windows_changed();
  notify_sidebar_changes();
}

/* ------------------------------------------------------------------------ */
/* Window and input                                                         */

/* The Project Sidebar groups Projects by the last time the user typed or clicked in them, or selected them. */
static void note_project_activity(ShellProject *project) {
  if (!project || project->sidebar || !project->project_path) return;
  AnvilSidebarProject *row = anvil_sidebar_find(&shell.sidebar, project->project_path);
  if (!row) return;
  int64_t now = (int64_t)time(NULL);
  /* The Sidebar shows ages in minutes. More frequent updates would only redraw it and rewrite the state file. */
  if (row->activity && now >= row->activity && now - row->activity < 60) return;
  row->activity = now;
  shell.sidebar.revision++;
  windows_changed();
}

/* Saved activity applies once the Project Sidebar lists its Project. */
static void restore_project_activity(void) {
  size_t kept = 0;
  for (size_t i = 0; i < shell.saved_activity_count; i++) {
    AnvilShellProjectActivity *saved = &shell.saved_activity[i];
    AnvilSidebarProject *row = anvil_sidebar_find(&shell.sidebar, saved->path);
    if (!row) {
      shell.saved_activity[kept++] = *saved;
      continue;
    }
    if (saved->activity > row->activity) {
      row->activity = saved->activity;
      shell.sidebar.revision++;
    }
    free(saved->path);
  }
  shell.saved_activity_count = kept;
}

/* ------------------------------------------------------------------------ */
/* Sidebar width and slide                                                  */

static void leave_surface(ShellWindow *window);
static void clear_composition(ShellWindow *window);

/* Shows the Window's new Sidebar width: the Project and the Sidebar get their new sizes, and the Window composes. */
static void apply_sidebar_layout(ShellWindow *window) {
  if (!layout_sidebar(window)) return;
  window->ui_dirty = true;
  send_configure(window->selected);
  if (window->shown) composite_and_present(window);
}

/* Focus shows a hidden Sidebar until it loses focus. The Window's saved layout keeps it hidden. */
static bool sidebar_shown(ShellWindow *window) {
  return !window->sidebar_hidden || window->sidebar_focused;
}

/* A Window without a Project shows its Sidebar's whole frame, so its Sidebar opens without a slide. */
static bool can_slide(ShellWindow *window) {
  return window->selected != window->empty && window->shown && !window->revealing && !window->live_resize && !window->render_failed && window->rtv &&
         window->present_ready_event && !IsIconic(window->hwnd);
}

/* A sliding Sidebar shows one step at each refresh: the shell's next step runs when DXGI can take a frame. */
static void continue_slide(ShellWindow *window) {
  window->frame_present_pending = true;
  if (window->present_wait) return;
  if (!window->present_ready &&
      RegisterWaitForSingleObject(&window->present_wait, window->present_ready_event, presentation_ready, window,
                                  INFINITE, WT_EXECUTEONLYONCE))
    return;
  /* The swapchain can take a frame now. A failed wait fails the presentation in the next step. */
  presentation_ready(window, FALSE);
}

/* Sets the shown width for the current time. The Project gets its final width when the slide ends. */
static void slide_sidebar(ShellWindow *window) {
  float target = sidebar_shown(window) ? 1.0f : 0.0f;
  float t = (float)(SDL_GetTicksNS() - window->sidebar_slide_start) / (SHELL_SIDEBAR_SLIDE_MS * SDL_NS_PER_MS);
  int shown = window->sidebar_w;
  if (t >= 1.0f || !can_slide(window)) {
    window->sidebar_sliding = false;
    window->sidebar_open = target;
  } else
    window->sidebar_open = window->sidebar_slide_from + (target - window->sidebar_slide_from) * ease_out(t);
  window->frame_present_pending = true;
  apply_sidebar_layout(window);
  if (window->sidebar_w != shown) window->sidebar_slide_steps++;
  if (window->sidebar_sliding) return;
  if (!window->sidebar_w) window->sidebar_floating = false;
  send_configure(window->selected);
  SDL_Log("Shell Sidebar slide ended: Window=%u width=%d steps=%u", window->id, window->sidebar_w,
          window->sidebar_slide_steps);
}

/* Only this Window slides its Sidebar. A Window that is not shown changes at once. */
static void start_sidebar_slide(ShellWindow *window) {
  bool hidden = !sidebar_shown(window);
  /* A closing Sidebar keeps its kind. */
  if (!hidden) window->sidebar_floating = window->sidebar_hidden;
  window->sidebar_dragging = window->sidebar_grip_hover = false;
  window->sidebar_slide_from = window->sidebar_open;
  window->sidebar_slide_start = SDL_GetTicksNS();
  window->sidebar_slide_steps = 0;
  window->sidebar_sliding = can_slide(window);
  if (window->sidebar_sliding) {
    if (hidden) leave_sidebar(window);
    send_configure(window->selected);
    continue_slide(window);
  } else {
    window->sidebar_open = hidden ? 0.0f : 1.0f;
    if (hidden) window->sidebar_floating = false;
    apply_sidebar_layout(window);
    send_configure(window->selected);
  }
}

static void set_sidebar_hidden(ShellWindow *window, bool hidden) {
  if (hidden) focus_sidebar(window, false);
  if (window->sidebar_hidden == hidden) return;
  bool shown = sidebar_shown(window);
  window->sidebar_hidden = hidden;
  SDL_Log("Shell Sidebar %s: Window=%u", hidden ? "hidden" : "shown", window->id);
  if (sidebar_shown(window) != shown) {
    start_sidebar_slide(window);
  } else if (window->sidebar_floating && !hidden) {
    /* The toggle docks a Sidebar that focus shows. */
    window->sidebar_floating = false;
    window->ui_dirty = true;
    send_configure(window->selected);
    if (window->shown) composite_and_present(window);
  }
  windows_changed();
}

/* The Sidebar's edge resizes it, unless it slides or the Project's modal overlay dim covers it. */
static bool sidebar_grip_at(ShellWindow *window, float x, float y) {
  float grip = SDL_max(2.0f, SHELL_SIDEBAR_GRIP_POINTS * window->scale);
  return window->sidebar && window->sidebar_w > 0 && !window->sidebar_sliding && !window->surface_buttons &&
         window->pressed_control < 0 && !overlay_covers_sidebar(window) && y >= window->controls.bottom &&
         x >= window->sidebar_w - grip && x < window->sidebar_w + grip;
}

static void drag_sidebar(ShellWindow *window, float x) {
  float widest = SDL_min((float)SHELL_SIDEBAR_MAX_POINTS, window->buffer_w / window->scale - SHELL_PROJECT_MIN_POINTS);
  float points = SDL_clamp((x - window->sidebar_drag_offset) / window->scale, (float)SHELL_SIDEBAR_MIN_POINTS,
                           SDL_max((float)SHELL_SIDEBAR_MIN_POINTS, widest));
  if ((int)(points + 0.5f) == shell.sidebar_points) return;
  shell.sidebar_points = (int)(points + 0.5f);
  apply_sidebar_layout(window);
}

/* The dragged Window shows each step. Other Windows take the final width, and the shell saves it. */
static void end_sidebar_drag(ShellWindow *window) {
  if (!window->sidebar_dragging) return;
  window->sidebar_dragging = false;
  SDL_Log("Shell Sidebar width: Window=%u points=%d", window->id, shell.sidebar_points);
  for (ShellWindow *other = shell.windows; other; other = other->next) apply_sidebar_layout(other);
  windows_changed();
}

/* Grip hover, drag and double-click reset. Returns whether the Sidebar's edge took the event. */
static bool route_sidebar_grip(ShellWindow *window, const SDL_Event *event) {
  if (event->type == SDL_EVENT_MOUSE_MOTION) {
    if (window->sidebar_dragging) {
      drag_sidebar(window, event->motion.x);
      return true;
    }
    bool grip = sidebar_grip_at(window, event->motion.x, event->motion.y);
    if (grip != window->sidebar_grip_hover) {
      window->sidebar_grip_hover = grip;
      if (grip) {
        leave_sidebar(window);
        leave_surface(window);
        if (window->hovered_control >= 0) {
          window->hovered_control = -1;
          window->ui_hover_dirty = true;
          composite_and_present(window);
        }
      }
      apply_cursor(grip ? ANVIL_SURFACE_CURSOR_SIZEH : ANVIL_SURFACE_CURSOR_ARROW);
    }
    return grip;
  }
  if (event->button.button != SDL_BUTTON_LEFT) return window->sidebar_dragging;
  if (event->type == SDL_EVENT_MOUSE_BUTTON_UP) {
    if (!window->sidebar_dragging) return false;
    end_sidebar_drag(window);
    return true;
  }
  if (!sidebar_grip_at(window, event->button.x, event->button.y)) return false;
  if (event->button.clicks == 2) {
    shell.sidebar_points = SHELL_SIDEBAR_POINTS;
    SDL_Log("Shell Sidebar width reset: points=%d", shell.sidebar_points);
    for (ShellWindow *other = shell.windows; other; other = other->next) apply_sidebar_layout(other);
    windows_changed();
    return true;
  }
  window->sidebar_dragging = true;
  window->sidebar_drag_offset = event->button.x - window->sidebar_w;
  clear_composition(window);
  return true;
}

static void forward_event(ShellWindow *window, const SDL_Event *event, const char *text) {
  anvil_timing_note("input-forward", event->common.timestamp, event->type, window->id);
  ShellProject *project = window->selected;
  if (event->type == SDL_EVENT_KEY_DOWN || event->type == SDL_EVENT_TEXT_INPUT ||
      event->type == SDL_EVENT_MOUSE_BUTTON_DOWN)
    note_project_activity(project);
  AnvilSurfaceInput input;
  SDL_zero(input);
  input.event = *event;
  input.configuration = project->last_config.configuration;
  input.text_len = text ? (uint32_t)strlen(text) : 0;
  if (input.text_len > ANVIL_SURFACE_MAX_PAYLOAD - sizeof(input)) {
    fail_connection(project, "input payload exceeds the protocol bound");
    return;
  }
  if (event->type == SDL_EVENT_TEXT_INPUT) input.event.text.text = NULL;
  if (event->type == SDL_EVENT_TEXT_EDITING) input.event.edit.text = NULL;
  if (event->type >= SDL_EVENT_DROP_FILE && event->type <= SDL_EVENT_DROP_POSITION) {
    input.event.drop.data = NULL;
    input.event.drop.source = NULL;
  }
  shell_send(project, ANVIL_SURFACE_MSG_INPUT, &input, sizeof(input), text, input.text_len);
  if (project->connected && !project->ping_pending) {
    project->ping_pending = true;
    project->ping_sent = SDL_GetTicks();
    shell_send_int(project, ANVIL_SURFACE_MSG_PING, (int)++project->ping_serial);
    SetTimer(window->hwnd, SHELL_LIVENESS_TIMER, SHELL_UNRESPONSIVE_MS, NULL);
  }
}

static void clear_composition(ShellWindow *window) {
  SDL_ClearComposition(window->window);
  SDL_Event event = {0};
  event.type = SDL_EVENT_TEXT_EDITING;
  forward_event(window, &event, "");
}

/* SDL owns a Project drag's capture, so it keeps reporting motion and the release outside the Window. A
 * raw SetCapture left SDL dropping the Window's mouse focus there, which lost the button release. */
static void capture_surface_pointer(ShellWindow *window) {
  if (!SDL_CaptureMouse(true)) {
    SDL_Log("Shell pointer capture fell back to native capture: %s", SDL_GetError());
    SetCapture(window->hwnd);
  }
}

static void release_surface_pointer(ShellWindow *window) {
  SDL_CaptureMouse(false);
  if (GetCapture() == window->hwnd) ReleaseCapture();
}

static void send_sidebar_input(ShellWindow *window, const SDL_Event *event);

static void cancel_input(ShellWindow *window) {
  ShellProject *project = window->selected;
  end_sidebar_drag(window);
  window->sidebar_grip_hover = false;
  Uint32 buttons = window->surface_buttons;
  window->sidebar_buttons = 0;
  window->surface_buttons = 0;
  window->pressed_control = -1;
  window->pointer_in_surface = false;
  window->hovered_control = -1;
  window->ui_hover_dirty = true;
  release_surface_pointer(window);
  /* A release would complete a Sidebar drag at the pointer. Leaving cancels it. */
  leave_sidebar(window);
  for (int button = 1; button <= 5; button++) {
    if (!(buttons & SDL_BUTTON_MASK(button))) continue;
    SDL_Event event = {0};
    event.type = SDL_EVENT_MOUSE_BUTTON_UP;
    event.button.button = button;
    event.button.x = window->pointer_x;
    event.button.y = window->pointer_y;
    anvil_surface_translate_input(&project->last_config, &event);
    forward_event(window, &event, NULL);
  }
  clear_composition(window);
  SDL_Event leave = {0};
  leave.type = SDL_EVENT_WINDOW_MOUSE_LEAVE;
  forward_event(window, &leave, NULL);
  apply_cursor(ANVIL_SURFACE_CURSOR_ARROW);
}

/* The Windows drag loop runs its own message loop. A timer runs the shell's events and steps meanwhile, so each
 * Window keeps drawing and each Project keeps its connection, as SDL does during a live resize. A step can only
 * report the end of the last Window, which the next normal step reports again. */
static void file_drag_step(void) {
  SDL_Event events[16];
  int count;
  while ((count = SDL_PeepEvents(events, SDL_arraysize(events), SDL_GETEVENT, SDL_EVENT_FIRST, SDL_EVENT_LAST)) > 0)
    for (int i = 0; i < count; i++) anvil_shell_event(NULL, &events[i]);
  anvil_shell_iterate(NULL);
}

static void run_file_drag(void) {
  char *list = shell.file_drag_list;
  size_t size = shell.file_drag_size;
  ShellWindow *window = window_for_id(shell.file_drag_window);
  if (!list) return;
  if (window && file_drag_button_down(window)) {
    /* The drag loop takes the pointer and its release, so the Project gets its release now. */
    cancel_input(window);
    SetTimer(shell.service_hwnd, SHELL_FILE_DRAG_TIMER, USER_TIMER_MINIMUM, NULL);
    anvil_file_drag_run(window->hwnd, list, size);
    KillTimer(shell.service_hwnd, SHELL_FILE_DRAG_TIMER);
  } else {
    SDL_Log("Shell file drag did not start: the button is up or the Window closed");
  }
  free(list);
  shell.file_drag_list = NULL;
}

static void leave_surface(ShellWindow *window) {
  if (window->pointer_in_surface) {
    window->pointer_in_surface = false;
    SDL_Event leave = {0};
    leave.type = SDL_EVENT_WINDOW_MOUSE_LEAVE;
    forward_event(window, &leave, NULL);
  }
  if (!window->surface_buttons && !window->pointer_in_sidebar && !window->sidebar_buttons)
    apply_cursor(ANVIL_SURFACE_CURSOR_ARROW);
}

/* The Sidebar takes pointer input unless the Project's modal overlay dim covers it. A Sidebar popup takes it in the
 * whole Window. */
static bool sidebar_takes_pointer(ShellWindow *window, float x) {
  if (window->surface_buttons || !shell.sidebar_process || !shell.sidebar_process->connected) return false;
  return sidebar_popup_shown(window) || (!overlay_covers_sidebar(window) && x >= 0 && x < window->sidebar_w);
}

static void send_sidebar_input(ShellWindow *window, const SDL_Event *event) {
  if (!window->sidebar_client || !shell.sidebar_process || !shell.sidebar_process->connected) return;
  anvil_timing_note("sidebar-input-forward", event->common.timestamp, event->type, window->id);
  AnvilSurfaceInput input = {.event = *event, .configuration = window->sidebar_client->last_config.configuration};
  /* A sliding Sidebar shows its surface moved left. */
  float slide = (float)(window->sidebar_full_w - window->sidebar_w);
  if (event->type == SDL_EVENT_MOUSE_MOTION) input.event.motion.x += slide;
  else if (event->type == SDL_EVENT_MOUSE_BUTTON_DOWN || event->type == SDL_EVENT_MOUSE_BUTTON_UP)
    input.event.button.x += slide;
  else if (event->type == SDL_EVENT_MOUSE_WHEEL) input.event.wheel.mouse_x += slide;
  else if (event->type >= SDL_EVENT_DROP_FILE && event->type <= SDL_EVENT_DROP_POSITION && event->drop.x >= 0)
    input.event.drop.x += slide;
  if (!window->sidebar_input_ns) window->sidebar_input_ns = SDL_GetTicksNS();
  const char *text = NULL;
  if (event->type == SDL_EVENT_TEXT_INPUT) { text = event->text.text; input.event.text.text = NULL; }
  if (event->type == SDL_EVENT_TEXT_EDITING) { text = event->edit.text; input.event.edit.text = NULL; }
  if (event->type >= SDL_EVENT_DROP_FILE && event->type <= SDL_EVENT_DROP_POSITION) {
    text = event->drop.data;
    input.event.drop.data = NULL;
    input.event.drop.source = NULL;
  }
  input.text_len = text ? (uint32_t)strlen(text) : 0;
  if (input.text_len > ANVIL_SURFACE_MAX_PAYLOAD - sizeof(input) - sizeof(AnvilSidebarSurfacePacket)) return;
  shell_send(window->sidebar_client, ANVIL_SURFACE_MSG_INPUT, &input, sizeof(input), text, input.text_len);
}

/* The focused Sidebar or else the Selected Project gets keyboard input. A Sidebar popup takes the keyboard, as a
 * native menu does, without the Project's keyboard focus. */
static void route_keyboard(ShellWindow *window, const SDL_Event *event, const char *text) {
  ShellProject *project = window->selected;
  if (window->sidebar_focused || sidebar_popup_shown(window)) {
    if (!window->sidebar_client || !shell.sidebar_process || !shell.sidebar_process->connected)
      log_input_state(window, "drop-sidebar-disconnected", event);
    send_sidebar_input(window, event);
  } else if (project->state == SHELL_READY || project->state == SHELL_CLOSING) {
    if (!project->connected) log_input_state(window, "drop-project-disconnected", event);
    forward_event(window, event, text);
  } else log_input_state(window, "drop-project-not-ready", event);
}

/* Alt Navigation sends the replacement keys of an Alt chord. Returns true when it handled the key event. */
static bool route_alt_navigation(ShellWindow *window, const SDL_Event *event) {
  SDL_Scancode scancode = event->key.scancode;
  if (scancode <= SDL_SCANCODE_UNKNOWN || scancode >= SDL_SCANCODE_COUNT) return false;
  if (event->type == SDL_EVENT_KEY_UP) {
    bool replaced = shell.alt_navigation_held[scancode];
    shell.alt_navigation_held[scancode] = false;
    return replaced;
  }
  if (!shell.alt_navigation) return false;
  AnvilAltNavigationKey keys[ANVIL_ALT_NAVIGATION_MAX_KEYS];
  size_t count = anvil_alt_navigation_keys(scancode, event->key.mod, keys);
  if (!count) return false;
  shell.alt_navigation_held[scancode] = true;
  for (size_t i = 0; i < count; i++) {
    SDL_Event key = *event;
    key.type = keys[i].down ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
    key.key.scancode = keys[i].scancode;
    key.key.key = SDL_GetKeyFromScancode(keys[i].scancode, keys[i].mod, false);
    key.key.mod = keys[i].mod;
    key.key.raw = 0;
    key.key.down = keys[i].down;
    key.key.repeat = false;
    route_keyboard(window, &key, NULL);
    if (keys[i].space) {
      SDL_Event text = {0};
      text.type = SDL_EVENT_TEXT_INPUT;
      text.text.timestamp = event->key.timestamp;
      text.text.windowID = event->key.windowID;
      text.text.text = " ";
      route_keyboard(window, &text, text.text.text);
    }
  }
  return true;
}

/* The Sidebar keeps the keyboard while the Selected Project cannot take it, so a key always has a receiver. */
static void focus_sidebar(ShellWindow *window, bool focused) {
  bool available = !overlay_covers_sidebar(window) && window->sidebar_client && shell.sidebar_process &&
                   shell.sidebar_process->connected && shell.sidebar_process->state != SHELL_FAILED;
  /* A closing Window keeps the keyboard for its Close choices. */
  if (focused && (!available || window->closing)) return;
  if (!focused && available && window->sidebar_focused && !takes_keyboard(window->selected) &&
      !window->closing) {
    SDL_Log("Shell Sidebar keeps the keyboard: Window=%u Project=%u cannot take it", window->id,
            window->selected->id);
    return;
  }
  if (window->sidebar_focused == focused) return;
  /* A Peek needs the keyboard in the Sidebar. An activation keeps it until the selection. */
  if (!focused && !window->peek_committing) end_peek(window, "the Sidebar lost the keyboard");
  clear_composition(window);
  bool shown = sidebar_shown(window);
  window->sidebar_focused = focused;
  if (sidebar_shown(window) != shown) start_sidebar_slide(window);
  if (window->selected->connected)
    shell_send_int(window->selected, ANVIL_SURFACE_MSG_FOCUS, !focused && window_focused(window));
  if (window->sidebar_client && shell.sidebar_process && shell.sidebar_process->connected)
    shell_send_int(window->sidebar_client, ANVIL_SURFACE_MSG_FOCUS, focused);
  set_text_input(window, focused || window->selected->text_active, "sidebar-focus");
  if (focused) {
    SDL_Rect rect = {8, 8, SDL_max(1, (int)(window->sidebar_full_w / window->scale) - 16), 24};
    SDL_SetTextInputArea(window->window, &rect, 0);
  }
  SDL_Log("Shell Sidebar focus: Window=%u focused=%d", window->id, focused);
  log_input_state(window, "sidebar-focus", NULL);
}

static void leave_sidebar(ShellWindow *window) {
  if (window->sidebar_buttons) return;
  if (!window->pointer_in_sidebar) return;
  window->pointer_in_sidebar = false;
  if (!window->sidebar_client || !shell.sidebar_process || !shell.sidebar_process->connected) return;
  AnvilSurfaceInput input = {.configuration = window->sidebar_client->last_config.configuration};
  input.event.type = SDL_EVENT_WINDOW_MOUSE_LEAVE;
  shell_send(window->sidebar_client, ANVIL_SURFACE_MSG_INPUT, &input, sizeof(input), NULL, 0);
}

static int control_at(ShellWindow *window, float x, float y) {
  ShellProject *project = window->selected;
  POINT point = {(LONG)x, (LONG)y};
  RECT sidebar_button = sidebar_restart_rect(window);
  if (sidebar_restart_offered() && PtInRect(&sidebar_button, point))
    return 5;
  if (PtInRect(&window->controls, point)) {
    int width = SDL_max(1, (window->controls.right - window->controls.left) / 3);
    return SDL_min(2, ((int)x - window->controls.left) / width);
  }
  if (project->state == SHELL_FAILED) {
    if (PtInRect(&window->restart_button, point))
      return 3;
    if (PtInRect(&window->close_button, point))
      return 4;
  }
  return -1;
}

static void perform_control(ShellWindow *window, int control) {
  ShellProject *project = window->selected;
  SDL_Log("Shell native control: %d state=%d", control, project->state);
  window->resize_wait_disabled = true;
  if (control == 5) {
    if (shell.sidebar_restart_timer) KillTimer(shell.service_hwnd, shell.sidebar_restart_timer);
    shell.sidebar_restart_timer = 0;
    shell.sidebar_restart_attempts = 0;
    shell.sidebar_restart_limited = false;
    shell.sidebar_failure_since = 0;
    shell.sidebar_waiting_exit = false;
    ShellProject *sidebar = shell.sidebar_process;
    if (sidebar && sidebar->process.hProcess &&
        WaitForSingleObject(sidebar->process.hProcess, 0) == WAIT_TIMEOUT)
      anvil_process_terminate(sidebar->process.hProcess, 125);
    rebuild_gpu(window);
    start_sidebar();
    return;
  }
  if (control == 0)
    SDL_MinimizeWindow(window->window);
  else if (control == 1) {
    if (current_window_mode(window) == ANVIL_SURFACE_WINDOW_MAXIMIZED)
      SDL_RestoreWindow(window->window);
    else
      SDL_MaximizeWindow(window->window);
  } else if (control == 3) {
    if (!project->project_path) {
      SDL_Log("Shell Restart unavailable: no Project path");
      return;
    }
    if (project->process.hProcess &&
        WaitForSingleObject(project->process.hProcess, 0) != WAIT_OBJECT_0) {
      SDL_Log("Shell Restart refused: previous Project has not exited");
      return;
    }
    if (!rebuild_gpu(window)) return;
    project->restart_path = _strdup(project->project_path);
    window->closing = false;
    if (!project->restart_path || !start_project(project, 0, NULL)) {
      free(project->restart_path);
      project->restart_path = NULL;
      set_state(project, SHELL_FAILED);
    } else {
      free(project->restart_path);
      project->restart_path = NULL;
      /* The restarted Project takes the keyboard back from the Sidebar. */
      focus_sidebar(window, false);
      composite_and_present(window);
    }
  } else if (control == 4) {
    begin_unload(project);
  } else {
    close_current_window(window);
  }
}

static bool surface_contains(ShellWindow *window, float x, float y) {
  ShellProject *project = window->selected;
  const AnvilSurfaceConfigure *config = &project->last_config;
  return x >= config->origin_x && y >= config->origin_y && x < config->origin_x + config->pixel_w &&
         y < config->origin_y + config->pixel_h;
}

static void route_motion(ShellWindow *window, SDL_Event *event) {
  ShellProject *project = window->selected;
  window->pointer_x = event->motion.x;
  window->pointer_y = event->motion.y;
  if (window->sidebar_buttons) {
    send_sidebar_input(window, event);
    apply_cursor(window->sidebar_client->child_cursor);
    return;
  }
  bool popup = sidebar_popup_shown(window) && window->pressed_control < 0;
  if (!popup && window->pressed_control < 0 && route_sidebar_grip(window, event)) return;
  int control = popup ? -1 : control_at(window, event->motion.x, event->motion.y);
  if (window->hovered_control != control) {
    window->hovered_control = control;
    window->ui_hover_dirty = true;
    composite_and_present(window);
  }
  if (window->pressed_control < 0 && sidebar_takes_pointer(window, event->motion.x) &&
      (popup || event->motion.y >= window->controls.bottom)) {
    window->pointer_in_sidebar = true;
    leave_surface(window);
    apply_cursor(window->sidebar_client->child_cursor);
    send_sidebar_input(window, event);
    return;
  }
  leave_sidebar(window);
  if (!window->surface_buttons &&
      (control >= 0 || window->pressed_control >= 0 || project->state == SHELL_STARTING ||
       project->state == SHELL_FAILED || project->state == SHELL_DORMANT)) {
    leave_surface(window);
    if (control >= 3) apply_cursor(ANVIL_SURFACE_CURSOR_HAND);
    return;
  }
  bool inside = surface_contains(window, event->motion.x, event->motion.y) && control < 0;
  /* A Peek shows content that the Selected Project does not show, so the pointer does not reach the Project. */
  if (peek_active(window) && !window->surface_buttons) {
    leave_surface(window);
    if (inside) apply_cursor(ANVIL_SURFACE_CURSOR_ARROW);
    return;
  }
  if (!inside)
    leave_surface(window);
  if (window->surface_buttons || inside) {
    if (inside && !window->pointer_in_surface) {
      window->pointer_in_surface = true;
      apply_cursor(project->child_cursor);
      SDL_Event enter = {0};
      enter.type = SDL_EVENT_WINDOW_MOUSE_ENTER;
      forward_event(window, &enter, NULL);
    }
    anvil_surface_translate_input(&project->last_config, event);
    forward_event(window, event, NULL);
  }
}

/* The hit test reports the Maximize button as non-client, so SDL reports a leave when the pointer moves onto it. */
static bool pointer_on_maximize(ShellWindow *window) {
  POINT point;
  if (!GetCursorPos(&point) || WindowFromPoint(point) != window->hwnd) return false;
  ScreenToClient(window->hwnd, &point);
  RECT maximize = control_rect(window, 1);
  return PtInRect(&maximize, point);
}

static void route_button(ShellWindow *window, SDL_Event *event) {
  ShellProject *project = window->selected;
  window->pointer_x = event->button.x;
  window->pointer_y = event->button.y;
  Uint32 mask = SDL_BUTTON_MASK(event->button.button);
  if (window->sidebar_buttons) {
    if (event->type == SDL_EVENT_MOUSE_BUTTON_DOWN) window->sidebar_buttons |= mask;
    else window->sidebar_buttons &= ~mask;
    send_sidebar_input(window, event);
    if (!window->sidebar_buttons) {
      release_surface_pointer(window);
      if (!sidebar_takes_pointer(window, event->button.x)) {
        leave_sidebar(window);
        apply_cursor(ANVIL_SURFACE_CURSOR_ARROW);
      }
    }
    return;
  }
  bool down = event->type == SDL_EVENT_MOUSE_BUTTON_DOWN;
  bool popup = sidebar_popup_shown(window) && window->pressed_control < 0;
  if (!popup && !window->surface_buttons && window->pressed_control < 0 && route_sidebar_grip(window, event)) return;
  int control = popup ? -1 : control_at(window, event->button.x, event->button.y);
  if (control < 0 && window->pressed_control < 0 && sidebar_takes_pointer(window, event->button.x)) {
    window->pointer_in_sidebar = true;
    leave_surface(window);
    if (down) {
      window->sidebar_buttons |= mask;
      capture_surface_pointer(window);
    }
    apply_cursor(window->sidebar_client->child_cursor);
    send_sidebar_input(window, event);
    return;
  }
  if (!window->surface_buttons && (control >= 0 || window->pressed_control >= 0)) {
    leave_surface(window);
    if (event->button.button != SDL_BUTTON_LEFT)
      return;
    window->hovered_control = control;
    if (down) {
      clear_composition(window);
      window->pressed_control = control;
      SetCapture(window->hwnd);
    } else {
      int pressed = window->pressed_control;
      window->pressed_control = -1;
      ReleaseCapture();
      if (control >= 0 && pressed == control)
        perform_control(window, control);
    }
    window->ui_hover_dirty = true;
    composite_and_present(window);
    return;
  }
  if (project->state == SHELL_STARTING || project->state == SHELL_FAILED ||
      project->state == SHELL_DORMANT)
    return;
  if (down) {
    if (!window->surface_buttons && !surface_contains(window, event->button.x, event->button.y)) {
      clear_composition(window);
      return;
    }
    /* A press on a Peek ends it and gives the Project the keyboard. The press does not act on content that the
     * user did not see. */
    if (!window->surface_buttons && peek_active(window)) {
      end_peek(window, "pointer press");
      focus_sidebar(window, false);
      return;
    }
    focus_sidebar(window, false);
    window->surface_buttons |= mask;
    capture_surface_pointer(window);
  } else {
    if (!(window->surface_buttons & mask))
      return;
    window->surface_buttons &= ~mask;
    if (!window->surface_buttons) {
      release_surface_pointer(window);
      if (!surface_contains(window, event->button.x, event->button.y) || control >= 0)
        leave_surface(window);
    }
  }
  anvil_surface_translate_input(&project->last_config, event);
  forward_event(window, event, NULL);
}

static uint16_t project_close_message(void) {
  /* Both restart and update save Workspaces and detach Terminal Sessions. */
  return shell.updating || shell.restarting_all ? ANVIL_SURFACE_MSG_PREPARE_UPDATE : ANVIL_SURFACE_MSG_CLOSE;
}

static void request_close(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  forget_peek(project);
  if (project == window->selected && !project->unloading)
    begin_window_close(window);
  if (project->resolving) {
    project->failed_close = true;
    return;
  }
  if (project->launch && !project->launch->taken) {
    if (!project->close_requested_ns) {
      project->close_requested_ns = SDL_GetTicksNS();
      project->close_serial++;
      arm_close_timer(project);
    }
    set_state(project, SHELL_CLOSING);
    return;
  }
  if (!project->process.hProcess ||
      WaitForSingleObject(project->process.hProcess, 0) == WAIT_OBJECT_0) {
    project->failed_close = true;
    return;
  }
  if (project->close_requested_ns) {
    SDL_Log("Shell ignored repeated Close while a decision is pending");
    return;
  }
  project->close_requested_ns = SDL_GetTicksNS();
  project->close_serial++;
  arm_close_timer(project);
  if (!project->connected) {
    set_state(project, SHELL_CLOSING);
    composite_and_present(window);
    return;
  }
  set_state(project, SHELL_CLOSING);
  composite_and_present(window);
  shell_send(project, project_close_message(), NULL, 0, NULL, 0);
}

static void handle_connected(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->sidebar) {
    project->connected = true;
    send_configure(project);
    for (ShellWindow *item = shell.windows; item; item = item->next) {
      ShellProject *client = item->sidebar_client;
      if (!client || item->closing) continue;
      client->connected = true;
      client->connection = project->connection;
      client->process.dwProcessId = project->process.dwProcessId;
      client->last_config = (AnvilSurfaceConfigure){0};
      client->state = SHELL_STARTING;
      send_configure(client);
    }
    SDL_Log("Shell Sidebar connected: pid=%lu connection=%u",
            (unsigned long)project->process.dwProcessId, project->connection);
    return;
  }
  if (project->state == SHELL_FAILED)
    return;
  SDL_Log("Anvil shell connected to surface process %lu",
          (unsigned long)project->process.dwProcessId);
  project->connected = true;
  set_responsive(project);
  send_configure(project);
  bool focused = project == window->selected && !window->sidebar_focused &&
                 (anvil_latency_probe_enabled() ||
                  (SDL_GetWindowFlags(window->window) & SDL_WINDOW_INPUT_FOCUS) != 0);
  shell_send_int(project, ANVIL_SURFACE_MSG_FOCUS, focused ? 1 : 0);
  if (project->close_requested_ns)
    shell_send(project, project_close_message(), NULL, 0, NULL, 0);
}

/* Runs on the launch server thread. */
static bool notify_external(AnvilShellLaunchRequest *request) {
  SDL_Event event = {.type = shell.event_type};
  event.user.code = SHELL_EVENT_EXTERNAL;
  event.user.data1 = request;
  return SDL_PushEvent(&event);
}

static void accept_external(AnvilShellLaunchRequest *request) {
  SDL_Log("Shell external launch received: pid=%lu arguments=%d",
          (unsigned long)anvil_shell_launch_client_pid(request), anvil_shell_launch_argc(request) - 2);
  if (shell.restarting_all) {
    anvil_shell_launch_finish(request, ANVIL_SHELL_LAUNCH_BUSY);
    return;
  }
  if (anvil_shell_launch_argc(request) == 3 &&
      !strcmp(anvil_shell_launch_argv(request)[2], "--prepare-update")) {
    if (!shell.updating) {
      /* Keep the complete Window layout, not the empty layout left by Close. */
      save_windows(true);
      shell.state_enabled = false;
      shell.updating = true;
      SDL_Log("Shell update: save Workspaces and detach Terminal Sessions");
    } else {
      SDL_Log("Shell update: resume unfinished Window Close requests");
    }
    for (ShellWindow *item = shell.windows; item; item = item->next) {
      begin_window_close(item);
      request_close(item->selected);
    }
    anvil_shell_launch_finish(request, ANVIL_SHELL_LAUNCH_ACCEPTED);
    return;
  }
  /* A Terminal Session can move to another Project after its shell started, so its environment can name the old
   * Project. The Sidebar list names the Project whose record holds the session now. */
  const char *terminal_project = anvil_shell_launch_terminal_project(request);
  const char *terminal_id = anvil_shell_launch_terminal_id(request);
  for (size_t i = 0; terminal_id[0] && i < shell.sidebar.count; i++) {
    const AnvilSidebarProject *row = shell.sidebar.projects[i];
    for (size_t j = 0; j < row->terminal_count; j++)
      if (!strcmp(row->terminals[j].id, terminal_id)) terminal_project = row->path;
  }
  if (shell.shutting_down || shell.updating ||
      !queue_resolution(NULL, terminal_project[0] ? terminal_project : anvil_shell_launch_cwd(request),
                        terminal_project[0] ? 0 : anvil_shell_launch_argc(request),
                        terminal_project[0] ? NULL : anvil_shell_launch_argv(request), false, false, true, request))
    anvil_shell_launch_finish(request, ANVIL_SHELL_LAUNCH_BUSY);
}

SDL_AppResult anvil_shell_event(void *appstate, SDL_Event *event) {
  anvil_timing_note("shell-event", event->common.timestamp, event->type, 0);
  ShellWindow *window = NULL;
  ShellProject *project = NULL;
  (void)appstate;
  if (event->type == shell.event_type) {
    if (event->user.code == SHELL_EVENT_PRESENT_READY) {
      ShellWindow *window = window_for_id(event->user.windowID);
      if (window && window->present_wait) {
        UnregisterWaitEx(window->present_wait, INVALID_HANDLE_VALUE);
        window->present_wait = NULL;
        if (!window->present_debt) {
          window->present_ready = true;
        } else {
          window->present_debt--;
          if (window->frame_present_pending) continue_slide(window);
        }
      }
      return SDL_APP_CONTINUE;
    }
    if (event->user.code == SHELL_EVENT_PICKER_RESULT) {
      finish_project_picker(event->user.data1);
      return SDL_APP_CONTINUE;
    }
    if (event->user.code == SHELL_EVENT_EXTERNAL) {
      accept_external(event->user.data1);
      return SDL_APP_CONTINUE;
    }
    if (event->user.code == SHELL_EVENT_RETIRED) return SDL_APP_CONTINUE;
    if (event->user.code == SHELL_EVENT_MESSAGE) {
      ShellMessage *message = event->user.data1;
      SDL_AddAtomicInt(&message->owner->inbound_bytes, -(int)(sizeof(*message) + message->size));
    }
    project = project_for_connection(event->user.windowID);
    window = project ? window_for_id(project->window_id) : NULL;
    if (!project || !window) {
      if (event->user.code == SHELL_EVENT_MESSAGE) {
        free_message(event->user.data1);
      } else if (event->user.code == SHELL_EVENT_DIALOG_RESULT) {
        ShellDialog *dialog = event->user.data1;
        free_dialog(dialog);
        SDL_Log("Shell discarded a late file dialog result for an old connection");
      } else if (event->user.code == SHELL_EVENT_FORCE_RESULT) {
        ForceCloseDialog *dialog = event->user.data1;
        free_force_dialog(dialog);
      }
      return SDL_APP_CONTINUE;
    }
    if (event->user.code == SHELL_EVENT_FRAME && event->user.data2 &&
        (Uint32)(uintptr_t)event->user.data2 != window->id) return SDL_APP_CONTINUE;
    check_gpu_failure(window);
    switch (event->user.code) {
    case SHELL_EVENT_LAUNCHED:
      finish_launch(project);
      break;
    case SHELL_EVENT_START_TIMEOUT: {
      bool visible = IsWindowVisible(window->hwnd) && !IsIconic(window->hwnd);
      if (project->sidebar) {
        /* A hidden Sidebar renders nothing until it is shown. */
        visible = false;
        for (ShellWindow *item = shell.windows; item; item = item->next)
          visible |= !item->closing && item->sidebar_w > 0 && IsWindowVisible(item->hwnd) && !IsIconic(item->hwnd);
      }
      if ((project->sidebar || project == window->selected) && project->state == SHELL_STARTING && visible)
        fail_connection(project, "startup deadline expired before the first frame");
      break;
    }
    case SHELL_EVENT_CONNECTED:
      handle_connected(project);
      break;
    case SHELL_EVENT_FRAME:
      if (project && project->sidebar) {
        handle_sidebar_frame(window);
        break;
      }
      if (project == window->selected)
        handle_frame(window);
      else if (project == window->peek)
        handle_peek_frame(window);
      else {
        SDL_LockMutex(project->lock);
        project->frame_pending = false;
        SDL_UnlockMutex(project->lock);
        SDL_Log("Shell discarded a frame from an unselected Project: id=%u", project->id);
      }
      break;
    case SHELL_EVENT_DISCONNECTED:
      if (!project->intentional_exit)
        fail_connection(project, "pipe connection ended");
      break;
    case SHELL_EVENT_MESSAGE:
      handle_message(project, event->user.data1);
      free_message(event->user.data1);
      break;
    case SHELL_EVENT_DIALOG_RESULT:
      finish_dialog(project, event->user.data1);
      break;
    case SHELL_EVENT_CLOSE_TIMEOUT:
      if ((Uint32)(uintptr_t)event->user.data2 == project->close_serial &&
          project->close_requested_ns && !project->close_waiting) {
        SDL_Log("Shell close deadline expired: Project=%u connection=%u pid=%lu Window=%u connected=%d "
                "exit_announced=%d elapsed_ms=%.3f", project->id, project->connection,
                (unsigned long)project->process.dwProcessId, project->window_id, project->connected,
                project->exit_announced, (SDL_GetTicksNS() - project->close_requested_ns) / 1000000.0);
        project->close_timer = 0;
        if (project->process.hProcess &&
            WaitForSingleObject(project->process.hProcess, 0) == WAIT_OBJECT_0) {
          project->failed_close = true;
          break;
        }
        offer_force_close(project);
      }
      break;
    case SHELL_EVENT_FORCE_RESULT: {
      ForceCloseDialog *dialog = event->user.data1;
      if (dialog->serial == project->close_serial && project->close_requested_ns) {
        project->close_prompt = false;
        if (dialog->force) {
          if (WaitForSingleObject(dialog->process, 0) != WAIT_TIMEOUT ||
              anvil_process_terminate(dialog->process, 125)) {
            project->intentional_exit = project->exit_announced = true;
            project->failed_close = true;
            stop_close_timer(project);
            SDL_Log("Shell explicitly forced Project close; Terminal Sessions remain independent");
          } else {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Project forced close failed: %lu",
                         (unsigned long)GetLastError());
            arm_close_timer(project);
          }
        } else {
          project->close_requested_ns = SDL_GetTicksNS();
          arm_close_timer(project);
          SDL_Log("Shell close timeout: Wait selected");
        }
      }
      free_force_dialog(dialog);
      break;
    }
    case SHELL_EVENT_EXITED:
      SDL_Log("Anvil shell surface process exited with code %d: Project=%u Window=%u close_ms=%.3f "
              "connection=%u pid=%lu Sidebar=%d exit_hex=0x%08lx intentional_exit=%d exit_announced=%d "
              "close_requested=%d replacement=%d state=%d",
              (int)(intptr_t)event->user.data2, project->id, project->window_id,
              project->close_requested_ns ? (SDL_GetTicksNS() - project->close_requested_ns) / 1000000.0 : 0.0,
              project->connection, (unsigned long)project->process.dwProcessId, project->sidebar,
              (unsigned long)(DWORD)(intptr_t)event->user.data2, project->intentional_exit, project->exit_announced,
              project->close_requested_ns != 0, project->restart_path != NULL, project->state);
      if (project->sidebar) {
        project->connected = false;
        stop_close_timer(project);
        set_state(project, SHELL_FAILED);
        SDL_Log("Shell Sidebar exited; Project and native controls remain available");
        schedule_sidebar_restart();
        break;
      }
      stop_close_timer(project);
      end_color_theme_preview(project);
      if (project->restart_path) {
        char *path = _strdup(project->restart_path);
        bool started = false;
        if (path) {
          free(project->project_path);
          project->project_path = path;
          started = start_project(project, 0, NULL);
        }
        free(project->restart_path);
        project->restart_path = NULL;
        if (!started) {
          project->intentional_exit = false;
          fail_connection(project, "Project replacement startup failed");
        }
        return SDL_APP_CONTINUE;
      }
      if (project->close_requested_ns || (project->intentional_exit &&
          (project->exit_announced || (int)(intptr_t)event->user.data2 == 0))) {
        project->connected = false;
        project->failed_close = true;
        if (!project->unloading) {
          /* Exit intent already started Close. A later Project may have cancelled it. */
          if (!project->close_requested_ns && !project->exit_announced) begin_window_close(window);
          if (window->closing && project != window->selected && !window->selected->exit_announced)
            request_close(window->selected);
          if (!window->closing && project->identity && project->project_path)
            mark_unloading(project);
        }
        return SDL_APP_CONTINUE;
      }
      reset_unload(project);
      project->intentional_exit = false;
      project->failed_close = false;
      set_state(project, SHELL_FAILED);
      project->connected = false;
      if (project != window->selected)
        return SDL_APP_CONTINUE;
      cancel_input(window);
      SDL_Log("Project failed unexpectedly; retain shell for recovery");
      SDL_SetWindowTitle(window->window, "Anvil - Project failed");
      SDL_ShowWindow(window->window);
      window->shown = true;
      composite_and_present(window);
      return SDL_APP_CONTINUE;
    }
    return SDL_APP_CONTINUE;
  }

  if (event->type == SDL_EVENT_QUIT) {
    close_all_windows(false);
    return SDL_APP_CONTINUE;
  }
  /* A remote session can change a display's refresh rate under an open Window. */
  if (event->type == SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED || event->type == SDL_EVENT_DISPLAY_DESKTOP_MODE_CHANGED) {
    for (ShellWindow *item = shell.windows; item; item = item->next)
      if (item->selected) send_configure(item->selected);
    return SDL_APP_CONTINUE;
  }
  SDL_Window *native = SDL_GetWindowFromEvent(event);
  if (!native) return SDL_APP_CONTINUE;
  HWND hwnd = (HWND)SDL_GetPointerProperty(SDL_GetWindowProperties(native),
                                          SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
  window = (ShellWindow *)GetPropW(hwnd, L"AnvilShellWindow");
  if (!window) return SDL_APP_CONTINUE;
  project = window->selected;
  check_gpu_failure(window);
  check_transport_failure(project);
  /* SDL points become physical client pixels only at this boundary. */
  int point_w, point_h;
  SDL_GetWindowSize(window->window, &point_w, &point_h);
  float sx = point_w > 0 ? (float)window->buffer_w / point_w : 1;
  float sy = point_h > 0 ? (float)window->buffer_h / point_h : 1;
  switch (event->type) {
  case SDL_EVENT_MOUSE_MOTION:
    event->motion.x *= sx;
    event->motion.y *= sy;
    event->motion.xrel *= sx;
    event->motion.yrel *= sy;
    break;
  case SDL_EVENT_MOUSE_BUTTON_DOWN:
  case SDL_EVENT_MOUSE_BUTTON_UP:
    event->button.x *= sx;
    event->button.y *= sy;
    break;
  case SDL_EVENT_MOUSE_WHEEL:
    event->wheel.mouse_x *= sx;
    event->wheel.mouse_y *= sy;
    break;
  case SDL_EVENT_DROP_POSITION:
  case SDL_EVENT_DROP_FILE:
  case SDL_EVENT_DROP_TEXT:
    event->drop.x *= sx;
    event->drop.y *= sy;
    break;
  default:
    break;
  }
  switch (event->type) {
  case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
    close_current_window(window);
    break;
  case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
    update_scale(window);
    resize_step(window);
    break;
  /* WM_SIZE resizes and presents. These only keep the surface's window
   * bounds and mode current. */
  case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
  case SDL_EVENT_WINDOW_RESIZED:
  case SDL_EVENT_WINDOW_MOVED:
  case SDL_EVENT_WINDOW_DISPLAY_CHANGED:
  case SDL_EVENT_WINDOW_MINIMIZED:
  case SDL_EVENT_WINDOW_MAXIMIZED:
  case SDL_EVENT_WINDOW_RESTORED:
    window->ui_dirty = true;
    send_configure(project);
    windows_changed();
    break;
  case SDL_EVENT_WINDOW_SHOWN:
  case SDL_EVENT_WINDOW_HIDDEN:
    window->shown = event->type == SDL_EVENT_WINDOW_SHOWN;
    if (!window->shown) cancel_input(window);
    send_configure(project);
    break;
  case SDL_EVENT_WINDOW_FOCUS_GAINED:
  case SDL_EVENT_WINDOW_FOCUS_LOST:
    log_input_state(window, event->type == SDL_EVENT_WINDOW_FOCUS_GAINED ? "focus-gained" : "focus-lost", event);
    window->traced_key = window->traced_text = false;
    if (event->type == SDL_EVENT_WINDOW_FOCUS_LOST)
      cancel_input(window);
    else {
      window->activated = ++shell.activation;
      visit_prepared_project(project);
      windows_changed();
      /* A selection from another Window happens before this Window has focus, so it cannot start text input. */
      set_text_input(window, window->sidebar_focused || project->text_active, "focus-gained");
    }
    if (project->connected && !anvil_latency_probe_enabled()) {
      shell_send_int(project, ANVIL_SURFACE_MSG_FOCUS,
                     event->type == SDL_EVENT_WINDOW_FOCUS_GAINED && !window->sidebar_focused);
    }
    /* A Sidebar popup closes when its Window loses focus, also while the Sidebar does not have the keyboard. A
     * Sidebar with the keyboard keeps it, so its cursor stays. */
    if ((window->sidebar_focused || (event->type == SDL_EVENT_WINDOW_FOCUS_LOST && sidebar_popup_shown(window))) &&
        window->sidebar_client && shell.sidebar_process && shell.sidebar_process->connected)
      shell_send_int(window->sidebar_client, ANVIL_SURFACE_MSG_FOCUS,
                     event->type == SDL_EVENT_WINDOW_FOCUS_GAINED ? ANVIL_SURFACE_FOCUS_GAINED
                     : window->sidebar_focused                    ? ANVIL_SURFACE_FOCUS_INACTIVE
                                                                  : ANVIL_SURFACE_FOCUS_LOST);
    /* Unfocused controls use the dim glyph colour. */
    if (window->shown) composite_and_present(window);
    break;
  case SDL_EVENT_WINDOW_MOUSE_LEAVE:
    leave_sidebar(window);
    window->hovered_control = pointer_on_maximize(window) ? 1 : -1;
    window->ui_hover_dirty = true;
    composite_and_present(window);
    if (!window->surface_buttons)
      leave_surface(window);
    break;
  case SDL_EVENT_KEY_DOWN:
  case SDL_EVENT_KEY_UP:
    if (event->type == SDL_EVENT_KEY_DOWN) {
      window->input_keys++;
      if (!window->traced_key) {
        log_input_state(window, "first-key", event);
        window->traced_key = true;
      }
    }
    anvil_latency_probe_note_event(event);
    if (!route_alt_navigation(window, event)) route_keyboard(window, event, NULL);
    break;
  case SDL_EVENT_TEXT_INPUT:
    window->input_texts++;
    if (!window->traced_text) {
      log_input_state(window, "first-text", event);
      window->traced_text = true;
    }
    route_keyboard(window, event, event->text.text);
    break;
  case SDL_EVENT_TEXT_EDITING:
    route_keyboard(window, event, event->edit.text);
    break;
  case SDL_EVENT_MOUSE_MOTION:
    route_motion(window, event);
    break;
  case SDL_EVENT_MOUSE_BUTTON_DOWN:
  case SDL_EVENT_MOUSE_BUTTON_UP:
    route_button(window, event);
    if (event->type == SDL_EVENT_MOUSE_BUTTON_DOWN) {
      log_input_state(window, "click", event);
      window->traced_key = window->traced_text = false;
    }
    break;
  case SDL_EVENT_MOUSE_WHEEL:
    if (sidebar_takes_pointer(window, event->wheel.mouse_x)) {
      SDL_Keymod mods = SDL_GetModState();
      if ((mods & SDL_KMOD_CTRL) && !(mods & (SDL_KMOD_ALT | SDL_KMOD_GUI | SDL_KMOD_MODE)) &&
          event->wheel.y != 0 && project->state == SHELL_READY) {
        /* The Project owns Zoom, even while the Sidebar has keyboard focus. */
        shell_send_int(project, ANVIL_SURFACE_MSG_ZOOM_WHEEL, event->wheel.y > 0 ? 1 : -1);
      } else {
        send_sidebar_input(window, event);
      }
    } else if (surface_contains(window, event->wheel.mouse_x, event->wheel.mouse_y) && !peek_active(window) &&
        control_at(window, event->wheel.mouse_x, event->wheel.mouse_y) < 0 &&
        (project->state == SHELL_READY || project->state == SHELL_CLOSING)) {
      anvil_surface_translate_input(&project->last_config, event);
      forward_event(window, event, NULL);
    }
    break;
  case SDL_EVENT_DROP_BEGIN:
  case SDL_EVENT_DROP_COMPLETE:
    send_sidebar_input(window, event);
    if (project->state == SHELL_READY || project->state == SHELL_CLOSING)
      forward_event(window, event, NULL);
    break;
  case SDL_EVENT_DROP_POSITION:
  case SDL_EVENT_DROP_FILE:
  case SDL_EVENT_DROP_TEXT:
    if (event->type == SDL_EVENT_DROP_POSITION) {
      SDL_Event outside = *event;
      outside.drop.x = outside.drop.y = -1;
      outside.drop.data = NULL;
      if (sidebar_takes_pointer(window, event->drop.x) && control_at(window, event->drop.x, event->drop.y) < 0) {
        if (project->connected) forward_event(window, &outside, NULL);
      } else send_sidebar_input(window, &outside);
    }
    if (sidebar_takes_pointer(window, event->drop.x) && control_at(window, event->drop.x, event->drop.y) < 0) {
      send_sidebar_input(window, event);
      break;
    }
    if (!surface_contains(window, event->drop.x, event->drop.y) ||
        control_at(window, event->drop.x, event->drop.y) >= 0 || project->state == SHELL_STARTING ||
        project->state == SHELL_FAILED || project->state == SHELL_DORMANT) {
      if (event->type == SDL_EVENT_DROP_POSITION && project->connected) {
        event->drop.x = event->drop.y = -1;
        forward_event(window, event, NULL);
      }
      break;
    }
    anvil_surface_translate_input(&project->last_config, event);
    forward_event(window, event, event->drop.data);
    break;
  default:
    break;
  }
  return SDL_APP_CONTINUE;
}

/* ------------------------------------------------------------------------ */
/* Native frame                                                             */

static void push_window_event(ShellWindow *window, SDL_EventType type, float x, float y) {
  SDL_Event event;
  SDL_zero(event);
  event.type = type;
  if (type == SDL_EVENT_MOUSE_MOTION) {
    event.motion.windowID = SDL_GetWindowID(window->window);
    event.motion.x = x;
    event.motion.y = y;
  } else {
    event.window.windowID = SDL_GetWindowID(window->window);
  }
  SDL_PushEvent(&event);
}

static LRESULT CALLBACK shell_service_wndproc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
  if (msg == WM_TIMER && shell.sidebar_process && shell.sidebar_process->startup_timer == wparam) {
    push_shell_event(shell.sidebar_process, SHELL_EVENT_START_TIMEOUT, NULL, 0);
    return 0;
  }
  if (msg == WM_APP + 0x51) { check_picker_failures(); return 0; }
  if (msg == SHELL_FILE_DRAG_MESSAGE) {
    run_file_drag();
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_FILE_DRAG_TIMER) {
    file_drag_step();
    return 0;
  }
  if (msg == SHELL_PICKER_MESSAGE) {
    probe_project_picker(wparam, lparam);
    return 0;
  }
  if (msg == WM_APP + 0x4e) {
    shell.sidebar_scan_requested = true;
    service_sidebar();
    return 0;
  }
  if (msg == WM_TIMER) {
    if (shell.sidebar_healthy_timer && wparam == shell.sidebar_healthy_timer) {
      KillTimer(shell.service_hwnd, shell.sidebar_healthy_timer);
      shell.sidebar_healthy_timer = 0;
      ShellProject *sidebar = shell.sidebar_process;
      if (sidebar && sidebar->connected && sidebar->state == SHELL_READY &&
          sidebar->connection == shell.sidebar_healthy_connection) {
        Uint64 elapsed = SDL_GetTicks() - shell.sidebar_healthy_since;
        if (elapsed < SHELL_SIDEBAR_HEALTHY_MS) {
          SDL_Log("Shell Sidebar recovery-budget timer arrived early: connection age=%llu ms",
                  (unsigned long long)elapsed);
          shell.sidebar_healthy_timer = SetTimer(shell.service_hwnd, 0x8004,
            (UINT)(SHELL_SIDEBAR_HEALTHY_MS - elapsed), NULL);
        } else {
          shell.sidebar_restart_attempts = 0;
          shell.sidebar_restart_limited = false;
          SDL_Log("Shell Sidebar stable connection restored its automatic recovery budget");
        }
      }
      return 0;
    }
    if (shell.sidebar_restart_timer && wparam == shell.sidebar_restart_timer) {
      KillTimer(shell.service_hwnd, shell.sidebar_restart_timer);
      shell.sidebar_restart_timer = 0;
      if (shell.sidebar_waiting_exit) {
        shell.sidebar_waiting_exit = false;
        schedule_sidebar_restart();
      } else {
        shell.sidebar_restart_attempts++;
        shell.sidebar_failure_since = 0;
        start_sidebar();
      }
      return 0;
    }
    if (shell.sidebar_timer && wparam == shell.sidebar_timer) {
      service_sidebar();
      return 0;
    }
    if (shell.retire_timer && wparam == shell.retire_timer) {
      /* A closing Window waits for its retired Projects. The timer runs outside the event loop, so wake it. */
      if (drain_retired_projects()) {
        SDL_Event event = {.type = shell.event_type};
        event.user.code = SHELL_EVENT_RETIRED;
        SDL_PushEvent(&event);
      }
      return 0;
    }
    if (shell.state_timer && wparam == shell.state_timer) {
      save_windows(false);
      return 0;
    }
    if (shell.restore_timer && wparam == shell.restore_timer) {
      advance_restore();
      return 0;
    }
    if (shell.resolve_timer && wparam == shell.resolve_timer) {
      finish_resolutions();
      return 0;
    }
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

static LRESULT CALLBACK shell_wndproc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
  ShellWindow *window = (ShellWindow *)GetPropW(hwnd, L"AnvilShellWindow");
  if (!window)
    return DefWindowProcW(hwnd, msg, wparam, lparam);
  ShellProject *project = window->selected;
  if (msg == WM_TIMER && wparam == SHELL_NOTICE_TIMER) {
    Uint64 now = SDL_GetTicks();
    if (now >= window->notice_until)
      clear_window_notice(window);
    else
      SetTimer(hwnd, SHELL_NOTICE_TIMER, (UINT)(window->notice_until - now), NULL);
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_LIVENESS_TIMER) {
    KillTimer(hwnd, SHELL_LIVENESS_TIMER);
    check_liveness(window);
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_REVEAL_TIMER) {
    reveal_window(window, "timed out");
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_GPU_REBUILD_TIMER) {
    rebuild_gpu(window);
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_SELECTION_HOLD_TIMER) {
    KillTimer(hwnd, SHELL_SELECTION_HOLD_TIMER);
    end_selection_hold(window);
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_PEEK_WAIT_TIMER) {
    stall_peek(window);
    return 0;
  }
  if (msg == WM_TIMER && wparam == SHELL_PEEK_COMMIT_TIMER) {
    end_peek(window, "the activation did not select");
    return 0;
  }
  if (msg == WM_TIMER) {
    ShellProject *timed = NULL;
    if (shell.sidebar_process && shell.sidebar_process->window_id == window->id &&
        shell.sidebar_process->startup_timer == wparam)
      timed = shell.sidebar_process;
    for (ShellProject *item = shell.projects; item; item = item->next)
      if (item->window_id == window->id && item->startup_timer && wparam == item->startup_timer) {
        timed = item;
        break;
      }
    if (!timed)
      return CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
    project = timed;
    bool waiting = false;
    for (size_t i = 0; i < SDL_arraysize(project->dialogs); i++)
      waiting |= project->dialogs[i] != 0;
    if (!waiting) {
      SDL_Event event = {0};
      event.type = shell.event_type;
      event.user.code = SHELL_EVENT_START_TIMEOUT;
      event.user.windowID = project->connection;
      if (!SDL_PushEvent(&event))
        report_transport_failure(project, FAILURE_EVENT, "startup-notification", 0, 0);
    }
    return 0;
  }
  if (msg == SHELL_CAPTURE_MESSAGE && SDL_getenv("ANVIL_SURFACE_FAULT_PROBE")) {
    window->capture = (unsigned)wparam;
    composite_and_present(window);
    return 0;
  }
  if (msg == SHELL_FAULT_MESSAGE && SDL_getenv("ANVIL_SURFACE_FAULT_PROBE")) {
    SDL_Log("Shell fault probe armed: %u", (unsigned)wparam);
    if (wparam == FAULT_PIPE)
      fail_connection(project, "owned probe broke the pipe");
    else {
      SDL_SetAtomicInt(&probe_fault, (int)wparam);
      if (wparam == FAULT_OPEN) {
        SAFE_RELEASE(window->project_presentation.shared_mutex);
        SAFE_RELEASE(window->project_presentation.shared);
        close_memory_frame(&window->project_presentation);
      }
      if (wparam == FAULT_PRESENT)
        composite_and_present(window);
    }
    return 0;
  }
  if (msg == SHELL_CONTROL_MESSAGE) {
    /* Drive the native controls only in the isolated owned-window probe. */
    const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
    if (probe && !strcmp(probe, "1") && wparam <= 5)
      perform_control(window, (int)wparam);
    return 0;
  }
  if (msg == SHELL_MODEL_MESSAGE) {
    const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
    if (probe && !strcmp(probe, "1")) {
      /* Read the visible Window status in an isolated lifecycle check. */
      if (wparam == 3) return window->notice[0] != 0;
      probe_sidebar_model(window, wparam, lparam);
    }
    return 0;
  }
  if (anvil_routing_probe_message(window->window, msg, wparam, lparam)) return 0;
  switch (msg) {
    case WM_KEYDOWN:
    case WM_SYSKEYDOWN:
      window->native_keys++;
      break;
    case WM_CHAR:
    case WM_SYSCHAR:
      window->native_chars++;
      break;
    case WM_NCDESTROY:
      RemovePropW(hwnd, L"AnvilShellWindow");
      break;
    case WM_SYSCOMMAND:
      if ((wparam & 0xfff0) == SHELL_MENU_NEW_WINDOW) {
        if (!window->closing) open_new_window(window);
        return 0;
      }
      if ((wparam & 0xfff0) == SHELL_MENU_OPEN_PROJECT) {
        show_project_picker(window);
        return 0;
      }
      break;
    case WM_KILLFOCUS:
      cancel_input(window);
      shell_send_int(project, ANVIL_SURFACE_MSG_FOCUS, 0);
      break;
    case WM_CANCELMODE:
      cancel_input(window);
      break;
    case WM_MOUSEMOVE:
      if (window->pressed_control >= 0) {
        SDL_Event event = {0};
        event.type = SDL_EVENT_MOUSE_MOTION;
        event.motion.x = (float)GET_X_LPARAM(lparam);
        event.motion.y = (float)GET_Y_LPARAM(lparam);
        route_motion(window, &event);
        return 0;
      }
      break;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
    case WM_LBUTTONUP: {
      float x = (float)GET_X_LPARAM(lparam);
      float y = (float)GET_Y_LPARAM(lparam);
      bool down = msg != WM_LBUTTONUP;
      if (!window->surface_buttons &&
          (window->pressed_control >= 0 || (down && control_at(window, x, y) >= 0))) {
        /* Handle native controls before SDL releases automatic capture.
         * Do not also queue this click through SDL. */
        SDL_Event event = {0};
        event.type = msg == WM_LBUTTONUP ? SDL_EVENT_MOUSE_BUTTON_UP : SDL_EVENT_MOUSE_BUTTON_DOWN;
        event.button.button = SDL_BUTTON_LEFT;
        event.button.x = x;
        event.button.y = y;
        route_button(window, &event);
        return 0;
      }
      break;
    }
    case WM_CAPTURECHANGED:
      if ((HWND)lparam != hwnd && (window->pressed_control >= 0 || window->surface_buttons || window->sidebar_buttons)) {
        SDL_Log("Shell native control cancelled: capture changed");
        cancel_input(window);
        window->ui_hover_dirty = true;
        if (window->shown) composite_and_present(window);
      }
      break;
    case WM_NCCALCSIZE:
      return win32_frame_hwnd_nccalcsize(hwnd, wparam, lparam);

    case WM_NCHITTEST: {
      bool interactive = (project->state == SHELL_READY || project->state == SHELL_CLOSING) &&
                         !window->project_presentation.held;
      Win32FrameHitTest hit = {
          .title_height = interactive ? SDL_max(window->controls.bottom, project->hit.title_height)
                                      : window->controls.bottom,
          .controls_width = window->controls.right - window->controls.left,
          .resize_border = project->last_config.resize_border > 0
                               ? project->last_config.resize_border
                               : (int)(8 * window->scale),
          .client_x = project->hit.client_x,
          .client_width = interactive ? project->hit.client_width : 0,
          .client2_x = project->hit.client2_x,
          .client2_width = interactive ? project->hit.client2_width : 0,
          .content_x = project->last_config.origin_x,
      };
      LRESULT result = win32_frame_hwnd_hit_test(hwnd, &hit, lparam);
      POINT point = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ScreenToClient(hwnd, &point);
      RECT sidebar_button = sidebar_restart_rect(window), client;
      if (sidebar_restart_offered() && PtInRect(&sidebar_button, point))
        return HTCLIENT;
      /* A press on the caption or a Window control closes a Sidebar popup, as anywhere else in the Window. */
      if (sidebar_popup_shown(window) && GetClientRect(hwnd, &client) && PtInRect(&client, point))
        return HTCLIENT;
      /* Windows 11 shows Snap Layouts over the button that the hit test reports as Maximize. Its presses still
       * reach the shell's own button through WM_NCLBUTTONDOWN. */
      RECT maximize = control_rect(window, 1);
      if (result == HTCLIENT && PtInRect(&maximize, point))
        return HTMAXBUTTON;
      return result;
    }

    case WM_GETMINMAXINFO: {
      CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
      MINMAXINFO *info = (MINMAXINFO *)lparam;
      win32_frame_hwnd_apply_work_area(hwnd, info);
      /* The frame has no borders, so the minimum Window size is the minimum client size: the Project area and the
       * open Sidebar. SDL's minimum size would add borders and grow the Window each time it is set. */
      info->ptMinTrackSize.x = SDL_max(info->ptMinTrackSize.x,
                                       (LONG)(SHELL_PROJECT_MIN_POINTS * window->scale) +
                                           (window->sidebar_hidden ? 0 : window->sidebar_full_w));
      info->ptMinTrackSize.y = SDL_max(info->ptMinTrackSize.y, (LONG)(180 * window->scale));
      return 0;
    }

    case WM_NCACTIVATE:
      /* SDL tracks keyboard focus from this message; the frame is drawn by
       * the surface, so suppress the default non-client repaint. */
      CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
      return TRUE;

    case WM_ERASEBKGND:
      return 1;

    case WM_ENTERSIZEMOVE:
    case WM_EXITSIZEMOVE: {
      LRESULT result = CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
      window->live_resize = msg == WM_ENTERSIZEMOVE;
      send_configure(project);
      return result;
    }

    case WM_SIZE: {
      LRESULT result = CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
      if (wparam != SIZE_MINIMIZED && window->swapchain) resize_step(window);
      else if (window->render_failed) InvalidateRect(hwnd, NULL, FALSE);
      return result;
    }

    case WM_WINDOWPOSCHANGED:
      if (!IsIconic(hwnd)) GetWindowRect(hwnd, &window->screen_bounds);
      break;

    case WM_PAINT: {
      if (window->render_failed) {
        PAINTSTRUCT paint;
        HDC dc = BeginPaint(hwnd, &paint);
        paint_failed_window(window, dc);
        EndPaint(hwnd, &paint);
        return 0;
      }
      LRESULT result = CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
      if (window->shown) composite_and_present(window);
      return result;
    }

    case WM_NCMOUSEMOVE: {
      /* Title Bar caption areas are non-client, but the surface draws hover
       * state there. */
      POINT pt = { GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam) };
      ScreenToClient(hwnd, &pt);
      push_window_event(window, SDL_EVENT_MOUSE_MOTION, (float)pt.x, (float)pt.y);
      TRACKMOUSEEVENT tme = { sizeof(tme), TME_LEAVE | TME_NONCLIENT, hwnd, HOVER_DEFAULT };
      TrackMouseEvent(&tme);
      break;
    }

    case WM_NCMOUSELEAVE:
      push_window_event(window, SDL_EVENT_WINDOW_MOUSE_LEAVE, 0, 0);
      break;

    case WM_NCLBUTTONDOWN:
    case WM_NCLBUTTONDBLCLK: {
      POINT pt = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ScreenToClient(hwnd, &pt);
      if (wparam == HTMAXBUTTON) {
        /* Windows' own button tracking would draw its hidden caption button. The shell presses its button, and
         * its capture brings the release as WM_LBUTTONUP. */
        SDL_Event event = {0};
        event.type = SDL_EVENT_MOUSE_BUTTON_DOWN;
        event.button.button = SDL_BUTTON_LEFT;
        event.button.x = (float)pt.x;
        event.button.y = (float)pt.y;
        route_button(window, &event);
        return 0;
      }
      /* The Project never sees this press. Record the regions that the hit test used, so a click on a Title Bar
       * control that does nothing can be traced. */
      if (project && msg == WM_NCLBUTTONDOWN)
        SDL_Log("Shell non-client press: Window=%u hit=%d x=%ld y=%ld state=%d title=%d tabs=%d+%d "
                "controls=%d+%d hit_config=%llu config=%llu",
                window->id, (int)wparam, pt.x, pt.y, (int)project->state, project->hit.title_height,
                project->hit.client_x, project->hit.client_width, project->hit.client2_x,
                project->hit.client2_width, (unsigned long long)project->hit.configuration,
                (unsigned long long)project->last_config.configuration);
      break;
    }

    case WM_NCRBUTTONUP:
      if (wparam == HTCAPTION) {
        win32_frame_hwnd_show_system_menu(hwnd, lparam);
        return 0;
      }
      break;

    case WM_DPICHANGED:
    case WM_SETTINGCHANGE:
    case WM_THEMECHANGED:
      win32_frame_hwnd_update_dwm(hwnd, true, &(COLORREF){window->background & 0xffffff});
      break;
  }
  return CallWindowProcW(window->sdl_wndproc, hwnd, msg, wparam, lparam);
}

static bool install_native_frame(ShellWindow *window) {
  window->hwnd = (HWND)SDL_GetPointerProperty(SDL_GetWindowProperties(window->window),
                                            SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
  if (!window->hwnd) return false;
  SDL_Log("Shell window hwnd=%p", (void *)window->hwnd);
  SDL_Log("Shell Window record: id=%u SDL=%u hwnd=%p", window->id,
          SDL_GetWindowID(window->window), (void *)window->hwnd);
  window->sdl_wndproc = (WNDPROC)GetWindowLongPtrW(window->hwnd, GWLP_WNDPROC);
  if (!SetPropW(window->hwnd, L"AnvilShellWindow", window))
    return false;
  SetWindowLongPtrW(window->hwnd, GWLP_WNDPROC, (LONG_PTR)shell_wndproc);
  HMENU menu = GetSystemMenu(window->hwnd, FALSE);
  if (!menu || !AppendMenuW(menu, MF_SEPARATOR, 0, NULL) ||
      !AppendMenuW(menu, MF_STRING, SHELL_MENU_NEW_WINDOW, L"New Window") ||
      !AppendMenuW(menu, MF_STRING, SHELL_MENU_OPEN_PROJECT, L"Open Project..."))
    return false;
  win32_frame_hwnd_apply_style(window->hwnd, false);
  return true;
}

/* ------------------------------------------------------------------------ */
/* Lifecycle                                                                */

static void set_window_icon(ShellWindow *window) {
  #include "../resources/icons/icon.inl"
  (void)icon_rgba_len;
  SDL_PixelFormat format = SDL_GetPixelFormatForMasks(32, 0x000000ff, 0x0000ff00, 0x00ff0000, 0xff000000);
  SDL_Surface *surface = SDL_CreateSurfaceFrom(64, 64, format, icon_rgba, 64 * 4);
  SDL_SetWindowIcon(window->window, surface);
  SDL_DestroySurface(surface);
}

static bool create_pipe(ShellProject *project, char *name, size_t name_size) {
  snprintf(name, name_size, "\\\\.\\pipe\\anvil-surface-%lu-%08x%08x",
           (unsigned long)GetCurrentProcessId(), (unsigned)SDL_rand_bits(), (unsigned)SDL_rand_bits());
  HANDLE handle = CreateNamedPipeA(
    name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
    PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
    1, SHELL_PIPE_BUFFER, SHELL_PIPE_BUFFER, 0, NULL);
  if (handle == INVALID_HANDLE_VALUE) {
    SDL_Log("Shell pipe creation failed: Project=%u connection=%u error=%lu pipe=%s",
            project->id, project->connection, (unsigned long)GetLastError(), name);
    return false;
  }
  if (!anvil_ipc_pipe_init(&project->pipe, handle, ANVIL_SURFACE_PROTOCOL_VERSION,
                           ANVIL_SURFACE_MAX_PAYLOAD)) {
    return false;
  }
  SDL_Log("Shell pipe created: Project=%u connection=%u handle=%p protocol=%u pipe=%s",
          project->id, project->connection, (void *)handle, ANVIL_SURFACE_PROTOCOL_VERSION, name);
  return true;
}

/* The resolve worker calls this, because opening a directory can wait for a remote server.
 * Shell startup also calls it once for the Scratch folder in its own user folder. */
static wchar_t *canonical_project_identity(const char *path) {
  wchar_t *wide =
      (wchar_t *)SDL_iconv_string("UTF-16LE", "UTF-8", path, strlen(path) + 1);
  if (!wide) {
    SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return NULL;
  }
  /* A Machine Project's key is its identity. Its folder is on the Machine. */
  if (anvil_is_machine_project(path)) {
    wchar_t *identity = _wcsdup(wide);
    SDL_free(wide);
    if (!identity) SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return identity;
  }
  HANDLE directory =
      CreateFileW(wide, FILE_READ_ATTRIBUTES,
                  FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                  OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  SDL_free(wide);
  if (directory == INVALID_HANDLE_VALUE)
    return NULL;
  BY_HANDLE_FILE_INFORMATION info;
  if (!GetFileInformationByHandle(directory, &info) ||
      !(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
    CloseHandle(directory);
    SetLastError(ERROR_DIRECTORY);
    return NULL;
  }
  DWORD size = GetFinalPathNameByHandleW(
      directory, NULL, 0, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
  wchar_t *final =
      size && size < 32768 ? malloc((size + 1) * sizeof(*final)) : NULL;
  DWORD written =
      final ? GetFinalPathNameByHandleW(directory, final, size + 1,
                                        FILE_NAME_NORMALIZED | VOLUME_NAME_DOS)
            : 0;
  DWORD error = final ? GetLastError() : ERROR_NOT_ENOUGH_MEMORY;
  CloseHandle(directory);
  if (!written || written > size) {
    free(final);
    SetLastError(error);
    return NULL;
  }
  if (!wcsncmp(final, L"\\\\?\\UNC\\", 8)) {
    memmove(final + 2, final + 8, (wcslen(final + 8) + 1) * sizeof(*final));
    final[0] = final[1] = L'\\';
  } else if (!wcsncmp(final, L"\\\\?\\", 4)) {
    memmove(final, final + 4, (wcslen(final + 4) + 1) * sizeof(*final));
  }
  size_t length = wcslen(final), root = 0;
  if (length >= 3 && final[1] == L':' && final[2] == L'\\')
    root = 3;
  else if (length >= 2 && final[0] == L'\\' && final[1] == L'\\') {
    wchar_t *server = wcschr(final + 2, L'\\');
    wchar_t *share = server ? wcschr(server + 1, L'\\') : NULL;
    root = share ? (size_t)(share - final) + 1 : length;
  }
  while (length > root &&
         (final[length - 1] == L'\\' || final[length - 1] == L'/'))
    final[--length] = 0;
  return final;
}

typedef struct {
  char *path;
  wchar_t *identity;
  /* A folder argument names the Project. Without one, the last file's folder does. */
  bool folder;
  /* Each file argument's absolute path and canonical folder. A launch routes the files by their folders. */
  int file_count;
  char **files;
  wchar_t **folders;
} ProjectIdentity;

static char *utf8_path(const wchar_t *path) {
  int bytes = WideCharToMultiByte(CP_UTF8, 0, path, -1, NULL, 0, NULL, NULL);
  char *text = bytes > 0 ? malloc(bytes) : NULL;
  if (text) WideCharToMultiByte(CP_UTF8, 0, path, -1, text, bytes, NULL, NULL);
  return text;
}

static bool add_file(ProjectIdentity *project, char *file, wchar_t *folder) {
  char **files = realloc(project->files, (project->file_count + 1) * sizeof(*files));
  if (files) project->files = files;
  wchar_t **folders = files ? realloc(project->folders, (project->file_count + 1) * sizeof(*folders)) : NULL;
  if (folders) project->folders = folders;
  if (!folders) {
    free(file);
    free(folder);
    return false;
  }
  project->files[project->file_count] = file;
  project->folders[project->file_count++] = folder;
  return true;
}

static bool choose_project(ProjectIdentity *project, int argc, char **argv) {
  bool option_value = false;
  for (int i = 2; i < argc; i++) {
    if (option_value) {
      option_value = false;
      continue;
    }
    if (argv[i][0] == '-') {
      option_value = anvil_cli_option_value(argv[i]);
      continue;
    }
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, argv[i], -1,
                                    NULL, 0);
    wchar_t *path = count > 0 ? malloc(count * sizeof(wchar_t)) : NULL;
    wchar_t full[32768];
    if (!path || !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, argv[i],
                                      -1, path, count)) {
      free(path);
      return false;
    }
    DWORD n = GetFullPathNameW(path, SDL_arraysize(full), full, NULL);
    free(path);
    if (!n || n >= SDL_arraysize(full))
      return false;
    DWORD attrs = GetFileAttributesW(full);
    bool folder = attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY);
    if (!folder) {
      char *file = utf8_path(full);
      wchar_t *slash = wcsrchr(full, L'\\');
      if (!file || !slash) {
        free(file);
        return false;
      }
      if (slash == full + 2)
        slash[1] = 0;
      else
        *slash = 0;
      DWORD parent_attrs = GetFileAttributesW(full);
      if (parent_attrs == INVALID_FILE_ATTRIBUTES ||
          !(parent_attrs & FILE_ATTRIBUTE_DIRECTORY)) {
        free(file);
        continue;
      }
      char *parent = utf8_path(full);
      wchar_t *identity = parent ? canonical_project_identity(parent) : NULL;
      free(parent);
      if (!identity) {
        free(file);
        continue;
      }
      if (!add_file(project, file, identity)) return false;
      if (project->folder) continue;
    }
    free(project->path);
    project->path = utf8_path(full);
    if (!project->path)
      return false;
    project->folder |= folder;
  }
  if (!project->path)
    return false;
  project->identity = canonical_project_identity(project->path);
  if (!project->identity)
    return false;
  char *normalized =
      SDL_iconv_string("UTF-8", "UTF-16LE", (const char *)project->identity,
                       (wcslen(project->identity) + 1) * sizeof(wchar_t));
  if (!normalized)
    return false;
  char *path = _strdup(normalized);
  SDL_free(normalized);
  if (!path)
    return false;
  free(project->path);
  project->path = path;
  return true;
}

struct ProjectResolve {
  ProjectResolve *next;
  Uint32 window_id;
  SDL_Thread *thread;
  SDL_AtomicInt done;
  unsigned revision;
  uint64_t close_generation;
  bool initial, success, unload, new_window;
  /* A launch has no requesting Window. It comes from another process, or from the shell's own arguments
   * after a restore. */
  bool launch;
  /* An external launch has no requesting Window. It replies once its Project is selected or started. */
  AnvilShellLaunchRequest *external;
  /* A launch chose this selection, so the Project takes focus from the Sidebar. */
  bool launched;
  /* A restored Window's initial resolution names its Project, because the Window's selection can change first. */
  Uint32 project_id;
  bool restored;
  /* A background load starts the Project in this Window. The Window keeps its selection. */
  bool background;
  char *pane;
  int argc;
  char **argv;
  char *path;
  wchar_t *identity;
  bool folder;
  int file_count;
  char **files;
  wchar_t **folders;
  Uint64 queued;
  DWORD error;
};

static void free_resolution(ProjectResolve *job) {
  if (job->external) anvil_shell_launch_finish(job->external, ANVIL_SHELL_LAUNCH_BUSY);
  for (int i = 0; i < job->argc; i++)
    free(job->argv[i]);
  free(job->argv);
  for (int i = 0; i < job->file_count; i++) {
    free(job->files[i]);
    free(job->folders[i]);
  }
  free(job->files);
  free(job->folders);
  free(job->path);
  free(job->identity);
  free(job->pane);
  free(job);
}

static int SDLCALL resolve_project_thread(void *data) {
  ProjectResolve *job = data;
  const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  const char *delay = SDL_getenv("ANVIL_SURFACE_FAULT_IDENTITY_DELAY");
  if (!job->initial && probe && !strcmp(probe, "1") && delay &&
      !strcmp(delay, "1")) {
    SDL_Log("Shell paused the owned Project identity worker");
    SDL_Delay(7000);
  }
  ProjectIdentity result = {.path = job->path};
  job->success = choose_project(&result, job->argc, job->argv);
  job->path = result.path;
  job->identity = result.identity;
  job->folder = result.folder;
  job->file_count = result.file_count;
  job->files = result.files;
  job->folders = result.folders;
  job->error = job->success ? 0 : GetLastError();
  SDL_SetAtomicInt(&job->done, 1);
  /* The temporary native timer also drains completion if this notification
   * fails. */
  SDL_Event event = {.type = shell.event_type};
  event.user.code = SHELL_EVENT_FRAME;
  SDL_PushEvent(&event);
  return 0;
}

static bool queue_resolution(ShellWindow *window, const char *path, int argc, char **argv,
                             bool initial, bool unload, bool new_window, AnvilShellLaunchRequest *external) {
  unsigned pending = 0;
  for (ProjectResolve *item = shell.resolvers; item; item = item->next)
    pending++;
  /* A restore resolves every saved Window and adopted Project at once. */
  if (pending >= (initial ? ANVIL_SHELL_STATE_MAX_WINDOWS + ANVIL_ADOPTION_MAX_RECORDS + 8 : 8)) {
    SDL_Log("Shell rejected Project selection: identity queue full");
    return false;
  }
  ProjectResolve *job =
      take_fault(FAULT_SELECT_ALLOC) ? NULL : calloc(1, sizeof(*job));
  if (!job) {
    SDL_Log("Shell rejected Project selection: identity allocation failed");
    return false;
  }
  job->initial = initial;
  job->queued = SDL_GetTicks();
  job->window_id = window ? window->id : 0;
  job->close_generation = window ? window->close_generation : 0;
  job->unload = unload;
  job->new_window = new_window;
  job->argc = argc;
  job->argv = argc ? calloc(argc, sizeof(*job->argv)) : NULL;
  char *cwd = path ? NULL : SDL_GetCurrentDirectory();
  job->path = _strdup(path ? path : cwd ? cwd : "");
  SDL_free(cwd);
  if (!job->path || (argc && !job->argv)) {
    job->argc = 0;
    free_resolution(job);
    SDL_Log("Shell rejected Project selection: identity allocation failed");
    return false;
  }
  for (int i = 0; i < argc; i++) {
    job->argv[i] = _strdup(argv[i]);
    if (!job->argv[i]) {
      free_resolution(job);
      SDL_Log("Shell rejected Project selection: argument allocation failed");
      return false;
    }
  }
  if (!shell.resolve_timer)
    shell.resolve_timer = SetTimer(shell.service_hwnd, 0x8000, 100, NULL);
  if (!shell.resolve_timer) {
    free_resolution(job);
    SDL_Log("Shell rejected Project selection: identity timer failed");
    return false;
  }
  /* Only a selection replaces the Window's earlier pending selection. Unload and New Window requests do not. */
  job->revision = window ? window->resolve_revision + (unload || new_window ? 0 : 1) : 0;
  job->thread =
      SDL_CreateThread(resolve_project_thread, "anvil-project-identity", job);
  if (!job->thread) {
    free_resolution(job);
    SDL_Log("Shell rejected Project selection: identity worker failed");
    return false;
  }
  if (window) window->resolve_revision = job->revision;
  job->external = external;
  job->launch = !window && !initial;
  job->next = shell.resolvers;
  shell.resolvers = job;
  return true;
}

static bool stop_transport(ShellProject *project, Uint64 deadline) {
  SetEvent(project->exit_wait_stop);
  if (project->pipe.handle)
    anvil_ipc_pipe_cancel(&project->pipe);
  if (project->lock) {
    SDL_LockMutex(project->lock);
    project->writer_stop = true;
    SDL_BroadcastCondition(project->queue_cond);
    SDL_UnlockMutex(project->lock);
  }
  while ((project->launcher && !SDL_GetAtomicInt(&project->launch->done)) ||
         (project->reader && !SDL_GetAtomicInt(&project->reader_done)) ||
         (project->writer && !SDL_GetAtomicInt(&project->writer_done))) {
    if (SDL_GetTicks() >= deadline)
      return false;
    SDL_Delay(1);
  }
  if (project->writer)
    SDL_WaitThread(project->writer, NULL);
  if (project->reader)
    SDL_WaitThread(project->reader, NULL);
  if (project->launcher)
    SDL_WaitThread(project->launcher, NULL);
  project->launcher = NULL;
  if (project->launch) {
    if (!project->launch->taken && project->launch->process.hProcess) {
      if (project->launch->process.hThread) CloseHandle(project->launch->process.hThread);
      CloseHandle(project->launch->process.hProcess);
    }
    free(project->launch->command_line);
    release_project(project->launch->project);
    free(project->launch);
    project->launch = NULL;
  }
  project->reader = project->writer = NULL;
  return true;
}

static bool startup_fault(ShellProject *project, const char *phase) {
  const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  const char *fault = SDL_getenv("ANVIL_SURFACE_FAULT_STARTUP");
  if (!probe || strcmp(probe, "1") || !fault) return false;
  bool replacement = !strncmp(fault, "replacement-", 12);
  if (replacement) fault += 12;
  return project->id == 1 && project->launch_attempt == (replacement ? 2u : 1u) &&
         !strcmp(fault, phase);
}

static bool start_project(ShellProject *project, int argc, char **argv) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return false;
  reset_unload(project);
  project->exit_announced = false;
  /* Replacement starts only after the old process exited. Join cancelled transport users first. */
  if (project->process.hProcess || project->launcher || project->launch || project->reader ||
      project->writer || project->pipe.handle) {
    if (project == window->selected) {
      cancel_input(window);
      set_text_input(window, false, "project-restart");
    }
    project->text_active = false;
    project->connected = false;
    if (!stop_transport(project, SDL_GetTicks() + 1000)) {
      SDL_Log("Shell transport cleanup exceeded its deadline");
      return false;
    }
    anvil_ipc_pipe_close(&project->pipe);
    if (project == window->selected) {
      SAFE_RELEASE(window->project_presentation.shared_mutex);
      SAFE_RELEASE(window->project_presentation.shared);
      window->project_presentation.shared_name[0] = 0;
      close_memory_frame(&window->project_presentation);
    }
    /* An adopted Project has no primary thread handle. */
    if (project->process.hThread) CloseHandle(project->process.hThread);
    CloseHandle(project->process.hProcess);
    project->process = (PROCESS_INFORMATION){0};
    while (project->queue_head) {
      ShellMessage *next = project->queue_head->next;
      free(project->queue_head);
      project->queue_head = next;
    }
    project->queue_tail = NULL;
    project->queue_bytes = 0;
    project->writer_stop = false;
    project->frame_pending = false;
    if (project == window->selected)
      window->project_presentation.have_surface = window->project_presentation.held = false;
    project->close_requested_ns = 0;
    stop_close_timer(project);
    project->close_serial++;
    project->close_prompt = false;
    discard_deferred_dialogs(project);
    memset(project->dialogs, 0, sizeof(project->dialogs));
    project->last_config = (AnvilSurfaceConfigure){0};
    if (project == window->selected) {
      window->surface_buttons = 0;
      window->pointer_in_surface = false;
      SDL_ClearComposition(window->window);
      SDL_CaptureMouse(false);
    }
  }
  project->intentional_exit = false;
  ResetEvent(project->exit_wait_stop);
  SDL_SetAtomicInt(&project->transport_failure, 0);
  SDL_SetAtomicInt(&project->reader_done, 0);
  SDL_SetAtomicInt(&project->writer_done, 0);
  project->connection = ++shell.next_connection;
  project->launch_attempt++;
  SDL_Log("Shell Project start: Project=%u connection=%u Window=%u Sidebar=%d attempt=%u adopt_pid=%lu path=%s",
          project->id, project->connection, project->window_id, project->sidebar, project->launch_attempt,
          (unsigned long)project->adopt_pid, project->project_path ? project->project_path : "Sidebar");
  project->runtime_ready = false;
  project->preparation_eligible = project->preparation_allowed = 0;
  anvil_prepared_projects_remove(&shell.prepared_projects, project->id);
  set_state(project, SHELL_STARTING);
  window->ui_dirty = true;
  project->failed_close = false;
  if (project == window->selected)
    window->hovered_control = window->pressed_control = -1;
  char pipe_name[128];
  if (!create_pipe(project, pipe_name, sizeof(pipe_name)) ||
      !launch_child(project, argc, argv, pipe_name))
    return false;
  project->startup_timer =
      SetTimer(project->sidebar ? shell.service_hwnd : window->hwnd, 0x10000u + project->connection, SHELL_CONNECT_TIMEOUT_MS, NULL);
  if (!project->startup_timer) {
    fail_connection(project, "Project launch timer setup failed");
    return false;
  }
  return true;
}

static void finish_launch(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (!project->launch || project->launch->taken || !SDL_GetAtomicInt(&project->launch->done))
    return;
  project->launch->taken = true;
  project->process = project->launch->process;
  if (project->launch->error || !project->process.hProcess) {
    fail_connection(project, "Project process creation failed");
    if (project->close_requested_ns)
      project->failed_close = true;
    return;
  }
  if (project->state == SHELL_FAILED)
    return;
  project->reader = startup_fault(project, "reader")
                        ? NULL
                        : start_transport_thread(reader_thread, "anvil-shell-reader", project);
  project->writer = startup_fault(project, "writer")
                        ? NULL
                        : start_transport_thread(writer_thread, "anvil-shell-writer", project);
  if (startup_fault(project, "timer")) {
    KillTimer(window->hwnd, project->startup_timer);
    project->startup_timer = 0;
  }
  if (!project->reader || !project->writer ||
      (!project->startup_timer && !project->close_requested_ns)) {
    SDL_Log("Shell transport setup incomplete: Project=%u connection=%u pid=%lu reader=%d writer=%d timer=%d",
            project->id, project->connection, (unsigned long)project->process.dwProcessId,
            project->reader != NULL, project->writer != NULL, project->startup_timer != 0);
    fail_connection(project, "Project transport setup failed");
    if (stop_transport(project, SDL_GetTicks() + 1000))
      anvil_ipc_pipe_close(&project->pipe);
    else
      SDL_Log("Shell partial startup cleanup exceeded its deadline");
    return;
  }
}

static void select_project(ShellProject *project, bool keep_sidebar_focus) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->exit_announced) {
    window_notice(window, "Project is still closing");
    return;
  }
  clear_window_notice(window);
  if (project->unresponsive) show_unresponsive_notice(window);
  if (project == window->selected) {
    visit_prepared_project(project);
    if (!keep_sidebar_focus) focus_sidebar(window, false);
    else if (!takes_keyboard(project)) focus_sidebar(window, true);
    return;
  }
  ShellProject *previous = window->selected;
  if (!window->peek_committing) end_peek(window, "selection");
  windows_changed();
  note_project_activity(project);
  cancel_input(window);
  if (previous->connected)
    shell_send_int(previous, ANVIL_SURFACE_MSG_FOCUS, 0);
  SDL_ClearComposition(window->window);
  set_text_input(window, false, "project-selection");
  set_surface_busy(window, &window->project_presentation, false);
  SAFE_RELEASE(window->project_presentation.shared_mutex);
  SAFE_RELEASE(window->project_presentation.shared);
  window->project_presentation.shared_name[0] = 0;
  close_memory_frame(&window->project_presentation);
  /* Keep the previous Project's last frame on screen until the selected Project presents, so the switch shows no
   * empty frames. A Project that does not present soon gets its normal starting area. An empty Window and a failed
   * Project present nothing, so their areas show at once. */
  ShellPresentation *content = &window->project_presentation;
  content->held = content->have_surface && (project->state == SHELL_READY || project->state == SHELL_STARTING);
  if (content->held) {
    content->held_since = SDL_GetTicksNS();
    content->held_config = previous->last_config;
    SetTimer(window->hwnd, SHELL_SELECTION_HOLD_TIMER, SHELL_SELECTION_HOLD_MS, NULL);
  } else {
    content->have_surface = false;
  }
  window->selected = project;
  visit_prepared_project(project);
  /* The new selection decides who keeps the keyboard. */
  if (!keep_sidebar_focus || !takes_keyboard(project)) focus_sidebar(window, !takes_keyboard(project));
  window->resize_wait_disabled = false;
  window->ui_dirty = true;
  window->hovered_control = window->pressed_control = -1;
  SDL_SetWindowTitle(window->window, project->title ? project->title :
                     project->id ? "Anvil - Starting Project" : "Anvil - No Project selected");
  send_configure(previous);
  send_configure(project);
  if (project->connected)
    shell_send_int(project, ANVIL_SURFACE_MSG_FOCUS,
        !window->sidebar_focused && !IsIconic(window->hwnd) &&
        (anvil_latency_probe_enabled() || (SDL_GetWindowFlags(window->window) & SDL_WINDOW_INPUT_FOCUS) != 0));
  if ((window->sidebar_focused || project->text_active) && !IsIconic(window->hwnd) &&
      (SDL_GetWindowFlags(window->window) & SDL_WINDOW_INPUT_FOCUS))
    set_text_input(window, true, "project-selection");
  apply_cursor(window->pointer_in_sidebar || window->sidebar_buttons ?
               window->sidebar_client->child_cursor : project->child_cursor);
  present_deferred_dialogs(project);
  SDL_Log("Shell selected loaded Project: id=%u pid=%lu path=%s", project->id,
          (unsigned long)project->process.dwProcessId, project->project_path);
  composite_and_present(window);
}

static bool project_has_dialog(const ShellProject *project) {
  for (size_t i = 0; i < SDL_arraysize(project->dialogs); i++)
    if (project->dialogs[i] || project->deferred_dialogs[i]) return true;
  return false;
}
/* A zero target creates a Window only after the Project can move. A Window that the Move leaves without a Project
 * closes, unless `keep_source` keeps it open with its Sidebar shown. */
static bool move_project(ShellWindow *requester, uint32_t project_id, uint32_t target_id, bool keep_source) {
  ShellProject *project = NULL;
  for (ShellProject *item = shell.projects; item; item = item->next)
    if (item->id == project_id) { project = item; break; }
  ShellWindow *source = project ? window_for_id(project->window_id) : NULL;
  ShellWindow *target = window_for_id(target_id);
  if (!source || (target_id && !target) || source->removing || (target && target->removing)) {
    window_notice(requester, "Cannot move Project");
    return false;
  }
  if (requester->closing || source->closing || project->close_requested_ns || project->close_waiting ||
      project->close_prompt || project->unloading ||
      (target && (target->closing || target->selected->close_requested_ns ||
                  target->selected->close_waiting || target->selected->close_prompt))) {
    window_notice(requester, "Cannot move Project while it closes");
    return false;
  }
  if (project_has_dialog(project) || source->picker_pending ||
      (target && (project_has_dialog(target->selected) || target->picker_pending))) {
    window_notice(requester, "Cannot move Project while a dialog is open");
    return false;
  }
  /* Restored background Projects finish startup without drawing a first frame. */
  bool ready = project->state == SHELL_READY || (project->state == SHELL_STARTING && project->runtime_ready);
  if (!project->connected || !ready || project->resolving ||
      (project->launch && !project->launch->taken)) {
    window_notice(requester, "Project is still starting");
    return false;
  }
  if (source == target) return true;
  if (!target) {
    target = create_window(NULL, false);
    if (!target) {
      window_notice(requester, "Cannot create a Window");
      return false;
    }
  }
  retain_project(project);
  forget_peek(project);
  /* Revoke the old surface before changing ownership. Keep the Project retained during native callbacks. A focused
   * Sidebar in the source Window keeps the keyboard, as after an unload. */
  if (source->selected == project) {
    ShellProject *replacement = source->empty;
    for (ShellProject *item = shell.projects; item; item = item->next)
      if (item != project && item->window_id == source->id && !item->unloading && !item->failed_close) {
        replacement = item; break;
      }
    select_project(replacement, true);
  } else {
    shell_send_int(project, ANVIL_SURFACE_MSG_FOCUS, 0);
    send_configure(project);
  }
  project->window_id = target->id;
  /* Window identity is part of layout identity, even for equal-sized targets. */
  select_project(project, false);
  clear_window_notice(requester);
  /* Dormant Projects belong to no Window. */
  bool emptied = true;
  for (ShellProject *item = shell.projects; item; item = item->next)
    emptied &= item->window_id != source->id;
  if (emptied && keep_source) {
    SDL_Log("Shell keeps Window emptied by Move: id=%u", source->id);
    set_sidebar_hidden(source, false);
  } else if (emptied) {
    SDL_Log("Shell closes Window emptied by Move: id=%u", source->id);
    request_close(source->empty);
  }
  sync_sidebar_model();
  notify_sidebar_changes();
  SDL_Log("Shell moved Project: id=%u pid=%lu source=%u target=%u configuration=%llu", project->id,
          (unsigned long)project->process.dwProcessId, source->id, target->id,
          (unsigned long long)project->last_config.configuration);
  release_project(project);
  return true;
}
static bool select_project_path(ShellWindow *window, const char *path) {
  if (window->closing || !path || !*path)
    return false;
  return queue_resolution(window, path, 0, NULL, false, false, false, NULL);
}

/* Terminal rows use the same completion boundary as Pane rows, including during Project startup. */
static bool select_terminal_path(ShellWindow *window, const char *path, const char *id) {
  if (strlen(id) != ANVIL_SURFACE_TERMINAL_ID_LEN ||
      strspn(id, "0123456789abcdef") != ANVIL_SURFACE_TERMINAL_ID_LEN) return false;
  char text[96];
  int size = snprintf(text, sizeof(text), "{action=\"terminal_focus\",session=\"%s\"}", id);
  return size > 0 && size < (int)sizeof(text) && select_pane_path(window, path, text, (uint32_t)size);
}

/* Selects the Project like a Project row click, then acts on its Pane. A close also selects the Project, so a
 * close prompt never opens in a Project the Window does not show. */
static bool select_pane_path(ShellWindow *window, const char *path, const char *text, uint32_t size) {
  char *copy = malloc(size + 1);
  if (!copy) return false;
  memcpy(copy, text, size);
  copy[size] = 0;
  if (!select_project_path(window, path)) { free(copy); return false; }
  shell.resolvers->pane = copy;
  return true;
}

static bool unload_project_path(ShellWindow *window, const char *path) {
  if (window->closing || !path || !*path)
    return false;
  return queue_resolution(window, path, 0, NULL, false, true, false, NULL);
}
/* A Project that is already loaded stays in its Window. */
static bool load_project_path(ShellWindow *window, const char *path) {
  if (window->closing || !path || !*path) return false;
  unsigned revision = window->resolve_revision;
  if (!queue_resolution(window, path, 0, NULL, false, false, false, NULL)) return false;
  /* A background load does not replace the Window's pending selection. */
  window->resolve_revision = revision;
  shell.resolvers->background = true;
  return true;
}
static bool open_project_window(ShellWindow *window, const char *path) {
  if (window->closing || !path || !*path) return false;
  if (!queue_resolution(window, path, 0, NULL, false, false, true, NULL)) {
    window_notice(window, "Cannot open Project");
    return false;
  }
  clear_window_notice(window);
  return true;
}

static void begin_unload(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  if (project->unloading)
    return;
  forget_peek(project);
  if (!project->identity || !project->project_path) {
    begin_window_close(window);
    request_close(project);
    return;
  }
  if (!mark_unloading(project)) return;
  SDL_Log("Shell requested Project unload: id=%u connection=%u", project->id, project->connection);
  request_close(project);
}

/* The Project becomes Dormant when its process exits. Its exit then closes no Window. */
static bool mark_unloading(ShellProject *project) {
  DormantProject *dormant = calloc(1, sizeof(*dormant));
  if (!dormant) {
    SDL_Log("Shell rejected Project unload: allocation failed");
    return false;
  }
  project->dormant = dormant;
  project->unloading = true;
  discard_deferred_dialogs(project);
  return true;
}

static ShellProject *loaded_project(const wchar_t *identity) {
  for (ShellProject *item = shell.projects; item; item = item->next)
    if (item->identity && CompareStringOrdinal(item->identity, -1, identity, -1, TRUE) == CSTR_EQUAL)
      return item;
  return NULL;
}

/* Takes the resolved path and identity, and the Dormant record's Project id when one matches. */
static void assign_identity(ShellProject *project, ProjectResolve *job) {
  DormantProject **dormant_link = &shell.dormants;
  while (*dormant_link && CompareStringOrdinal((*dormant_link)->identity, -1, job->identity, -1,
                                               TRUE) != CSTR_EQUAL)
    dormant_link = &(*dormant_link)->next;
  DormantProject *dormant = *dormant_link;
  free(project->project_path);
  free(project->identity);
  project->project_path = job->path;
  job->path = NULL;
  project->identity = job->identity;
  job->identity = NULL;
  windows_changed();
  if (dormant) {
    project->id = dormant->id;
    *dormant_link = dormant->next;
    free(dormant->path);
    free(dormant->identity);
    free(dormant->title);
    free(dormant);
  }
}

static void raise_owner(ShellProject *project) {
  ShellWindow *owner = window_for_id(project->window_id);
  if (!owner || owner->closing) return;
  SDL_ShowWindow(owner->window);
  if (IsIconic(owner->hwnd)) SDL_RestoreWindow(owner->window);
  owner->shown = true;
  send_configure(project);
  SDL_RaiseWindow(owner->window);
}

/* The deepest Project in the Sidebar list that contains `folder`, or NULL. */
static const AnvilSidebarProject *containing_project(const wchar_t *folder) {
  const AnvilSidebarProject *found = NULL;
  size_t found_length = 0, folder_length = wcslen(folder);
  for (size_t i = 0; i < shell.sidebar.count; i++) {
    const AnvilSidebarProject *row = shell.sidebar.projects[i];
    size_t length = row->identity ? wcslen(row->identity) : 0;
    if (!length || length > folder_length || length <= found_length ||
        CompareStringOrdinal(row->identity, (int)length, folder, (int)length, TRUE) != CSTR_EQUAL ||
        (folder[length] && folder[length] != L'\\' && row->identity[length - 1] != L'\\'))
      continue;
    found = row;
    found_length = length;
  }
  return found;
}

/* The one known Project that contains every file of a launch, or NULL. */
static const AnvilSidebarProject *launch_project(const ProjectResolve *job) {
  const AnvilSidebarProject *found = NULL;
  for (int i = 0; i < job->file_count; i++) {
    const AnvilSidebarProject *row = containing_project(job->folders[i]);
    if (!row || (found && row != found)) return NULL;
    found = row;
  }
  return found;
}

/* The Pane request that opens a launch's files in new Panes, as Lua text. NULL when it is too large. */
static char *launch_request(const ProjectResolve *job, uint32_t *size) {
  size_t capacity = 64;
  for (int i = 0; i < job->file_count; i++) capacity += 4 * strlen(job->files[i]) + 3;
  if (capacity > ANVIL_SURFACE_MAX_PAYLOAD - sizeof(AnvilSurfacePaneDelivery)) return NULL;
  char *text = malloc(capacity), *out = text;
  if (!text) return NULL;
  out += sprintf(out, "{action=\"launch\",files={");
  for (int i = 0; i < job->file_count; i++) {
    *out++ = '"';
    for (const unsigned char *c = (const unsigned char *)job->files[i]; *c; c++) {
      if (*c == '\\' || *c == '"') {
        *out++ = '\\';
        *out++ = (char)*c;
      } else if (*c < 32 || *c == 127) out += sprintf(out, "\\%03u", *c);
      else *out++ = (char)*c;
    }
    *out++ = '"';
    *out++ = ',';
  }
  out += sprintf(out, "}}");
  *size = (uint32_t)(out - text);
  return text;
}

static bool is_scratch(const ShellProject *project) {
  const AnvilSidebarProject *row =
      project->project_path ? anvil_sidebar_find(&shell.sidebar, project->project_path) : NULL;
  return row && row->scratch;
}

/* Make the Scratch folder again if the user deleted it. */
static bool make_scratch(void) {
  wchar_t *folder =
      (wchar_t *)SDL_iconv_string("UTF-16LE", "UTF-8", shell.scratch_path, strlen(shell.scratch_path) + 1);
  bool made = folder && (CreateDirectoryW(folder, NULL) || GetLastError() == ERROR_ALREADY_EXISTS);
  if (!made) SDL_Log("Shell could not make the Scratch folder: Windows error=%lu", GetLastError());
  SDL_free(folder);
  return made;
}

/* New Window opens without a Project and shows its Sidebar. */
static void open_new_window(ShellWindow *requester) {
  if (!create_window(NULL, true)) window_notice(requester, "Cannot create a Window");
}

/* The Window that the user activated last, or NULL. */
static ShellWindow *last_window_except(ShellWindow *except) {
  ShellWindow *found = NULL;
  for (ShellWindow *item = shell.windows; item; item = item->next)
    if (item != except && !item->closing && !item->removing && (!found || item->activated > found->activated)) found = item;
  return found;
}

static ShellWindow *last_window(void) { return last_window_except(NULL); }

static void close_current_window(ShellWindow *window) {
  if (!window->closing && !shell.closing_all && !shell.updating) {
    ShellWindow *target = last_window_except(window);
    for (ShellProject *p = shell.projects; target && p; p = p->next) {
      if (p->window_id == window->id && is_scratch(p)) {
        move_project(window, p->id, target->id, true);
        break;
      }
    }
  }
  begin_window_close(window);
  request_close(window->selected);
}

/* An external launch selects its Project in the Window that the user activated last, as a Sidebar click does.
 * A folder argument names the Project. Files open in new Panes of the deepest known Project that contains them,
 * or of the Scratch Project when no one Project contains them all. */
static void finish_external(ProjectResolve *job) {
  AnvilShellLaunchRequest *request = job->external;
  job->external = NULL;
  unsigned long client = request ? anvil_shell_launch_client_pid(request) : GetCurrentProcessId();
  ShellProject *project = job->success ? loaded_project(job->identity) : NULL;
  ShellWindow *owner = project ? window_for_id(project->window_id) : NULL;
  AnvilShellLaunchStatus status = ANVIL_SHELL_LAUNCH_ACCEPTED;
  const char *terminal_id = request ? anvil_shell_launch_terminal_id(request) : "";
  if (terminal_id[0]) {
    /* Never resolve this request from the shell's current directory or open another Window.
       Lua checks the originating Session and Pane; its host releases the request only after idle. */
    bool ready = !shell.shutting_down && !shell.updating && project && owner && !owner->closing &&
      project->connected && project->state == SHELL_READY;
    size_t size = ANVIL_SURFACE_TERMINAL_ID_LEN + 1;
    int argc = anvil_shell_launch_argc(request);
    char **argv = anvil_shell_launch_argv(request);
    for (int i = 2; i < argc; i++) size += strlen(argv[i]) + 1;
    char *payload = ready && size <= ANVIL_SURFACE_MAX_PAYLOAD ? malloc(size) : NULL;
    ready = ready && payload;
    if (ready) {
      memcpy(payload, terminal_id, ANVIL_SURFACE_TERMINAL_ID_LEN + 1);
      size_t offset = ANVIL_SURFACE_TERMINAL_ID_LEN + 1;
      for (int i = 2; i < argc; i++) {
        size_t length = strlen(argv[i]) + 1;
        memcpy(payload + offset, argv[i], length);
        offset += length;
      }
      shell_send(project, ANVIL_SURFACE_MSG_TERMINAL_EDITOR, payload, (uint32_t)size, NULL, 0);
    }
    free(payload);
    SDL_Log("Shell Terminal editor request: session=%s %s", terminal_id, ready ? "sent" : "rejected");
    anvil_shell_launch_finish(request, ready ? ANVIL_SHELL_LAUNCH_ACCEPTED : ANVIL_SHELL_LAUNCH_REJECTED);
    return;
  }
  if (shell.shutting_down) {
    status = ANVIL_SHELL_LAUNCH_BUSY;
  } else if (!job->success) {
    SDL_Log("Shell external launch identity failed: pid=%lu Windows error=%lu", client, (unsigned long)job->error);
    status = ANVIL_SHELL_LAUNCH_REJECTED;
  } else {
    const AnvilSidebarProject *known = job->folder ? NULL : launch_project(job);
    bool scratch = !known && !job->folder && job->file_count && shell.scratch_path && make_scratch();
    const char *path = known ? known->path : scratch ? shell.scratch_path : job->path;
    uint32_t size = 0;
    char *text = job->file_count ? launch_request(job, &size) : NULL;
    ShellWindow *window = last_window();
    if (!window) window = create_window(NULL, false);
    if (job->file_count && !text) {
      SDL_Log("Shell external launch rejected: its file list is too large");
      status = ANVIL_SHELL_LAUNCH_REJECTED;
    } else if (!window || !(text ? select_pane_path(window, path, text, size) : select_project_path(window, path))) {
      SDL_Log("Shell external launch rejected: no Window or the selection queue is full");
      status = ANVIL_SHELL_LAUNCH_BUSY;
    } else {
      SDL_Log("Shell external launch selects Project: pid=%lu Window=%u files=%d known=%d scratch=%d path=%s",
              client, window->id, job->file_count, known != NULL, scratch, path);
      /* The selection replies once its Project is selected or started. */
      shell.resolvers->external = request;
      shell.resolvers->launched = true;
      request = NULL;
    }
    free(text);
  }
  if (request) anvil_shell_launch_finish(request, status);
}

static bool initial_resolution_pending(void) {
  for (ProjectResolve *item = shell.resolvers; item; item = item->next)
    if (item->initial) return true;
  return false;
}

static void finish_resolutions(void) {
  ProjectResolve **link = &shell.resolvers;
  while (*link) {
    ProjectResolve *job = *link;
    /* The first Project has no identity until its resolution finishes. A launch waits so it cannot duplicate it.
     * Files route to known Projects, so a launch with files also waits briefly for the first Sidebar list. */
    if (!SDL_GetAtomicInt(&job->done) || (job->launch && initial_resolution_pending()) ||
        (job->launch && job->file_count && !job->folder && !shell.sidebar_seeded &&
         SDL_GetTicks() - job->queued < SHELL_LAUNCH_LIST_WAIT_MS)) {
      link = &job->next;
      continue;
    }
    if (job->thread)
      SDL_WaitThread(job->thread, NULL);
    *link = job->next;
    if (job->launch) {
      finish_external(job);
      free_resolution(job);
      continue;
    }
    ShellWindow *window = window_for_id(job->window_id);
    if (!window) {
      free_resolution(job);
      continue;
    }
    ShellProject *project = job->initial ? window->selected : NULL;
    if (job->project_id) {
      project = NULL;
      for (ShellProject *item = shell.projects; item; item = item->next)
        if (item->id == job->project_id) project = item;
      if (!project) {
        free_resolution(job);
        continue;
      }
    }
    if (job->initial)
      project->resolving = false;
    if (job->initial && window->closing) {
      project->failed_close = true;
    } else if (!job->initial && (window->closing || job->close_generation != window->close_generation)) {
      SDL_Log("Shell discarded Project identity result after its requesting Window began Close: Window=%u", job->window_id);
    } else if (!job->initial && !job->new_window && !job->unload && !job->background &&
               job->revision != window->resolve_revision) {
      SDL_Log("Shell discarded outdated Project selection result: Window=%u path=%s", window->id, job->path);
    } else if (!job->success) {
      SDL_Log("Shell rejected Project identity: Windows error=%lu path=%s",
              (unsigned long)job->error, job->path);
      if (job->external) anvil_shell_launch_finish(job->external, ANVIL_SHELL_LAUNCH_REJECTED);
      job->external = NULL;
      if (job->restored) {
        /* The Window stays, empty. Its Project Sidebar entry comes from recent Projects and stays too. */
        SDL_Log("Shell restored Window has no Project: Window=%u path=%s", window->id, job->path);
        project->restore_waiting = false;
        retire_failed_placeholder(project);
        window_notice(window, "Project folder not found");
      } else if (job->initial)
        fail_connection(project, "Initial Project identity resolution failed");
      else window_notice(window, "Project folder not found");
    } else {
      if (!job->initial) project = loaded_project(job->identity);
      if (job->unload) {
        if (project)
          begin_unload(project);
        free_resolution(job);
        continue;
      }
      if (job->background && project) {
        SDL_Log("Shell background load: Project=%u is already loaded", project->id);
        free_resolution(job);
        continue;
      }
      ShellProject *existing = job->restored ? loaded_project(job->identity) : NULL;
      if (existing && existing != project) {
        /* Two saved entries name one Project. Keep the adopted runtime; neither has started yet. */
        bool keep_this = project->adopt_pid && !existing->adopt_pid;
        ShellProject *duplicate = keep_this ? existing : project;
        ShellProject *kept = keep_this ? project : existing;
        SDL_Log("Shell restored one Project twice; keep Project=%u and drop Project=%u", kept->id, duplicate->id);
        duplicate->restore_waiting = false;
        ShellWindow *duplicate_window = window_for_id(duplicate->window_id);
        bool selected = duplicate_window && duplicate_window->selected == duplicate;
        retire_failed_placeholder(duplicate);
        if (selected && kept->window_id == duplicate_window->id) select_project(kept, job->pane != NULL);
        if (!keep_this) {
          free_resolution(job);
          continue;
        }
      }
      if (project && !job->initial) {
        ShellWindow *owner = window_for_id(project->window_id);
        if (!owner || owner->closing) {
          window_notice(window, "That Project's Window is closing");
          free_resolution(job);
          continue;
        }
        /* Scratch follows the selection: it moves to this Window, and its old Window stays open. A launch that
         * cannot move it still opens its files in the old Window. */
        if (owner != window && !job->new_window && is_scratch(project) &&
            !move_project(window, project->id, window->id, true) && !job->launched) {
          free_resolution(job);
          continue;
        }
      }
      bool created = job->initial || !project;
      /* Reserve a list entry before creating another runtime. Every runtime
       * can then become Dormant without dropping another Dormant record. */
      if (!project && !sidebar_project(job->path)) {
        SDL_Log(
            "Shell rejected Project selection: Project Sidebar list is full or allocation failed");
        free_resolution(job);
        continue;
      }
      if (!project && job->new_window) {
        window = create_window(NULL, false);
        if (!window) {
          ShellWindow *requester = window_for_id(job->window_id);
          if (requester) window_notice(requester, "Cannot create a Window");
          free_resolution(job);
          continue;
        }
      }
      if (!project)
        project = new_project(window);
      if (!project)
        window_notice(window, "Cannot load Project: out of memory");
      else {
        if (created) assign_identity(project, job);
        PendingPane *pending = job->pane ? calloc(1, sizeof(*pending)) : NULL;
        if (pending) {
          pending->text = job->pane;
          job->pane = NULL;
          pending->request = ++shell.next_pane_request;
          /* Selection can compose immediately. Reject old Pane frames before changing the Project. */
          project->pane_request = project->last_config.pane_request = pending->request;
          project->sidebar_pane_request = pending->request;
        } else if (job->pane) SDL_Log("Shell dropped a Pane request: allocation failed");
        /* The user may have selected another Project in a restored Window while this one resolved. */
        if (job->background) {
          SDL_Log("Shell background load: Project=%u Window=%u", project->id, window->id);
          windows_changed();
        } else if (!job->restored || window->selected == project) {
          select_project(project, pending && !job->launched);
          commit_peek(window, project);
        }
        if (job->launched) {
          /* Windows decides whether the raise takes the foreground. Without the launcher's grant it may only flash. */
          SDL_Log("Shell external launch raise: Project=%u foreground grant=%d", project->id,
                  job->external ? anvil_shell_launch_foreground_granted(job->external) : 1);
          if (project->restore_waiting) project->restore_rank = -1;
        }
        if (!job->initial && !job->background) raise_owner(project);
        if (created || (project->failed_close && project->process.hProcess &&
                        WaitForSingleObject(project->process.hProcess, 0) ==
                            WAIT_OBJECT_0)) {
          if (project->restore_waiting) {
            /* The restore sequence starts it. */
          } else if (!start_project(project, job->initial ? job->argc : 0,
                                    job->initial ? job->argv : NULL))
            fail_connection(project, "Project selection startup failed");
        }
        if (pending && project->state != SHELL_FAILED && project->state != SHELL_CLOSING) {
          PendingPane **tail = &project->pending_panes;
          while (*tail) tail = &(*tail)->next;
          *tail = pending;
          deliver_pending_panes(project);
        } else if (pending) {
          SDL_Log("Shell dropped a Pane request: Project=%u is unavailable", project->id);
          project->pane_request = project->last_config.pane_request = 0;
          project->sidebar_pane_request = 0;
          free(pending->text);
          free(pending);
        }
        if (job->external) anvil_shell_launch_finish(job->external, ANVIL_SHELL_LAUNCH_ACCEPTED);
        job->external = NULL;
      }
    }
    free_resolution(job);
  }
  if (!shell.resolvers && shell.resolve_timer) {
    KillTimer(shell.service_hwnd, shell.resolve_timer);
    shell.resolve_timer = 0;
  }
}

/* A Project's place in the Sidebar, which lists Scratch first and then the model's order. */
static size_t sidebar_place(const ShellProject *project) {
  const AnvilSidebarProject *row =
      project->project_path ? anvil_sidebar_find(&shell.sidebar, project->project_path) : NULL;
  if (row && row->scratch) return 0;
  for (size_t i = 0; row && i < shell.sidebar.count; i++)
    if (shell.sidebar.projects[i] == row) return i + 1;
  return SIZE_MAX;
}

/* Keep the closing Project's identity reserved until process exit. Select the loaded Project above it in the
 * Sidebar now, or else the one below it. A focused Sidebar keeps the keyboard, so an unload there stays there. */
static void select_after_close(ShellProject *project) {
  ShellWindow *window = window_for_id(project->window_id);
  if (!window || window->selected != project) return;
  size_t place = sidebar_place(project), above_place = 0, below_place = SIZE_MAX;
  ShellProject *above = NULL, *below = NULL;
  for (ShellProject *item = shell.projects; item; item = item->next) {
    if (item == project || item->window_id != window->id || item->unloading || item->exit_announced ||
        item->failed_close)
      continue;
    size_t item_place = sidebar_place(item);
    if (item_place < place) {
      if (!above || item_place > above_place) above = item, above_place = item_place;
    } else if (!below || item_place < below_place) {
      below = item, below_place = item_place;
    }
  }
  if (above || below) {
    select_project(above ? above : below, true);
    return;
  }
  select_project(window->empty, true);
}

static void complete_unload(ShellProject *project) {
  anvil_prepared_projects_remove(&shell.prepared_projects, project->id);
  ShellWindow *window = window_for_id(project->window_id);
  if (!window) return;
  forget_peek(project);
  select_after_close(project);
  DormantProject *dormant = project->dormant;
  project->dormant = NULL;
  dormant->id = project->id;
  dormant->path = project->project_path;
  project->project_path = NULL;
  dormant->identity = project->identity;
  project->identity = NULL;
  dormant->title = project->title;
  project->title = NULL;
  dormant->next = shell.dormants;
  shell.dormants = dormant;
  ShellProject **link = &shell.projects;
  while (*link != project)
    link = &(*link)->next;
  *link = project->next;
  windows_changed();
  project->connected = false;
  stop_close_timer(project);
  if (project->startup_timer)
    KillTimer(window->hwnd, project->startup_timer);
  project->startup_timer = 0;
  discard_deferred_dialogs(project);
  if (project->pipe.handle)
    anvil_ipc_pipe_cancel(&project->pipe);
  SDL_LockMutex(project->lock);
  project->writer_stop = true;
  SDL_BroadcastCondition(project->queue_cond);
  SDL_UnlockMutex(project->lock);
  project->next = shell.retiring;
  shell.retiring = project;
  if (!shell.retire_timer)
    shell.retire_timer = SetTimer(shell.service_hwnd, 0x8001, 100, NULL);
  SDL_Log("Shell Project is Dormant: id=%u path=%s", dormant->id, dormant->path);
}

static void retire_failed_placeholder(ShellProject *project) {
  anvil_prepared_projects_remove(&shell.prepared_projects, project->id);
  ShellWindow *window = window_for_id(project->window_id);
  forget_peek(project);
  if (window && window->selected == project) select_project(window->empty, false);
  ShellProject **link = &shell.projects;
  while (*link != project) link = &(*link)->next;
  *link = project->next;
  stop_close_timer(project);
  if (window && project->startup_timer) KillTimer(window->hwnd, project->startup_timer);
  project->startup_timer = 0;
  discard_deferred_dialogs(project);
  anvil_ipc_pipe_cancel(&project->pipe);
  SDL_LockMutex(project->lock);
  project->writer_stop = true;
  SDL_BroadcastCondition(project->queue_cond);
  SDL_UnlockMutex(project->lock);
  project->next = shell.retiring;
  shell.retiring = project;
  if (!shell.retire_timer) shell.retire_timer = SetTimer(shell.service_hwnd, 0x8001, 100, NULL);
}

static bool drain_retired_projects(void) {
  ShellProject **link = &shell.retiring;
  bool released = false;
  while (*link) {
    ShellProject *project = *link;
    if (!stop_transport(project, SDL_GetTicks())) {
      link = &project->next;
      continue;
    }
    while (project->queue_head) {
      ShellMessage *message = project->queue_head;
      project->queue_head = message->next;
      free_message(message);
    }
    if (SDL_GetAtomicInt(&project->references) != 1) {
      link = &project->next;
      continue;
    }
    *link = project->next;
    release_project(project);
    released = true;
  }
  if (!shell.retiring && shell.retire_timer) {
    KillTimer(shell.service_hwnd, shell.retire_timer);
    shell.retire_timer = 0;
  }
  return released;
}

static AnvilSidebarProject *sidebar_project(const char *path) {
  AnvilSidebarProject *row = anvil_sidebar_find(&shell.sidebar, path);
  if (!row) {
    if (!anvil_sidebar_merge_recents(&shell.sidebar, &path, 1)) {
      SDL_Log("Shell Project Sidebar rejected a path: list bound or allocation failure");
      return NULL;
    }
    row = anvil_sidebar_find(&shell.sidebar, path);
    restore_project_activity();
  }
  return row;
}
/* Keep the last Sidebar selection until the destination reports the requested Pane. */
static uint32_t sidebar_selected_project(ShellWindow *window) {
  if (!window || !window->selected) return 0;
  if (window->selected->sidebar_pane_request) {
    for (size_t i = 0; i < shell.sidebar.window_count; i++)
      if (shell.sidebar.windows[i].id == window->id) return shell.sidebar.windows[i].selected_project;
    return 0;
  }
  return window->selected->id;
}

static void sync_sidebar_model(void) {
  AnvilSidebarWindow windows[ANVIL_SIDEBAR_WINDOW_LIMIT];
  size_t count = 0;
  for (ShellWindow *window = shell.windows; window; window = window->next) {
    if (window->removing) continue;
    windows[count++] = (AnvilSidebarWindow){window->id, sidebar_selected_project(window)};
  }
  anvil_sidebar_set_windows(&shell.sidebar, windows, count);
  AnvilSidebarProject *scratch = shell.scratch_path ? sidebar_project(shell.scratch_path) : NULL;
  if (scratch && !scratch->scratch) {
    scratch->scratch = true;
    shell.sidebar.revision++;
  }
  for (ShellProject *project = shell.projects; project; project = project->next) {
    if (!project->project_path)
      continue;
    AnvilSidebarProject *row = sidebar_project(project->project_path);
    if (!row)
      continue;
    bool live = project->process.hProcess &&
                WaitForSingleObject(project->process.hProcess, 0) == WAIT_TIMEOUT;
    bool deferred = false;
    for (size_t i = 0; i < SDL_arraysize(project->deferred_dialogs); i++)
      deferred |= project->deferred_dialogs[i] != NULL;
    const AnvilSidebarState states[] = {ANVIL_SIDEBAR_STARTING, ANVIL_SIDEBAR_READY,
                                        ANVIL_SIDEBAR_CLOSING, ANVIL_SIDEBAR_FAILED,
                                        ANVIL_SIDEBAR_DORMANT};
    AnvilSidebarState state = states[project->state];
    if (project->state == SHELL_STARTING && project->runtime_ready) state = ANVIL_SIDEBAR_READY;
    if (project->failed_close && !live && !project->unloading)
      state = ANVIL_SIDEBAR_DORMANT;
    anvil_sidebar_set_runtime(&shell.sidebar, row, project->id,
                              live ? project->process.dwProcessId : 0,
                              state == ANVIL_SIDEBAR_DORMANT ? 0 : project->window_id, state,
                              sidebar_selected_project(window_for_id(project->window_id)) == project->id &&
                              state != ANVIL_SIDEBAR_DORMANT, deferred,
                              live && (project->close_waiting || project->close_prompt));
    if (!project->sidebar_pane_request && !anvil_sidebar_set_panes(&shell.sidebar, row,
                                 state == ANVIL_SIDEBAR_DORMANT || !project->panes ? "" : project->panes))
      SDL_Log("Shell kept the last Pane report: Project=%u report does not fit the Sidebar", project->id);
  }
  for (DormantProject *project = shell.dormants; project; project = project->next) {
    AnvilSidebarProject *row = anvil_sidebar_find(&shell.sidebar, project->path);
    if (row) {
      anvil_sidebar_set_runtime(&shell.sidebar, row, project->id, 0, 0, ANVIL_SIDEBAR_DORMANT, false,
                                false, false);
      anvil_sidebar_set_panes(&shell.sidebar, row, "");
    }
  }
}
static void sidebar_source(const AnvilSurfaceSidebarSource *source, uint32_t size) {
  (void)size; /* The reader checked both complete strings. */
  const char *directory = (const char *)(source + 1), *recents = directory + source->userdir_size;
  if (shell.sidebar_recents && !strcmp(shell.sidebar_recents, recents) && shell.sidebar_userdir &&
      !strcmp(shell.sidebar_userdir, directory))
    return;
  if (shell.sidebar_userdir && strcmp(shell.sidebar_userdir, directory)) {
    SDL_Log("Shell rejected a Project Sidebar source from another user directory");
    return;
  }
  char *directory_copy = _strdup(directory), *source_copy = _strdup(recents);
  if (!directory_copy || !source_copy) {
    free(directory_copy);
    free(source_copy);
    SDL_Log("Shell rejected Project Sidebar source: allocation failed");
    return;
  }
  free(shell.sidebar_userdir);
  free(shell.sidebar_recents);
  shell.sidebar_userdir = directory_copy;
  shell.sidebar_recents = source_copy;
  shell.sidebar_source_revision++;
  if (!shell.sidebar_watch) {
    shell.sidebar_watch = anvil_sidebar_watch_start(directory_copy, shell.service_hwnd, WM_APP + 0x4e);
    if (!shell.sidebar_watch) SDL_Log("Sidebar registry watcher unavailable; use explicit Refresh");
  }
  shell.sidebar_scan_requested = true;
  service_sidebar();
  if (!shell.sidebar_process)
    start_sidebar();
}
static ShellWindow *sidebar_service_window(void) {
  ShellWindow *window = window_for_id(shell.sidebar_window_id);
  if (!window || window->closing) {
    window = shell.windows;
    while (window && window->closing) window = window->next;
    shell.sidebar_window_id = window ? window->id : 0;
    if (shell.sidebar_process) shell.sidebar_process->window_id = shell.sidebar_window_id;
  }
  return window;
}
static void schedule_sidebar_restart(void) {
  ShellWindow *window = sidebar_service_window();
  ShellProject *project = shell.sidebar_process;
  if (!window || window->closing || shell.shutting_down || shell.sidebar_restart_timer || !project || project->state != SHELL_FAILED ||
      (project->launch && !project->launch->taken))
    return;
  for (ShellWindow *item = shell.windows; item; item = item->next) focus_sidebar(item, false);
  if (shell.sidebar_healthy_timer) KillTimer(shell.service_hwnd, shell.sidebar_healthy_timer);
  shell.sidebar_healthy_timer = 0;
  if (project->process.hProcess && WaitForSingleObject(project->process.hProcess, 0) != WAIT_OBJECT_0) {
    if (!shell.sidebar_failure_since) shell.sidebar_failure_since = SDL_GetTicks();
    if (SDL_GetTicks() - shell.sidebar_failure_since < SHELL_CONNECT_TIMEOUT_MS) {
      shell.sidebar_waiting_exit = true;
      shell.sidebar_restart_timer = SetTimer(shell.service_hwnd, 0x8003, 100, NULL);
    }
    return;
  }
  const unsigned delays[] = {100, 500, 2000};
  if (shell.sidebar_restart_attempts >= SDL_arraysize(delays)) {
    if (!shell.sidebar_restart_limited)
      SDL_Log("Shell Sidebar automatic restart limit reached; use Restart Sidebar");
    shell.sidebar_restart_limited = true;
    return;
  }
  shell.sidebar_restart_timer = SetTimer(shell.service_hwnd, 0x8003, delays[shell.sidebar_restart_attempts], NULL);
  shell.sidebar_waiting_exit = false;
  SDL_Log("Shell Sidebar automatic restart scheduled: attempt=%u", shell.sidebar_restart_attempts + 1);
}
static void start_sidebar(void) {
  ShellWindow *window = sidebar_service_window();
  if (shell.sidebar_healthy_timer) KillTimer(shell.service_hwnd, shell.sidebar_healthy_timer);
  shell.sidebar_healthy_timer = 0;
  if (!window || window->closing || shell.shutting_down)
    return;
  ShellProject *old = shell.sidebar_process;
  if (old) {
    if (old->launch && !old->launch->taken) {
      SDL_Log("Shell Sidebar Restart waits for the pending launch");
      return;
    }
    old->connected = false;
    if (old->startup_timer)
      KillTimer(shell.service_hwnd, old->startup_timer);
    old->startup_timer = 0;
    anvil_ipc_pipe_cancel(&old->pipe);
    SDL_LockMutex(old->lock);
    old->writer_stop = true;
    SDL_BroadcastCondition(old->queue_cond);
    SDL_UnlockMutex(old->lock);
    old->next = shell.retiring;
    shell.retiring = old;
    if (!shell.retire_timer)
      shell.retire_timer = SetTimer(shell.service_hwnd, 0x8001, 100, NULL);
  }
  for (ShellWindow *item = shell.windows; item; item = item->next) {
    SAFE_RELEASE(item->sidebar_presentation.shared_mutex);
    SAFE_RELEASE(item->sidebar_presentation.shared);
    SAFE_RELEASE(item->sidebar_presentation.surface);
    close_memory_frame(&item->sidebar_presentation);
    item->sidebar_presentation = (ShellPresentation){0};
    set_frame_busy(item, item->project_presentation.busy);
    if (item->sidebar_client) {
      item->sidebar_client->connected = false;
      item->sidebar_client->state = SHELL_STARTING;
    }
  }
  ShellProject *project = allocate_project(window);
  shell.sidebar_process = project;
  if (!project) {
    SDL_Log("Shell Sidebar allocation failed; Project remains available");
    return;
  }
  project->sidebar = true;
  shell.sidebar_notified_revision = UINT64_MAX;
  if (!start_project(project, 0, NULL)) {
    set_state(project, SHELL_FAILED);
    SDL_Log("Shell Sidebar startup failed; Project remains available");
  }
}
static void service_sidebar(void) {
  anvil_timing_note("sidebar-service-begin", 0, 0, 0);
  bool visible = false;
  for (ShellWindow *item = shell.windows; item; item = item->next)
    visible |= !item->closing && IsWindowVisible(item->hwnd) && !IsIconic(item->hwnd);
  if (shell.sidebar_scan && anvil_sidebar_scan_done(shell.sidebar_scan)) {
    bool limited = false;
    const AnvilSidebarModel *result = anvil_sidebar_scan_result(shell.sidebar_scan, &limited);
    if (result && shell.sidebar_scan_revision == shell.sidebar_source_revision) {
      sync_sidebar_model();
      const char *paths[ANVIL_SIDEBAR_PROJECT_LIMIT];
      for (size_t i = 0; i < result->count; i++)
        paths[i] = result->projects[i]->path;
      if (!shell.sidebar_seeded)
        shell.sidebar.seeded = false;
      if (anvil_sidebar_merge_recents(&shell.sidebar, paths, result->count)) {
        shell.sidebar_seeded = true;
        apply_saved_order();
        restore_project_activity();
        for (size_t i = 0; i < result->count; i++) {
          const AnvilSidebarProject *source = result->projects[i];
          AnvilSidebarProject *row = anvil_sidebar_find(&shell.sidebar, source->path);
          if (row->exists != source->exists) {
            row->exists = source->exists;
            shell.sidebar.revision++;
          }
          AnvilSidebarTerminal sessions[ANVIL_SIDEBAR_TERMINAL_LIMIT];
          size_t count = source->terminal_count;
          if (count)
            memcpy(sessions, source->terminals, count * sizeof(*sessions));
          /* An incomplete scan cannot prove that an old Session was removed. */
          if (limited)
            for (size_t j = 0; j < row->terminal_count && count < SDL_arraysize(sessions); j++) {
              bool found = false;
              for (size_t k = 0; k < count; k++)
                found |= !strcmp(sessions[k].id, row->terminals[j].id);
              if (!found)
                sessions[count++] = row->terminals[j];
            }
          if (!anvil_sidebar_set_terminals(&shell.sidebar, row, sessions, count))
            limited = true;
        }
      } else
        limited = true;
    } else if (!result) {
      limited = true;
      SDL_Log("Shell Project Sidebar source scan failed; retain the previous model");
    }
    if (shell.sidebar_scan_revision == shell.sidebar_source_revision &&
        shell.sidebar.status_limited != limited) {
      shell.sidebar.status_limited = limited;
      shell.sidebar.revision++;
    }
    anvil_sidebar_scan_free(shell.sidebar_scan);
    shell.sidebar_scan = NULL;
    sync_sidebar_model();
  }
  const char *disabled = SDL_getenv("ANVIL_SIDEBAR_SCAN_DISABLED");
  if (visible && !shell.shutting_down && !shell.sidebar_scan && shell.sidebar_userdir && shell.sidebar_scan_requested &&
      !(disabled && !strcmp(disabled, "1"))) {
    sync_sidebar_model();
    const char *probe = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE"),
               *delay = SDL_getenv("ANVIL_SIDEBAR_SCAN_DELAY");
    bool pause =
        shell.sidebar_jobs == 0 && probe && !strcmp(probe, "1") && delay && !strcmp(delay, "1");
    shell.sidebar_scan =
        anvil_sidebar_scan_start(shell.sidebar_userdir, shell.sidebar_recents, &shell.sidebar,
                                 canonical_project_identity, pause);
    shell.sidebar_scan_revision = shell.sidebar_source_revision;
    shell.sidebar_jobs++;
    shell.sidebar_scan_requested = false;
    SDL_Log("Shell Sidebar status scan started: source=%u", shell.sidebar_scan_revision);
    if (shell.sidebar_scan && !shell.sidebar_timer)
      shell.sidebar_timer = SetTimer(shell.service_hwnd, 0x8002, 100, NULL);
    if (!shell.sidebar_scan)
      SDL_Log("Shell Project Sidebar worker failed; retain the previous model");
  }
  if (!shell.sidebar_scan && shell.sidebar_timer) {
    KillTimer(shell.service_hwnd, shell.sidebar_timer);
    shell.sidebar_timer = 0;
  }
  notify_sidebar_changes();
  anvil_timing_note("sidebar-service-end", 0, 0, 0);
}
static void notify_sidebar_changes(void) {
  sync_sidebar_model();
  if (shell.sidebar_notified_revision != shell.sidebar.revision) {
    for (ShellWindow *window = shell.windows; window; window = window->next) {
      if (window->closing) continue;
      if (shell.sidebar_process && shell.sidebar_process->connected && window->sidebar_client)
        shell_send(window->sidebar_client, ANVIL_SURFACE_MSG_SIDEBAR_CHANGED, NULL, 0, NULL, 0);
      /* Numbered Pane commands need live state without a keyboard focus change.
       * Other loaded Projects fetch it when they take keyboard focus. */
      if (window->selected && window->selected->connected)
        shell_send(window->selected, ANVIL_SURFACE_MSG_SIDEBAR_CHANGED, NULL, 0, NULL, 0);
    }
    shell.sidebar_notified_revision = shell.sidebar.revision;
  }
}

/* The Sidebar draws the Color Theme that a Project previews. A preview never reaches other Projects. */
static void preview_color_theme(ShellProject *source, const char *preview, uint32_t size) {
  bool ended = size == 1;
  if (ended && shell.theme_preview_project != source->id) return;
  shell.theme_preview_project = ended ? 0 : source->id;
  if (shell.sidebar_process && shell.sidebar_process->connected)
    shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_COLOR_THEME_PREVIEWED, preview, size, NULL, 0);
  SDL_Log("Shell Color Theme preview %s by Project %u", ended ? "ended" : "shown", source->id);
}

/* A Project that exits during its preview cannot end it, so the Sidebar draws the saved Color Theme again. */
static void end_color_theme_preview(ShellProject *source) {
  if (shell.theme_preview_project != source->id) return;
  preview_color_theme(source, "", 1);
}

/* The Color Theme is one setting for every Project and the Sidebar. The saving Project already shows it. */
static void broadcast_color_theme(ShellProject *source) {
  shell.theme_preview_project = 0;
  int count = 0;
  for (ShellProject *item = shell.projects; item; item = item->next)
    if (item != source && item->connected) {
      shell_send(item, ANVIL_SURFACE_MSG_COLOR_THEME_CHANGED, NULL, 0, NULL, 0);
      count++;
    }
  if (shell.sidebar_process && shell.sidebar_process->connected) {
    shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_COLOR_THEME_CHANGED, NULL, 0, NULL, 0);
    count++;
  }
  SDL_Log("Shell Color Theme saved by Project %u; notified %d processes", source->id, count);
}

/* The Zoom is one setting for every Project and the Sidebar. The saving Project already shows it. */
static void broadcast_zoom(ShellProject *source, const AnvilSurfaceZoom *zoom) {
  int count = 0;
  for (ShellProject *item = shell.projects; item; item = item->next)
    if (item != source && item->connected) {
      shell_send(item, ANVIL_SURFACE_MSG_ZOOM_CHANGED, zoom, sizeof(*zoom), NULL, 0);
      count++;
    }
  if (shell.sidebar_process && shell.sidebar_process->connected) {
    shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_ZOOM_CHANGED, zoom, sizeof(*zoom), NULL, 0);
    count++;
  }
  SDL_Log("Shell Zoom saved by Project %u; notified %d processes", source->id, count);
}

/* Simple Mode is one setting for every Project and the Sidebar. The saving Project already shows it. */
static void broadcast_simple_mode(ShellProject *source, int enabled) {
  AnvilSurfaceInt mode = {enabled ? 1 : 0};
  int count = 0;
  for (ShellProject *item = shell.projects; item; item = item->next)
    if (item != source && item->connected) {
      shell_send(item, ANVIL_SURFACE_MSG_SIMPLE_MODE_CHANGED, &mode, sizeof(mode), NULL, 0);
      count++;
    }
  if (shell.sidebar_process && shell.sidebar_process->connected) {
    shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_SIMPLE_MODE_CHANGED, &mode, sizeof(mode), NULL, 0);
    count++;
  }
  SDL_Log("Shell Simple Mode %d saved by Project %u; notified %d processes", mode.value, source->id, count);
}

static void probe_sidebar_model(ShellWindow *window, WPARAM action, LPARAM value) {
  sync_sidebar_model();
  if (action == 1) {
    for (size_t i = 0; i < shell.sidebar.count; i++)
      if (shell.sidebar.projects[i]->row_id == (uint32_t)value) {
        select_project_path(window, shell.sidebar.projects[i]->path);
        return;
      }
  } else if (action == 2) {
    /* A Sidebar click on the row's first Terminal Session. */
    for (size_t i = 0; i < shell.sidebar.count; i++)
      if (shell.sidebar.projects[i]->row_id == (uint32_t)value && shell.sidebar.projects[i]->terminal_count) {
        select_terminal_path(window, shell.sidebar.projects[i]->path, shell.sidebar.projects[i]->terminals[0].id);
        return;
      }
  } else if (action == 0 && value >= 0) {
    const char *root = SDL_getenv("ANVIL_PROJECT_PROBE_ROOT");
    if (!root)
      return;
    char *snapshot = anvil_sidebar_snapshot(&shell.sidebar, (size_t)value);
    if (!snapshot)
      return;
    char path[32768];
    int length = snprintf(path, sizeof(path), "%s/sidebar-%zu.lua", root, (size_t)value);
    wchar_t *wide = length > 0 && length < (int)sizeof(path)
                        ? (wchar_t *)SDL_iconv_string("UTF-16LE", "UTF-8", path, strlen(path) + 1)
                        : NULL;
    FILE *file = wide ? _wfopen(wide, L"wb") : NULL;
    if (file) {
      fputs(snapshot, file);
      fclose(file);
    }
    SDL_free(wide);
    free(snapshot);
  }
}

static BOOL CALLBACK add_visible_area(HMONITOR monitor, HDC dc, LPRECT bounds, LPARAM data) {
  (void)monitor; (void)dc;
  RECT *target = (RECT *)((LONG_PTR *)data)[0], overlap;
  if (IntersectRect(&overlap, target, bounds))
    *(LONGLONG *)((LONG_PTR *)data)[1] += (LONGLONG)(overlap.right - overlap.left) * (overlap.bottom - overlap.top);
  return TRUE;
}

/* A Window on a removed monitor moves onto the nearest work area and shrinks to fit it. */
static RECT visible_screen_bounds(RECT screen) {
  LONGLONG visible = 0;
  LONG_PTR data[2] = {(LONG_PTR)&screen, (LONG_PTR)&visible};
  EnumDisplayMonitors(NULL, NULL, add_visible_area, (LPARAM)data);
  if (visible >= (LONGLONG)(screen.right - screen.left) * (screen.bottom - screen.top)) return screen;
  MONITORINFO target = {.cbSize = sizeof(target)};
  if (!GetMonitorInfoW(MonitorFromRect(&screen, MONITOR_DEFAULTTONEAREST), &target)) return screen;
  RECT work = target.rcWork;
  int w = SDL_min(screen.right - screen.left, work.right - work.left);
  int h = SDL_min(screen.bottom - screen.top, work.bottom - work.top);
  int x = SDL_clamp(screen.left, work.left, work.right - w), y = SDL_clamp(screen.top, work.top, work.bottom - h);
  SDL_Log("Shell moved a restored Window onto a visible monitor: saved=%ld,%ld %ldx%ld screen=%d,%d %dx%d",
          screen.left, screen.top, screen.right - screen.left, screen.bottom - screen.top, x, y, w, h);
  return (RECT){x, y, x + w, y + h};
}

/* Get/SetWindowPlacement use workspace coordinates. GetWindowRect and SetWindowPos use screen coordinates.
 * Each monitor has its own taskbar offset. Never apply the primary monitor's offset to another monitor. */
static RECT placement_coordinates(RECT bounds, bool to_screen) {
  MONITORINFO info = {.cbSize = sizeof(info)};
  if (GetMonitorInfoW(MonitorFromRect(&bounds, MONITOR_DEFAULTTONEAREST), &info)) {
    int sign = to_screen ? 1 : -1;
    OffsetRect(&bounds, sign * (info.rcWork.left - info.rcMonitor.left),
                       sign * (info.rcWork.top - info.rcMonitor.top));
  }
  return bounds;
}

static RECT visible_placement(const AnvilShellWindowState *placement) {
  RECT normal = {placement->x, placement->y, placement->x + placement->w, placement->y + placement->h};
  normal = placement_coordinates(normal, true);
  if (placement->screen_w > 0 && placement->screen_h > 0) {
    RECT screen = {placement->screen_x, placement->screen_y,
                   placement->screen_x + placement->screen_w, placement->screen_y + placement->screen_h};
    if (!placement->maximized) {
      /* Windows reports the old, unsnapped rectangle as rcNormalPosition. Restore what the user saw instead. */
      normal = screen;
    } else {
      /* A maximized Window can be on a different monitor from its normal rectangle.
       * Put its normal rectangle on the saved monitor before asking Windows to maximize it. */
      HMONITOR from = MonitorFromRect(&normal, MONITOR_DEFAULTTONEAREST);
      HMONITOR to = MonitorFromRect(&screen, MONITOR_DEFAULTTONEAREST);
      MONITORINFO source = {.cbSize = sizeof(source)}, target = {.cbSize = sizeof(target)};
      if (from != to && GetMonitorInfoW(from, &source) && GetMonitorInfoW(to, &target)) {
        OffsetRect(&normal, target.rcWork.left - source.rcWork.left, target.rcWork.top - source.rcWork.top);
        int w = SDL_min(normal.right - normal.left, target.rcWork.right - target.rcWork.left);
        int h = SDL_min(normal.bottom - normal.top, target.rcWork.bottom - target.rcWork.top);
        int x = SDL_clamp(normal.left, target.rcWork.left, target.rcWork.right - w);
        int y = SDL_clamp(normal.top, target.rcWork.top, target.rcWork.bottom - h);
        normal = (RECT){x, y, x + w, y + h};
      }
    }
  }
  return placement_coordinates(visible_screen_bounds(normal), false);
}

/* Without a placement, the first Window and New Window show their Sidebars. A Window for one Project hides it. */
static ShellWindow *create_window(const AnvilShellWindowState *placement, bool show_sidebar) {
  unsigned count = 0;
  for (ShellWindow *item = shell.windows; item; item = item->next) count++;
  if (count >= 64 || (!placement && shell.next_window >= INT32_MAX) || shell.shutting_down) {
    SDL_Log("Shell rejected New Window: Window bound or shutdown");
    return NULL;
  }
  ShellWindow *window = calloc(1, sizeof(*window));
  if (window) window->background = 23 | 23 << 8 | 28 << 16;
  if (!window) return NULL;
  window->id = placement ? placement->id : ++shell.next_window;
  window->sidebar = true;
  window->sidebar_hidden = placement ? placement->sidebar_hidden : count > 0 && !show_sidebar;
  window->sidebar_open = window->sidebar_hidden ? 0.0f : 1.0f;
  if (!shell.sidebar_window_id) shell.sidebar_window_id = window->id;
  window->empty = allocate_project(window);
  if (!window->empty) { free(window); return NULL; }
  window->empty->state = SHELL_DORMANT;
  window->sidebar_client = allocate_project(window);
  if (!window->sidebar_client) { release_project(window->empty); free(window); return NULL; }
  window->sidebar_client->sidebar = true;
  window->sidebar_client->state = SHELL_STARTING;
  window->selected = window->empty;
  window->hovered_control = window->pressed_control = -1;
  window->next = shell.windows;
  shell.windows = window;
  const SDL_DisplayMode *mode = SDL_GetDesktopDisplayMode(SDL_GetPrimaryDisplay());
  int width = mode ? (int)(mode->w * 0.8) : 1280;
  int height = mode ? (int)(mode->h * 0.8) : 800;
  window->window =
      SDL_CreateWindow("Anvil - No Project selected", width, height,
                       SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_HIDDEN);
  if (!window->window || !install_native_frame(window)) {
    SDL_Log("Anvil shell could not create its window: %s", SDL_GetError());
    destroy_window(window);
    return NULL;
  }
  update_scale(window);
  set_window_icon(window);
  if (placement) {
    /* Normal bounds first, while hidden. A maximized Window then keeps them for Restore. */
    WINDOWPLACEMENT saved = {.length = sizeof(saved)};
    GetWindowPlacement(window->hwnd, &saved);
    saved.flags = 0;
    saved.showCmd = SW_HIDE;
    saved.rcNormalPosition = visible_placement(placement);
    if (!SetWindowPlacement(window->hwnd, &saved))
      SDL_Log("Shell could not restore Window bounds: Windows error=%lu", (unsigned long)GetLastError());
    update_scale(window);
  }
  if (!init_d3d11(window)) fail_gpu(window, "initial presentation creation failed", E_FAIL);
  BOOL cloak = TRUE;
  window->revealing = SUCCEEDED(DwmSetWindowAttribute(window->hwnd, DWMWA_CLOAK, &cloak, sizeof(cloak)));
  if (window->revealing) {
    window->reveal_since = SDL_GetTicksNS();
    if (!SetTimer(window->hwnd, SHELL_REVEAL_TIMER, SHELL_REVEAL_MS, NULL))
      SDL_Log("Shell Window reveal timer failed: id=%u", window->id);
  } else SDL_Log("Shell Window cloak failed: id=%u; show it at once", window->id);
  composite_and_present(window);
  SDL_ShowWindow(window->window);
  if (placement && placement->maximized) SDL_MaximizeWindow(window->window);
  if (placement) {
    AnvilShellWindowState actual;
    window_entry(window, &actual);
    SDL_Log("Shell restored Window placement: id=%u saved=%ld,%ld %ldx%ld max=%d actual=%ld,%ld %ldx%ld max=%d "
            "saved_screen=%ld,%ld %ldx%ld actual_screen=%ld,%ld %ldx%ld",
            window->id, (long)placement->x, (long)placement->y, (long)placement->w, (long)placement->h,
            placement->maximized, (long)actual.x, (long)actual.y, (long)actual.w, (long)actual.h, actual.maximized,
            (long)placement->screen_x, (long)placement->screen_y, (long)placement->screen_w, (long)placement->screen_h,
            (long)actual.screen_x, (long)actual.screen_y, (long)actual.screen_w, (long)actual.screen_h);
  }
  window->shown = true;
  window->activated = ++shell.activation;
  windows_changed();
  if (shell.sidebar_process && shell.sidebar_process->connected) {
    window->sidebar_client->connected = true;
    window->sidebar_client->connection = shell.sidebar_process->connection;
    window->sidebar_client->process.dwProcessId = shell.sidebar_process->process.dwProcessId;
    send_configure(window->sidebar_client);
  }
  SDL_Log("Shell empty Window ready: id=%u Sidebar_hidden=%d restored=%d", window->id,
          window->sidebar_hidden, placement != NULL);
  reveal_when_ready(window);
  return window;
}

static BOOL CALLBACK cancel_owned_dialog(HWND hwnd, LPARAM parent) {
  DWORD pid = 0;
  GetWindowThreadProcessId(hwnd, &pid);
  if (pid == GetCurrentProcessId() && GetWindow(hwnd, GW_OWNER) == (HWND)parent)
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
  return TRUE;
}

/* The Window's current App State entry. The path is borrowed from its Selected Project. */
static void window_entry(ShellWindow *window, AnvilShellWindowState *entry) {
  *entry = (AnvilShellWindowState){0};
  WINDOWPLACEMENT placement = {.length = sizeof(placement)};
  GetWindowPlacement(window->hwnd, &placement);
  RECT bounds = placement.rcNormalPosition;
  entry->id = window->id;
  entry->sidebar_hidden = window->sidebar_hidden;
  entry->x = bounds.left;
  entry->y = bounds.top;
  entry->w = bounds.right - bounds.left;
  entry->h = bounds.bottom - bounds.top;
  entry->maximized = placement.showCmd == SW_SHOWMAXIMIZED ||
                     (placement.showCmd == SW_SHOWMINIMIZED && (placement.flags & WPF_RESTORETOMAXIMIZED));
  if (!IsIconic(window->hwnd)) GetWindowRect(window->hwnd, &window->screen_bounds);
  bounds = window->screen_bounds;
  entry->screen_x = bounds.left;
  entry->screen_y = bounds.top;
  entry->screen_w = bounds.right - bounds.left;
  entry->screen_h = bounds.bottom - bounds.top;
  ShellProject *project = window->selected;
  entry->path = project && project != window->empty ? project->project_path : NULL;
}

/* Owns every path, so shutdown can remove runtimes without changing the saved loaded list. */
static bool window_snapshot(ShellWindow *window, AnvilShellWindowState *entry) {
  window_entry(window, entry);
  const char *selected = entry->path;
  entry->path = selected ? _strdup(selected) : NULL;
  if (selected && !entry->path) return false;
  for (ShellProject *project = shell.projects; project; project = project->next) {
    if (project->window_id != window->id || project == window->selected || project->unloading ||
        !project->project_path) continue;
    if (entry->project_count >= ANVIL_SHELL_STATE_MAX_PROJECTS) goto failed;
    char **paths = realloc(entry->projects, (entry->project_count + 1) * sizeof(*paths));
    if (!paths) goto failed;
    entry->projects = paths;
    paths[entry->project_count] = _strdup(project->project_path);
    if (!paths[entry->project_count]) goto failed;
    entry->project_count++;
  }
  return true;
failed:
  anvil_shell_window_state_free(entry);
  return false;
}

/* `final` keeps Windows that are being removed, because the shell is ending with them. */
static bool save_windows(bool final) {
  if (shell.state_timer) {
    KillTimer(shell.service_hwnd, shell.state_timer);
    shell.state_timer = 0;
  }
  if (!shell.state_enabled) return false;
  ShellWindow *order[ANVIL_SHELL_STATE_MAX_WINDOWS];
  AnvilShellWindowState entries[ANVIL_SHELL_STATE_MAX_WINDOWS] = {0};
  bool owned[ANVIL_SHELL_STATE_MAX_WINDOWS] = {0};
  size_t count = 0;
  for (ShellWindow *window = shell.windows; window && count < ANVIL_SHELL_STATE_MAX_WINDOWS; window = window->next)
    if (final || !window->removing) order[count++] = window;
  for (size_t i = 1; i < count; i++)
    for (size_t j = i; j > 0 && order[j]->activated > order[j - 1]->activated; j--) {
      ShellWindow *swap = order[j];
      order[j] = order[j - 1];
      order[j - 1] = swap;
    }
  for (size_t i = 0; i < count; i++) {
    bool ok;
    if (order[i]->closing) {
      ok = order[i]->close_entry_valid;
      if (ok) entries[i] = order[i]->close_entry;
    } else {
      owned[i] = true;
      ok = window_snapshot(order[i], &entries[i]);
    }
    if (!ok) {
      for (size_t j = 0; j <= i; j++) if (owned[j]) anvil_shell_window_state_free(&entries[j]);
      SDL_Log("Shell could not snapshot loaded Projects; keep the previous state file");
      return false;
    }
    if (final) {
      const AnvilShellWindowState *entry = &entries[i];
      SDL_Log("Shell saved Window placement: id=%u normal=%ld,%ld %ldx%ld screen=%ld,%ld %ldx%ld max=%d",
              entry->id, (long)entry->x, (long)entry->y, (long)entry->w, (long)entry->h,
              (long)entry->screen_x, (long)entry->screen_y, (long)entry->screen_w, (long)entry->screen_h,
              entry->maximized);
    }
  }
  /* In Project Sidebar order. Projects that the Sidebar does not list follow, so the bound drops them first.
   * Before the first scan, the saved order stays, after the Projects that this run added. */
  static AnvilShellProjectActivity activity[ANVIL_SHELL_STATE_MAX_PROJECTS];
  size_t activity_count = 0;
  const AnvilSidebarProject *saved_rows[ANVIL_SHELL_STATE_MAX_PROJECTS];
  for (size_t i = 0; i < shell.saved_order_count; i++)
    saved_rows[i] = anvil_sidebar_find(&shell.sidebar, shell.saved_order[i].path);
  for (size_t i = 0; i < shell.sidebar.count && activity_count < SDL_arraysize(activity); i++) {
    const AnvilSidebarProject *row = shell.sidebar.projects[i];
    bool saved = false;
    for (size_t j = 0; j < shell.saved_order_count; j++) saved |= saved_rows[j] == row;
    if (!saved) activity[activity_count++] = (AnvilShellProjectActivity){row->path, row->activity};
  }
  for (size_t i = 0; i < shell.saved_order_count && activity_count < SDL_arraysize(activity); i++) {
    const AnvilShellProjectActivity *saved = &shell.saved_order[i];
    const AnvilSidebarProject *row = saved_rows[i];
    activity[activity_count++] = row ? (AnvilShellProjectActivity){row->path, SDL_max(row->activity, saved->activity)}
                                     : *saved;
  }
  if (!shell.saved_order_count)
    for (size_t i = 0; i < shell.saved_activity_count && activity_count < SDL_arraysize(activity); i++)
      activity[activity_count++] = shell.saved_activity[i];
  AnvilShellState state = {entries, count, activity, activity_count, shell.sidebar_points, shell.next_window,
                           shell.alt_navigation, shell.closed, shell.closed_count};
  size_t size = 0;
  char *data = anvil_shell_state_encode(&state, &size);
  /* Open Windows come first. The oldest closed Windows drop out when the file would exceed its bounds. */
  while (!data && state.closed_count) {
    state.closed_count--;
    data = anvil_shell_state_encode(&state, &size);
  }
  for (size_t i = 0; i < count; i++) if (owned[i]) anvil_shell_window_state_free(&entries[i]);
  if (!data) {
    SDL_Log("Shell Window state exceeds its bounds; keep the previous file");
    return false;
  }
  SDL_Log("Shell Window state queued: Windows=%u final=%d", (unsigned)count, final);
  anvil_shell_state_submit(data, size);
  return true;
}

/* Coalesces placement and selection changes into one write. */
static void windows_changed(void) {
  if (!shell.state_enabled || shell.state_timer) return;
  shell.state_timer = SetTimer(shell.service_hwnd, 0x8006, 500, NULL);
  if (!shell.state_timer) save_windows(false);
}

static bool has_project_argument(int argc, char **argv) {
  bool option_value = false;
  for (int i = 2; i < argc; i++) {
    if (option_value) option_value = false;
    else if (argv[i][0] == '-') option_value = anvil_cli_option_value(argv[i]);
    else return true;
  }
  return false;
}

#define RESTORE_STAGGER_MS 2000
/* Starts restored Projects one at a time, frontmost first. The next one starts when the previous one is ready,
 * has failed, or has used its stagger interval. Native controls never wait for this sequence. */
static void advance_restore(void) {
  ShellProject *next = NULL, *active = NULL;
  for (ShellProject *item = shell.projects; item; item = item->next) {
    if (item->id == shell.restore_active) active = item;
    if (!item->restore_waiting) continue;
    ShellWindow *owner = window_for_id(item->window_id);
    if (!owner || owner->closing || item->failed_close) {
      item->restore_waiting = false;
      continue;
    }
    if (!next || item->restore_rank < next->restore_rank) next = item;
  }
  if (!next) {
    if (shell.restore_timer) KillTimer(shell.service_hwnd, shell.restore_timer);
    shell.restore_timer = 0;
    return;
  }
  if (!shell.restore_timer) shell.restore_timer = SetTimer(shell.service_hwnd, 0x8007, 100, NULL);
  /* Duplicate saved entries resolve to one identity. Start nothing until each restored identity is known. */
  if (initial_resolution_pending()) return;
  if (active && active->state == SHELL_STARTING && !active->runtime_ready &&
      SDL_GetTicks() < shell.restore_active_since + RESTORE_STAGGER_MS &&
      (!active->process.hProcess || WaitForSingleObject(active->process.hProcess, 0) == WAIT_TIMEOUT))
    return;
  if (next->resolving) return;
  next->restore_waiting = false;
  shell.restore_active = next->id;
  shell.restore_active_since = SDL_GetTicks();
  SDL_Log("Shell starts restored Project: Project=%u rank=%d", next->id, next->restore_rank);
  if (!start_project(next, 0, NULL)) fail_connection(next, "Restored Project startup failed");
}

/* A restored Project resolves its identity, then waits for the restore sequence to start or adopt it. */
static ShellProject *restored_project(ShellWindow *window, const char *path, int rank) {
  ShellProject *project = new_project(window);
  if (!project) {
    window_notice(window, "Cannot load Project: out of memory");
    return NULL;
  }
  /* App State keeps the path while its identity resolves. */
  project->project_path = _strdup(path);
  if (!queue_resolution(window, path, 0, NULL, true, false, false, NULL)) {
    SDL_Log("Shell could not resolve a restored Project");
    set_state(project, SHELL_FAILED);
    return project;
  }
  shell.resolvers->project_id = project->id;
  shell.resolvers->restored = true;
  project->resolving = true;
  project->restore_waiting = true;
  project->restore_rank = rank;
  return project;
}

static void adopt_record(ShellProject *project, AnvilAdoptionRecord *record) {
  if (!project) return;
  project->adopt_pid = record->pid;
  project->adopt_created = record->created;
  record->pid = 0;
}

/* Restores saved Windows back to front, so the frontmost Window opens last. Each adoptable Project returns to
 * its saved Window, or to the frontmost Window when that Window was not saved. Returns the Window count. */
static size_t restore_windows(AnvilShellState *saved, AnvilAdoptionRecord *adoptable, size_t adoptable_count) {
  size_t restored = 0;
  int rank = (int)saved->count;
  ShellWindow *front = NULL;
  for (size_t i = saved->count; i-- > 0;) {
    AnvilShellWindowState *entry = &saved->windows[i];
    ShellWindow *window = create_window(entry, false);
    if (!window) continue;
    restored++;
    front = window;
    for (size_t j = 0; j <= entry->project_count; j++) {
      const char *path = j == 0 ? entry->path : entry->projects[j - 1];
      if (!path) continue;
      ShellProject *project = restored_project(window, path, j == 0 ? (int)i : rank++);
      if (project && j == 0) select_project(project, false);
      for (size_t k = 0; project && k < adoptable_count; k++)
        if (adoptable[k].pid && adoptable[k].window_id == entry->id && !strcmp(adoptable[k].path, path)) {
          adopt_record(project, &adoptable[k]);
          break;
        }
    }
    for (size_t j = 0; j < adoptable_count; j++)
      if (adoptable[j].pid && adoptable[j].window_id == entry->id)
        adopt_record(restored_project(window, adoptable[j].path, rank++), &adoptable[j]);
  }
  for (size_t j = 0; j < adoptable_count; j++) {
    if (!adoptable[j].pid) continue;
    if (!front && (front = create_window(NULL, false))) restored++;
    if (!front) break;
    ShellProject *project = restored_project(front, adoptable[j].path, rank++);
    if (project && front->selected == front->empty) select_project(project, false);
    adopt_record(project, &adoptable[j]);
  }
  SDL_Log("Shell restored %u Windows from %u saved Windows and %u adoptable Projects", (unsigned)restored,
          (unsigned)saved->count, (unsigned)adoptable_count);
  return restored;
}

/* Saves every Window first, so the next start restores them all. A Cancel stops at the Window that asked. */
static void close_all_windows(bool restart) {
  if (shell.closing_all || shell.updating || shell.shutting_down) return;
  if (!save_windows(true) && restart) {
    ShellWindow *window = last_window();
    if (window) window_notice(window, "Cannot save Window state for restart");
    return;
  }
  shell.closing_all_saves = shell.state_enabled;
  shell.state_enabled = false;
  shell.closing_all = true;
  shell.restarting_all = restart;
  shell.close_all_choice = ANVIL_SURFACE_TERMINAL_QUIT_ASK_ALL;
  SDL_Log("Shell %s All Windows begin", restart ? "Restart" : "Close");
  advance_close_all();
}

/* Closes the front Window after every Project of the previous Window has decided. */
static void advance_close_all(void) {
  if (!shell.closing_all) return;
  for (ShellWindow *item = shell.windows; item; item = item->next)
    if (item->closing && !item->close_settled) return;
  ShellWindow *window = last_window();
  if (!window) return;
  SDL_Log("Shell %s All Windows closes Window=%u", shell.restarting_all ? "Restart" : "Close", window->id);
  begin_window_close(window);
  request_close(window->selected);
}

/* The reopened Window keeps its ID, so it keeps its saved Sidebar folds. A Project that another Window shows now
 * stays there. */
static void reopen_closed_window(ShellWindow *requester) {
  if (shell.closing_all || shell.updating || shell.shutting_down) return;
  if (!shell.closed_count) {
    window_notice(requester, "No closed Window");
    return;
  }
  AnvilShellWindowState entry = shell.closed[0];
  memmove(shell.closed, shell.closed + 1, --shell.closed_count * sizeof(*shell.closed));
  ShellWindow *window = create_window(&entry, false);
  if (window) {
    SDL_Log("Shell reopened closed Window: id=%u Projects=%u", window->id,
            (unsigned)(entry.project_count + (entry.path != NULL)));
    int rank = 0;
    for (size_t i = 0; i <= entry.project_count; i++) {
      const char *path = i == 0 ? entry.path : entry.projects[i - 1];
      if (!path) continue;
      ShellProject *project = restored_project(window, path, rank++);
      if (project && i == 0) select_project(project, false);
    }
    windows_changed();
  } else window_notice(requester, "Cannot create a Window");
  anvil_shell_window_state_free(&entry);
}

static bool destroy_window(ShellWindow *window) {
  if (!window->removing) {
    window->removing = true;
    begin_window_close(window);
    if (window->window) SDL_HideWindow(window->window);
    window->shown = false;
  }
  /* SDL dialogs read their SDL_Window on their own thread. Cancel their native
   * UI, then retain the SDL_Window until their callbacks no longer need it. */
  if (!shell.shutting_down) {
    bool pending = false;
    for (ShellPicker *picker = shell.pickers; picker; picker = picker->next)
      pending |= picker->window_id == window->id && !picker->probe;
    for (ShellProject *project = shell.retiring; project; project = project->next)
      pending |= project->window_id == window->id;
    if (pending) {
      EnumWindows(cancel_owned_dialog, (LPARAM)window->hwnd);
      if (!shell.retire_timer) shell.retire_timer = SetTimer(shell.service_hwnd, 0x8001, 100, NULL);
      return false;
    }
  }
  SDL_Log("Shell removes Window: id=%u", window->id);
  /* The last Window's Close ends the shell. App State keeps that Window for the next launch. */
  bool last = shell.windows == window && !window->next;
  if (last) save_windows(true);
  if (window->sidebar_client && shell.sidebar_process) {
    shell_send(shell.sidebar_process, ANVIL_SURFACE_MSG_SIDEBAR_REMOVE, &window->id, sizeof(window->id), NULL, 0);
    if (shell.sidebar_window_id == window->id) {
      ShellWindow *next = shell.windows;
      while (next && (next == window || next->closing)) next = next->next;
      shell.sidebar_window_id = next ? next->id : 0;
      shell.sidebar_process->window_id = shell.sidebar_window_id;
    }
  }
  cancel_input(window);
  release_d3d11(window);
  if (window->ui_dc) {
    SelectObject(window->ui_dc, window->ui_old_bitmap);
    DeleteObject(window->ui_bitmap);
    DeleteDC(window->ui_dc);
  }
  if (window->hwnd && GetPropW(window->hwnd, L"AnvilShellWindow") == window) {
    RemovePropW(window->hwnd, L"AnvilShellWindow");
    if (window->sdl_wndproc) SetWindowLongPtrW(window->hwnd, GWLP_WNDPROC, (LONG_PTR)window->sdl_wndproc);
  }
  if (window->window) SDL_DestroyWindow(window->window);
  ShellWindow **link = &shell.windows;
  while (*link != window) link = &(*link)->next;
  *link = window->next;
  release_project(window->empty);
  release_project(window->sidebar_client);
  /* A Window that held a Project can reopen. App State keeps the last Window as an open Window instead. */
  if (!last && window->close_entry_valid && (window->close_entry.path || window->close_entry.project_count)) {
    if (shell.closed_count == ANVIL_SHELL_STATE_MAX_CLOSED)
      anvil_shell_window_state_free(&shell.closed[--shell.closed_count]);
    memmove(shell.closed + 1, shell.closed, shell.closed_count * sizeof(*shell.closed));
    shell.closed[0] = window->close_entry;
    shell.closed_count++;
    window->close_entry = (AnvilShellWindowState){0};
    SDL_Log("Shell remembers closed Window: id=%u closed=%u", window->id, (unsigned)shell.closed_count);
  }
  anvil_shell_window_state_free(&window->close_entry);
  free(window);
  if (!last) windows_changed();
  return true;
}

/* The Scratch Project holds files and Terminals that belong to no other Project. Its folder holds no work. */
static void init_scratch(const wchar_t *userdir) {
  static wchar_t folder[32768 + 16];
  if (_snwprintf(folder, SDL_arraysize(folder), L"%ls\\scratch", userdir) <= 0) return;
  if (!CreateDirectoryW(folder, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) {
    SDL_Log("Shell could not make the Scratch folder: Windows error=%lu", GetLastError());
    return;
  }
  char *path = utf8_path(folder);
  wchar_t *identity = path ? canonical_project_identity(path) : NULL;
  free(path);
  shell.scratch_path = identity ? utf8_path(identity) : NULL;
  free(identity);
  SDL_Log("Shell Scratch Project: %s", shell.scratch_path ? shell.scratch_path : "unavailable");
}

/* Process creation can block, so a thread starts the Machine server (`core.serve`). `--owner` ends it with
   this shell. When another server already runs for this user folder, the new server waits for it to end. */
static int SDLCALL machine_server_thread(void *data) {
  (void)data;
  static wchar_t exe[MAX_PATH * 4], line[MAX_PATH * 4 + 64];
  DWORD length = GetModuleFileNameW(NULL, exe, (DWORD)SDL_arraysize(exe));
  if (!length || length >= SDL_arraysize(exe) ||
      _snwprintf(line, SDL_arraysize(line), L"\"%ls\" serve --owner %lu", exe, GetCurrentProcessId()) <= 0) {
    SDL_Log("Shell could not start the Machine server: no executable path");
    return 0;
  }
  STARTUPINFOW startup = {.cb = sizeof(startup)};
  PROCESS_INFORMATION process;
  if (!CreateProcessW(exe, line, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &startup, &process)) {
    SDL_Log("Shell could not start the Machine server: Windows error=%lu", GetLastError());
    return 0;
  }
  SDL_Log("Shell started the Machine server: pid=%lu", (unsigned long)process.dwProcessId);
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  return 0;
}

static void start_machine_server(void) {
  SDL_Thread *thread = SDL_CreateThread(machine_server_thread, "anvil-machine-server", NULL);
  if (thread) SDL_DetachThread(thread);
  else SDL_Log("Shell could not start the Machine server: SDL=%s", SDL_GetError());
}

SDL_AppResult anvil_shell_init(void **appstate, int argc, char **argv) {
  *appstate = &shell;
  anvil_surface_log_init("shell");
  /* Another shell for this executable and user directory takes the launch. This process then ends. */
  AnvilShellLaunchResult launch = anvil_shell_launch_own_or_forward(argc, argv);
  if (launch == ANVIL_SHELL_LAUNCH_FORWARDED) shell_exit(0);
  if (launch == ANVIL_SHELL_LAUNCH_FAILED) {
    fprintf(stderr, "Anvil: the running Anvil did not accept this launch. Try again.\n");
    shell_exit(1);
  }
  if (argc == 3 && !strcmp(argv[2], "--prepare-update")) {
    anvil_shell_launch_stop();
    shell_exit(0); /* There is no running shell to prepare. */
  }
  anvil_latency_probe_init("shell");

  SDL_SetAppMetadata("Anvil", ANVIL_PROJECT_VERSION_STR, "io.github.dcostap.Anvil");
  SDL_SetHint(SDL_HINT_MAIN_CALLBACK_RATE, "waitevent");
  SDL_SetHint(SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0");
  SDL_SetHint(SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1");
  /* Capture belongs to the shell's routed target, not SDL's button queue. */
  SDL_SetHint(SDL_HINT_MOUSE_AUTO_CAPTURE, "0");
  SDL_SetHint(SDL_HINT_IME_IMPLEMENTED_UI, "composition");
  SDL_SetHint("SDL_MOUSE_DOUBLE_CLICK_RADIUS", "4");
  if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS)) {
    SDL_Log("Anvil shell could not initialize SDL: %s", SDL_GetError());
    return SDL_APP_FAILURE;
  }
  SDL_SetEventEnabled(SDL_EVENT_DROP_FILE, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_TEXT, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_BEGIN, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_POSITION, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_COMPLETE, true);

  shell.event_type = SDL_RegisterEvents(1);
  if (!shell.event_type)
    return SDL_APP_FAILURE;

  WNDCLASSW services = {.lpfnWndProc = shell_service_wndproc,
                         .hInstance = GetModuleHandleW(NULL), .lpszClassName = L"AnvilShellServices"};
  if (!RegisterClassW(&services)) return SDL_APP_FAILURE;
  shell.service_hwnd = CreateWindowExW(0, services.lpszClassName, L"", 0, 0, 0, 0, 0,
                                      HWND_MESSAGE, NULL, services.hInstance, NULL);
  if (!shell.service_hwnd) return SDL_APP_FAILURE;
  SDL_Log("Shell service notifications hwnd=%p", (void *)shell.service_hwnd);
  const wchar_t *userdir = anvil_shell_launch_user_directory();
  static wchar_t state_file[32768 + 64];
  AnvilShellState saved = {0};
  if (userdir && _snwprintf(state_file, SDL_arraysize(state_file), L"%ls\\%ls", userdir,
                            ANVIL_SHELL_STATE_FILE) > 0) {
    if (!anvil_shell_state_load(state_file, &saved))
      SDL_Log("Shell Window state %s; start one Window",
              GetFileAttributesW(state_file) == INVALID_FILE_ATTRIBUTES ? "is absent" : "is invalid or too large");
    shell.state_enabled = anvil_shell_state_writer_start(state_file);
    if (!shell.state_enabled) SDL_Log("Shell Window state writer unavailable; Windows will not be restored");
  } else SDL_Log("Shell user directory unavailable; Windows will not be restored");
  if (userdir) init_scratch(userdir);
  if (userdir) start_machine_server();
  shell.next_window = saved.last_window_id;
  shell.sidebar_points = saved.sidebar_points
                             ? SDL_clamp(saved.sidebar_points, SHELL_SIDEBAR_MIN_POINTS, SHELL_SIDEBAR_MAX_POINTS)
                             : SHELL_SIDEBAR_POINTS;
  SDL_Log("Shell Sidebar width: points=%d", shell.sidebar_points);
  shell.alt_navigation = saved.alt_navigation;
  SDL_Log("Shell Alt Navigation: %s", shell.alt_navigation ? "on" : "off");
  /* Projects from a shell that ended wait for this one. */
  static AnvilAdoptionRecord adoptable[ANVIL_ADOPTION_MAX_RECORDS];
  size_t adoptable_count = userdir ? anvil_adoption_scan(adoptable, SDL_arraysize(adoptable)) : 0;
  /* The state file keeps the paths; the shell keeps them until the Project Sidebar lists their Projects. */
  for (size_t i = 0; i < saved.project_count && i < SDL_arraysize(shell.saved_activity); i++) {
    char *copy = strdup(saved.projects[i].path);
    if (copy) shell.saved_order[shell.saved_order_count++] = (AnvilShellProjectActivity){copy, saved.projects[i].activity};
    shell.saved_activity[shell.saved_activity_count++] = saved.projects[i];
    saved.projects[i].path = NULL;
  }
  SDL_Log("Shell Project activity loaded: Projects=%u", (unsigned)shell.saved_activity_count);
  for (size_t i = 0; i < saved.closed_count; i++) {
    shell.closed[shell.closed_count++] = saved.closed[i];
    saved.closed[i] = (AnvilShellWindowState){0};
  }
  size_t restored = saved.count || adoptable_count ? restore_windows(&saved, adoptable, adoptable_count) : 0;
  anvil_shell_state_free(&saved);
  for (size_t i = 0; i < adoptable_count; i++) anvil_adoption_free(&adoptable[i]);
  if (restored) {
    /* The Sidebar does not wait for a Project. A restore can have only empty Windows. */
    start_sidebar();
    /* A Project argument after a restore acts like an external launch. */
    if (has_project_argument(argc, argv) &&
        !queue_resolution(NULL, NULL, argc, argv, false, false, true, NULL))
      SDL_Log("Shell could not open the launch's Project after restore");
    if (!anvil_shell_launch_start(notify_external))
      SDL_Log("Shell launch server unavailable; later launches cannot reach this shell");
    return SDL_APP_CONTINUE;
  }
  ShellWindow *window = create_window(NULL, false);
  if (!window) return SDL_APP_FAILURE;
  start_sidebar();
  ShellProject *project = new_project(window);
  if (!project) return SDL_APP_FAILURE;
  select_project(project, false);
  if (!queue_resolution(window, NULL, argc, argv, true, false, false, NULL)) {
    SDL_Log("Anvil shell could not resolve its initial Project");
    set_state(project, SHELL_FAILED);
  } else project->resolving = true;
  if (!anvil_shell_launch_start(notify_external))
    SDL_Log("Shell launch server unavailable; later launches cannot reach this shell");
  return SDL_APP_CONTINUE;
}

SDL_AppResult anvil_shell_iterate(void *appstate) {
  (void)appstate;
  anvil_timing_note("shell-step-begin", 0, 0, 0);
  check_picker_failures();
  for (ShellWindow *window = shell.windows; window; window = window->next) check_gpu_failure(window);
  finish_resolutions();
  advance_restore();
  service_sidebar();
  if (shell.sidebar_process) {
    finish_launch(shell.sidebar_process);
    check_transport_failure(shell.sidebar_process);
    for (ShellWindow *window = shell.windows; window; window = window->next)
      if (window->sidebar_presentation.busy) handle_sidebar_frame(window);
    schedule_sidebar_restart();
  }
  for (ShellProject *item = shell.projects; item; item = item->next) {
    finish_launch(item);
    check_transport_failure(item);
    if ((Uint32)SDL_GetAtomicInt(&item->dialog_failure) == item->connection && item->connected)
      fail_connection(item, "native dialog result notification failed");
  }
  for (ShellProject *item = shell.projects, *next; item; item = next) {
    next = item->next;
    ShellWindow *owner = window_for_id(item->window_id);
    if ((item->unloading || (owner && owner->closing)) && item->failed_close && !item->resolving &&
        (!item->launch || item->launch->taken) &&
        (!item->process.hProcess ||
         WaitForSingleObject(item->process.hProcess, 0) == WAIT_OBJECT_0)) {
      if (!item->identity || !item->project_path) {
        retire_failed_placeholder(item);
        continue;
      }
      if (!item->unloading) begin_unload(item);
      if (item->unloading) complete_unload(item);
    }
  }
  drain_retired_projects();
  notify_sidebar_changes();
  for (ShellWindow *window = shell.windows, *following; window; window = following) {
    following = window->next;
    ShellProject *project = window->selected;
    if (window->frame_busy) handle_frame(window);
    if (!window->closing) continue;
    if (!project->id) project->failed_close = true;
    if (!project->failed_close && !project->exit_announced) {
      if (!project->close_requested_ns) request_close(project);
      continue;
    }
    if (project->resolving || (project->launch && !project->launch->taken)) continue;
    ShellProject *next = NULL;
    for (ShellProject *item = shell.projects; item; item = item->next)
      if (item->window_id == window->id && item != project && !item->failed_close && !item->exit_announced &&
          ((item->launch && !item->launch->taken) || (item->process.hProcess &&
           WaitForSingleObject(item->process.hProcess, 0) == WAIT_TIMEOUT))) {
        next = item; break;
      }
    if (next) { select_project(next, false); request_close(next); continue; }
    /* Every Project finished its saves and Close choices. Keep ownership until process exit,
     * but do not keep the Window visible for Lua and renderer destruction. */
    window->close_settled = true;
    if (window->shown) {
      SDL_HideWindow(window->window);
      window->shown = false;
      window->revealing = false;
      SDL_Log("Shell Window hidden after Close: Window=%u elapsed_ms=%.3f; cleanup pending",
              window->id, (SDL_GetTicksNS() - window->close_started_ns) / 1000000.0);
    }
    bool assigned = false;
    for (ShellProject *item = shell.projects; item; item = item->next)
      assigned |= item->window_id == window->id;
    if (assigned) continue;
    destroy_window(window);
  }
  advance_close_all();
  /* Copy all queued surface updates before waiting for a refresh. Each Window gets one frame presentation
   * per iteration, so SDL can return to Windows input instead of presenting each incoming frame notice. */
  for (ShellWindow *window = shell.windows; window; window = window->next) {
    if (window->sidebar_sliding) slide_sidebar(window);
    if (window->frame_present_pending) {
      composite_and_present(window);
      reveal_when_ready(window);
    }
    if (window->sidebar_sliding || (window->shown && peek_animating(window))) continue_slide(window);
    if (anvil_latency_probe_enabled()) note_latency_probe_shown(window);
  }
  anvil_timing_note("shell-step-end", 0, 0, 0);
  return shell.windows ? SDL_APP_CONTINUE : SDL_APP_SUCCESS;
}

static void relaunch_shell(void) {
  wchar_t exe[MAX_PATH * 4], line[MAX_PATH * 4 + 4];
  DWORD length = GetModuleFileNameW(NULL, exe, (DWORD)SDL_arraysize(exe));
  STARTUPINFOW startup = {.cb = sizeof(startup)};
  PROCESS_INFORMATION process;
  /* No Project argument: restore the saved Windows and their Selected Projects. */
  if (length && length < SDL_arraysize(exe) && swprintf(line, SDL_arraysize(line), L"\"%ls\"", exe) > 0 &&
      CreateProcessW(exe, line, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &startup, &process)) {
    SDL_Log("Shell relaunched Anvil: pid=%lu", process.dwProcessId);
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
  } else {
    SDL_Log("Shell could not relaunch Anvil: Windows error=%lu", GetLastError());
    SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, "Anvil", "Cannot restart Anvil. Start Anvil again.", NULL);
  }
}

void anvil_shell_quit(void *appstate, SDL_AppResult result) {
  shell.shutting_down = true;
  if (shell.windows) save_windows(true);
  shell.state_enabled = false;
  anvil_shell_state_writer_stop(1000);
  /* Release launch ownership after the state writer has had time to finish. */
  anvil_shell_launch_stop();
  if (shell.restarting_all && !shell.windows && result == SDL_APP_SUCCESS) relaunch_shell();
  (void)appstate;
  (void)result;
  /* Project loss detection owns save/detach and its deadline. Never kill it with a shell job. */
  Uint64 deadline = SDL_GetTicks() + 1000;
  if (!anvil_sidebar_watch_stop(shell.sidebar_watch, deadline)) {
    SDL_Log("Sidebar registry watcher shutdown deadline expired; exit this shell only");
    shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
  }
  shell.sidebar_watch = NULL;
  if (shell.sidebar_restart_timer) KillTimer(shell.service_hwnd, shell.sidebar_restart_timer);
  shell.sidebar_restart_timer = 0;
  if (shell.sidebar_healthy_timer) KillTimer(shell.service_hwnd, shell.sidebar_healthy_timer);
  shell.sidebar_healthy_timer = 0;
  if (shell.sidebar_process) {
    ShellProject *project = shell.sidebar_process;
    if (project->connected)
      shell_send(project, ANVIL_SURFACE_MSG_CLOSE, NULL, 0, NULL, 0);
    if (project->process.hProcess &&
        WaitForSingleObject(project->process.hProcess, 0) == WAIT_TIMEOUT) {
      SDL_Log("Shell ends its disposable Sidebar frontend; Projects and Terminal Sessions stay "
              "independent");
      anvil_process_terminate(project->process.hProcess, 0);
    }
    if (project->startup_timer)
      KillTimer(shell.service_hwnd, project->startup_timer);
    if (!stop_transport(project, deadline)) {
      SDL_Log("Shell Sidebar shutdown deadline expired; exit this shell only");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
    release_project(project);
    shell.sidebar_process = NULL;
  }
  if (shell.sidebar_timer)
    KillTimer(shell.service_hwnd, shell.sidebar_timer);
  if (shell.sidebar_scan && !anvil_sidebar_scan_stop(shell.sidebar_scan, deadline)) {
    SDL_Log("Shell Sidebar worker shutdown deadline expired; exit this shell only");
    shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
  }
  if (shell.sidebar_scan)
    anvil_sidebar_scan_free(shell.sidebar_scan);
  anvil_sidebar_destroy(&shell.sidebar);
  free(shell.sidebar_userdir);
  free(shell.sidebar_recents);
  free(shell.scratch_path);
  for (ProjectResolve *job = shell.resolvers; job; job = job->next) {
    while (!SDL_GetAtomicInt(&job->done)) {
      if (SDL_GetTicks() >= deadline) {
        SDL_Log("Shell identity shutdown deadline expired; exit this shell only");
        shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
      }
      SDL_Delay(1);
    }
    SDL_WaitThread(job->thread, NULL);
  }
  for (ShellProject *project = shell.projects; project; project = project->next) {
    stop_close_timer(project);
    ShellWindow *window = window_for_id(project->window_id);
    if (project->startup_timer && window)
      KillTimer(window->hwnd, project->startup_timer);
    if (!stop_transport(project, deadline)) {
      SDL_Log("Shell transport shutdown deadline expired; exit this shell only");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
  }
  for (ShellProject *project = shell.retiring; project; project = project->next) {
    if (!stop_transport(project, deadline)) {
      SDL_Log("Shell retired transport shutdown deadline expired; exit this shell only");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
  }
  for (ShellPicker *picker = shell.pickers; picker; picker = picker->next)
    if (!picker->probe) {
      SDL_Log("Shell exits with a cancelled native picker; retain its callback storage until process exit");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
  for (ShellProject *project = shell.retiring; project; project = project->next)
    if (SDL_GetAtomicInt(&project->references) > 1) {
      SDL_Log("Shell exits with retained native callback storage; do not free its SDL_Window");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
  for (ShellProject *project = shell.projects; project; project = project->next)
    if (SDL_GetAtomicInt(&project->references) > 1) {
      SDL_Log("Shell exits with retained native callback storage; do not free its SDL_Window");
      shell_exit(result == SDL_APP_FAILURE ? 1 : 0);
    }
  while (shell.windows) destroy_window(shell.windows);
  if (shell.service_hwnd) DestroyWindow(shell.service_hwnd);
}

#else

SDL_AppResult anvil_shell_init(void **appstate, int argc, char **argv) {
  (void)appstate; (void)argc; (void)argv;
  SDL_Log("The Anvil shell is only available on Windows.");
  return SDL_APP_FAILURE;
}
SDL_AppResult anvil_shell_event(void *appstate, SDL_Event *event) {
  (void)appstate; (void)event;
  return SDL_APP_FAILURE;
}
SDL_AppResult anvil_shell_iterate(void *appstate) {
  (void)appstate;
  return SDL_APP_FAILURE;
}
void anvil_shell_quit(void *appstate, SDL_AppResult result) {
  (void)appstate; (void)result;
}

#endif
