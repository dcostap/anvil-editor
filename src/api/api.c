#include "api.h"

int luaopen_system(lua_State *L);
int luaopen_renderer(lua_State *L);
int luaopen_renwindow(lua_State *L);
int luaopen_regex(lua_State *L);
int luaopen_line_search(lua_State *L);
int luaopen_process(lua_State *L);
int luaopen_thread(lua_State* L);
int luaopen_dirmonitor(lua_State* L);
int luaopen_shmem(lua_State* L);
int luaopen_utf8extra(lua_State* L);
int luaopen_encoding(lua_State* L);
int luaopen_diff(lua_State *L);
int luaopen_canvas(lua_State* L);
int luaopen_tokenizer(lua_State *L);
int luaopen_treesitter(lua_State *L);
int luaopen_fuzzy(lua_State *L);
int luaopen_layout_rows(lua_State *L);
int luaopen_worker_pool_native(lua_State *L);
int luaopen_keyboard(lua_State *L);
int luaopen_sql_server_native(lua_State *L);

#ifdef _WIN32
  int luaopen_terminal_native(lua_State *L);
  int luaopen_terminal_link(lua_State *L);
  #define LUA_TERMINAL { "terminal_native", luaopen_terminal_native }, { "terminal_link", luaopen_terminal_link },
#elif defined(ANVIL_HEADLESS)
  int luaopen_linux_terminal(lua_State *L);
  #define LUA_TERMINAL { "linux_terminal", luaopen_linux_terminal },
#else
  #define LUA_TERMINAL
#endif

#ifdef ANVIL_NET
  int luaopen_net(lua_State* L);
  int luaopen_machine(lua_State* L);
  #define LUA_NET { "net",  luaopen_net  }, { "machine", luaopen_machine },
#else
  #define LUA_NET
#endif

#ifdef ANVIL_REPL_HISTORY
  int luaopen_linenoise(lua_State *L);
  #define LUA_REPL { "repl",  luaopen_linenoise  },
#else
  #define LUA_REPL
#endif

#if LUA_VERSION_NUM < 503
  int luaopen_compat53_io(lua_State *L);
  int luaopen_compat53_string(lua_State *L);
  int luaopen_compat53_table(lua_State *L);
  int luaopen_compat53_utf8(lua_State *L);
  #ifndef LUA_JITLIBNAME
    int luaopen_bit(lua_State *L);
    #define LUABIT_COMPATIBILITY { "bit", luaopen_bit },
  #else
    #define LUABIT_COMPATIBILITY
  #endif
  #define LUA53_COMPATIBILITY \
    { "compat53.io", luaopen_compat53_io }, \
    { "compat53.string", luaopen_compat53_string }, \
    { "compat53.table", luaopen_compat53_table }, \
    { "compat53.utf8", luaopen_compat53_utf8 }, \
    LUABIT_COMPATIBILITY
#else
  #define LUA53_COMPATIBILITY
#endif

#ifndef ANVIL_HEADLESS
static void preload_treesitter(lua_State *L) {
  lua_getglobal(L, "package");
  if (!lua_istable(L, -1)) {
    lua_pop(L, 1);
    return;
  }
  lua_getfield(L, -1, "preload");
  if (lua_istable(L, -1)) {
    lua_pushcfunction(L, luaopen_treesitter);
    lua_setfield(L, -2, "treesitter");
  }
  lua_pop(L, 2);
}

#endif
static const luaL_Reg libs[] = {
  { "system",     luaopen_system     },
#ifndef ANVIL_HEADLESS
  { "renderer",   luaopen_renderer   },
  { "renwindow",  luaopen_renwindow  },
  { "line_search", luaopen_line_search },
#endif
  { "regex",      luaopen_regex      },
  { "process",    luaopen_process    },
  { "thread",     luaopen_thread     },
  { "dirmonitor", luaopen_dirmonitor },
  { "utf8extra",  luaopen_utf8extra  },
  { "encoding",   luaopen_encoding   },
  { "fuzzy",      luaopen_fuzzy      },
#ifndef ANVIL_HEADLESS
  { "shmem",      luaopen_shmem      },
  { "diff",       luaopen_diff       },
  { "canvas",     luaopen_canvas     },
  { "tokenizer",  luaopen_tokenizer  },
  { "layout_rows", luaopen_layout_rows },
  { "worker_pool_native", luaopen_worker_pool_native },
  { "keyboard",   luaopen_keyboard   },
  { "sql_server_native", luaopen_sql_server_native },
#endif
  LUA_TERMINAL
  LUA_NET
  LUA_REPL
  LUA53_COMPATIBILITY
  { NULL, NULL }
};

#undef LUA53_COMPATIBILITY
#undef LUABIT_COMPATIBILITY
#undef LUA_TERMINAL

void api_load_libs(lua_State *L) {
  for (int i = 0; libs[i].name; i++) {
    luaL_requiref(L, libs[i].name, libs[i].func, 1);
    lua_pop(L, 1);
  }
#ifndef ANVIL_HEADLESS
  preload_treesitter(L);
#endif
}
