#define SDL_MAIN_USE_CALLBACKS
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <string.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
#include "api/api.h"
#include "system_events.h"
#include "renderer.h"
#include "custom_events.h"
#include "resize_diagnostics.h"
#include "memory_stats.h"
#include "api/memory_stats.h"
#include "treesitter/memory.h"
#include "shutdown_diagnostics.h"
#include "win32_single_instance.h"
#include "anvil_shell.h"
#include "terminal_host.h"
#include "session_end.h"
#ifdef _WIN32
#include "process_exit.h"
#endif
#include "api/terminal_native.h"
#include "hosted_surface.h"
#include "d3d11_backend.h"
#include "launch_mode.h"
#include "input_latency_probe.h"
#include "surface_protocol.h"
#include "treesitter/service.h"
#ifdef ANVIL_EMBEDDED_RUNTIME
  #include "embedded_runtime.h"
#endif

#ifdef _WIN32
  #include <windows.h>
#elif defined(__linux__) || defined(__serenity__)
  #include <unistd.h>
#elif defined(SDL_PLATFORM_APPLE)
  #include <mach-o/dyld.h>
#elif defined(__FreeBSD__)
  #include <sys/sysctl.h>
#endif

static void get_exe_filename(char *buf, int sz) {
#if _WIN32
  int len;
  wchar_t *buf_w = SDL_malloc(sizeof(wchar_t) * sz);
  if (buf_w) {
    len = GetModuleFileNameW(NULL, buf_w, sz - 1);
    buf_w[len] = L'\0';
    // if the conversion failed we'll empty the string
    if (!WideCharToMultiByte(CP_UTF8, 0, buf_w, -1, buf, sz, NULL, NULL))
      buf[0] = '\0';
    SDL_free(buf_w);
  } else {
    buf[0] = '\0';
  }
#elif __linux__ || __serenity__
  char path[] = "/proc/self/exe";
  ssize_t len = readlink(path, buf, sz - 1);
  if (len > 0)
    buf[len] = '\0';
#elif SDL_PLATFORM_APPLE
  /* use realpath to resolve a symlink if the process was launched from one.
  ** This happens when Homebrew installs a cack and creates a symlink in
  ** /usr/loca/bin for launching the executable from the command line. */
  unsigned size = sz;
  char exepath[size];
  _NSGetExecutablePath(exepath, &size);
  realpath(exepath, buf);
#elif __FreeBSD__
  size_t len = sz;
  const int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1 };
  sysctl(mib, 4, buf, &len, NULL, 0);
#else
  *buf = 0;
#endif
}

#ifdef _WIN32
#define ANVIL_OS_HOME "USERPROFILE"
#define ANVIL_PATHSEP_PATTERN "\\\\"
#define ANVIL_NONPATHSEP_PATTERN "[^\\\\]+"
#else
#define ANVIL_OS_HOME "HOME"
#define ANVIL_PATHSEP_PATTERN "/"
#define ANVIL_NONPATHSEP_PATTERN "[^/]+"
#endif

#ifdef SDL_PLATFORM_APPLE
void enable_momentum_scroll();
#ifdef MACOS_USE_BUNDLE
void set_macos_bundle_resources(lua_State *L);
#endif
#endif

#ifndef ANVIL_ARCH_TUPLE
  // https://learn.microsoft.com/en-us/cpp/preprocessor/predefined-macros?view=msvc-140
  #if defined(__x86_64__) || defined(_M_AMD64) || defined(__MINGW64__)
    #define ARCH_PROCESSOR "x86_64"
  #elif defined(__i386__) || defined(_M_IX86) || defined(__MINGW32__)
    #define ARCH_PROCESSOR "x86"
  #elif defined(__aarch64__) || defined(_M_ARM64) || defined (_M_ARM64EC)
    #define ARCH_PROCESSOR "aarch64"
  #elif defined(__arm__) || defined(_M_ARM)
    #define ARCH_PROCESSOR "arm"
  #endif

  #if _WIN32
    #define ARCH_PLATFORM "windows"
  #elif __linux__
    #define ARCH_PLATFORM "linux"
  #elif __FreeBSD__
    #define ARCH_PLATFORM "freebsd"
  #elif SDL_PLATFORM_APPLE
    #define ARCH_PLATFORM "darwin"
  #elif __serenity__
    #define ARCH_PLATFORM "serenity"
  #else
  #endif

  #if !defined(ARCH_PROCESSOR) || !defined(ARCH_PLATFORM)
    #error "Please define -DANVIL_ARCH_TUPLE."
  #endif

  #define ANVIL_ARCH_TUPLE ARCH_PROCESSOR "-" ARCH_PLATFORM
