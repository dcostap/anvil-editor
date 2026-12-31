#include <SDL3/SDL.h>
#ifndef ANVIL_HEADLESS
#include <SDL3_image/SDL_image.h>
#endif
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stdlib.h>
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <sys/types.h>
#include <sys/stat.h>
#include "api.h"
#include "../file_trash.h"
#include "memory_stats.h"
#include "../memory_stats.h"
#include "../rencache.h"
#include "../renwindow.h"
#include "arena_allocator.h"
#include "custom_events.h"
#include "../system_events.h"
#include "../key_text.h"
#include "../win32_frame.h"
#include "../win32_clipboard.h"
#include "../resize_diagnostics.h"
#include "../shutdown_diagnostics.h"
#include "../session_end.h"
#include "../win32_single_instance.h"
#include "../hosted_surface.h"
#include "../prepared_projects.h"
#include "../d3d11_backend.h"
#include "../cli_args.h"
#include "../window_backend.h"
#ifdef _WIN32
  #include <direct.h>
  #include <io.h>
  #include <windows.h>
  #include <shellapi.h>
  #include <shlobj.h>
  #include <shlwapi.h>
  #include <fileapi.h>
  #include <psapi.h>
  #include "../utfconv.h"
  #include "../shared_file.h"
  #include "../process_identity.h"
  #define fileno _fileno
  #define ftruncate _chsize
#else

#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#if defined(__linux__) || defined(__APPLE__)
#include <sys/xattr.h>
#endif

#ifdef __linux__
  #include <sys/vfs.h>
#endif
#endif

#ifdef ANVIL_HEADLESS
static int f_poll_event(lua_State *L) {
  SDL_Event event;
  while (SDL_PollEvent(&event)) {
    if (event.type == SDL_EVENT_QUIT) {
      lua_pushliteral(L, "quit");
      return 1;
    }
  }
  return 0;
}

static int f_wait_event(lua_State *L) {
  SDL_WaitEventTimeout(NULL, (Sint32)ceil(luaL_checknumber(L, 1) * 1000));
  return 0;
}
#else
#define dialogfinished_event_name "dialogfinished"

static Uint32 last_event_window_id = 0;

static Uint32 event_window_id(const SDL_Event *e) {
  switch (e->type) {
    case SDL_EVENT_WINDOW_RESIZED:
    case SDL_EVENT_WINDOW_DISPLAY_CHANGED:
    case SDL_EVENT_WINDOW_MOVED:
    case SDL_EVENT_WINDOW_EXPOSED:
    case SDL_EVENT_WINDOW_MINIMIZED:
    case SDL_EVENT_WINDOW_MAXIMIZED:
    case SDL_EVENT_WINDOW_RESTORED:
    case SDL_EVENT_WINDOW_MOUSE_LEAVE:
    case SDL_EVENT_WINDOW_MOUSE_ENTER:
    case SDL_EVENT_WINDOW_FOCUS_LOST:
    case SDL_EVENT_WINDOW_FOCUS_GAINED:
    case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
    case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
    case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
      return e->window.windowID;
    case SDL_EVENT_DROP_FILE:
    case SDL_EVENT_DROP_TEXT:
    case SDL_EVENT_DROP_BEGIN:
    case SDL_EVENT_DROP_POSITION:
    case SDL_EVENT_DROP_COMPLETE:
      return e->drop.windowID;
    case SDL_EVENT_KEY_DOWN:
    case SDL_EVENT_KEY_UP:
      return e->key.windowID;
    case SDL_EVENT_TEXT_INPUT:
      return e->text.windowID;
    case SDL_EVENT_TEXT_EDITING:
      return e->edit.windowID;
    case SDL_EVENT_MOUSE_BUTTON_DOWN:
    case SDL_EVENT_MOUSE_BUTTON_UP:
      return e->button.windowID;
    case SDL_EVENT_MOUSE_MOTION:
      return e->motion.windowID;
    case SDL_EVENT_MOUSE_WHEEL:
      return e->wheel.windowID;
    case SDL_EVENT_FINGER_DOWN:
    case SDL_EVENT_FINGER_UP:
    case SDL_EVENT_FINGER_MOTION:
      return e->tfinger.windowID;
    default:
      return 0;
  }
}

static const char* button_name(int button) {
  switch (button) {
    case SDL_BUTTON_LEFT   : return "left";
    case SDL_BUTTON_MIDDLE : return "middle";
    case SDL_BUTTON_RIGHT  : return "right";
    case SDL_BUTTON_X1     : return "x";
    case SDL_BUTTON_X2     : return "y";
    default : return "?";
  }
}


static void str_tolower(char *p) {
  while (*p) {
    *p = tolower(*p);
    p++;
  }
}

static const char *numpad[] = { "end", "down", "pagedown", "left", "clear", "right", "home", "up", "pageup", "insert", "delete" };

static const char *get_key_name(const SDL_Event *e, char *buf) {
  SDL_Scancode scancode = e->key.scancode;
  /* Is the scancode from the keypad and the number-lock off?
  ** We assume that SDL_SCANCODE_KP_1 up to SDL_SCANCODE_KP_9 and SDL_SCANCODE_KP_0
  ** and SDL_SCANCODE_KP_PERIOD are declared in SDL2 in that order. */
  if (scancode >= SDL_SCANCODE_KP_1 && scancode <= SDL_SCANCODE_KP_1 + 10 &&
    !(e->key.mod & SDL_KMOD_NUM)) {
    return numpad[scancode - SDL_SCANCODE_KP_1];
  } else {
    /* We need to correctly handle non-standard layouts such as dvorak.
       Therefore, if a Latin letter(code<128) is pressed in the current layout,
       then we transmit it as it is. But we also need to support shortcuts in
       other languages, so for non-Latin characters(code>128) we pass the
       scancode based name that matches the letter in the QWERTY layout.

       In SDL, the codes of all special buttons such as control, shift, arrows
       and others, are masked with SDLK_SCANCODE_MASK, which moves them outside
       the unicode range (>0x10FFFF). Users can remap these buttons, so we need
       to return the correct name, not scancode based. */
    if (key_name_from_ascii_keycode(e->key.key, buf))
      return buf;
    if ((e->key.key < 128) || (e->key.key & SDLK_SCANCODE_MASK))
      strcpy(buf, SDL_GetKeyName(e->key.key));
    else
      strcpy(buf, SDL_GetScancodeName(scancode));
    str_tolower(buf);
    return buf;
  }
}

static void push_key_event_info(lua_State *L, const SDL_KeyboardEvent *event) {
  lua_createtable(L, 0, 15);
  lua_pushinteger(L, event->raw);
  lua_setfield(L, -2, "raw_scancode");
  lua_pushinteger(L, event->key);
  lua_setfield(L, -2, "keycode");
  lua_pushinteger(L, event->scancode);
  lua_setfield(L, -2, "scancode");
  lua_pushinteger(L, event->mod);
  lua_setfield(L, -2, "modifiers");
  lua_pushboolean(L, event->repeat);
  lua_setfield(L, -2, "repeat");
  lua_pushnumber(L, (lua_Number)event->timestamp / 1000000000.0);
  lua_setfield(L, -2, "timestamp");
  lua_pushboolean(L, (event->mod & SDL_KMOD_SHIFT) != 0);
  lua_setfield(L, -2, "shift");
  lua_pushboolean(L, (event->mod & SDL_KMOD_CTRL) != 0);
  lua_setfield(L, -2, "ctrl");
  lua_pushboolean(L, (event->mod & SDL_KMOD_ALT) != 0);
  lua_setfield(L, -2, "alt");
  lua_pushboolean(L, (event->mod & SDL_KMOD_GUI) != 0);
  lua_setfield(L, -2, "super");
  lua_pushboolean(L, (event->mod & SDL_KMOD_MODE) != 0 ||
    (event->mod & SDL_KMOD_RALT) != 0);
  lua_setfield(L, -2, "altgr");

  SDL_Keymod layout_mods = event->mod &
    (SDL_KMOD_SHIFT | SDL_KMOD_CAPS | SDL_KMOD_NUM | SDL_KMOD_MODE |
      SDL_KMOD_LEVEL5 | SDL_KMOD_RALT);
  SDL_Keycode layout_key = SDL_GetKeyFromScancode(event->scancode, layout_mods, false);
  SDL_Keycode unshifted_key = SDL_GetKeyFromScancode(event->scancode, 0, false);
  char text[5];
  if (key_text_from_keycode(layout_key, text)) {
    lua_pushstring(L, text);
    lua_setfield(L, -2, "text");
  }
  if (!(unshifted_key & SDLK_SCANCODE_MASK) &&
      unshifted_key >= 0x20 && unshifted_key <= 0x10ffff) {
    lua_pushinteger(L, unshifted_key);
    lua_setfield(L, -2, "unshifted_codepoint");
  }
  SDL_Keymod consumed = 0;
  if (layout_key != unshifted_key) {
    consumed = layout_mods &
      (SDL_KMOD_SHIFT | SDL_KMOD_CAPS | SDL_KMOD_MODE | SDL_KMOD_LEVEL5 |
        SDL_KMOD_RALT);
  }
  lua_pushinteger(L, consumed);
  lua_setfield(L, -2, "consumed_modifiers");
}

#ifdef _WIN32
static char *win32_error(DWORD rc) {
  LPSTR message;
  FormatMessage(
    FORMAT_MESSAGE_ALLOCATE_BUFFER |
    FORMAT_MESSAGE_FROM_SYSTEM |
    FORMAT_MESSAGE_IGNORE_INSERTS,
    NULL,
    rc,
    MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
    (LPTSTR) &message,
    0,
    NULL
  );

  return message;
}

static void push_win32_error(lua_State *L, DWORD rc) {
  LPSTR message = win32_error(rc);
  lua_pushstring(L, message);
  LocalFree(message);
}
#endif


static int f_poll_event(lua_State *L) {
  char buf[16];
  int w, h;
  SDL_Event e;

top:
  anvil_hosted_surface_poll();
  last_event_window_id = 0;
  if (anvil_hosted_surface_take_sidebar_query_needed()) {
    lua_pushstring(L, "projectsidebarchanged");
    return 1;
  }
  if ( !system_event_pop(&e) ) {
    return 0;
  }
  anvil_timing_note("input-polled", e.common.timestamp, e.type, system_pending_event_count());
  last_event_window_id = event_window_id(&e);
  if (anvil_hosted_surface_sidebar()) {
    if (e.type >= SDL_EVENT_USER) last_event_window_id = e.user.windowID;
    anvil_hosted_surface_is_window(e.type >= SDL_EVENT_USER ? SDL_GetWindowFromID(e.user.windowID) : SDL_GetWindowFromEvent(&e));
  }

  switch (e.type) {
    case SDL_EVENT_QUIT:
      lua_pushstring(L, "quit");
      return 1;

    case SDL_EVENT_WINDOW_RESIZED:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.window.windowID);
        if(!window_renderer) return 0;
        ren_resize_window(window_renderer);
        if (anvil_resize_diag_live_resize()) win32_frame_sync_client_size(window_renderer);
        lua_pushstring(L, "resized");
        /* The size below will be in points. */
        lua_pushinteger(L, e.window.data1);
        lua_pushinteger(L, e.window.data2);
        return 3;
      }

    case SDL_EVENT_WINDOW_DISPLAY_CHANGED:
    /* The display under the window can change its refresh rate in place. */
    case SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED:
      {
        lua_pushstring(L, "displaychanged");
        return 1;
      }

    case SDL_EVENT_WINDOW_MOVED:
      {
        lua_pushstring(L, "moved");
        lua_pushinteger(L, e.window.data1);
        lua_pushinteger(L, e.window.data2);
        return 3;
      }

    case SDL_EVENT_WINDOW_EXPOSED:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.window.windowID);
        rencache_invalidate(&window_renderer->cache);
        lua_pushstring(L, "exposed");
        return 1;
      }

    case SDL_EVENT_WINDOW_MINIMIZED:
      lua_pushstring(L, "minimized");
      return 1;

    case SDL_EVENT_WINDOW_MAXIMIZED:
      lua_pushstring(L, "maximized");
      return 1;

    case SDL_EVENT_WINDOW_RESTORED:
      lua_pushstring(L, "restored");
      return 1;

    case SDL_EVENT_WINDOW_MOUSE_LEAVE:
      lua_pushstring(L, "mouseleft");
      return 1;
    case SDL_EVENT_WINDOW_MOUSE_ENTER:
      lua_pushstring(L, "mouseentered");
      return 1;

    case SDL_EVENT_WINDOW_FOCUS_LOST:
      lua_pushstring(L, "focuslost");
      /* A hosted Sidebar keeps the keyboard while only its Window is inactive. */
      lua_pushboolean(L, e.window.data1 != 0);
      return 2;

    case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
      lua_pushstring(L, "windowclose");
      return 1;

    case SDL_EVENT_WINDOW_FOCUS_GAINED:
      /* on some systems, when alt-tabbing to the window SDL will queue up
      ** several KEYDOWN events for the `tab` key; we flush all keydown
      ** events on focus so these are discarded */
      /* Sidebar focus is an input route change, not an OS Alt+Tab. Keep subsequent navigation keys. */
      if (!anvil_hosted_surface_sidebar()) {
        SDL_FlushEvent(SDL_EVENT_KEY_DOWN);
        system_flush_events(SDL_EVENT_KEY_DOWN);
      }
      lua_pushstring(L, "focusgained");
      return 1;


    case SDL_EVENT_DROP_BEGIN:
      lua_pushstring(L, "dropbegin");
      return 1;

    case SDL_EVENT_DROP_COMPLETE:
      lua_pushstring(L, "dropcomplete");
      return 1;

    case SDL_EVENT_DROP_POSITION:
    case SDL_EVENT_DROP_FILE:
    case SDL_EVENT_DROP_TEXT:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.drop.windowID);
        bool position = e.type == SDL_EVENT_DROP_POSITION;
        lua_pushstring(L, position ? "dropmoved" :
          e.type == SDL_EVENT_DROP_FILE ? "filedropped" : "textdropped");
        if (!position) lua_pushstring(L, e.drop.data);
        /* OLE drops do not update SDL's ordinary mouse state. */
        lua_pushnumber(L, e.drop.x * (window_renderer ? window_renderer->scale_x : 1));
        lua_pushnumber(L, e.drop.y * (window_renderer ? window_renderer->scale_y : 1));
        return position ? 3 : 4;
      }

    case SDL_EVENT_KEY_DOWN:
#ifdef __APPLE__
      /* on macos 11.2.3 with sdl 2.0.14 the keyup handler for cmd+w below
      ** was not enough. Maybe the quit event started to be triggered from the
      ** keydown handler? In any case, flushing the quit event here too helped. */
      if ((e.key.key == SDLK_W) && (e.key.mod & SDL_KMOD_GUI)) {
        SDL_FlushEvent(SDL_EVENT_QUIT);
        SDL_FlushEvent(SDL_EVENT_WINDOW_CLOSE_REQUESTED);
        system_flush_events(SDL_EVENT_QUIT);
        system_flush_events(SDL_EVENT_WINDOW_CLOSE_REQUESTED);
      }
#endif
      lua_pushstring(L, "keypressed");
      lua_pushstring(L, get_key_name(&e, buf));
      push_key_event_info(L, &e.key);
      return 3;

    case SDL_EVENT_KEY_UP:
#ifdef __APPLE__
      /* on macos command+w will close the current window
      ** we want to flush this event and let the keymapper
      ** handle this key combination.
      ** Thanks to mathewmariani, taken from his lite-macos github repository. */
      if ((e.key.key == SDLK_W) && (e.key.mod & SDL_KMOD_GUI)) {
        SDL_FlushEvent(SDL_EVENT_QUIT);
        SDL_FlushEvent(SDL_EVENT_WINDOW_CLOSE_REQUESTED);
        system_flush_events(SDL_EVENT_QUIT);
        system_flush_events(SDL_EVENT_WINDOW_CLOSE_REQUESTED);
      }
