-- One disposable frontend serves independent Sidebar surfaces in the shell's Windows.
local core = require "core"
local saved_event = core.on_event
local surfaces, current = {}, nil
-- The PC that controls this one, and the time of the next look.
local HELPER_SECONDS = 2
local helper, helper_check = nil, 0
-- The surface whose Context Menu is open. One menu is open at a time.
local menu_surface
local SidebarView, context_menu
-- The style fonts that the Sidebar draws, each with its size at scale 1, and their copies at each scale.
local base_fonts, fonts, style = nil, {}, nil
local color_theme = require "core.color_theme"
local storage = require "core.storage"
local zoom = require "core.zoom"
local keymap = require "core.keymap"
local command = require "core.command"
local common = require "core.common"
-- A Window without a Project shows the Sidebar's whole surface, so the Sidebar draws its wallpaper. All surfaces
-- share the loaded image.
local wallpapers, backdrop = nil, {}
-- Projects save the wallpaper in the user settings. The Sidebar reads it again when a Window loses its Project.
local function load_wallpaper()
  local ok, settings = pcall(dofile, USERDIR .. "/user_settings.lua")
  local saved = ok and type(settings) == "table" and type(settings.config) == "table" and settings.config.wallpaper
  require("core.config").wallpaper = wallpapers.exists(saved) and saved or nil
  core.log_quiet("Sidebar wallpaper: %s", wallpapers.current())
end
-- The Sidebar draws at each Window's display scale times the interface Zoom that Projects save.
local interface_zoom = 1
local function set_zoom(interface)
  interface_zoom = interface
  core.log_quiet("Sidebar Zoom: interface=%.4f", interface_zoom)
end
-- Storage reports a failed read through core.log, which needs editor styles that the Sidebar does not load.
local function load_zoom()
  local ok, interface = pcall(zoom.load)
  if ok then set_zoom(interface) else core.log_quiet("Sidebar Zoom not loaded: %s", tostring(interface)) end
end

-- Each persistent Window ID owns its Project and group folds. Sidebar recovery uses the same tables.
local collapsed = {}
local function load_collapsed()
  local ok, saved = pcall(storage.load, "sidebar", "folding")
  if ok and type(saved) == "table" then
    for id, folds in pairs(saved) do
      if type(id) == "number" and type(folds) == "table" then
        collapsed[id] = {}
        for key, value in pairs(folds) do
          if type(key) == "string" and type(value) == "boolean" then collapsed[id][key] = value end
        end
      end
    end
  end
  core.log_quiet("Sidebar collapse state: %s", ok and saved and "loaded" or "defaults")
end
local function save_collapsed()
  -- Retain every live Window, including hidden surfaces not yet created by this frontend.
  local live = {}
  for _, window in ipairs((core.project_sidebar or {}).windows or {}) do live[window.id] = true end
  for id in pairs(surfaces) do live[id] = true end
  for id in pairs(collapsed) do if not live[id] then collapsed[id] = nil end end
  local ok, saved, err = pcall(storage.save, "sidebar", "folding", collapsed)
  if not ok or not saved then core.log_quiet("Sidebar folding not saved: %s", tostring(ok and err or saved)) end
end

-- When the user last looked at each Terminal Session, so an Unread Result stays unread in every Window and in
-- the next Sidebar process.
local seen = {}
local function load_seen()
  local ok, saved = pcall(storage.load, "sidebar", "seen")
  if ok and type(saved) == "table" then
    for session, time in pairs(saved) do
      if type(session) == "string" and type(time) == "number" then seen[session] = time end
    end
  end
  core.log_quiet("Sidebar seen times: %s", ok and saved and "loaded" or "none")
end
local function live_sessions()
  local live = {}
  for _, project in ipairs(core.project_sidebar or {}) do
    for _, terminal in ipairs(project.terminals or {}) do live[terminal.id] = true end
  end
  return live
end
-- Keep read times for unlisted sessions. An unloaded Machine Project reports no sessions.
local function save_seen()
  local ok, saved, err = pcall(storage.save, "sidebar", "seen", seen)
  if not ok or not saved then core.log_quiet("Sidebar seen times not saved: %s", tostring(ok and err or saved)) end
end