#endif

#ifdef LUA_JIT
  #define ANVIL_LUAJIT "true"
#else
  #define ANVIL_LUAJIT "false"
#endif

/* Application state shared across SDL3 callbacks. */
typedef struct {
  lua_State *L;
  int        argc;
  char     **argv;
  int        has_restarted;
  int        core_run_step_ref;
  bool       in_run_step;
  bool       live_resize;
  Uint64     last_resize_step_ns;
  uint64_t   resize_request_count;
  uint64_t   resize_request_throttled;
  uint64_t   resize_request_reentrant;
  uint64_t   resize_request_same_size;
  bool       pending_resize_frame;
  bool       running_lua_tests;
  bool       serve;
  SDL_Window *pending_resize_window;
  char       pending_resize_reason[64];
  Uint32     last_rendered_resize_window_id;
  int        last_rendered_resize_pixel_w;
  int        last_rendered_resize_pixel_h;
} AppState;

static AppState *live_resize_app = NULL;
static bool renderer_initialized = false;
static bool custom_events_initialized = false;
#ifdef ANVIL_EMBEDDED_RUNTIME
static char embedded_datadir[4096] = "";
#endif

static void log_resize_request(AppState *app, const char *reason, const char *action,
                               Uint64 since_last_ns, double run_ms) {
  anvil_resize_diag_log(&(AnvilResizeDiagEvent){
    .category = "resize_request",
    .name = action,
    .reason = reason,
    .live_resize = app ? app->live_resize : anvil_resize_diag_live_resize(),
    .in_run_step = app ? app->in_run_step : false,
    .queue_depth = system_pending_event_count(),
    .count_a = app ? (int)app->resize_request_count : 0,
    .count_b = (int)(since_last_ns / 1000000ull),
    .ms_a = run_ms
  });
}

void anvil_set_live_resize(bool live_resize) {
  AppState *app = live_resize_app;
  if (app) app->live_resize = live_resize;
  anvil_resize_diag_set_live_resize(live_resize);
}

static void get_window_pixel_size(SDL_Window *window, int *pixel_w, int *pixel_h) {
  if (pixel_w) *pixel_w = 0;
  if (pixel_h) *pixel_h = 0;
  if (!window) return;
  SDL_GetWindowSizeInPixels(window, pixel_w, pixel_h);
}

static double window_refresh_rate(SDL_Window *window) {
  if (!window) return 0.0;
  SDL_DisplayID display = SDL_GetDisplayForWindow(window);
  if (!display) return 0.0;
  const SDL_DisplayMode *mode = SDL_GetCurrentDisplayMode(display);
  if (mode && mode->refresh_rate > 0) return mode->refresh_rate;
  mode = SDL_GetDesktopDisplayMode(display);
  if (mode && mode->refresh_rate > 0) return mode->refresh_rate;
  return 0.0;
}

static Uint64 resize_min_interval_ns(AppState *app, SDL_Window *window) {
  if (app && app->live_resize) return 0;
  double hz = window_refresh_rate(window);
  if (hz < 30.0 || hz > 1000.0) hz = 120.0;
  return (Uint64)((double)SDL_NS_PER_SECOND / hz);
}

static bool resize_reason_allows_same_size(const char *reason) {
  if (!reason) return false;
  return strcmp(reason, "wm_paint") == 0 ||
         strcmp(reason, "wm_paint_owned") == 0 ||
         strcmp(reason, "wm_size_owned") == 0 ||
         strcmp(reason, "sdl_exposed") == 0 ||
         strcmp(reason, "sdl_focus_gained") == 0 ||
         strcmp(reason, "sdl_restored") == 0 ||
         strcmp(reason, "exit_sizemove") == 0 ||
         strcmp(reason, "reentrant_final") == 0;
}

static bool resize_reason_bypasses_throttle(const char *reason) {
  if (!reason) return false;
  return strcmp(reason, "exit_sizemove") == 0 ||
         strcmp(reason, "reentrant_final") == 0;
}