#endif
      lua_pushstring(L, "keyreleased");
      lua_pushstring(L, get_key_name(&e, buf));
      push_key_event_info(L, &e.key);
      return 3;

    case SDL_EVENT_TEXT_INPUT:
      lua_pushstring(L, "textinput");
      lua_pushstring(L, e.text.text);
      return 2;

    case SDL_EVENT_TEXT_EDITING:
      lua_pushstring(L, "textediting");
      lua_pushstring(L, e.edit.text);
      lua_pushinteger(L, e.edit.start);
      lua_pushinteger(L, e.edit.length);
      return 4;

    case SDL_EVENT_MOUSE_BUTTON_DOWN:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.button.windowID);
        /* The shell captures the mouse for hosted surfaces. */
        if (e.button.button == 1) anvil_window_capture(window_renderer, true);
        lua_pushstring(L, "mousepressed");
        lua_pushstring(L, button_name(e.button.button));
        lua_pushnumber(L, e.button.x * (window_renderer ? window_renderer->scale_x :0));
        lua_pushnumber(L, e.button.y * (window_renderer ? window_renderer->scale_y :0));
        lua_pushinteger(L, e.button.clicks);
        return 5;
      }

    case SDL_EVENT_MOUSE_BUTTON_UP:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.button.windowID);
        if (e.button.button == 1) anvil_window_capture(window_renderer, false);
        lua_pushstring(L, "mousereleased");
        lua_pushstring(L, button_name(e.button.button));
        lua_pushnumber(L, e.button.x * (window_renderer ? window_renderer->scale_x : 0));
        lua_pushnumber(L, e.button.y * (window_renderer ? window_renderer->scale_y : 0));
        return 4;
      }

    case SDL_EVENT_MOUSE_MOTION:
      {
        /* Motion events are already coalesced by system_push_event(); no need
         * to pump / peek the SDL queue here. */
        RenWindow* window_renderer = ren_find_window_from_id(e.motion.windowID);
        lua_pushstring(L, "mousemoved");
        lua_pushnumber(L, e.motion.x * (window_renderer ? window_renderer->scale_x : 0));
        lua_pushnumber(L, e.motion.y * (window_renderer ? window_renderer->scale_y : 0));
        lua_pushnumber(L, e.motion.xrel * (window_renderer ? window_renderer->scale_x : 0));
        lua_pushnumber(L, e.motion.yrel * (window_renderer ? window_renderer->scale_y : 0));
        return 5;
      }

    case SDL_EVENT_MOUSE_WHEEL:
      lua_pushstring(L, "mousewheel");
      lua_pushnumber(L, e.wheel.y);
      // Use -x to keep consistency with vertical scrolling values (e.g. shift+scroll)
      lua_pushnumber(L, -e.wheel.x);
      return 3;

    case SDL_EVENT_FINGER_DOWN:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.tfinger.windowID);
        SDL_GetWindowSize(window_renderer->cache.window, &w, &h);

        lua_pushstring(L, "touchpressed");
        lua_pushnumber(L, e.tfinger.x * w);
        lua_pushnumber(L, e.tfinger.y * h);
        lua_pushinteger(L, e.tfinger.fingerID);
        return 4;
      }

    case SDL_EVENT_FINGER_UP:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.tfinger.windowID);
        SDL_GetWindowSize(window_renderer->cache.window, &w, &h);

        lua_pushstring(L, "touchreleased");
        lua_pushnumber(L, e.tfinger.x * w);
        lua_pushnumber(L, e.tfinger.y * h);
        lua_pushinteger(L, e.tfinger.fingerID);
        return 4;
      }

    case SDL_EVENT_FINGER_MOTION:
      {
        /* Finger-motion events are already coalesced by system_push_event(). */
        RenWindow* window_renderer = ren_find_window_from_id(e.tfinger.windowID);
        SDL_GetWindowSize(window_renderer->cache.window, &w, &h);

        lua_pushstring(L, "touchmoved");
        lua_pushnumber(L, e.tfinger.x * w);
        lua_pushnumber(L, e.tfinger.y * h);
        lua_pushnumber(L, e.tfinger.dx * w);
        lua_pushnumber(L, e.tfinger.dy * h);
        lua_pushinteger(L, e.tfinger.fingerID);
        return 6;
      }

    case SDL_EVENT_WILL_ENTER_FOREGROUND:
    case SDL_EVENT_DID_ENTER_FOREGROUND:
      {
        RenWindow** window_list;
        size_t window_count = ren_get_window_list(&window_list);
        #ifdef ANVIL_USE_SDL_RENDERER
          while (window_count) {
            rencache_invalidate(&window_list[--window_count]->cache);
          }
        #else
          while (window_count) {
            SDL_UpdateWindowSurface(window_list[--window_count]->cache.window);
          }
        #endif
        lua_pushstring(L, e.type == SDL_EVENT_WILL_ENTER_FOREGROUND ? "enteringforeground" : "enteredforeground");
        return 1;
      }

    case SDL_EVENT_WILL_ENTER_BACKGROUND:
      lua_pushstring(L, "enteringbackground");
      return 1;

    case SDL_EVENT_DID_ENTER_BACKGROUND:
      lua_pushstring(L, "enteredbackground");
      return 1;

    case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.window.windowID);
        if (!window_renderer) goto top;
        ren_resize_window(window_renderer);
        if (anvil_resize_diag_live_resize()) win32_frame_sync_client_size(window_renderer);
        /* Pixel-size changes can happen during resize/minimize/restore and do not
         * necessarily mean the display scale changed. Keep the renderer surface in
         * sync, but do not expose this as Lua "scalechanged". */
        goto top;
      }

    case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
      {
        RenWindow* window_renderer = ren_find_window_from_id(e.window.windowID);
        if (!window_renderer) goto top;
        if (anvil_window_hosted(window_renderer)) {
          /* The shell reports the scale of the display that shows us. */
          lua_pushstring(L, "scalechanged");
          lua_pushnumber(L, anvil_window_scale(window_renderer));
          return 2;
        }
        Uint64 flags = SDL_GetWindowFlags(window_renderer->cache.window);
        if (flags & (SDL_WINDOW_MINIMIZED | SDL_WINDOW_HIDDEN)) {
          /* SDL/Win32 can report bogus display scale while a minimized/hidden
           * window has a tiny iconic client rect, notably around lock/unlock. */
          goto top;
        }
        ren_resize_window(window_renderer);
        if (anvil_resize_diag_live_resize()) win32_frame_sync_client_size(window_renderer);
        lua_pushstring(L, "scalechanged");
        float new_scale = anvil_window_display_scale(window_renderer);
        lua_pushnumber(L, new_scale);
        return 2;
      }

    default:
      // Custom event types are higher than SDL_EVENT_USER
      if (anvil_hosted_surface_loss_event(e.type)) {
        lua_pushliteral(L, "shelllost"); return 1;
      }
      if (anvil_hosted_surface_adopted_event(e.type)) {
        anvil_hosted_surface_finish_adoption();
        lua_pushliteral(L, "shelladopted"); return 1;
      }
      if (anvil_hosted_surface_gone_event(e.type)) {
        lua_pushliteral(L, "shellgone"); return 1;
      }
      if (anvil_hosted_surface_update_event(e.type)) {
        lua_pushliteral(L, "prepareupdate"); return 1;
      }
      if (anvil_hosted_surface_configuration_event(e.type)) {
        lua_pushliteral(L, "windowconfiguration"); return 1;
      }
      if (e.type >= SDL_EVENT_USER) {
        CustomEventCallback cec = get_custom_event_callback_by_type(e.type);
        if (cec != NULL) {
          int result = cec(L, &e);
          // If the callback didn't return anything, skip to the next event
          if (result != 0) {
            return result;
          }
        }
      }
      goto top;
  }

  return 0;
}


static int f_pending_event_count(lua_State *L) {
  lua_pushinteger(L, system_pending_event_count());
  return 1;
}

/* Ends a hosted Sidebar's timed event wait. Poll skips the event because it has no callback. */
static SDL_TimerID sidebar_wake_timer;
static Uint32 SDLCALL sidebar_wake(void *userdata, SDL_TimerID id, Uint32 interval) {
  (void)userdata; (void)id; (void)interval;
  static Uint32 type;
  if (!type) type = SDL_RegisterEvents(1);
  SDL_Event event = {.type = type};
  if (type) SDL_PushEvent(&event);
  return 0;
}

bool system_wait_event(double seconds) {
  /* If events are already pending in our queue, return immediately. */
  if (system_has_pending_events()) return true;

  if (anvil_hosted_surface_sidebar()) {
    /* Return to SDL. Its callback loop owns the blocking event wait, so each event wakes it, and a timer ends a
     * timed wait. A fixed callback rate would read input only at that rate. A spinner's or an agent's clock waits
     * under one second, and hover then trailed the pointer at a few frames a second. */
    if (sidebar_wake_timer) {
      SDL_RemoveTimer(sidebar_wake_timer);
      sidebar_wake_timer = 0;
    }
    SDL_SetHint(SDL_HINT_MAIN_CALLBACK_RATE, "waitevent");
    if (seconds >= 0)
      sidebar_wake_timer = SDL_AddTimer((Uint32)fmin(86400000, fmax(1, ceil(seconds * 1000))), sidebar_wake, NULL);
    return false;
  }

  /* In SDL3 callback mode SDL_WaitEvent / SDL_WaitEventTimeout must not be
   * called from SDL_AppIterate.  Use SDL_Delay as a non-blocking substitute
   * so that the callback loop can still deliver events on the next iteration.
   * Indefinite waits are capped at 100 ms to keep the editor responsive. */
  if (seconds > 0) SDL_Delay((Uint32)(seconds * 1000));
  else if (seconds < 0) SDL_Delay(100);
  return system_has_pending_events();
}

static int f_wait_event(lua_State *L) {
  double seconds = lua_isnoneornil(L, 1) ? -1 : fmax(0, luaL_checknumber(L, 1));
  anvil_lua_memory_sample(L, seconds < 0 || seconds >= 1);
  anvil_timing_note("wait-event-begin", 0, seconds > 0 ? (uint64_t)(seconds * 1000000) : 0, 0);
  lua_pushboolean(L, system_wait_event(seconds));
  anvil_timing_note("wait-event-end", 0, 0, 0);
  return 1;
}


static const char *cursor_opts[] = {
  "arrow",
  "ibeam",
  "sizeh",
  "sizev",
  "hand",
  "crosshair",
  "move",
  "grab",
  "sizenwse",
  NULL
};

static int f_set_cursor(lua_State *L) {
#if defined(_WIN32)
  if (anvil_resize_diag_live_resize()) return 0;
#endif
  anvil_window_cursor(luaL_checkoption(L, 1, "arrow", cursor_opts)); return 0;
}

static int f_has_pending_events(lua_State *L) {
  lua_pushboolean(L, system_has_pending_events());
  return 1;
}


static int f_get_scale(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushnumber(L, anvil_window_scale(ren));
  return 1;
}



static int f_set_window_title(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_title(ren, luaL_checkstring(L, 2)); return 0;
}



static const char *window_opts[] = { "normal", "minimized", "maximized", "fullscreen", 0 };
enum { WIN_NORMAL, WIN_MINIMIZED, WIN_MAXIMIZED, WIN_FULLSCREEN };

static int f_set_window_mode(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_set_mode(ren, luaL_checkoption(L, 2, "normal", window_opts)); return 0;
}



static int f_set_window_bordered(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_bordered(ren, lua_toboolean(L, 2)); return 0;
}



static int f_set_window_hit_test(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  if (lua_gettop(L) == 1) { anvil_window_hit_test(ren, NULL); return 0; }
  float scale = ren->scale_x;
  AnvilSurfaceHitTest hit = {
    luaL_checkinteger(L, 2) / scale, luaL_checkinteger(L, 3) / scale, luaL_checkinteger(L, 4) / scale,
    luaL_optinteger(L, 5, 0) / scale, luaL_optinteger(L, 6, 0) / scale,
    luaL_optinteger(L, 7, 0) / scale, luaL_optinteger(L, 8, 0) / scale,
  };
  anvil_window_hit_test(ren, &hit); return 0;
}


static int f_set_window_native_frame(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushboolean(L, anvil_window_native_frame(ren, lua_toboolean(L, 2))); return 1;
}


static int f_get_window_frame_metrics(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  int button, title, border;
  if (!anvil_window_frame_metrics(ren, &button, &title, &border)) return 0;
  lua_pushinteger(L, button * ren->scale_x); lua_pushinteger(L, title * ren->scale_x);
  lua_pushinteger(L, border * ren->scale_x); return 3;
}



static int f_get_window_id(lua_State *L) {
  RenWindow *window_renderer = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushinteger(L, SDL_GetWindowID(window_renderer->cache.window));
  return 1;
}

static int f_get_last_event_window_id(lua_State *L) {
  if (last_event_window_id) {
    lua_pushinteger(L, last_event_window_id);
  } else {
    lua_pushnil(L);
  }
  return 1;
}

static int f_get_window_size(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  int x, y, w, h; anvil_window_bounds(ren, &x, &y, &w, &h);
  lua_pushinteger(L, w); lua_pushinteger(L, h); lua_pushinteger(L, x); lua_pushinteger(L, y); return 4;
}



static int f_set_window_visible(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_visible(ren, lua_toboolean(L, 2)); return 0;
}


static int f_set_window_size(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  int w = luaL_checknumber(L, 2), h = luaL_checknumber(L, 3);
  int x = luaL_checknumber(L, 4), y = luaL_checknumber(L, 5);
  anvil_window_set_bounds(ren, x, y, w, h); return 0;
}



static int f_window_has_focus(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushboolean(L, anvil_window_focus(ren)); return 1;
}

static int f_app_has_focus(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushboolean(L, anvil_window_app_focus(ren)); return 1;
}

static int f_terminal_preparation(lua_State *L) {
  uint32_t eligible = (lua_toboolean(L, 1) ? ANVIL_PREPARED_SHELL : 0) |
    (lua_toboolean(L, 2) ? ANVIL_PREPARED_PI : 0);
  uint32_t allowed = anvil_hosted_surface_terminal_preparation(eligible);
  lua_pushboolean(L, allowed & ANVIL_PREPARED_SHELL);
  lua_pushboolean(L, allowed & ANVIL_PREPARED_PI);
  return 2;
}

static int f_window_should_render(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushboolean(L, anvil_window_should_render(ren)); return 1;
}



static int f_window_focus_diagnostics(lua_State *L) {
  RenWindow *window_renderer = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  SDL_Window *window = window_renderer->cache.window;
  unsigned flags = SDL_GetWindowFlags(window);
  char buf[2048];

#ifdef _WIN32
  SDL_PropertiesID props = SDL_GetWindowProperties(window);
  HWND hwnd = (HWND) SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
  HWND foreground = GetForegroundWindow();
  HWND active = GetActiveWindow();
  HWND focus = GetFocus();
  DWORD current_thread = GetCurrentThreadId();
  DWORD current_process = GetCurrentProcessId();
  DWORD foreground_process = 0;
  DWORD active_process = 0;
  DWORD focus_process = 0;
  DWORD foreground_thread = foreground ? GetWindowThreadProcessId(foreground, &foreground_process) : 0;
  DWORD active_thread = active ? GetWindowThreadProcessId(active, &active_process) : 0;
  DWORD focus_thread = focus ? GetWindowThreadProcessId(focus, &focus_process) : 0;
  DWORD hwnd_process = 0;
  DWORD hwnd_thread = hwnd ? GetWindowThreadProcessId(hwnd, &hwnd_process) : 0;
  char foreground_title[128] = {0};
  char foreground_class[128] = {0};
  if (foreground) {
    GetWindowTextA(foreground, foreground_title, sizeof(foreground_title));
    GetClassNameA(foreground, foreground_class, sizeof(foreground_class));
  }

  snprintf(buf, sizeof(buf),
    "window_role=%s sdl_flags=0x%x input=%s mouse=%s hidden=%s shown=%s minimized=%s maximized=%s "
    "hwnd=%p hwnd_thread=%lu hwnd_pid=%lu current_thread=%lu current_pid=%lu "
    "foreground=%p foreground_is_anvil=%s foreground_thread=%lu foreground_pid=%lu foreground_title='%s' foreground_class='%s' "
    "active=%p active_is_anvil=%s active_thread=%lu active_pid=%lu "
    "focus=%p focus_is_anvil=%s focus_thread=%lu focus_pid=%lu",
    anvil_hosted_surface_active() ? "hosted-hidden" : "direct",
    flags,
    (flags & SDL_WINDOW_INPUT_FOCUS) ? "true" : "false",
    (flags & SDL_WINDOW_MOUSE_FOCUS) ? "true" : "false",
    (flags & SDL_WINDOW_HIDDEN) ? "true" : "false",
    (flags & SDL_WINDOW_HIDDEN) ? "false" : "true",
    (flags & SDL_WINDOW_MINIMIZED) ? "true" : "false",
    (flags & SDL_WINDOW_MAXIMIZED) ? "true" : "false",
    (void*) hwnd, (unsigned long) hwnd_thread, (unsigned long) hwnd_process,
    (unsigned long) current_thread, (unsigned long) current_process,
    (void*) foreground, foreground == hwnd ? "true" : "false",
    (unsigned long) foreground_thread, (unsigned long) foreground_process,
    foreground_title, foreground_class,
    (void*) active, active == hwnd ? "true" : "false",
    (unsigned long) active_thread, (unsigned long) active_process,
    (void*) focus, focus == hwnd ? "true" : "false",
    (unsigned long) focus_thread, (unsigned long) focus_process
  );
#else
  snprintf(buf, sizeof(buf),
    "sdl_flags=0x%x input=%s mouse=%s hidden=%s shown=%s minimized=%s maximized=%s",
    flags,
    (flags & SDL_WINDOW_INPUT_FOCUS) ? "true" : "false",
    (flags & SDL_WINDOW_MOUSE_FOCUS) ? "true" : "false",
    (flags & SDL_WINDOW_HIDDEN) ? "true" : "false",
    (flags & SDL_WINDOW_HIDDEN) ? "false" : "true",
    (flags & SDL_WINDOW_MINIMIZED) ? "true" : "false",
    (flags & SDL_WINDOW_MAXIMIZED) ? "true" : "false"
  );
#endif
  lua_pushstring(L, buf);
  return 1;
}

static int f_get_window_mode(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushstring(L, window_opts[anvil_window_mode(ren)]); return 1;
}


static int f_set_text_input_rect(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  SDL_Rect rect = { luaL_checknumber(L, 2), luaL_checknumber(L, 3), luaL_checknumber(L, 4), luaL_checknumber(L, 5) };
  anvil_window_text_area(ren, &rect); return 0;
}


static int f_flash_window(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  const char *operation = luaL_optstring(L, 2, "briefly");
  SDL_FlashOperation flash = !strcmp(operation, "until_focused") ? SDL_FLASH_UNTIL_FOCUSED
    : !strcmp(operation, "cancel") ? SDL_FLASH_CANCEL : SDL_FLASH_BRIEFLY;
  lua_pushboolean(L, anvil_window_flash(ren, flash)); return 1;
}


