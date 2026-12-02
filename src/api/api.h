#ifndef API_H
#define API_H

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

/* compatibility layer: https://github.com/lunarmodules/lua-compat-5.3 */
#include "compat/compat-5.3.h"

#define API_TYPE_FONT "Font"
#define API_TYPE_TEXT_LAYOUT "TextLayout"
#define API_TYPE_DISPLAY_PACKET "DisplayPacket"
#define API_TYPE_DRAW_CAPTURE "DrawCapture"
#define API_TYPE_REGEX "Regex"
#define API_TYPE_THREAD "Thread"
#define API_TYPE_CHANNEL "Channel"
#define API_TYPE_CANVAS "Canvas"
#define API_TYPE_ANIMATION "Animation"
#define API_TYPE_PROCESS "Process"
#define API_TYPE_DIRMONITOR "Dirmonitor"
#define API_TYPE_NATIVE_PLUGIN "NativePlugin"
#define API_TYPE_SHARED_MEMORY "SharedMemory"
#define API_TYPE_RENWINDOW "RenWindow"
#define API_TYPE_TERMINAL_SESSION "TerminalSession"

#define API_CONSTANT_DEFINE(L, idx, key, n) (lua_pushnumber(L, n), lua_setfield(L, idx - 1, key))

void api_load_libs(lua_State *L);
void *api_regex_compiled(lua_State *L, int index);
struct FuzzyLiteral;
struct FuzzyLiteral *api_fuzzy_literal(lua_State *L, int index);
struct SDL_Surface;
/* Takes ownership of the surface. Returns a Canvas, or nil and an error. */
int api_canvas_push_image(lua_State *L, struct SDL_Surface *surface);

#endif