static void set_pending_resize_frame(AppState *app, SDL_Window *window, const char *reason) {
  if (!app) return;
  app->pending_resize_frame = true;
  app->pending_resize_window = window;
  SDL_strlcpy(app->pending_resize_reason, reason ? reason : "pending", sizeof(app->pending_resize_reason));
}

/* Lua init-code: loads and starts the core.  core.run() is now non-blocking
 * (it only sets up the run-loop state); SDL_AppIterate drives the loop by
 * calling core.run_step() on every frame. */
static const char *init_code =
  "core = false\n"
  "local os_exit = os.exit\n"
  "os.exit = function(code, close)\n"
  "  os_exit(code, close == nil and true or close)\n"
  "end\n"
  "return xpcall(function()\n"
  "  local match = require('utf8extra').match\n"
  "  HOME = os.getenv('" ANVIL_OS_HOME "')\n"
  "  LUAJIT = " ANVIL_LUAJIT "\n"
  "  local exedir = match(EXEFILE, '^(.*)" ANVIL_PATHSEP_PATTERN ANVIL_NONPATHSEP_PATTERN "$')\n"
  "  local prefix = os.getenv('ANVIL_PREFIX') or match(exedir, '^(.*)" ANVIL_PATHSEP_PATTERN "bin$')\n"
  "  dofile((EMBEDDED_DATADIR or MACOS_RESOURCES or (prefix and prefix .. '/share/anvil' or exedir .. '/data')) .. '/core/start.lua')\n"
  "  core = require(system.is_sidebar_surface() and 'core.sidebar_app' or ARGS[2] == 'serve' and 'core.serve'\n"
  "    or ARGS[2] == 'machine' and 'core.machine_cli'\n"
  "    or os.getenv('ANVIL_RUNTIME') or 'core')\n"
  "  core.init()\n"
  "  core.run()\n"
  "end, function(err)\n"
  "  local error_path = 'error.txt'\n"
  "  io.stdout:write('Error: '..tostring(err)..'\\n')\n"
  "  io.stdout:write(debug.traceback('', 2)..'\\n')\n"
  "  if core and core.on_error then\n"
  "    error_path = USERDIR .. PATHSEP .. error_path\n"
  "    pcall(core.on_error, err)\n"
  "  else\n"
  "    local fp = io.open(error_path, 'wb')\n"
  "    fp:write('Error: ' .. tostring(err) .. '\\n')\n"
  "    fp:write(debug.traceback('', 2)..'\\n')\n"
  "    fp:close()\n"
  "    error_path = system.absolute_path(error_path)\n"
  "  end\n"
  "  if not RUNNING_LUA_TESTS and not os.getenv('ANVIL_HEADLESS_TEST') and not system.is_sidebar_surface()\n"
  "      and ARGS[2] ~= 'serve' and ARGS[2] ~= 'machine' then\n"
  "    system.show_fatal_error('Anvil internal error',\n"
  "      'An internal error occurred in a critical part of the application.\\n\\n'..\n"
  "      'Error: '..tostring(err)..'\\n\\n'..\n"
  "      'Details can be found in \\\"'..error_path..'\\\"')\n"
  "  end\n"
  "  os.exit(1)\n"
  "end)\n";

static int lua_error_traceback(lua_State *L) {
  const char *message = lua_tostring(L, 1);
  if (message) {
    luaL_traceback(L, L, message, 1);
  } else {
    lua_pushvalue(L, 1);
  }
  return 1;
}