/* Drags files out to other programs. A path that does not fit in one message is left out. */
static int f_drag_files(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  luaL_checktype(L, 2, LUA_TTABLE);
  char *list = malloc(ANVIL_SURFACE_MAX_PAYLOAD);
  if (!list) return luaL_error(L, "out of memory");
  size_t size = 0;
  int count = (int)lua_rawlen(L, 2);
  for (int i = 1; i <= count; i++) {
    lua_rawgeti(L, 2, i);
    size_t length = 0;
    const char *path = lua_tolstring(L, -1, &length);
    if (path && length && !memchr(path, 0, length) && size + length + 1 <= ANVIL_SURFACE_MAX_PAYLOAD) {
      memcpy(list + size, path, length + 1);
      size += length + 1;
    }
    lua_pop(L, 1);
  }
  bool started = size && anvil_window_file_drag(ren, list, size);
  free(list);
  lua_pushboolean(L, started);
  return 1;
}


static int f_clear_ime(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_clear_ime(ren); return 0;
}



static int f_raise_window(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  anvil_window_raise(ren); return 0;
}



static int f_allow_process_foreground(lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1);
#ifdef _WIN32
  lua_pushboolean(L, pid > 0 && AllowSetForegroundWindow((DWORD)pid));
#else
  (void)pid;
  lua_pushboolean(L, false);
#endif
  return 1;
}


static int f_show_fatal_error(lua_State *L) {
  const char *title = luaL_checkstring(L, 1);
  const char *msg = luaL_checkstring(L, 2);

#ifdef _WIN32
  MessageBox(0, msg, title, MB_OK | MB_ICONERROR);
#else
  SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, title, msg, NULL);
#endif
  return 0;
}


// removes an empty directory
#endif
static int f_rmdir(lua_State *L) {
  lua_pushboolean(L, SDL_RemovePath(luaL_checkstring(L, 1)));
  if (!lua_toboolean(L, -1)) {
    lua_pushstring(L, SDL_GetError());
    return 2;
  }
  return 1;
}


static int f_chdir(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
#ifdef _WIN32
  LPWSTR wpath = utfconv_utf8towc(path);
  if (wpath == NULL) { return luaL_error(L, UTFCONV_ERROR_INVALID_CONVERSION ); }
  int err = _wchdir(wpath);
  SDL_free(wpath);
#else
  int err = chdir(path);
#endif
  if (err) { luaL_error(L, "chdir() failed: %s", strerror(errno)); }
  return 0;
}


static int f_getcwd(lua_State* L) {
  char *cwd = SDL_GetCurrentDirectory();
  lua_pushstring(L, cwd);
  SDL_free(cwd);
  return 1;
}


static SDL_EnumerationResult list_dir_enumeration_callback(void *userdata, const char *dirname, const char *fname) {
  (void) dirname;
  lua_State *L = userdata;
  int len = lua_rawlen(L, -1);
  lua_pushstring(L, fname);
  lua_rawseti(L, -2, len + 1);
  return SDL_ENUM_CONTINUE;
}

static int f_list_dir(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  /* Seems that SDL internal path normalizations strip a single / */
  path = strcmp(path, "/") == 0 ? "/." : path;
  lua_newtable(L);
  bool res = SDL_EnumerateDirectory(path, list_dir_enumeration_callback, L);
  if (!res) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }
  return 1;
}


static void push_list_dir_info_entry(
  lua_State *L, int index, const char *name, const char *type,
  bool has_metadata, lua_Integer size, double modified, bool symlink
) {
  lua_newtable(L);
  lua_pushstring(L, name);
  lua_setfield(L, -2, "name");
  lua_pushstring(L, type);
  lua_setfield(L, -2, "type");
  if (has_metadata) {
    lua_pushinteger(L, size);
    lua_setfield(L, -2, "size");
    lua_pushnumber(L, modified);
    lua_setfield(L, -2, "modified");
    lua_pushboolean(L, symlink);
    lua_setfield(L, -2, "symlink");
  }
  lua_rawseti(L, -2, index);
}

#ifdef _WIN32
static double win32_filetime_seconds(FILETIME filetime) {
  ULARGE_INTEGER value = {0};
  value.HighPart = filetime.dwHighDateTime;
  value.LowPart = filetime.dwLowDateTime;
  return (double)((value.QuadPart / 10000 - 11644473600000LL) / 1000.0);
}
#else
static double stat_modified_seconds(const struct stat *info) {
  #if _BSD_SOURCE || _SVID_SOURCE || _XOPEN_SOURCE > 700 || _POSIX_C_SOURCE >= 200809L
    return (double)info->st_mtim.tv_sec + (info->st_mtim.tv_nsec / 1000000000.0);
  #elif __APPLE__
    #if !defined(_POSIX_C_SOURCE) || defined(_DARWIN_C_SOURCE)
      return (double)info->st_mtimespec.tv_sec + (info->st_mtimespec.tv_nsec / 1000000000.0);
    #else
      return (double)info->st_mtime + (info->st_atimensec / 1000000000.0);
    #endif
  #else
    return info->st_mtime;
  #endif
}
#endif

static bool list_dir_info_type_matches(const char *filter, const char *type) {
  return !filter || strcmp(filter, type) == 0;
}

static bool list_dir_info_name_matches(const char *prefix, const char *name) {
  return !prefix || SDL_strncasecmp(prefix, name, strlen(prefix)) == 0;
}


static int f_list_dir_info(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  int limit = lua_gettop(L) >= 2 ? (int) luaL_checkinteger(L, 2) : INT_MAX;
  const char *filter = lua_gettop(L) >= 3 && !lua_isnil(L, 3)
    ? luaL_checkstring(L, 3) : NULL;
  const char *name_prefix = lua_gettop(L) >= 4 && !lua_isnil(L, 4)
    ? luaL_checkstring(L, 4) : NULL;
  /* POSIX directory entries do not include size and modified time. Keep the
     extra stat work optional for callers that only need names and types. */
  bool include_metadata = lua_gettop(L) >= 5 && lua_toboolean(L, 5);
  if (filter && strcmp(filter, "file") != 0 && strcmp(filter, "dir") != 0
      && strcmp(filter, "other") != 0) {
    return luaL_error(L, "invalid directory entry type: %s", filter);
  }
  if (limit < 0) limit = 0;
  lua_newtable(L);
  if (limit == 0) return 1;

#ifdef _WIN32
  LPWSTR wpath = utfconv_utf8towc(path);
  if (!wpath) {
    lua_pop(L, 1);
    lua_pushnil(L);
    lua_pushliteral(L, UTFCONV_ERROR_INVALID_CONVERSION);
    return 2;
  }
  size_t path_len = wcslen(wpath);
  LPWSTR pattern = SDL_malloc((path_len + 3) * sizeof(WCHAR));
  if (!pattern) {
    SDL_free(wpath);
    return luaL_error(L, "out of memory");
  }
  wcscpy(pattern, wpath);
  if (path_len > 0 && pattern[path_len - 1] != L'\\'
      && pattern[path_len - 1] != L'/') {
    pattern[path_len++] = L'\\';
  }
  pattern[path_len++] = L'*';
  pattern[path_len] = L'\0';

  WIN32_FIND_DATAW data;
  HANDLE handle = FindFirstFileExW(
    pattern, FindExInfoBasic, &data, FindExSearchNameMatch, NULL,
    FIND_FIRST_EX_LARGE_FETCH
  );
  SDL_free(pattern);
  SDL_free(wpath);
  if (handle == INVALID_HANDLE_VALUE) {
    DWORD error = GetLastError();
    lua_pop(L, 1);
    lua_pushnil(L);
    push_win32_error(L, error);
    return 2;
  }

  int count = 0;
  do {
    if (wcscmp(data.cFileName, L".") == 0
        || wcscmp(data.cFileName, L"..") == 0) {
      continue;
    }
    char *name = utfconv_wctoutf8(data.cFileName);
    if (!name) continue;
    const char *type = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
      ? "dir" : "file";
    if (list_dir_info_type_matches(filter, type)
        && list_dir_info_name_matches(name_prefix, name)) {
      ULARGE_INTEGER size = {0};
      size.HighPart = data.nFileSizeHigh;
      size.LowPart = data.nFileSizeLow;
      push_list_dir_info_entry(
        L, ++count, name, type, include_metadata, (lua_Integer)size.QuadPart,
        win32_filetime_seconds(data.ftLastWriteTime),
        (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
      );
    }
    SDL_free(name);
  } while (count < limit && FindNextFileW(handle, &data));
  FindClose(handle);
#else
  DIR *dir = opendir(path);
  if (!dir) {
    int error = errno;
    lua_pop(L, 1);
    lua_pushnil(L);
    lua_pushstring(L, strerror(error));
    return 2;
  }

  int count = 0;
  struct dirent *entry;
  while (count < limit && (entry = readdir(dir)) != NULL) {
    if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
      continue;
    }
    const char *type = "other";
    bool need_stat = include_metadata;
#ifdef DT_DIR
    if (entry->d_type == DT_DIR) type = "dir";
    else if (entry->d_type == DT_REG) type = "file";
    else if (entry->d_type == DT_UNKNOWN) need_stat = true;
#else
    need_stat = true;
#endif
    char *full_path = NULL;
    struct stat info;
    struct stat link_info;
    bool has_metadata = false;
    bool symlink = false;
    if (need_stat) {
      SDL_asprintf(
        &full_path, "%s%s%s", path,
        path[0] && path[strlen(path) - 1] == '/' ? "" : "/", entry->d_name
      );
      has_metadata = full_path && stat(full_path, &info) == 0;
      if (has_metadata) {
        type = S_ISDIR(info.st_mode) ? "dir"
          : S_ISREG(info.st_mode) ? "file" : "other";
      }
      if (include_metadata) {
        symlink = full_path && lstat(full_path, &link_info) == 0
          && S_ISLNK(link_info.st_mode);
      }
    }
    if (list_dir_info_type_matches(filter, type)
        && list_dir_info_name_matches(name_prefix, entry->d_name)) {
      push_list_dir_info_entry(
        L, ++count, entry->d_name, type, include_metadata && has_metadata,
        has_metadata ? (lua_Integer)info.st_size : 0,
        has_metadata ? stat_modified_seconds(&info) : 0,
        symlink
      );
    }
    SDL_free(full_path);
  }
  closedir(dir);
#endif
  return 1;
}


#ifdef _WIN32
  #define realpath(x, y) _wfullpath(y, x, MAX_PATH)
#endif

static int f_absolute_path(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
#ifdef _WIN32
  LPWSTR wpath = utfconv_utf8towc(path);
  if (!wpath) { return 0; }

  LPWSTR wfullpath = realpath(wpath, NULL);
  SDL_free(wpath);
  if (!wfullpath) { return 0; }

  char *res = utfconv_wctoutf8(wfullpath);
  SDL_free(wfullpath);
#else
  char *res = realpath(path, NULL);
#endif
  if (!res) { return 0; }
  lua_pushstring(L, res);
  SDL_free(res);
  return 1;
}


static int f_get_file_info(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);

  lua_newtable(L);
#ifdef _WIN32
  LPWSTR wpath = utfconv_utf8towc(path);
  if (wpath == NULL) {
    lua_pushnil(L); lua_pushstring(L, UTFCONV_ERROR_INVALID_CONVERSION);
    return 2;
  }
  WIN32_FILE_ATTRIBUTE_DATA data;
  if (!GetFileAttributesExW(wpath, GetFileExInfoStandard, &data)) {
    DWORD error = GetLastError();
    SDL_free(wpath);
    lua_pushnil(L); push_win32_error(L, error);
    if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) {
      lua_pushliteral(L, "not_found");
      return 3;
    }
    return 2;
  }
  lua_pushnumber(L, win32_filetime_seconds(data.ftLastWriteTime));
  lua_setfield(L, -2, "modified");

  ULARGE_INTEGER large_int = {0};
  large_int.HighPart = data.nFileSizeHigh; large_int.LowPart = data.nFileSizeLow;
  lua_pushinteger(L, large_int.QuadPart);
  lua_setfield(L, -2, "size");

  lua_pushstring(L, data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY ? "dir" : "file");
  lua_setfield(L, -2, "type");

  lua_pushboolean(L, data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT);
  lua_setfield(L, -2, "symlink");

  HANDLE handle = CreateFileW(
    wpath, FILE_READ_ATTRIBUTES,
    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
    NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL
  );
  if (handle != INVALID_HANDLE_VALUE) {
    BY_HANDLE_FILE_INFORMATION handle_info;
    if (GetFileInformationByHandle(handle, &handle_info)) {
      lua_pushinteger(L, handle_info.nNumberOfLinks);
      lua_setfield(L, -2, "link_count");
      char file_id[40];
      SDL_snprintf(
        file_id, sizeof(file_id), "%08lx:%08lx%08lx",
        (unsigned long)handle_info.dwVolumeSerialNumber,
        (unsigned long)handle_info.nFileIndexHigh,
        (unsigned long)handle_info.nFileIndexLow
      );
      lua_pushstring(L, file_id);
      lua_setfield(L, -2, "file_id");
    }
    CloseHandle(handle);
  }
  SDL_free(wpath);
#else
  struct stat s;
  struct stat link_info;
  bool is_symlink = lstat(path, &link_info) == 0 && S_ISLNK(link_info.st_mode);
  int err = stat(path, &s);
  if (err < 0) {
    int error = errno;
    lua_pushnil(L);
    lua_pushstring(L, strerror(error));
    if (error == ENOENT) {
      lua_pushliteral(L, "not_found");
      return 3;
    }
    return 2;
  }

  lua_pushinteger(L, s.st_size);
  lua_setfield(L, -2, "size");

  if (S_ISREG(s.st_mode)) {
    lua_pushstring(L, "file");
  } else if (S_ISDIR(s.st_mode)) {
    lua_pushstring(L, "dir");
  } else {
    lua_pushnil(L);
  }
  lua_setfield(L, -2, "type");

  lua_pushnumber(L, stat_modified_seconds(&s));
  lua_setfield(L, -2, "modified");

  lua_pushboolean(L, is_symlink);
  lua_setfield(L, -2, "symlink");
  lua_pushinteger(L, s.st_nlink);
  lua_setfield(L, -2, "link_count");
  char file_id[64];
  SDL_snprintf(
    file_id, sizeof(file_id), "%llu:%llu",
    (unsigned long long)s.st_dev, (unsigned long long)s.st_ino
  );
  lua_pushstring(L, file_id);
  lua_setfield(L, -2, "file_id");
#endif
  return 1;
}

#if __linux__
// https://man7.org/linux/man-pages/man2/statfs.2.html

struct f_type_names {
  uint32_t magic;
  const char *name;
};

static struct f_type_names fs_names[] = {
  { 0xef53,     "ext2/ext3" },
  { 0x6969,     "nfs"       },
  { 0x65735546, "fuse"      },
  { 0x517b,     "smb"       },
  { 0xfe534d42, "smb2"      },
  { 0x52654973, "reiserfs"  },
  { 0x01021994, "tmpfs"     },
  { 0x858458f6, "ramfs"     },
  { 0x5346544e, "ntfs"      },
  { 0x0,        NULL        },
};

#endif

static int f_get_fs_type(lua_State *L) {
  #if __linux__
    const char *path = luaL_checkstring(L, 1);
    struct statfs buf;
    int status = statfs(path, &buf);
    if (status != 0) {
      return luaL_error(L, "error calling statfs on %s", path);
    }
    for (int i = 0; fs_names[i].magic; i++) {
      if (fs_names[i].magic == buf.f_type) {
        lua_pushstring(L, fs_names[i].name);
        return 1;
      }
    }
  #endif
  lua_pushstring(L, "unknown");
  return 1;
}


static int f_ftruncate(lua_State *L) {
  luaL_Stream *stream = luaL_checkudata(L, 1, LUA_FILEHANDLE);
  lua_Integer len = luaL_optinteger(L, 2, 0);
  if (ftruncate(fileno(stream->f), len) != 0) {
    lua_pushboolean(L, 0);
    lua_pushfstring(L, "ftruncate(): %s", strerror(errno));
    return 2;
  }

  lua_pushboolean(L, 1);
  return 1;
}


static int f_sync_file(lua_State *L) {
  luaL_Stream *stream = luaL_checkudata(L, 1, LUA_FILEHANDLE);
  if (fflush(stream->f) != 0) {
    lua_pushboolean(L, 0);
    lua_pushfstring(L, "fflush(): %s", strerror(errno));
    return 2;
  }
#ifdef _WIN32
  intptr_t handle = _get_osfhandle(_fileno(stream->f));
  if (handle == -1 || !FlushFileBuffers((HANDLE)handle)) {
    DWORD error = handle == -1 ? ERROR_INVALID_HANDLE : GetLastError();
    lua_pushboolean(L, 0);
    push_win32_error(L, error);
    return 2;
  }
#else
  if (fsync(fileno(stream->f)) != 0) {
    lua_pushboolean(L, 0);
    lua_pushfstring(L, "fsync(): %s", strerror(errno));
    return 2;
  }
#endif
  lua_pushboolean(L, 1);
  return 1;
}


#ifdef _WIN32
/* Antivirus scanners and indexers open a file right after it is written. A
   rename or replace during that scan fails although both files keep their
   names, so these errors are retried for a short time. */
static bool replace_error_is_transient(DWORD error) {
  return error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION
    || error == ERROR_ACCESS_DENIED || error == ERROR_UNABLE_TO_REMOVE_REPLACED;
}

static const Uint32 replace_retry_delays_ms[] = { 5, 10, 20, 40, 75, 100 };
#endif