-- The time at which each Terminal Session needs the user again, in Unix seconds, so a Snooze survives restarts,
-- sleep and a new Sidebar process.
local snoozes = {}
local snoozes_loaded = false
-- What the Journal last said about each Snooze: its time, and whether that time came.
local journal_snoozes = {}
local function journal_snooze_changes()
  -- Each step calls this, and most steps have no change.
  local lines, now = nil, os.time()
  local function add(...)
    lines = lines or {}
    lines[#lines + 1] = string.format(...)
  end
  for session, time in pairs(snoozes) do
    local known = journal_snoozes[session]
    if not known or known.time ~= time then
      known = {time = time}
      journal_snoozes[session] = known
      add("snoozed session=%s until=%s time=%d", session,
        os.date("%Y-%m-%d %H:%M:%S", time), time)
    end
    if time <= now and not known.due then
      known.due = true
      add("due session=%s time=%d late=%ds", session, time, now - time)
    end
  end
  for session, known in pairs(journal_snoozes) do
    if not snoozes[session] then
      journal_snoozes[session] = nil
      add("%s session=%s time=%d", known.due and "ended" or "removed", session, known.time)
    end
  end
  if not lines then return end
  local ok, written, err = pcall(require("core.journal").append, "sidebar", lines)
  if not ok or not written then core.log_quiet("Sidebar Journal not written: %s", tostring(ok and err or written)) end
end
local function load_snoozes()
  local ok, saved, err = pcall(storage.load, "sidebar", "snoozes")
  if not ok or err or saved ~= nil and type(saved) ~= "table" then
    core.log_quiet("Sidebar Snoozes not read: %s", tostring(err or saved))
    return false
  end
  if type(saved) == "table" then
    for session, time in pairs(saved) do
      if type(session) == "string" and type(time) == "number" then snoozes[session] = time
      else core.log_quiet("Sidebar Snooze dropped: session=%s has an invalid time %s", tostring(session), tostring(time)) end
    end
  end
  snoozes_loaded = true
  -- A Snooze change makes a snapshot too, but the file must have a copy before the first change.
  if saved then pcall(storage.snapshot, "sidebar", "snoozes") end
  core.log_quiet("Sidebar Snoozes: %s", ok and saved and "loaded" or "none")
  return true
end

-- The start and end of each Terminal Session's last Snooze, so its note shows how long it was away. A span stays
-- after the wake until the Terminal gets new work. Only the Sidebar reads it.
local snooze_spans = {}
local spans_loaded = false
local function load_snooze_spans()
  local ok, saved, err = pcall(storage.load, "sidebar", "snooze_spans")
  if not ok or err or saved ~= nil and type(saved) ~= "table" then
    core.log_quiet("Sidebar Snooze spans not read: %s", tostring(err or saved))
    return false
  end
  for session, span in pairs(saved or {}) do
    if type(session) == "string" and type(span) == "table" and type(span.from) == "number"
        and type(span.to) == "number" and snooze_spans[session] == nil then
      snooze_spans[session] = {from = span.from, to = span.to}
    end
  end
  spans_loaded = true
  return true
end
-- A Snooze stays until the user looks at its Terminal, also when the model does not list its Terminal Session: the
-- Project can be unloaded, or the shell has not read its sessions yet. A closed session never comes back, so an ended
-- Snooze of an unlisted session goes after this time.
local FORGET_SECONDS = 30 * 24 * 60 * 60
local function save_snoozes(session)
  if not snoozes_loaded then
    local requested = snoozes[session]
    if not load_snoozes() then return false, "Saved Snoozes could not be read" end
    snoozes[session] = requested
  end
  local live, old, pruned = live_sessions(), os.time() - FORGET_SECONDS, 0
  for session, time in pairs(snoozes) do
    if not live[session] and time <= old then snoozes[session], pruned = nil, pruned + 1 end
  end
  local ok, saved, err = pcall(storage.save, "sidebar", "snoozes", snoozes, {history = true})
  if not ok or not saved then return false, tostring(ok and err or saved) end
  journal_snooze_changes()
  -- A span only explains a note, so its save failure does not fail the Snooze.
  if spans_loaded or load_snooze_spans() then
    for session, span in pairs(snooze_spans) do
      if not live[session] and span.to <= old then snooze_spans[session] = nil end
    end
    local spans_ok, spans_saved, spans_err = pcall(storage.save, "sidebar", "snooze_spans", snooze_spans)
    if not spans_ok or not spans_saved then
      core.log_quiet("Sidebar Snooze spans not saved: %s", tostring(spans_ok and spans_err or spans_saved))
    end
  end
  return true, pruned
end

-- The Tab Group prompts that did not go out, by Terminal Session. The Machine server writes them (`core.wakeup_prompts`).
-- The choices that the user makes for them go back through a file that only the Sidebar writes.
local failed_prompts, prompts_modified, prompts_check, prompt_requests = {}, nil, 0, {}
local PROMPTS_SECONDS = 2
local function load_failed_prompts()
  local info = system.get_file_info(table.concat({USERDIR, "storage", "wakeups", "state"}, PATHSEP))
  local modified = info and info.modified
  if modified == prompts_modified then return false end
  local ok, state, err = pcall(storage.load, "wakeups", "state")
  if not ok or err then return false end
  prompts_modified = modified
  local before = next(failed_prompts) ~= nil
  for session in pairs(failed_prompts) do failed_prompts[session] = nil end
  for _, entry in ipairs(type(state) == "table" and state.pending or {}) do
    if entry.failed then failed_prompts[entry.terminal] = entry end
  end
  return before or next(failed_prompts) ~= nil
end
local function answer_failed_prompt(session, choice)
  local entry = failed_prompts[session]
  if not entry then return false end
  prompt_requests[require("core.wakeup_prompts").key(entry)] = {action = choice, attempt = entry.attempt}
  local ok, saved, err = pcall(storage.save, "wakeups", "requests", prompt_requests)
  if ok and saved then return true end
  core.log_quiet("Sidebar prompt request not saved: %s", tostring(ok and err or saved))
  return false
end

-- The shell lists recent Projects from a source that a Project publishes. Windows can all be empty after a
-- restart, so the Sidebar publishes the saved recent Projects itself. A later Project replaces them.
local function publish_recents()
  local ok, app_state = pcall(dofile, USERDIR .. PATHSEP .. "appstate.lua")
  local recents = {}
  if ok and type(app_state) == "table" and type(app_state.recents) == "table" then
    for _, path in ipairs(app_state.recents) do
      if type(path) == "string" and #recents < 256 then recents[#recents + 1] = path end
    end
  end
  local sent = system.publish_project_sidebar(USERDIR, require("core.common").serialize(recents))
  core.log_quiet("Sidebar recent source: Projects=%d sent=%s", #recents, tostring(sent))
end

local function save()
  if not current then return end
  current.model, current.request = core.project_sidebar, core.project_sidebar_request
  current.redraw = core.redraw
end
local function activate(id)
  local surface = surfaces[id]
  if not surface or not system.activate_sidebar_surface(id) then return false end
  save()
  current = surface
  core.window, core.active_window = surface.window, surface.window
  core.project_sidebar, core.project_sidebar_request = surface.model, surface.request
  core.redraw = surface.redraw
  local scale = system.get_scale(surface.window) * interface_zoom
  SCALE = scale
  if base_fonts then
    if not fonts[scale] then
      fonts[scale] = {}
      for key, base in pairs(base_fonts) do fonts[scale][key] = base.font:copy(base.size * scale) end
      core.log_quiet("Sidebar font created: scale=%g", scale)
    end
    for key, scaled in pairs(fonts[scale]) do style[key] = scaled end
  end
  if surface.scale ~= scale then
    surface.view.scroll = surface.view.scroll * scale / surface.scale
    surface.scale, core.redraw = scale, true
    -- Row heights follow the font and SCALE.
    surface.view:rebuild_rows()
    core.log_quiet("Sidebar scale: Window=%d scale=%g", id, scale)
    -- The Sidebar can wait a minute for its next event. Scale changes are rare, so the log shows them at once.
    if core.session_log then core.session_log:flush() end
  end
  return true
end
-- The Sidebar's surface covers the whole Window, so a Context Menu can extend over the Project. The Sidebar's own
-- strip ends at the content edge.
local function strip_size(window)
  local width, height = renwindow.get_size(window)
  return math.max(1, math.min(width, system.get_window_content_x())), height
end

-- The most areas that one frame shows above the Project: two for each open menu level.
local RAISED_MAX = 4
-- The panel that a surface's Context Menu opens over: the whole surface. The menu takes the surface's input while
-- it is open, and the shell shows its areas above the Project.
local function menu_host(surface)
  local host = {position = {x = 0, y = 0}, size = {x = 0, y = 0}, areas = {}}
  function host:push_modal_input(_, options)
    self.handlers, menu_surface = options.handlers, surface
  end
  function host:pop_modal_input()
    self.handlers = nil
    if menu_surface == surface then menu_surface = nil end
    -- The next frame reports no areas, so the shell hides the menu.
    surface.redraw = true
    if current == surface then core.redraw = true end
    return true
  end
  -- A right-click outside the menu opens the menu of the Sidebar row there.
  function host:on_mouse_pressed(button, x, y)
    if x < surface.view.width then surface.view:on_mouse_pressed(button, x, y) end
    return true
  end
  function host:show_above_sidebar(x, y, w, h)
    if #self.areas >= RAISED_MAX then
      core.log_quiet("Sidebar menu area dropped: %d already shown", RAISED_MAX)
      return
    end
    local left, top = math.floor(x), math.floor(y)
    self.areas[#self.areas + 1] = {left, top, math.ceil(x + w) - left, math.ceil(y + h) - top}
  end
  return host
end

-- While a Context Menu is open, it takes the pointer and the keyboard. Returns true for an event that it takes.
local function menu_event(handlers, name, ...)
  if name == "keypressed" then
    -- The menu leaves modifier keys to the keymap, so it sees Ctrl and Shift.
    if handlers.key_pressed(...) == "keymap" then keymap.on_key_pressed(...) end
  elseif name == "textinput" then handlers.text_input(...)
  elseif name == "keyreleased" then keymap.on_key_released(...)
  elseif name == "mousepressed" then handlers.mouse_pressed(...)
  elseif name == "mousereleased" then handlers.mouse_released(...)
  elseif name == "mousemoved" then handlers.mouse_moved(...)
  elseif name == "mousewheel" then handlers.mouse_wheel()
  elseif name == "focuslost" then
    -- The Window lost focus. The Sidebar View also takes the event.
    context_menu.close()
    return false
  elseif name ~= "mouseleft" then
    return false
  end
  core.redraw = true
  return true
end

-- Draws the surface's open Context Menu over the whole surface, and reports its areas, which the shell shows above
-- the Project. Without a menu, the report is empty. Returns true while the menu animates.
local function draw_menu(surface, width, height)
  local host = surface.menu_host
  host.size.x, host.size.y, host.areas = width, height, {}
  local moves = false
  if menu_surface == surface then
    core.redraw = false
    moves = context_menu.update()
    core.clip_rect_stack = {{0, 0, width, height}}
    renderer.set_clip_rect(0, 0, width, height)
    context_menu.draw()
    -- The row highlight glides.
    moves = moves or core.redraw
  end
  system.set_surface_overlay(surface.window, nil, nil, nil, nil, #host.areas > 0 and host.areas or nil)
  return moves
end

local function add_surface(id, window)
  collapsed[id] = collapsed[id] or {}
  local surface = {id = id, window = window, native_id = system.get_window_id(window), scale = system.get_scale(window),
    redraw = true, query_needed = true}
  surface.menu_host = menu_host(surface)
  surface.view = SidebarView(function(action, row_id, target, ...)
    if action == "return_focus" then
      core.log_quiet("Sidebar return focus: Window=%d", id)
      system.focus_project_sidebar(false)
      return
    end
    if action == "collapsed" then
      core.log_quiet("Sidebar group %s collapsed=%s Window=%d", row_id, tostring(target), id)
      save_collapsed()
      return
    end
    if action == "failed_prompt" then
      local saved = answer_failed_prompt(row_id, target)
      core.log_quiet("Sidebar failed prompt: Window=%d session=%s choice=%s saved=%s", id, row_id, target, tostring(saved))
      for _, other in pairs(surfaces) do
        if saved and other ~= surface then other.view:rebuild_rows(); other.redraw = true end
      end
      return saved
    end
    if action == "seen" or action == "snooze" then
      if action == "seen" then
        save_seen()
        core.log_quiet("Sidebar result read: Window=%d session=%s", id, row_id)
      else
        local ok, result = save_snoozes(row_id)
        if not ok then return false, result end
        core.log_quiet("Sidebar Snooze saved: Window=%d session=%s pruned=%d", id, row_id, result)
      end
      -- Other surfaces show the same result. It is read there too.
      for _, other in pairs(surfaces) do
        if other ~= surface then other.view:rebuild_rows(); other.redraw = true end
      end
      return
    end
    if action == "request" then
      local route, path, request, x, y = row_id, target, ...
      -- Opening a Project or focusing a Pane gives it the keyboard. The shell gets both messages in this order.
      if request.action == "focus" or request.action == "open_project" then system.focus_project_sidebar(false) end
      local text = common.serialize(request, {escape = true})
      local sent = system.pane_request(route, path, text, x, y)
      -- A drag over the work area sends a request for each pointer move. Log only its end.
      if request.phase ~= "move" or not sent then
        core.log_quiet("Sidebar Pane request: Window=%d route=%s Project=%s action=%s pane=%s bytes=%d sent=%s",
          id, route, tostring(path), request.action, tostring(request.pane), #text, tostring(sent))
      end
      return
    end
    if action == "select_terminal" then
      for _, project in ipairs(core.project_sidebar or {}) do
        if project.row_id == row_id then
          local sent = system.select_terminal(project.path, target)
          core.log_quiet("Sidebar Terminal Session selection: Window=%d Project=%d session=%s sent=%s", id,
            project.id or 0, target, tostring(sent))
          return
        end
      end
      return
    end
    if action == "menu" then
      local items, x, y, button, row, place = row_id, target, ...
      local host = surface.menu_host
      host.size.x, host.size.y = renwindow.get_size(surface.window)
      local opened = context_menu.open(x, y, items, {button = button, host = host, anchor = place.anchor,
        side = place.side, target = place.target})
      -- Shell probes read the row and the labels at once.
      core.log_quiet("Sidebar menu: Window=%d row=%d labels=%s opened=%s", id, row,
        table.concat(context_menu.labels(), "|"), tostring(opened))
      if core.session_log then core.session_log:flush() end
      return
    end
    if action == "reorder" then
      local after = ...
      local sent = system.reorder_project(row_id, target, after)
      core.log_quiet("Sidebar reorder: Window=%d row=%d anchor=%d after=%s sent=%s", id, row_id, target,
        tostring(after), tostring(sent))
      return sent
    end
    if action == "peek" then
      local pane, direction, top, bottom = target, ...
      system.peek_project(row_id, pane, direction, top, bottom)
      return
    end
    if action == "peek_commit" then
      local sent = system.commit_peek()
      core.log_quiet("Sidebar Peek kept for the selection: Window=%d sent=%s", id, tostring(sent))
      return
    end
    if action == "focus" then
      local sent = system.focus_project_sidebar(true)
      core.log_quiet("Sidebar takes the keyboard: Window=%d sent=%s", id, tostring(sent))
      return
    end
    for _, project in ipairs(core.project_sidebar or {}) do
      if project.row_id == row_id then
        local sent
        if action == "select" then
          core.log_quiet("Sidebar selection: Window=%d Project=%d owner=%d", id, project.id, project.window_id)
          system.select_project(project.path)
          return
        elseif action == "unload" then
          sent = system.unload_project(project.path)
        elseif action == "move" then
          sent = system.move_project(project.id, target)
        elseif action == "open_window" then
          sent = system.open_project_window(project.path)
        elseif action == "copy_path" then
          system.set_clipboard((project.path:gsub("/", PATHSEP)))
          sent = true
        elseif action == "show_in_folder" then
          sent = common.show_in_folder(project.path)
        end
        core.log_quiet("Sidebar %s: Window=%d Project=%d target=%s sent=%s", action, id, project.id or 0,
          tostring(target), tostring(sent))
        return
      end
    end
    core.log_quiet("Sidebar %s dropped: Window=%d row=%s is not in the model (%d rows)", action, id,
      tostring(row_id), #(core.project_sidebar or {}))
  end, collapsed[id], seen, snoozes, snooze_spans, failed_prompts)
  surfaces[id] = surface
  core.log_quiet("Sidebar surface created: Window=%d", id)
end
-- Projects save the Color Theme; the Sidebar draws with the saved one, or with a Project's unsaved preview.
local function apply_color_theme(preview)
  local name = color_theme.saved_name()
  local ok, err
  if preview then
    ok, err = pcall(color_theme.load_preview, preview)
    if ok then name = err .. " (preview)" end
  end
  if not ok then
    if preview then core.log_quiet("Sidebar Color Theme preview failed: %s", tostring(err)) end
    ok, err = pcall(color_theme.load_style, name)
  end
  if not ok then
    core.log_quiet("Sidebar Color Theme %s failed: %s", name, tostring(err))
    color_theme.load_style("dark")
  end
  for _, surface in pairs(surfaces) do surface.redraw = true end
  core.redraw = true
  -- The wallpaper's tint follows the Color Theme.
  core.color_theme_generation = (core.color_theme_generation or 0) + 1
  -- The shell draws an empty Project area and its Window controls in these colours.
  local delivered = system.set_shell_colors(color_theme.shell_colors(require "core.style"))
  core.log_quiet("Sidebar Color Theme: %s shell_colors=%s", name, tostring(delivered))
end
local function sync_surfaces()
  for _, item in ipairs(system.sidebar_surfaces()) do
    local surface = surfaces[item.id]
    if item.removed then
      if surface then
        if current == surface then current = nil end
        renwindow.close(surface.window)
        surfaces[item.id] = nil
        core.log_quiet("Sidebar surface removed: Window=%d", item.id)
      end
    elseif not surface then
      save()
      system.activate_sidebar_surface(item.id)
      add_surface(item.id, renwindow.create("Sidebar", 240, 600))
      current = nil
    end
  end
end
function core.init()
  core.log_items = {}
  core.session_log = require("core.session_log").start(USERDIR .. PATHSEP .. "logs")
  core.log_quiet = function(...)
    if core.session_log then core.session_log:write("INFO", string.format(...), "Sidebar") end
  end
  core.log_quiet("Sidebar frontend started")
  -- Keep list navigation, line editing for the search field, and keys that do not act on the cursor's row.
  -- Pane close unloads a Project header. Other keys with Ctrl or Alt go to the cursor's Pane or Project.
  -- Keys that close or reopen Panes keep the keyboard here, so the user can close several Panes in a row.
  local ok, settings = pcall(dofile, USERDIR .. "/user_settings.lua")
  local saved_config = ok and type(settings) == "table" and settings.config
  local custom = type(saved_config) == "table" and saved_config.custom_keybindings
  if type(saved_config) == "table" and type(saved_config.sidebar_peek) == "boolean" then
    require("core.config").sidebar_peek = saved_config.sidebar_peek
  end
  -- Simple Mode hides the Terminal items of the Project menu.
  if type(saved_config) == "table" and type(saved_config.simple_mode) == "boolean" then
    require("core.config").simple_mode = saved_config.simple_mode
  end
  -- Keep the editor's bindings after the Sidebar replaces the active keymap below.
  local editor_bindings = keymap.reverse_map
  local function bindings_for(name)
    local saved = type(custom) == "table" and custom[name]
    return type(saved) == "table" and saved or editor_bindings[name] or {}
  end
  local LineInput, line_bindings = require "core.line_input", {}
  for _, name in ipairs(LineInput.COMMANDS) do line_bindings[name] = bindings_for("core:" .. name) end
  local numbered_panes, number_bindings = require "core.numbered_panes", {}
  for number = 1, numbered_panes.COUNT do
    number_bindings[number] = bindings_for("pane:focus_number_" .. number)
  end
  keymap.map, keymap.reverse_map = {}, {}
  command.add(nil, {
    ["core:focus_project_sidebar"] = function() system.focus_project_sidebar(false) end,
  })
  -- The keys that move focus between the parts of a Pane also leave the Sidebar, whatever its cursor's row is.
  for _, name in ipairs {"core:focus_project_sidebar", "pane:focus_local_next", "pane:focus_local_previous"} do
    for _, binding in ipairs(bindings_for(name)) do keymap.add {[binding] = "core:focus_project_sidebar"} end
  end
  for _, name in ipairs {"pane:close", "pane:close_others", "core:reopen_last_closed_pane"} do
    for _, binding in ipairs(bindings_for(name)) do
      keymap.add {[binding] = function()
        if not current then return false end
        if name == "pane:close" and current.view:unload_cursor_project(current.key_repeat) then return true end
        if name ~= "core:reopen_last_closed_pane" then
          local row = current.view:get_cursor()
          -- A session row has no Pane. An untargeted Close would close the Project's active Pane instead.
          if not row or row.kind ~= "tab" then return true end
        end
        return current.view:forward_key(binding, true)
      end}
    end
  end
  -- The Context Menu keys open the cursor row's menu. A row without one forwards the key to its Pane or Project.
  -- Mouse bindings stay out: a right-click on a row opens its menu.
  for _, binding in ipairs(bindings_for("core:show_context_menu")) do
    if not binding:find("click") then
      keymap.add {[binding] = function()
        if not current then return false end
        return current.view:open_cursor_menu() or current.view:forward_key(binding)
      end}
    end
  end
  -- Copy puts the cursor row's name on the clipboard. The search field's copy goes first while it has a query.
  for _, binding in ipairs(bindings_for("core:copy")) do
    keymap.add {[binding] = function() return current ~= nil and current.view:copy_cursor_name() end}
  end
  for _, direction in ipairs {"back", "forward", "oldest", "newest"} do
    local name = "pane:history_" .. direction
    command.add(nil, {[name] = function()
      return current ~= nil and current.view:move_pane_history(direction)
    end})
    for _, binding in ipairs(bindings_for(name)) do keymap.add {[binding] = name} end
  end
  -- Numbered Panes stay in this Window. Focusing one gives the keyboard back to the Projects.
  for number = 1, numbered_panes.COUNT do
    local name = "pane:focus_number_" .. number
    command.add(nil, {[name] = function()
      if not current then return false end
      local item, stamped = numbered_panes.target(core.project_sidebar, number, seen, snoozes, current.id)
      if not item then
        core.log_quiet("Sidebar Numbered Pane %d: none of %d pending Panes", number, stamped)
        return false
      end
      system.focus_project_sidebar(false)
      local sent = numbered_panes.request(item.path, item.id)
      core.log_quiet("Sidebar Numbered Pane %d: Project=%s pane=%s sent=%s", number, item.path, tostring(item.id),
        tostring(sent))
    end})
    for _, binding in ipairs(number_bindings[number]) do keymap.add {[binding] = name} end
  end
  for binding, key in pairs {
    up = "up", down = "down", left = "left", right = "right", home = "home", ["end"] = "end",
    ["return"] = "return", ["keypad enter"] = "keypad enter", escape = "escape", ["alt+shift+r"] = "peek",
    ["ctrl+up"] = "previous_project", ["ctrl+down"] = "next_project",
  } do
    local name = "sidebar:" .. key:gsub(" ", "_")
    command.add(nil, {[name] = function()
      if current then current.view:on_key_pressed(key, current.key_repeat) end
    end})
    keymap.add {[binding] = name}
  end
  -- Added last, so they go first. Without a query they decline, and Left, Right, Home and End move through the list.
  for _, name in ipairs(LineInput.COMMANDS) do
    local sidebar_name = "sidebar:" .. name
    command.add(function()
      return current ~= nil and current.view:edits(name)
    end, {[sidebar_name] = function() current.view:edit(name) end})
    for _, binding in ipairs(line_bindings[name]) do keymap.add {[binding] = sidebar_name} end
  end
  keymap.add {["alt+r"] = "sidebar:return"}
  if core.session_log then core.session_log:flush() end
  -- `require "core"` made the style fonts at the startup SCALE, before the Sidebar knew its Window's scale.
  local style_scale = SCALE
  local window = renwindow.create("Sidebar", 240, 600)
  core.window, core.active_window = window, window
  SCALE = system.get_scale(window)
  -- Highlights in Context Menus step at this rate.
  core.fps = require("core.config").fps
  load_collapsed()
  load_seen()
  load_snoozes()
  load_snooze_spans()
  load_zoom()
  apply_color_theme()
  SidebarView = require "core.sidebar_view"
  context_menu = require "core.context_menu"
  style = require "core.style"
  wallpapers = require "core.wallpapers"
  load_wallpaper()
  -- Terminal titles carry spinners and symbols the text font lacks. The editor's fallbacks draw them.
  local font_fallbacks = require "core.font_fallbacks"
  local font = font_fallbacks.group(style.font, font_fallbacks.load(style.font:get_size(), "Sidebar"))
  -- A blended surface keeps one alpha per pixel. Subpixel text would lose the backdrop in some channels and show
  -- dark coloured outlines over a bright wallpaper. Copies at other scales keep this antialiasing.
  if system.is_surface_transparent() then
    font = font:copy(font:get_size(), {antialiasing = "grayscale"})
    core.log_quiet("Sidebar font uses grayscale antialiasing on a transparent surface")
  end
  base_fonts = {}
  for key, base in pairs {font = font, icon_font = style.icon_font, menu_icon_font = style.menu_icon_font} do
    base_fonts[key] = {font = base, size = base:get_size() / style_scale}
  end
  local id = system.get_anvil_window_id()
  add_surface(id, window)
  activate(id)
  publish_recents()
end
function core.run() end
function core.on_event(name, ...)
  if name == "quit" or name == "shelllost" then core.quit_request = true; return end
  if not current then return end
  if name == "panerequest" then
    -- Each Window keeps its own folds, so a fold reaches every Sidebar surface. A Snooze is shared.
    local text = ...
    local ok, request = pcall(require("core.json").decode, text)
    if ok and type(request) == "table" and request.action == "fold" then
      for _, surface in pairs(surfaces) do surface.view:on_request(text) end
    else
      current.view:on_request(text)
    end
    core.redraw = true
    return
  end
  local handlers = current.menu_host.handlers
  if handlers and menu_event(handlers, name, ...) then
    -- The open Context Menu took the event.
  elseif name == "projectsidebarchanged" then
    core.project_sidebar_request = nil
    current.query_needed = true
    helper_check = 0
  elseif name == "projectsidebar" then saved_event(name, ...)
  elseif name == "focusgained" or name == "focuslost" then
    keymap.modkeys = {}
    current.suppress_text = false
    local model = core.project_sidebar
    local refresh_pending = current.query_needed or core.project_sidebar_request ~= nil
      or model and current.revision ~= model.revision
    current.view:on_focus(name == "focusgained", refresh_pending, name == "focuslost" and (...) == true)
    core.log_quiet("Sidebar keyboard focus: Window=%d focused=%s", current.id, tostring(current.view.focused))
    core.redraw = true
  elseif name == "keypressed" then
    local _, info = ...
    current.key_repeat = info and info["repeat"] == true
    local performed, stroke = keymap.on_key_pressed(...)
    -- A key that the Sidebar binds stays here, even when its command declines.
    if not performed and stroke and not keymap.map[stroke] then performed = current.view:forward_key(stroke) end
    current.suppress_text = performed
    core.redraw = true
  elseif name == "keyreleased" then
    keymap.on_key_released(...)
  elseif name == "textinput" then
    if not current.suppress_text then current.view:on_text_input(...) end
    core.redraw = true
  elseif name == "mousepressed" then
    local button, x, y = ...
    core.log_quiet("Sidebar press: Window=%d button=%s x=%d y=%d", current.id, button, x, y)
    current.view:set_size(strip_size(core.window))
    current.view:on_mouse_pressed(button, x, y); core.redraw = true
  elseif name == "mousereleased" then
    local button, x, y = ...
    core.log_quiet("Sidebar release: Window=%d button=%s x=%d y=%d drag=%s", current.id, button, x, y,
      tostring(current.view.drag ~= nil))
    current.view:on_mouse_released(button, x, y); core.redraw = true
  elseif name == "mousemoved" then
    local x, y = ...
    current.view:set_size(strip_size(core.window))
    if current.view:on_mouse_moved(x, y) then core.redraw = true end
    current.pointer_y = y
  elseif name == "mouseleft" then
    current.pointer_y = nil
    if current.view:on_mouse_left() then core.redraw = true end
    -- The shell shows the Project's cursor outside the Sidebar.
    current.cursor = nil
  elseif name == "dropbegin" then
    current.view:on_drop_begin()
  elseif name == "dropmoved" then
    current.view:on_drop_moved(...); core.redraw = true
  elseif name == "filedropped" then
    local filename, x, y = ...
    current.view:on_file_dropped(system.absolute_path(filename) or filename, x, y)
  elseif name == "textdropped" then
    current.view:on_text_dropped(...)
  elseif name == "dropcomplete" then
    local taken = current.view:on_drop_complete()
    core.log_quiet("Sidebar drop: Window=%d taken=%s", current.id, tostring(taken))
    core.redraw = true
  elseif name == "mousewheel" then
    local _, height = renwindow.get_size(core.window)
    current.view:on_mouse_wheel((...), height, current.pointer_y); core.redraw = true
  elseif name == "resized" or name == "exposed" or name == "displaychanged" or name == "windowconfiguration" then
    if name == "resized" then
      local width, height = renwindow.get_size(core.window)
      local configured_w, configured_h = ...
      core.log_quiet("Sidebar surface resized: configured=%sx%s surface=%dx%d",
        tostring(configured_w), tostring(configured_h), width, height)
    end
    core.redraw = true
  end
  if name:find("^mouse") and name ~= "mouseleft" then
    local cursor = current.menu_host.handlers and "arrow" or current.view:pointer_cursor()
    if cursor ~= current.cursor then
      current.cursor = cursor
      system.set_cursor(cursor)
    end
  end
  save()
end
function core.run_step()
  sync_surfaces()
  -- A Theme Editor drag sends many previews. Only the latest one in this step matters.
  local theme_change
  while true do
    local event = table.pack(system.poll_event())
    if not event[1] then break end
    local native_id = system.get_last_event_window_id()
    sync_surfaces()
    local id
    for candidate, surface in pairs(surfaces) do
      if surface.native_id == native_id then id = candidate end
    end
    if event[1] == "imagedecoded" then
      if wallpapers.receive() then
        for _, surface in pairs(surfaces) do surface.redraw = true end
        core.redraw = true
      end
    elseif event[1] == "colorthemechanged" then
      theme_change = {}
    elseif event[1] == "colorthemepreview" then
      theme_change = {preview = event[2] ~= "" and event[2] or nil}
    elseif event[1] == "zoomchanged" then
      -- Each surface takes the new scale when it next activates.
      set_zoom(event[2])
    elseif event[1] == "simplemodechanged" then
      require("core.config").simple_mode = event[2]
      core.log_quiet("Sidebar Simple Mode: %s", tostring(event[2]))
    elseif event[1] == "projectsidebarchanged" and not native_id then
      for _, surface in pairs(surfaces) do surface.request, surface.query_needed = nil, true end
      core.project_sidebar_request = nil
      helper_check = 0
    elseif event[1] == "panerequest" then
      core.on_event(table.unpack(event, 1, event.n))
    elseif activate(id) or event[1] == "quit" or event[1] == "shelllost" then
      core.on_event(table.unpack(event, 1, event.n))
    end
  end
  if theme_change then apply_color_theme(theme_change.preview) end
  sync_surfaces()
  if core.quit_request then
    if core.session_log then core.session_log:close(); core.session_log = nil end
    return false
  end
  local pending, spin_at = false, nil
  -- A Project reports when its user accepts an invite, which wakes the Sidebar. While the access lasts, look for its end.
  if system.get_time() >= helper_check then
    helper, helper_check = require("core.machine_invite").active_helper(), system.get_time() + HELPER_SECONDS
  end
  local prompts_changed = false
  if system.get_time() >= prompts_check then
    prompts_changed, prompts_check = load_failed_prompts(), system.get_time() + PROMPTS_SECONDS
  end
  for id, surface in pairs(surfaces) do
    if activate(id) then
      if prompts_changed then surface.view:rebuild_rows(); core.redraw = true end
      if surface.view:set_helper(helper) then core.redraw = true end
      local visible, now = system.window_should_render(core.window), system.get_time()
      if core.project_sidebar_request and now - core.project_sidebar_request.started >= 5 then
        core.project_sidebar_request = nil
        surface.query_needed = true
        core.log_quiet("Sidebar snapshot timed out: Window=%d", id)
      end
      if visible and surface.query_needed and core.request_project_sidebar() then
        surface.query_needed = false
      end
      -- Ages tick each minute, and Projects move between groups as they age.
      if visible and surface.view:refresh_ages() then core.redraw = true end
      if core.project_sidebar and surface.revision ~= core.project_sidebar.revision then
        surface.revision = core.project_sidebar.revision
        surface.view:set_model(core.project_sidebar, id); core.redraw = true
      end
      -- A working Terminal's spinner turns between the host's title reports.
      if visible and surface.spin_at and now >= surface.spin_at then core.redraw = true end
      local draws_backdrop = system.draws_window_backdrop()
      if draws_backdrop ~= surface.backdrop then
        surface.backdrop = draws_backdrop
        if draws_backdrop then load_wallpaper() end
        core.redraw = true
      end
      if visible and core.redraw then
        local width, height = renwindow.get_size(core.window)
        renderer.begin_frame(core.window)
        if draws_backdrop then
          core.clip_rect_stack = {{0, 0, width, height}}
          renderer.set_clip_rect(0, 0, width, height)
          wallpapers.draw(backdrop, 0, 0, width, height, false)
        end
        surface.view:draw(strip_size(core.window), height)
        local menu_moves = draw_menu(surface, width, height)
        renderer.end_frame()
        core.redraw = false
        local delay = surface.view:animation_delay(now, not system.app_has_focus(core.window))
        if menu_moves then delay = math.min(delay or math.huge, 1 / core.fps) end
        surface.spin_at = delay and now + delay
      end
      -- A new Peek moves the cursor's highlight, so the next frame draws at once.
      if visible and surface.view:update_peek(now) then core.redraw, surface.spin_at = true, now end
      if surface.view.peek_due then surface.spin_at = math.min(surface.spin_at or math.huge, surface.view.peek_due) end
      local release = surface.view.numbers_release
      if release then surface.spin_at = math.min(surface.spin_at or math.huge, release) end
      if not visible then surface.spin_at = nil end
      if surface.spin_at then spin_at = math.min(spin_at or math.huge, surface.spin_at) end
      pending = pending or core.project_sidebar_request ~= nil
      save()
    end
  end
  -- Keep fonts only for scales still used by a live surface. Activation never resizes them.
  local used = {}
  for _, surface in pairs(surfaces) do used[surface.scale] = true end
  for scale in pairs(fonts) do if not used[scale] then fonts[scale] = nil end end
  -- Wake each minute so ages stay current, and when a Snooze comes due. The wait can stop counting while the
  -- computer sleeps, so each wake compares Snoozes with the clock again.
  local now = os.time()
  local minute = 60 - now % 60
  for _, time in pairs(snoozes) do
    if time > now then minute = math.min(minute, time - now) end
  end
  if helper then minute = math.min(minute, HELPER_SECONDS) end
  journal_snooze_changes()
  if pending then system.wait_event(.01)
  elseif spin_at then system.wait_event(math.max(0, math.min(minute, spin_at - system.get_time())))
  else system.wait_event(minute) end
  return true
end
return core