static void report_run_step_error(lua_State *L, const char *message) {
  lua_getglobal(L, "core");
  lua_getfield(L, -1, "on_error");
  lua_remove(L, -2);
  lua_pushstring(L, message);
  if (lua_pcall(L, 1, 0, 0) != LUA_OK) {
    fprintf(stderr, "Could not save run-loop error: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
  }
}

/* (Re-)create a Lua interpreter and run the init code. */
static bool init_lua_state(AppState *app) {
  app->L = luaL_newstate();
  luaL_openlibs(app->L);
  anvil_lua_memory_register(app->L, "main");
  api_load_libs(app->L);

  lua_newtable(app->L);
  for (int i = 0; i < app->argc; i++) {
    lua_pushstring(app->L, app->argv[i]);
    lua_rawseti(app->L, -2, i + 1);
  }
  lua_setglobal(app->L, "ARGS");

  lua_pushstring(app->L, SDL_GetPlatform());
  lua_setglobal(app->L, "PLATFORM");

  lua_pushstring(app->L, ANVIL_ARCH_TUPLE);
  lua_setglobal(app->L, "ARCH");

  lua_pushboolean(app->L, app->has_restarted);
  lua_setglobal(app->L, "RESTARTED");

  lua_pushboolean(app->L, app->running_lua_tests);
  lua_setglobal(app->L, "RUNNING_LUA_TESTS");

#ifdef ANVIL_EMBEDDED_RUNTIME
  lua_pushstring(app->L, embedded_datadir);
  lua_setglobal(app->L, "EMBEDDED_DATADIR");
#endif

  char exename[2048];
  get_exe_filename(exename, sizeof(exename));
  if (*exename) {
    lua_pushstring(app->L, exename);
  } else {
    lua_pushstring(app->L, app->argv[0]);
  }
  lua_setglobal(app->L, "EXEFILE");

#ifdef MACOS_USE_BUNDLE
  set_macos_bundle_resources(app->L);
#endif

  if (luaL_loadstring(app->L, init_code)) {
    fprintf(stderr, "internal error when starting the application\n");
    return false;
  }
  lua_pcall(app->L, 0, 1, 0);
  lua_pop(app->L, 1);
  anvil_lua_memory_sample(app->L, true);

  /* Store a reference to core.run_step for faster lookup on SDL_AppIterate. */
  app->core_run_step_ref = -1;
  lua_getglobal(app->L, "core");
  if (lua_istable(app->L, -1)) {
    lua_getfield(app->L, -1, "run_step");
    if (lua_isfunction(app->L, -1)) {
      app->core_run_step_ref = luaL_ref(app->L, LUA_REGISTRYINDEX);
    } else {
      lua_pop(app->L, 1);
    }
  }
  lua_pop(app->L, 1);

  return true;
}


/* On Windows the native shell runs unless launch_mode.h routes the launch to the Lua application. */
static bool shell_mode = false;

SDL_AppResult SDL_AppInit(void **appstate, int argc, char *argv[]) {
  anvil_ts_memory_init();
#ifdef _WIN32
  /* ExitProcess ends every other thread first. GPU driver threads at idle priority starve on a busy CPU. */
  atexit(anvil_process_prepare_exit);
  if (argc > 1 && strcmp(argv[1], "--terminal-session") == 0) {
    anvil_session_end_init(true);
    /* No Lua, single-instance forwarding, window, or SDL initialization. */
    exit(anvil_terminal_host_main(argc, argv));
  }
#endif
#ifdef _WIN32
  if (anvil_launch_runs_shell(&argc, argv)) {
    anvil_session_end_init(false);
    shell_mode = true;
    if (argc > 1 && strcmp(argv[1], ANVIL_SHELL_ARG) == 0) return anvil_shell_init(appstate, argc, argv);
    /* The shell reads its launch from argv[2]. The array lives as long as the process. */
    char **shell_argv = SDL_calloc((size_t)argc + 2, sizeof(char *));
    if (!shell_argv) return SDL_APP_FAILURE;
    shell_argv[0] = argv[0];
    shell_argv[1] = (char *)ANVIL_SHELL_ARG;
    for (int i = 1; i < argc; i++) shell_argv[i + 1] = argv[i];
    return anvil_shell_init(appstate, argc + 1, shell_argv);
  }
#endif
  bool hosted = anvil_hosted_surface_parse_args(&argc, argv);
  if (!anvil_hosted_surface_parse_valid()) {
    fprintf(stderr, "Invalid Project mode or hosted connection arguments\n");
    return SDL_APP_FAILURE;
  }
  anvil_surface_log_init(hosted ? "hosted" : "direct");
  anvil_latency_probe_init(hosted ? "hosted" : "direct");
  /* `anvil serve` is the headless Machine server, and `anvil machine` manages it.
     They show no window and forward nothing to an editor. */
  bool serve = argc > 1 && (strcmp(argv[1], "serve") == 0 || strcmp(argv[1], "machine") == 0);
  bool wait_window = anvil_wait_window(argc, argv);
  if (wait_window) {
    SDL_PathInfo info;
    if (argc != 3 || argv[2][0] == '-' || !SDL_GetPathInfo(argv[2], &info) || info.type != SDL_PATHTYPE_FILE) {
      fprintf(stderr, "Usage: anvil --wait <existing file>\n");
      return SDL_APP_FAILURE;
    }
  }
  bool single_instance = !hosted && !serve && !wait_window;
#ifdef _WIN32
  if (single_instance && anvil_single_instance_forward_or_own(argc, argv)) {
    return SDL_APP_SUCCESS;
  }
#endif
#ifdef ANVIL_EMBEDDED_RUNTIME
  char runtime_error[1024] = "";
  if (!anvil_embedded_runtime_prepare(
        embedded_datadir, sizeof(embedded_datadir), runtime_error, sizeof(runtime_error))) {
    MessageBoxA(
      NULL,
      runtime_error[0] ? runtime_error : "The embedded Anvil runtime could not be prepared.",
      "Anvil startup error",
      MB_OK | MB_ICONERROR
    );
    return SDL_APP_FAILURE;
  }
#endif
#ifndef _WIN32
  signal(SIGPIPE, SIG_IGN);
#endif

#ifdef __linux__
  /* Use wayland by default if SDL_VIDEO_DRIVER not set and session type wayland */
  if (getenv("SDL_VIDEO_DRIVER") == NULL) {
    const char *session_type = getenv("XDG_SESSION_TYPE");
    if (session_type && strcmp(session_type, "wayland") == 0) {
      SDL_SetHint(SDL_HINT_VIDEO_DRIVER, "wayland");
    }
  }
#endif

  SDL_SetAppMetadata("Anvil", ANVIL_PROJECT_VERSION_STR, "io.github.dcostap.Anvil");
  if (!SDL_Init(SDL_INIT_EVENTS)) {
    fprintf(stderr, "Error initializing sdl: %s", SDL_GetError());
    return SDL_APP_FAILURE;
  }
  if (hosted && !anvil_hosted_surface_connect()) {
    fprintf(stderr, "Error connecting to the Anvil shell\n");
    return SDL_APP_FAILURE;
  }
  /* A Project that the shell shows renders soon. Its GPU device is ready by its first frame. */
  if (hosted && anvil_hosted_surface_should_render()) anvil_d3d11_prewarm();
  SDL_SetEventEnabled(SDL_EVENT_DROP_FILE, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_TEXT, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_BEGIN, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_POSITION, true);
  SDL_SetEventEnabled(SDL_EVENT_DROP_COMPLETE, true);

  if (ren_init() != 0) {
    fprintf(stderr, "Error initializing renderer: %s\n", SDL_GetError());
    return SDL_APP_FAILURE;
  }
  renderer_initialized = true;

  if (!init_custom_events()) {
    fprintf(stderr, "Error initializing custom events: %s\n", SDL_GetError());
    return SDL_APP_FAILURE;
  }
  custom_events_initialized = true;

  if (single_instance && !anvil_single_instance_start_server()) {
    /* Non-fatal: release native ownership so secondaries do not wait on a
     * pipe server that is unavailable. Existing Lua IPC remains fallback. */
    anvil_single_instance_stop();
  }

  AppState *app = SDL_malloc(sizeof(AppState));
  if (!app) {
    fprintf(stderr, "Out of memory\n");
    return SDL_APP_FAILURE;
  }
  app->L                 = NULL;
  app->argc              = argc;
  app->argv              = argv;
  app->has_restarted      = anvil_hosted_surface_restarted();
  app->core_run_step_ref  = -1;
  app->in_run_step        = false;
  app->live_resize        = false;
  app->last_resize_step_ns = 0;
  app->resize_request_count = 0;
  app->resize_request_throttled = 0;
  app->resize_request_reentrant = 0;
  app->resize_request_same_size = 0;
  app->pending_resize_frame = false;
  app->running_lua_tests = false;
  app->serve = serve;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "test") == 0) {
      app->running_lua_tests = true;
      break;
    }
  }
  app->pending_resize_window = NULL;
  app->pending_resize_reason[0] = '\0';
  app->last_rendered_resize_window_id = 0;
  app->last_rendered_resize_pixel_w = 0;
  app->last_rendered_resize_pixel_h = 0;
  *appstate = app;
  live_resize_app = app;