static int f_atomic_replace_file(lua_State *L) {
  const char *source = luaL_checkstring(L, 1);
  const char *target = luaL_checkstring(L, 2);
  const char *expected_file_id = lua_type(L, 3) == LUA_TSTRING
    ? lua_tostring(L, 3) : NULL;
  bool expected_existing = expected_file_id
    ? true : (lua_isnoneornil(L, 3) || lua_toboolean(L, 3));
#ifdef _WIN32
  LPWSTR wsource = utfconv_utf8towc(source);
  LPWSTR wtarget = utfconv_utf8towc(target);
  if (!wsource || !wtarget) {
    SDL_free(wsource);
    SDL_free(wtarget);
    lua_pushboolean(L, 0);
    lua_pushliteral(L, UTFCONV_ERROR_INVALID_CONVERSION);
    return 2;
  }

  BOOL replaced;
  DWORD replacement_error = ERROR_SUCCESS;
  bool target_changed = false;
  bool target_unverified = false;
  DWORD attributes = GetFileAttributesW(wtarget);
  if (attributes != INVALID_FILE_ATTRIBUTES) {
    if (!expected_existing) {
      replaced = FALSE;
      target_changed = true;
      SetLastError(ERROR_FILE_EXISTS);
    } else {
      replaced = TRUE;
      if (expected_file_id) {
        HANDLE handle = CreateFileW(
          wtarget, FILE_READ_ATTRIBUTES,
          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
          NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL
        );
        if (handle == INVALID_HANDLE_VALUE) {
          replaced = FALSE;
          target_unverified = true;
          replacement_error = GetLastError();
        } else {
          BY_HANDLE_FILE_INFORMATION handle_info;
          if (!GetFileInformationByHandle(handle, &handle_info)) {
            replaced = FALSE;
            target_unverified = true;
            replacement_error = GetLastError();
          } else {
            char actual_file_id[40];
            SDL_snprintf(
              actual_file_id, sizeof(actual_file_id), "%08lx:%08lx%08lx",
              (unsigned long)handle_info.dwVolumeSerialNumber,
              (unsigned long)handle_info.nFileIndexHigh,
              (unsigned long)handle_info.nFileIndexLow
            );
            if (SDL_strcmp(actual_file_id, expected_file_id) != 0) {
              replaced = FALSE;
              target_changed = true;
              replacement_error = ERROR_FILE_INVALID;
            }
          }
          CloseHandle(handle);
        }
      }
      if (replaced) {
        replaced = ReplaceFileW(wtarget, wsource, NULL, 0, NULL, NULL);
        for (size_t i = 0; !replaced && i < SDL_arraysize(replace_retry_delays_ms); i++) {
          if (!replace_error_is_transient(GetLastError())) break;
          SDL_Delay(replace_retry_delays_ms[i]);
          replaced = ReplaceFileW(wtarget, wsource, NULL, 0, NULL, NULL);
        }
      }
    }
  } else {
    DWORD error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
      SDL_free(wsource);
      SDL_free(wtarget);
      lua_pushboolean(L, 0);
      push_win32_error(L, error);
      if (expected_existing) {
        lua_pushliteral(L, "target-unverified");
        return 3;
      }
      return 2;
    }
    if (expected_existing) {
      replaced = FALSE;
      target_changed = true;
      SetLastError(ERROR_FILE_NOT_FOUND);
    } else {
      replaced = MoveFileExW(wsource, wtarget, MOVEFILE_WRITE_THROUGH);
      for (size_t i = 0; !replaced && i < SDL_arraysize(replace_retry_delays_ms); i++) {
        if (!replace_error_is_transient(GetLastError())) break;
        SDL_Delay(replace_retry_delays_ms[i]);
        replaced = MoveFileExW(wsource, wtarget, MOVEFILE_WRITE_THROUGH);
      }
    }
  }
  DWORD error = replaced ? ERROR_SUCCESS
    : (replacement_error != ERROR_SUCCESS ? replacement_error : GetLastError());
  if (!replaced && expected_existing
      && (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND)) {
    target_changed = true;
  }
  SDL_free(wsource);
  SDL_free(wtarget);
  if (!replaced) {
    lua_pushboolean(L, 0);
    push_win32_error(L, error);
    if (target_changed) {
      lua_pushliteral(L, "target-changed");
      return 3;
    }
    if (target_unverified) {
      lua_pushliteral(L, "target-unverified");
      return 3;
    }
    return 2;
  }
#else
  struct stat target_info;
  bool stale_source = false;
  bool target_exists = lstat(target, &target_info) == 0;
  if (expected_existing != target_exists) {
    lua_pushboolean(L, 0);
    lua_pushliteral(L, "save target existence changed before replacement");
    lua_pushliteral(L, "target-changed");
    return 3;
  }
  if (target_exists) {
    if (stat(target, &target_info) != 0) {
      lua_pushboolean(L, 0);
      lua_pushfstring(L, "stat(): %s", strerror(errno));
      lua_pushliteral(L, "target-unverified");
      return 3;
    }
    if (expected_file_id) {
      char actual_file_id[64];
      SDL_snprintf(
        actual_file_id, sizeof(actual_file_id), "%llu:%llu",
        (unsigned long long)target_info.st_dev,
        (unsigned long long)target_info.st_ino
      );
      if (SDL_strcmp(actual_file_id, expected_file_id) != 0) {
        lua_pushboolean(L, 0);
        lua_pushliteral(L, "save target identity changed before replacement");
        lua_pushliteral(L, "target-changed");
        return 3;
      }
    }
    #if defined(__linux__)
    ssize_t xattr_size = listxattr(target, NULL, 0);
    #elif defined(__APPLE__)
    ssize_t xattr_size = listxattr(target, NULL, 0, XATTR_NOFOLLOW);
    #else
    ssize_t xattr_size = 0;
    #endif
    if (xattr_size > 0) {
      lua_pushboolean(L, 0);
      lua_pushliteral(L, "atomic replacement would discard extended file metadata");
      return 2;
    }
    #if defined(__linux__) || defined(__APPLE__)
    if (xattr_size < 0 && errno != ENOTSUP) {
      lua_pushboolean(L, 0);
      lua_pushfstring(L, "listxattr(): %s", strerror(errno));
      return 2;
    }
    #endif
    if (chown(source, target_info.st_uid, target_info.st_gid) != 0) {
      lua_pushboolean(L, 0);
      lua_pushfstring(L, "chown(): %s", strerror(errno));
      return 2;
    }
    if (chmod(source, target_info.st_mode & 07777) != 0) {
      lua_pushboolean(L, 0);
      lua_pushfstring(L, "chmod(): %s", strerror(errno));
      return 2;
    }
  }
  int replace_result;
  if (expected_existing) {
    replace_result = rename(source, target);
  } else {
    replace_result = link(source, target);
    if (replace_result == 0 && unlink(source) != 0) {
      stale_source = true;
    }
  }
  if (replace_result != 0) {
    lua_pushboolean(L, 0);
    lua_pushfstring(L, "replace(): %s", strerror(errno));
    return 2;
  }

  char *directory = SDL_strdup(target);
  const char *sync_warning = stale_source ? "could not remove installed temporary link" : NULL;
  if (!directory) {
    sync_warning = "could not allocate parent-directory sync path";
  } else {
    char *slash = strrchr(directory, '/');
    if (slash) {
      if (slash == directory) slash[1] = '\0';
      else *slash = '\0';
    } else {
      SDL_strlcpy(directory, ".", 2);
    }
    int directory_fd = open(directory, O_RDONLY);
    if (directory_fd < 0) {
      sync_warning = strerror(errno);
    } else {
      if (fsync(directory_fd) != 0) sync_warning = strerror(errno);
      close(directory_fd);
    }
  }
#endif
  lua_pushboolean(L, 1);
#ifndef _WIN32
  if (sync_warning) {
    lua_pushfstring(L, "parent directory sync failed: %s", sync_warning);
    SDL_free(directory);
    return 2;
  }
  SDL_free(directory);
#endif
  return 1;
}


/* Publish a completed copy only when the destination does not exist. */
static int f_publish_new_file(lua_State *L) {
  const char *src = luaL_checkstring(L, 1), *dst = luaL_checkstring(L, 2);
#ifdef _WIN32
  LPWSTR a = utfconv_utf8towc(src), b = utfconv_utf8towc(dst);
  bool ok = a && b && MoveFileExW(a, b, 0);
  SDL_free(a); SDL_free(b);
#else
  bool ok = link(src, dst) == 0;
  if (ok) unlink(src);
#endif
  lua_pushboolean(L, ok);
  return 1;
}

/* Publishes a replacement without first deleting the target. POSIX rename
   keeps open readers on the old file; new readers get the replacement.
   Windows filesystems without that support keep the legacy rename path. */
static int f_replace_file(lua_State *L) {
  const char *source = luaL_checkstring(L, 1);
  const char *target = luaL_checkstring(L, 2);
#ifdef _WIN32
  LPWSTR wsource = utfconv_utf8towc(source);
  LPWSTR wtarget = utfconv_utf8towc(target);
  BOOL replaced = FALSE;
  DWORD error = ERROR_NO_UNICODE_TRANSLATION;
  HANDLE replacement_lock = NULL;
  if (wsource && wtarget && (replacement_lock = anvil_file_replace_begin(wtarget, &error))) {
    size_t name_bytes = wcslen(wtarget) * sizeof(WCHAR);
    size_t info_bytes = offsetof(FILE_RENAME_INFO, FileName) + name_bytes + sizeof(WCHAR);
    FILE_RENAME_INFO *info = SDL_calloc(1, info_bytes);
    error = ERROR_NOT_ENOUGH_MEMORY;
    if (info) {
      info->Flags = FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS;
      info->FileNameLength = (DWORD)name_bytes;
      memcpy(info->FileName, wtarget, name_bytes);
      for (size_t attempt = 0;; attempt++) {
        HANDLE file = CreateFileW(wsource, DELETE | GENERIC_WRITE,
          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
          NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH, NULL);
        if (file == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
          /* The rename can reach the disk before the content. Without this flush, a power loss can leave the
             target empty or zeroed. */
          if (!FlushFileBuffers(file))
            SDL_Log("File replace: flush failed (Windows error %lu)", (unsigned long)GetLastError());
          /* MoveFileEx refuses an open target, even when its reader shares deletion.
             FileRenameInfoEx (22) is hidden by the build's older SDK target. */
          replaced = SetFileInformationByHandle(file, (FILE_INFO_BY_HANDLE_CLASS)22, info, (DWORD)info_bytes);
          if (!replaced) error = GetLastError();
          CloseHandle(file);
          if (!replaced && (error == ERROR_INVALID_PARAMETER || error == ERROR_NOT_SUPPORTED ||
              error == ERROR_INVALID_FUNCTION || error == ERROR_CALL_NOT_IMPLEMENTED)) {
            /* Some filesystems cannot replace an open target. Keep their previous
               rename behavior, without ever deleting the target first. */
            static LONG reported_legacy_rename;
            if (InterlockedCompareExchange(&reported_legacy_rename, 1, 0) == 0)
              SDL_Log("File replace: POSIX rename is unavailable (Windows error %lu); use legacy rename",
                (unsigned long)error);
            replaced = MoveFileExW(wsource, wtarget, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
            if (!replaced) error = GetLastError();
          }
        }
        if (replaced || !replace_error_is_transient(error) || attempt == SDL_arraysize(replace_retry_delays_ms)) break;
        SDL_Delay(replace_retry_delays_ms[attempt]);
      }
      SDL_free(info);
    }
  }
  if (replacement_lock) replaced = anvil_file_replace_end(replacement_lock, wtarget, replaced, &error);
  if (replaced && error == ERROR_RETRY)
    SDL_Log("File replace: target visibility still delayed after successful rename: %s", target);
  SDL_free(wsource);
  SDL_free(wtarget);
  if (!replaced) {
    lua_pushboolean(L, 0);
    push_win32_error(L, error);
    return 2;
  }
#else
  if (rename(source, target) != 0) {
    lua_pushboolean(L, 0);
    lua_pushfstring(L, "rename(): %s", strerror(errno));
    return 2;
  }
#endif
  lua_pushboolean(L, 1);
  return 1;
}


#ifdef _WIN32
typedef struct {
  HANDLE file;
  DWORD error;
  char bytes[4096];
} SharedLuaFile;

static const char *read_shared_lua_file(lua_State *L, void *userdata, size_t *size) {
  (void)L;
  SharedLuaFile *file = userdata;
  DWORD read = 0;
  if (!ReadFile(file->file, file->bytes, sizeof(file->bytes), &read, NULL))
    file->error = GetLastError();
  *size = read;
  return read ? file->bytes : NULL;
}
#endif

/* Loads a generated Lua data file. Windows readers permit atomic replacement
   while the compiler reads the old file. A missing file returns "not_found"
   as the third result, separately from access and syntax errors. */
static int f_load_file(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
#ifdef _WIN32
  const char *chunkname = lua_pushfstring(L, "@%s", path);
  LPWSTR wide = utfconv_utf8towc(path);
  HANDLE handle = INVALID_HANDLE_VALUE;
  DWORD error = ERROR_NO_UNICODE_TRANSLATION;
  if (wide) {
    for (size_t attempt = 0;; attempt++) {
      handle = anvil_shared_file_open(wide, &error);
      if (handle != INVALID_HANDLE_VALUE) break;
      if (!replace_error_is_transient(error) || attempt == SDL_arraysize(replace_retry_delays_ms)) break;
      SDL_Delay(replace_retry_delays_ms[attempt]);
    }
    SDL_free(wide);
  }
  if (handle == INVALID_HANDLE_VALUE) {
    lua_pushnil(L);
    push_win32_error(L, error);
    if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) {
      lua_pushliteral(L, "not_found");
      return 3;
    }
    return 2;
  }
  SharedLuaFile file = { .file = handle };
  int status = lua_load(L, read_shared_lua_file, &file, chunkname, "t");
  CloseHandle(handle);
  if (file.error) {
    lua_pop(L, 1);
    lua_pushnil(L);
    push_win32_error(L, file.error);
    return 2;
  }
#else
  int status = luaL_loadfilex(L, path, "t");
  if (status == LUA_ERRFILE && errno == ENOENT) {
    lua_pushnil(L);
    lua_insert(L, -2);
    lua_pushliteral(L, "not_found");
    return 3;
  }
#endif
  if (status == LUA_OK) return 1;
  lua_pushnil(L);
  lua_insert(L, -2);
  return 2;
}

static int f_mkdir(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);

#ifdef _WIN32
  LPWSTR wpath = utfconv_utf8towc(path);
  if (wpath == NULL) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, UTFCONV_ERROR_INVALID_CONVERSION);
    return 2;
  }

  int err = _wmkdir(wpath);
  SDL_free(wpath);
#else
  int err = mkdir(path, S_IRUSR|S_IWUSR|S_IXUSR|S_IRGRP|S_IXGRP|S_IROTH|S_IXOTH);
#endif
  if (err < 0) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, strerror(errno));
    return 2;
  }

  lua_pushboolean(L, 1);
  return 1;
}


#ifndef ANVIL_HEADLESS
static int f_get_clipboard(lua_State *L) {
  char *text = SDL_GetClipboardText();
  if (!text) { return 0; }
#ifdef _WIN32
  // on windows, text-based clipboard formats must terminate with \r\n
  // we need to convert it to \n to read them properly
  // https://learn.microsoft.com/en-us/windows/win32/dataxchg/standard-clipboard-formats
  luaL_gsub(L, text, "\r\n", "\n");
#else
  lua_pushstring(L, text);
#endif
  SDL_free(text);
  return 1;
}


#ifdef _WIN32
// The clipboard's text when it has at most `max` UTF-16 units, or nil. Workers call it.
static int f_read_clipboard_text(lua_State *L) {
  lua_Integer max = luaL_checkinteger(L, 1);
  luaL_argcheck(L, max >= 0 && max <= 1 << 20, 1, "out of range");
  char *text = win32_clipboard_get_text((size_t)max);
  if (!text) return 0;
  lua_pushstring(L, text);
  free(text);
  return 1;
}
#endif


// Returns true when the clipboard has the text.
static int f_set_clipboard(lua_State *L) {
  const char *text = luaL_checkstring(L, 1);
  // The Machine server has no video subsystem. On Windows it writes the clipboard without SDL.
  if (!SDL_WasInit(SDL_INIT_VIDEO)) lua_pushboolean(L, win32_clipboard_set_text(text));
  else lua_pushboolean(L, SDL_SetClipboardText(text));
  return 1;
}


// The clipboard keeps one encoded copy for each image format until it changes again.
typedef struct {
  void *png, *bmp;
  size_t png_size, bmp_size;
} ClipboardImage;

static const char *clipboard_image_types[] = { "image/png", "image/bmp" };

static const void *clipboard_image_data(void *userdata, const char *mime_type, size_t *size) {
  ClipboardImage *image = userdata;
  bool png = SDL_strcmp(mime_type, "image/png") == 0;
  *size = png ? image->png_size : image->bmp_size;
  return png ? image->png : image->bmp;
}

static void clipboard_image_free(void *userdata) {
  ClipboardImage *image = userdata;
  SDL_free(image->png);
  SDL_free(image->bmp);
  SDL_free(image);
}

// Copy the stream's bytes, because closing a dynamic memory stream frees them.
static void *encoded_surface(SDL_Surface *surface, bool png, size_t *size) {
  SDL_IOStream *io = SDL_IOFromDynamicMem();
  if (!io) return NULL;
  void *data = NULL;
  bool saved = png ? IMG_SavePNG_IO(surface, io, false) : SDL_SaveBMP_IO(surface, io, false);
  Sint64 length = saved ? SDL_TellIO(io) : -1;
  void *bytes = SDL_GetPointerProperty(SDL_GetIOProperties(io), SDL_PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, NULL);
  if (length > 0 && bytes && (data = SDL_malloc((size_t)length))) {
    SDL_memcpy(data, bytes, (size_t)length);
    *size = (size_t)length;
  }
  SDL_CloseIO(io);
  return data;
}

