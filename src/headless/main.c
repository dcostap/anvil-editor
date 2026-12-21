#include "api/api.h"
#include "custom_events.h"
#include "terminal.h"
#include <SDL3/SDL.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>
#include <limits.h>

int main(int argc, char **argv) {
  if (argc > 1 && !strcmp(argv[1], "--terminal-session")) return linux_terminal_main(argc, argv);
  if (argc < 2 || (strcmp(argv[1], "serve") && strcmp(argv[1], "machine"))) {
    fprintf(stderr, "Usage: anvil serve [--port PORT] [PROJECT ...] | anvil machine ...\n");
    return 1;
  }
  signal(SIGPIPE, SIG_IGN);
  char path[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", path, sizeof(path));
  if (n <= 0 || n >= (ssize_t)sizeof(path)) return 1;
  path[n] = 0;
  if (!SDL_Init(SDL_INIT_EVENTS) || !init_custom_events()) {
    fprintf(stderr, "%s\n", SDL_GetError());
    return 1;
  }
  lua_State *L = luaL_newstate();
  if (!L) return 1;
  luaL_openlibs(L);
  api_load_libs(L);
  lua_createtable(L, argc, 0);
  for (int i = 0; i < argc; ++i) {
    lua_pushstring(L, argv[i]);
    lua_rawseti(L, -2, i + 1);
  }
  lua_setglobal(L, "ARGS");
  lua_pushstring(L, SDL_GetPlatform()); lua_setglobal(L, "PLATFORM");
  lua_pushstring(L, ANVIL_ARCH_TUPLE); lua_setglobal(L, "ARCH");
  lua_pushstring(L, path); lua_setglobal(L, "EXEFILE");
  int failed = luaL_dostring(L,
    "HOME = os.getenv('HOME')\n"
    "local prefix = os.getenv('ANVIL_PREFIX') or EXEFILE:match('^(.*)/bin/[^/]+$')\n"
    "dofile((prefix and prefix .. '/share/anvil' or EXEFILE:match('^(.*)/') .. '/data') .. '/core/start.lua')\n"
    "core = require(ARGS[2] == 'serve' and 'core.serve' or 'core.machine_cli')\n"
    "core.init(); core.run()\n"
    "while core.run_step() do end\n"
    "local pools = package.loaded['core.worker_pool']; if pools then pools.shutdown_all() end\n");
  if (failed) fprintf(stderr, "%s\n", lua_tostring(L, -1));
  lua_close(L);
  free_custom_events();
  SDL_Quit();
  return failed ? 1 : 0;
}