#ifdef SDL_PLATFORM_APPLE
  enable_momentum_scroll();
#endif

  SDL_SetEventEnabled(SDL_EVENT_TEXT_INPUT, true);
  SDL_SetEventEnabled(SDL_EVENT_TEXT_EDITING, true);

  if (!init_lua_state(app))
    return SDL_APP_FAILURE;

  return SDL_APP_CONTINUE;
}


void anvil_request_resize_frame_for_window(SDL_Window *window, const char *reason);

static SDL_AppResult app_run_step_ex(AppState *app, bool immediate, const char *reason) {
  if (!app || !app->L) return SDL_APP_CONTINUE;
  if (app->in_run_step) {
    app->resize_request_reentrant++;
    set_pending_resize_frame(app, NULL, reason ? reason : "app_run_step");
    log_resize_request(app, reason ? reason : "app_run_step", "skip_reentrant", 0, 0.0);
    return SDL_APP_CONTINUE;
  }

  Uint64 run_start_ns = SDL_GetTicksNS();
  anvil_latency_probe_stage("step-begin");
  anvil_timing_note("step-begin", 0, system_pending_event_count(), immediate);

  /* Call core.run_step() — one frame of the main loop.
   * Returns true  → keep running
   * Returns false → quit or restart */
  if (app->core_run_step_ref == -1) {
    fprintf(stderr, "Error: core.run_step not found or invalid\n");
    return SDL_APP_FAILURE;
  }

  app->in_run_step = true;
  lua_pushcfunction(app->L, lua_error_traceback);
  int error_handler = lua_gettop(app->L);
  lua_rawgeti(app->L, LUA_REGISTRYINDEX, app->core_run_step_ref);
  int nargs = 0;
  if (immediate) {
    lua_createtable(app->L, 0, 3);
    lua_pushboolean(app->L, true);
    lua_setfield(app->L, -2, "immediate");
    lua_pushstring(app->L, reason ? reason : "immediate");
    lua_setfield(app->L, -2, "reason");
    lua_pushboolean(app->L, app->live_resize || (reason && strcmp(reason, "exit_sizemove") == 0));
    lua_setfield(app->L, -2, "live_resize");
    nargs = 1;
  }
  if (lua_pcall(app->L, nargs, 1, error_handler) != LUA_OK) {
    app->in_run_step = false;
    const char *errmsg = lua_tostring(app->L, -1);
    if (!errmsg) errmsg = "unknown Lua error";
    fprintf(stderr, "Error in core.run_step: %s\n", errmsg);
    report_run_step_error(app->L, errmsg);

    if (!app->running_lua_tests && !app->serve && !SDL_getenv("ANVIL_HEADLESS_TEST") &&
        !anvil_hosted_surface_sidebar()) {
      lua_getglobal(app->L, "system");
      lua_getfield(app->L, -1, "show_fatal_error");
      lua_remove(app->L, -2); /* remove 'system' table */
      lua_pushstring(app->L, "Anvil internal error");
      lua_pushfstring(
        app->L,
        "    An internal error occurred in a critical part of the application.\n\n"
        "    Error: %s",
        errmsg
      );
      lua_call(app->L, 2, 0);
    }

    lua_pop(app->L, 2); /* error and traceback handler */

    return SDL_APP_FAILURE;
  }

  bool should_continue = lua_toboolean(app->L, -1);
  lua_pop(app->L, 2); /* result and traceback handler */
  /* Sample outside LuaJIT traces. FFI waits bypass the Lua API bindings. */
  anvil_lua_memory_sample(app->L, false);
  app->in_run_step = false;
  Uint64 run_end_ns = SDL_GetTicksNS();
  anvil_latency_probe_stage("step-end");
  anvil_timing_note("step-end", 0, system_pending_event_count(), immediate);
  anvil_resize_diag_log(&(AnvilResizeDiagEvent){
    .category = "app_run_step",
    .name = immediate ? "end_immediate" : "end",
    .reason = reason,
    .live_resize = app->live_resize,
    .queue_depth = system_pending_event_count(),
    .ms_a = anvil_resize_diag_ticks_to_ms(run_start_ns, run_end_ns)
  });

  if (!should_continue) {
    /* Distinguish between quit and restart. */
    lua_getglobal(app->L, "core");
    lua_getfield(app->L, -1, "restart_request");
    bool restart = lua_toboolean(app->L, -1);
    lua_pop(app->L, 1);

    lua_getfield(app->L, -1, "exit_status");
    int exit_status = (int)luaL_optinteger(app->L, -1, 0);
    lua_pop(app->L, 2);

    if (restart) {
      if (anvil_hosted_surface_active()) {
        /* The shell starts this Project again in a new process. */
        anvil_hosted_surface_exit_intent(true);
        return SDL_APP_SUCCESS;
      }
      /* Re-initialize the Lua state in place — mirrors the goto in old main(). */
      anvil_shutdown_diag_log("restart Lua close begin");
      lua_close(app->L);
      anvil_shutdown_diag_log("restart Lua close end");
      anvil_shutdown_diag_open(NULL);
      app->L = NULL;
      app->has_restarted = 1;
      if (!init_lua_state(app))
        return SDL_APP_FAILURE;
      return SDL_APP_CONTINUE;
    }

    anvil_hosted_surface_exit_intent(false);
    return exit_status == 0 ? SDL_APP_SUCCESS : SDL_APP_FAILURE;
  }

  if (app->pending_resize_frame) {
    SDL_Window *pending_window = app->pending_resize_window;
    char pending_reason[64];
    SDL_strlcpy(pending_reason,
                app->pending_resize_reason[0] ? app->pending_resize_reason : "reentrant_final",
                sizeof(pending_reason));
    app->pending_resize_frame = false;
    app->pending_resize_window = NULL;
    app->pending_resize_reason[0] = '\0';
    anvil_request_resize_frame_for_window(pending_window,
                                          pending_reason[0] ? pending_reason : "reentrant_final");
  }

  return SDL_APP_CONTINUE;
}