// PNG keeps transparency for browsers and chat apps. BMP becomes CF_DIB on Windows for older programs.
static int f_set_clipboard_image(lua_State *L) {
  RenCache *canvas = luaL_checkudata(L, 1, API_TYPE_CANVAS);
  if (!SDL_WasInit(SDL_INIT_VIDEO)) {
    lua_pushboolean(L, false);
    lua_pushstring(L, "no video subsystem");
    return 2;
  }
  ClipboardImage *image = SDL_calloc(1, sizeof(*image));
  if (image) {
    image->png = encoded_surface(canvas->rensurface.surface, true, &image->png_size);
    image->bmp = encoded_surface(canvas->rensurface.surface, false, &image->bmp_size);
  }
  if (!image || !image->png || !image->bmp) {
    lua_pushboolean(L, false);
    lua_pushstring(L, image ? SDL_GetError() : "out of memory");
    if (image) clipboard_image_free(image);
    return 2;
  }
  if (!SDL_SetClipboardData(clipboard_image_data, clipboard_image_free, image,
      clipboard_image_types, SDL_arraysize(clipboard_image_types))) {
    lua_pushboolean(L, false);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }
  lua_pushboolean(L, true);
  return 1;
}


static int f_get_clipboard_data(lua_State *L) {
  const char *mime_type = luaL_checkstring(L, 1);
  size_t size = 0;
  void *data = SDL_GetClipboardData(mime_type, &size);
  if (!data || size == 0 || size > 64u * 1024u * 1024u) {
    SDL_free(data);
    return 0;
  }
  lua_pushlstring(L, (const char *)data, size);
  SDL_free(data);
  return 1;
}


static int f_get_primary_selection(lua_State *L) {
  char *text = SDL_GetPrimarySelectionText();
  if (!text) { return 0; }
  lua_pushstring(L, text);
  SDL_free(text);
  return 1;
}


static int f_set_primary_selection(lua_State *L) {
  const char *text = luaL_checkstring(L, 1);
  SDL_SetPrimarySelectionText(text);
  return 0;
}


#endif
static int f_get_process_id(lua_State *L) {
#ifdef _WIN32
  lua_pushinteger(L, GetCurrentProcessId());
#else
  lua_pushinteger(L, getpid());
#endif
  return 1;
}


/* system.get_process_creation_time([pid]) gives the creation time that names a running process with its ID,
   by default this process. Windows reuses process IDs. Other platforms, and a failed query, give nil. */
static int f_get_process_creation_time(lua_State *L) {
#ifdef _WIN32
  lua_Integer pid = luaL_optinteger(L, 1, GetCurrentProcessId());
  HANDLE process = pid == GetCurrentProcessId() ? GetCurrentProcess()
    : pid > 0 && pid <= UINT32_MAX ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid) : NULL;
  char created[ANVIL_PROCESS_TIME_LENGTH + 1];
  bool ok = process && anvil_process_creation_time(process, created);
  if (process && process != GetCurrentProcess()) CloseHandle(process);
  if (ok) {
    lua_pushstring(L, created);
    return 1;
  }
#endif
  lua_pushnil(L);
  return 1;
}


/* system.process_state(pid [, creation_time]) gives "running", "ended" or "unknown".
   On Windows, "running" needs the creation time from system.get_process_creation_time().
   Without it, only "ended" is proof. Other platforms check the ID only. */
static int f_process_state(lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1);
  const char *created = luaL_optstring(L, 2, NULL);
  const char *state = "unknown";
  if (pid > 0 && pid <= UINT32_MAX) {
#ifdef _WIN32
    if (created) {
      DWORD error;
      HANDLE process = anvil_process_open((DWORD)pid, created, &error);
      if (process) { CloseHandle(process); state = "running"; }
      else if (error == ERROR_PROCESS_ABORTED) state = "ended";
    } else {
      HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)pid);
      if (!process) { if (GetLastError() == ERROR_INVALID_PARAMETER) state = "ended"; }
      else {
        if (WaitForSingleObject(process, 0) == WAIT_OBJECT_0) state = "ended";
        CloseHandle(process);
      }
    }
#else
    if (kill((pid_t)pid, 0) == 0) state = "running";
    else if (errno == ESRCH) state = "ended";
#endif
  }
  lua_pushstring(L, state);
  return 1;
}


static int f_get_time(lua_State *L) {
  double n = SDL_GetPerformanceCounter() / (double) SDL_GetPerformanceFrequency();
  lua_pushnumber(L, n);
  return 1;
}

// Bytes of this process's private memory in RAM, as Task Manager's Memory column shows them,
// or nil where the platform does not tell.
#ifndef ANVIL_HEADLESS
// Seconds since the user last used the keyboard or the pointer in any application. 0 where the platform does not tell.
static int f_get_idle_time(lua_State *L) {
  double seconds = 0;
#ifdef _WIN32
  LASTINPUTINFO info = {.cbSize = sizeof(info)};
  // Both ticks wrap after 49 days, so subtract them as 32-bit values.
  if (GetLastInputInfo(&info)) seconds = (DWORD)(GetTickCount() - info.dwTime) / 1000.0;
#endif
  lua_pushnumber(L, seconds);
  return 1;
}

static int f_get_private_memory(lua_State *L) {
  AnvilProcessMemory memory = anvil_memory_process();
  if (memory.available) {
    lua_pushinteger(L, (lua_Integer) memory.private_working_set_bytes);
    return 1;
  }
  lua_pushnil(L);
  return 1;
}

static int f_timing_capture(lua_State *L) {
  const char *base = luaL_checkstring(L, 1);
  char path[32768];
  if (strlen(base) > sizeof(path) - 32) return luaL_error(L, "timing capture path too long");
  SDL_snprintf(path, sizeof(path), "%s%s", base, *base ? "_native.csv" : "");
  if (!*base) anvil_hosted_surface_timing_capture(base);
  bool ok = anvil_timing_capture(path);
  if (ok && *base) anvil_hosted_surface_timing_capture(base);
  lua_pushboolean(L, ok);
  return 1;
}


static int f_set_native_single_instance_enabled(lua_State *L) {
  bool enabled = lua_toboolean(L, 1);
  anvil_single_instance_set_enabled(enabled);
  return 0;
}

static int f_is_hosted_surface(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_active());
  return 1;
}

static int f_is_session_ending(lua_State *L) {
  /* CLI commands need no notification window. A Project starts it when Terminal handling needs it. */
  anvil_session_end_init(false);
  lua_pushboolean(L, anvil_session_end_pending());
  return 1;
}

static int f_session_end_generation(lua_State *L) {
  anvil_session_end_init(false);
  lua_pushinteger(L, anvil_session_end_generation());
  return 1;
}

/* Call after the shell-loss save. True: the Project waits for the next shell to adopt it. */
static int f_await_shell_adoption(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_await_adoption());
  return 1;
}


#endif
static int f_sleep(lua_State *L) {
  double n = luaL_checknumber(L, 1);
  anvil_lua_memory_sample(L, n >= 1);
  if (n < 0) n = 0;
#ifdef ANVIL_HEADLESS
  SDL_Delay(n * 1000);
#else
  uint64_t start_ns = SDL_GetTicksNS();
  anvil_timing_note("sleep-begin", 0, (uint64_t)(n * 1000000), 0);
  SDL_Delay(n * 1000);
  anvil_timing_note("sleep-end", 0, 0, 0);
  uint64_t end_ns = SDL_GetTicksNS();
  anvil_resize_diag_log(&(AnvilResizeDiagEvent){
    .category = "lua_sleep",
    .name = "system.sleep",
    .live_resize = anvil_resize_diag_live_resize(),
    .queue_depth = system_pending_event_count(),
    .ms_a = n * 1000.0,
    .ms_b = anvil_resize_diag_ticks_to_ms(start_ns, end_ns)
  });
#endif
  return 0;
}


#ifndef ANVIL_HEADLESS
/* Like sleep, but a hosted Project wakes early when the shell sends a resize or input. */
static int f_idle(lua_State *L) {
  double n = luaL_checknumber(L, 1);
  if (n < 0) n = 0;
  if (anvil_hosted_surface_active()) {
    anvil_lua_memory_sample(L, n >= 1);
    anvil_timing_note("idle-begin", 0, (uint64_t)(n * 1000000), 0);
    lua_pushboolean(L, anvil_hosted_surface_wait_inbound(n));
    anvil_timing_note("idle-end", 0, 0, 0);
    return 1;
  }
  f_sleep(L);
  lua_pushboolean(L, false);
  return 1;
}


static int f_exec(lua_State *L) {
  size_t len;
  const char *cmd = luaL_checklstring(L, 1, &len);
  char *buf = SDL_malloc(len + 32);
  if (!buf) { luaL_error(L, "buffer allocation failed"); }
#if _WIN32
  sprintf(buf, "cmd /c \"%s\"", cmd);
  WinExec(buf, SW_HIDE);
#else
  sprintf(buf, "%s &", cmd);
  int res = system(buf);
  (void) res;
#endif
  SDL_free(buf);
  return 0;
}

#ifdef _WIN32
// Ask about an extension, not a file. This does not open the target.
static int f_default_app_name(lua_State *L) {
  LPWSTR extension = utfconv_utf8towc(luaL_checkstring(L, 1));
  WCHAR name[512];
  DWORD length = sizeof(name) / sizeof(*name);
  HRESULT hr = extension && extension[0] == L'.' ? AssocQueryStringW(ASSOCF_INIT_IGNOREUNKNOWN,
    ASSOCSTR_FRIENDLYAPPNAME, extension, L"open", name, &length) : E_FAIL;
  SDL_free(extension);
  if (hr == S_OK && length > 1) {
    char *text = utfconv_wctoutf8(name);
    lua_pushstring(L, text);
    SDL_free(text);
    return 1;
  }
  return 0;
}

// Like Explorer, start a file in its own folder. A program can need the files beside it.
// Returns NULL for a URL, a folder or a relative path. The caller frees the result.
static LPWSTR file_directory(LPCWSTR path) {
  DWORD attributes = PathIsRelativeW(path) ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(path);
  if (attributes == INVALID_FILE_ATTRIBUTES || (attributes & FILE_ATTRIBUTE_DIRECTORY)) return NULL;
  LPWSTR directory = SDL_wcsdup(path);
  if (!directory) return NULL;
  size_t length = SDL_wcslen(directory);
  while (length && directory[length - 1] != L'\\' && directory[length - 1] != L'/') length--;
  // Keep the separator: "C:" without it is not the root folder.
  directory[length] = L'\0';
  return directory;
}

static int f_open_in_system(lua_State *L) {
  const char *resource = luaL_checkstring(L, 1);
  LPWSTR wide = utfconv_utf8towc(resource);
  if (!wide) {
    lua_pushboolean(L, false);
    return 1;
  }
  BOOL opened;
  if (lua_toboolean(L, 2)) {
    HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    OPENASINFO info = { wide, NULL, OAIF_EXEC | OAIF_ALLOW_REGISTRATION };
    HRESULT hr = SHOpenWithDialog(NULL, &info);
    if (SUCCEEDED(com)) CoUninitialize();
    opened = SUCCEEDED(hr) || hr == HRESULT_FROM_WIN32(ERROR_CANCELLED);
  } else {
    LPWSTR directory = file_directory(wide);
    opened = (INT_PTR)ShellExecuteW(NULL, L"open", wide, NULL, directory, SW_SHOWNORMAL) > 32;
    SDL_free(directory);
  }
  SDL_free(wide);
  lua_pushboolean(L, opened);
  return 1;
}

// Explorer opens the parent folder with the item selected. An open window for that folder is reused.
static int f_show_in_folder(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  LPWSTR wide = utfconv_utf8towc(path);
  if (!wide) {
    lua_pushboolean(L, false);
    return 1;
  }
  for (LPWSTR c = wide; *c; c++) if (*c == L'/') *c = L'\\';
  HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  PIDLIST_ABSOLUTE item = ILCreateFromPathW(wide);
  SDL_free(wide);
  HRESULT shown = item ? SHOpenFolderAndSelectItems(item, 0, NULL, 0) : E_FAIL;
  if (item) ILFree(item);
  if (SUCCEEDED(com)) CoUninitialize();
  lua_pushboolean(L, SUCCEEDED(shown));
  return 1;
}

// Registry access for File Types. Each key path is relative to HKEY_CURRENT_USER, so no call needs admin rights.
// An empty or nil value name is the key's default value.

static LPWSTR registry_name(lua_State *L, int index) {
  return utfconv_utf8towc(luaL_optstring(L, index, ""));
}

// A table of the key's string values by name, or nil when the key does not exist. Other value types read as "".
// Names and values that do not fit the buffers are left out.
static int f_get_registry_values(lua_State *L) {
  LPWSTR path = registry_name(L, 1);
  HKEY key = NULL;
  LSTATUS status = path ? RegOpenKeyExW(HKEY_CURRENT_USER, path, 0, KEY_QUERY_VALUE, &key) : ERROR_INVALID_PARAMETER;
  SDL_free(path);
  if (status != ERROR_SUCCESS) {
    lua_pushnil(L);
    return 1;
  }
  lua_newtable(L);
  wchar_t name[1024];
  BYTE data[8192];
  for (DWORD i = 0;; i++) {
    DWORD name_len = sizeof(name) / sizeof(name[0]), data_len = sizeof(data) - sizeof(wchar_t), type = 0;
    status = RegEnumValueW(key, i, name, &name_len, NULL, &type, data, &data_len);
    if (status == ERROR_NO_MORE_ITEMS) break;
    if (status != ERROR_SUCCESS) continue;
    char *utf8_name = utfconv_wctoutf8(name);
    if (!utf8_name) continue;
    char *utf8_value = NULL;
    if (type == REG_SZ || type == REG_EXPAND_SZ) {
      data[data_len] = 0;
      data[data_len + 1] = 0;
      utf8_value = utfconv_wctoutf8((LPCWSTR) data);
    }
    lua_pushstring(L, utf8_value ? utf8_value : "");
    lua_setfield(L, -2, utf8_name);
    SDL_free(utf8_value);
    SDL_free(utf8_name);
  }
  RegCloseKey(key);
  return 1;
}

// Set a string value, and make its key when it does not exist.
static int f_set_registry_value(lua_State *L) {
  LPWSTR path = registry_name(L, 1), name = registry_name(L, 2);
  LPWSTR value = utfconv_utf8towc(luaL_checkstring(L, 3));
  HKEY key = NULL;
  LSTATUS status = ERROR_INVALID_PARAMETER;
  if (path && name && value) {
    status = RegCreateKeyExW(HKEY_CURRENT_USER, path, 0, NULL, 0, KEY_SET_VALUE, NULL, &key, NULL);
  }
  if (status == ERROR_SUCCESS) {
    status = RegSetValueExW(key, name, 0, REG_SZ, (const BYTE *) value, (DWORD) ((wcslen(value) + 1) * sizeof(wchar_t)));
    RegCloseKey(key);
  }
  SDL_free(path);
  SDL_free(name);
  SDL_free(value);
  lua_pushboolean(L, status == ERROR_SUCCESS);
  return 1;
}

// Delete a value. A value or key that does not exist counts as deleted.
static int f_delete_registry_value(lua_State *L) {
  LPWSTR path = registry_name(L, 1), name = registry_name(L, 2);
  LSTATUS status = path && name ? RegDeleteKeyValueW(HKEY_CURRENT_USER, path, name) : ERROR_INVALID_PARAMETER;
  SDL_free(path);
  SDL_free(name);
  lua_pushboolean(L, status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND);
  return 1;
}

// Delete a key with all its subkeys and values. A key that does not exist counts as deleted.
static int f_delete_registry_key(lua_State *L) {
  LPWSTR path = registry_name(L, 1);
  LSTATUS status = path && *path ? RegDeleteTreeW(HKEY_CURRENT_USER, path) : ERROR_INVALID_PARAMETER;
  if (status == ERROR_SUCCESS) status = RegDeleteKeyW(HKEY_CURRENT_USER, path);
  SDL_free(path);
  lua_pushboolean(L, status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND);
  return 1;
}

// Tell Explorer that file associations changed, so it shows new icons and Open With entries.
static int f_notify_file_types_changed(lua_State *L) {
  (void) L;
  SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, NULL, NULL);
  return 0;
}
#endif

static int f_set_window_opacity(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_pushboolean(L, anvil_window_opacity(ren, luaL_checknumber(L, 2))); return 1;
}
static int f_get_window_process_id(lua_State *L) {
#ifdef _WIN32
  lua_pushinteger(L, anvil_hosted_surface_active() ? anvil_hosted_surface_shell_pid() : GetCurrentProcessId());
#else
  lua_pushinteger(L, getpid());
#endif
  return 1;
}
static int f_get_window_controls(lua_State *L) {
  if (!anvil_hosted_surface_active()) return 0;
  int x, y, w, h; anvil_hosted_surface_controls(&x, &y, &w, &h);
  lua_pushinteger(L, x); lua_pushinteger(L, y); lua_pushinteger(L, w); lua_pushinteger(L, h); return 4;
}
static int f_get_window_content_x(lua_State *L) {
  lua_pushinteger(L, anvil_hosted_surface_content_x());
  return 1;
}
/* True when the Sidebar draws its Window's wallpaper, because the Window has no Project. */
static int f_draws_window_backdrop(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_backdrop());
  return 1;
}
static int f_set_surface_overlay(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  uint32_t overlay = 0;
  if (!lua_isnoneornil(L, 2)) {
    uint32_t channel[4];
    for (int i = 0; i < 4; i++) {
      lua_Number value = luaL_checknumber(L, i + 2);
      channel[i] = (uint32_t)(value < 0 ? 0 : value > 255 ? 255 : value);
    }
    overlay = channel[0] | channel[1] << 8 | channel[2] << 16 | channel[3] << 24;
  }
  /* The optional areas that the shell shows above the other layer: a list of {x, y, w, h} in surface pixels. A
   * Project's areas show above the Sidebar while its overlay covers it; a Sidebar's areas are its popup. */
  AnvilSurfaceArea raised[ANVIL_SURFACE_RAISED_MAX] = {0};
  int count = 0;
  if (!lua_isnoneornil(L, 6)) {
    luaL_checktype(L, 6, LUA_TTABLE);
    count = (int)lua_rawlen(L, 6);
    luaL_argcheck(L, count <= ANVIL_SURFACE_RAISED_MAX, 6, "too many raised areas");
    for (int i = 0; i < count; i++) {
      lua_rawgeti(L, 6, i + 1);
      luaL_checktype(L, -1, LUA_TTABLE);
      int32_t *field[] = {&raised[i].x, &raised[i].y, &raised[i].w, &raised[i].h};
      for (int j = 0; j < 4; j++) {
        lua_rawgeti(L, -1, j + 1);
        *field[j] = (int32_t)luaL_checknumber(L, -1);
        lua_pop(L, 1);
      }
      lua_pop(L, 1);
    }
  }
  anvil_hosted_surface_set_overlay(ren->cache.window, overlay, raised, count);
  return 0;
}
/* set_surface_peek(window, x, y, w, h) names the Peek Pane's area in the published frame; no area names none. */
static int f_set_surface_peek(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  AnvilSurfaceArea area = {0};
  if (!lua_isnoneornil(L, 2)) {
    area.x = (int32_t)luaL_checknumber(L, 2);
    area.y = (int32_t)luaL_checknumber(L, 3);
    area.w = (int32_t)luaL_checknumber(L, 4);
    area.h = (int32_t)luaL_checknumber(L, 5);
  }
  anvil_hosted_surface_set_peek_area(ren->cache.window, area);
  return 0;
}
/* A D3D11 Sidebar surface is drawn on a transparent clear and blended by the shell. */
static int f_is_surface_transparent(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_sidebar() && anvil_d3d11_enabled());
  return 1;
}
static int f_get_startup_path_arguments(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  int count = (int)lua_rawlen(L, 1), output = 0;
  bool option_value = false;
  lua_newtable(L);
  int table = lua_gettop(L);
  for (int i = 2; i <= count; i++) {
    lua_rawgeti(L, 1, i);
    const char *arg = luaL_checkstring(L, -1);
    if (option_value) option_value = false;
    else if (arg[0] == '-') option_value = anvil_cli_option_value(arg);
    else { lua_pushvalue(L, -1); lua_rawseti(L, table, ++output); }
    lua_pop(L, 1);
  }
  return 1;
}

/* Call before an exit that leaves this Project to another instance. A shell keeps the Window open. */
static int f_hand_off_project(lua_State *L) {
  (void)L;
  anvil_hosted_surface_hand_off();
  return 0;
}

static int f_project_close_decision(lua_State *L) {
  static const char *const names[] = {"pending", "waiting", "cancelled", "accepted", NULL};
  int decision = luaL_checkoption(L, 1, NULL, names);
  if (anvil_hosted_surface_active()) anvil_hosted_surface_close_decision(decision);
  return 0;
}

static int f_request_terminal_quit(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_terminal_quit_query());
  return 1;
}

static int f_terminal_quit_choice(lua_State *L) {
  static const char *const names[] = {"keep", "end", NULL};
  int choice = luaL_checkoption(L, 1, NULL, names);
  anvil_hosted_surface_terminal_quit_choice(ANVIL_SURFACE_TERMINAL_QUIT_KEEP + choice);
  return 0;
}

static int terminalquit_callback(lua_State *L, SDL_Event *event) {
  static const char *const names[] = {"project", "ask", "keep", "end", "ask_all"};
  lua_pushliteral(L, "terminalquit");
  lua_pushstring(L, names[event->user.code]);
  return 2;
}

static int f_select_project(lua_State *L) {
  size_t size = 0;
  const char *path = luaL_checklstring(L, 1, &size);
  luaL_argcheck(L, size > 0 && size < 32768 && !memchr(path, 0, size), 1, "invalid Project path");
  lua_pushboolean(L, anvil_hosted_surface_select_project(path));
  return 1;
}

static bool valid_terminal_id(const char *id, size_t size) {
  return size == 32 && strspn(id, "0123456789abcdef") == 32;
}

/* The Project's Pane report as Lua table text. Returns false outside a shell or when the shell cannot take it. */
static int f_set_project_panes(lua_State *L) {
  size_t size = 0;
  const char *panes = luaL_checklstring(L, 1, &size);
  luaL_argcheck(L, size < ANVIL_SURFACE_PANES_MAX && !memchr(panes, 0, size), 1, "invalid Pane report");
  lua_pushboolean(L, anvil_hosted_surface_set_panes(panes));
  return 1;
}

static int f_pane_request(lua_State *L) {
  static const char *const routes[] = {"select", "direct", "pointer", "sidebar", NULL};
  uint32_t route = 1 + luaL_checkoption(L, 1, NULL, routes);
  size_t path_size = 0, text_size = 0;
  const char *path = route == ANVIL_SURFACE_PANE_ROUTE_POINTER ? NULL : luaL_checklstring(L, 2, &path_size);
  const char *text = luaL_checklstring(L, 3, &text_size);
  luaL_argcheck(L, route != ANVIL_SURFACE_PANE_ROUTE_POINTER || lua_isnil(L, 2), 2, "expected nil");
  luaL_argcheck(L, !path || (path_size && path_size < 32768 && !memchr(path, 0, path_size)), 2, "invalid Project path");
  luaL_argcheck(L, text_size && !memchr(text, 0, text_size), 3, "invalid Pane request");
  lua_Integer x = luaL_optinteger(L, 4, 0), y = luaL_optinteger(L, 5, 0);
  luaL_argcheck(L, x >= INT32_MIN && x <= INT32_MAX, 4, "invalid pointer");
  luaL_argcheck(L, y >= INT32_MIN && y <= INT32_MAX, 5, "invalid pointer");
  lua_pushboolean(L, anvil_hosted_surface_pane_request(route, path, text, (int)x, (int)y));
  return 1;
}

/* Returns false outside a shell, which has no Project Sidebar. */
static int f_toggle_project_sidebar(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_toggle_sidebar());
  return 1;
}

/* Returns false outside a shell. The shell answers with an "altnavigation" event and the new state. */
static int f_toggle_alt_navigation(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_toggle_alt_navigation());
  return 1;
}

/* These Window commands return false outside a shell. */
static int f_close_current_window(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_close_current_window());
  return 1;
}

static int f_close_all_windows(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_close_all_windows());
  return 1;
}

static int f_restart_all_windows(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_restart_all_windows());
  return 1;
}

static int f_reopen_closed_window(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_reopen_closed_window());
  return 1;
}

static int f_focus_project_sidebar(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_focus_sidebar(lua_toboolean(L, 1)));
  return 1;
}

/* Sidebar only. peek_project(project_id, pane_number, direction, row_top, row_bottom) shows a row's content in the
 * Project area; a nil project_id shows the Selected Project. commit_peek() keeps the shown frame for the selection
 * that follows. */
static int f_peek_project(lua_State *L) {
  lua_Integer project = luaL_optinteger(L, 1, 0), pane = luaL_optinteger(L, 2, 0);
  luaL_argcheck(L, project >= 0 && project <= UINT32_MAX, 1, "invalid Project id");
  luaL_argcheck(L, pane >= 0 && pane <= UINT32_MAX, 2, "invalid Pane number");
  lua_pushboolean(L, anvil_hosted_surface_peek((uint32_t)project, (uint32_t)pane, (int)luaL_optinteger(L, 3, 0),
                                               (int)luaL_optnumber(L, 4, 0), (int)luaL_optnumber(L, 5, 0), false));
  return 1;
}

static int f_commit_peek(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_peek(0, 0, 0, 0, 0, true));
  return 1;
}

/* The Pane number that a Peek shows in this Project, or nil. */
static int f_get_peek_pane(lua_State *L) {
  uint32_t pane = anvil_hosted_surface_peek_pane();
  if (pane) lua_pushinteger(L, pane); else lua_pushnil(L);
  return 1;
}

static int f_select_terminal(lua_State *L) {
  size_t path_size = 0, id_size = 0;
  const char *path = luaL_checklstring(L, 1, &path_size);
  const char *id = luaL_checklstring(L, 2, &id_size);
  luaL_argcheck(L, path_size > 0 && path_size < 32767 && !memchr(path, 0, path_size), 1, "invalid Project path");
  luaL_argcheck(L, valid_terminal_id(id, id_size), 2, "invalid Terminal Session id");
  lua_pushboolean(L, anvil_hosted_surface_select_terminal(path, id));
  return 1;
}

/* Returns false outside a shell, where no other process shows this Color Theme. */
static int f_color_theme_saved(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_color_theme_saved());
  return 1;
}

/* Returns false outside a shell, where no other process shows Simple Mode. */
static int f_simple_mode_saved(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_simple_mode_saved(lua_toboolean(L, 1)));
  return 1;
}

/* Returns false outside a shell, where no other Project shows this Zoom. */
static int f_zoom_saved(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_zoom_saved(luaL_checknumber(L, 1), luaL_checknumber(L, 2)));
  return 1;
}

/* Each field is an {r, g, b[, a]} colour; alpha defaults to 255. */
static uint32_t check_shell_color(lua_State *L, int table, const char *field) {
  lua_getfield(L, table, field);
  if (!lua_istable(L, -1)) luaL_error(L, "shell colour %s must be a table", field);
  uint32_t color = 0;
  for (int i = 0; i < 4; i++) {
    lua_rawgeti(L, -1, i + 1);
    lua_Number value = i == 3 && lua_isnil(L, -1) ? 255 : luaL_checknumber(L, -1);
    color |= (uint32_t)(value < 0 ? 0 : value > 255 ? 255 : value) << (8 * i);
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  return color;
}

static int f_preview_color_theme(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_preview_color_theme(luaL_checkstring(L, 1)));
  return 1;
}

static int f_set_shell_colors(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  AnvilSurfaceShellColors colors = {
      check_shell_color(L, 1, "background"),  check_shell_color(L, 1, "button"),
      check_shell_color(L, 1, "text"),        check_shell_color(L, 1, "inactive_text"),
      check_shell_color(L, 1, "hover"),       check_shell_color(L, 1, "pressed"),
      check_shell_color(L, 1, "close_hover"), check_shell_color(L, 1, "close_pressed"),
      check_shell_color(L, 1, "close_text"),
      check_shell_color(L, 1, "card"),        check_shell_color(L, 1, "card_border"),
      check_shell_color(L, 1, "card_shadow"), check_shell_color(L, 1, "card_button"),
      check_shell_color(L, 1, "accent"),      check_shell_color(L, 1, "accent_text")};
  lua_pushboolean(L, anvil_hosted_surface_set_shell_colors(&colors));
  return 1;
}

static int f_new_anvil_window(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_new_window());
  return 1;
}

static int f_get_anvil_window_id(lua_State *L) {
  lua_pushinteger(L, anvil_hosted_surface_window_id());
  return 1;
}
static int f_sidebar_surfaces(lua_State *L) {
  uint32_t ids[64]; bool removed[64];
  size_t count = anvil_hosted_surface_sidebar_views(ids, removed, 64);
  lua_createtable(L, count, 0);
  for (size_t i = 0; i < count; i++) {
    lua_createtable(L, 0, 2);
    lua_pushinteger(L, ids[i]); lua_setfield(L, -2, "id");
    lua_pushboolean(L, removed[i]); lua_setfield(L, -2, "removed");
    lua_rawseti(L, -2, i + 1);
  }
  return 1;
}
static int f_activate_sidebar_surface(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_sidebar_activate((uint32_t)luaL_checkinteger(L, 1)));
  return 1;
}
static int f_move_project(lua_State *L) {
  lua_Integer project = luaL_checkinteger(L, 1), target = luaL_checkinteger(L, 2);
  luaL_argcheck(L, project > 0 && project <= UINT32_MAX, 1, "invalid Project ID");
  luaL_argcheck(L, target >= 0 && target <= UINT32_MAX, 2, "invalid target Window ID");
  lua_pushboolean(L, anvil_hosted_surface_move_project((uint32_t)project, (uint32_t)target));
  return 1;
}
static int f_reorder_project(lua_State *L) {
  lua_Integer row = luaL_checkinteger(L, 1), anchor = luaL_checkinteger(L, 2);
  luaL_argcheck(L, row > 0 && row <= UINT32_MAX, 1, "invalid row ID");
  luaL_argcheck(L, anchor > 0 && anchor <= UINT32_MAX, 2, "invalid anchor row ID");
  lua_pushboolean(L, anvil_hosted_surface_reorder_project((uint32_t)row, (uint32_t)anchor, lua_toboolean(L, 3)));
  return 1;
}
static int f_open_project_window(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  lua_pushboolean(L, anvil_hosted_surface_open_project_window(path));
  return 1;
}
static int f_open_project_picker(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_open_project_picker());
  return 1;
}
static int f_unload_project(lua_State *L) {
  size_t size = 0;
  const char *path = luaL_checklstring(L, 1, &size);
  luaL_argcheck(L, size > 0 && size < 32768 && !memchr(path, 0, size), 1, "invalid Project path");
  lua_pushboolean(L, anvil_hosted_surface_unload_project(path));
  return 1;
}
static int f_load_project(lua_State *L) {
  size_t size = 0;
  const char *path = luaL_checklstring(L, 1, &size);
  luaL_argcheck(L, size > 0 && size < 32768 && !memchr(path, 0, size), 1, "invalid Project path");
  lua_pushboolean(L, anvil_hosted_surface_load_project(path));
  return 1;
}
static int f_publish_project_sidebar(lua_State *L) {
  size_t directory_size, source_size;
  const char *directory = luaL_checklstring(L, 1, &directory_size);
  const char *source = luaL_checklstring(L, 2, &source_size);
  luaL_argcheck(
      L, directory_size > 0 && directory_size < 32768 && !memchr(directory, 0, directory_size), 1,
      "invalid user directory");
  luaL_argcheck(L,
                source_size > 0 && source_size < ANVIL_SURFACE_MAX_PAYLOAD &&
                    !memchr(source, 0, source_size),
                2, "invalid recent source");
  lua_pushboolean(L, anvil_hosted_surface_sidebar_source(directory, source));
  return 1;
}
static int f_request_project_sidebar(lua_State *L) {
  lua_Integer offset = luaL_optinteger(L, 1, 0);
  luaL_argcheck(L, offset >= 0 && offset <= 256 * 33, 1, "invalid Sidebar offset");
  lua_pushboolean(L, anvil_hosted_surface_sidebar_query((int)offset, lua_toboolean(L, 2)));
  return 1;
}
static int projectsidebar_callback(lua_State *L, SDL_Event *event) {
  lua_pushstring(L, "projectsidebar");
  lua_pushstring(L, event->user.data1);
  free(event->user.data1);
  return 2;
}
static int terminaleditor_callback(lua_State *L, SDL_Event *event) {
  const char *payload = event->user.data1;
  lua_pushstring(L, "terminaleditor");
  lua_pushstring(L, payload);
  lua_newtable(L);
  int index = 1;
  for (size_t offset = ANVIL_SURFACE_TERMINAL_ID_LEN + 1; offset < (size_t)event->user.code;) {
    lua_pushstring(L, payload + offset);
    lua_rawseti(L, -2, index++);
    offset += strlen(payload + offset) + 1;
  }
  free(event->user.data1);
  return 3;
}
static int f_complete_pane_request(lua_State *L) {
  anvil_hosted_surface_complete_pane_request((uint64_t)luaL_checkinteger(L, 1));
  return 0;
}

static int f_notify_runtime_ready(lua_State *L) {
  anvil_hosted_surface_runtime_ready();
  return 0;
}

static int panerequest_callback(lua_State *L, SDL_Event *event) {
  AnvilSurfacePaneDelivery *delivery = event->user.data1;
  lua_pushstring(L, "panerequest");
  lua_pushstring(L, (const char *)(delivery + 1));
  lua_pushinteger(L, delivery->x);
  lua_pushinteger(L, delivery->y);
  lua_pushinteger(L, delivery->request);
  free(event->user.data1);
  return 5;
}
static int colorthemechanged_callback(lua_State *L, SDL_Event *event) {
  (void)event;
  lua_pushstring(L, "colorthemechanged");
  return 1;
}
static int imagedecoded_callback(lua_State *L, SDL_Event *event) {
  (void)event;
  lua_pushstring(L, "imagedecoded");
  return 1;
}
static int altnavigation_callback(lua_State *L, SDL_Event *event) {
  lua_pushstring(L, "altnavigation");
  lua_pushboolean(L, event->user.code != 0);
  return 2;
}
static int simplemodechanged_callback(lua_State *L, SDL_Event *event) {
  lua_pushstring(L, "simplemodechanged");
  lua_pushboolean(L, event->user.code != 0);
  return 2;
}
static int zoomwheel_callback(lua_State *L, SDL_Event *event) {
  lua_pushstring(L, "zoomwheel");
  lua_pushinteger(L, event->user.code);
  return 2;
}
static int zoomchanged_callback(lua_State *L, SDL_Event *event) {
  AnvilSurfaceZoom zoom;
  memcpy(&zoom, event->user.data1, sizeof(zoom));
  free(event->user.data1);
  lua_pushstring(L, "zoomchanged");
  lua_pushnumber(L, zoom.interface_zoom);
  lua_pushnumber(L, zoom.code_zoom);
  return 3;
}
static int colorthemepreview_callback(lua_State *L, SDL_Event *event) {
  lua_pushstring(L, "colorthemepreview");
  lua_pushstring(L, event->user.data1);
  free(event->user.data1);
  return 2;
}
static int projectsidebarchanged_callback(lua_State *L, SDL_Event *event) {
  (void)event;
  lua_pushstring(L, "projectsidebarchanged");
  return 1;
}
static int f_test_surface_failure(lua_State *L) {
  const char *enabled = SDL_getenv("ANVIL_SURFACE_FAULT_PROBE");
  luaL_argcheck(L, enabled && !strcmp(enabled, "1") && anvil_hosted_surface_active(), 1, "isolated hosted surface probe is disabled");
  const char *fault = luaL_checkstring(L, 1);
  luaL_argcheck(L,
                !strcmp(fault, "device") || !strcmp(fault, "texture") || !strcmp(fault, "stale") ||
                    !strcmp(fault, "malformed") || !strcmp(fault, "project-release") || !strcmp(fault, "window-size"),
                1, "unknown surface fault");
  if (!strcmp(fault, "device"))
    anvil_d3d11_test_sync_failure(false);
  else if (!strcmp(fault, "texture"))
    anvil_d3d11_test_texture_failure();
  else if (!strcmp(fault, "window-size"))
    anvil_hosted_surface_test_window_size();
  else if (!strcmp(fault, "project-release")) {
    if (anvil_d3d11_enabled())
      anvil_d3d11_test_sync_failure(true);
    else
      anvil_hosted_surface_test_memory_release_failure();
  } else
    anvil_hosted_surface_test_packet(!strcmp(fault, "stale"));
  return 0;
}
static int f_is_sidebar_surface(lua_State *L) {
  lua_pushboolean(L, anvil_hosted_surface_sidebar());
  return 1;
}