static SDL_AppResult app_run_step(AppState *app) {
  return app_run_step_ex(app, false, "iterate");
}


void anvil_request_resize_frame_for_window(SDL_Window *window, const char *reason) {
  AppState *app = live_resize_app;
  if (!app || !app->L || app->core_run_step_ref == -1) return;

  int pixel_w = 0, pixel_h = 0;
  get_window_pixel_size(window, &pixel_w, &pixel_h);
  Uint32 window_id = window ? SDL_GetWindowID(window) : 0;

  app->resize_request_count++;
  const Uint64 now = SDL_GetTicksNS();
  const Uint64 since_last = app->last_resize_step_ns == 0 ? 0 : now - app->last_resize_step_ns;
  const Uint64 min_interval = resize_reason_bypasses_throttle(reason) ? 0 : resize_min_interval_ns(app, window);

  if (app->in_run_step) {
    app->resize_request_reentrant++;
    set_pending_resize_frame(app, window, "reentrant_final");
    log_resize_request(app, reason, "skip_reentrant", since_last, 0.0);
    return;
  }

  if (window_id != 0 && !resize_reason_allows_same_size(reason) &&
      app->last_rendered_resize_window_id == window_id &&
      app->last_rendered_resize_pixel_w == pixel_w &&
      app->last_rendered_resize_pixel_h == pixel_h) {
    app->resize_request_same_size++;
    log_resize_request(app, reason, "skip_same_size", since_last, 0.0);
    return;
  }

  if (min_interval > 0 && app->last_resize_step_ns != 0 && since_last < min_interval) {
    app->resize_request_throttled++;
    log_resize_request(app, reason, "skip_throttle", since_last, 0.0);
    return;
  }

  app->last_resize_step_ns = now;
  Uint64 run_start_ns = SDL_GetTicksNS();
  SDL_AppResult result = app_run_step_ex(app, true, reason ? reason : "resize");
  (void)result;
  Uint64 run_end_ns = SDL_GetTicksNS();
  if (window_id != 0) {
    get_window_pixel_size(window, &pixel_w, &pixel_h);
    app->last_rendered_resize_window_id = window_id;
    app->last_rendered_resize_pixel_w = pixel_w;
    app->last_rendered_resize_pixel_h = pixel_h;
  }
  log_resize_request(app, reason, "run_immediate", since_last,
                     anvil_resize_diag_ticks_to_ms(run_start_ns, run_end_ns));
}