typedef void (*fptr)(void);

typedef struct lua_function_node {
  const char *symbol;
  fptr address;
} lua_function_node;

#define P(FUNC) { "lua_" #FUNC, (fptr)(lua_##FUNC) }
#define U(FUNC) { "luaL_" #FUNC, (fptr)(luaL_##FUNC) }
#define S(FUNC) { #FUNC, (fptr)(FUNC) }
static void* api_require(const char* symbol) {
  static const lua_function_node nodes[] = {
    #if LUA_VERSION_NUM == 501 || LUA_VERSION_NUM == 502 || LUA_VERSION_NUM == 503 || LUA_VERSION_NUM == 504
    U(addlstring), U(addstring), U(addvalue), U(argerror), U(buffinit),
    U(callmeta), U(checkany), U(checkinteger), U(checklstring),
    U(checknumber), U(checkoption), U(checkstack), U(checktype),
    U(checkudata), U(error), U(getmetafield), U(gsub), U(loadstring),
    U(newmetatable), U(newstate), U(openlibs), U(optinteger), U(optlstring),
    U(optnumber), U(pushresult), U(ref), U(unref), U(where), P(atpanic),
    P(checkstack), P(close), P(concat), P(createtable), P(dump), P(error),
    P(gc), P(getallocf), P(getfield), P(gethook), P(gethookcount),
    P(gethookmask), P(getinfo), P(getlocal), P(getmetatable), P(getstack),
    P(gettable), P(gettop), P(getupvalue), P(iscfunction), P(isnumber),
    P(isstring), P(isuserdata), P(load), P(newstate), P(newthread), P(next),
    P(pushboolean), P(pushcclosure), P(pushfstring), P(pushinteger),
    P(pushlightuserdata), P(pushlstring), P(pushnil), P(pushnumber),
    P(pushstring), P(pushthread), P(pushvalue), P(pushvfstring), P(rawequal),
    P(rawget), P(rawgeti), P(rawset), P(rawseti), P(resume), P(setallocf),
    P(setfield), P(sethook), P(setlocal), P(setmetatable), P(settable),
    P(settop), P(setupvalue), P(status), P(toboolean), P(tocfunction),
    P(tolstring), P(topointer), P(tothread), P(touserdata), P(type),
    P(typename), P(xmove), S(luaopen_base), S(luaopen_debug), S(luaopen_io),
    S(luaopen_math), S(luaopen_os), S(luaopen_package), S(luaopen_string),
    S(luaopen_table), S(api_load_libs), P(newuserdatauv), P(getiuservalue),
    P(setiuservalue), S(LUA_REGISTRYINDEX),
    #endif
    #if LUA_VERSION_NUM == 502 || LUA_VERSION_NUM == 503 || LUA_VERSION_NUM == 504
    U(buffinitsize), U(checkversion_), U(execresult), U(fileresult),
    U(getsubtable), U(len), U(loadbufferx), U(loadfilex), U(prepbuffsize),
    U(pushresultsize), U(requiref), U(setfuncs), U(setmetatable),
    U(testudata), U(tolstring), U(traceback), P(absindex), P(arith),
    P(callk), P(compare), P(copy), P(getglobal), P(len), P(pcallk),
    P(rawgetp), P(rawlen), P(rawsetp), P(setglobal), P(tointegerx),
    P(tonumberx), P(upvalueid), P(upvaluejoin), P(version), P(yieldk),
    S(luaopen_coroutine),
    /* From macros to functions */
    U(bufflen), U(buffaddr), U(addchar), U(addsize), U(buffsub), U(prepbuffer),
    #endif
    #if LUA_VERSION_NUM == 501 || LUA_VERSION_NUM == 502 || LUA_VERSION_NUM == 503
    P(newuserdata),
    #endif
    #if LUA_VERSION_NUM == 503 || LUA_VERSION_NUM == 504
    P(geti), P(isinteger), P(isyieldable), P(rotate), P(seti),
    P(stringtonumber), S(luaopen_utf8),
    #endif
    #if LUA_VERSION_NUM == 502 || LUA_VERSION_NUM == 503
    P(getuservalue), P(setuservalue), S(luaopen_bit32),
    #endif
    #if LUA_VERSION_NUM == 501 || LUA_VERSION_NUM == 502
    P(insert), P(remove), P(replace),
    #endif
    #if LUA_VERSION_NUM == 504
    U(addgsub), U(typeerror), P(closeslot), P(resetthread), P(setcstacklimit),
    P(setwarnf), P(toclose), P(warning),
    #endif
    #if LUA_VERSION_NUM == 502
    U(checkunsigned), U(optunsigned), P(getctx), P(pushunsigned),
    P(tounsignedx),
    #endif
    #if LUA_VERSION_NUM == 501
    U(findtable), U(loadbuffer), U(loadfile), U(openlib), U(prepbuffer),
    U(register), U(typerror), P(call), P(cpcall), P(equal), P(getfenv),
    P(lessthan), P(objlen), P(pcall), P(setfenv), P(setlevel), P(tointeger),
    P(tonumber), P(yield),
    #endif
    #ifdef LUA_JIT
    U(checkversion_), U(execresult), U(fileresult), U(getsubtable),
    U(len), U(loadbufferx), U(loadfilex), U(prepbuffsize), U(requiref),
    U(setfuncs), U(setmetatable), U(testudata), U(tolstring), U(traceback),
    P(absindex), P(arith), P(compare), P(copy), P(getglobal), P(len),
    P(rawgetp), P(rawsetp), P(setglobal), P(tointegerx), P(tonumberx),
    P(upvalueid), P(upvaluejoin), P(version), P(geti), P(isinteger),
    P(isyieldable), P(rotate), P(seti), P(stringtonumber), P(getuservalue),
    P(setuservalue), U(typeerror), U(buffinitsize), U(bufflen), U(buffaddr),
    U(addchar), U(addsize), U(buffsub), U(addstring), U(pushresultsize),
    #endif
  };
  for (size_t i = 0; i < sizeof(nodes) / sizeof(lua_function_node); ++i) {
    if (strcmp(nodes[i].symbol, symbol) == 0)
      return *(void**)(&nodes[i].address);
  }
  return NULL;
}

static int f_library_gc(lua_State *L) {
  lua_getfield(L, 1, "handle");
  void* handle = lua_touserdata(L, -1);
  SDL_UnloadObject(handle);

  return 0;
}

static int f_load_native_plugin(lua_State *L) {
  char entrypoint_name[512]; entrypoint_name[sizeof(entrypoint_name) - 1] = '\0';
  int result;

  const char *name = luaL_checkstring(L, 1);
  const char *path = luaL_checkstring(L, 2);
  void *library = SDL_LoadObject(path);
  if (!library)
    return (lua_pushstring(L, SDL_GetError()), lua_error(L));

  lua_getglobal(L, "package");
  lua_getfield(L, -1, "native_plugins");
  lua_newtable(L);
  lua_pushlightuserdata(L, library);
  lua_setfield(L, -2, "handle");
  luaL_setmetatable(L, API_TYPE_NATIVE_PLUGIN);
  lua_setfield(L, -2, name);
  lua_pop(L, 2);

  const char *basename = strrchr(name, '.');
  bool has_dot = basename != NULL;
  basename = !basename ? name : basename + 1;
  snprintf(entrypoint_name, sizeof(entrypoint_name), "luaopen_anvil_%s", basename);
  int (*ext_entrypoint) (lua_State *L, void* (*)(const char*));
  *(void**)(&ext_entrypoint) = SDL_LoadFunction(library, entrypoint_name);
  /* compatibility with older native plugin entry point names */
  if (!ext_entrypoint) {
    snprintf(entrypoint_name, sizeof(entrypoint_name), "luaopen_lite_xl_%s", basename);
    *(void**)(&ext_entrypoint) = SDL_LoadFunction(library, entrypoint_name);
  }
  if (!ext_entrypoint) {
    snprintf(entrypoint_name, sizeof(entrypoint_name), "luaopen_%s", basename);
    int (*entrypoint)(lua_State *L);
    *(void**)(&entrypoint) = SDL_LoadFunction(library, entrypoint_name);
    if (has_dot && !entrypoint) {
      // Allow loading libraries like term.core from term/core.so by adding
      // support for entry functions like luaopen_term_core
      char fullname[128]; strcpy(fullname, name);
      char* dot = NULL;
      while((dot = strstr(fullname, "."))) *dot = '_';
      snprintf(entrypoint_name, sizeof(entrypoint_name), "luaopen_%s", fullname);
      *(void**)(&entrypoint) = SDL_LoadFunction(library, entrypoint_name);
    }
    if (!entrypoint)
      return luaL_error(L, "Unable to load %s: Can't find %s(lua_State *L, void *XL)", name, entrypoint_name);
    result = entrypoint(L);
  } else {
    result = ext_entrypoint(L, api_require);
  }

  if (!result)
    return luaL_error(L, "Unable to load %s: entrypoint must return a value", name);

  return result;
}


static int f_text_input(lua_State *L) {
  RenWindow *ren = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  if (ren) anvil_window_text_input(ren, lua_toboolean(L, 2));
  return 0;
}


static int f_setenv(lua_State* L) {
  const char *key = luaL_checkstring(L, 1);
  const char *val = luaL_checkstring(L, 2);

#ifdef _WIN32
  /* On Windows Lua's os.getenv() reads the CRT environment, which SDL's
   * environment helpers do not reliably keep in sync. Update both the CRT and
   * the Win32 process environment so Lua and subprocess creation see the same
   * value. */
  bool ok = _putenv_s(key, val) == 0;
  LPWSTR wkey = utfconv_utf8towc(key);
  LPWSTR wval = utfconv_utf8towc(val);
  if (!wkey || !wval) {
    SDL_free(wkey);
    SDL_free(wval);
    lua_pushboolean(L, false);
    return 1;
  }

  ok = SetEnvironmentVariableW(wkey, wval) && ok;
  SDL_free(wkey);
  SDL_free(wval);
  lua_pushboolean(L, ok);
#else
  lua_pushboolean(L, SDL_setenv_unsafe(key, val, 1) == 0);
#endif
  return 1;
}

typedef struct {
  uintptr_t id;
  SDL_DialogFileFilter *filters;
  size_t n_filters;
} DialogData;

static void free_dialog_filters(SDL_DialogFileFilter *filters, size_t n_filters) {
  for (size_t i = 0; i < n_filters; i++) {
    SDL_free((char *)filters[i].name);
    SDL_free((char *)filters[i].pattern);
  }
}

static void dialog_callback(void *userdata, const char * const *filelist, int filter) {
  CustomEvent event;
  SDL_zero(event);
  DialogData *dd = userdata;

  event.data1 = (void *)dd->id;

  // Filters had to be available until this callback was called,
  // so we can free them now
  free_dialog_filters(dd->filters, dd->n_filters);
  SDL_free(dd->filters);
  SDL_free(dd);

  uint32_t size;
  event.data2 = anvil_surface_dialog_result((uint32_t)(uintptr_t)event.data1, filelist, filter, &size);
  if (!event.data2) {
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Unable to retain the file dialog result");
    event.code = ANVIL_SURFACE_DIALOG_ERROR;
    if (!push_custom_event(dialogfinished_event_name, &event)) {
      SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Unable to queue the file dialog result");
      anvil_hosted_surface_dialog_result_failed();
    }
    return;
  }
  event.code = ((AnvilSurfaceDialogResult *)event.data2)->status;
  if (!push_custom_event(dialogfinished_event_name, &event)) {
    free(event.data2);
    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION, "Unable to queue the file dialog result");
    anvil_hosted_surface_dialog_result_failed();
  }
}

static SDL_DialogFileFilter *get_dialog_filters(lua_State* L, int index, lxl_arena *A, size_t *n_filters) {
  if (index < 0) {
    index += lua_gettop(L) + 1;
  }

  *n_filters = 0;
  if (lua_isnoneornil(L, index)) {
    return NULL;
  }

  size_t n = luaL_len(L, index);
  luaL_argcheck(L, n <= ANVIL_SURFACE_DIALOG_FILTER_LIMIT, index, "too many file dialog filters");
  if (n == 0) {
    return NULL;
  }

  SDL_DialogFileFilter *filters = lxl_arena_malloc(A, n * sizeof(SDL_DialogFileFilter));

  for (size_t i = 0; i < n; i++) {
    size_t str_size = 0;
    const char *tmp;

    lua_geti(L, index, i + 1);

    lua_getfield(L, -1, "name");
    tmp = luaL_checklstring(L, -1, &str_size);
    filters[i].name = lxl_arena_copy(A, tmp, str_size + 1);

    lua_getfield(L, -2, "pattern");
    tmp = luaL_checklstring(L, -1, &str_size);
    filters[i].pattern = lxl_arena_copy(A, tmp, str_size + 1);

    lua_pop(L, 3);
  }

  *n_filters = n;
  return filters;
}

typedef struct {
  bool allow_many;
  char *default_location;
  char *title;
  char *accept_label;
  char *cancel_label;
} DialogOptions;

static void get_dialog_options(lua_State* L, int index, SDL_FileDialogType type, lxl_arena *A, DialogOptions *options, SDL_DialogFileFilter **filters, size_t *n_filters) {
  if (index < 0) {
    index += lua_gettop(L) + 1;
  }
  options->allow_many = false;
  options->default_location = NULL;
  options->title = NULL;
  options->accept_label = NULL;
  options->cancel_label = NULL;
  *filters = NULL;
  *n_filters = 0;

  if (lua_isnoneornil(L, index)) {
    // No options specified
    return;
  }
  luaL_checktype(L, index, LUA_TTABLE);

  size_t str_size = 0;
  const char* tmp;

  lua_getfield(L, index, "default_location");
  tmp = luaL_optlstring(L, -1, NULL, &str_size);
  options->default_location = lxl_arena_copy(A, tmp, str_size + 1);

  lua_getfield(L, index, "title");
  tmp = luaL_optlstring(L, -1, NULL, &str_size);
  options->title = lxl_arena_copy(A, tmp, str_size + 1);

  lua_getfield(L, index, "accept_label");
  tmp = luaL_optlstring(L, -1, NULL, &str_size);
  options->accept_label = lxl_arena_copy(A, tmp, str_size + 1);

  lua_getfield(L, index, "cancel_label");
  tmp = luaL_optlstring(L, -1, NULL, &str_size);
  options->cancel_label = lxl_arena_copy(A, tmp, str_size + 1);

  lua_pop(L, 4);

  if (type == SDL_FILEDIALOG_OPENFILE || type == SDL_FILEDIALOG_OPENFOLDER) {
    lua_getfield(L, index, "allow_many");
    options->allow_many = luaL_opt(L, lua_toboolean, -1, false);
    lua_pop(L, 1);
  }

  if (type == SDL_FILEDIALOG_OPENFILE || type == SDL_FILEDIALOG_SAVEFILE) {
    lua_getfield(L, index, "filters");
    *filters = get_dialog_filters(L, -1, A, n_filters);
    lua_pop(L, 1);
  }
}