void anvil_request_resize_frame_reason(const char *reason) {
  anvil_request_resize_frame_for_window(NULL, reason);
}

void anvil_request_resize_frame(void) {
  anvil_request_resize_frame_reason("unknown");
}


static bool event_wants_immediate_resize_frame(const SDL_Event *event) {
  switch (event->type) {
    case SDL_EVENT_WINDOW_RESIZED:
    case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
    case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
    case SDL_EVENT_WINDOW_EXPOSED:
    case SDL_EVENT_WINDOW_FOCUS_GAINED:
    case SDL_EVENT_WINDOW_RESTORED:
      return true;
    default:
      return false;
  }
}

SDL_AppResult SDL_AppEvent(void *appstate, SDL_Event *event) {
  if (shell_mode) return anvil_shell_event(appstate, event);
  if (anvil_hosted_surface_dispatch(event)) return SDL_APP_CONTINUE;
  AppState *app = (AppState *)appstate;
  system_push_event(event);

  /* Windows live-resize runs inside a modal sizing loop. SDL may keep sending
   * resize/paint events while normal SDL_AppIterate callbacks are sparse, so
   * render a throttled frame directly from the event callback. The Lua side
   * treats active resize as a frame-rate override, which keeps this from being
   * skipped by the normal FPS cap. */
  if (app && event_wants_immediate_resize_frame(event)) {
    const char *reason = anvil_resize_diag_event_reason(event->type);
    anvil_resize_diag_log(&(AnvilResizeDiagEvent){
      .category = "sdl_event",
      .name = app->live_resize && !anvil_hosted_surface_active()
        ? "skip_live_resize_duplicate" : "immediate_resize_candidate",
      .reason = reason,
      .window_id = event->window.windowID,
      .live_resize = app->live_resize,
      .in_run_step = app->in_run_step,
      .queue_depth = system_pending_event_count(),
      .point_w = event->window.data1,
      .point_h = event->window.data2
    });
    /* A direct window renders live-resize frames from its native WM_SIZE. A
     * hosted window has no native frame; its resize events drive them. */
    if (!app->live_resize || anvil_hosted_surface_active()) {
      anvil_request_resize_frame_for_window(SDL_GetWindowFromID(event->window.windowID), reason);
    }
  }

  return SDL_APP_CONTINUE;
}