static int open_dialog(lua_State* L, SDL_FileDialogType type) {
  RenWindow *window_renderer = *(RenWindow**)luaL_checkudata(L, 1, API_TYPE_RENWINDOW);
  lua_Integer id = luaL_checkinteger(L, 2);
  luaL_argcheck(L, id > 0 && id <= INT32_MAX, 2, "file dialog ID exceeds its limit");
  DialogOptions options;
  SDL_zero(options);
  SDL_DialogFileFilter *arena_filters = NULL;
  size_t n_filters = 0;

  if (!lua_isnoneornil(L, 3)) {
    get_dialog_options(
      L, 3, type,
      lxl_arena_init(L),
      &options, &arena_filters, &n_filters
    );
  }

  SDL_PropertiesID props = SDL_CreateProperties();
  if (props == 0) {
    return luaL_error(L, "Error while creating SDL Property: %s", SDL_GetError());
  }

  DialogData *dd = SDL_calloc(1, sizeof(DialogData));
  if (dd == NULL) {
    SDL_DestroyProperties(props);
    return luaL_error(L, "Unable to allocate DialogData memory");
  }
  dd->id = id;
  dd->n_filters = n_filters;
  dd->filters = n_filters ? SDL_calloc(n_filters, sizeof(SDL_DialogFileFilter)) : NULL;

  if (n_filters && dd->filters == NULL) {
    SDL_free(dd);
    SDL_DestroyProperties(props);
    return luaL_error(L, "Unable to allocate SDL_DialogFileFilter memory");
  }

  // SDL needs the filters to be available at least until the callback is called.
  // arena_filters memory is handled by Lua so we can't use it as-is
  for (size_t i = 0; i < n_filters; i++) {
    dd->filters[i].name = SDL_strdup(arena_filters[i].name);
    dd->filters[i].pattern = SDL_strdup(arena_filters[i].pattern);
    if (dd->filters[i].name == NULL || dd->filters[i].pattern == NULL) {
      free_dialog_filters(dd->filters, i + 1);
      SDL_free(dd->filters);
      SDL_free(dd);
      SDL_DestroyProperties(props);
      return luaL_error(L, "Unable to allocate memory for SDL_DialogFileFilter values");
    }
  }

  SDL_SetPointerProperty(props, SDL_PROP_FILE_DIALOG_FILTERS_POINTER, dd->filters);
  SDL_SetNumberProperty(props, SDL_PROP_FILE_DIALOG_NFILTERS_NUMBER, n_filters);
  SDL_SetStringProperty(props, SDL_PROP_FILE_DIALOG_LOCATION_STRING, options.default_location);
  SDL_SetBooleanProperty(props, SDL_PROP_FILE_DIALOG_MANY_BOOLEAN, options.allow_many);
  SDL_SetStringProperty(props, SDL_PROP_FILE_DIALOG_TITLE_STRING, options.title);
  SDL_SetStringProperty(props, SDL_PROP_FILE_DIALOG_ACCEPT_STRING, options.accept_label);
  SDL_SetStringProperty(props, SDL_PROP_FILE_DIALOG_CANCEL_STRING, options.cancel_label);

  if (!anvil_window_show_dialog(window_renderer, (uint32_t)id, type, props, dialog_callback, dd))
    dialog_callback(dd, NULL, -1);

  SDL_DestroyProperties(props);
  return 0;
}

static int dialogfinished_callback(lua_State *L, SDL_Event *e) {
  lua_pushstring(L, "dialogfinished");
  lua_pushinteger(L, (uintptr_t)e->user.data1); // ID

  AnvilSurfaceDialogResult *result = e->user.data2;
  if (!result) {
    lua_pushstring(L, "error");
    lua_pushstring(L, "Unable to retain the file dialog result");
    return 4;
  }
  switch (result->status) {
    case ANVIL_SURFACE_DIALOG_ACCEPT:
      lua_pushstring(L, "accept");
      char *dataptr = (char *)(result + 1);
      lua_newtable(L);
      for (size_t i = 1; *dataptr != '\0'; i++) {
        lua_pushstring(L, dataptr);
        size_t len = lua_rawlen(L, -1) + 1;
        lua_rawseti(L, -2, i);
        dataptr += len;
      }
      lua_pushinteger(L, result->filter);
      free(result);
      return 5;
    case ANVIL_SURFACE_DIALOG_CANCEL:
      lua_pushstring(L, "cancel");
      free(result);
      return 3;
    case ANVIL_SURFACE_DIALOG_ERROR:
      lua_pushstring(L, "error");
      lua_pushstring(L, (char *)(result + 1));
      free(result);
      return 4;
    default:
      lua_pushstring(L, "unknown");
      free(result);
      return 3;
  }
}

static int f_open_file_dialog(lua_State* L) {
  return open_dialog(L, SDL_FILEDIALOG_OPENFILE);
}

static int f_save_file_dialog(lua_State* L) {
  return open_dialog(L, SDL_FILEDIALOG_SAVEFILE);
}

static int f_open_directory_dialog(lua_State* L) {
  return open_dialog(L, SDL_FILEDIALOG_OPENFOLDER);
}

static int f_get_sandbox(lua_State* L) {
  char *sandbox_name = "unknown";
  switch (SDL_GetSandbox()) {
    case SDL_SANDBOX_NONE:
      sandbox_name = "none";
      break;
    case SDL_SANDBOX_UNKNOWN_CONTAINER:
      sandbox_name = "unknown";
      break;
    case SDL_SANDBOX_FLATPAK:
      sandbox_name = "flatpak";
      break;
    case SDL_SANDBOX_SNAP:
      sandbox_name = "snap";
      break;
    case SDL_SANDBOX_MACOS:
      sandbox_name = "macos";
      break;
  }
  lua_pushstring(L, sandbox_name);
  return 1;
}

static int f_get_display_info(lua_State* L) {
  if (!SDL_WasInit(SDL_INIT_VIDEO)) {
    if (!SDL_Init(SDL_INIT_VIDEO)) {
        SDL_Log("Video subsystem failed: %s", SDL_GetError());
        return luaL_error(L, "Video subsystem failed: %s", SDL_GetError());
    }
  }

  SDL_DisplayID display_id = SDL_GetPrimaryDisplay();
  if (display_id == 0)
    return luaL_error(L, "Getting primary display failed: %s", SDL_GetError());

  float current_scale = SDL_GetDisplayContentScale(display_id);
  if (current_scale == 0.0f)
    return luaL_error(L, "Getting display scale failed: %s", SDL_GetError());

  const SDL_DisplayMode* mode = SDL_GetDesktopDisplayMode(display_id);
  if (!mode)
    return luaL_error(L, "Getting display mode failed: %s", SDL_GetError());

  float default_scale = mode->pixel_density;

  /* On wayland SDL_GetDisplayContentScale seems to always return 1 but
     mode->pixel_density is properly set to user scale so we flip the values */
  if (current_scale == 1 && default_scale != 1) {
    default_scale = current_scale;
    current_scale = mode->pixel_density;
  }

  float refresh = mode->refresh_rate;
  anvil_window_initial_display(&current_scale, &refresh);
  lua_pushnumber(L, current_scale);
  lua_pushnumber(L, refresh);
  lua_pushnumber(L, mode->w);
  lua_pushnumber(L, mode->h);
  lua_pushnumber(L, default_scale);

  /* The editor creates its window later in the same startup sequence. Keep
     video initialized instead of shutting it down here and paying for a
     second platform video initialization in renwindow.create(). SDL_AppQuit
     performs the process-wide SDL teardown. */

  return 5;
}


#endif
static int f_set_shutdown_log(lua_State *L) {
  const char *path = luaL_optstring(L, 1, NULL);
  if (!anvil_shutdown_diag_open(path)) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int f_log_shutdown(lua_State *L) {
  anvil_shutdown_diag_log("%s", luaL_checkstring(L, 1));
  return 0;
}

#ifndef ANVIL_HEADLESS
static int f_trash_files(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  size_t count = lua_rawlen(L, 1);
  if (count > SIZE_MAX / sizeof(char *)) return luaL_error(L, "Too many Recycle Bin paths");
  const char **paths = lua_newuserdata(L, (count ? count : 1) * sizeof(*paths));
  for (size_t i = 0; i < count; ++i) {
    lua_rawgeti(L, 1, (lua_Integer)i + 1);
    luaL_checktype(L, -1, LUA_TSTRING);
    size_t length;
    paths[i] = luaL_checklstring(L, -1, &length);
    if (memchr(paths[i], '\0', length)) return luaL_error(L, "Recycle Bin path contains NUL");
    lua_pop(L, 1);
  }
  char error[256];
  if (!anvil_file_trash(paths, count, error, sizeof(error))) {
    lua_pushnil(L);
    lua_pushstring(L, error);
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

#endif
static const luaL_Reg lib[] = {
#ifndef ANVIL_HEADLESS
  { "trash_files",           f_trash_files           },
#endif
  { "set_shutdown_log",      f_set_shutdown_log      },
  { "log_shutdown",          f_log_shutdown          },
  { "poll_event",            f_poll_event            },
  { "wait_event",            f_wait_event            },
#ifndef ANVIL_HEADLESS
  { "has_pending_events",    f_has_pending_events    },
  { "pending_event_count",   f_pending_event_count   },
  { "set_cursor",            f_set_cursor            },
  { "get_scale",             f_get_scale             },
  { "set_window_title",      f_set_window_title      },
  { "set_window_mode",       f_set_window_mode       },
  { "get_window_mode",       f_get_window_mode       },
  { "set_window_bordered",   f_set_window_bordered   },
  { "set_window_hit_test",   f_set_window_hit_test   },
  { "set_window_native_frame", f_set_window_native_frame },
  { "get_window_frame_metrics", f_get_window_frame_metrics },
  { "get_window_id",         f_get_window_id         },
  { "get_last_event_window_id", f_get_last_event_window_id },
  { "get_window_size",       f_get_window_size       },
  { "set_window_size",       f_set_window_size       },
  { "set_window_visible",    f_set_window_visible    },
  { "set_text_input_rect",   f_set_text_input_rect   },
  { "flash_window",         f_flash_window          },
  { "drag_files",            f_drag_files            },
  { "clear_ime",             f_clear_ime             },
  { "window_has_focus",      f_window_has_focus      },
  { "app_has_focus",         f_app_has_focus         },
  { "window_should_render",  f_window_should_render  },
  { "terminal_preparation",  f_terminal_preparation  },
  { "window_focus_diagnostics", f_window_focus_diagnostics },
  { "raise_window",          f_raise_window          },
  { "allow_process_foreground", f_allow_process_foreground },
  { "show_fatal_error",      f_show_fatal_error      },
#endif
  { "rmdir",                 f_rmdir                 },
  { "chdir",                 f_chdir                 },
  { "getcwd",                f_getcwd                },
  { "mkdir",                 f_mkdir                 },
  { "list_dir",              f_list_dir              },
  { "list_dir_info",         f_list_dir_info         },
  { "absolute_path",         f_absolute_path         },
  { "get_file_info",         f_get_file_info         },
#ifndef ANVIL_HEADLESS
  { "get_clipboard",         f_get_clipboard         },
  { "set_clipboard",         f_set_clipboard         },
#ifdef _WIN32
  { "read_clipboard_text",   f_read_clipboard_text   },
#endif
  { "set_clipboard_image",   f_set_clipboard_image   },
  { "get_clipboard_data",    f_get_clipboard_data    },
  { "get_primary_selection", f_get_primary_selection },
  { "set_primary_selection", f_set_primary_selection },
#endif
  { "get_process_id",        f_get_process_id        },
  { "get_process_creation_time", f_get_process_creation_time },
  { "process_state",         f_process_state         },
  { "get_time",              f_get_time              },
#ifndef ANVIL_HEADLESS
  { "get_private_memory",    f_get_private_memory    },
  { "get_idle_time",         f_get_idle_time         },
  { "memory_stats",          anvil_lua_memory_stats   },
  { "timing_capture",        f_timing_capture        },
  { "set_native_single_instance_enabled", f_set_native_single_instance_enabled },
  { "is_hosted_surface",     f_is_hosted_surface     },
  { "is_session_ending",     f_is_session_ending     },
  { "session_end_generation", f_session_end_generation },
  { "await_shell_adoption",  f_await_shell_adoption  },
  { "select_project",        f_select_project        },
  { "set_project_panes",     f_set_project_panes     },
  { "pane_request",          f_pane_request          },
  { "complete_pane_request", f_complete_pane_request },
  { "notify_runtime_ready",  f_notify_runtime_ready  },
  { "select_terminal",       f_select_terminal       },
  { "toggle_project_sidebar", f_toggle_project_sidebar },
  { "toggle_alt_navigation", f_toggle_alt_navigation },
  { "close_all_windows",     f_close_all_windows     },
  { "close_current_window",  f_close_current_window  },
  { "restart_all_windows",   f_restart_all_windows   },
  { "reopen_closed_window",  f_reopen_closed_window  },
  { "focus_project_sidebar", f_focus_project_sidebar },
  { "peek_project",          f_peek_project          },
  { "commit_peek",           f_commit_peek           },
  { "get_peek_pane",         f_get_peek_pane         },
  { "new_anvil_window",      f_new_anvil_window      },
  { "color_theme_saved",     f_color_theme_saved     },
  { "zoom_saved",            f_zoom_saved            },
  { "simple_mode_saved",     f_simple_mode_saved     },
  { "set_shell_colors", f_set_shell_colors },
  { "preview_color_theme", f_preview_color_theme },
  { "get_anvil_window_id",   f_get_anvil_window_id   },
  { "sidebar_surfaces", f_sidebar_surfaces },
  { "activate_sidebar_surface", f_activate_sidebar_surface },
  { "move_project", f_move_project },
  { "reorder_project", f_reorder_project },
  { "open_project_window",  f_open_project_window  },
  { "open_project_picker",  f_open_project_picker  },
  { "unload_project",        f_unload_project        },
  { "load_project",          f_load_project          },
  { "publish_project_sidebar", f_publish_project_sidebar },
  { "is_sidebar_surface", f_is_sidebar_surface },
  { "request_project_sidebar", f_request_project_sidebar },
  { "get_window_process_id", f_get_window_process_id },
  { "get_window_controls",   f_get_window_controls },
  { "get_window_content_x",  f_get_window_content_x },
  { "draws_window_backdrop", f_draws_window_backdrop },
  { "set_surface_overlay",   f_set_surface_overlay },
  { "set_surface_peek",      f_set_surface_peek },
  { "is_surface_transparent", f_is_surface_transparent },
  { "get_startup_path_arguments", f_get_startup_path_arguments },
  { "hand_off_project",      f_hand_off_project      },
  { "project_close_decision", f_project_close_decision },
  { "request_terminal_quit", f_request_terminal_quit },
  { "terminal_quit_choice", f_terminal_quit_choice },
  { "test_surface_failure", f_test_surface_failure },
#endif
  { "sleep",                 f_sleep                 },
#ifndef ANVIL_HEADLESS
  { "idle",                  f_idle                  },
  { "exec",                  f_exec                  },
#ifdef _WIN32
  { "open_in_system",        f_open_in_system        },
  { "default_app_name",      f_default_app_name      },
  { "show_in_folder",        f_show_in_folder        },
  { "get_registry_values",   f_get_registry_values   },
  { "set_registry_value",    f_set_registry_value    },
  { "delete_registry_value", f_delete_registry_value },
  { "delete_registry_key",   f_delete_registry_key   },
  { "notify_file_types_changed", f_notify_file_types_changed },
#endif
  { "set_window_opacity",    f_set_window_opacity    },
  { "load_native_plugin",    f_load_native_plugin    },
  { "get_fs_type",           f_get_fs_type           },
  { "text_input",            f_text_input            },
  { "setenv",                f_setenv                },
#endif
  { "ftruncate",             f_ftruncate             },
  { "sync_file",             f_sync_file             },
  { "atomic_replace_file",   f_atomic_replace_file   },
  { "replace_file",          f_replace_file          },
  { "publish_new_file",      f_publish_new_file      },
  { "load_file",             f_load_file             },
#ifndef ANVIL_HEADLESS
  { "get_display_info",      f_get_display_info      },
  { "open_file_dialog",      f_open_file_dialog      },
  { "save_file_dialog",      f_save_file_dialog      },
  { "open_directory_dialog", f_open_directory_dialog },
  { "get_sandbox",           f_get_sandbox           },
#endif
  { NULL, NULL }
};


int luaopen_system(lua_State *L) {
#ifndef ANVIL_HEADLESS
  if (!register_custom_event(dialogfinished_event_name, dialogfinished_callback)) {
    return luaL_error(L, "Unable to register custom dialogfinished event: %s", SDL_GetError());
  }
  if (!register_custom_event("projectsidebar", projectsidebar_callback))
    return luaL_error(L, "Unable to register the Project Sidebar event: %s", SDL_GetError());
  if (!register_custom_event("projectsidebarchanged", projectsidebarchanged_callback))
    return luaL_error(L, "Unable to register the Sidebar revision event: %s", SDL_GetError());
  if (!register_custom_event("colorthemechanged", colorthemechanged_callback))
    return luaL_error(L, "Unable to register the Color Theme event: %s", SDL_GetError());
  if (!register_custom_event("colorthemepreview", colorthemepreview_callback))
    return luaL_error(L, "Unable to register the Color Theme preview event: %s", SDL_GetError());
  if (!register_custom_event("imagedecoded", imagedecoded_callback))
    return luaL_error(L, "Unable to register the image decode event: %s", SDL_GetError());
  if (!register_custom_event("zoomchanged", zoomchanged_callback))
    return luaL_error(L, "Unable to register the Zoom event: %s", SDL_GetError());
  if (!register_custom_event("simplemodechanged", simplemodechanged_callback))
    return luaL_error(L, "Unable to register the Simple Mode event: %s", SDL_GetError());
  if (!register_custom_event("zoomwheel", zoomwheel_callback))
    return luaL_error(L, "Unable to register the Sidebar Zoom wheel event: %s", SDL_GetError());
  if (!register_custom_event("altnavigation", altnavigation_callback))
    return luaL_error(L, "Unable to register the Alt Navigation event: %s", SDL_GetError());
  if (!register_custom_event("terminaleditor", terminaleditor_callback))
    return luaL_error(L, "Unable to register the Terminal editor event: %s", SDL_GetError());
  if (!register_custom_event("terminalquit", terminalquit_callback))
    return luaL_error(L, "Unable to register the Terminal quit event: %s", SDL_GetError());
  if (!register_custom_event("panerequest", panerequest_callback))
    return luaL_error(L, "Unable to register the Pane action event: %s", SDL_GetError());
  luaL_newmetatable(L, API_TYPE_NATIVE_PLUGIN);
  lua_pushcfunction(L, f_library_gc);
  lua_setfield(L, -2, "__gc");
#endif
  luaL_newlib(L, lib);
  return 1;
}