SDL_AppResult SDL_AppIterate(void *appstate) {
  if (shell_mode) return anvil_shell_iterate(appstate);
  return app_run_step((AppState *)appstate);
}


void SDL_AppQuit(void *appstate, SDL_AppResult result) {
  anvil_memory_log_stop();
  if (shell_mode) {
    anvil_shell_quit(appstate, result);
    return;
  }
  anvil_shutdown_diag_log("SDL_AppQuit begin result=%d", (int)result);
  AppState *app = appstate;
  if (app) {
    if (live_resize_app == app) live_resize_app = NULL;
    anvil_shutdown_diag_log("Tree-sitter service shutdown begin");
    anvil_ts_service_shutdown();
    anvil_shutdown_diag_log("Tree-sitter service shutdown end");
    /* The CLI test command exits the process immediately after reporting.
     * Avoid LuaJIT close-time allocator teardown in that path; native services
     * are still shut down above, and the OS reclaims the short-lived test state. */
    if (app->L && !app->running_lua_tests) {
      anvil_shutdown_diag_log("Lua close begin");
      lua_close(app->L);
      anvil_shutdown_diag_log("Lua close end");
    }
#ifdef _WIN32
    anvil_shutdown_diag_log("terminal CLOSE drain begin");
    anvil_terminal_wait_for_close();
    anvil_shutdown_diag_log("terminal CLOSE drain end");
#endif
    SDL_free(app);
  }
  anvil_shutdown_diag_log("native single instance stop begin");
  anvil_single_instance_stop();
  anvil_shutdown_diag_log("native single instance stop end");
  if (custom_events_initialized) {
    anvil_shutdown_diag_log("custom event cleanup begin");
    free_custom_events();
    anvil_shutdown_diag_log("custom event cleanup end");
    custom_events_initialized = false;
  }
  if (renderer_initialized) {
    anvil_shutdown_diag_log("renderer cleanup begin");
    ren_free();
    anvil_shutdown_diag_log("renderer cleanup end");
    renderer_initialized = false;
  }
  anvil_shutdown_diag_log("SDL_AppQuit complete");
  anvil_shutdown_diag_open(NULL);
}
