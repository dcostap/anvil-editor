-- mod-version:3 priority:101
-- A small Telescope-like fuzzy/search overlay for Anvil.
local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local common = require "core.common"
local config = require "core.config"
local text_search = require "core.text_search"
local http = require "core.http"
local storage = require "core.storage"
local Buffer = require "core.buffer"
local TextView = require "core.textview"
local ImageView = require "core.imageview"
local file_context = require "core.file_context"
local TitleBar = require "core.titlebar"
local poi = require "core.poi"
local project_paths = require "core.project_paths"
local project_files = require "core.project_files"
local panes = require "core.panes"
local view_icons = require "core.view_icons"
local path_tree = require "plugins.path_tree"
local Widget = require "widget"
local TextBox = require "widget.textbox"
local fuzzy_native = require "fuzzy"
local preview_text_view = require "plugins.fuzzy_searcher.preview_text_view"

local BUNDLED_PLUGIN_DIR = DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "fuzzy_searcher"
local USER_PLUGIN_DIR = USERDIR .. PATHSEP .. "plugins" .. PATHSEP .. "fuzzy_searcher"
local RECENT_COMMANDS_FILE = USER_PLUGIN_DIR .. PATHSEP .. "recent_commands.txt"
local RECENT_PROJECT_TIMES_FILE = USER_PLUGIN_DIR .. PATHSEP .. "recent_project_times.lua"
local EXACT_GREP_SLICE_SECONDS = 0.002

local function bundled_tool(name)
  local bundled = BUNDLED_PLUGIN_DIR .. PATHSEP .. name
  if system.get_file_info(bundled) then return bundled end
  return USER_PLUGIN_DIR .. PATHSEP .. name
end

local fuzzy_searcher = {
  modifiers = require "plugins.fuzzy_searcher.modifiers",
  search = require "plugins.fuzzy_searcher.search",
  open_transition = require "plugins.fuzzy_searcher.open_transition",
  projects = require "plugins.fuzzy_searcher.projects",
  terminals = require "plugins.fuzzy_searcher.terminals",
  other_projects = require "plugins.fuzzy_searcher.other_projects",
  item_rows = require "plugins.fuzzy_searcher.item_rows",
  file_menu = require "plugins.fuzzy_searcher.file_menu",
  project_look = require "core.project_look",
  copy_feedback = require "core.copy_feedback",
  encoded_data = require "core.encoded_data",
  file_icons = require "core.file_icons",
  result_limit = 30,
  max_result_limit = 500,
  width = 0.90,
  height = 0.80,
  -- Unscaled sizes. layout() multiplies them by the current SCALE, which changes with the display.
  side_padding_reduce_width = 1500,
  min_width = 1200,
  min_side_padding = nil,
  min_height = 650,
  preview_width = 0.50,
  deep_code_results_height = 0.42,
  rg = PLATFORM == "Windows" and bundled_tool("rg.exe") or "rg",
  fuzzy_candidate_limit = 500,
  fuzzy_scan_limit = 10000,
  fuzzy_line_max_chars = 1200,
  fuzzy_time_slice = 0.006,
  grep_path_column_width = 0.50,
  preview_debug = false,
  preview_text_max_bytes = 2 * 1024 * 1024,
  loading_feedback_delay = 0.20,
}

local FSView = Widget:extend()
view_icons.register("fuzzy", view_icons.ui("L"))
local active_view

fuzzy_searcher._perf_scope_begin = require("core.perf").scope_begin
fuzzy_searcher._perf_scope_end = require("core.perf").scope_end

function fuzzy_searcher._perf_file_open_begin(path, source)
  local perf = package.loaded["core.perf"]
  return perf and perf.file_open_begin and perf.file_open_begin(path, source)
end

function fuzzy_searcher._perf_file_open_stage_begin(name)
  local perf = package.loaded["core.perf"]
  return perf and perf.file_open_stage_begin and perf.file_open_stage_begin(name)
end

function fuzzy_searcher._perf_file_open_stage_end(token)
  if not token then return end
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_stage_end then perf.file_open_stage_end(token) end
end

function fuzzy_searcher._perf_file_open_attach_view(view)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_attach_view then perf.file_open_attach_view(view) end
end

function fuzzy_searcher._perf_file_open_mark(name, detail)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_mark then perf.file_open_mark(name, detail) end
end

function fuzzy_searcher._perf_file_open_fail(reason)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_fail then perf.file_open_fail(reason) end
end

local open
local open_static_results

local modal_modkey_map = {
  ["left ctrl"] = "ctrl", ["right ctrl"] = "ctrl",
  ["left shift"] = "shift", ["right shift"] = "shift",
  ["left alt"] = "alt", ["right alt"] = "altgr",
  ["left gui"] = "super", ["right gui"] = "super",
  ["left windows"] = "super", ["right windows"] = "super",
}
local modal_modkeys = { "ctrl", "shift", "alt", "altgr", "super" }
local function modal_normalize_stroke(stroke)
  local stroke_table = {}
  for key in stroke:gmatch("[^+]+") do table.insert(stroke_table, key) end
  table.sort(stroke_table, function(a, b)
    if a == b then return false end
    for _, mod in ipairs(modal_modkeys) do
      if a == mod or b == mod then return a == mod end
    end
    return a < b
  end)
  return table.concat(stroke_table, "+")
end

local function modal_modkey_pressed(mod, event)
  if type(event) == "table" then
    local pressed = event[mod]
    if mod == "super" and pressed == nil then pressed = event.gui end
    if pressed ~= nil then
      if event.altgr and (mod == "ctrl" or mod == "alt") then return false end
      return pressed == true
    end
  end
  return keymap.modkeys[mod] == true
end

local function modal_key_to_stroke(key, event)
  local keys = { key }
  for _, mod in ipairs(modal_modkeys) do
    if modal_modkey_pressed(mod, event) then table.insert(keys, mod) end
  end
  return modal_normalize_stroke(table.concat(keys, "+"))
end

local function modal_modkeys_string()
  local keys = {}
  for _, mod in ipairs(modal_modkeys) do
    if keymap.modkeys[mod] then keys[#keys+1] = mod end
  end
  return #keys > 0 and table.concat(keys, "+") or "none"
end

local function scale_mouse_wheel_modkeys_pressed()
  local scale_key = PLATFORM == "Mac OS X" and "cmd" or "ctrl"
  if not keymap.modkeys[scale_key] then return false end
  for key, pressed in pairs(keymap.modkeys) do
    if pressed and key ~= scale_key and key ~= "shift" then return false end
  end
  return true
end

local function current_picker()
  if active_view and active_view:is_visible() then return active_view end
  local view = core.fuzzy_searcher_active_view
  if view and view.is_visible and view:is_visible() then
    active_view = view
    return view
  end
end

local function view_label(view)
  if not view then return "nil" end
  local label = view.type_name or view.name
  if type(view.get_name) == "function" then
    local ok, name = pcall(view.get_name, view)
    if ok and name and name ~= "" then label = label and (label .. ":" .. name) or name end
  end
  return tostring(label or view)
end

local function fuzzy_focus_log(event, picker, extra)
  picker = picker or current_picker()
  local input = picker and picker.input
  local input_textview = input and input.textview
  local visible = picker and picker.is_visible and picker:is_visible() or false
  local text_len = "nil"
  if input and type(input.get_text) == "function" then
    local ok, text = pcall(input.get_text, input)
    if ok and text then text_len = tostring(#text) end
  end
  core.log_quiet(
    "Fuzzy focus: %s active=%s child=%s input=%s textview=%s input_active=%s visible=%s text_len=%s%s",
    tostring(event),
    view_label(core.active_view),
    view_label(picker and picker.child_active),
    view_label(input),
    view_label(input_textview),
    tostring(input and input.active),
    tostring(visible),
    text_len,
    extra and (" " .. tostring(extra)) or ""
  )
end

local function ensure_input_focus(picker, reason)
  if not picker or not picker.input then return end
  picker:swap_active_child(picker.input)
  local input_view = picker.input.input_text and picker.input.textview or picker.input
  if input_view and core.active_view ~= input_view then
    local restore = file_context.current_content_view(core.active_view) or core.active_view
    if restore and restore ~= picker and restore ~= picker.input and restore ~= input_view then
      picker.prev_view = restore
    end
    core.set_active_view(input_view)
    picker.input:activate()
  end
  if reason then fuzzy_focus_log(reason, picker) end
end

local function modal_picker_command_allowed(cmd)
  if type(cmd) ~= "string" then return false end
  return cmd:match("^fuzzy:") ~= nil
      or cmd == "core:open_text_capture"
      or cmd == "core:show_context_menu"
      or cmd == "core:activate_point_of_interest"
      or cmd == "core:activate_point_of_interest_alternate"
      or cmd == "pane:focus_local_next"
      or cmd == "pane:focus_local_previous"
end

local function modal_textbox_command_allowed(cmd)
  if type(cmd) ~= "string" then return false end
  if cmd == "editor:select_previous_camel_hump"
      or cmd == "editor:select_next_camel_hump"
      or cmd == "editor:extend_selection_smart"
      or cmd == "editor:shrink_selection_smart"
      or cmd == "editor:expand_selection_block"
      or cmd == "editor:select_to_matching"
  then
    return true
  end
  if cmd:match("^core:move_to_") or cmd:match("^core:select_to_") then return true end
  if cmd:match("^core:delete") then return true end
  return cmd == "core:backspace"
      or cmd == "core:copy"
      or cmd == "core:cut"
      or cmd == "core:paste"
      or cmd == "core:undo"
      or cmd == "core:redo"
      or cmd == "core:select_all"
      or cmd == "core:select_none"
end

local function modal_command(stroke, predicate)
  local commands = keymap.map[stroke]
  if not commands then return nil end
  for _, cmd in ipairs(commands) do
    if predicate(cmd) then return cmd end
  end
end

local function modal_picker_command(stroke, picker)
  -- Ctrl+Enter is also claimed by local IntelliJ conflict disabling. Keep the
  -- picker modal command authoritative even when the global keymap was later
  -- overwritten.
  if stroke == "ctrl+return" then return "fuzzy:confirm_new_group" end
  local cmd = modal_command(stroke, modal_picker_command_allowed)
  if cmd == "fuzzy:copy_selected" then
    local textview = picker and picker.input and picker.input.textview
    local state = textview and textview:get_selection_state()
    for i = 1, #(state and state.selections or {}), 4 do
      if state.selections[i] ~= state.selections[i + 2]
      or state.selections[i + 1] ~= state.selections[i + 3] then
        return nil
      end
    end
  end
  return cmd
end

local function modal_textbox_command(stroke)
  return modal_command(stroke, modal_textbox_command_allowed)
end

local modal_non_text_keys = {
  ["escape"] = true, ["return"] = true, ["keypad enter"] = true,
  ["tab"] = true, ["backspace"] = true, ["delete"] = true, ["insert"] = true,
  ["up"] = true, ["down"] = true, ["left"] = true, ["right"] = true,
  ["home"] = true, ["end"] = true, ["pageup"] = true, ["pagedown"] = true,
  ["capslock"] = true, ["numlock"] = true, ["scrolllock"] = true,
  ["printscreen"] = true, ["pause"] = true, ["menu"] = true,
}
for i = 1, 24 do modal_non_text_keys["f" .. i] = true end

local function modal_should_let_text_input_through(key, stroke, event)
  -- Printable text arrives through a later textinput event. If we consume the
  -- keypressed event for plain/shifted characters, Anvil/SDL can suppress
  -- that textinput, so normal typing appears broken. Ctrl/Alt/Super combos are
  -- shortcuts and stay modal-blocked unless explicitly allowed.
  if modal_modkey_pressed("super", event) then return false end
  if modal_modkey_pressed("ctrl", event) or modal_modkey_pressed("alt", event) then
    -- On Windows AltGr can appear as ctrl+alt, but it is used to enter
    -- printable characters like @/# on many layouts. If the physical AltGr
    -- modifier is down, do not treat ctrl/alt as shortcut blockers.
    if not modal_modkey_pressed("altgr", event) then return false end
  end
  if modal_textbox_command(stroke) or modal_non_text_keys[key] then return false end
  return type(key) == "string" and key ~= ""
end
fuzzy_searcher.files_cache_root = nil
fuzzy_searcher.files_cache = nil
fuzzy_searcher.files_indexing = false
fuzzy_searcher.files_generation = 0
fuzzy_searcher.files_scan_generation = 0
fuzzy_searcher.files_refresh_requested = false
fuzzy_searcher.files_scan_proc = nil
fuzzy_searcher.files_scope_generation = 0
fuzzy_searcher.files_metadata = {}
fuzzy_searcher.folders_cache = {}
fuzzy_searcher.folders_fuzzy_index = nil
fuzzy_searcher.files_fuzzy_index = nil
fuzzy_searcher.files_fuzzy_index_generation = -1
fuzzy_searcher.files_fuzzy_index_kind = nil
fuzzy_searcher.files_materialized_cache = nil
fuzzy_searcher.files_materialized_generation = -1
fuzzy_searcher.files_last_scan_diagnostics = nil
fuzzy_searcher.files_scan_reason = nil
fuzzy_searcher.files_skip_next_picker_refresh = false
fuzzy_searcher.files_cache_test_override = false
local recent_commands = {}
local recent_command_set = {}
fuzzy_searcher.command_usage = storage.load("fuzzy_searcher", "command_usage")
if type(fuzzy_searcher.command_usage) ~= "table" then fuzzy_searcher.command_usage = {} end
local recent_project_times = {}
local line_count_cache = {}
local grep_stream
local grep_generation = 0
local file_search_generation = 0
local symbol_generation = 0
local fuzzy_grep_jobs = {}

local function project_dir()
  local p = core.root_project and core.root_project()
  return common.normalize_path((p and p.path) or system.absolute_path("."))
end

local function display_root(root)
  return require("core.machine_project").label(root, true) or (common.home_encode and common.home_encode(root) or root)
end

---The size of the file index, such as "42 files · 3 folders".
---It names the Project roots only when there are several.
function fuzzy_searcher.index_label(files, folders, roots)
  roots = roots or project_paths.search_roots("files")
  local function count_label(count, one, many)
    return string.format("%d %s", count, count == 1 and one or many)
  end
  local label = count_label(files, "file", "files") .. " · " .. count_label(folders, "folder", "folders")
  if #roots > 1 then label = label .. " · " .. count_label(#roots, "root", "roots") end
  return label
end

function fuzzy_searcher.matches_label(count, has_more)
  return string.format("%d%s %s", count, has_more and "+" or "", count == 1 and not has_more and "match" or "matches")
end

function fuzzy_searcher.remember_file_metadata(meta, metadata)
  if not (meta and meta.text and meta.abs_path) then return nil end
  metadata = metadata or fuzzy_searcher.files_metadata
  local text = meta.text
  local existing = metadata[text]
  if existing and not common.path_equals(existing.abs_path, meta.abs_path) then
    if project_files.info(existing.abs_path) then
      text = string.format("%s  —  %s", text, display_root(meta.abs_path))
      meta = common.merge(meta, { text = text, disambiguated = true })
    else
      metadata[text] = nil
    end
  end
  metadata[text] = meta
  return text
end

function fuzzy_searcher.file_display_item(abs_path, metadata)
  local display = project_paths.display_path(abs_path, { kind = "files" })
  if not display then return nil end
  return fuzzy_searcher.remember_file_metadata(display, metadata)
end

local function fullpath(path)
  if type(path) == "table" then
    if path.abs_path then return common.normalize_path(path.abs_path) end
    if path.root_path and path.relative_path then
      return common.normalize_path(path.root_path .. PATHSEP .. path.relative_path)
    end
    return fullpath(path.path or path.file or path.text or "")
  end
  path = tostring(path or "")
  if path == "" then return project_dir() end
  local meta = fuzzy_searcher.files_metadata[path]
  if meta and meta.abs_path then return common.normalize_path(meta.abs_path) end
  local resolved = project_paths.absolute_path(path)
  if resolved then return common.normalize_path(resolved) end
  local normalized = common.normalize_path(path)
  if normalized and common.is_absolute_path(normalized) then return normalized end
  return project_dir() .. PATHSEP .. path:gsub("[/\\]", PATHSEP)
end

---Return the File Tree Git status kind for a file result when available.
---@param file string
---@return string?
function fuzzy_searcher.git_kind_for_file(file)
  local info = path_tree.git_info_for_file(fullpath(file))
  return info and info.kind
end

function fuzzy_searcher.current_file_pane_markers(max_width)
  local font = TitleBar.pane_marker_font()
  local numbers_by_path = {}
  local recent = require("core.numbered_panes").local_numbers()
  for _, pane in ipairs(panes.ordered()) do
    local path = file_context.view_file_path(pane.current_view)
    local key = path and common.path_compare_key(path)
    if key and recent[pane.id] then
      local numbers = numbers_by_path[key] or {}
      numbers_by_path[key] = numbers
      numbers[#numbers+1] = recent[pane.id]
    end
  end

  local markers = {}
  for key, numbers in pairs(numbers_by_path) do
    table.sort(numbers)
    local text = table.concat(numbers, "·")
    if font:get_width(text) > max_width and #numbers > 1 then
      text = tostring(numbers[1]) .. "+"
    end
    if font:get_width(text) > max_width then text = tostring(numbers[1]) end
    markers[key] = { text = text, font = font }
  end
  return markers
end

local function file_result_key(path)
  local normalized = common.normalize_path(fullpath(path))
  return normalized and common.path_compare_key(normalized)
end

local function compact_age(ts)
  ts = tonumber(ts)
  if not ts then return nil end
  local elapsed = math.max(0, os.time() - ts)
  local hour = 60 * 60
  local day = 24 * hour
  local week = 7 * day
  if elapsed < day then return tostring(math.floor(elapsed / hour)) .. "h" end
  if elapsed < week then return tostring(math.floor(elapsed / day)) .. "d" end
  return tostring(math.floor(elapsed / week)) .. "w"
end

local function filetime_to_time(filetime)
  if filetime == nil then return nil end
  local n = tonumber(filetime)
  if not n then return nil end
  return math.floor((n / 10000000) - 11644473600)
end

local function format_size(size)
  local n = tonumber(size)
  if not n then return "" end
  if n < 1024 then return tostring(n) .. " B" end
  if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
  if n < 1024 * 1024 * 1024 then return string.format("%.1f MB", n / (1024 * 1024)) end
  return string.format("%.2f GB", n / (1024 * 1024 * 1024))
end

local function get_recent_projects()
  local out, seen = {}, {}
  for _, path in ipairs(core.recent_projects or {}) do
    if not require("core.machine_project").is_key(path) then path = common.normalize_path(path) end
    local key = common.path_compare_key(path)
    if path and path ~= "" and key and not seen[key] then
      out[#out+1] = path
      seen[key] = true
    end
  end
  return out
end

local function load_recent_project_times()
  local ok, t = pcall(dofile, RECENT_PROJECT_TIMES_FILE)
  if ok and type(t) == "table" then recent_project_times = t end
end

local function save_recent_project_times()
  common.mkdirp(USER_PLUGIN_DIR)
  local fp = io.open(RECENT_PROJECT_TIMES_FILE, "wb")
  if not fp then return end
  fp:write("return " .. common.serialize(recent_project_times, { pretty = true }))
  fp:close()
end

local function remember_project_open(path, when)
  if type(path) == "table" then path = path.path end
  path = common.normalize_path(path)
  if not path or path == "" then return end
  for existing in pairs(recent_project_times) do
    if existing ~= path and common.path_equals(existing, path) then
      recent_project_times[existing] = nil
    end
  end
  recent_project_times[path] = when or os.time()
  save_recent_project_times()
end

local function ensure_recent_project_times()
  local changed = false
  local now = os.time()
  for _, path in ipairs(get_recent_projects()) do
    if not recent_project_times[path] then
      recent_project_times[path] = now
      changed = true
    end
  end
  if changed then save_recent_project_times() end
end

local function wrap_project_openers()
  if core.__fuzzy_searcher_original_open_project_in_same_window then
    core.open_project_in_same_window = core.__fuzzy_searcher_original_open_project_in_same_window
  end
  if core.__fuzzy_searcher_original_open_project_in_new_window then
    core.open_project_in_new_window = core.__fuzzy_searcher_original_open_project_in_new_window
  end

  core.__fuzzy_searcher_original_open_project_in_same_window = core.open_project_in_same_window
  core.open_project_in_same_window = function(project, ...)
    remember_project_open(project)
    return core.__fuzzy_searcher_original_open_project_in_same_window(project, ...)
  end

  core.__fuzzy_searcher_original_open_project_in_new_window = core.open_project_in_new_window
  core.open_project_in_new_window = function(project, ...)
    remember_project_open(project)
    return core.__fuzzy_searcher_original_open_project_in_new_window(project, ...)
  end
end

load_recent_project_times()
ensure_recent_project_times()
wrap_project_openers()

local function kill_grep()
  if grep_stream then grep_stream:cancel() end
  grep_stream = nil
end

local function kill_file_search()
  file_search_generation = file_search_generation + 1
end

local function clear_native_file_index()
  if fuzzy_searcher.files_fuzzy_index and fuzzy_searcher.files_fuzzy_index.free then
    pcall(function() fuzzy_searcher.files_fuzzy_index:free() end)
  end
  fuzzy_searcher.files_fuzzy_index = nil
  fuzzy_searcher.files_fuzzy_index_generation = -1
  fuzzy_searcher.files_fuzzy_index_kind = nil
  fuzzy_searcher.files_materialized_cache = nil
  fuzzy_searcher.files_materialized_generation = -1
  fuzzy_searcher.folders_cache = {}
  if fuzzy_searcher.folders_fuzzy_index and fuzzy_searcher.folders_fuzzy_index.free then
    pcall(function() fuzzy_searcher.folders_fuzzy_index:free() end)
  end
  fuzzy_searcher.folders_fuzzy_index = nil
end

local function native_file_index_ready()
  return fuzzy_searcher.files_fuzzy_index and fuzzy_searcher.files_fuzzy_index_generation == fuzzy_searcher.files_generation
end

function fuzzy_searcher.file_roots_signature(roots, include_ignored)
  local parts = { tostring(project_paths.generation()) }
  for _, root in ipairs(roots or {}) do
    parts[#parts + 1] = root.id or root.path
    parts[#parts + 1] = root.path
  end
  parts[#parts + 1] = include_ignored and "ignored" or "default"
  return table.concat(parts, "\0")
end

-- Remove subscriptions left by an older plugin load.
core.__fuzzy_file_watch_service_token = (core.__fuzzy_file_watch_service_token or 0) + 1
if core.__fuzzy_project_file_watch then
  for path, id in pairs(core.__fuzzy_project_file_watch) do
    project_files.unsubscribe(path, id)
  end
end
local fuzzy_file_watch_id = {}
local fuzzy_file_watch_roots = {}
core.__fuzzy_project_file_watch = fuzzy_file_watch_roots
if core.__fuzzy_file_scan_proc then
  pcall(function()
    if core.__fuzzy_file_scan_proc:running() then core.__fuzzy_file_scan_proc:kill() end
  end)
  core.__fuzzy_file_scan_proc = nil
end

local function cancel_file_index_scan()
  fuzzy_searcher.files_scan_generation = fuzzy_searcher.files_scan_generation + 1
  local proc = fuzzy_searcher.files_scan_proc
  if proc then
    pcall(function() if proc:running() then proc:kill() end end)
    if core.__fuzzy_file_scan_proc == proc then core.__fuzzy_file_scan_proc = nil end
    fuzzy_searcher.files_scan_proc = nil
  end
  fuzzy_searcher.files_indexing = false
  fuzzy_searcher.files_refresh_requested = false
  fuzzy_searcher.files_scan_reason = nil
end

local function native_file_index_root_specs(roots)
  local entries = project_paths.entries()
  local specs = {}
  for _, root in ipairs(roots or {}) do
    local spec = {
      path = root.path,
      label = root.label or common.basename(root.path),
      role = root.role or "root",
      id = tostring(root.id or root.path),
      rank_penalty = math.floor(tonumber(root.rank_penalty) or 0),
      mappings = {},
    }
    for _, entry in ipairs(entries) do
      if not common.path_equals(entry.path, root.path)
        and common.path_belongs_to(entry.path, root.path)
      then
        spec.mappings[#spec.mappings + 1] = {
          relative_prefix = common.relative_path(root.path, entry.path),
          label = entry.label or common.basename(entry.path),
          role = entry.role or "external",
          id = tostring(entry.id or entry.path),
          rank_penalty = math.floor(tonumber(entry.rank_penalty) or 0),
        }
      end
    end
    specs[#specs + 1] = spec
  end
  return specs
end

local function native_project_file_index_ready()
  return native_file_index_ready() and fuzzy_searcher.files_fuzzy_index_kind == "project"
end

local function file_index_count()
  if native_file_index_ready() then return #fuzzy_searcher.files_fuzzy_index end
  return #(fuzzy_searcher.files_cache or {})
end

local function file_scan_command(_, include_ignored)
  return project_files.scan_command(include_ignored)
end

local function folder_index_count()
  return #(fuzzy_searcher.folders_cache or {})
end

local function sync_project_file_subscriptions(roots)
  local wanted = {}
  for _, root in ipairs(roots or {}) do
    local path = common.normalize_path(root.path)
    wanted[path] = true
    if not fuzzy_file_watch_roots[path] then
      fuzzy_file_watch_roots[path] = fuzzy_file_watch_id
      project_files.subscribe(path, fuzzy_file_watch_id, function(_, event)
        if active_view and active_view.query_modifiers and active_view.query_modifiers.active
            and not active_view.query_modifiers.commit then
          active_view.modifier_metadata = nil
          active_view.force_refresh = true
          active_view.dirty = true
          active_view:schedule_update(true)
        end
        if not (event and event.refreshed) then return end
        fuzzy_searcher.files_skip_next_picker_refresh = false
        fuzzy_searcher.files_materialized_cache = nil
        fuzzy_searcher.files_materialized_generation = -1
        fuzzy_searcher.files_generation = fuzzy_searcher.files_generation + 1
        fuzzy_searcher.files_cache = nil
        clear_native_file_index()
        if fuzzy_searcher.files_indexing then
          fuzzy_searcher.files_refresh_requested = true
        elseif active_view and fuzzy_searcher.refresh_file_index_for_picker_open then
          fuzzy_searcher.refresh_file_index_for_picker_open()
        end
      end)
    end
  end
  for path, id in pairs(fuzzy_file_watch_roots) do
    if not wanted[path] then
      project_files.unsubscribe(path, id)
      fuzzy_file_watch_roots[path] = nil
    end
  end
end

local prewarm_file_index

local function start_file_index(roots, signature, reason, include_ignored)
  if fuzzy_searcher.files_indexing then return false end

  local builder_ok, native_builder = pcall(
    fuzzy_native.file_index_builder,
    native_file_index_root_specs(roots)
  )
  if not builder_ok or not native_builder then
    core.log_quiet("Fuzzy native file index builder could not start: %s", tostring(native_builder))
    return false
  end

  fuzzy_searcher.files_indexing = true
  fuzzy_searcher.files_scan_reason = reason or "picker-open"
  if reason ~= "project-prewarm" then fuzzy_searcher.files_skip_next_picker_refresh = false end
  fuzzy_searcher.files_refresh_requested = false
  fuzzy_searcher.files_scan_generation = fuzzy_searcher.files_scan_generation + 1
  local scan_generation = fuzzy_searcher.files_scan_generation
  local paths_generation = project_paths.generation()
  local function cancel_if_obsolete()
    if scan_generation ~= fuzzy_searcher.files_scan_generation
      or fuzzy_searcher.files_cache_root ~= signature then return true end
    if paths_generation ~= project_paths.generation() then
      core.log_quiet("Fuzzy file index: restarting after Project Paths changed")
      cancel_file_index_scan()
      if active_view then
        fuzzy_searcher.refresh_file_index_for_picker_open()
      else
        prewarm_file_index()
      end
      return true
    end
    return false
  end
  core.log_quiet("Fuzzy file index scan started (%s)", tostring(reason or "picker-open"))
  core.add_background_thread(function()
    coroutine.yield(0.05)
    local scan_failed = false
    local scan_started = system.get_time()
    local native_feed_seconds = 0
    local scanned_directories = {}
    local scanned_directory_keys = {}
    local slice_deadline = system.get_time() + 0.002
    local function yield_slice(i)
      if i % 64 == 0 and system.get_time() >= slice_deadline then
        coroutine.yield(0)
        slice_deadline = system.get_time() + 0.002
      end
    end

    for root_index, root in ipairs(roots) do
      if cancel_if_obsolete() then
        pcall(native_builder.free, native_builder)
        return
      end

      local files, scan_error, directories = project_files.list(root.path, {
        refresh = include_ignored or reason == "picker-open" or project_files.cached(root.path, {
          include_ignored = include_ignored,
        }) == nil,
        include_ignored = include_ignored,
      })
      if not files then
        scan_failed = true
        core.log_quiet(
          "Fuzzy file index could not start scanner for %s: %s",
          tostring(root.path), tostring(scan_error or "unknown error")
        )
        break
      end
      for i, directory in ipairs(directories or project_files.directories(root.path, {
        include_ignored = include_ignored,
      }) or {}) do
        local key = common.path_compare_key(directory)
        if key and not scanned_directory_keys[key] then
          scanned_directory_keys[key] = true
          scanned_directories[#scanned_directories + 1] = directory
        end
        yield_slice(i)
        if cancel_if_obsolete() then
          pcall(native_builder.free, native_builder)
          return
        end
      end
      local chunk, chunk_bytes = {}, 0
      for _, file in ipairs(files) do
        local value = file.relative .. "\0"
        chunk[#chunk + 1] = value
        chunk_bytes = chunk_bytes + #value
        if chunk_bytes >= 256 * 1024 then
          if cancel_if_obsolete() then
            pcall(native_builder.free, native_builder)
            return
          end
          local feed_started = system.get_time()
          native_builder:feed(root_index, table.concat(chunk))
          native_feed_seconds = native_feed_seconds + (system.get_time() - feed_started)
          chunk, chunk_bytes = {}, 0
          coroutine.yield(0)
        end
      end
      if #chunk > 0 then
        local feed_started = system.get_time()
        native_builder:feed(root_index, table.concat(chunk))
        native_feed_seconds = native_feed_seconds + (system.get_time() - feed_started)
      end
    end

    if cancel_if_obsolete() then
      pcall(native_builder.free, native_builder)
      return
    end

    local completed_reason = fuzzy_searcher.files_scan_reason
    if scan_failed then
      pcall(native_builder.free, native_builder)
      core.log_quiet("Fuzzy file index retained its previous snapshot after scanning failed")
    else
      local finish_started = system.get_time()
      local task_started, finish_task = pcall(native_builder.finish_async, native_builder)
      local finished, native_index, native_stats = task_started, nil, nil
      if task_started then
        repeat
          finished, native_index, native_stats = pcall(finish_task.poll, finish_task)
          if finished and not native_index then coroutine.yield(0.005) end
        until not finished or native_index
      end
      local finish_seconds = system.get_time() - finish_started
      if not finished or not native_index then
        scan_failed = true
        core.log_quiet("Fuzzy native file index finalization failed: %s",
          tostring(task_started and native_index or finish_task))
      else
        if cancel_if_obsolete() then
          pcall(native_index.free, native_index)
          return
        end
        local metadata, folders = {}, {}
        local folder_texts = {}
        local folders_started = system.get_time()
        local folder_work_seconds = 0
        local folder_slice_started = folders_started
        for i, directory in ipairs(scanned_directories) do
          local meta = project_paths.display_path(directory, { kind = "files" })
          if meta then
            if meta.relpath == "" then
              meta.text = meta.root_label or common.basename(directory)
            end
            meta.is_folder = true
            local text = fuzzy_searcher.remember_file_metadata(meta, metadata)
            if text then
              meta.text = text
              folders[#folders + 1] = meta
              folder_texts[#folder_texts + 1] = text
            end
          end
          if i % 64 == 0 then
            folder_work_seconds = folder_work_seconds + system.get_time() - folder_slice_started
            yield_slice(i)
            folder_slice_started = system.get_time()
            if cancel_if_obsolete() then
              pcall(native_index.free, native_index)
              return
            end
          end
        end
        folder_work_seconds = folder_work_seconds + system.get_time() - folder_slice_started
        local folder_index_ok, folder_index = pcall(
          fuzzy_native.index, folder_texts, { mode = "path" }
        )
        local previous_index = fuzzy_searcher.files_fuzzy_index
        local previous_folders = fuzzy_searcher.folders_fuzzy_index
        fuzzy_searcher.files_generation = fuzzy_searcher.files_generation + 1
        fuzzy_searcher.files_cache = nil
        fuzzy_searcher.files_metadata = metadata
        fuzzy_searcher.folders_cache = folders
        fuzzy_searcher.folders_fuzzy_index = folder_index_ok and folder_index or nil
        if previous_folders and previous_folders.free then
          pcall(previous_folders.free, previous_folders)
        end
        fuzzy_searcher.files_materialized_cache = nil
        fuzzy_searcher.files_materialized_generation = -1
        fuzzy_searcher.files_fuzzy_index = native_index
        fuzzy_searcher.files_fuzzy_index_generation = fuzzy_searcher.files_generation
        fuzzy_searcher.files_fuzzy_index_kind = "project"
        fuzzy_searcher.files_scope_generation = fuzzy_searcher.files_scope_generation + 1
        fuzzy_searcher.files_last_scan_diagnostics = {
          files = #native_index,
          folders = folder_index_count(),
          candidates = tonumber(native_stats and native_stats.candidates) or #native_index,
          duplicates = tonumber(native_stats and native_stats.duplicates) or 0,
          input_bytes = tonumber(native_stats and native_stats.input_bytes) or 0,
          total_ms = (system.get_time() - scan_started) * 1000,
          native_feed_ms = native_feed_seconds * 1000,
          native_finish_ms = finish_seconds * 1000,
          folder_work_ms = folder_work_seconds * 1000,
          folder_elapsed_ms = (system.get_time() - folders_started) * 1000,
        }
        fuzzy_searcher.files_skip_next_picker_refresh = completed_reason == "project-prewarm"
          and active_view == nil
        if previous_index and previous_index ~= native_index and previous_index.free then
          pcall(previous_index.free, previous_index)
        end
        core.log_quiet(
          "Fuzzy native file index scan finished files=%d folders=%d candidates=%d duplicates=%d bytes=%d scan_ms=%.3f feed_ms=%.3f finish_ms=%.3f",
          #native_index,
          folder_index_count(),
          tonumber(native_stats and native_stats.candidates) or #native_index,
          tonumber(native_stats and native_stats.duplicates) or 0,
          tonumber(native_stats and native_stats.input_bytes) or 0,
          (system.get_time() - scan_started) * 1000,
          native_feed_seconds * 1000,
          finish_seconds * 1000
        )
        core.log_quiet("Fuzzy folder paths: folders=%d work_ms=%.3f elapsed_ms=%.3f",
          #folders, folder_work_seconds * 1000, (system.get_time() - folders_started) * 1000)
      end
    end
    local refresh_requested = fuzzy_searcher.files_refresh_requested
    fuzzy_searcher.files_indexing = false
    fuzzy_searcher.files_refresh_requested = false
    fuzzy_searcher.files_scan_reason = nil
    if active_view then active_view.dirty = true; active_view:schedule_update(true) end
    if refresh_requested then fuzzy_searcher.refresh_file_index_for_picker_open() end
  end)
  return true
end

local function prepare_file_index_roots(roots, signature)
  sync_project_file_subscriptions(roots)
  if fuzzy_searcher.files_cache_root == signature then return end
  cancel_file_index_scan()
  fuzzy_searcher.files_cache_test_override = false
  fuzzy_searcher.files_cache_root = signature
  fuzzy_searcher.files_cache = nil
  fuzzy_searcher.files_metadata = {}
  fuzzy_searcher.files_generation = fuzzy_searcher.files_generation + 1
  clear_native_file_index()
  fuzzy_searcher.files_skip_next_picker_refresh = false
end

local function ensure_file_index()
  local roots = project_paths.search_roots("files")
  local include_ignored = active_view and active_view.include_ignored == true
  local signature = fuzzy_searcher.file_roots_signature(roots, include_ignored)
  if fuzzy_searcher.files_cache_test_override and fuzzy_searcher.files_cache_root == signature then return end
  prepare_file_index_roots(roots, signature)
  if native_file_index_ready() or fuzzy_searcher.files_cache or fuzzy_searcher.files_indexing then return end
  start_file_index(roots, signature, "initial-picker-open", include_ignored)
end

prewarm_file_index = function()
  local roots = project_paths.search_roots("files")
  if #roots == 0 then return false end
  local signature = fuzzy_searcher.file_roots_signature(roots, false)
  prepare_file_index_roots(roots, signature)
  if native_file_index_ready() or fuzzy_searcher.files_cache or fuzzy_searcher.files_indexing then return false end
  return start_file_index(roots, signature, "project-prewarm", false)
end

function fuzzy_searcher.refresh_file_index_for_picker_open()
  local roots = project_paths.search_roots("files")
  local include_ignored = active_view and active_view.include_ignored == true
  local signature = fuzzy_searcher.file_roots_signature(roots, include_ignored)
  if fuzzy_searcher.files_cache_test_override and fuzzy_searcher.files_cache_root == signature then return end
  prepare_file_index_roots(roots, signature)
  if fuzzy_searcher.files_skip_next_picker_refresh and native_file_index_ready() then
    fuzzy_searcher.files_skip_next_picker_refresh = false
    core.log_quiet("Fuzzy native file index: first picker open is using the prewarmed snapshot")
    return false
  end
  if fuzzy_searcher.files_indexing then
    if fuzzy_searcher.files_scan_reason ~= "project-prewarm" then
      fuzzy_searcher.files_refresh_requested = true
    else
      core.log_quiet("Fuzzy native file index: picker joined the in-progress Project prewarm")
    end
    return
  end
  start_file_index(roots, signature, "picker-open", include_ignored)
end

local function get_files()
  ensure_file_index()
  if native_project_file_index_ready() then
    if fuzzy_searcher.files_materialized_generation ~= fuzzy_searcher.files_generation then
      local files = {}
      for i = 1, #fuzzy_searcher.files_fuzzy_index do
        local item = fuzzy_searcher.files_fuzzy_index:entry(i)
        if item then
          item.abs_path = common.normalize_path(item.root_path .. PATHSEP .. item.relative_path)
          files[#files + 1] = fuzzy_searcher.remember_file_metadata(item) or item.text
        end
      end
      fuzzy_searcher.files_materialized_cache = files
      fuzzy_searcher.files_materialized_generation = fuzzy_searcher.files_generation
      core.log_quiet("Fuzzy native file index materialized %d Lua paths for fallback processing", #files)
    end
    return fuzzy_searcher.files_materialized_cache or {}
  end
  return fuzzy_searcher.files_cache or {}
end

local function adopt_native_file_match(item)
  if type(item) ~= "table" or not item.text then return item end
  if not item.root_path or not item.relative_path then return item.text end
  item.abs_path = item.abs_path
    or common.normalize_path(item.root_path .. PATHSEP .. item.relative_path)
  return fuzzy_searcher.remember_file_metadata(item) or item.text
end

function fuzzy_searcher.get_recent_file_entries()
  local out, seen = {}, {}

  local recent_files = core.visited_files or {}
  for _, recent in ipairs(recent_files) do
    local abs = core.recent_file_path and core.recent_file_path(recent) or recent
    abs = tostring(abs or "")
    if abs ~= "" then
      abs = common.normalize_path(abs)
      if abs and not common.is_absolute_path(abs) then
        abs = system.absolute_path(abs)
        abs = abs and common.normalize_path(abs)
      end
      local key = abs and common.path_compare_key(abs)
      if key and not seen[key] then
        local info = project_files.info(abs)
        local include_ignored = active_view and active_view.include_ignored == true
        local included = true
        if not include_ignored then
          for _, root in ipairs(project_paths.search_roots("files")) do
            if common.path_equals(abs, root.path) or common.path_belongs_to(abs, root.path) then
              local listed = project_files.contains(root.path, abs, "file")
              if listed ~= nil then included = listed end
              break
            end
          end
        end
        if info and info.type == "file" and included then
          seen[key] = true
          out[#out+1] = {
            text = fuzzy_searcher.file_display_item(abs) or abs,
            abs_path = abs,
            last_viewed = type(recent) == "table" and recent.last_viewed or nil,
            last_edited = type(recent) == "table" and recent.last_edited or tonumber(info.modified),
          }
        end
      end
    end
  end

  return out
end

local function get_commands(picker)
  return picker and picker.palette_commands or {}
end

local function save_recent_commands()
  common.mkdirp(USER_PLUGIN_DIR)
  local fp = io.open(RECENT_COMMANDS_FILE, "wb")
  if not fp then return end
  for _, name in ipairs(recent_commands) do
    fp:write(name, "\n")
  end
  fp:close()
end

local function load_recent_commands()
  local fp = io.open(RECENT_COMMANDS_FILE, "rb")
  if not fp then return end
  for line in fp:lines() do
    local name = tostring(line or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name ~= "" and not recent_command_set[name] then
      recent_commands[#recent_commands+1] = name
      recent_command_set[name] = true
      if #recent_commands >= 10 then break end
    end
  end
  fp:close()
end

local function remember_command(name)
  name = tostring(name or "")
  if name == "" then return end

  if recent_command_set[name] then
    for i, v in ipairs(recent_commands) do
      if v == name then
        table.remove(recent_commands, i)
        break
      end
    end
  end

  table.insert(recent_commands, 1, name)
  recent_command_set[name] = true

  while #recent_commands > 10 do
    local removed = table.remove(recent_commands)
    if removed then recent_command_set[removed] = nil end
  end

  save_recent_commands()
end

function fuzzy_searcher.command_use_count(name)
  local count = fuzzy_searcher.command_usage[name]
  return type(count) == "number" and count >= 0 and count or 0
end

function fuzzy_searcher.record_command_use(name)
  fuzzy_searcher.command_usage[name] = fuzzy_searcher.command_use_count(name) + 1
  storage.save("fuzzy_searcher", "command_usage", fuzzy_searcher.command_usage)
  core.log_quiet("Command Palette: used %s %d times", name, fuzzy_searcher.command_usage[name])
end

function fuzzy_searcher.command_use_bonus(name)
  -- Small early gains, with a cap so a poor text match cannot win by habit alone.
  return math.min(600, math.floor(math.log(fuzzy_searcher.command_use_count(name) + 1) / math.log(2) * 80))
end

load_recent_commands()

local function parse_query(s)
  local modifiers = fuzzy_searcher.modifiers.parse(s)
  s = modifiers.text
  if modifiers.mode == ">" or modifiers.mode == "^" or modifiers.mode == "º" then return s end
  local before, grep, symbol = s, nil, nil
  local marker = fuzzy_searcher.modifiers.parse(s)
  local grep_pos = marker.mode == "#" and marker.marker_first
  local symbol_pos = marker.mode == "$" and marker.marker_first

  if grep_pos and (not symbol_pos or grep_pos < symbol_pos) then
    before = s:sub(1, grep_pos - 1)
    grep = s:sub(grep_pos + 1):gsub("^%s+", "")
  elseif symbol_pos then
    before = s:sub(1, symbol_pos - 1)
    symbol = s:sub(symbol_pos + 1):gsub("^%s+", "")
  end

  local base, line, col = before, nil, nil
  local b, n, c = before:match("^(.-)%s*:%s*(%d+)%s*[:,]%s*(%d+)%s*$")
  if not n then b, n = before:match("^(.-)%s*:%s*(%d+)%s*$") end
  if n then
    base = b:gsub("%s+$", "")
    line = tonumber(n)
    col = tonumber(c)
  end
  return base:gsub("^%s+", ""):gsub("%s+$", ""), line, col, grep, symbol
end

local function trim_query(q)
  return tostring(q or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

function fuzzy_searcher.path_match_query(query)
  query = trim_query(query)
  local without_trailing_separator = query:gsub("[/\\]+$", "")
  return without_trailing_separator ~= "" and without_trailing_separator or query
end

fuzzy_searcher.mode_prefixes = {
  ["#"] = true, ["@"] = true, [">"] = true,
  ["$"] = true, ["$$"] = true,
  ["^"] = true,
  ["º"] = true,
}
fuzzy_searcher.prompt_history_loaded = false
fuzzy_searcher.prompt_history = {}

local function split_mode_prefix(text)
  text = tostring(text or "")
  local two = text:sub(1, 2)
  if two == "$$" then return two, text:sub(3) end
  if two == "º" then return two, text:sub(3) end
  local prefix = text:sub(1, 1)
  if fuzzy_searcher.mode_prefixes[prefix] then return prefix, text:sub(2) end
  return "", text
end

function fuzzy_searcher.split_prompt_mode_marker(text)
  text = tostring(text or "")
  local parsed = fuzzy_searcher.modifiers.parse(text)
  if parsed.marker_first then
    return text:sub(1, parsed.marker_first - 1), parsed.mode, text:sub(parsed.marker_last + 1)
  end
  return text, "", ""
end

function fuzzy_searcher.prompt_mode(text)
  local _, marker = fuzzy_searcher.split_prompt_mode_marker(text)
  return marker
end

local function prompt_uses_file_index(text)
  return not fuzzy_searcher.modifiers.parse(text).commit and fuzzy_searcher.prompt_mode(text) == ""
end

function fuzzy_searcher.prompt_query_start(text)
  local before, marker = fuzzy_searcher.split_prompt_mode_marker(text)
  return marker ~= "" and (#before + #marker + 1) or 1
end

function fuzzy_searcher.normalize_prompt_history(data)
  local normalized, seen = {}, {}
  if type(data) ~= "table" then return normalized, false end
  local version2 = data.version == 2 and type(data.modes) == "table"
  local modes = version2 and data.modes or data
  local changed = not version2

  for stored_mode, entries in pairs(modes) do
    stored_mode = tostring(stored_mode or "")
    if type(entries) == "table" then
      for _, entry in ipairs(entries) do
        if type(entry) == "string" then
          local text = version2 and entry or (stored_mode .. entry)
          local mode = fuzzy_searcher.prompt_mode(text)
          seen[mode] = seen[mode] or {}
          normalized[mode] = normalized[mode] or {}
          if not seen[mode][text] and #normalized[mode] < 50 then
            normalized[mode][#normalized[mode] + 1] = text
            seen[mode][text] = true
          end
        end
      end
    end
  end
  return normalized, changed
end

function fuzzy_searcher.load_prompt_history()
  if fuzzy_searcher.prompt_history_loaded then return end
  local stored = storage.load("fuzzy_searcher", "prompt_history")
  local history, migrated = fuzzy_searcher.normalize_prompt_history(stored)
  fuzzy_searcher.prompt_history = history
  fuzzy_searcher.prompt_history_loaded = true
  if migrated and type(stored) == "table" then
    core.log_quiet("Fuzzy Searcher: normalized prompt history")
    storage.save("fuzzy_searcher", "prompt_history", { version = 2, modes = history })
  end
end

function fuzzy_searcher.save_prompt_history()
  fuzzy_searcher.load_prompt_history()
  storage.save("fuzzy_searcher", "prompt_history", {
    version = 2,
    modes = fuzzy_searcher.prompt_history,
  })
end

function fuzzy_searcher.prompt_history_for_mode(mode)
  fuzzy_searcher.load_prompt_history()
  mode = tostring(mode or "")
  fuzzy_searcher.prompt_history[mode] = fuzzy_searcher.prompt_history[mode] or {}
  return fuzzy_searcher.prompt_history[mode]
end

function fuzzy_searcher.record_prompt_history_text(text)
  text = tostring(text or "")

  local mode = fuzzy_searcher.prompt_mode(text)
  local history = fuzzy_searcher.prompt_history_for_mode(mode)
  for i = #history, 1, -1 do
    if history[i] == text then table.remove(history, i) end
  end
  table.insert(history, 1, text)
  while #history > 50 do table.remove(history) end
  fuzzy_searcher.save_prompt_history()
end

function fuzzy_searcher.restored_prompt_text(text)
  local leading_mode, query = split_mode_prefix(text)
  if query ~= "" then return text, false end
  local mode = leading_mode ~= "" and leading_mode or fuzzy_searcher.prompt_mode(text)
  if mode == "" then return "", false end
  if mode == "@" then return "@", false end
  if mode == "^" then return "^", false end
  if mode == "º" then return "º", false end
  local latest = fuzzy_searcher.prompt_history_for_mode(mode)[1]
  if latest ~= nil then return latest, true end
  return text, false
end

local function fuzzy_match(query, text, case_sensitive)
  query = trim_query(query)
  text = tostring(text or "")
  if query == "" then return 0, {}, nil, nil end
  local match = fuzzy_native.match(text, query, { mode = "generic", spans = true, case_sensitive = case_sensitive })
  if not match then return nil end
  return match.score, match.spans or {}, match.selection_span, match.match_start,
    match.boundary_score or 0
end

local function fuzzy_match_file_fast(query, text, case_sensitive)
  query = trim_query(query)
  text = tostring(text or "")
  if query == "" then return 0, {} end
  local match = fuzzy_native.match(text, query, { mode = "path", spans = true, case_sensitive = case_sensitive })
  if not match then return nil end
  return match.score, match.spans or {}
end

local line_exists

local function collect_recent_file_matches(query, line, case_sensitive)
  local matches, skip_keys = {}, {}
  local empty_query = trim_query(query) == ""

  for _, recent in ipairs(fuzzy_searcher.get_recent_file_entries()) do
    local item = recent.text
    local key = file_result_key(item)
    if key then skip_keys[key] = true end
    local score, spans = 0, {}
    if not empty_query then
      score, spans = fuzzy_match_file_fast(query, item, case_sensitive)
    end
    if score and line_exists(item, line) then
      matches[#matches+1] = {
        item = item, text = item, score = score, spans = spans or {},
        last_viewed = recent.last_viewed,
        last_edited = recent.last_edited,
      }
    end
  end

  return matches, skip_keys
end

function fuzzy_searcher.file_match_row(match, query, line, recent)
  local item = match.item
  local file = type(item) == "table" and (item.text or item.file or item.path) or item
  local meta = fuzzy_searcher.files_metadata[file] or (type(item) == "table" and item) or {}
  if meta.is_folder then
    return {
      kind = "folder", label = file, path = meta.abs_path, abs_path = meta.abs_path,
      is_folder = true,
      root_label = meta.root_label,
      root_role = meta.root_role,
      root_id = meta.root_id,
      prefix_span = meta.prefix_span,
      rank_penalty = meta.rank_penalty,
      query = query,
      match_spans = match.spans or {},
    }
  end
  return {
    kind = "file", label = file, file = file,
    abs_path = meta.abs_path,
    root_label = meta.root_label,
    root_role = meta.root_role,
    root_id = meta.root_id,
    prefix_span = meta.prefix_span,
    rank_penalty = meta.rank_penalty,
    line = line or 1, col = 1, query = query,
    match_spans = match.spans or {}, recent = recent or nil,
    last_viewed = match.last_viewed,
    last_edited = match.last_edited,
  }
end

-- Matching recent files first, then the other matches.
local function build_sectioned_file_results(recent_matches, general_matches, limit, query, line)
  local out = {}
  limit = math.max(0, limit or 0)
  for _, match in ipairs(recent_matches or {}) do
    if #out >= limit then break end
    out[#out+1] = fuzzy_searcher.file_match_row(match, query, line, true)
  end
  for _, match in ipairs(general_matches or {}) do
    if #out >= limit then break end
    out[#out+1] = fuzzy_searcher.file_match_row(match, query, line, false)
  end
  return out, #out < #(recent_matches or {}) + #(general_matches or {})
end

function fuzzy_searcher.file_rank_penalty(item)
  if type(item) == "table" and item.rank_penalty ~= nil then
    return tonumber(item.rank_penalty) or 0
  end
  local text = type(item) == "table" and item.text or item
  local meta = text and fuzzy_searcher.files_metadata[text]
  return tonumber(meta and meta.rank_penalty) or 0
end

function fuzzy_searcher.adjusted_file_score(score, item)
  return (tonumber(score) or 0) - fuzzy_searcher.file_rank_penalty(item)
end

local function fuzzy_result_better(a, b)
  if a.score == b.score then return tostring(a.text) < tostring(b.text) end
  return a.score > b.score
end

local function fuzzy_insert_top(scored, candidate, limit)
  if limit <= 0 then return end
  local n = #scored
  if n >= limit and not fuzzy_result_better(candidate, scored[n]) then return end

  local insert_at = n + 1
  while insert_at > 1 and fuzzy_result_better(candidate, scored[insert_at - 1]) do
    insert_at = insert_at - 1
  end
  table.insert(scored, insert_at, candidate)
  if #scored > limit then table.remove(scored) end
end

local function fuzzy_filter(items, query, limit, make_text, case_sensitive)
  query = trim_query(query)
  limit = math.max(0, limit or #items)
  if query == "" then
    local out = {}
    for i = 1, math.min(limit, #items) do
      local text = make_text and make_text(items[i]) or items[i]
      out[#out+1] = { item = items[i], text = text, score = 0, spans = {} }
    end
    return out
  end

  if not make_text then
    local native_results = fuzzy_native.filter(items, query, {
      mode = "generic", limit = limit, spans = true, case_sensitive = case_sensitive,
    })
    local out = {}
    for _, match in ipairs(native_results) do
      out[#out+1] = {
        item = items[match.index],
        text = match.text,
        score = match.score or 0,
        spans = match.spans or {}
      }
    end
    return out
  end

  -- Keep only the best requested results instead of collecting and sorting every
  -- match. This fallback is only used for lists whose display text is produced
  -- by a Lua callback, which v1 of the native engine intentionally avoids in the
  -- hot loop.
  local scored = {}
  for _, item in ipairs(items) do
    local text = make_text and make_text(item) or item
    local score, spans = fuzzy_match(query, text, case_sensitive)
    if score then
      fuzzy_insert_top(scored, { item = item, text = text, score = score, spans = spans or {} }, limit)
    end
  end
  return scored
end

local function line_count(path)
  local cached = line_count_cache[path]
  if cached then return cached end
  local fp = io.open(path, "rb")
  if not fp then line_count_cache[path] = 0; return 0 end
  local n = 0
  for _ in fp:lines() do n = n + 1 end
  fp:close()
  line_count_cache[path] = n
  return n
end

-- This process cannot count the lines of a Machine's file, so a line number does not filter it.
line_exists = function(relpath, nr)
  if not nr then return true end
  local path = fullpath(relpath)
  if require("core.fs").on_machine(path) then return true end
  return line_count(path) >= nr
end

local binary_preview_extensions = {
  pdf=true,
  buffer=true, docx=true, xls=true, xlsx=true, ppt=true, pptx=true,
  odt=true, ods=true, odp=true,
  zip=true, rar=true, ["7z"]=true, tar=true, gz=true, bz2=true, xz=true,
  exe=true, dll=true, pdb=true, lib=true, obj=true, so=true, dylib=true,
  class=true, jar=true, pyc=true,
  mp3=true, wav=true, flac=true, ogg=true, m4a=true,
  mp4=true, mov=true, avi=true, mkv=true, webm=true,
  ttf=true, otf=true, woff=true, woff2=true,
  sqlite=true, db=true,
}

local function file_extension(path)
  local ext = tostring(path or ""):match("%.([^%.%/%\\]+)$")
  return ext and ext:lower() or ""
end

local function tokenize_code_query(q, case_sensitive)
  local t = {}
  for w in (case_sensitive and tostring(q or "") or tostring(q or ""):lower()):gmatch("%S+") do
    if #w > 1 then t[#t+1] = w end
  end
  return t
end

local function parse_code_search_terms(q, case_sensitive)
  local terms = {}
  local i, n = 1, #q

  local function add_fuzzy_chunk(chunk)
    for _, tok in ipairs(tokenize_code_query(chunk or "", case_sensitive)) do
      terms[#terms+1] = { text = tok, exact = false }
    end
  end

  local function add_exact_phrase(phrase)
    phrase = tostring(phrase or "")
    if phrase ~= "" then terms[#terms+1] = {
      text = case_sensitive and phrase or phrase:lower(), exact = true, phrase = phrase,
    } end
  end

  while i <= n do
    while i <= n and q:sub(i, i):match("%s") do i = i + 1 end
    if i > n then break end

    if q:sub(i, i) == '"' then
      local j = i + 1
      while j <= n do
        if q:sub(j, j) == '"' then
          local k = j
          while k + 1 <= n and q:sub(k + 1, k + 1) == '"' do k = k + 1 end
          if k == n or q:sub(k + 1, k + 1):match("%s") then
            break
          end
          j = k + 1
        else
          j = j + 1
        end
      end
      if j <= n then
        add_exact_phrase(q:sub(i + 1, j - 1))
        i = j + 1
      else
        -- While the closing quote has not been typed yet, still treat the
        -- remainder as one literal phrase instead of splitting on spaces.
        add_exact_phrase(q:sub(i + 1))
        break
      end
    else
      local j = i
      while j <= n and (not q:sub(j, j):match("%s")) and q:sub(j, j) ~= '"' do j = j + 1 end
      add_fuzzy_chunk(q:sub(i, j - 1))
      i = j
    end
  end

  return terms
end

local function quoted_exact_query(q)
  local s = trim_query(q)
  if s:sub(1, 1) ~= '"' then return nil end
  if #s > 1 and s:sub(-1) == '"' then return s:sub(2, -2) end
  return s:sub(2)
end

local function terms_to_legacy_tokens(terms)
  local tokens = {}
  for _, term in ipairs(terms or {}) do tokens[#tokens+1] = term.text end
  return tokens
end

local function terms_fuzzy_query(terms)
  local tokens = {}
  for _, term in ipairs(terms or {}) do
    if not term.exact then tokens[#tokens+1] = term.text end
  end
  return table.concat(tokens, " ")
end

local function exact_term_spans(text, terms)
  local spans = {}
  for _, term in ipairs(terms or {}) do
    if term.exact then
      local matches = term.literal:spans(text)
      if #matches == 0 then return nil end
      for _, span in ipairs(matches) do spans[#spans+1] = span end
    end
  end
  return spans
end

local function yield_if_over_budget(start_time)
  local budget = fuzzy_searcher.fuzzy_time_slice or 0.006
  if system.get_time() - start_time >= budget then
    coroutine.yield(1 / config.fps)
    return system.get_time()
  end
  return start_time
end

local function parse_vimgrep(line)
  local f, l, c, txt = line:match("^(.-):(%d+):(%d+):(.*)$")
  if not f then return nil end
  return {
    kind = "grep",
    file = f:gsub("\\", "/"),
    line = tonumber(l),
    col = tonumber(c),
    text = txt,
    exact = true,
  }
end

local function decorate_grep_result(result, root)
  if not result then return nil end
  local filename = common.normalize_path(result.file)
  local abs = filename and common.is_absolute_path(filename)
    and filename
    or common.normalize_path(root .. PATHSEP .. tostring(result.file or ""))
  if not abs then return nil end
  local display = project_paths.display_path(abs, { kind = "grep" })
  if display then
    if display.rank_penalty == math.huge then return nil end
    result.file = display.text
    result.abs_path = display.abs_path
    result.root_label = display.root_label
    result.root_role = display.root_role
    result.root_id = display.root_id
    result.prefix_span = display.prefix_span
    result.rank_penalty = display.rank_penalty
  else
    result.file = abs
    result.abs_path = abs
  end
  return result
end

local function scope_for_root(scope, root)
  if not scope then return nil end
  local out = {}
  for _, filename in ipairs(scope) do
    local abs = fullpath(filename)
    if abs and (common.path_equals(abs, root) or common.path_belongs_to(abs, root)) then
      out[#out + 1] = common.relative_path(root, abs)
    end
  end
  return out
end

local function scope_key(scope)
  if not scope then return "*" end
  return table.concat(scope, "\0")
end

local function fuzzy_job_key(root, scope, seed, include_ignored, case_sensitive)
  return root .. "\0" .. scope_key(scope) .. "\0"
    .. (include_ignored and "ignored" or "default") .. "\0"
    .. (case_sensitive and "case" or "fold") .. "\0"
    .. (case_sensitive and seed or seed:lower())
end

local function seed_for_tokens(tokens)
  local seed = tokens[1]
  for _, tok in ipairs(tokens or {}) do if #tok > #(seed or "") then seed = tok end end
  return seed
end

local function kill_fuzzy_grep_jobs()
  for _, job in pairs(fuzzy_grep_jobs) do
    if job.stream then job.stream:cancel() end
    job.cancelled = true
  end
  fuzzy_grep_jobs = {}
end

local function ensure_fuzzy_grep_job(root, scope, tokens, include_ignored, case_sensitive)
  if not tokens or #tokens == 0 then return nil end

  -- Prefer reusing an already-warm broader stream when the user appends tokens,
  -- e.g. #word -> #word test. Also start the most selective stream in the
  -- background if it differs, so future filtering can switch to it.
  local preferred_seed = seed_for_tokens(tokens)
  local reusable
  for _, tok in ipairs(tokens) do
    local existing = fuzzy_grep_jobs[fuzzy_job_key(root, scope, tok, include_ignored, case_sensitive)]
    if existing then reusable = existing; break end
  end

  local function start_job(seed)
    local key = fuzzy_job_key(root, scope, seed, include_ignored, case_sensitive)
    local job = fuzzy_grep_jobs[key]
    if job then job.last_used = system.get_time(); return job end

    job = {
      key = key,
      root = root,
      scope = scope,
      seed = seed,
      lines = {},
      seen = {},
      scanned = 0,
      version = 0,
      done = false,
      truncated = false,
      cancelled = false,
      last_used = system.get_time(),
    }
    fuzzy_grep_jobs[key] = job

    local literal = fuzzy_native.literal(seed, { case_sensitive = case_sensitive })
    local pattern = literal:pattern()

    job.thread_key = core.add_thread(function()
      core.log_quiet(
        "Fuzzy grep batch started seed=%s files=%s",
        tostring(seed), scope and tostring(#scope) or "all"
      )
      local max_scanned = fuzzy_searcher.fuzzy_scan_limit or 10000
      local max_line_chars = fuzzy_searcher.fuzzy_line_max_chars or 1200
      -- One record for each matching line, which is all this job keeps.
      -- The column bound keeps one long line, such as a pasted base64
      -- image, from streaming megabytes.
      local args = {
        fuzzy_searcher.rg, "--line-number", "--column", "--no-heading", "--with-filename",
        "--color", "never", "--max-columns", tostring(max_line_chars),
      }
      if not case_sensitive then args[#args + 1] = "-i" end
      project_files.add_filter_arguments(args, include_ignored)
      args[#args + 1], args[#args + 2] = "-e", pattern
      if scope then
        args[#args+1] = "--"
        for _, f in ipairs(scope) do args[#args+1] = f end
      else
        args[#args + 1] = "."
      end
      local stream, start_error = text_search.start(args, { cwd = root })
      job.stream = stream
      -- A failed job is not reused, so the next query searches again, for example after a Machine comes back.
      local function fail(err)
        job.error = tostring(err)
        if fuzzy_grep_jobs[key] == job then fuzzy_grep_jobs[key] = nil end
      end
      if not stream then
        core.log_quiet("Fuzzy grep could not start under %s: %s", tostring(root), tostring(start_error))
        fail(start_error)
        job.done = true
        job.version = job.version + 1
        for thread_key in pairs(job.wake_threads or {}) do core.wake_thread(thread_key) end
        return
      end

      local slice_start = system.get_time()
      while not job.cancelled and job.scanned < max_scanned do
        local line = stream:read_line()
        if line then
          local r = decorate_grep_result(parse_vimgrep(line), root)
          if r and #(r.text or "") <= max_line_chars
            and not fuzzy_searcher.search.omitted_long_line(r.text)
            and literal:find(r.text)
          then
            -- The scanner can overmatch. Only a complete seed match uses the limit.
            job.scanned = job.scanned + 1
            local key = r.file .. ":" .. tostring(r.line)
            if not job.seen[key] then
              job.seen[key] = true
              job.lines[#job.lines+1] = r
              job.version = job.version + 1
              for thread_key in pairs(job.wake_threads or {}) do core.wake_thread(thread_key) end
            end
          end
          slice_start = yield_if_over_budget(slice_start)
        elseif stream.done then
          if stream.error and not job.cancelled then
            core.log_quiet("Fuzzy grep failed under %s: %s", tostring(root), tostring(stream.error))
            fail(stream.error)
          end
          break
        else
          -- Output arrives during the frame's worker drain. Poll briefly
          -- rather than by frame rate, which is zero without a display.
          coroutine.yield(0.004)
          slice_start = system.get_time()
        end
      end

      job.truncated = not stream.done or job.scanned >= max_scanned
      stream:cancel()
      job.done = true
      job.version = job.version + 1
      for thread_key in pairs(job.wake_threads or {}) do core.wake_thread(thread_key) end
      core.log_quiet(
        "Fuzzy grep batch finished seed=%s files=%s lines=%d truncated=%s",
        tostring(seed), scope and tostring(#scope) or "all", job.scanned, tostring(job.truncated)
      )
      if active_view then active_view:schedule_update(true) end
    end)

    return job
  end

  local preferred = preferred_seed and start_job(preferred_seed) or nil
  if reusable and preferred and reusable ~= preferred then return reusable, preferred end
  return reusable or preferred, preferred
end

local function basename(path)
  return (path and path:match("[^/\\]+$")) or path or ""
end

local function truncate_text(font, text, max_width)
  text = tostring(text or "")
  if max_width <= 0 then return "" end
  if font:get_width(text) <= max_width then return text end
  local ellipsis = "..."
  if font:get_width(ellipsis) > max_width then return "" end
  local lo, hi = 0, text:ulen(nil, nil, true) or #text
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    local candidate = text:usub(1, mid) .. ellipsis
    if font:get_width(candidate) <= max_width then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return text:usub(1, lo) .. ellipsis
end

local function utf8_floor_end(text, pos)
  pos = common.clamp(math.floor(pos or 0), 0, #text)
  while pos > 0 and pos < #text and common.is_utf8_cont(text, pos + 1) do
    pos = pos - 1
  end
  return pos
end

local function utf8_ceil_start(text, pos)
  pos = common.clamp(math.floor(pos or 1), 1, #text + 1)
  while pos <= #text and common.is_utf8_cont(text, pos) do
    pos = pos + 1
  end
  return pos
end

local function utf8_safe_sub(text, first, last)
  if #text == 0 then return "" end
  first = utf8_ceil_start(text, first or 1)
  last = utf8_floor_end(text, last or #text)
  if first > last or first > #text then return "" end
  return text:sub(first, last)
end

local function fit_forward_end(font, text, first, max_width, last)
  first = utf8_ceil_start(text, first or 1)
  last = last or #text
  if max_width <= 0 or first > #text then return first - 1 end
  -- Find a nearby overflow before binary search. Never start with the full line.
  local step = 32
  local lo, hi = first - 1, math.min(last, first + step - 1)
  while font:get_width(utf8_safe_sub(text, first, hi)) <= max_width do
    if hi == last then return utf8_floor_end(text, last) end
    lo = hi
    step = step * 2
    hi = math.min(last, first + step - 1)
  end
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if font:get_width(utf8_safe_sub(text, first, mid)) <= max_width then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return utf8_floor_end(text, lo)
end

local function fit_suffix_start(font, text, last, max_width)
  last = utf8_floor_end(text, last or #text)
  if max_width <= 0 or last < 1 then return last + 1 end
  local step = 32
  local lo, hi = math.max(1, last - step + 1), last + 1
  while font:get_width(utf8_safe_sub(text, lo, last)) <= max_width do
    if lo == 1 then return 1 end
    hi = lo
    step = step * 2
    lo = math.max(1, last - step + 1)
  end
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if font:get_width(utf8_safe_sub(text, mid, last)) <= max_width then
      hi = mid
    else
      lo = mid + 1
    end
  end
  return utf8_ceil_start(text, lo)
end

local function merge_spans(spans, max_len)
  table.sort(spans, function(a, b) return a[1] < b[1] end)
  local merged = {}
  for _, span in ipairs(spans) do
    if span[1] <= max_len and span[2] >= 1 then
      local s = common.clamp(span[1], 1, max_len)
      local e = common.clamp(span[2], 1, max_len)
      if s <= e then
        local last = merged[#merged]
        if last and s <= last[2] + 1 then
          last[2] = math.max(last[2], e)
        else
          merged[#merged+1] = {s, e}
        end
      end
    end
  end
  return merged
end

local function literal_spans(text, query, offset, case_sensitive)
  local spans = fuzzy_searcher.search.literal_query(query, case_sensitive):spans(tostring(text or ""))
  if offset and offset ~= 0 then
    for _, span in ipairs(spans) do span[1], span[2] = span[1] + offset, span[2] + offset end
  end
  return spans
end

-- Ripgrep reports the first match on a line. Skip a long-line marker, and
-- move past matches inside encoded data such as a pasted base64 image.
function fuzzy_searcher.text_grep_result(result, query, case_sensitive, literal)
  if not result or fuzzy_searcher.search.omitted_long_line(result.text) then return nil end
  literal = literal or fuzzy_searcher.search.literal_query(query, case_sensitive)
  local first, last = literal:find(result.text)
  if not first then return nil end
  if fuzzy_searcher.encoded_data.covers(result.text, first) then
    local span = fuzzy_searcher.encoded_data.text_spans(result.text, literal:spans(result.text))[1]
    if not span then return nil end
    first, last = span[1], span[2]
  end
  -- Only visible rows need every highlight. Scanned rows need one location.
  result.content_selection_span = { first, last }
  result.content_match_start, result.col = first, first
  return result
end

local function offset_spans(spans, offset)
  local out = {}
  offset = offset or 0
  for _, span in ipairs(spans or {}) do out[#out+1] = { span[1] + offset, span[2] + offset } end
  return out
end

local function project_spans(spans, src_start, src_end, dst_before)
  local out = {}
  dst_before = dst_before or 0
  for _, span in ipairs(spans or {}) do
    local s = math.max(span[1], src_start)
    local e = math.min(span[2], src_end)
    if s <= e then out[#out+1] = { dst_before + (s - src_start + 1), dst_before + (e - src_start + 1) } end
  end
  return out
end

local function grep_content_spans(text, result, offset, line_nr)
  if not result or not result.grep_query or result.grep_query == "" then return {} end
  if result.content_spans and (not line_nr or line_nr == result.line) then
    return offset_spans(result.content_spans, offset)
  end
  if result.exact then
    return literal_spans(text, result.grep_query, offset, result.case_sensitive)
  end
  if line_nr and line_nr ~= result.line then return {} end
  local _, spans = fuzzy_match(result.fuzzy_query or result.grep_query, text, result.case_sensitive)
  return offset_spans(spans, offset)
end

local function single_span_or_leftmost(spans)
  local first
  for _, span in ipairs(spans or {}) do
    local s, e = tonumber(span[1]), tonumber(span[2])
    if s and e and s <= e then
      if not first or s < first[1] then first = { s, e } end
    end
  end
  if not first then return nil, nil end
  if #(spans or {}) == 1 then return first, first[1] end
  return nil, first[1]
end

local function grep_accept_range(result)
  if not result or result.kind ~= "grep" then return nil end
  local line = result.line or 1
  if result.content_selection_span then
    return line, result.content_selection_span[1], line, result.content_selection_span[2] + 1
  end
  if result.content_match_start then
    return line, result.content_match_start
  end
  local selection_span, match_start = single_span_or_leftmost(result.content_spans)
  if selection_span then return line, selection_span[1], line, selection_span[2] + 1 end
  if match_start then return line, match_start end
  if result.exact and result.col and result.grep_query and result.grep_query ~= "" then
    return line, result.col, line, result.col + #result.grep_query
  end
  return line, result.col or 1
end

function fuzzy_searcher.compile_grep(grep, case_sensitive)
  local exact = quoted_exact_query(grep)
  local terms = parse_code_search_terms(grep, case_sensitive)
  if exact ~= nil or #terms <= 1 then
    local query = exact or trim_query(grep)
    local literal = fuzzy_searcher.search.literal_query(query, case_sensitive)
    return {
      seed = query,
      seed_literal = literal,
      pattern = literal:pattern(),
      case_sensitive = case_sensitive,
      match = function(text)
        local spans = fuzzy_searcher.encoded_data.text_spans(text, literal:spans(text))
        if #spans == 0 then return end
        local score, _, _, _, boundary = fuzzy_match(query, text, case_sensitive)
        return {
          exact = true, grep_query = query, content_spans = spans,
          case_sensitive = case_sensitive,
          content_selection_span = spans[1], content_match_start = spans[1][1],
          fuzzy_score = score or 0, boundary_score = boundary or 0,
        }
      end,
    }
  end
  local fuzzy_query = terms_fuzzy_query(terms)
  for _, term in ipairs(terms) do
    term.literal = fuzzy_native.literal(term.text, { case_sensitive = case_sensitive })
  end
  local seed = seed_for_tokens(terms_to_legacy_tokens(terms))
  local seed_literal = fuzzy_native.literal(seed, { case_sensitive = case_sensitive })
  return {
    seed = seed,
    seed_literal = seed_literal,
    pattern = seed_literal:pattern(),
    case_sensitive = case_sensitive,
    match = function(text)
      local spans = exact_term_spans(text, terms)
      if not spans then return end
      local text_spans = fuzzy_searcher.encoded_data.text_spans(text, spans)
      if #text_spans == 0 and #spans > 0 then return end
      spans = text_spans
      for _, term in ipairs(terms) do
        if not term.exact and not term.literal:find(text) then return end
      end
      local score, fuzzy_spans, selection, start, boundary = 0, {}, nil, nil, 0
      if fuzzy_query ~= "" then
        score, fuzzy_spans, selection, start, boundary = fuzzy_match(fuzzy_query, text, case_sensitive)
        if not score then return end
      end
      for _, span in ipairs(fuzzy_spans) do spans[#spans + 1] = span end
      local selection_span, match_start = single_span_or_leftmost(spans)
      if fuzzy_query ~= "" and selection and #spans == 1 then selection_span = selection end
      return {
        exact = false, grep_query = grep, fuzzy_query = fuzzy_query,
        case_sensitive = case_sensitive,
        fuzzy_score = score + #spans * 4, boundary_score = boundary or 0,
        content_spans = spans, content_selection_span = selection_span,
        content_match_start = match_start or start,
      }
    end,
  }
end

---The margin between the card's edge and its preview, and around a highlighted row.
function fuzzy_searcher.card_inset()
  return common.round(6 * SCALE)
end

function fuzzy_searcher.card_radius()
  return 10 * SCALE
end

local function color_with_alpha(color, alpha)
  color = color or style.accent
  return { color[1] or 255, color[2] or 255, color[3] or 255, alpha or color[4] or 255 }
end

local function text_span_for_anchor(spans, text_len, anchor_pos)
  local first, best, best_distance
  anchor_pos = tonumber(anchor_pos)
  for _, span in ipairs(spans or {}) do
    local s, e = tonumber(span[1]), tonumber(span[2])
    if s and e and s <= text_len and e >= 1 then
      s, e = common.clamp(s, 1, text_len), common.clamp(e, 1, text_len)
      if s <= e then
        if not first or s < first[1] then first = { s, e } end
        if anchor_pos then
          local distance = anchor_pos < s and (s - anchor_pos) or (anchor_pos > e and (anchor_pos - e) or 0)
          if not best or distance < best_distance or (distance == best_distance and s < best[1]) then
            best, best_distance = { s, e }, distance
          end
        end
      end
    end
  end
  return best or first
end

local function prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
  local keep = fit_forward_end(font, text, 1, width - ellipsis_width)
  return utf8_safe_sub(text, 1, keep) .. ellipsis, project_spans(spans, 1, keep, 0)
end

local function clip_highlighted_text(font, text, width, spans, anchor_to_match)
  text = tostring(text or "")
  spans = spans or {}
  if width <= 0 then return "", {} end
  if fit_forward_end(font, text, 1, width) == #text then
    return text, merge_spans(spans, #text)
  end

  local ellipsis = "..."
  local ellipsis_width = font:get_width(ellipsis)
  if ellipsis_width > width then return "", {} end

  local anchor_pos = type(anchor_to_match) == "number" and anchor_to_match or nil
  local anchor = anchor_to_match and text_span_for_anchor(spans, #text, anchor_pos) or nil
  if not anchor then
    return prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
  end

  -- If the normal left-to-right truncation still shows the full anchored
  -- match, keep it; just avoid projecting highlight spans onto the ellipsis.
  local prefix_keep = fit_forward_end(font, text, 1, width - ellipsis_width)
  if anchor[2] <= prefix_keep then
    return utf8_safe_sub(text, 1, prefix_keep) .. ellipsis, project_spans(spans, 1, prefix_keep, 0)
  end

  -- The match starts beyond the visible prefix. Slide the inline preview
  -- forward and render a window around the anchored content match, with a leading
  -- ellipsis for omitted text. The projected spans only cover real source text,
  -- so the ellipses themselves are never highlighted as matches.
  local match_start = utf8_ceil_start(text, anchor[1])
  local match_end = utf8_floor_end(text, anchor[2])
  if match_end < match_start then match_end = match_start end

  local leading = match_start > 1
  local trailing = match_end < #text
  local fixed_width = (leading and ellipsis_width or 0) + (trailing and ellipsis_width or 0)
  if fixed_width >= width then
    trailing = false
    fixed_width = leading and ellipsis_width or 0
    if fixed_width >= width then
      return prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
    end
  end

  local text_width = width - fixed_width
  local fit_match_end = fit_forward_end(font, text, match_start, text_width, match_end)
  local match_width = fit_match_end < match_end and text_width
    or font:get_width(utf8_safe_sub(text, match_start, match_end))
  local extra_width = math.max(0, text_width - math.min(match_width, text_width))
  local before_budget = math.min(extra_width * 0.45, text_width * 0.30)
  local first = match_start
  if before_budget > 1 and match_start > 1 then
    local before_end = utf8_floor_end(text, match_start - 1)
    if before_end >= 1 then first = fit_suffix_start(font, text, before_end, before_budget) end
  end

  first = utf8_ceil_start(text, first)
  leading = first > 1
  fixed_width = (leading and ellipsis_width or 0) + (trailing and ellipsis_width or 0)
  if fixed_width >= width then
    trailing = false
    fixed_width = leading and ellipsis_width or 0
  end
  if fixed_width >= width then
    return prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
  end

  local last = fit_forward_end(font, text, first, width - fixed_width)
  if last < match_start then
    first = match_start
    leading = first > 1
    trailing = false
    fixed_width = leading and ellipsis_width or 0
    if fixed_width >= width then
      return prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
    end
    last = fit_forward_end(font, text, first, width - fixed_width)
  end
  if last < match_start then
    return prefix_clipped_highlight(font, text, width, spans, ellipsis, ellipsis_width)
  end

  trailing = last < #text
  local clipped = (leading and ellipsis or "") .. utf8_safe_sub(text, first, last) .. (trailing and ellipsis or "")
  return clipped, project_spans(spans, first, last, leading and #ellipsis or 0)
end

-- A fill without an outline, like the other matches of Find.
local function draw_match_highlight_rect(x, y, w, h)
  if w <= 0 or h <= 0 then return end
  renderer.draw_rounded_rect(x, y, w, h, 2 * SCALE, style.search_selection_secondary)
end

local function draw_highlighted_text(font, text, x, y, width, color, spans, match_color, anchor_to_match)
  local clipped
  clipped, spans = clip_highlighted_text(font, text, width, spans, anchor_to_match)
  spans = merge_spans(spans or {}, #clipped)
  local highlight_fg = match_color or style.search_selection_text or color
  local pos = 1
  local cx = x
  local line_h = font:get_height()
  for _, span in ipairs(spans) do
    if pos < span[1] then
      cx = renderer.draw_text(font, clipped:sub(pos, span[1] - 1), cx, y, color)
    end
    local chunk = clipped:sub(span[1], span[2])
    local chunk_w = font:get_width(chunk)
    draw_match_highlight_rect(cx, y, chunk_w, line_h)
    cx = renderer.draw_text(font, chunk, cx, y, highlight_fg)
    pos = span[2] + 1
  end
  if pos <= #clipped then
    cx = renderer.draw_text(font, clipped:sub(pos), cx, y, color)
  end
  return cx
end

-- A row records where it drew the text that Copy copies, so the copy feedback covers that text.
function fuzzy_searcher.set_copy_span(r, x, end_x)
  r._copy_x, r._copy_w = x, math.max(0, end_x - x)
end

local function draw_prefixed_highlighted_text(font, prefix, text, x, y, width, color, spans, match_color, anchor_to_match)
  prefix = prefix or ""
  if prefix == "" then
    return draw_highlighted_text(font, text, x, y, width, color, spans, match_color, anchor_to_match)
  end
  if width <= 0 then return x end

  local prefix_w = font:get_width(prefix)
  if prefix_w >= width then
    return renderer.draw_text(font, truncate_text(font, prefix, width), x, y, style.dim)
  end

  local cx = renderer.draw_text(font, prefix, x, y, style.dim)
  return draw_highlighted_text(font, text, cx, y, width - prefix_w, color, spans, match_color, anchor_to_match)
end

local function command_preview_parts(name)
  local binding = keymap.get_binding(name)
  local picker = current_picker()
  local target = picker and {
    path = picker.source_file_path,
    line = picker.source_file_line,
  } or file_context.view_path_target(core.active_view)
  local path = target and target.path

  local preview
  if name == "editor:copy_absolute_filepath" then
    preview = path
  elseif name == "editor:copy_absolute_filepath_with_line" then
    local line = target and target.line or 1
    preview = path and string.format("%s:%d", path, line or 1)
  elseif name == "editor:copy_relative_filepath" then
    local root = core.root_project and core.root_project()
    local root_path = root and common.normalize_path(root.path)
    if path and root_path and common.path_belongs_to(path, root_path) then
      preview = common.relative_path(root_path, path):gsub("\\", "/")
    elseif path then
      preview = "not inside project"
    end
  elseif name == "editor:copy_project_path" then
    local project = core.root_project and core.root_project()
    preview = project and project.path
  elseif name == "editor:copy_filename" then
    preview = path and basename(path)
  end

  if binding == "" then binding = nil end
  if preview == "" then preview = nil end
  return binding, preview
end

local function command_preview_info(name)
  local binding, preview = command_preview_parts(name)
  if binding and preview then return binding .. "  ·  " .. preview end
  return preview or binding
end

local function command_status_parts(name, picker)
  picker = picker or current_picker()
  local value = command.get_status(name, picker and picker.source_view)
  if value == nil or value == "" then return nil end

  local state
  if type(value) == "boolean" then
    state = value
    value = value and "ON" or "OFF"
  end
  return {
    prefix = " [Currently: ",
    value = tostring(value),
    suffix = "]",
    state = state,
  }
end

local function command_status_width(font, status)
  if not status then return 0 end
  return font:get_width(status.prefix .. status.value .. status.suffix)
end

local function draw_command_status(font, status, x, y, width)
  if not status or width <= 0 then return x end
  local prefix = status.prefix
  local value = status.value
  local suffix = status.suffix
  local total = prefix .. value .. suffix
  if font:get_width(total) > width then
    return renderer.draw_text(font, truncate_text(font, total, width), x, y, style.dim)
  end

  local value_color = status.state == true and style.good
    or status.state == false and style.error
    or style.text
  x = renderer.draw_text(font, prefix, x, y, style.dim)
  x = renderer.draw_text(font, value, x, y, value_color)
  return renderer.draw_text(font, suffix, x, y, style.dim)
end

local function result_list_label_and_spans(r)
  if r.kind == "command" then
    return r.label or r.command or "", r.match_spans or {}, ""
  end
  if r.kind == "project" then
    local text = r.label or r.project or ""
    return display_root(text), r.match_spans or {}, "@ "
  end
  if r.kind == "symbol" then
    local text = r.label or r.name or ""
    local prefix = r.symbol_scope == "buffer" and "$$ " or "$ "
    return prefix .. text, offset_spans(r.match_spans or {}, #prefix)
  end
  local text = r.label or r.file or ""
  return text, r.match_spans or {}
end

function fuzzy_searcher.result_main_text(r)
  if not r then return nil end
  local text
  if r.kind == "grep" or r.kind == "navigation_place" and r.buffer then
    text = r.text or r.label or r.file
  elseif r.kind == "command" then
    text = r.label or r.command
  elseif r.kind == "symbol" then
    text = r.label or r.name
  elseif r.kind == "project" or r.kind == "new_project" then
    text = r.project or r.label
  elseif r.kind == "path" or r.kind == "create_path" then
    text = r.path or r.project or r.file or r.label
  elseif r.kind == "file" then
    text = r.file or r.label
  else
    text = r.label or r.text or r.file or r.path or r.project or r.name or r.command
  end
  text = text and tostring(text) or nil
  if text == "" then return nil end
  return text
end

local function merge_folder_matches(matches, query, line, limit, case_sensitive)
  if line then return matches, 0 end
  query = fuzzy_searcher.path_match_query(query)
  local index = fuzzy_searcher.folders_fuzzy_index
  if not index then
    local matched = 0
    for _, folder in ipairs(fuzzy_searcher.folders_cache or {}) do
      local score, spans = fuzzy_match_file_fast(query, folder.text, case_sensitive)
      if score then
        matched = matched + 1
        fuzzy_insert_top(matches, {
          item = folder,
          text = folder.text,
          score = fuzzy_searcher.adjusted_file_score(score, folder),
          spans = spans or {},
        }, limit)
      end
    end
    return matches, matched, matched > limit
  end
  local search_limit = math.min(
    #(fuzzy_searcher.folders_cache or {}), math.max(limit + 64, limit)
  )
  local results = index:search(query, { limit = search_limit, spans = true, case_sensitive = case_sensitive })
  for _, result in ipairs(results) do
    local folder = fuzzy_searcher.files_metadata[result.text]
    if folder and folder.is_folder then
      fuzzy_insert_top(matches, {
        item = folder,
        text = folder.text,
        score = fuzzy_searcher.adjusted_file_score(result.score or 0, folder),
        spans = result.spans or {},
      }, limit)
    end
  end
  return matches, #results, results.has_more == true
end

function fuzzy_searcher.command_search_text(name)
  local metadata = command.get_metadata(name)
  local parts = { name }
  for _, keyword in ipairs(metadata and metadata.keywords or {}) do
    parts[#parts + 1] = keyword
  end
  return table.concat(parts, " ")
end

-- A Project row looks like the Project Sidebar's: its badge, its name, then its parent folder. Its Tab or Terminal
-- count and the Sidebar's note sit at the right.
local function draw_project_result_row(font, r, x, y, width)
  local project, h = fuzzy_searcher.projects.of(r), font:get_height()
  local bold = fuzzy_searcher.projects.bold(style.font)
  local small = style.get_small_font(font)
  local gap = style.padding.x
  local cx = x
  if not project.scratch then
    fuzzy_searcher.project_look.draw_badge(project, x, y, h, bold, style.card)
    cx = x + h + math.floor(gap / 2)
  end
  local hint, note = fuzzy_searcher.projects.details(project, os.time())
  local details = hint and note and hint .. "  " .. note or hint or note or ""
  local right = x + width
  if details ~= "" then
    details = truncate_text(small, details, math.max(0, (right - cx) / 2))
    local details_w = small:get_width(details)
    renderer.draw_text(small, details, right - details_w, y + math.floor((h - small:get_height()) / 2), style.dim)
    right = right - details_w - gap
  end
  -- Scratch holds loose Tabs, not a folder, so it draws as the Sidebar draws it: a small uppercase label and a line.
  if project.scratch then
    local name = fuzzy_searcher.project_look.name(project)
    local end_x = draw_highlighted_text(small, name:upper(), cx, y + math.floor((h - small:get_height()) / 2),
      math.max(0, right - cx), style.dim, r.label == name and r.match_spans or {})
    fuzzy_searcher.set_copy_span(r, cx, end_x)
    if right > end_x + gap then
      renderer.draw_rect(end_x + gap, y + math.floor(h / 2), right - end_x - gap, math.max(1, math.floor(SCALE)),
        style.divider)
    end
    return
  end
  -- The match runs over the folder's path. Its last part is the name, unless the Sidebar names it otherwise.
  local label, name = r.label or "", fuzzy_searcher.project_look.name(project)
  local parent = label:match("^(.*)[/\\][^/\\]+[/\\]*$")
  local name_start = parent and #parent + 2 or 1
  local name_spans = label:sub(name_start):lower() == name:lower()
    and project_spans(r.match_spans, name_start, #label, 0) or {}
  local name_color = project.state == "dormant" and not project.exists and style.dim or style.text
  local name_y = y + math.floor((h - bold:get_height()) / 2)
  local name_x = cx
  cx = draw_highlighted_text(bold, name, cx, name_y, math.max(0, right - cx), name_color, name_spans)
  fuzzy_searcher.set_copy_span(r, name_x, cx)
  if parent and cx + gap < right then
    draw_highlighted_text(small, parent, cx + gap, y + math.floor((h - small:get_height()) / 2),
      right - cx - gap, style.dim, project_spans(r.match_spans, 1, #parent, 0))
  end
end

-- A result without a size gets it from a worker, so drawing its row reads no file.
-- Rows that appear in one frame share one job.
fuzzy_searcher.file_info_requests = {}

-- The last information that a worker read for each path. Each query makes new rows, and a new row of the same file
-- shows it at once, so its labels do not go away while the user types. The worker reads the file again.
fuzzy_searcher.file_infos, fuzzy_searcher.file_info_count = {}, 0

function fuzzy_searcher.request_file_info(r, path)
  if r.file_info_requested then return end
  r.file_info_requested = true
  local known = fuzzy_searcher.file_infos[common.path_compare_key(path) or path]
  if known then r.file_size, r.file_modified = known.size, known.modified end
  fuzzy_searcher.file_info_requests[#fuzzy_searcher.file_info_requests + 1] = { result = r, path = path }
  if #fuzzy_searcher.file_info_requests > 1 then return end
  core.add_thread(function()
    local batch = fuzzy_searcher.file_info_requests
    fuzzy_searcher.file_info_requests = {}
    local paths = {}
    for index, request in ipairs(batch) do paths[index] = request.path end
    local function store(infos)
      for index, request in ipairs(batch) do
        local info = infos[index]
        request.result.file_size = info and info.size or false
        request.result.file_modified = info and info.modified or nil
        local key = common.path_compare_key(request.path) or request.path
        if not fuzzy_searcher.file_infos[key] then
          if fuzzy_searcher.file_info_count >= 4096 then
            fuzzy_searcher.file_infos, fuzzy_searcher.file_info_count = {}, 0
          end
          fuzzy_searcher.file_info_count = fuzzy_searcher.file_info_count + 1
        end
        fuzzy_searcher.file_infos[key] = { size = request.result.file_size, modified = request.result.file_modified }
      end
      core.redraw = true
    end
    local job = require("core.worker_pool").named("file_io", { worker_count = 1 }):submit {
      kind = "file_info", priority = "interactive", payload = { paths = paths },
      on_result = function(message) store(message.payload.infos) end,
      on_error = function() store({}) end,
    }
    if not job then store({}) end
  end)
end

function fuzzy_searcher.file_metadata_parts(r)
  local file_metadata = require "plugins.file_metadata"
  local cache = r._file_metadata_cache
  if r.revision then
    if cache and cache.revision == r.revision and cache.file_size == r.file_size
      and cache.additions_color == style.filetree_git_line_additions
      and cache.deletions_color == style.filetree_git_line_deletions
    then
      return cache.parts
    end
    local parts = file_metadata.parts { type = "file", size = r.file_size }
    r._file_metadata_cache = {
      revision = r.revision,
      file_size = r.file_size,
      additions_color = style.filetree_git_line_additions,
      deletions_color = style.filetree_git_line_deletions,
      parts = parts,
    }
    return parts
  end
  local path = fullpath(r.abs_path or r.file or r.path)
  local last_edited = file_metadata.recent_times(path)
  if r.file_size == nil then
    -- A Machine's file information is in memory.
    if require("core.fs").on_machine(path) then
      local info = project_files.info(path)
      r.file_size = info and info.size or false
      r.file_modified = info and info.modified
    else
      fuzzy_searcher.request_file_info(r, path)
    end
  end
  local git_status = require "plugins.file_git_status"
  local folder_counts = require "plugins.folder_counts"
  local age_minute = math.floor(os.time() / 60)
  local git_generation = git_status.generation
  local folder_generation = folder_counts.generation
  cache = r._file_metadata_cache
  if cache and cache.path == path and cache.is_folder == r.is_folder
    and cache.file_size == r.file_size and cache.file_modified == r.file_modified
    and cache.result_last_edited == r.last_edited and cache.last_edited == last_edited
    and cache.recent_source == core.visited_files and cache.age_minute == age_minute
    and cache.git_generation == git_generation
    and cache.folder_generation == folder_generation
    and cache.additions_color == style.filetree_git_line_additions
    and cache.deletions_color == style.filetree_git_line_deletions
    and cache.warn_color == style.warn
    and cache.ignored_color == style.filetree_git_status_ignored
  then
    return cache.parts
  end
  local git = git_status:lookup(path, r.is_folder)
  local counts, count_pending
  if r.is_folder then
    counts, count_pending = folder_counts.get(path, r.file_modified, false)
  end
  local parts = file_metadata.parts {
    type = r.is_folder and "dir" or "file", size = r.file_size,
    count = counts and counts.count, count_pending = count_pending,
    modified = r.file_modified, git = git,
    last_edited = r.last_edited or last_edited,
  }
  r._file_metadata_cache = {
    path = path,
    is_folder = r.is_folder,
    file_size = r.file_size,
    file_modified = r.file_modified,
    result_last_edited = r.last_edited,
    last_edited = last_edited,
    recent_source = core.visited_files,
    age_minute = age_minute,
    git_generation = git_generation,
    folder_generation = folder_generation,
    additions_color = style.filetree_git_line_additions,
    deletions_color = style.filetree_git_line_deletions,
    warn_color = style.warn,
    ignored_color = style.filetree_git_status_ignored,
    parts = parts,
  }
  return parts
end

function fuzzy_searcher.draw_file_metadata(font, r, x, y, width, parts, columns, reclaim_empty)
  return require("plugins.file_metadata").draw(
    font, parts or fuzzy_searcher.file_metadata_parts(r), x, y, width, columns, reclaim_empty
  )
end

function fuzzy_searcher.visible_file_metadata(view, font, first, last)
  local file_metadata = require "plugins.file_metadata"
  local metadata_font = file_metadata.font(font)
  local font_generation = metadata_font:get_generation()
  local font_scale = metadata_font:get_surface_scale()
  if type(font_generation) == "table" then font_generation = table.concat(font_generation, "\0") end
  if type(font_scale) == "table" then font_scale = table.concat(font_scale, "\0") end
  local cache = view._file_metadata_layout_cache
  local reusable = cache and cache.results == view.results
    and cache.first == first and cache.last == last
    and cache.font == metadata_font and cache.font_size == metadata_font:get_size()
    and cache.font_generation == font_generation and cache.font_scale == font_scale
  local rows = reusable and cache.rows or {}
  local changed = not reusable
  for idx = first, last do
    local r = view.results[idx]
    local parts
    if r and (r.kind == "file" or r.kind == "folder" or r.kind == "symbol")
      and not r.header
    then
      parts = fuzzy_searcher.file_metadata_parts(r)
    end
    if rows[idx] ~= parts then
      rows[idx] = parts
      changed = true
    end
  end
  if reusable and not changed then return rows, cache.columns end
  local columns = reusable and cache.columns or nil
  if changed then
    columns = {}
    for idx = first, last do
      local parts = rows[idx]
      if parts then file_metadata.include_columns(columns, font, parts) end
    end
  end
  view._file_metadata_layout_cache = {
    results = view.results,
    first = first,
    last = last,
    font = metadata_font,
    font_size = metadata_font:get_size(),
    font_generation = font_generation,
    font_scale = font_scale,
    rows = rows,
    columns = columns,
  }
  return rows, columns
end

local function draw_new_project_result_row(font, r, x, y, width)
  local prefix = r.kind == "machine_folder" and "Open as Project: " or "Open this new folder as project: "
  local cx = renderer.draw_text(font, prefix, x, y, style.dim)
  local project_font = style.view_text_font
  local project_y = y + math.max(0, math.floor((font:get_height() - project_font:get_height()) / 2))
  fuzzy_searcher.set_copy_span(r, cx, draw_highlighted_text(project_font, r.project or r.label or "", cx, project_y,
    math.max(0, x + width - cx), style.text, {}))
end

local draw_file_result_row
local grep_row_columns

function fuzzy_searcher.symbol_declaration_text(symbol, include_suffix)
  if include_suffix == nil then include_suffix = true end
  local declaration = tostring(symbol and symbol.declaration or "")
  if declaration ~= "" and symbol.declaration_name_span then
    if include_suffix then return declaration end
    local name_end = math.min(#declaration, tonumber(symbol.declaration_name_span[2]) or 0)
    if name_end > 0 then return declaration:sub(1, name_end) end
  end
  local label = tostring(symbol and (symbol.label or symbol.name) or "")
  local signature = tostring(symbol and symbol.signature or "")
  return include_suffix and signature ~= "" and (label .. " " .. signature) or label
end

-- Returns the end of the drawn text, then the start and end of the drawn name.
function fuzzy_searcher.draw_symbol_declaration(font, symbol, x, y, width, name_spans, include_suffix, declaration_spans)
  if include_suffix == nil then include_suffix = true end
  local declaration = tostring(symbol and symbol.declaration or "")
  if declaration_spans and #declaration_spans > 0 and declaration ~= "" then
    local text = declaration
    local name_span = symbol.declaration_name_span
    if not include_suffix and name_span then
      local name_end = math.min(#text, tonumber(name_span[2]) or 0)
      text = text:sub(1, name_end)
    end
    local cx = draw_highlighted_text(font, text, x, y, width, style.dim, declaration_spans)
    local name_start, name_end = tonumber(name_span and name_span[1]), tonumber(name_span and name_span[2])
    if name_start and name_end and name_start <= name_end and font:get_width(text) <= width then
      local name_x = x + font:get_width(text:sub(1, name_start - 1))
      return cx, name_x, name_x + font:get_width(text:sub(name_start, name_end))
    end
    return cx, x, cx
  end
  if declaration ~= "" and symbol.declaration_name_span then
    local name_start = math.max(1, tonumber(symbol.declaration_name_span[1]) or 1)
    local name_end = math.min(#declaration, tonumber(symbol.declaration_name_span[2]) or 0)
    if name_start <= name_end then
      local before = declaration:sub(1, name_start - 1)
      local name = declaration:sub(name_start, name_end)
      local after = include_suffix and declaration:sub(name_end + 1) or ""
      local right = x + width
      local cx = x
      local name_width = font:get_width(name)
      local before_width = math.min(font:get_width(before), math.max(0, width - name_width))
      if before_width > 0 then
        cx = renderer.draw_text(font, truncate_text(font, before, before_width), cx, y, style.dim)
      end
      local name_x = cx
      if cx < right then
        cx = draw_highlighted_text(font, name, cx, y, math.max(0, right - cx), style.text, name_spans or {})
      end
      local name_end_x = cx
      if after ~= "" and cx < right then
        cx = renderer.draw_text(font, truncate_text(font, after, right - cx), cx, y, style.dim)
      end
      return cx, name_x, name_end_x
    end
  end

  local label = tostring(symbol and (symbol.label or symbol.name) or "")
  local signature = include_suffix and tostring(symbol and symbol.signature or "") or ""
  local signature_text = signature ~= "" and (" " .. signature) or ""
  local signature_width = math.min(width * 0.55, font:get_width(signature_text))
  local label_width = math.max(0, width - signature_width)
  local cx = draw_highlighted_text(font, label, x, y, label_width, style.text, name_spans or {})
  local label_end = cx
  if signature_width > 0 and cx < x + width then
    cx = renderer.draw_text(font, truncate_text(font, signature_text, x + width - cx), cx, y, style.dim)
  end
  return cx, x, label_end
end

function fuzzy_searcher.draw_grep_symbol_context(font, symbol, x, y, width, row_height)
  if not symbol or width <= 0 then return 0 end
  local symbol_icons = require "core.symbol_icons"
  local context_font = style.get_small_font(font)
  local context_y = y + math.max(0, math.floor((row_height - context_font:get_height()) / 2))
  local icon_size = symbol_icons.size_for_row(row_height)
  local icon_gap = math.max(3 * (SCALE or 1), style.padding.x / 3)
  local declaration = fuzzy_searcher.symbol_declaration_text(symbol, false)
  local icon_width = symbol_icons.resolve_kind(symbol.kind or "symbol") and icon_size or 0
  local content_gap = icon_width > 0 and icon_gap or 0
  local declaration_width = math.min(
    context_font:get_width(declaration), math.max(0, width - icon_width - content_gap)
  )
  local content_width = icon_width + content_gap + declaration_width
  local cx = x + math.max(0, width - content_width)
  if icon_width > 0 then
    symbol_icons.draw(symbol.kind or "symbol", cx, y, row_height, icon_size)
    cx = cx + icon_width + content_gap
  end
  fuzzy_searcher.draw_symbol_declaration(
    context_font, symbol, cx, context_y, declaration_width, {}, false
  )
  return content_width
end

function fuzzy_searcher.file_result_filename_width(font, file, prefix, suffix, show_file_icon)
  file = tostring(file or "")
  prefix = tostring(prefix or "")
  suffix = tostring(suffix or "")
  local row_height = font:get_height()
  local icon_width = show_file_icon and fuzzy_searcher.file_icons.column_width(row_height) or 0
  local file_font = style.view_text_font
  local name = basename(file)
  local directory_gap = #file > #name and (SCALE or 1) or 0
  return icon_width + font:get_width(prefix)
    + file_font:get_width(name) + font:get_width(suffix) + directory_gap
end

-- The width of a Text Search row's location: a file's path or a Terminal's name, with the prefix and line suffix.
function fuzzy_searcher.location_width(font, result, prefix, suffix)
  if result.terminal then return fuzzy_searcher.terminals.location_width(font, result, prefix, suffix) end
  return fuzzy_searcher.file_result_full_width(font, result.file, prefix, suffix, true)
end

-- Rows of one file, or of one Terminal, form a group. Terminals can share a name, so a Terminal's key is its ID.
function fuzzy_searcher.group_key(result)
  return tostring(result.terminal and result.abs_path or result.file or "")
end

function fuzzy_searcher.file_result_full_width(font, file, prefix, suffix, show_file_icon)
  file = tostring(file or "")
  prefix = tostring(prefix or "")
  suffix = tostring(suffix or "")
  local row_height = font:get_height()
  local icon_width = show_file_icon and fuzzy_searcher.file_icons.column_width(row_height) or 0
  local file_font = style.view_text_font
  local path_font = style.get_small_font(file_font)
  local name = basename(file)
  local directory = file:sub(1, math.max(0, #file - #name))
  return icon_width + font:get_width(prefix) + path_font:get_width(directory)
    + file_font:get_width(name) + font:get_width(suffix)
    + math.max(1, math.ceil(2 * (SCALE or 1)))
end

fuzzy_searcher.grep_edit_metadata_template = {
  { id = "edited", icon = "pencil", text = "", sample = "99yr" },
}

function fuzzy_searcher.grep_edit_metadata_parts(result)
  local parts = fuzzy_searcher.file_metadata_parts(result)
  for _, part in ipairs(parts) do
    if part.id == "edited" then return { part } end
  end
  return fuzzy_searcher.grep_edit_metadata_template
end

function fuzzy_searcher.grep_edit_metadata_width(font, parts)
  return require("plugins.file_metadata").required_width(
    font, parts or fuzzy_searcher.grep_edit_metadata_template
  )
end

function fuzzy_searcher.draw_grouped_file_location(
  font, result, prefix, line_suffix, x, y, file_width, metadata_right,
  collapse_file, collapsed_line_x, metadata_parts, metadata_columns,
  show_metadata
)
  if not collapse_file and show_metadata ~= false then
    local filename_width = fuzzy_searcher.file_result_filename_width(
      font, result.file, prefix, line_suffix, true
    )
    local metadata_width = math.max(0, file_width - filename_width)
    local remaining = fuzzy_searcher.draw_file_metadata(
      font, result, metadata_right - metadata_width, y, metadata_width,
      metadata_parts, metadata_columns, false
    )
    file_width = file_width - metadata_width + remaining
  end

  local line_x = collapsed_line_x
  if collapse_file then
    if result.kind == "navigation_place" then
      renderer.draw_text(font, prefix, x, y, style.dim)
    end
    line_x = common.clamp(line_x or x, x, x + file_width)
    renderer.draw_text(
      font, truncate_text(font, line_suffix, math.max(0, x + file_width - line_x)),
      line_x, y, style.dim
    )
  elseif result.terminal then
    line_x = fuzzy_searcher.terminals.draw_location(font, result, prefix, line_suffix, x, y, file_width)
  else
    local _end_x
    _end_x, line_x = draw_file_result_row(
      font, result.file or "", result.file_spans, prefix, x, y, file_width,
      line_suffix, result.prefix_span, result.root_role, true, nil, result.revision
    )
  end
  return line_x, file_width
end

function fuzzy_searcher.symbol_icon_column_width(row_height)
  local icon_size = require("core.symbol_icons").size_for_row(row_height)
  return icon_size + math.max(4 * (SCALE or 1), style.padding.x / 2)
end

function fuzzy_searcher.draw_symbol_result_row(
  font, r, x, y, width, row_height, collapse_file, collapsed_line_x,
  metadata_parts, metadata_columns
)
  local path_w, gap, text_w = grep_row_columns(width, 0.33)
  local symbol_icons = require "core.symbol_icons"
  local icon_size = symbol_icons.size_for_row(row_height)
  local icon_column_width = fuzzy_searcher.symbol_icon_column_width(row_height)
  local line_x
  if r.activate then
    line_x = renderer.draw_text(font, truncate_text(font, r.location_label or "", path_w), x, y, style.dim)
  else
    local line = tonumber(r.line) or 1
    local line_suffix = line <= 9999 and string.format(":%-4d", line) or ":" .. tostring(line)
    local prefix = r.symbol_scope == "buffer" and "$$" or "$"
    line_x = fuzzy_searcher.draw_grouped_file_location(
      font, r, prefix, line_suffix, x, y, path_w, x + path_w,
      collapse_file, collapsed_line_x, metadata_parts, metadata_columns
    )
  end
  if text_w <= 0 then return line_x end

  local preview_font = style.get_small_font(font)
  local preview_y = y + math.max(0, math.floor((font:get_height() - preview_font:get_height()) / 2))
  local text_x = x + path_w + gap
  if symbol_icons.resolve_kind(r.symbol_kind or "symbol") then
    symbol_icons.draw(r.symbol_kind or "symbol", text_x, y, row_height, icon_size)
  end
  text_x = text_x + icon_column_width
  local _, name_x, name_end = fuzzy_searcher.draw_symbol_declaration(
    preview_font, r, text_x, preview_y, math.max(0, text_w - icon_column_width),
    r.match_spans or {}, nil, r.declaration_spans
  )
  fuzzy_searcher.set_copy_span(r, name_x, name_end)
  return line_x
end

local function draw_path_result_row(font, r, x, y, width)
  local gap = style.padding.x
  local metadata_font = style.get_small_font(font)
  local metadata_y = y + math.max(0, math.floor((font:get_height() - metadata_font:get_height()) / 2))
  local icon_column_width = fuzzy_searcher.file_icons.column_width(font:get_height())
  if r.create_path then
    renderer.draw_text(style.icon_font, "]", x, y, style.good)
  elseif r.is_folder then
    local icon_color = r.path_search and style.fuzzy_searcher_recent_project_icon or style.accent
    renderer.draw_text(style.icon_font, r.path_search and "B" or "d", x, y, icon_color)
  else
    fuzzy_searcher.file_icons.draw(r.path or r.label, x, y, font:get_height())
  end
  local path_x = x + icon_column_width
  local label = r.label or r.path
  if r.create_path then
    -- Name the action, so that this row does not look like a file that exists.
    local action_font = style.view_text_font
    local action_y = y + math.max(0, math.floor((font:get_height() - action_font:get_height()) / 2))
    path_x = renderer.draw_text(action_font, "Create ", path_x, action_y, style.good)
    local root = project_dir()
    if common.path_belongs_to(r.path, root) then label = common.relative_path(root, r.path) end
  end
  local path_end = draw_file_result_row(
    font, label, r.match_spans, "",
    path_x, y, math.max(0, x + width - path_x), nil, nil, nil, false
  )
  path_end = math.min(x + width, path_end or path_x)
  fuzzy_searcher.set_copy_span(r, path_x, path_end)

  local available = math.max(0, x + width - path_end - gap)
  if available <= 0 then return end

  local details = {}
  if r.size_label and r.size_label ~= "" then details[#details+1] = r.size_label end
  if r.modified_label and r.modified_label ~= "" then details[#details+1] = r.modified_label end
  local detail_text = #details > 0 and table.concat(details, "  ") or ""
  local detail_display = truncate_text(metadata_font, detail_text, available)
  local metadata_width = metadata_font:get_width(detail_display)
  local mx = x + width - metadata_width
  if detail_display ~= "" then
    renderer.draw_text(metadata_font, detail_display, mx, metadata_y, style.dim)
  end
end

local function draw_command_result_row(font, r, x, y, width)
  local label, spans, prefix = result_list_label_and_spans(r)
  local binding, preview = command_preview_parts(r.command)
  local row_height = font:get_height()
  local icon_column_width = row_height + math.max(2 * (SCALE or 1), style.padding.x / 3)
  local command_prefix = r.command and r.command:match("^([a-z][a-z0-9_]*):")
  local icon = view_icons.get(command_prefix)
  if icon then
    local icon_width = view_icons.width(icon, row_height)
    local icon_x = x + math.floor((row_height - icon_width) / 2)
    view_icons.draw(icon, icon_x, y, row_height)
    local metadata = command.get_metadata(r.command)
    if metadata and metadata.opens_view then
      view_icons.draw_opener_badge(icon_x, y, icon_width, row_height)
    end
  end
  x = x + icon_column_width
  width = math.max(0, width - icon_column_width)
  -- Keep command rows column-aligned even when a row has no shortcut or no
  -- preview text: empty cells still reserve their column width.
  -- Layout: command label | preview/info | shortcut binding.
  -- In narrow panes, progressively shrink the side columns to zero so the
  -- command label eventually gets the full row width.
  local scale = SCALE or 1
  local side_column_factor = common.clamp((width - 260 * scale) / (760 * scale - 260 * scale), 0, 1)
  local preview_factor = side_column_factor * side_column_factor
  local gap = style.padding.x * side_column_factor
  local preview_w = math.floor(width * 0.28 * preview_factor)
  local binding_w = math.floor(width * 0.18 * side_column_factor)
  local label_w = math.max(0, width - preview_w - binding_w - gap * 2)

  local status_w = command_status_width(font, r.status)
  local command_label_w = label_w
  if status_w > 0 and label_w > status_w + font:get_width("> …") then
    command_label_w = label_w - status_w
  else
    status_w = 0
  end
  local label_end = draw_prefixed_highlighted_text(font, prefix, label, x, y, command_label_w, style.text, spans)
  fuzzy_searcher.set_copy_span(r, x + font:get_width(prefix), label_end)
  if status_w > 0 then
    draw_command_status(font, r.status, label_end, y, status_w)
  end

  local preview_x = x + label_w + gap
  local binding_x = preview_x + preview_w + gap
  if preview and preview ~= "" then
    renderer.draw_text(font, truncate_text(font, preview, preview_w), preview_x, y, style.dim)
  end
  if binding and binding ~= "" then
    renderer.draw_text(font, truncate_text(font, binding, binding_w), binding_x, y, style.dim)
  end
end

local function project_path_prefix_color(role)
  if role == "external" then return style.project_path_external end
  if role == "vendored" then return style.project_path_vendored end
  return style.project_path_external
end

draw_file_result_row = function(font, file, spans, prefix, x, y, width, suffix, prefix_span, root_role, show_file_icon, git_kind, historical)
  file = tostring(file or "")
  spans = spans or {}
  prefix = prefix or ""
  suffix = suffix or ""

  local row_height = font:get_height()

  if show_file_icon then
    local icon_column_width = fuzzy_searcher.file_icons.column_width(row_height)
    fuzzy_searcher.file_icons.draw(file, x, y, row_height)
    x = x + icon_column_width
    width = math.max(0, width - icon_column_width)
  end

  local file_font = style.view_text_font
  local path_font = style.get_small_font(file_font)
  local prefix_color = style.dim
  local dir_color = style.dim
  local suffix_color = style.dim
  local name_color = not historical
    and path_tree.git_text_color(git_kind or fuzzy_searcher.git_kind_for_file(file)) or style.text
  local line_h = font:get_height()
  local name_y = y + math.max(0, math.floor((line_h - file_font:get_height()) / 2))
  local path_y = y + math.max(0, math.floor((line_h - path_font:get_height()) / 2))

  local cx = renderer.draw_text(font, prefix, x, y, prefix_color)
  local text_x = cx
  local right = x + width
  local available = math.max(0, right - cx)
  if available <= 0 then return cx end

  local name = basename(file)
  local dir = file:sub(1, math.max(0, #file - #name))
  local name_start = #dir + 1
  local name_spans = project_spans(spans, name_start, #file, 0)
  local project_prefix = nil
  local project_rest = dir
  if type(prefix_span) == "table" and prefix_span[1] == 1 and prefix_span[2] and prefix_span[2] <= #dir then
    project_prefix = dir:sub(prefix_span[1], prefix_span[2])
    project_rest = dir:sub(prefix_span[2] + 1)
  end
  local suffix_width = suffix ~= "" and font:get_width(suffix) or 0

  local name_width = file_font:get_width(name)
  if dir ~= "" then
    local scale = SCALE or 1
    local min_name_width = math.min(name_width, math.max(48 * scale, available * 0.55))
    local dir_width = name_width + suffix_width < available
      and available - name_width - suffix_width
      or math.max(0, available - min_name_width - suffix_width)
    if dir_width > path_font:get_width("...") then
      if project_prefix then
        local prefix_w = path_font:get_width(project_prefix)
        if prefix_w < dir_width then
          local prefix_spans = project_spans(spans, 1, #project_prefix, 0)
          cx = draw_highlighted_text(path_font, project_prefix, cx, path_y, prefix_w, project_path_prefix_color(root_role), prefix_spans)
          local rest_spans = project_spans(spans, #project_prefix + 1, #dir, 0)
          cx = draw_highlighted_text(path_font, project_rest, cx, path_y, math.max(0, dir_width - prefix_w), dir_color, rest_spans)
        else
          local dir_spans = project_spans(spans, 1, #dir, 0)
          cx = draw_highlighted_text(path_font, dir, cx, path_y, dir_width, dir_color, dir_spans)
        end
      else
        local dir_spans = project_spans(spans, 1, #dir, 0)
        cx = draw_highlighted_text(path_font, dir, cx, path_y, dir_width, dir_color, dir_spans)
      end
      available = math.max(0, right - cx)
    end
  end

  local name_available = suffix_width > 0 and math.max(0, available - suffix_width) or available
  cx = draw_highlighted_text(file_font, name, cx, name_y, name_available, name_color, name_spans)
  local suffix_x = cx
  if suffix ~= "" and cx < right then
    cx = renderer.draw_text(font, truncate_text(font, suffix, right - cx), cx, y, suffix_color)
  end
  return cx, suffix_x, text_x
end

grep_row_columns = function(width, ratio)
  local scale = SCALE or 1
  local gap = math.max(8 * scale, style.padding.x)
  local explicit_ratio = ratio ~= nil
  ratio = ratio or fuzzy_searcher.grep_path_column_width or 0.45
  local path_w = math.floor(width * ratio)
  if width > 260 * scale then
    path_w = common.clamp(path_w, 130 * scale, width - 120 * scale)
  else
    path_w = math.floor(width * (explicit_ratio and ratio or 0.5))
  end
  return path_w, gap, math.max(0, width - path_w - gap)
end

function fuzzy_searcher.line_result_location(result)
  if result.kind == "bookmark" then return "º ", ":" .. tostring(result.line) end
  local line = tonumber(result.line) or 1
  if result.kind == "navigation_place" then
    return result.current and "● " or "^ ", string.format(":%d:%d", line, result.col or 1)
  end
  return result.exact and "# " or "~# ",
    line <= 9999 and string.format(":%-4d", line) or ":" .. tostring(line)
end

local function draw_grep_result_row(
  font, result, x, y, width, collapse_file, collapsed_line_x,
  collapsed_context_x, edit_metadata_width
)
  local path_w, gap, text_w = grep_row_columns(width)
  local history = result.kind == "navigation_place" or result.kind == "bookmark"
  local symbol = result.enclosing_symbol
  local context_gap = math.max(8 * (SCALE or 1), style.padding.x * 2)
  local prefix, line_suffix = fuzzy_searcher.line_result_location(result)
  local filename_width = fuzzy_searcher.location_width(font, result, prefix, line_suffix)
  edit_metadata_width = tonumber(edit_metadata_width)
    or fuzzy_searcher.grep_edit_metadata_width(font)
  local content_width = math.max(0, path_w - edit_metadata_width)
  local show_metadata = filename_width <= content_width
  if not show_metadata then
    edit_metadata_width = 0
    content_width = path_w
  elseif not collapse_file and not history and not result.terminal then
    local metadata_parts = fuzzy_searcher.grep_edit_metadata_parts(result)
    fuzzy_searcher.draw_file_metadata(
      font, result, x, y, path_w, metadata_parts, nil, false
    )
  end
  -- Each row's symbol starts after its own location, so a wide row elsewhere in the list does not shrink it.
  local file_width = math.min(filename_width, content_width)
  local line_x
  line_x, file_width = fuzzy_searcher.draw_grouped_file_location(
    font, result, prefix, line_suffix, x, y, file_width, x + path_w,
    collapse_file, collapsed_line_x, nil, nil, false
  )
  local context_x = x + file_width + context_gap
  if collapse_file and collapsed_context_x then
    context_x = math.min(context_x, collapsed_context_x)
  end

  local right = x + content_width
  if symbol then
    local context_font = style.get_small_font(font)
    local symbol_icons = require "core.symbol_icons"
    local icon_width = symbol_icons.resolve_kind(symbol.kind or "symbol")
      and symbol_icons.size_for_row(font:get_height()) or 0
    local icon_gap = icon_width > 0 and math.max(3 * (SCALE or 1), style.padding.x / 3) or 0
    local max_context = math.max(0, right - context_x)
    local min_context = icon_width + icon_gap + context_font:get_width("…")
    if filename_width <= content_width and max_context >= min_context then
      fuzzy_searcher.draw_grep_symbol_context(
        font, symbol, context_x, y, max_context, font:get_height()
      )
    end
  end
  if text_w <= 0 then return line_x, context_x end
  local preview_font = style.get_small_font(font)
  local preview_y = y + math.max(0, math.floor((font:get_height() - preview_font:get_height()) / 2))
  local text_x = x + path_w + gap
  local text = tostring(result.text or "")
  local spans = history and result.content_spans or grep_content_spans(text, result, 0)
  local anchor = result.col or true
  local leading = #(text:match("^%s*") or "")
  if leading > 0 then
    text = text:sub(leading + 1)
    spans = project_spans(spans, leading + 1, leading + #text, 0)
    if type(anchor) == "number" then anchor = math.max(1, anchor - leading) end
  end
  fuzzy_searcher.set_copy_span(result, text_x,
    draw_highlighted_text(preview_font, text, text_x, preview_y, text_w, style.text, spans, nil, anchor))
  return line_x, context_x
end

fuzzy_searcher.SAME_FILE_SCORE_SLACK = 500

fuzzy_searcher.grep_order = {
  PATH_NONE = 0,
  PATH_LOOSE = 1,
  PATH_COMPACT = 2,
  PATH_CONTIGUOUS = 3,
  SAME_FILE_MAX_BURST = 6,
}

function fuzzy_searcher.grep_order.path_match_class(query, text, case_sensitive)
  query = trim_query(query)
  if query == "" then return fuzzy_searcher.grep_order.PATH_NONE end
  text = tostring(text or "")
  local match = fuzzy_native.match(text, query, {
    mode = "path", case_sensitive = case_sensitive,
  })
  if not match or match.match_class == "loose" then return fuzzy_searcher.grep_order.PATH_LOOSE end
  if match.match_class == "contiguous" then return fuzzy_searcher.grep_order.PATH_CONTIGUOUS end
  return fuzzy_searcher.grep_order.PATH_COMPACT
end

local function build_scope(base, line, max_count, case_sensitive)
  if base:sub(1, 1) == ">" then base = "" end
  local limit = max_count or 200
  local list = {}
  local meta = {
    by_path = {},
    has_more = false,
    indexing = fuzzy_searcher.files_indexing,
    query = base,
    limit = limit,
  }
  local function add_match(item, score)
    local text = type(item) == "table" and item.text or item
    if type(item) == "table" then adopt_native_file_match(item) end
    local abs = fullpath(item)
    local key = abs and common.path_compare_key(abs)
    if not key then return end
    local rank_penalty = fuzzy_searcher.file_rank_penalty(item)
    if rank_penalty == math.huge then return end
    list[#list+1] = abs
    meta.by_path[key] = {
      score = (tonumber(score) or 0) - rank_penalty,
      match_class = fuzzy_searcher.grep_order.path_match_class(base, text, case_sensitive),
      text = text,
    }
  end
  if native_file_index_ready() then
    local ok, matches = pcall(function()
      return fuzzy_searcher.files_fuzzy_index:search(base, {
        limit = line and math.max(limit * 10, 1000) or limit,
        spans = false,
        case_sensitive = case_sensitive,
      })
    end)
    if ok and matches then
      for _, match in ipairs(matches) do
        if not line or line_exists(match, line) then add_match(match, match.score) end
        if #list >= limit then break end
      end
      meta.has_more = matches.has_more == true
      meta.count = #list
      if meta.has_more then
        core.log_quiet("Fuzzy grep scope: query_len=%d limited to %d files", #tostring(base), #list)
      end
      return list, meta
    end
  end

  local matches = fuzzy_filter(get_files(), base, limit + 1, nil, case_sensitive)
  if #matches > limit then
    meta.has_more = true
    matches[#matches] = nil
  end
  for _, match in ipairs(matches) do
    local f = match.item
    if (not line) or line_exists(f, line) then add_match(f, match.score) end
  end
  meta.count = #list
  if meta.has_more then
    core.log_quiet("Fuzzy grep scope: query_len=%d limited to %d files", #tostring(base), #list)
  end
  return list, meta
end

function fuzzy_searcher.new_grep_scope_plan(base, line, case_sensitive)
  return {
    base = fuzzy_searcher.search.path_query(base),
    line = line,
    case_sensitive = case_sensitive,
    files = {},
    meta = nil,
    request_limit = 0,
    next_index = 1,
    searched = 0,
    complete = false,
  }
end

function fuzzy_searcher.next_grep_scope_batch(plan)
  while plan.next_index > #plan.files and not plan.complete do
    plan.request_limit = plan.request_limit == 0
      and 400
      or plan.request_limit * 2
    plan.files, plan.meta = build_scope(plan.base, plan.line, plan.request_limit, plan.case_sensitive)
    plan.complete = not (plan.meta and plan.meta.has_more)
  end

  if plan.next_index > #plan.files then return nil end

  local batch = {}
  while plan.next_index <= #plan.files and #batch < 400 do
    local path = plan.files[plan.next_index]
    batch[#batch+1] = path
    plan.next_index = plan.next_index + 1
  end
  return batch
end

function fuzzy_searcher.grep_argument_batches(paths)
  local batches, batch, argument_chars = {}, {}, 0
  for _, path in ipairs(paths or {}) do
    local path_chars = #tostring(path) + 3
    if #batch > 0 and argument_chars + path_chars > 7000 then
      batches[#batches+1] = batch
      batch, argument_chars = {}, 0
    end
    batch[#batch+1] = path
    argument_chars = argument_chars + path_chars
  end
  if #batch > 0 then batches[#batches+1] = batch end
  return batches
end

local everything = {
  state = "unknown",
  probe_generation = 0,
  search_generation = 0,
  -- A request failed. The next Fuzzy Searcher checks Everything again.
  retry = false,
  -- Not "localhost": Windows can resolve it to ::1 first, where Everything may not listen.
  -- SDL_net tries only the first address.
  host = os.getenv("EVERYTHING_HOST") or "127.0.0.1",
  port = os.getenv("EVERYTHING_PORT") or "5777",
}

local function everything_endpoint()
  return "http://" .. everything.host .. ":" .. everything.port .. "/"
end

local function probe_everything(view)
  if everything.state == "available" or everything.state == "unavailable" or everything.state == "probing" then return end
  everything.state = "probing"
  everything.probe_generation = everything.probe_generation + 1
  local gen = everything.probe_generation
  core.log_quiet("Fuzzy Everything: probing %s", everything_endpoint())
  http.get(everything_endpoint(), { json = "1", search = "", count = "1" }, {
    timeout = 1,
    on_done = function(ok, err)
      if gen ~= everything.probe_generation then return end
      everything.state = ok and "available" or "unavailable"
      everything.retry = not ok
      core.log_quiet("Fuzzy Everything: probe %s%s", ok and "available" or "unavailable", err and (" — " .. tostring(err)) or "")
      if view and active_view == view
          and (view:is_path_search() or view.include_ignored) then
        if view.query_modifiers and view.query_modifiers.active then view.force_refresh = true end
        view.dirty = true
        view:schedule_update(true)
      end
    end
  })
end

local function everything_full_path(item)
  local path = tostring(item.path or "")
  local name = item.name
  if name and name ~= "" then
    if path == "" then return common.normalize_path(name) end
    return common.normalize_path(path .. PATHSEP .. name)
  end
  return common.normalize_path(path)
end

local function everything_folder_search_query(query)
  query = trim_query(query)
  if query == "" then return query end
  if query:lower():find("folder:", 1, true) then return query end
  return "folder: " .. query
end

local path_search = {}

function path_search.everything_scope_term(scope)
  scope = trim_query(scope)
  if scope == "" then return nil end
  return 'ancestor:"' .. scope:gsub('"', '""') .. '"'
end

function path_search.everything_scoped_query(query, scope)
  local scope_term = path_search.everything_scope_term(scope)
  if not scope_term then return query end
  return trim_query(query) == "" and scope_term or (scope_term .. " " .. query)
end

local function everything_folder_search_params(query, count, offset, scope, case_sensitive)
  return {
    json = "1",
    search = everything_folder_search_query(path_search.everything_scoped_query(query, scope)),
    case = case_sensitive and "1" or "0",
    count = tostring(count),
    offset = tostring(offset or 0),
    path = "1",
    path_column = "1",
    size_column = "1",
    date_modified_column = "1",
    sort = "path",
    ascending = "1",
  }
end

local function everything_file_search_query(query)
  query = trim_query(query)
  if query == "" then return query end
  if query:lower():find("file:", 1, true) then return query end
  return "file: " .. query
end

local function everything_file_search_params(query, count, offset, scope, case_sensitive)
  return {
    json = "1",
    search = everything_file_search_query(path_search.everything_scoped_query(query, scope)),
    case = case_sensitive and "1" or "0",
    count = tostring(count),
    offset = tostring(offset or 0),
    path = "1",
    path_column = "1",
    size_column = "1",
    date_modified_column = "1",
    sort = "path",
    ascending = "1",
  }
end

local function everything_path_depth(path)
  path = tostring(path or "")
  local depth = 0
  for part in path:gmatch("[^/\\]+") do
    if part ~= "" then depth = depth + 1 end
  end
  return depth
end

local function sort_path_results(results)
  table.sort(results, function(a, b)
    local af = a and a.is_folder and 0 or 1
    local bf = b and b.is_folder and 0 or 1
    if af ~= bf then return af < bf end

    local as = a and tonumber(a.match_score)
    local bs = b and tonumber(b.match_score)
    if as and bs and as ~= bs then return as > bs end
    if as ~= nil and bs == nil then return true end
    if as == nil and bs ~= nil then return false end

    local ap = tostring((a and (a.path or a.label)) or "")
    local bp = tostring((b and (b.path or b.label)) or "")
    local ad, bd = everything_path_depth(ap), everything_path_depth(bp)
    if ad ~= bd then return ad < bd end

    local al, bl = ap:lower(), bp:lower()
    if al ~= bl then return al < bl end
    return ap < bp
  end)
end

function path_search.parent_path(path)
  path = tostring(path or "")
  local trimmed = path:gsub("[/\\]+$", "")
  if PLATFORM == "Windows" and trimmed:match("^%a:$") then
    return trimmed .. PATHSEP
  end
  local parent = trimmed:match("^(.*)[/\\][^/\\]+$")
  if PLATFORM == "Windows" and parent and parent:match("^%a:$") then
    parent = parent .. PATHSEP
  end
  return parent
end

function path_search.relative_to_scope(path, scope)
  if not path or not scope then return path end
  if common.path_equals(path, scope) then return "" end
  if not common.path_belongs_to(path, scope) then return path end
  local start = #scope + 1
  local separator = path:sub(start, start)
  if separator == "/" or separator == "\\" then start = start + 1 end
  return path:sub(start)
end

function path_search.external_path_parts(path)
  local ok, normalized = pcall(common.normalize_path, trim_query(path))
  if not ok or not normalized or not common.is_absolute_path(normalized) then return nil end

  local info = project_files.info(normalized)
  if info and info.type == "dir" then
    return { scope = normalized, query = "" }
  end
  if info and info.type == "file" then
    local scope = path_search.parent_path(normalized)
    return { scope = scope, query = common.basename(normalized), exact_file = normalized }
  end

  for index = #normalized, 1, -1 do
    if normalized:sub(index, index):match("%s") then
      local candidate = trim_query(normalized:sub(1, index - 1))
      local candidate_info = common.is_absolute_path(candidate) and project_files.info(candidate)
      if candidate_info and candidate_info.type == "dir" then
        return {
          scope = candidate,
          query = trim_query(normalized:sub(index + 1)),
          search_terms = true,
        }
      end
    end
  end

  local scope = path_search.parent_path(normalized)
  while scope and common.is_absolute_path(scope) do
    local scope_info = project_files.info(scope)
    if scope_info and scope_info.type == "dir" then
      return { scope = scope, query = path_search.relative_to_scope(normalized, scope) }
    end
    if scope_info then return { blocked = true, query = normalized } end
    local parent = path_search.parent_path(scope)
    if not parent or common.path_equals(parent, scope) then break end
    scope = parent
  end
  return { scope = nil, query = normalized }
end

function path_search.ignored_project_path_parts(query)
  local roots = project_paths.search_roots("files")
  if #roots ~= 1 then return nil end
  -- This search reads this PC's folders. A Project on a Machine searches its file list instead.
  if require("core.fs").on_machine(roots[1].path) then return nil end
  local root = common.normalize_path(roots[1].path)
  if not query:find("[/\\]") then
    if everything.state == "unavailable" then return nil end
    return {
      scope = root,
      query = query,
      external = false,
      project_scope = true,
    }
  end
  local ok, path = pcall(common.normalize_path, root .. PATHSEP .. query)
  if not ok or not path or not common.path_belongs_to(path, root) then return nil end
  local parts = path_search.external_path_parts(path)
  if not parts or parts.blocked or not parts.scope then return nil end
  parts.external = false
  parts.project_scope = true
  return parts
end

function path_search.plan(text, options)
  text = tostring(text or "")
  local mode, query = split_mode_prefix(text)
  if mode ~= "" and mode ~= "@" then return { external = false, query = query, mode = mode } end

  query = trim_query(query)
  local explicit = mode == "@"
  if not explicit then
    local project_path
    query, project_path = fuzzy_searcher.search.path_query(query)
    if project_path then
      return { external = false, query = query, project_path = true, mode = mode }
    end
  elseif query == "~" or query:match("^~[/\\]") then
    query = common.home_expand(query)
  end
  if not common.is_absolute_path(query) then
    if options and options.include_ignored and not explicit then
      local parts = path_search.ignored_project_path_parts(query)
      if parts then
        parts.mode = mode
        return parts
      end
    end
    return { external = explicit, explicit = explicit, query = query, mode = mode }
  end
  if path_search.off_machine(query) then return { off_machine = true, query = query, mode = mode } end

  local parts = path_search.external_path_parts(query) or { query = query }
  if not explicit and parts.scope then
    local prefix, project_path = fuzzy_searcher.search.path_query(parts.scope)
    if project_path then
      local project_query = trim_query(parts.query)
      if prefix ~= "" and project_query ~= "" then project_query = prefix .. " " .. project_query
      elseif prefix ~= "" then project_query = prefix end
      return { external = false, query = project_query, project_path = true, mode = mode }
    end
  end
  parts.external = true
  parts.explicit = explicit
  parts.mode = mode
  parts.input_path = query
  return parts
end

---True when a Project on a Machine cannot open the path. The Machine serves only its Projects, and this PC's file
---at that path is not the Machine's file.
path_search.OFF_MACHINE = "This path is not in a Project of this Machine"
function path_search.off_machine(path)
  local fs = require "core.fs"
  return fs.machine_file(path) and not fs.on_machine(path)
end

---The row that opens a folder of the Machine as a Project, or nil. The Machine adds the folder to its Projects first.
---That needs Full control and a Machine that knows `projects.add`.
function path_search.machine_folder_row(path)
  local client, machine_project = require("core.fs").machine, require("core.machine_project")
  local machine = machine_project.parse(machine_project.current)
  if not (client and machine and client.level == "full") then return nil end
  for _, feature in ipairs(client.features or {}) do
    if feature == "projects.add" then
      path = common.normalize_path(path)
      return { kind = "machine_folder", label = path, path = path, machine = machine, match_spans = {} }
    end
  end
end

-- The typed path's information comes from a worker. Each refresh asks for it, and a busy
-- disk must not stop typing. A known answer shows at once and is read again after a second.
path_search.direct_infos, path_search.direct_info_count = {}, 0
path_search.DIRECT_INFO_SECONDS = 1

function path_search.same_info(a, b)
  if not a or not b then return a == b end
  return a.type == b.type and a.size == b.size and a.modified == b.modified
end

---Return the path's information and true when it is known. A path that does not exist has none.
---With `wait`, read an unknown path here. Enter after typing a path must open that path.
function path_search.direct_info(path, wait)
  if require("core.fs").on_machine(path) then return project_files.info(path), true end
  local key = common.path_compare_key(path) or path
  local entry = path_search.direct_infos[key]
  local known = entry ~= nil and entry.checked_at ~= nil
  if not entry then
    -- Typing makes one path for each character. Keep only recent ones.
    if path_search.direct_info_count >= 256 then
      path_search.direct_infos, path_search.direct_info_count = {}, 0
    end
    entry = {}
    path_search.direct_infos[key] = entry
    path_search.direct_info_count = path_search.direct_info_count + 1
  end
  if wait and not known then
    entry.info, entry.checked_at = project_files.info(path), system.get_time()
    return entry.info, true
  end
  if entry.job or (known and system.get_time() - entry.checked_at < path_search.DIRECT_INFO_SECONDS) then
    return entry.info, known
  end
  local function finish(info, failed)
    if path_search.direct_infos[key] ~= entry then return end
    entry.job = nil
    local changed = not entry.checked_at or (not failed and not path_search.same_info(entry.info, info))
    if not failed then entry.info = info end
    entry.checked_at = system.get_time()
    if changed and active_view and not active_view.closed then
      active_view.dirty = true
      active_view:schedule_update(true)
    end
  end
  entry.job = require("core.worker_pool").system():submit {
    kind = "file_info", priority = "interactive", payload = { paths = { path } },
    on_result = function(message) finish(message.payload.infos[1] or nil) end,
    on_error = function(message)
      core.log_quiet("Fuzzy Path Search: path information failed path_len=%d error=%s", #path, tostring(message.error))
      finish(nil, true)
    end,
  }
  if not entry.job then
    entry.info, entry.checked_at = project_files.info(path), system.get_time()
    return entry.info, true
  end
  return entry.info, known
end

---Forget a path's information after a change, such as its creation.
function path_search.forget_direct_info(path)
  local key = path and common.path_compare_key(path)
  if key then path_search.direct_infos[key] = nil end
end

---Return the result for a typed path, or nil and true while its information is read. While it is read, the third
---value is the Create Path Result that the path gets when it does not exist.
function path_search.direct_result(text, line, col, case_sensitive, wait)
  local mode, query = split_mode_prefix(tostring(text or ""))
  if mode ~= "" and mode ~= "@" then return nil end
  query = common.sanitize_prompt_path(query)
  if query == "" then return nil end

  local trailing_separator = query:match("[/\\]$") ~= nil
  local home_relative = query == "~" or query:match("^~[/\\]") ~= nil
  local expanded = home_relative and common.home_expand(query) or query
  local absolute = common.is_absolute_path(expanded)
  local explicit = absolute or home_relative
    or query:match("^%.[/\\]") ~= nil
    or query:match("^%.%.[/\\]") ~= nil
    or query:find("[/\\]", 1) ~= nil
  local ok, path = pcall(common.normalize_path,
    absolute and expanded or (project_dir() .. PATHSEP .. expanded))
  if not ok or not path or path_search.off_machine(path) then return nil end

  local info, known = path_search.direct_info(path, wait)
  if info then
    ensure_recent_project_times()
    local sidebar
    if info.type == "dir" then
      for _, project in ipairs(fuzzy_searcher.projects.list(get_recent_projects(), recent_project_times)) do
        if common.path_equals(project.path, path) then sidebar = project; break end
      end
    end
    local recent = sidebar ~= nil
    local label = common.home_encode(path)
    local score, spans = fuzzy_match(query, label, case_sensitive)
    return {
      kind = recent and "project" or "path",
      label = label,
      path = path,
      abs_path = path,
      file = info.type == "file" and path or nil,
      project = info.type == "dir" and path or nil,
      is_folder = info.type == "dir",
      exact_path = true,
      path_search = recent or nil,
      sidebar = sidebar,
      query = query,
      line = line,
      col = col,
      match_score = score,
      match_spans = spans or {},
      size_label = info.type == "file" and format_size(info.size) or "",
      modified_label = info.modified and compact_age(info.modified) or "",
    }
  end

  if not explicit and mode ~= "" then return nil, not known end
  local create = {
    kind = "create_path",
    label = common.home_encode(path),
    path = path,
    abs_path = path,
    is_folder = trailing_separator,
    create_path = true,
    create_type = trailing_separator and "folder" or "file",
    query = query,
    line = line,
    match_spans = {},
    size_label = "",
    modified_label = "",
  }
  -- Offer to create the path only after its read shows that it does not exist.
  if not known then return nil, true, create end
  local parts = path_search.external_path_parts(path)
  if not parts or parts.blocked or parts.search_terms or not parts.scope then return nil end
  return create
end

function path_search.prepend_direct(results, direct)
  if not direct then return results end
  local direct_key = common.path_compare_key(direct.abs_path or direct.path)
  local filtered = {}
  for _, result in ipairs(results or {}) do
    local key = common.path_compare_key(result.abs_path or result.path or result.project or result.file)
    if result.header or not direct_key or key ~= direct_key then filtered[#filtered+1] = result end
  end
  local cleaned = { direct }
  for index, result in ipairs(filtered) do
    if not result.header or (filtered[index + 1] and not filtered[index + 1].header) then
      cleaned[#cleaned+1] = result
    end
  end
  return cleaned
end

function path_search.creation_error_label(err)
  local text = tostring(err or ""):lower()
  if text:find("permission", 1, true) or text:find("access is denied", 1, true) then
    return "permission denied"
  end
  if text:find("not a directory", 1, true) or text:find("not a folder", 1, true) then
    return "a parent is not a folder"
  end
  if text:find("no such", 1, true) or text:find("cannot find", 1, true) then
    return "a parent path is unavailable"
  end
  return "filesystem operation failed"
end

local function everything_result_from_item(item, query, case_sensitive)
  local path = everything_full_path(item)
  if not path or path == "" then return nil end
  local is_folder = item.type == "folder"
  local modified_time = filetime_to_time(item.date_modified)
  local score, spans = fuzzy_match(query or "", path, case_sensitive)
  return {
    kind = "path",
    label = path,
    path = path,
    file = is_folder and nil or path,
    project = is_folder and path or nil,
    is_folder = is_folder,
    query = query,
    match_score = score,
    match_spans = spans or {},
    size_label = is_folder and "" or format_size(item.size),
    modified_label = modified_time and compact_age(modified_time) or "",
  }
end

function FSView:new(prefix, opts)
  opts = opts or {}
  if everything.retry then everything.state, everything.retry = "unknown", false end
  FSView.super.new(self, nil, true) -- floating widget; widget lib owns RootPanel routing
  file_context.exclude_content_view(self)
  self.type_name = "plugins.fuzzy_searcher"
  self.name = "Fuzzy Searcher"
  -- The card draws the background.
  self.render_background = false
  self.border.width = 0
  self.results = {}
  self.selected = 1
  self.viewport_offset = 1
  self.list_scroll = { y = 0 }
  self.manual_list_scroll = false
  self.marked_result_keys = {}
  self.marked_results_snapshot = nil
  self.range_anchor = nil
  self.loaded_limit = nil
  self.has_more = false
  self.current_query_key = nil
  self.force_refresh = false
  self.pending_select_index = nil
  self.status = ""
  self.last_files_generation = -1
  self.last_files_scope_generation = -1
  self.dirty = true
  self.scrollable = false
  self.hovered_result = nil
  local RowHighlight = require "core.row_highlight"
  self.selection_highlight = RowHighlight(RowHighlight.selection)
  self.hover_highlight = RowHighlight(RowHighlight.hover)
  self.pressed_result = nil
  self.pressed_clicks = 0
  self.forward_mouse_to_child = false
  self.preview_view = nil
  self.preview_key = nil
  self.preview_target_line = nil
  self.preview_highlight_key = nil
  self.preview_blocked = nil
  self.preview_mouse_pressed = false
  self.everything_folder_results = {}
  self.everything_file_results = {}
  self.everything_folder_total = 0
  self.everything_file_total = 0
  self.everything_folder_offset = 0
  self.everything_file_offset = 0
  self.everything_folder_has_more = false
  self.everything_file_has_more = false
  self.everything_loading = false
  self.path_search_query_key = nil
  self.everything_status = ""
  self.static_mode = opts.static == true
  self.static_results = opts.results or {}
  self.static_status = opts.status or ""
  self.file_picker = opts.file_picker
  self.loading_feedback_generation = 0
  self.loading_feedback_pending = false
  self.loading_feedback_status = nil
  self.everything_loading_feedback_generation = 0
  self.everything_loading_pending = false
  self.everything_loading_status = nil
  self.include_ignored = false
  self.case_sensitive = opts.case_sensitive == true
  self.open_transition_requested_at = system.get_time()
  self.open_transition_ready_at = nil
  self.open_transition_complete = false
  self.open_transition_started_logged = false
  self.open_transition_wait_logged = false

  local source_view = opts.source_view or core.active_view
  local source_buffer = source_view and source_view.buffer
  local source_target = file_context.view_path_target(source_view)
  local source_selection_line, source_selection_col
  if source_buffer and source_buffer.get_selection then
    local function get_selection() return source_buffer:get_selection(false) end
    if source_view.with_selection_state then
      source_selection_line, source_selection_col = source_view:with_selection_state(get_selection)
    else
      source_selection_line, source_selection_col = get_selection()
    end
  end
  self.source_view = file_context.current_content_view(source_view) or source_view
  self.source_pane = opts.source_pane or panes.pane_for_view(source_view) or panes.active()
  self.source_buffer = source_buffer
  self.source_file_path = source_target and source_target.path
  self.source_context_path = file_context.view_context_path(source_view)
  self.source_file_line = source_target and source_target.line
    or source_selection_line
    or 1
  self.source_file_col = source_selection_col or 1
  self.palette_commands = {}
  self.palette_command_set = {}
  for _, name in ipairs(command.get_all_valid()) do
    local metadata = command.get_metadata(name)
    if metadata and metadata.palette == true then
      self.palette_commands[#self.palette_commands + 1] = name
      self.palette_command_set[name] = true
    end
  end
  table.sort(self.palette_commands)

  self.input = TextBox(self, prefix or "", "")
  -- The picker query is a single-line field.  TextView defaults to the global
  -- editor wrapping setting, which can otherwise make long queries wrap in
  -- the input widget instead of scrolling horizontally.
  self.input.textview:set_wrapping_enabled(false)
  local default_input_draw_line_text = self.input.textview.draw_line_text
  function self.input.textview:draw_line_text(line, x, y)
    local text = self.buffer.lines[line] or ""
    local parsed = fuzzy_searcher.modifiers.parse(text)
    local picker = self.subparent.parent
    if self.subparent.password or picker.file_picker or picker.static_mode then
      return default_input_draw_line_text(self, line, x, y)
    end
    local spans = {}
    for _, token in ipairs(parsed.tokens) do
      if token.valid or token.error then
        spans[#spans + 1] = { token.first, token.last,
          token.error and style.error or style.fuzzy_searcher_modifier }
      end
    end
    if parsed.marker_first then
      spans[#spans + 1] = { parsed.marker_first, parsed.marker_last, style.dim }
    end
    if #spans == 0 then return default_input_draw_line_text(self, line, x, y) end
    table.sort(spans, function(a, b) return a[1] < b[1] end)
    local font = self:get_font()
    local ty = y + self:get_line_text_y_offset()
    local normal_color = style.syntax["normal"] or style.text
    local cx, first = x, 1
    for _, span in ipairs(spans) do
      cx = renderer.draw_text(font, text:sub(first, span[1] - 1), cx, ty, normal_color)
      cx = renderer.draw_text(font, text:sub(span[1], span[2]), cx, ty, span[3])
      first = span[2] + 1
    end
    renderer.draw_text(font, text:sub(first), cx, ty, normal_color)
    return self:get_line_height()
  end
  local cursor_col = #(prefix or "") + 1
  -- When prefix is a grep mode quoted-exact query (e.g. #"text"),
  -- place the cursor before the closing quote so the user can extend the query.
  if (prefix or ""):match('^#".*"$') then cursor_col = cursor_col - 1 end
  self.input.textview.buffer:set_selection(1, cursor_col, 1, cursor_col)
  -- The query sits on the card, without a box of its own.
  self.input.border.width = 0
  self.input.render_background = false
  self.input.textview.draw_background = function() end
  file_context.exclude_content_view(self.input)
  file_context.exclude_content_view(self.input.textview)
  self.input.on_change = function(_, text)
    if self.static_mode then return end
    if self._applying_prompt_history then return end
    self._prompt_history_session = nil
    self.dirty = true
    self:refresh(text)
    self:schedule_update(true)
  end

  if self.static_mode then
    self.input.textview.buffer.readonly = true
  end

  if not self.static_mode and not self.file_picker and prompt_uses_file_index(prefix) then
    fuzzy_searcher.refresh_file_index_for_picker_open()
  end
  self:show()
  core.root_panel:push_modal_input(self, { label = "fuzzy-searcher" })
  core.root_panel:show_app_overlay(self, "fuzzy_searcher_overlay_background", {
    transition_name = "fuzzy_searcher",
  })
  self:layout()
  ensure_input_focus(self)
  fuzzy_focus_log("open", self, "prefix_len=" .. tostring(#tostring(prefix or "")))
  self:start_restore()
  self:refresh(self.input:get_text())
end

function FSView:layout()
  -- The picker spans the whole window. In a hosted shell, it shows above the Sidebar.
  local rx, ry, rw, rh = core.root_panel:backdrop_rect()
  local width_ratio = fuzzy_searcher.width or 0.90
  local reduce_at = fuzzy_searcher.side_padding_reduce_width * SCALE
  local min_width = fuzzy_searcher.min_width * SCALE
  local min_side_padding = fuzzy_searcher.min_side_padding or style.padding.x
  local normal_side_padding = rw * (1 - width_ratio) / 2
  local side_padding = normal_side_padding
  if rw < reduce_at and reduce_at > min_width then
    local reduce_at_padding = reduce_at * (1 - width_ratio) / 2
    local t = common.clamp((rw - min_width) / (reduce_at - min_width), 0, 1)
    side_padding = min_side_padding + (reduce_at_padding - min_side_padding) * t
  end
  side_padding = common.clamp(side_padding, 0, math.max(0, rw / 2 - 1))
  local w = math.max(1, rw - side_padding * 2)
  local h = math.min(rh, math.max(rh * fuzzy_searcher.height, fuzzy_searcher.min_height * SCALE))
  local x = rx + (rw - w) / 2
  local y = ry + (rh - h) / 2
  self:set_size(w, h)
  self:set_position(x, y)
  -- The query text starts at the same x as the result text, after the chip of the Project that the picker
  -- searches. The status takes the right end of its row.
  local pad = style.padding.x
  local project = self:chip_project()
  local chip_w = project and fuzzy_searcher.projects.query_chip_width(project, self.size.x * 0.25) + pad or 0
  local input_x = pad + chip_w - style.padding.x / 2
  local status_w = self:status_layout(style.view_text_font, self.size.x * 0.45).width
  self.input:set_position(input_x, fuzzy_searcher.card_inset())
  self.input:set_size(math.max(0, self.size.x - input_x - pad - (status_w > 0 and status_w + pad or 0)))
end

-- This Project, which the picker searches, or nil for Path Search, which searches beyond it, and for a picker with
-- its own list.
function FSView:chip_project()
  if self.static_mode or self.file_picker or self:is_path_search() then return nil end
  return fuzzy_searcher.projects.current()
end

function FSView:is_command_mode()
  if self.static_mode then return false end
  local text = self.input and self.input:get_text() or ""
  return text:sub(1, 1) == ">"
end

function FSView:is_path_search()
  if self.static_mode then return false end
  if self.file_picker then return true end
  if self.path_search_active ~= nil then return self.path_search_active end
  local text = self.input and self.input:get_text() or ""
  local mode, query = split_mode_prefix(text)
  if mode == "@" then return true end
  return mode == "" and common.is_absolute_path(trim_query(query))
    and not project_paths.resolve(trim_query(query))
end

function FSView:is_deep_code_mode()
  if self.static_mode then
    local r = self:selected_result()
    return r and (r.kind == "grep" or r.kind == "symbol")
  end
  local mode = fuzzy_searcher.prompt_mode(self.input and self.input:get_text() or "")
  return mode == "#" or mode == "$" or mode == "$$" or mode == "^" or mode == "º"
end

function FSView:is_navigation_history_mode()
  return not self.static_mode and not self.file_picker
    and fuzzy_searcher.prompt_mode(self.input and self.input:get_text() or "") == "^"
end

function FSView:is_bookmark_mode()
  return not self.static_mode and not self.file_picker
    and fuzzy_searcher.prompt_mode(self.input and self.input:get_text() or "") == "º"
end

function FSView:is_full_width_mode()
  return self:is_command_mode()
end

function FSView:uses_vertical_preview(width)
  if self:is_full_width_mode() then return false end
  if self:is_deep_code_mode() then return true end
  -- Below the popup's normal minimum width, a horizontal preview leaves both
  -- the result list and the preview too narrow to be useful.
  return width < fuzzy_searcher.min_width * SCALE
end

function FSView:list_metrics(font)
  font = font or style.code_font
  local pad = style.padding.x
  local row_padding = style.fuzzy_searcher_result_row_padding
  local lh = math.max(font:get_height(), style.view_text_font:get_height()) + row_padding * 2
  local inset = fuzzy_searcher.card_inset()
  local x, y = self.position.x, self.position.y
  local w, h = self.size.x, self.size.y
  -- The query row, then a divider, then the results.
  local divider_y = y + self.input.size.y + inset * 2
  local top = divider_y + inset
  local vertical_preview = self:uses_vertical_preview(w)
  local list_w = (self:is_full_width_mode() or vertical_preview) and w
    or math.floor(w * (1 - fuzzy_searcher.preview_width))
  local available_h = math.max(0, y + h - inset - top)
  local result_rows = math.max(1, math.floor(available_h / lh))
  if vertical_preview then
    local share = fuzzy_searcher.deep_code_results_height or 0.42
    result_rows = math.max(5, math.floor(available_h * share / lh))
  end
  local list_h = vertical_preview and result_rows * lh or available_h
  return {
    x = x, y = y, w = w, h = h, top = top, divider_y = divider_y, list_w = list_w, list_h = list_h,
    vertical_preview = vertical_preview,
    lh = lh, row_padding = row_padding, total_rows = result_rows, result_rows = result_rows,
    results_top = top,
    results_bottom = top + result_rows * lh,
  }
end

---The thin scroll indicator at the right end of the results: its track and thumb.
---Returns nil when every result fits.
function FSView:list_scroll_track(m)
  local total = #self.results + (self:can_load_more() and m.result_rows or 0)
  if total <= m.result_rows then return nil end
  local width = math.max(2, common.round(3 * SCALE))
  local x = m.x + m.list_w - fuzzy_searcher.card_inset() - width - common.round(3 * SCALE)
  local y, h = m.top + 2 * SCALE, m.result_rows * m.lh - 4 * SCALE
  local thumb_h = math.max(math.min(h, 24 * SCALE), h * m.result_rows / total)
  local scrolled = common.clamp(self.list_scroll.y / ((total - m.result_rows) * m.lh), 0, 1)
  return { x = x, y = y, w = width, h = h, thumb_y = y + (h - thumb_h) * scrolled, thumb_h = thumb_h }
end

function FSView:reset_pagination()
  self.loaded_limit = self:list_metrics().result_rows
  self.load_ahead_count = nil
  self.selected = 1
  self.viewport_offset = 1
  self.list_scroll.y = 0
  self.list_scroll.move_data_y = nil
  self.manual_list_scroll = false
  self.marked_result_keys = {}
  self.marked_results_snapshot = nil
  self.range_anchor = nil
  self.pending_select_index = nil
  self.create_path_chosen = nil
  self:skip_create_path_row()
end

-- The Create Path Result at the top is not a default selection, so Enter does not create a file by accident. A
-- default selection on it moves to the next row, if one exists. A user move onto it selects it.
function FSView:skip_create_path_row()
  local result = self.results[self.selected]
  if self.create_path_chosen or not (result and result.create_path) then return end
  for index = self.selected + 1, #self.results do
    if not self.results[index].header then self.selected = index return end
  end
end

function FSView:remember_create_path_choice()
  local result = self.results[self.selected]
  self.create_path_chosen = result and result.create_path or nil
end

function FSView:cancel_deferred_loading_feedback()
  self.loading_feedback_generation = (self.loading_feedback_generation or 0) + 1
  self.loading_feedback_pending = false
  self.loading_feedback_status = nil
end

function FSView:defer_loading_feedback(status)
  self.loading_feedback_generation = (self.loading_feedback_generation or 0) + 1
  local gen = self.loading_feedback_generation
  self.loading_feedback_pending = true
  self.loading_feedback_status = status
  self.has_more = false

  core.add_thread(function()
    local delay = fuzzy_searcher.loading_feedback_delay or 0.20
    local deadline = system.get_time() + math.max(0, delay)
    while system.get_time() < deadline do
      if gen ~= self.loading_feedback_generation or active_view ~= self then return end
      coroutine.yield(math.min(0.02, math.max(0, deadline - system.get_time())))
    end
    if gen ~= self.loading_feedback_generation or active_view ~= self then return end

    self.loading_feedback_pending = false
    self.status = self.loading_feedback_status or status or self.status
    self.loading_feedback_status = nil
    self:schedule_update(true)
  end)
end

function FSView:set_pending_status(status)
  if self.loading_feedback_pending then
    self.loading_feedback_status = status
  else
    self.status = status
    self:schedule_update(true)
  end
end

function FSView:cancel_deferred_everything_loading()
  self.everything_loading_feedback_generation = (self.everything_loading_feedback_generation or 0) + 1
  self.everything_loading_pending = false
  self.everything_loading_status = nil
end

function FSView:defer_everything_loading(status)
  self.everything_loading_feedback_generation = (self.everything_loading_feedback_generation or 0) + 1
  local gen = self.everything_loading_feedback_generation
  self.everything_loading_pending = true
  self.everything_loading_status = status

  core.add_thread(function()
    local delay = fuzzy_searcher.loading_feedback_delay or 0.20
    local deadline = system.get_time() + math.max(0, delay)
    while system.get_time() < deadline do
      if gen ~= self.everything_loading_feedback_generation or active_view ~= self then return end
      coroutine.yield(math.min(0.02, math.max(0, deadline - system.get_time())))
    end
    if gen ~= self.everything_loading_feedback_generation or active_view ~= self then return end
    self.everything_loading_pending = false
    self.everything_loading = true
    self.everything_status = self.everything_loading_status or status or self.everything_status
    self.everything_loading_status = nil
    self.dirty = true
    self:schedule_update(true)
  end)
end

function FSView:max_result_limit()
  local rows = self:list_metrics().result_rows
  return math.max(rows, fuzzy_searcher.max_result_limit or fuzzy_searcher.result_limit or rows)
end

function FSView:result_limit()
  local rows = self:list_metrics().result_rows
  self.loaded_limit = common.clamp(self.loaded_limit or rows, rows, self:max_result_limit())
  return self.loaded_limit
end

function FSView:can_load_more()
  return self.has_more and self:result_limit() < self:max_result_limit() and not self:holds_saved_screen()
end

function FSView:load_more(select_next)
  if not self:can_load_more() then return false end
  local current = self:result_limit()
  local rows = self:list_metrics().result_rows
  if select_next then self.pending_select_index = current + 1 end
  self.loaded_limit = common.clamp(current + rows, rows, self:max_result_limit())
  self.loading_more = true
  self.force_refresh = true
  self.dirty = true
  self:refresh(self.input:get_text())
  return true
end

function FSView:result_selection_key(result)
  if not result then return nil end
  local path = result.abs_path or result.file and fullpath(result)
    or result.buffer and (result.buffer.abs_filename or tostring(result.buffer))
    or result.path and fullpath(result) or ""
  return table.concat({
    tostring(result.kind or ""), tostring(path), tostring(result.repo or ""),
    tostring(result.revision or ""), tostring(result.revision_path or ""),
    tostring(result.line or ""), tostring(result.col or ""),
    tostring(result.label or ""), tostring(result.text or ""),
  }, "\0")
end

function FSView:can_mark_result(index)
  local result = self.results[index]
  return not self.file_picker and result and not result.header
    and (result.file or result.buffer and result.line) and not result.is_folder and not result.terminal
    and result.kind ~= "create_path" and result.kind ~= "navigation_place"
    and result.kind ~= "bookmark"
end

function FSView:get_selected_result_indices()
  local indices = {}
  local first = self.range_anchor and math.min(self.range_anchor, self.selected)
  local last = self.range_anchor and math.max(self.range_anchor, self.selected)
  for index, result in ipairs(self.results) do
    if self:can_mark_result(index) and (index == self.selected
      or self.marked_result_keys[self:result_selection_key(result)]
      or first and index >= first and index <= last) then
      indices[#indices + 1] = index
    end
  end
  return indices
end

function FSView:prune_result_marks()
  if not next(self.marked_result_keys) then return end
  local present = {}
  for index, result in ipairs(self.results) do
    if self:can_mark_result(index) then present[self:result_selection_key(result)] = true end
  end
  for key in pairs(self.marked_result_keys) do
    if not present[key] then self.marked_result_keys[key] = nil end
  end
end

function FSView:ensure_selection_visible(force)
  if #self.results == 0 then self.selected, self.viewport_offset = 1, 1; return end
  local rows = self:list_metrics().result_rows
  self.viewport_offset = common.clamp(self.viewport_offset or 1, 1, math.max(1, #self.results - rows + 1))
  if force then self.manual_list_scroll = false end
  if not self.manual_list_scroll then
    if self.selected < self.viewport_offset then
      self.viewport_offset = self.selected
    elseif self.selected > self.viewport_offset + rows - 1 then
      self.viewport_offset = self.selected - rows + 1
    end
  end
  self.viewport_offset = common.clamp(self.viewport_offset, 1, math.max(1, #self.results - rows + 1))
end

function FSView:displayed_list_offset(metrics)
  metrics = metrics or self:list_metrics()
  local pixels = common.clamp(self.list_scroll.y, 0,
    math.max(0, #self.results - metrics.result_rows) * metrics.lh)
  local row = math.floor(pixels / metrics.lh)
  return row + 1, pixels - row * metrics.lh
end

-- Loads the next page when `last_row` is within one screen of the end, so scrolling does not stop at the end of a
-- page. One page loads at a time.
function FSView:load_ahead(last_row)
  if last_row <= #self.results - self:list_metrics().result_rows then return end
  if self.load_ahead_count == #self.results or not self:can_load_more() then return end
  self.load_ahead_count = #self.results
  self:load_more(false)
end

function FSView:scroll_results(delta)
  delta = delta < 0 and -math.floor(-delta + 0.5) or math.floor(delta + 0.5)
  if #self.results == 0 or delta == 0 then return end
  local rows = self:list_metrics().result_rows
  self.manual_list_scroll = true
  self:end_restore_for_move()
  if delta > 0 then self:load_ahead(self.viewport_offset + rows - 1 + delta) end
  self.viewport_offset = common.clamp(self.viewport_offset + delta, 1,
    math.max(1, #self.results - rows + 1))
  self:follow_move_in_saved_screen()
  self:schedule_update(true)
end

function FSView:select_delta(delta, extend)
  if #self.results == 0 then self.selected = 1; self.viewport_offset = 1; return end
  self:end_restore_for_move()
  if delta > 0 and self.selected >= #self.results and self.has_more then
    if self:load_more(true) then return end
  end
  local previous = self.selected
  -- Skip headers in the direction of the move, or else back from the end of the list.
  local step = delta > 0 and 1 or -1
  local target = common.clamp(previous + delta, 1, #self.results)
  local i = target
  while self.results[i] and self.results[i].header do i = i + step end
  if not self.results[i] then
    i = target
    while self.results[i] and self.results[i].header do i = i - step end
  end
  if not self.results[i] then i = previous end
  self.selected = i
  if extend and self:can_mark_result(i) then
    self.range_anchor = self.range_anchor or previous
  else
    self.range_anchor = nil
  end
  self:ensure_selection_visible(true)
  self:follow_move_in_saved_screen()
  self:remember_create_path_choice()
  if delta > 0 then self:load_ahead(self.selected) end
end

-- Moves the selection one screen, less one row, so the last row stays on the screen.
function FSView:select_page(direction)
  self:select_delta(direction * math.max(1, self:list_metrics().result_rows - 1))
end

-- Selects the last row. Loads all pages first.
function FSView:select_last()
  while self:load_more(false) do end
  self:select_delta(#self.results)
end

-- The Saved Screen of each browsed query, newest first: its rows down to the bottom of the screen and its selected
-- row. The picker opens a query on its Saved Screen, also from the prompt history.
fuzzy_searcher.saved_screens = {}
local SAVED_SCREEN_LIMIT = 50

-- The status of each running search ends with "…".
function FSView:search_running()
  local status = self.status or ""
  return self.loading_feedback_pending or self.loading_more or status:sub(-#"…") == "…"
end

function FSView:save_screen()
  if self.static_mode or self.file_picker or not self.input then return end
  -- The rows of a running search can belong to the previous query.
  if self:search_running() and not self:holds_saved_screen() then return end
  local text = self.input:get_text()
  local screens = fuzzy_searcher.saved_screens
  for index = #screens, 1, -1 do
    if screens[index].text == text then table.remove(screens, index) end
  end
  local _, query = split_mode_prefix(text)
  local result = self:selected_result()
  -- An empty File Search keeps its first row, which is usually the previous file.
  if not result or query == "" then return end
  local rows = {}
  for index = 1, math.min(#self.results, self.viewport_offset + self:list_metrics().result_rows - 1) do
    rows[index] = self.results[index]
  end
  table.insert(screens, 1, {
    text = text, rows = rows, selected = self.selected, viewport_offset = self.viewport_offset,
    limit = self:result_limit(),
  })
  screens[SAVED_SCREEN_LIMIT + 1] = nil
end

-- Starts to restore the Saved Screen of the query, if it has one.
function FSView:start_restore()
  self.restore = nil
  if self.static_mode or self.file_picker or not self.input then return end
  local text = self.input:get_text()
  for _, screen in ipairs(fuzzy_searcher.saved_screens) do
    if screen.text == text then
      self.restore = {
        text = text, screen = screen, key = self:result_selection_key(screen.rows[screen.selected]),
        screen_row = screen.selected - screen.viewport_offset,
      }
      return
    end
  end
end

-- True while the list shows the Saved Screen. A search then keeps its rows until it ends, so the screen does not move.
function FSView:holds_saved_screen()
  return self.restore ~= nil and self.results == self.restore.screen.rows
end

-- A move during the restore selects the new row when the search ends. A move after the Saved Screen ends the restore.
function FSView:end_restore_for_move()
  if not self:holds_saved_screen() then self.restore = nil end
end

function FSView:follow_move_in_saved_screen()
  local restore = self.restore
  if not restore then return end
  restore.key = self:result_selection_key(self.results[self.selected])
  restore.screen_row = self.selected - self.viewport_offset
end

-- Shows the Saved Screen in place of the rows of the previous query.
function FSView:show_saved_screen()
  local screen = self.restore.screen
  self.results = screen.rows
  self.has_more = false
  self.hovered_result = nil
  self.selected, self.viewport_offset = screen.selected, screen.viewport_offset
  self.list_scroll.y = (self.viewport_offset - 1) * self:list_metrics().lh
  self.list_scroll.move_data_y = nil
  self.loaded_limit = screen.limit
  core.log_quiet("Fuzzy Searcher: showing the Saved Screen of %q until its search ends", self.restore.text)
end

-- When the search ends, selects the saved row again at its place on the screen. Loads pages up to the saved page
-- count. Ends when the row shows, when the user moves the selection or changes the query, or when the search ends
-- without the row.
function FSView:restore_position()
  local restore = self.restore
  if not restore or self:holds_saved_screen() then return end
  local metrics = self:list_metrics()
  for index, result in ipairs(self.results) do
    if not result.header and self:result_selection_key(result) == restore.key then
      self.restore = nil
      self.selected, self.selection_moved = index, true
      self.viewport_offset = common.clamp(index - restore.screen_row, 1,
        math.max(1, #self.results - metrics.result_rows + 1))
      self:ensure_selection_visible(true)
      self.list_scroll.y = (self.viewport_offset - 1) * metrics.lh
      core.log_quiet("Fuzzy Searcher: restored row %d at screen row %d", index, index - self.viewport_offset)
      return
    end
  end
  if self:search_running() then return end
  if self:result_limit() < restore.screen.limit and self:load_more(false) then return end
  core.log_quiet("Fuzzy Searcher: the saved row is not in the results of %q", restore.text)
  self.restore = nil
end

function FSView:select_result(index, extend, toggle)
  if not self.results[index] or self.results[index].header then return false end
  self:end_restore_for_move()
  local previous = self.selected
  self.selection_moved = true
  if toggle and self:can_mark_result(index) then
    local previous_key = self:can_mark_result(previous) and self:result_selection_key(self.results[previous])
    local key = self:result_selection_key(self.results[index])
    if previous_key and previous ~= index then self.marked_result_keys[previous_key] = true end
    self.marked_result_keys[key] = not self.marked_result_keys[key] or nil
    self.range_anchor = nil
  elseif extend and self:can_mark_result(index) then
    self.range_anchor = self.range_anchor or previous
  else
    self.marked_result_keys = {}
    self.range_anchor = nil
  end
  self.selected = index
  self:ensure_selection_visible(true)
  self:follow_move_in_saved_screen()
  self:remember_create_path_choice()
  self:schedule_update(true)
  return true
end

function FSView:toggle_result_marks()
  if not self:can_mark_result(self.selected) then return false end
  local indices = self:get_selected_result_indices()
  local all_marked = #indices > 0
  for _, index in ipairs(indices) do
    all_marked = all_marked and self.marked_result_keys[self:result_selection_key(self.results[index])]
  end
  for _, index in ipairs(indices) do
    self.marked_result_keys[self:result_selection_key(self.results[index])] = not all_marked or nil
  end
  self.range_anchor = nil
  self:schedule_update(true)
  return true
end

function FSView:selected_result()
  local r = self.results[self.selected]
  if r and not r.header then return r end
end

function FSView:fill_prompt_from_selected()
  if self.static_mode or not self.input then return false end
  local result = self:selected_result()
  local text = fuzzy_searcher.result_main_text(result)
  if not text then return false end

  local original = self.input:get_text()
  local parsed = fuzzy_searcher.modifiers.parse(original)
  local before, marker = fuzzy_searcher.split_prompt_mode_marker(parsed.text)
  local prefix = marker ~= "" and (before .. marker) or ""
  local tokens = {}
  for _, token in ipairs(parsed.tokens) do tokens[#tokens + 1] = original:sub(token.first, token.last) end
  if #tokens > 0 then prefix = table.concat(tokens, " ") .. " " .. prefix end
  local prompt = prefix .. text
  self.input:set_text(prompt, false)
  self.input.textview.buffer:set_selection(1, #prompt + 1)
  ensure_input_focus(self, "fill-prompt-from-selected")
  core.log_quiet(
    "Fuzzy Searcher: filled prompt from selected %s result (%d bytes)",
    tostring(result.kind or "unknown"),
    #text
  )
  return true
end

function FSView:copy_selected()
  local r = self:selected_result()
  local text = fuzzy_searcher.result_main_text(r)
  if not text then return false end

  system.set_clipboard(text)
  core.cursor_clipboard = {}
  core.cursor_clipboard_whole_line = {}
  self.copy_flash = fuzzy_searcher.copy_feedback.start {
    result = r,
    index = self.selected,
    text = text,
  }
  core.log_quiet("Fuzzy Searcher: copied selected %s result text (%d bytes)", tostring(r.kind or "unknown"), #text)
  self:schedule_update(true)
  core.redraw = true
  return true
end

function FSView:text_capture()
  return require("plugins.fuzzy_searcher.text_capture").build(self, {
    result_main_text = fuzzy_searcher.result_main_text,
    prompt_mode = fuzzy_searcher.prompt_mode,
  })
end

function FSView:open_text_capture()
  local capture = self:text_capture()
  local source_pane = self.source_pane or panes.active()
  local result_count = #(self.results or {})
  local query_bytes = #(self.input and self.input:get_text() or "")
  self:close("text-capture")
  local view, err = require("core.text_capture").open(capture, {
    pane = source_pane,
    reason = "fuzzy-searcher-text-capture",
  })
  if not view then
    core.error("Could not open Fuzzy Searcher text: %s", tostring(err or "unknown error"))
    return false
  end
  core.log_quiet(
    "Fuzzy Searcher text capture opened: results=%d query_bytes=%d",
    result_count, query_bytes
  )
  return true
end

function FSView:copy_flash_color(idx)
  local flash = self.copy_flash
  if not flash then return nil end
  local color = fuzzy_searcher.copy_feedback.color(flash, style.fuzzy_searcher_copy_feedback)
  if not color then
    self.copy_flash = nil
    return nil
  end
  if flash.index ~= idx or flash.result ~= self.results[idx] then return nil end
  core.redraw = true
  return color
end

function FSView:preview_bounds()
  local inset = fuzzy_searcher.card_inset()
  local m = self:list_metrics(style.code_font)
  local bottom = m.y + m.h - inset
  if m.vertical_preview then
    local py = m.top + m.list_h + inset
    return m.x + inset, py, math.max(0, m.w - inset * 2), math.max(0, bottom - py)
  end
  local px = m.x + m.list_w + inset
  return px, m.top, math.max(0, m.x + m.w - inset - px), math.max(0, bottom - m.top)
end

function FSView:preview_contains(x, y)
  local px, py, pw, ph = self:preview_bounds()
  return x >= px and x <= px + pw and y >= py and y <= py + ph
end

function FSView:clear_preview_view()
  if self.preview_git_job then self.preview_git_job:cancel(); self.preview_git_job = nil end
  local loading = self.preview_loading_buffer
  self.preview_loading_buffer = nil
  if loading then loading:cancel_load() end
  if self:is_preview_focused() then
    self:set_preview_interactive(false)
  end
  local preview = self.preview_view
  if preview and preview.cancel_load then preview:cancel_load() end
  if preview and preview.buffer then
    if preview.cancel_horizontal_extent_scan then
      preview:cancel_horizontal_extent_scan()
    end
    preview.buffer:clear_search_selections()
  end
  self.preview_view = nil
  if preview and preview.on_close then preview:on_close() end
  self.preview_source_buffer = nil
  self.preview_key = nil
  self.preview_target_line = nil
  self.preview_highlight_key = nil
  self.preview_blocked = nil
  self.preview_mouse_pressed = false
end

function FSView:opening_transition(now)
  return fuzzy_searcher.open_transition.state(self, now)
end

function FSView:closing_transition(now)
  return fuzzy_searcher.open_transition.close_state(self, now)
end

local function draw_preview_debug(view, result, x, y, w, h)
  if not fuzzy_searcher.preview_debug then return end
  local font = style.code_font
  local lh = font:get_height()
  local lines = {}
  local clip = core.clip_rect_stack and core.clip_rect_stack[#core.clip_rect_stack] or {}

  if view:extends(TextView) then
    local minline, maxline = view:get_visible_line_range()
    local gw = view:get_gutter_width()
    local tx, ty = view:get_line_screen_position(minline)
    local raw = tostring(view.buffer.lines[minline] or "")
    local utf8 = tostring(view.buffer:get_utf8_line(minline) or "")
    local sample = raw:gsub("\t", "→"):gsub("\n", "⏎")
    local usample = utf8:gsub("\t", "→"):gsub("\n", "⏎")
    local tok = view.buffer.highlighter:get_line(minline).tokens
    lines[#lines+1] = "PREVIEW DEBUG: TextView"
    lines[#lines+1] = string.format("rect=(%.0f,%.0f %.0fx%.0f) view=(%.0f,%.0f %.0fx%.0f)", x, y, w, h, view.position.x, view.position.y, view.size.x, view.size.y)
    lines[#lines+1] = string.format("clip=(%.0f,%.0f %.0fx%.0f) scroll=(%.0f,%.0f -> %.0f,%.0f)", clip[1] or -1, clip[2] or -1, clip[3] or -1, clip[4] or -1, view.scroll.x, view.scroll.y, view.scroll.to.x, view.scroll.to.y)
    lines[#lines+1] = string.format("lines=%d visible=%d..%d target=%s gutter=%.0f text_xy=(%.0f,%.0f) binary=%s", #view.buffer.lines, minline, maxline, tostring(result and result.line), gw, tx, ty, tostring(view.buffer.binary))
    lines[#lines+1] = string.format("raw[%d] len=%d: %s", minline, #raw, sample:sub(1, 90))
    lines[#lines+1] = string.format("utf8[%d] len=%d: %s", minline, #utf8, usample:sub(1, 90))
    lines[#lines+1] = string.format("tokens=%d first=(%s,%s)", #tok, tostring(tok[1]), tostring(tok[2] and tok[2]:sub(1, 40)))
    renderer.draw_rect(tx, ty, math.max(2, font:get_width("TEXT ORIGIN PROBE")), lh, color_with_alpha(style.accent, 90))
    renderer.draw_text(font, "TEXT ORIGIN PROBE", tx, ty, style.text)
  else
    lines[#lines+1] = "PREVIEW DEBUG: " .. tostring(view)
    lines[#lines+1] = string.format("rect=(%.0f,%.0f %.0fx%.0f) view=(%.0f,%.0f %.0fx%.0f)", x, y, w, h, view.position.x, view.position.y, view.size.x, view.size.y)
    lines[#lines+1] = string.format("clip=(%.0f,%.0f %.0fx%.0f)", clip[1] or -1, clip[2] or -1, clip[3] or -1, clip[4] or -1)
  end

  local box_h = math.min(h - 8, (#lines * lh) + 8)
  renderer.draw_rect(x + 4, y + 4, math.max(0, w - 8), box_h, style.fuzzy_searcher_preview_background)
  local yy = y + 8
  for i, line in ipairs(lines) do
    renderer.draw_text(font, truncate_text(font, line, w - 16), x + 8, yy, i == 1 and (style.accent) or style.text)
    yy = yy + lh
    if yy > y + box_h then break end
  end
end

---Describe a result that has no content preview: a title, its path or name, and the keys for it.
function fuzzy_searcher.draw_preview_info(x, y, w, h, title, title_color, text, spans, detail, hints)
  local title_font, font = style.view_text_font, style.code_font
  local cx, cw = x + style.padding.x, math.max(0, w - style.padding.x * 2)
  local cy = y + style.padding.y * 2
  core.push_clip_rect(x, y, w, h)
  renderer.draw_text(title_font, truncate_text(title_font, title or "", cw), cx, cy, title_color)
  cy = cy + math.floor(title_font:get_height() * 1.5)
  draw_highlighted_text(font, text or "", cx, cy, cw, style.text, spans or {})
  cy = cy + math.floor(font:get_height() * 1.4)
  if detail and detail ~= "" then
    renderer.draw_text(font, truncate_text(font, detail, cw), cx, cy, style.dim)
    cy = cy + math.floor(font:get_height() * 1.4)
  end
  if hints then
    renderer.draw_text(title_font, truncate_text(title_font, hints, cw), cx, cy + style.padding.y, style.dim)
  end
  core.pop_clip_rect()
end

local function draw_preview_placeholder(message, detail, x, y, w, h)
  local font = style.code_font
  local lh = font:get_height()
  local yy = y + style.padding.y
  renderer.draw_text(font, message or "Preview unavailable", x + style.padding.x, yy, style.accent)
  yy = yy + lh * 1.4
  if detail and detail ~= "" then
    draw_highlighted_text(font, detail, x + style.padding.x, yy, w - style.padding.x * 2, style.dim, {})
  end
end

local function call_preview_view_method(view, method, ...)
  if view and view.with_selection_state then
    return view:with_selection_state(method, view, ...)
  end
  return method(view, ...)
end

local function draw_view_in_rect(view, x, y, w, h, result)
  -- Embedded core views may push their own clip rects. Give them a clean local
  -- clip stack rooted at the preview pane; otherwise they can intersect with a
  -- stale parent/deferred-draw clip.
  local saved_stack = core.clip_rect_stack
  local rx, ry, rw, rh = table.unpack(saved_stack[#saved_stack])
  core.clip_rect_stack = {{ x, y, w, h }}
  renderer.set_clip_rect(x, y, w, h)
  call_preview_view_method(view, view.draw)
  draw_preview_debug(view, result, x, y, w, h)
  core.clip_rect_stack = saved_stack
  renderer.set_clip_rect(rx, ry, rw, rh)
end

-- Automatic previews must not build text layouts for extreme source lines.
function FSView:preview_line_limit_reason(buffer)
  for line, text in ipairs(buffer.lines) do
    if #text > 16 * 1024 then
      core.log_quiet("Fuzzy Searcher preview skipped: %s line %d has %d bytes",
        buffer:get_name(), line, #text)
      return "Line too long to preview. Open the result to view the file."
    end
  end
end

function FSView:prepare_historical_preview(result)
  local historical = require "plugins.git.historical_buffer"
  local key = historical.key(result.repo, result.revision, result.revision_path)
  if self.preview_key ~= key then
    self:clear_preview_view()
    self.preview_key = key
    local reason
    if result.file_size > fuzzy_searcher.preview_text_max_bytes then reason = "File is too large to preview"
    elseif ImageView.is_supported(result.file) or binary_preview_extensions[file_extension(result.file)] then
      reason = "Historical binary preview is not available"
    end
    self.preview_blocked = { reason = reason or "Loading historical text…", path = result.file }
    if reason then return end
    self.preview_git_job = require("plugins.git.backend").file_at(
      result.repo, result.revision, result.revision_path,
      { max_output = fuzzy_searcher.preview_text_max_bytes, env = { GIT_NO_LAZY_FETCH = "1" } }, function(text, err)
        if self.preview_key ~= key or self.closing or self.closed then return end
        self.preview_git_job = nil
        local buffer
        if text then
          buffer, err = historical.create_preview_buffer(
            result.repo, result.revision, result.revision_path, text, {
              disable_language_services = true,
              disable_treesitter = true,
            }
          )
        end
        if buffer then
          local reason = self:preview_line_limit_reason(buffer)
          if reason then
            self.preview_blocked = { reason = reason, path = result.file }
            self:schedule_update(true)
            return
          end
          buffer.disable_gitdiff_highlight = true
          self.preview_view = preview_text_view.new(buffer)
          self.preview_blocked = nil
        else
          self.preview_blocked = { reason = err and err.message or "Cannot load historical text", path = result.file }
          core.log_quiet("Commit Search preview failed: %s", self.preview_blocked.reason)
        end
        self:schedule_update(true)
      end
    )
  end
  return self.preview_view
end

-- Read the file on a worker. A slow disk must not stop the UI.
function FSView:load_text_preview(key, path)
  local ok, buffer = pcall(Buffer)
  if ok then
    buffer.disable_language_services = true
    buffer.disable_treesitter = true
    buffer.disable_gitdiff_highlight = true
    ok = pcall(buffer.set_filename, buffer, core.normalize_to_project_dir(path), path)
  end
  if not ok then
    self.preview_blocked = { reason = "Cannot open file", path = path }
    return
  end
  self.preview_loading_buffer = buffer
  core.log_quiet("Fuzzy Searcher preview load started: path=%s", path)
  buffer:load_async(path, function(loaded, err, request)
    if self.preview_loading_buffer ~= buffer then return end
    self.preview_loading_buffer = nil
    core.log_quiet(
      "Fuzzy Searcher preview load finished: path=%s elapsed=%.1fms ok=%s lines=%d error=%s",
      path, request and request.total_ms or 0, tostring(loaded), #buffer.lines, tostring(err))
    if self.preview_key ~= key or self.closing or self.closed then return end
    if not loaded then
      self.preview_blocked = { reason = "Cannot open file", path = path }
    else
      local limit_started = system.get_time()
      local reason = self:preview_line_limit_reason(buffer)
      local limit_elapsed_ms = (system.get_time() - limit_started) * 1000
      if limit_elapsed_ms >= 25 then
        core.log_quiet(
          "Fuzzy Searcher preview line-limit scan slow: path=%s elapsed=%.1fms lines=%d",
          path, limit_elapsed_ms, #buffer.lines)
      end
      if reason then
        self.preview_blocked = { reason = reason, path = path }
      else
        buffer.read_only = true
        buffer.read_only_reason = "Fuzzy Searcher previews are read-only"
        self.preview_view = preview_text_view.new(buffer)
      end
    end
    self:schedule_update(true)
  end, { backup_prompt = false, recheck = false })
end

-- Tell if the file at `path` can have a text preview. The size and the first bytes are read
-- on a worker, and the preview updates when the probe finishes.
function FSView:cancel_preview_probe()
  local probe = self.preview_probe
  self.preview_probe = nil
  if probe and probe.job then probe.pool:cancel(probe.job) end
end

function FSView:probe_preview(path)
  self:cancel_preview_probe()
  local ext = file_extension(path)
  if binary_preview_extensions[ext] then
    return { path = path, blocked = true, reason = ext:upper() .. " file" }
  end
  -- A Machine's file has no local copy to probe. The preview's Buffer reads it from the Machine.
  if require("core.fs").on_machine(path) then return { path = path, blocked = false } end
  local pool = require("core.worker_pool").named("file_io", { worker_count = 1 })
  local probe = { path = path, pending = true, pool = pool }
  local function finish(blocked, reason)
    if not probe.pending then return end
    probe.pending, probe.job = nil, nil
    probe.blocked, probe.reason = blocked, reason or "Unsupported binary file"
    if self.preview_probe == probe and not (self.closing or self.closed) then self:schedule_update(true) end
  end
  probe.job = pool:submit {
    kind = "plugins.fuzzy_searcher.preview_probe", priority = "interactive",
    payload = { path = path, max_bytes = fuzzy_searcher.preview_text_max_bytes or 2097152 },
    on_result = function(message) finish(message.payload.blocked, message.payload.reason) end,
    on_error = function(message)
      core.log_quiet("Fuzzy Searcher preview probe failed: path=%s error=%s", path, tostring(message.error))
      finish(true, "Cannot open file")
    end,
  }
  if not probe.job then finish(true, "Cannot open file") end
  return probe
end

function FSView:update_preview_view()
  local r = self:selected_result()
  if r and r.preview then return fuzzy_searcher.item_rows.update_preview(self, r) end
  if not r or not r.file or r.is_folder then self:clear_preview_view(); return nil end
  if r.kind == "bookmark" and r.bookmark.status ~= "ready" then
    self:clear_preview_view()
    self.preview_blocked = { reason = r.bookmark.status == "file_missing" and "File missing"
      or r.bookmark.status == "checking" and "Checking Bookmark location…" or "Bookmark location missing", path = r.file }
    return nil
  end

  if r.other_project and not r.terminal and not fuzzy_searcher.other_projects.can_preview(r) then
    self:clear_preview_view()
    self.preview_blocked = { reason = "No preview for a file of another Machine", path = r.file }
    return nil
  end

  local path = r.revision and r.revision_path or fullpath(r)
  local key = path
  local view
  if (r.kind == "navigation_place" or r.kind == "bookmark") and r.buffer then
    key = table.concat({ "navigation", r.abs_path or "", tostring(r.buffer.text_revision),
      tostring(r.buffer.syntax) }, ":")
    if self.preview_key ~= key or self.preview_source_buffer ~= r.buffer then
      self:clear_preview_view()
      self.preview_key = key
      self.preview_source_buffer = r.buffer
      local reason = r.buffer.binary and "Binary text preview is not available" or nil
      local bytes, lines = 0, {}
      for _, text in ipairs(r.buffer.lines) do
        if reason then break end
        bytes = bytes + #text
        if bytes > fuzzy_searcher.preview_text_max_bytes then reason = "File is too large to preview"; break end
        if #text > 16 * 1024 then reason = "Line too long to preview. Open the result to view the file."; break end
        lines[#lines + 1] = text
      end
      if reason then
        self.preview_blocked = { reason = reason, path = r.file }
        core.log_quiet("Navigation History Search: preview skipped: %s (%s)", r.file, reason)
        return nil
      end
      -- Keep source selections, search ranges, and Buffer lifecycle independent.
      local buffer = Buffer()
      buffer.disable_language_services = true
      buffer.disable_treesitter = true
      buffer.disable_gitdiff_highlight = true
      buffer:replace_snapshot(table.concat(lines), { crlf = r.buffer.crlf })
      if r.abs_path then buffer:set_filename(r.buffer.filename, r.abs_path) end
      buffer:set_syntax(r.buffer.syntax, "navigation-preview", { notify = false })
      buffer.read_only = true
      buffer.read_only_reason = "Fuzzy Searcher previews are read-only"
      self.preview_view = preview_text_view.new(buffer)
    end
    view = self.preview_view
    if not view then return nil end
  elseif r.terminal then
    key = table.concat({ "terminal", r.abs_path, tostring(r.line), tostring(r.terminal.entry) }, ":")
    if self.preview_key ~= key then
      self:clear_preview_view()
      self.preview_key = key
      local buffer = Buffer()
      buffer.disable_language_services = true
      buffer.disable_treesitter = true
      buffer.disable_gitdiff_highlight = true
      buffer:replace_snapshot(fuzzy_searcher.terminals.preview_text(r, 1000))
      buffer.read_only = true
      buffer.read_only_reason = "Fuzzy Searcher previews are read-only"
      self.preview_view = preview_text_view.new(buffer)
    end
    view = self.preview_view
  elseif r.revision then
    view = self:prepare_historical_preview(r)
    if not view then return nil end
  elseif ImageView.is_supported(path) then
    key = "image:" .. path
  else
    -- Probe each selected path once. Updates run every frame.
    local probe = self.preview_probe
    if not probe or probe.path ~= path then
      probe = self:probe_preview(path)
      self.preview_probe = probe
    end
    if probe.pending then
      key = "probe:" .. path
      if self.preview_key ~= key then
        self:clear_preview_view()
        self.preview_key = key
      end
      return nil
    end
    if probe.blocked then
      key = "blocked:" .. path .. ":" .. tostring(probe.reason)
      if self.preview_key ~= key then
        self:clear_preview_view()
        self.preview_key = key
        self.preview_blocked = { reason = probe.reason, path = path }
      end
      return nil
    end
    key = "text:" .. path
  end

  if not r.revision and self.preview_key ~= key then
    self:clear_preview_view()
    if key:sub(1, 6) == "image:" then
      view = ImageView(nil, "fit")
      view:load_in_background(path)
    else
      self.preview_key = key
      self:load_text_preview(key, path)
      return nil
    end
    self.preview_view = view
    self.preview_key = key
  end

  view = self.preview_view
  if not view then return nil end
  local px, py, pw, ph = self:preview_bounds()
  view.position.x, view.position.y = px, py
  view.size.x, view.size.y = math.max(0, pw), math.max(0, ph)

  local target = r.line or 1
  if view.buffer then
    target = common.clamp(target, 1, #view.buffer.lines)
    local highlight_key = table.concat({
      r.kind or "", r.grep_query or "", r.fuzzy_query or "", tostring(target),
      tostring(r.col or ""), tostring(r.line2 or ""), tostring(r.col2 or ""), r.text or "",
    }, "\0")
    if self.preview_target_line ~= target or self.preview_highlight_key ~= highlight_key then
      local reveal_col1, reveal_col2
      view:with_selection_state(function()
        view.buffer:clear_search_selections()
        local selections = {}
        local search_ranges = {}
        if r.kind == "grep" or r.kind == "navigation_place" then
          local spans = r.kind == "navigation_place" and r.content_spans
            or grep_content_spans(view.buffer.lines[target] or "", r, 0, target)
          for _, span in ipairs(spans or {}) do
            local col1, col2 = span[1], span[2] + 1
            view.buffer:add_search_selection(target, col1, target, col2)
            search_ranges[#search_ranges + 1] = { target, col1, target, col2 }
            if not reveal_col1 then reveal_col1, reveal_col2 = col1, col2 end
            table.insert(selections, target)
            table.insert(selections, col1)
            table.insert(selections, target)
            table.insert(selections, col2)
          end
        elseif r.kind == "symbol" and r.col then
          local line1 = common.clamp(tonumber(r.line) or target, 1, #view.buffer.lines)
          local line2 = common.clamp(tonumber(r.line2) or line1, 1, #view.buffer.lines)
          local col1 = math.max(1, tonumber(r.col) or 1)
          local col2 = math.max(col1 + 1, tonumber(r.col2) or (col1 + #(r.name or r.label or "")))
          view.buffer:add_search_selection(line1, col1, line2, col2)
          search_ranges[#search_ranges + 1] = { line1, col1, line2, col2 }
          reveal_col1, reveal_col2 = col1, col2
          table.insert(selections, line1)
          table.insert(selections, col1)
          table.insert(selections, line2)
          table.insert(selections, col2)
        end
        view.preview_search_ranges = search_ranges
        if #selections > 0 then
          view.buffer:set_selection(selections[1], selections[2], selections[3], selections[4])
          for i = 5, #selections, 4 do
            view.buffer:set_selections(
              math.floor((i - 1) / 4) + 1,
              selections[i], selections[i + 1], selections[i + 2], selections[i + 3],
              nil, 0
            )
          end
          view.buffer.last_selection = 1
        else
          local col = r.kind == "navigation_place" and r.col or 1
          view.buffer:set_selection(target, col, target, col)
          if r.kind == "navigation_place" then reveal_col1, reveal_col2 = col, col end
        end
      end)
      view:scroll_to_line(target, false, false)
      if reveal_col1 then
        view:scroll_to_make_visible(target, reveal_col1, false, {
          line2 = target,
          col2 = reveal_col2,
          vertical = false,
        })
      end
      self.preview_target_line = target
      self.preview_highlight_key = highlight_key
    end
    view:restore_preview_search_ranges()
  end

  local update_started = system.get_time()
  call_preview_view_method(view, view.update)
  local update_elapsed_ms = (system.get_time() - update_started) * 1000
  if update_elapsed_ms >= 25 then
    core.log_quiet(
      "Fuzzy Searcher preview update slow: path=%s elapsed=%.1fms",
      path, update_elapsed_ms)
  end
  return view
end

function FSView:update_selected_preview()
  if not self:is_visible() then return nil end
  local result = self:selected_result()
  if (self:is_full_width_mode() and not self:is_deep_code_mode())
    or (result and (result.kind == "command" or result.kind == "project"))
  then
    self:clear_preview_view()
    return nil
  end
  return self:update_preview_view()
end

function FSView:set_preview_interactive(interactive)
  local preview = self.preview_view
  if not (preview and preview:extends(TextView)) then return false end

  interactive = interactive == true
  preview:set_interactive(interactive)
  if interactive then
    self:swap_active_child(nil)
    core.set_active_view(preview)
    preview:restore_preview_search_ranges()
    core.blink_reset()
    core.log_quiet("Fuzzy Searcher preview focused: file=%s",
      tostring(preview.buffer and preview.buffer.abs_filename or "unknown"))
  else
    self.prev_view = self.source_view or self.prev_view
    ensure_input_focus(self, "preview-focus-input")
  end
  self:schedule_update(true)
  return true
end

function FSView:is_preview_focused()
  return self.preview_view ~= nil and core.active_view == self.preview_view
end

function FSView:cycle_local_focus(step)
  if not (self.preview_view and self.preview_view:extends(TextView)) then
    self:update_selected_preview()
  end
  if not (self.preview_view and self.preview_view:extends(TextView)) then return false end
  return self:set_preview_interactive(not self:is_preview_focused())
end

-- Treat the floating overlay as a modal surface for mouse routing: while it is
-- open, editor hover/click/wheel events behind it should not leak through.
function FSView:mouse_on_top(x, y)
  return self:is_visible()
end

function FSView:on_modal_key_pressed(key, ...)
  if modal_modkey_map[key] then return "keymap" end

  local event = ...
  local stroke = modal_key_to_stroke(key, event)
  local picker_cmd = modal_picker_command(stroke, self)
  local textbox_cmd = not picker_cmd and modal_textbox_command(stroke)
  if picker_cmd == "pane:focus_local_next" then
    self:cycle_local_focus(1)
  elseif picker_cmd == "pane:focus_local_previous" then
    self:cycle_local_focus(-1)
  elseif self:is_preview_focused() then
    if picker_cmd == "fuzzy:close" then
      command.perform(picker_cmd, ...)
    else
      return "keymap"
    end
  elseif picker_cmd == "core:show_context_menu" then
    self:show_result_menu(self.selected)
  elseif picker_cmd then
    ensure_input_focus(self)
    fuzzy_focus_log("key-picker-command", self,
      "key=" .. tostring(key) .. " stroke=" .. tostring(stroke)
        .. " cmd=" .. tostring(picker_cmd))
    command.perform(picker_cmd, ...)
  elseif textbox_cmd and (not self.static_mode or textbox_cmd == "core:copy") then
    ensure_input_focus(self)
    fuzzy_focus_log("key-textbox-command", self,
      "key=" .. tostring(key) .. " stroke=" .. tostring(stroke)
        .. " cmd=" .. tostring(textbox_cmd))
    command.perform(textbox_cmd, ...)
  elseif modal_should_let_text_input_through(key, stroke, event) and not self.static_mode then
    ensure_input_focus(self)
    self._awaiting_textinput = {
      time = system.get_time(),
      key = key,
      stroke = stroke,
      text_len = self.input and #(self.input:get_text() or "") or nil,
    }
    return "target"
  else
    fuzzy_focus_log("key-consumed", self,
      "key=" .. tostring(key) .. " stroke=" .. tostring(stroke))
  end
  return true
end

function FSView:on_modal_text_input()
  return "target"
end

function FSView:on_modal_ime_text_editing()
  return "target"
end

function FSView:panel_contains(x, y)
  if not self:is_visible() then return false end
  local px = self.position.x - self.border.width
  local py = self.position.y - self.border.width
  return x >= px and x <= px + self:get_width() and y >= py and y <= py + self:get_height()
end

function FSView:result_at_point(x, y)
  if not self:panel_contains(x, y) then return nil end
  local m = self:list_metrics(style.code_font)
  if x < m.x or x > m.x + m.list_w then return nil end
  if y < m.results_top or y >= m.results_top + m.result_rows * m.lh then return nil end
  -- A click on the scroll track moves one page toward the click.
  local track = self:list_scroll_track(m)
  if track and x >= track.x - 4 * SCALE and x <= track.x + track.w + 4 * SCALE then
    if y < track.thumb_y then return "scroll-up" end
    if y > track.thumb_y + track.thumb_h then return "scroll-down" end
    return nil
  end
  local first, shift = self:displayed_list_offset(m)
  local idx = first + math.floor((y - m.results_top + shift) / m.lh)
  if idx >= 1 and idx <= #self.results then return idx end
  return nil
end

---Opens the menu of a row: a Bookmark's actions, or the Context Menu of a file or folder. A menu from the keyboard
---has no point.
function FSView:show_result_menu(index, x, y)
  local r = self.results[index]
  if not r or r.header or self.file_picker then return false end
  if r.kind == "bookmark" then
    local source = self.source_view
    self:close()
    require("plugins.bookmarks").actions(r.bookmark, source)
    return true
  end
  local items = fuzzy_searcher.file_menu.items(self, index)
  if not items then return false end
  local m = self:list_metrics(style.code_font)
  local first, shift = self:displayed_list_offset(m)
  local inset = fuzzy_searcher.card_inset()
  -- The wheel can scroll the selected row out of the list.
  local row_y = common.clamp(m.results_top + (index - first) * m.lh - shift, m.results_top, m.results_bottom - m.lh)
  local anchor = { x = m.x + inset, y = row_y, w = m.list_w - 2 * inset, h = m.lh }
  return require("core.context_menu").open(x or anchor.x, y or anchor.y + anchor.h, items,
    { button = x and "right" or nil, anchor = anchor })
end

function FSView:on_mouse_pressed(button, x, y, clicks)
  if self.closing then return false end
  self.mouse.x, self.mouse.y = x, y
  self.pressed_result = nil
  self.pressed_clicks = clicks or 1
  self.forward_mouse_to_child = false
  self.drag_press, self.file_dragging, self.pressed_keeps_selection = nil, nil, nil

  fuzzy_focus_log("mouse-pressed", self, string.format("button=%s clicks=%s input_hit=%s preview_hit=%s", tostring(button), tostring(clicks), tostring(self.input and self.input:mouse_on_top(x, y)), tostring(self:preview_contains(x, y))))

  if not self:panel_contains(x, y) then
    self:close()
    return true
  end

  if self.input and self.input:mouse_on_top(x, y) then
    if self:is_preview_focused() then self:set_preview_interactive(false) end
    self.forward_mouse_to_child = true
    return FSView.super.on_mouse_pressed(self, button, x, y, clicks)
  end

  if self:preview_contains(x, y) then
    if not self.preview_view then self:update_preview_view() end
    if not self.preview_view then return true end
    if self.preview_view:extends(TextView) then
      self:set_preview_interactive(true)
      self.preview_mouse_pressed = true
      local handled = call_preview_view_method(
        self.preview_view, self.preview_view.on_mouse_pressed, button, x, y, clicks
      )
      if not handled then keymap.on_mouse_pressed(button, x, y, clicks) end
    elseif self.preview_view:extends(ImageView)
        or self.preview_view:scrollbar_overlaps_point(x, y)
    then
      self.preview_mouse_pressed = true
      call_preview_view_method(
        self.preview_view, self.preview_view.on_mouse_pressed, button, x, y, clicks
      )
    end
    self:schedule_update(true)
    return true
  end

  local hit = self:result_at_point(x, y)
  if button == "right" and type(hit) == "number" and not self.results[hit].header then
    -- A right-click on a row outside the selection selects that row.
    if #self:target_results(hit) == 1 then self:select_result(hit) end
    self:show_result_menu(hit, x, y)
    return true
  end
  if hit == "scroll-up" then
    self:scroll_results(-self:list_metrics().result_rows)
  elseif hit == "scroll-down" then
    self:scroll_results(self:list_metrics().result_rows)
  elseif button == "left" and type(hit) == "number" and self.results[hit] and not self.results[hit].header then
    local modified = keymap.modkeys.ctrl or keymap.modkeys.cmd or keymap.modkeys.shift
    -- A press on a row of a multi-row selection keeps the selection, so a drag can take all its rows.
    -- The release selects only the row.
    if not modified and #self:drag_file_paths(hit) > 1 then
      self.pressed_keeps_selection = true
    else
      self:select_result(hit, keymap.modkeys.shift, keymap.modkeys.ctrl or keymap.modkeys.cmd)
    end
    self.pressed_result = hit
    self.pressed_modified = modified
    self.drag_press = { x = x, y = y }
  end

  if self:is_preview_focused() then
    self:set_preview_interactive(false)
  else
    self:swap_active_child(self.input)
  end
  return true
end

function FSView:on_mouse_released(button, x, y)
  if self.closing then return false end
  self.mouse.x, self.mouse.y = x, y

  if self.forward_mouse_to_child then
    self.forward_mouse_to_child = false
    FSView.super.on_mouse_released(self, button, x, y)
    self:swap_active_child(self.input)
    return true
  end

  if self.preview_mouse_pressed then
    self.preview_mouse_pressed = false
    if self.preview_view then
      call_preview_view_method(self.preview_view, self.preview_view.on_mouse_released, button, x, y)
    end
    if not self:is_preview_focused() then self:swap_active_child(self.input) end
    self:schedule_update(true)
    return true
  end

  local hit = self:result_at_point(x, y)
  if self.file_dragging then
    self.file_dragging = nil
  elseif button == "left" and type(hit) == "number" and hit == self.pressed_result then
    if self.pressed_keeps_selection then self:select_result(hit) end
    if (self.pressed_clicks or 1) >= 2 and not self.pressed_modified then self:confirm() end
  end

  self.pressed_result = nil
  self.drag_press, self.pressed_keeps_selection = nil, nil
  self.pressed_clicks = 0
  self.pressed_modified = nil
  -- A double-click can open another View and start the close transition
  -- inside confirm(). Do not restore the picker's input after that focus
  -- change, or the newly opened View loses its caret and command context.
  if self:is_visible() and not self.closing then
    if self:is_preview_focused() then
      self:set_preview_interactive(false)
    else
      self:swap_active_child(self.input)
    end
  end
  return true
end

function FSView:on_mouse_moved(x, y, dx, dy)
  if self.closing then return false end
  self.mouse.x, self.mouse.y = x, y

  local press = self.drag_press
  -- The pointer moves 6 px from a press on a row before the row drags out, as Sidebar rows do.
  if press and math.max(math.abs(x - press.x), math.abs(y - press.y)) >= 6 * SCALE then
    self:start_file_drag()
  end
  if self.file_dragging then return true end

  if self.forward_mouse_to_child or (self.input and self.input.mouse_is_pressed) or (self.input and self.input:mouse_on_top(x, y)) then
    local handled = FSView.super.on_mouse_moved(self, x, y, dx, dy)
    self.hovered_result = nil
    return handled or true
  end

  if self.preview_view and (self.preview_mouse_pressed or self:preview_contains(x, y)) then
    call_preview_view_method(self.preview_view, self.preview_view.on_mouse_moved, x, y, dx, dy)
    if self.preview_view.cursor then system.set_cursor(self.preview_view.cursor) end
    self.hovered_result = nil
    self:schedule_update(true)
    return true
  end

  local hit = self:result_at_point(x, y)
  local hovered = type(hit) == "number" and self.results[hit] and not self.results[hit].header and hit or nil
  if hovered ~= self.hovered_result then
    self.hovered_result = hovered
    self:schedule_update(true)
  end
  self.cursor = hovered and "hand" or "arrow"
  core.request_cursor(self.cursor)
  return true
end

function FSView:on_mouse_left()
  if self.preview_view and self.preview_view:extends(ImageView) then
    self.preview_mouse_pressed = false
    self.preview_view:on_mouse_left()
  end
  return FSView.super.on_mouse_left(self)
end

function FSView:on_mouse_wheel(y, x)
  if self.closing then return false end
  if scale_mouse_wheel_modkeys_pressed() then return false end

  if self.preview_view and self:preview_contains(self.mouse.x, self.mouse.y) then
    if not call_preview_view_method(self.preview_view, self.preview_view.on_mouse_wheel, y, x) and self.preview_view.scrollable then
      self.preview_view.scroll.to.y = self.preview_view.scroll.to.y + y * -config.mouse_wheel_scroll
    end
    call_preview_view_method(self.preview_view, self.preview_view.update)
    self:schedule_update(true)
  elseif self:panel_contains(self.mouse.x, self.mouse.y) then
    local m = self:list_metrics()
    if self.mouse.x >= m.x and self.mouse.x <= m.x + m.list_w
        and self.mouse.y >= m.top and self.mouse.y < m.top + m.list_h then
      self:scroll_results(-y * 3)
    end
  end
  return true
end

function FSView:on_modal_mouse_wheel(y, x)
  if scale_mouse_wheel_modkeys_pressed() then return "keymap" end
  return self:on_mouse_wheel(y, x)
end

-- This Project's best `limit` files for the File Search of another Project, as rows that a Pane request can carry,
-- and true when more files match. Runs in a thread. Returns nil without a file index, or when `alive()` turns false.
fuzzy_searcher.other_projects.search.files = function(query, case_sensitive, limit, alive)
  if not native_file_index_ready() then return nil end
  local task = fuzzy_searcher.files_fuzzy_index:search_async(query,
    { limit = limit + 32, spans = true, case_sensitive = case_sensitive })
  local results = task:poll()
  while not results do
    coroutine.yield(0.001)
    if not alive() then return nil end
    results = task:poll()
  end
  local matches = {}
  for _, match in ipairs(results) do
    local text = adopt_native_file_match(match)
    local meta = fuzzy_searcher.files_metadata[text] or (type(match) == "table" and match) or {}
    if meta.abs_path and not meta.is_folder then
      matches[#matches + 1] = { text = text, meta = meta, spans = match.spans,
        score = fuzzy_searcher.adjusted_file_score(match.score or 0, match) }
    end
  end
  table.sort(matches, fuzzy_result_better)
  local rows = {}
  for index = 1, math.min(limit, #matches) do
    local match = matches[index]
    rows[index] = { label = match.text, abs_path = match.meta.abs_path, root_label = match.meta.root_label,
      root_role = match.meta.root_role, prefix_span = match.meta.prefix_span, spans = match.spans }
  end
  return rows, #matches > limit or results.has_more == true
end

-- This Project's best `limit` Text Search lines, from its files and its Terminals, as rows that a Pane request can
-- carry, and true when more lines match. Runs in a thread. Returns nil when `alive()` turns false.
fuzzy_searcher.other_projects.search.text = function(query, case_sensitive, limit, alive)
  local matcher = fuzzy_searcher.compile_grep(query, case_sensitive)
  if not matcher.seed or matcher.seed == "" then return {} end
  local best, scanned, max_scanned, matched = {}, 0, fuzzy_searcher.fuzzy_scan_limit or 10000, 0
  local function add(source)
    local match = matcher.match(source.text or "")
    if match then
      matched = matched + 1
      local r = common.merge(source, match)
      r.col = match.content_match_start or source.col
      fuzzy_searcher.grep_order.retain_top(best, r, limit)
    end
  end
  for _, root in ipairs(project_paths.search_roots("grep")) do
    local args = {
      fuzzy_searcher.rg, "--line-number", "--column", "--no-heading", "--with-filename",
      "--color", "never", "--max-columns", tostring(fuzzy_searcher.search.max_columns),
    }
    if not case_sensitive then args[#args + 1] = "-i" end
    project_files.add_filter_arguments(args, false)
    args[#args + 1], args[#args + 2], args[#args + 3] = "-e", matcher.pattern, "."
    local stream, start_error = text_search.start(args, { cwd = root.path })
    if not stream then
      core.log_quiet("Other Project search: Text Search could not start under %s: %s", root.path,
        tostring(start_error))
    else
      local slice = system.get_time()
      while scanned < max_scanned and alive() do
        local line = stream:read_line()
        if line then
          local source = decorate_grep_result(parse_vimgrep(line), root.path)
          if source and not fuzzy_searcher.search.omitted_long_line(source.text)
            and matcher.seed_literal:find(source.text)
          then
            scanned = scanned + 1
            add(source)
          end
          slice = yield_if_over_budget(slice)
        elseif stream.done then
          break
        else
          coroutine.yield(0.004)
          slice = system.get_time()
        end
      end
      stream:cancel()
    end
    if not alive() then return nil end
  end
  fuzzy_searcher.terminals.search(matcher, add, alive, max_scanned)
  if not alive() then return nil end
  local rows = {}
  for index, r in ipairs(fuzzy_searcher.grep_order.results(best)) do
    local row = { label = r.file, line = r.line, col = r.col, text = r.text, spans = r.content_spans,
      exact = r.exact }
    if r.terminal then
      row.terminal = { id = r.terminal.id, item = r.terminal.item, query = r.terminal.query,
        context = fuzzy_searcher.terminals.excerpt(r.terminal.entry, r.line) }
    else
      row.abs_path, row.root_label, row.root_role, row.prefix_span = r.abs_path, r.root_label, r.root_role,
        r.prefix_span
    end
    rows[index] = row
  end
  return rows, matched > limit
end

-- Shows the rows that other Projects sent, after this Project's rows. The selected row stays selected.
function FSView:show_other_projects()
  if not self.own_results or self:holds_saved_screen() then return end
  local selected = self.results[self.selected]
  self.results = fuzzy_searcher.other_projects.with_rows(self, self.own_results)
  for index, result in ipairs(self.results) do
    if result == selected then self.selected = index break end
  end
  if self.results[self.selected] and self.results[self.selected].header then self:select_delta(1) end
  self:schedule_update(true)
  core.redraw = true
end

-- Shows the last rows of a search in place of the Saved Screen. `restore_position` then selects the saved row.
function FSView:show_final_rows()
  if self:holds_saved_screen() then
    self.results = fuzzy_searcher.other_projects.with_rows(self, self.own_results)
  end
  self:show_other_projects()
end

-- The Text Search rows of the Saved Screen that the search found again, in their saved order. They count as rows
-- that the user saw, so they keep their places.
function FSView:seen_saved_rows(...)
  if not self:holds_saved_screen() then return {} end
  local found = {}
  for _, rows in ipairs({ ... }) do
    for _, result in ipairs(rows) do
      local key = fuzzy_searcher.grep_order.result_key(result)
      if key then found[key] = found[key] or result end
    end
  end
  local seen = {}
  for _, saved in ipairs(self.results) do
    local key = not saved.header and fuzzy_searcher.grep_order.result_key(saved)
    if key and found[key] then
      seen[#seen + 1] = found[key]
      found[key] = nil
    end
  end
  return seen
end

-- File Search rows, then the rows that providers add, such as database objects. The added rows stay for the
-- same query, so they keep their identity while the file rows arrive.
function fuzzy_searcher.with_item_rows(view, out, query)
  local added = view.item_rows
  if not added or added.query ~= query then
    added = { query = query, divider = { header = true, separator = true, label = "" },
      rows = fuzzy_searcher.item_rows.add_groups(view, {}, query, math.min(100, view:max_result_limit())) }
    view.item_rows = added
  end
  if #added.rows == 0 then return out end
  local joined = {}
  for index = 1, #out do joined[index] = out[index] end
  if #joined > 0 then joined[#joined + 1] = added.divider end
  for _, row in ipairs(added.rows) do joined[#joined + 1] = row end
  added.joined = joined
  return joined
end

function FSView:start_file_search(query, line, reset_selection)
  kill_file_search()
  -- A refresh of the same query keeps the shown rows, so rows from other Projects show during the refresh.
  if reset_selection then self.own_results = nil end
  fuzzy_searcher.other_projects.request(self, "files", query, line)
  local gen = file_search_generation
  local direct = self.direct_path_result
  local keep_limit = self:max_result_limit() + 1
  local loading_status = fuzzy_searcher.files_indexing
    and string.format("Indexing files… %d available", file_index_count())
    or string.format("Searching %d files…", file_index_count())
  self:defer_loading_feedback(loading_status)

  -- A new query starts at the top. A refresh of the same query keeps the row that the user selected, wherever it moves.
  local keep_selection = not reset_selection
  local function apply_results(out, has_more, final)
    if not final and self:holds_saved_screen() then return end
    self:cancel_deferred_loading_feedback()
    local selected = keep_selection and self.selection_moved
      and self:result_selection_key(self.results[self.selected])
    keep_selection = true
    out = fuzzy_searcher.with_item_rows(self, path_search.prepend_direct(out, direct), query)
    self.own_results = out
    self.results = fuzzy_searcher.other_projects.with_rows(self, out)
    self.has_more = has_more
    if self.pending_select_index then
      self.selected = common.clamp(self.pending_select_index, 1, math.max(1, #out))
      self.pending_select_index = nil
    else
      self.selected = self.selection_moved and common.clamp(self.selected, 1, math.max(1, #out)) or 1
      for index, result in ipairs(selected and self.results or {}) do
        if self:result_selection_key(result) == selected then self.selected = index break end
      end
    end
    if self.results[self.selected] and self.results[self.selected].header then
      self:select_delta(1)
      if self.results[self.selected] and self.results[self.selected].header then self:select_delta(-1) end
    end
    self:skip_create_path_row()
    self:ensure_selection_visible()
  end

  core.add_thread(function()
    -- A newer query replaced this one before the thread ran. Its results would be discarded.
    if gen ~= file_search_generation or active_view ~= self then return end
    local search_started = system.get_time()
    local recent_matches, skip_keys = collect_recent_file_matches(query, line, self.case_sensitive)

    if native_file_index_ready() then
      local native_started = system.get_time()
      -- The match runs on a native thread so a large index never blocks a frame.
      local ok, native_results = pcall(function()
        local task = fuzzy_searcher.files_fuzzy_index:search_async(query, {
          limit = line and math.max(keep_limit * 10, 1000)
            or (keep_limit + #recent_matches + 32),
          spans = true,
          case_sensitive = self.case_sensitive,
        })
        local results = task:poll()
        while not results do
          coroutine.yield(0.001)
          -- A newer query replaced this one. The task is released when it is collected.
          if gen ~= file_search_generation or active_view ~= self then return end
          results = task:poll()
        end
        return results
      end)
      local native_finished = system.get_time()
      if ok and native_results and gen == file_search_generation and active_view == self then
        local general_matches = {}
        for _, match in ipairs(native_results) do
          local item = adopt_native_file_match(match)
          local key = file_result_key(match)
          if key and not skip_keys[key] and (not line or line_exists(match, line)) then
            general_matches[#general_matches+1] = {
              item = match, text = item, score = fuzzy_searcher.adjusted_file_score(match.score or 0, match),
              spans = match.spans or {}
            }
            if #general_matches >= keep_limit then break end
          end
        end
        local folder_match_count, folder_has_more
        general_matches, folder_match_count, folder_has_more = merge_folder_matches(
          general_matches, query, line, keep_limit, self.case_sensitive
        )
        table.sort(general_matches, function(a, b) return fuzzy_result_better(a, b) end)
        local out, hidden = build_sectioned_file_results(recent_matches, general_matches, keep_limit - 1, query, line)
        local has_more = hidden or native_results.has_more or folder_has_more
        local status
        if #recent_matches + #general_matches == 0 then
          status = fuzzy_searcher.files_indexing
            and string.format("Searching files… %d available", file_index_count())
            or "No matches · " .. fuzzy_searcher.index_label(file_index_count(), folder_index_count())
        else
          status = fuzzy_searcher.matches_label(#recent_matches + #general_matches, has_more) .. " · "
            .. fuzzy_searcher.index_label(file_index_count(), folder_index_count())
        end
        apply_results(out, has_more, true)
        self.status = status
        self:schedule_update(true)
        local finished = system.get_time()
        if finished - search_started > 0.008 then
          core.log_quiet("Fuzzy file search slow: query=%q total=%.1fms recent=%.1fms native=%.1fms results=%d",
            query, (finished - search_started) * 1000, (native_started - search_started) * 1000,
            (native_finished - native_started) * 1000, #native_results)
        end
        return
      end
      -- The fallback scan publishes nothing for a replaced query, and
      -- materializing every native path for it costs tens of milliseconds.
      if gen ~= file_search_generation or active_view ~= self then return end
    end

    local items = get_files()
    local general_matches = {}
    local matched_general = 0
    local matched_folders = 0
    local folder_has_more = false
    local scanned = 0
    local empty_query = trim_query(query) == ""
    local slice_start = system.get_time()
    local last_publish = system.get_time()

    local function publish(final)
      if gen ~= file_search_generation or active_view ~= self then return false end
      local out, hidden = build_sectioned_file_results(recent_matches, general_matches, keep_limit - 1, query, line)
      local has_more = hidden or folder_has_more
        or matched_general + matched_folders > #general_matches
      local status
      if final then
        local total_matches = #recent_matches + matched_general + matched_folders
        if total_matches == 0 then
          status = fuzzy_searcher.files_indexing
            and string.format("Searching files… %d available", file_index_count())
            or "No matches · " .. fuzzy_searcher.index_label(#items, folder_index_count())
        else
          status = fuzzy_searcher.matches_label(total_matches) .. " · " .. (fuzzy_searcher.files_indexing
            and string.format("indexing, %d files available", file_index_count())
            or fuzzy_searcher.index_label(#items, folder_index_count()))
        end
      elseif #recent_matches + matched_general == 0 then
        status = string.format("Searching files… %d of %d", scanned, #items)
      else
        status = string.format("%s · scanning %d of %d files…",
          fuzzy_searcher.matches_label(#recent_matches + matched_general), scanned, #items)
      end
      apply_results(out, has_more, final)
      self.status = status
      self:schedule_update(true)
      last_publish = system.get_time()
      return true
    end

    for _, item in ipairs(items) do
      if gen ~= file_search_generation or active_view ~= self then return end
      scanned = scanned + 1
      local key = file_result_key(item)
      if key and not skip_keys[key] then
        local score, spans
        if empty_query then
          score, spans = 0, {}
        else
          score, spans = fuzzy_match_file_fast(query, item, self.case_sensitive)
        end
        if score and line_exists(item, line) then
          matched_general = matched_general + 1
          local candidate = { item = item, text = item, score = fuzzy_searcher.adjusted_file_score(score, item), spans = spans or {} }
          if empty_query then
            if #general_matches < keep_limit then general_matches[#general_matches+1] = candidate end
          else
            fuzzy_insert_top(general_matches, candidate, keep_limit)
          end
        end
      end
      if (#recent_matches > 0 or #general_matches > 0) and system.get_time() - last_publish > 0.05 then publish(false) end
      slice_start = yield_if_over_budget(slice_start)
    end

    general_matches, matched_folders, folder_has_more = merge_folder_matches(
      general_matches, query, line, keep_limit, self.case_sensitive
    )

    publish(true)
  end)
end

function FSView:start_everything_path_search(query, scope, append)
  query = trim_query(query)
  if everything.state ~= "available" then
    core.log_quiet("Fuzzy Path Search: Everything search deferred; state=%s query_len=%d scoped=%s",
      tostring(everything.state), #query, tostring(scope ~= nil))
    probe_everything(self)
    return
  end

  everything.search_generation = everything.search_generation + 1
  local gen = everything.search_generation
  local count = fuzzy_searcher.everything_page_size or 80
  local folder_only = self.file_picker and self.file_picker.select == "folder"
  self.everything_loading = false
  self.everything_pending = folder_only and 1 or 2
  if folder_only then
    self.everything_file_results = {}
    self.everything_file_total = 0
    self.everything_file_offset = 0
    self.everything_file_has_more = false
  end
  self:defer_everything_loading(append and "Loading more Path Search results…" or "Searching Everything…")

  local function request_is_cancelled()
    return gen ~= everything.search_generation or active_view ~= self
  end

  local function finish_request(kind, ok, err, data, info)
    if request_is_cancelled() then return false end
    if not ok or type(data) ~= "table" then
      core.log_quiet("Fuzzy Path Search: Everything %s search failed query_len=%d error=%s status=%s data_type=%s",
        kind, #query, tostring(err), tostring(info and info.status or "unknown"), type(data))
      everything.state = "unavailable"
      everything.retry = true
      everything.search_generation = everything.search_generation + 1
      self.everything_folder_results = {}
      self.everything_file_results = {}
      self.everything_folder_total = 0
      self.everything_file_total = 0
      self.everything_folder_offset = 0
      self.everything_file_offset = 0
      self.everything_folder_has_more = false
      self.everything_file_has_more = false
      self.everything_pending = 0
      self:cancel_deferred_everything_loading()
      self.everything_loading = false
      self.loading_more = false
      self.everything_status = "Everything is unavailable. Showing direct folder contents."
      self.dirty = true
      self:schedule_update(true)
      return false
    end

    local total = tonumber(data.totalResults) or 0
    local out = append and (kind == "folder" and self.everything_folder_results or self.everything_file_results) or {}
    for _, item in ipairs(data.results or {}) do
      local r = everything_result_from_item(item, query, self.case_sensitive)
      local wanted = r and ((kind == "folder" and r.is_folder) or (kind == "file" and not r.is_folder))
      if wanted then out[#out+1] = r end
    end
    sort_path_results(out)
    if kind == "folder" then
      self.everything_folder_results = out
      self.everything_folder_total = total
      self.everything_folder_offset = (append and self.everything_folder_offset or 0) + #(data.results or {})
      self.everything_folder_has_more = self.everything_folder_offset < total
    else
      self.everything_file_results = out
      self.everything_file_total = total
      self.everything_file_offset = (append and self.everything_file_offset or 0) + #(data.results or {})
      self.everything_file_has_more = self.everything_file_offset < total
    end
    self.everything_pending = math.max(0, (self.everything_pending or 1) - 1)
    if self.everything_pending == 0 then
      self:cancel_deferred_everything_loading()
      self.everything_loading = false
      self.loading_more = false
    end
    if folder_only then
      self.everything_status = string.format("%d folders%s",
        #(self.everything_folder_results or {}), self.everything_folder_has_more and "+" or "")
    else
      self.everything_status = string.format("%d folders%s · %d files%s",
        #(self.everything_folder_results or {}), self.everything_folder_has_more and "+" or "",
        #(self.everything_file_results or {}), self.everything_file_has_more and "+" or "")
    end
    core.log_quiet("Fuzzy Path Search: Everything %s search ok query_len=%d shown=%d total=%d",
      kind, #query, #out, total)
    self.dirty = true
    self:schedule_update(true)
    return true
  end

  local function request(kind, params, on_success)
    http.get(everything_endpoint(), params, {
      timeout = 2,
      is_cancelled = request_is_cancelled,
      on_done = function(ok, err, data, info)
        if finish_request(kind, ok, err, data, info) and on_success then on_success() end
      end,
    })
  end

  local folder_offset = append and (self.everything_folder_offset or 0) or 0
  local file_offset = append and (self.everything_file_offset or 0) or 0
  core.log_quiet("Fuzzy Path Search: Everything searching query_len=%d scoped=%s append=%s",
    #query, tostring(scope ~= nil), tostring(append))
  request("folder", everything_folder_search_params(query, count, folder_offset, scope, self.case_sensitive), function()
    if not folder_only then
      local file_query = query
      if self.file_picker and self.file_picker.extension_query then
        file_query = trim_query(file_query .. " " .. self.file_picker.extension_query)
      end
      request("file", everything_file_search_params(file_query, count, file_offset, scope, self.case_sensitive))
    end
  end)
end

function FSView:clear_path_search_results(cancel_request)
  if cancel_request then everything.search_generation = everything.search_generation + 1 end
  self:cancel_deferred_everything_loading()
  self.everything_folder_results = {}
  self.everything_file_results = {}
  self.everything_folder_total = 0
  self.everything_file_total = 0
  self.everything_folder_offset = 0
  self.everything_file_offset = 0
  self.everything_folder_has_more = false
  self.everything_file_has_more = false
  self.everything_loading = false
  self.everything_pending = 0
  self.everything_status = ""
  self.path_search_query_key = nil
end

function path_search.native_results(scope, query, limit, picker)
  if not scope or not system.list_dir_info then return {}, {} end
  query = trim_query(query)
  if query:find("[/\\]", 1) then return {}, {} end
  limit = math.max(1, limit or 30)
  local scan_limit = math.max(limit, fuzzy_searcher.fuzzy_scan_limit or 10000)
  local folders, files = {}, {}
  local function matched_entries(entry_type)
    local is_folder = entry_type == "dir"
    local needs_scan = query ~= "" or (not is_folder and picker and picker.extensions)
    local entries = system.list_dir_info(scope, needs_scan and scan_limit or limit, entry_type)
    if type(entries) ~= "table" then return {} end

    local candidates, names = {}, {}
    for _, entry in ipairs(entries) do
      local extension = not is_folder and entry.name:match("%.([^./\\]+)$")
      if is_folder or not (picker and picker.extensions)
          or picker.extensions[tostring(extension or ""):lower()] then
        candidates[#candidates+1] = entry
        names[#names+1] = entry.name
      end
    end

    if query == "" then
      local matches = {}
      for index = 1, math.min(limit, #candidates) do
        matches[#matches+1] = { entry = candidates[index], score = 0, spans = {} }
      end
      return matches
    end

    local matches = {}
    for _, match in ipairs(fuzzy_native.filter(names, query, {
      mode = "path", limit = limit, spans = true,
      case_sensitive = picker and picker.case_sensitive,
    })) do
      matches[#matches+1] = {
        entry = candidates[match.index],
        score = match.score or 0,
        spans = match.spans or {},
      }
    end
    return matches
  end

  local function append_matches(matches, is_folder, target)
    for _, match in ipairs(matches) do
      local entry = match.entry
      local path = common.normalize_path(scope .. PATHSEP .. entry.name)
      local info = not is_folder and project_files.info(path) or nil
      target[#target+1] = {
        kind = "path",
        label = path,
        path = path,
        file = is_folder and nil or path,
        project = is_folder and path or nil,
        is_folder = is_folder,
        source = "filesystem",
        query = query,
        match_score = match.score,
        match_spans = offset_spans(match.spans, #path - #entry.name),
        size_label = is_folder and "" or format_size(info and info.size),
        modified_label = info and info.modified and compact_age(info.modified) or "",
      }
    end
  end
  append_matches(matched_entries("dir"), true, folders)
  if not (picker and picker.select == "folder") then
    append_matches(matched_entries("file"), false, files)
  end
  sort_path_results(folders)
  sort_path_results(files)
  return folders, files
end

function path_search.recent_project_results(query, scope, limit, case_sensitive)
  ensure_recent_project_times()
  local candidates, records = {}, {}
  for _, project in ipairs(fuzzy_searcher.projects.list(get_recent_projects(), recent_project_times)) do
    local path = project.path
    if not scope or common.path_equals(path, scope) or common.path_belongs_to(path, scope) then
      candidates[#candidates+1], records[path] = path, project
    end
  end

  -- Scratch is not a folder that the user knows, so only its name matches.
  local function text(path)
    return records[path].scratch and fuzzy_searcher.project_look.name(records[path]) or display_root(path)
  end
  local matches = trim_query(query) == "" and nil or fuzzy_filter(candidates, query, limit + 1, text, case_sensitive)
  local out = {}
  local hidden = false
  if matches then
    for i, match in ipairs(matches) do
      if i > limit then hidden = true break end
      local path = match.item
      out[#out+1] = {
        kind = "project", label = match.text, project = path, path = path, sidebar = records[path],
        query = query, match_spans = match.spans, is_folder = true, path_search = true,
      }
    end
  else
    for i, path in ipairs(candidates) do
      if i > limit then hidden = true break end
      out[#out+1] = {
        kind = "project", label = text(path), project = path, path = path, sidebar = records[path],
        query = query, match_spans = {}, is_folder = true, path_search = true,
      }
    end
  end
  return out, hidden
end

function path_search.append_sections(out, projects, folders, files, limit)
  local project_keys = {}
  for _, project in ipairs(projects) do
    local key = common.path_compare_key(project.path or project.project)
    if key then project_keys[key] = true end
  end
  local unique_folders = {}
  for _, folder in ipairs(folders) do
    local key = common.path_compare_key(folder.path or folder.project)
    if not key or not project_keys[key] then unique_folders[#unique_folders+1] = folder end
  end
  folders = unique_folders
  local folder_budget = #files == 0 and limit or math.max(1, math.floor(limit * 0.4))
  if #projects > 0 and #folders > 0 and limit >= 2 then folder_budget = math.max(2, folder_budget) end
  local folder_count = 0
  local hidden = false
  if #projects > 0 or #folders > 0 then
    out[#out+1] = { header = true, label = "Folders" }
    local project_budget = #folders > 0 and math.max(0, folder_budget - 1) or folder_budget
    for _, result in ipairs(projects) do
      if folder_count >= project_budget then hidden = true break end
      out[#out+1] = result
      folder_count = folder_count + 1
    end
    for _, result in ipairs(folders) do
      if folder_count >= folder_budget then hidden = true break end
      out[#out+1] = result
      folder_count = folder_count + 1
    end
  end

  local file_budget = math.max(1, limit - folder_count)
  if #files > 0 then
    out[#out+1] = { header = true, label = "Files" }
    for i = 1, math.min(file_budget, #files) do out[#out+1] = files[i] end
    if #files > file_budget then hidden = true end
  end
  return hidden
end

function path_search.file_picker_candidate(picker, result)
  if not picker or not result or result.header or result.create_path then return nil end
  local path = result.path or result.project or result.abs_path or result.file
  if not path then return nil end
  local is_folder = result.is_folder == true
    or result.kind == "folder" or result.kind == "project"
  if not is_folder and picker.select == "folder" then return nil end
  if not is_folder and picker.extensions then
    local extension = tostring(path):match("%.([^./\\]+)$")
    if not picker.extensions[tostring(extension or ""):lower()] then return nil end
  end
  return { path = path, type = is_folder and "folder" or "file" }
end

function path_search.file_picker_accepts(picker, candidate)
  return candidate and (picker.select == "any" or picker.select == candidate.type)
end

function path_search.filter_file_picker_results(results, picker)
  if not picker then return results end
  local out, pending_header = {}, nil
  for _, result in ipairs(results or {}) do
    if result.header then
      pending_header = result
    elseif path_search.file_picker_candidate(picker, result) then
      if pending_header then
        out[#out + 1] = pending_header
        pending_header = nil
      end
      out[#out + 1] = result
    end
  end
  return out
end

---Return the result for a typed path, true while its information is read, and the path plan.
function FSView:direct_path_for(base, line, col, wait)
  local direct, pending, create = path_search.direct_result(base, line, col, self.case_sensitive, wait)
  -- While the user types a new name, each new path is read. Its Create Path Result stays in place during the read,
  -- so the rows do not move. Enter reads the path before it acts.
  local top = self.results[1]
  if pending and top and top.create_path then direct = create end
  local path_plan = path_search.plan(base, { include_ignored = self.include_ignored })
  if direct and direct.exact_path and direct.is_folder and not path_plan.external then
    direct.kind = "folder"
    direct.project = nil
    direct.path_search = nil
  end
  return direct, pending, path_plan
end

function FSView:refresh_normal(base, line, col, reset_selection, force_refresh)
  local limit = self:result_limit()
  local direct, direct_pending, path_plan = self:direct_path_for(base, line, col)
  self.direct_path_result, self.direct_path_pending = direct, direct_pending
  self.direct_path_query = { base = base, line = line, col = col }
  self.path_search_active = path_plan.external == true
  local mode = path_plan.mode
  base = path_plan.query or ""

  local out = {}
  self.has_more = false
  local bare_path_search = false
  if not path_plan.external and not path_plan.project_scope and self.path_search_query_key then
    self:clear_path_search_results(true)
  end

  local function add_file_results(query, max_items)
    if max_items <= 0 then self.has_more = true; return end

    if trim_query(query) == "" and not line and not native_file_index_ready() then
      local recent_matches, skip_keys = collect_recent_file_matches(query, line, self.case_sensitive)
      local general_matches = {}
      for _, item in ipairs(get_files()) do
        local key = file_result_key(item)
        if key and not skip_keys[key] then
          general_matches[#general_matches+1] = { item = item, text = item, score = 0, spans = {} }
          if #general_matches > max_items then break end
        end
      end
      local folder_match_count, folder_has_more
      general_matches, folder_match_count, folder_has_more = merge_folder_matches(
        general_matches, query, line, max_items + 1, self.case_sensitive
      )
      table.sort(general_matches, function(a, b) return fuzzy_result_better(a, b) end)
      local rows, hidden = build_sectioned_file_results(recent_matches, general_matches, max_items, query, line)
      out = rows
      self.has_more = hidden or folder_has_more or #general_matches > max_items
      return
    end

    self:start_file_search(query, line, reset_selection)
    return "async"
  end

  local function add_command_results(query, max_items)
    if max_items <= 0 then self.has_more = true; return end

    if trim_query(query) == "" then
      local candidates = {}
      local recent_index = {}
      for index, name in ipairs(recent_commands) do recent_index[name] = index end
      for _, name in ipairs(self.palette_commands) do
        if fuzzy_searcher.command_use_count(name) > 0 or recent_index[name] then
          candidates[#candidates + 1] = {
            name = name,
            count = fuzzy_searcher.command_use_count(name),
            recent_index = recent_index[name] or math.huge,
            opens_view = command.get_metadata(name).opens_view == true,
          }
        end
      end
      table.sort(candidates, function(a, b)
        if (a.recent_index == 1) ~= (b.recent_index == 1) then
          return a.recent_index == 1
        end
        if a.count ~= b.count then return a.count > b.count end
        if a.opens_view ~= b.opens_view then return a.opens_view end
        if a.recent_index ~= b.recent_index then return a.recent_index < b.recent_index end
        return a.name < b.name
      end)
      for index, candidate in ipairs(candidates) do
        if index > max_items then self.has_more = true; break end
        local name = candidate.name
        out[#out+1] = { kind = "command", label = name, command = name, query = query, match_spans = {}, recent = true, info = command_preview_info(name), status = command_status_parts(name, self) }
      end
      return
    end

    local commands = get_commands(self)
    local matches = fuzzy_filter(commands, query, #commands, fuzzy_searcher.command_search_text, self.case_sensitive)
    table.sort(matches, function(a, b)
      local a_opens = command.get_metadata(a.item).opens_view == true
      local b_opens = command.get_metadata(b.item).opens_view == true
      -- Preserve match quality, then give familiar commands a bounded boost.
      -- View Openers keep a small advantage when text and usage are similar.
      local a_score = a.score + math.floor(#a.text / 8) + fuzzy_searcher.command_use_bonus(a.item)
        + (a_opens and 100 or 0)
      local b_score = b.score + math.floor(#b.text / 8) + fuzzy_searcher.command_use_bonus(b.item)
        + (b_opens and 100 or 0)
      if a_score == b_score then return a.item < b.item end
      return a_score > b_score
    end)
    for i, match in ipairs(matches) do
      if i > max_items then self.has_more = true; break end
      local name = match.item
      local identifier = name
      local _, identifier_spans = fuzzy_match(query, identifier, self.case_sensitive)
      out[#out+1] = { kind = "command", label = identifier, command = name, query = query, match_spans = identifier_spans or {}, info = command_preview_info(name), status = command_status_parts(name, self) }
    end
  end

  local async
  if mode == ">" then
    kill_file_search()
    add_command_results(base, limit)
  elseif mode == "$" then
    kill_file_search()
    self:start_symbol_search(base, reset_selection)
    return
  elseif mode == "$$" then
    kill_file_search()
    self:start_current_buffer_symbol_search(base, reset_selection)
    return
  elseif path_plan.off_machine then
    kill_file_search()
    out[1] = path_search.machine_folder_row(path_plan.query)
  elseif path_plan.external or path_plan.project_scope then
    kill_file_search()
    local query = fuzzy_searcher.path_match_query(base)
    local scope = path_plan.scope
    bare_path_search = path_plan.explicit and query == "" and not scope
    local projects, projects_hidden = {}, false
    if not path_plan.project_scope then
      projects, projects_hidden = path_search.recent_project_results(query, scope, limit, self.case_sensitive)
    end

    if bare_path_search then
      if self.path_search_query_key then self:clear_path_search_results(true) end
      for i = 1, math.min(limit, #projects) do out[#out+1] = projects[i] end
      self.has_more = projects_hidden
      self.everything_status = ""
    else
      if everything.state == "unknown" then probe_everything(self) end
      if everything.state == "available" then
        local everything_key = table.concat({ "paths", scope or "", query,
          self.case_sensitive and "case" or "fold" }, "\0")
        if self.path_search_query_key ~= everything_key then
          self:clear_path_search_results(false)
          self.path_search_query_key = everything_key
          self:start_everything_path_search(query, scope, false)
        elseif force_refresh and self.loading_more
        and (self.everything_folder_has_more or self.everything_file_has_more)
        and not self.everything_loading then
          self:start_everything_path_search(query, scope, true)
        elseif self.loading_more then
          self.loading_more = false
        end
      else
        if self.path_search_query_key then self:clear_path_search_results(true) end
        self.loading_more = false
        self.everything_status = everything.state == "probing"
          and "Checking Everything HTTP server…"
          or (scope and "Everything is unavailable. Showing direct folder contents."
            or "Everything is unavailable. Type an absolute path to browse files and folders.")
      end

      local folders = self.everything_folder_results or {}
      local files = self.everything_file_results or {}
      if everything.state ~= "available" then
        folders, files = path_search.native_results(scope, query, limit, self.file_picker)
      end
      if path_plan.project_scope then
        for _, result in ipairs(folders) do
          result.kind = "folder"
          result.project = nil
          result.path_search = nil
        end
        for _, result in ipairs(files) do
          result.abs_path = result.path or result.file
        end
      end
      if line then
        for _, result in ipairs(files) do result.line = line end
      end
      local sections_hidden = path_search.append_sections(out, projects, folders, files, limit)
      self.has_more = projects_hidden or sections_hidden
        or self.everything_folder_has_more or self.everything_file_has_more
    end
  else
    -- File Search fetches all its rows for each query, so it shows them all and does not page.
    async = add_file_results(base, self:max_result_limit())
    if async then return end
    kill_file_search()
  end

  self:cancel_deferred_loading_feedback()

  out = path_search.prepend_direct(out, direct)
  out = path_search.filter_file_picker_results(out, self.file_picker)

  if path_plan.off_machine then
    self.status = path_search.OFF_MACHINE
  elseif path_plan.external then
    if bare_path_search then
      local count = 0
      for _, r in ipairs(out) do if r.kind == "project" then count = count + 1 end end
      self.status = string.format(count == 1 and "%d Project" or "%d Projects", count)
    else
      local scope_label = path_plan.scope and (" · " .. path_plan.scope) or ""
      self.status = (self.everything_status or "") .. scope_label
    end
  elseif path_plan.project_scope then
    local scope_label = path_plan.scope and (" · " .. path_plan.scope) or ""
    self.status = (self.everything_status or "") .. scope_label
  elseif mode == ">" then
    self.status = string.format("%d commands", #self.palette_commands)
  elseif fuzzy_searcher.files_indexing then
    self.status = string.format("Indexing files… %d available", file_index_count())
  else
    self.status = fuzzy_searcher.index_label(file_index_count(), folder_index_count())
  end
  if self.file_picker then
    local labels = { any = "Select a file or folder", file = "Select a file", folder = "Select a folder" }
    local label = self.file_picker.label or labels[self.file_picker.select]
    self.status = label .. (self.status ~= "" and (" · " .. self.status) or "")
  end

  if (path_plan.external or path_plan.project_scope)
    and (self.everything_pending or 0) > 0
    and #out == 0 and not direct then
    return
  end

  self.results = out
  self.hovered_result = nil
  if reset_selection then
    self.selected = 1
    self.viewport_offset = 1
  elseif self.pending_select_index then
    self.selected = common.clamp(self.pending_select_index, 1, math.max(1, #out))
    self.pending_select_index = nil
  else
    self.selected = common.clamp(self.selected, 1, math.max(1, #out))
  end
  if self.results[self.selected] and self.results[self.selected].header then self:select_delta(1) end
  self:skip_create_path_row()
  self:ensure_selection_visible()
end

function fuzzy_searcher.result_file_key(r)
  local file = tostring(r and (r.abs_path or r.file) or "")
  if file == "" then return "" end
  return common.path_compare_key(file)
end

function fuzzy_searcher.grep_order.result_key(r)
  local file_key = fuzzy_searcher.result_file_key(r)
  if file_key == "" then return nil end
  return file_key .. "\0" .. tostring(r.line or "")
end

function fuzzy_searcher.grep_order.better(a, b)
  local ap, bp = a.path_match_class or 0, b.path_match_class or 0
  if ap ~= bp then return ap > bp end

  local as, bs = a.fuzzy_score or 0, b.fuzzy_score or 0
  if as ~= bs then return as > bs end

  local aps, bps = a.path_score or 0, b.path_score or 0
  if aps ~= bps then return aps > bps end

  -- Most searches look for code, so a file goes before a Terminal with the same score.
  if (a.terminal == nil) ~= (b.terminal == nil) then return a.terminal == nil end

  local af, bf = fuzzy_searcher.result_file_key(a), fuzzy_searcher.result_file_key(b)
  if af ~= bf then return af < bf end

  local al, bl = tonumber(a.line) or 0, tonumber(b.line) or 0
  if al ~= bl then return al < bl end

  local ac, bc = tonumber(a.col) or 0, tonumber(b.col) or 0
  if ac ~= bc then return ac < bc end

  return tostring(a.text or "") < tostring(b.text or "")
end

-- Keep ranked rows together within one score band. Text Search also limits
-- each group and orders its lines; symbols keep their relevance order.
function fuzzy_searcher.group_file_results(sorted, within_file_less, max_burst)
  local out, used = {}, {}
  local buckets, bucket_positions = {}, {}
  -- Index each file group once. The old full-tail scan made completion work
  -- quadratic and caused a visible UI stall on broad searches.
  for i, result in ipairs(sorted) do
    local file = fuzzy_searcher.result_file_key(result)
    if file ~= "" then
      local key = file .. "\0" .. tostring(result.path_match_class or 0)
      local bucket = buckets[key] or {}
      buckets[key] = bucket
      bucket[#bucket+1] = i
      bucket_positions[i] = #bucket
    end
  end

  for i, anchor in ipairs(sorted) do
    if not used[i] then
      used[i] = true
      local group = { anchor }

      local anchor_file = fuzzy_searcher.result_file_key(anchor)
      local anchor_score = anchor.fuzzy_score or 0
      local anchor_path_class = anchor.path_match_class or 0
      local pulled = 1
      if anchor_file ~= "" then
        local key = anchor_file .. "\0" .. tostring(anchor_path_class)
        local bucket = buckets[key] or {}
        for bucket_index = (bucket_positions[i] or #bucket) + 1, #bucket do
          local j = bucket[bucket_index]
          local candidate = sorted[j]
          if anchor_score - (candidate.fuzzy_score or 0) > fuzzy_searcher.SAME_FILE_SCORE_SLACK then
            break
          end
          if not used[j] then
            group[#group+1] = candidate
            used[j] = true
            pulled = pulled + 1
            if max_burst and pulled >= max_burst then break end
          end
        end
      end
      if within_file_less then table.sort(group, within_file_less) end
      for _, result in ipairs(group) do out[#out+1] = result end
    end
  end
  return out
end

function fuzzy_searcher.grep_order.within_file_less(a, b)
  local ab, bb = a.boundary_score or 0, b.boundary_score or 0
  if ab ~= bb then return ab > bb end
  local al, bl = tonumber(a.line) or 0, tonumber(b.line) or 0
  if al ~= bl then return al < bl end
  local ac, bc = tonumber(a.col) or 0, tonumber(b.col) or 0
  if ac ~= bc then return ac < bc end
  local as, bs = a.fuzzy_score or 0, b.fuzzy_score or 0
  if as ~= bs then return as > bs end
  return tostring(a.text or "") < tostring(b.text or "")
end

function fuzzy_searcher.grep_order.results(results)
  local out = {}
  for i, result in ipairs(results or {}) do out[i] = result end
  table.sort(out, fuzzy_searcher.grep_order.better)
  return fuzzy_searcher.group_file_results(out,
    fuzzy_searcher.grep_order.within_file_less, fuzzy_searcher.grep_order.SAME_FILE_MAX_BURST)
end

function fuzzy_searcher.grep_order.worse(a, b)
  return fuzzy_searcher.grep_order.better(b, a)
end

function fuzzy_searcher.grep_order.retain_top(heap, candidate, limit)
  limit = math.max(1, math.floor(tonumber(limit) or 1))
  if #heap < limit then
    local pos = #heap + 1
    while pos > 1 do
      local parent = math.floor(pos / 2)
      if not fuzzy_searcher.grep_order.worse(candidate, heap[parent]) then break end
      heap[pos] = heap[parent]
      pos = parent
    end
    heap[pos] = candidate
    return true
  end

  if not fuzzy_searcher.grep_order.better(candidate, heap[1]) then return false end
  local pos, count = 1, #heap
  while pos * 2 <= count do
    local child = pos * 2
    if child < count and fuzzy_searcher.grep_order.worse(heap[child + 1], heap[child]) then child = child + 1 end
    if not fuzzy_searcher.grep_order.worse(heap[child], candidate) then break end
    heap[pos] = heap[child]
    pos = child
  end
  heap[pos] = candidate
  return true
end

-- Text Search also searches Terminals, unless a path or a line number limits it to files.
function fuzzy_searcher.searches_terminals(base, line)
  return not line and (base == "" or base:sub(1, 1) == ">")
end

-- A fuzzy text search job whose lines come from Terminals.
function fuzzy_searcher.terminal_grep_job(matcher, alive)
  local job = { key = "terminals", seed = matcher.seed, lines = {}, scanned = 0, done = false }
  local function wake()
    for thread_key in pairs(job.wake_threads or {}) do core.wake_thread(thread_key) end
  end
  job.thread_key = core.add_thread(function()
    fuzzy_searcher.terminals.search(matcher, function(source)
      job.scanned = job.scanned + 1
      job.lines[#job.lines + 1] = source
      wake()
    end, alive, fuzzy_searcher.fuzzy_scan_limit)
    job.done = true
    wake()
  end)
  return job
end

function FSView:start_grep_fuzzy_stream(base, line, grep, terms, scope, root, gen, scope_meta, scope_plan)
  -- Grep results are streamed asynchronously. Do not page them by clearing and
  -- restarting the search while the user scrolls; publish a growing stable
  -- prefix and let selection stop naturally at the currently available end.
  local limit = self:max_result_limit()
  local tokens = terms_to_legacy_tokens(terms)
  local roots = type(root) == "table" and root or { { path = root } }
  local jobs, added_jobs = {}, {}
  local processed
  local stream_thread_key
  local function add_job(job)
    if job and not added_jobs[job.key] then
      jobs[#jobs + 1] = job
      added_jobs[job.key] = true
      if processed then processed[job.key] = processed[job.key] or 0 end
      if stream_thread_key then
        job.wake_threads = job.wake_threads or {}
        job.wake_threads[stream_thread_key] = true
        if job.done then core.wake_thread(stream_thread_key) end
      end
    end
  end
  local function add_scope_jobs(batch)
    for _, root_entry in ipairs(roots) do
      local root_scope = scope_for_root(batch, root_entry.path)
      if not batch or #root_scope > 0 then
        local argument_batches = batch and fuzzy_searcher.grep_argument_batches(root_scope)
          or { false }
        for _, argument_scope in ipairs(argument_batches) do
          if argument_scope == false then argument_scope = nil end
          local job, preferred_job = ensure_fuzzy_grep_job(
            root_entry.path, argument_scope, tokens, self.include_ignored == true,
            self.case_sensitive
          )
          add_job(job)
          add_job(preferred_job)
        end
      end
    end
  end
  add_scope_jobs(scope)
  if #jobs == 0 then return end

  -- A job is useful only while it contributes to the active query. Retaining
  -- every prefix typed into the prompt otherwise leaves multiple rg processes
  -- and their line caches alive until the picker closes.
  for key, job in pairs(fuzzy_grep_jobs) do
    if not added_jobs[key] then
      job.cancelled = true
      if job.stream then job.stream:cancel() end
      fuzzy_grep_jobs[key] = nil
      core.log_quiet("Fuzzy grep: retired obsolete job %s", tostring(job.seed))
    end
  end
  local exact_results = #terms == 1 and not terms[1].exact and trim_query(grep):lower() == terms[1].text
  local fuzzy_query = terms_fuzzy_query(terms)
  local matcher = fuzzy_searcher.compile_grep(grep, self.case_sensitive)
  if fuzzy_searcher.searches_terminals(base, line) then
    add_job(fuzzy_searcher.terminal_grep_job(matcher, function()
      return gen == grep_generation and active_view == self
    end))
  end
  local initial_settle_seconds = 0.10
  local initial_settle_visible_multiplier = 2

  local function jobs_label()
    local names, seen = {}, {}
    for _, s in ipairs(jobs) do
      if not seen[s.seed] then
        names[#names+1] = s.seed
        seen[s.seed] = true
      end
    end
    return table.concat(names, "/")
  end

  local loading_status = exact_results and string.format("Searching '%s'…", jobs_label())
    or string.format("Expanding fuzzy text search from '%s'…", jobs_label())
  self:defer_loading_feedback(loading_status)

  stream_thread_key = core.add_thread(function()
    core.log_quiet("Fuzzy grep stream started generation=%d jobs=%d", gen, #jobs)
    local base_query = scope_meta and scope_meta.query or (base:sub(1, 1) == ">" and "" or base)
    local candidates, candidate_seen = {}, {}
    processed = {}
    for _, s in ipairs(jobs) do processed[s.key] = 0 end
    local max_candidates = fuzzy_searcher.fuzzy_candidate_limit or 500
    max_candidates = math.max(1, max_candidates, limit)
    local matched_candidate_count = 0
    local candidate_version = 0
    local slice_start = system.get_time()
    local stream_started = system.get_time()
    local last_publish = 0
    local published_candidate_version = 0
    local first_publish_done = false
    local initial_candidate_target = math.max(
      20,
      self:list_metrics().result_rows * initial_settle_visible_multiplier
    )
    local committed_results, committed_keys = {}, {}

    local function commit_visible_prefix()
      local existing = self.own_results or {}
      if #existing == 0 then return end
      local metrics = self:list_metrics()
      local visible_bottom = math.min(
        #existing,
        math.max(0, (self.viewport_offset or 1) + metrics.result_rows - 1)
      )
      for i = 1, visible_bottom do
        local r = existing[i]
        local key = fuzzy_searcher.grep_order.result_key(r)
        if key and not committed_keys[key] then
          committed_keys[key] = true
          committed_results[#committed_results+1] = r
        end
      end
    end

    local function initial_publish_ready(final)
      if final or first_publish_done then return true end
      if #candidates >= initial_candidate_target then return true end
      return #candidates > 0 and system.get_time() - stream_started >= initial_settle_seconds
    end

    local function add_candidate(source)
      if line and not line_exists(source.file, line) then return end
      local key = tostring(source.abs_path or source.file) .. ":" .. tostring(source.line)
      if candidate_seen[key] then return end

      local match = matcher.match(source.text or "")
      if not match then return end
      local r = common.merge(match, {
        kind = "grep",
        file = source.file,
        abs_path = source.abs_path,
        terminal = source.terminal,
        root_label = source.root_label,
        root_role = source.root_role,
        root_id = source.root_id,
        prefix_span = source.prefix_span,
        rank_penalty = source.rank_penalty,
        line = source.line,
        col = source.col,
        text = source.text,
        exact = exact_results,
        grep_query = grep,
        case_sensitive = self.case_sensitive,
        fuzzy_query = fuzzy_query,
        base_query = base_query,
      })
      local current_scope_meta = scope_plan and scope_plan.meta or scope_meta
      local scope_key = source.abs_path and common.path_compare_key(source.abs_path)
      local path_info = scope_key and current_scope_meta and current_scope_meta.by_path
        and current_scope_meta.by_path[scope_key]
      if path_info then
        r.path_match_class = path_info.match_class
        r.path_score = path_info.score
      elseif base_query ~= "" then
        local path_score = fuzzy_match_file_fast(base_query, r.file, self.case_sensitive)
        r.path_match_class = fuzzy_searcher.grep_order.path_match_class(base_query, r.file, self.case_sensitive)
        r.path_score = path_score or 0
      else
        r.path_match_class = fuzzy_searcher.grep_order.PATH_NONE
        r.path_score = 0
      end
      if base_query ~= "" then
        local _, file_spans = fuzzy_match_file_fast(base_query, r.file, self.case_sensitive)
        r.file_spans = file_spans or {}
      end

      candidate_seen[key] = true
      matched_candidate_count = matched_candidate_count + 1
      if fuzzy_searcher.grep_order.retain_top(candidates, r, max_candidates) then
        candidate_version = candidate_version + 1
      end
    end

    local function job_stats()
      local running, truncated, scanned, failed = false, false, 0, nil
      for _, s in ipairs(jobs) do
        running = running or not s.done
        truncated = truncated or s.truncated
        scanned = scanned + (s.scanned or 0)
        failed = failed or s.error
      end
      return running, truncated, scanned, failed
    end

    local function publish(final)
      if gen ~= grep_generation or active_view ~= self then return false end
      if not initial_publish_ready(final) then return true end
      if self:holds_saved_screen() then
        if not final then return true end
        for _, r in ipairs(self:seen_saved_rows(candidates)) do
          local key = fuzzy_searcher.grep_order.result_key(r)
          if not committed_keys[key] then
            committed_keys[key] = true
            committed_results[#committed_results+1] = r
          end
        end
      end
      if first_publish_done then commit_visible_prefix() end

      local selected_key = self.selection_moved
        and fuzzy_searcher.grep_order.result_key(self.results and self.results[self.selected])

      local running, truncated, scanned, failed = job_stats()
      local tail = {}
      for _, candidate in ipairs(candidates) do
        local key = fuzzy_searcher.grep_order.result_key(candidate)
        if key and not committed_keys[key] then tail[#tail+1] = candidate end
      end
      tail = fuzzy_searcher.grep_order.results(tail)

      local out, emitted = {}, {}
      for _, r in ipairs(committed_results) do
        local key = fuzzy_searcher.grep_order.result_key(r)
        if key and not emitted[key] then
          out[#out+1] = r
          emitted[key] = true
          if #out >= limit then break end
        end
      end
      if #out < limit then
        for _, r in ipairs(tail) do
          local key = fuzzy_searcher.grep_order.result_key(r)
          if key and not emitted[key] then
            out[#out+1] = r
            emitted[key] = true
            if #out >= limit then break end
          end
        end
      end

      local scope_pending = scope_plan and (
        not scope_plan.complete or scope_plan.searched < #scope_plan.files
      )
      local has_more = matched_candidate_count > limit or running or truncated or scope_pending
      local fuzzy_count = matched_candidate_count
      local status
      if final and failed then
        -- A search that did not finish does not tell that no text matches.
        status = "Text Search failed: " .. failed
      elseif exact_results then
        if final then
          status = fuzzy_count == 0 and "No exact matches" or truncated
            and string.format("%d exact matches — limited scan from '%s'", fuzzy_count, jobs_label())
            or string.format("%d exact matches", fuzzy_count)
        elseif fuzzy_count == 0 then
          status = string.format("Searching exact text matches… scanning '%s'… %d lines", jobs_label(), scanned)
        else
          status = string.format("%d exact matches — scanning '%s'… %d lines", fuzzy_count, jobs_label(), scanned)
        end
      elseif final then
        status = fuzzy_count == 0 and "No fuzzy matches" or truncated
          and string.format("%d fuzzy matches — limited scan from '%s'", fuzzy_count, jobs_label())
          or string.format("%d fuzzy matches", fuzzy_count)
      elseif fuzzy_count == 0 then
        status = string.format("Searching fuzzy text matches… scanning '%s'… %d lines", jobs_label(), scanned)
      else
        status = string.format("%d fuzzy matches — scanning '%s'… %d lines", fuzzy_count, jobs_label(), scanned)
      end
      if scope_plan and not final then
        if scope_plan.complete then
          status = status .. string.format(
            " — searched %d of %d files", scope_plan.searched, #scope_plan.files
          )
        else
          status = status .. string.format(" — searched %d+ files", scope_plan.searched)
        end
      end
      self:cancel_deferred_loading_feedback()
      self.own_results = out
      self.results = fuzzy_searcher.other_projects.with_rows(self, out)
      self.has_more = has_more
      local count = math.max(1, #self.results)
      if self.pending_select_index then
        self.selected = common.clamp(self.pending_select_index, 1, count)
        self.pending_select_index = nil
      elseif selected_key then
        local selected_index
        for i, result in ipairs(self.results) do
          if fuzzy_searcher.grep_order.result_key(result) == selected_key then selected_index = i; break end
        end
        self.selected = selected_index or common.clamp(self.selected, 1, count)
      else
        self.selected = self.selection_moved and common.clamp(self.selected, 1, count) or 1
      end
      if self.results[self.selected] and self.results[self.selected].header then self:select_delta(1) end
      self.viewport_offset = common.clamp(self.viewport_offset, 1, count)
      self:ensure_selection_visible()
      self.status = status
      if final and matched_candidate_count > #candidates then
        core.log_quiet("Fuzzy grep: ranked best %d of %d matching lines", #candidates, matched_candidate_count)
      end
      if final then
        core.log_quiet(
          "Fuzzy grep: finalized stable prefix=%d shown=%d",
          #committed_results, #out
        )
      end
      self:schedule_update(true)
      last_publish = system.get_time()
      published_candidate_version = candidate_version
      first_publish_done = true
      commit_visible_prefix()
      return true
    end

    while gen == grep_generation and active_view == self do
      local all_done = true
      for _, s in ipairs(jobs) do
        while (processed[s.key] or 0) < #s.lines do
          processed[s.key] = (processed[s.key] or 0) + 1
          add_candidate(s.lines[processed[s.key]])
          if candidate_version ~= published_candidate_version
            and #candidates > 0
            and system.get_time() - last_publish > 0.04
            and initial_publish_ready(false) then
            publish(false)
          end
          slice_start = yield_if_over_budget(slice_start)
        end
        if not s.done and s.thread_key then core.wake_thread(s.thread_key) end
        if not s.done or (processed[s.key] or 0) < #s.lines then all_done = false end
      end

      if candidate_version ~= published_candidate_version
        and #candidates > 0
        and system.get_time() - last_publish > 0.08
        and initial_publish_ready(false) then
        publish(false)
      end
      if all_done and scope_plan then
        scope_plan.searched = scope_plan.next_index - 1
        local next_scope = fuzzy_searcher.next_grep_scope_batch(scope_plan)
        scope_meta = scope_plan.meta
        if next_scope then
          core.log_quiet(
            "Fuzzy grep stream continuing generation=%d searched=%d next=%d",
            gen, scope_plan.searched, #next_scope
          )
          add_scope_jobs(next_scope)
          all_done = false
        end
      end
      if all_done then break end
      coroutine.yield(1 / config.fps)
      slice_start = system.get_time()
    end

    if gen ~= grep_generation or active_view ~= self then
      core.log_quiet(
        "Fuzzy grep stream stopped generation=%d current=%d active=%s",
        gen, grep_generation, tostring(active_view == self)
      )
      for _, job in ipairs(jobs) do
        if job.wake_threads then job.wake_threads[stream_thread_key] = nil end
      end
      return
    end
    core.log_quiet("Fuzzy grep stream finished generation=%d matches=%d", gen, matched_candidate_count)
    publish(true)
    for _, job in ipairs(jobs) do
      if job.wake_threads then job.wake_threads[stream_thread_key] = nil end
    end
  end)
  for _, job in ipairs(jobs) do
    job.wake_threads = job.wake_threads or {}
    job.wake_threads[stream_thread_key] = true
    if job.done then core.wake_thread(stream_thread_key) end
  end
end

function FSView:start_grep(base, line, grep)
  grep_generation = grep_generation + 1
  local gen = grep_generation
  kill_file_search()
  kill_grep()
  self.own_results = nil

  self.loading_more = false
  self.loaded_limit = self:max_result_limit()
  if grep == "" then
    self:cancel_deferred_loading_feedback()
    self.results = {}
    self.selected = 1
    self.viewport_offset = 1
    self.hovered_result = nil
    self.has_more = false
    self.status = "Type text after # to search inside files"
    self:schedule_update(true)
    return
  end
  self:defer_loading_feedback("Searching exact text matches…")
  -- A path or a line number limits Text Search to this Project's files.
  if fuzzy_searcher.searches_terminals(base, line) then
    fuzzy_searcher.other_projects.request(self, "text", grep)
  end

  local limit = self:max_result_limit()
  local roots = project_paths.search_roots("grep")
  local scope, scope_meta, scope_plan = nil, nil, nil
  if base ~= "" or line then
    ensure_file_index()
    scope_plan = fuzzy_searcher.new_grep_scope_plan(base, line, self.case_sensitive)
    scope = fuzzy_searcher.next_grep_scope_batch(scope_plan)
    scope_meta = scope_plan.meta
    if not scope then
      self:cancel_deferred_loading_feedback()
      self.results = {}
      self.selected = 1
      self.viewport_offset = 1
      self.hovered_result = nil
      self.has_more = scope_meta and scope_meta.indexing or false
      self.status = self.has_more and "Indexing files for path scope…" or "No files in scope"
      self:schedule_update(true)
      return
    end
  end

  local query = grep
  local exact_query = quoted_exact_query(grep)
  if exact_query and exact_query ~= "" then grep = exact_query end

  local terms = parse_code_search_terms(grep, self.case_sensitive)
  if not exact_query and #terms > 1 then
    self:start_grep_fuzzy_stream(
      base, line, grep, terms, scope, roots, gen, scope_meta, scope_plan
    )
    return
  end

  local literal = fuzzy_searcher.search.literal_query(grep, self.case_sensitive)
  local pattern = literal:pattern()

  core.add_thread(function()
    local results_started = false
    local candidates = {}
    local matched_count = 0
    -- A search that did not finish does not tell that no text matches.
    local search_error
    local slice_started = system.get_time()
    local slice_yields = 0
    local last_progress_status = 0
    local stable_prefix_count = 0
    -- This Project's rows. Other Projects' rows follow them.
    local shown = {}
    local function remember_visible_prefix()
      if #shown == 0 or self:holds_saved_screen() then return end
      local visible_bottom = math.min(
        #shown,
        (self.viewport_offset or 1) + self:list_metrics().result_rows - 1
      )
      stable_prefix_count = math.max(stable_prefix_count, visible_bottom)
    end
    local function yield_if_due()
      local now = system.get_time()
      if now - slice_started < EXACT_GREP_SLICE_SECONDS then return end
      slice_yields = slice_yields + 1
      if results_started and now - last_progress_status >= 0.05 then
        self.status = string.format("%d exact matches — searching…", matched_count)
        self.has_more = matched_count > #shown
        self:schedule_update(true)
        last_progress_status = now
      end
      coroutine.yield(0)
      slice_started = system.get_time()
    end
    local function begin_results()
      if results_started then return end
      results_started = true
      self:cancel_deferred_loading_feedback()
      self.own_results = shown
      self.has_more = false
      self.status = "Searching exact text matches…"
      if self:holds_saved_screen() then return end
      self.results = fuzzy_searcher.other_projects.with_rows(self, shown)
      self.selected = 1
      self.viewport_offset = 1
      self.hovered_result = nil
    end

    local function add_result(r, seen, exact)
      if gen ~= grep_generation or active_view ~= self then return false end
      if line and not line_exists(r.file, line) then return true end
      local key = tostring(r.abs_path or r.file) .. ":" .. r.line .. ":" .. r.col
      if seen[key] then return true end
      seen[key] = true
      r.exact = exact
      r.grep_query = grep
      r.case_sensitive = self.case_sensitive
      r.base_query = scope_meta and scope_meta.query or (base:sub(1, 1) == ">" and "" or base)
      local path_key = r.abs_path and common.path_compare_key(r.abs_path)
      local path_info = path_key and scope_meta and scope_meta.by_path and scope_meta.by_path[path_key]
      if path_info then
        r.path_match_class = path_info.match_class
        r.path_score = path_info.score
      else
        r.path_match_class = r.base_query ~= ""
          and fuzzy_searcher.grep_order.path_match_class(r.base_query, r.file, self.case_sensitive)
          or fuzzy_searcher.grep_order.PATH_NONE
        r.path_score = 0
      end
      local fuzzy_score, _, _, _, boundary_score = fuzzy_match(grep, r.text, self.case_sensitive)
      r.fuzzy_score = fuzzy_score or 0
      r.boundary_score = boundary_score or 0
      if r.base_query ~= "" and not r.file_spans then
        local _, file_spans = fuzzy_match_file_fast(r.base_query, r.file, self.case_sensitive)
        r.file_spans = file_spans or {}
      end
      begin_results()
      matched_count = matched_count + 1
      fuzzy_searcher.grep_order.retain_top(candidates, r, limit)
      if #shown < limit and self:holds_saved_screen() then
        -- The Saved Screen shows until the search ends.
        shown[#shown+1] = r
      elseif #shown < limit then
        shown[#shown+1] = r
        if #shown == 1 then self.selected = 1; self.viewport_offset = 1 end
        if self.pending_select_index and #shown >= self.pending_select_index then
          self.selected = self.pending_select_index
          self.pending_select_index = nil
        end
        self:show_other_projects()
        self:ensure_selection_visible()
        remember_visible_prefix()
        self:schedule_update(true)
      else
        self.has_more = true
      end
      return true
    end

    local seen = {}
    local function search_root(root, root_scope)
      if gen ~= grep_generation or active_view ~= self then return false end
      if not root_scope or #root_scope > 0 then
        core.log_quiet(
          "Exact grep batch started files=%s", root_scope and tostring(#root_scope) or "all"
        )
        local args = {
          fuzzy_searcher.rg,
          "--line-number", "--column", "--no-heading", "--with-filename",
          "--color", "never", "--max-columns", tostring(fuzzy_searcher.search.max_columns),
        }
        if not self.case_sensitive then args[#args + 1] = "-i" end
        project_files.add_filter_arguments(args, self.include_ignored == true)
        args[#args + 1], args[#args + 2] = "-e", pattern
        if root_scope then
          args[#args+1] = "--"
          for _, f in ipairs(root_scope) do args[#args+1] = f end
        else
          args[#args + 1] = "."
        end
        local stream, start_error = text_search.start(args, { cwd = root.path })
        grep_stream = stream

        if stream then
          while gen == grep_generation and active_view == self do
            local line = stream:read_line()
            if line then
              local result = fuzzy_searcher.text_grep_result(decorate_grep_result(parse_vimgrep(line), root.path),
                grep, self.case_sensitive, literal)
              if result then add_result(result, seen, true) end
              yield_if_due()
            elseif stream.done then
              if stream.error and stream.error ~= "cancelled" then
                core.log_quiet("Exact grep failed under %s: %s", tostring(root.path), tostring(stream.error))
                search_error = search_error or tostring(stream.error)
              end
              break
            else
              -- Output arrives during the frame's worker drain. Poll briefly
              -- rather than by frame rate, which is zero without a display.
              coroutine.yield(0.004)
            end
          end
          stream:cancel()
          if grep_stream == stream then grep_stream = nil end
        else
          core.log_quiet("Exact grep could not start under %s: %s", tostring(root.path), tostring(start_error))
          search_error = search_error or tostring(start_error)
        end
        core.log_quiet(
          "Exact grep batch finished files=%s matches=%d yields=%d",
          root_scope and tostring(#root_scope) or "all", matched_count, slice_yields
        )
      end
      return gen == grep_generation and active_view == self
    end

    local batch = scope
    repeat
      for _, root in ipairs(roots) do
        if batch then
          local root_scope = scope_for_root(batch, root.path)
          for _, argument_scope in ipairs(fuzzy_searcher.grep_argument_batches(root_scope)) do
            if not search_root(root, argument_scope) then return end
          end
        elseif not search_root(root, nil) then
          return
        end
      end
      if scope_plan then
        scope_plan.searched = scope_plan.searched + #batch
        local progress_status
        if scope_plan.complete then
          progress_status = matched_count == 0
            and string.format("Searching exact text matches… searched %d of %d files",
              scope_plan.searched, #scope_plan.files)
            or string.format("%d exact matches — searched %d of %d files",
              matched_count, scope_plan.searched, #scope_plan.files)
        else
          progress_status = matched_count == 0
            and string.format("Searching exact text matches… searched %d+ files", scope_plan.searched)
            or string.format("%d exact matches — searched %d+ files", matched_count, scope_plan.searched)
        end
        if results_started then
          self.status = progress_status
          self.has_more = matched_count > limit or scope_plan.searched < #scope_plan.files
          self:schedule_update(true)
        elseif self.loading_feedback_pending then
          self.loading_feedback_status = progress_status
        end
        batch = fuzzy_searcher.next_grep_scope_batch(scope_plan)
        scope_meta = scope_plan.meta
      else
        batch = nil
      end
    until not batch

    if fuzzy_searcher.searches_terminals(base, line) then
      fuzzy_searcher.terminals.search(fuzzy_searcher.compile_grep(query, self.case_sensitive), function(source)
        add_result(source, seen, true)
      end, function() return gen == grep_generation and active_view == self end, fuzzy_searcher.fuzzy_scan_limit)
    end

    if gen ~= grep_generation or active_view ~= self then return end
    if not results_started then begin_results() end
    -- Preserve every row that the user could have seen. Rank only the unseen
    -- tail so completion improves later results without moving visible rows.
    remember_visible_prefix()
    local out, committed = {}, {}
    for _, result in ipairs(self:seen_saved_rows(shown, candidates)) do
      out[#out+1] = result
      committed[fuzzy_searcher.grep_order.result_key(result)] = true
    end
    for i = 1, stable_prefix_count do
      local result = shown[i]
      local key = fuzzy_searcher.grep_order.result_key(result)
      if not (key and committed[key]) then out[#out+1] = result end
      if key then committed[key] = true end
    end
    local ranked_tail = {}
    for _, result in ipairs(candidates) do
      local key = fuzzy_searcher.grep_order.result_key(result)
      if not key or not committed[key] then ranked_tail[#ranked_tail+1] = result end
    end
    ranked_tail = fuzzy_searcher.grep_order.results(ranked_tail)
    for _, result in ipairs(ranked_tail) do
      if #out >= limit then break end
      out[#out+1] = result
    end
    self.own_results = out
    self:show_final_rows()
    self.has_more = matched_count > #out
    self.status = search_error and "Text Search failed: " .. search_error
      or matched_count == 0 and "No exact matches"
      or string.format("%d exact matches", matched_count)
    core.log_quiet(
      "Exact grep: finalized stable prefix=%d shown=%d matches=%d",
      stable_prefix_count, #out, matched_count
    )
    self:schedule_update(true)
  end)
end

local SYMBOL_KIND_LABELS = {
  file = "file",
  module = "module",
  namespace = "namespace",
  package = "package",
  class = "class",
  method = "method",
  property = "property",
  field = "field",
  constructor = "ctor",
  enum = "enum",
  interface = "interface",
  ["function"] = "function",
  variable = "variable",
  constant = "constant",
  struct = "struct",
  enum_member = "member",
  type_parameter = "type param",
}

local function symbol_display_file(path)
  path = common.normalize_path(path or "")
  local root = project_dir()
  if path ~= "" and common.path_belongs_to(path, root) then
    return common.relative_path(root, path):gsub("\\", "/")
  end
  return path
end

local function symbol_result_from_item(item, query, opts)
  opts = opts or {}
  local path = item.path or item.abs_path or item.file
  local display = path and project_paths.display_path(path, { kind = "symbols" }) or nil
  local file = display and display.text or item.display_file or item.relpath
  if not file or file == "" then
    if item.path and item.file and item.file ~= item.path then
      file = item.file
    else
      file = symbol_display_file(path)
    end
  end
  local label = item.name or item.label or ""
  local line = item.line or (item.name_range and item.name_range.start and item.name_range.start.line) or item.start_line or 1
  local col = item.col or (item.name_range and item.name_range.start and item.name_range.start.col) or item.start_col or 1
  local line2 = item.line2 or (item.name_range and item.name_range["end"] and item.name_range["end"].line) or item.end_line
  local col2 = item.col2 or (item.name_range and item.name_range["end"] and item.name_range["end"].col) or item.end_col
  local score, name_spans = fuzzy_match(query, label, opts.case_sensitive)
  local search_text = item.search_text or item.text or label
  if search_text ~= label then score = fuzzy_match(query, search_text, opts.case_sensitive) end
  local declaration_spans
  if opts.search_declaration and item.declaration and item.declaration ~= "" then
    score, declaration_spans = fuzzy_match(query, item.declaration, opts.case_sensitive)
  end
  local path_query = trim_query(opts.path_query)
  local path_score, file_spans = fuzzy_match_file_fast(path_query, file, opts.case_sensitive)
  if path_query ~= "" and not path_score then return nil end
  local location_label
  if item.activate then location_label, file = file, nil end
  return {
    kind = "symbol",
    activate = item.activate,
    preview = item.preview,
    location_label = location_label,
    label = label,
    name = label,
    symbol_kind = item.kind,
    symbol_kind_label = SYMBOL_KIND_LABELS[item.kind] or item.kind or "symbol",
    detail = item.detail,
    signature = item.signature,
    declaration = item.declaration,
    declaration_name_span = item.declaration_name_span,
    file = file,
    path = path,
    abs_path = display and display.abs_path or item.abs_path,
    root_label = display and display.root_label or item.root_label,
    root_role = display and display.root_role or item.root_role,
    root_id = display and display.root_id or item.root_id,
    prefix_span = display and display.prefix_span or item.prefix_span,
    buffer = opts.buffer,
    line = line,
    col = col,
    line2 = line2,
    col2 = col2,
    query = query,
    fuzzy_score = score or 0,
    match_spans = name_spans or {},
    declaration_spans = declaration_spans,
    file_spans = file_spans or {},
    path_score = path_score or 0,
    path_query = path_query,
    symbol_scope = opts.scope,
  }
end

-- Providers such as a Project's databases add groups after the Project's symbols. Each group is a
-- divider, a header with its label, then its rows. A group without rows does not show.
function fuzzy_searcher.add_symbol_groups(view, out, query, limit, opts)
  local buffer = view.source_buffer or (view.source_view and view.source_view.buffer)
  local providers = require("core.language_intelligence").providers_for("project_symbol_groups", buffer)
  for _, provider in ipairs(providers) do
    local groups = provider.project_symbol_groups(query, { limit = limit, case_sensitive = view.case_sensitive })
    for _, group in ipairs(groups or {}) do
      local first = #out + 1
      for _, item in ipairs(group.items) do
        local result = symbol_result_from_item(item, query, opts)
        if result then out[#out + 1] = result end
      end
      if #out >= first then
        if first > 1 then
          table.insert(out, first, { header = true, label = group.label })
          table.insert(out, first, { header = true, separator = true, label = "" })
        else
          table.insert(out, first, { header = true, label = group.label })
        end
      end
    end
  end
  if out[view.selected or 1] and out[view.selected or 1].header then
    for index = (view.selected or 1) + 1, #out do
      if not out[index].header then view.selected = index; break end
    end
  end
end

local function set_symbol_results(view, query, results, source_label, status, reason, limit, opts)
  opts = opts or {}
  view:cancel_deferred_loading_feedback()
  view.has_more = false
  local out = {}
  for _, item in ipairs(results or {}) do
    local result = symbol_result_from_item(item, query, opts)
    if result then
      if #out >= limit then view.has_more = true; break end
      out[#out + 1] = result
    end
  end
  local own = #out
  if opts.scope == "project" then
    if query ~= "" then out = fuzzy_searcher.group_file_results(out) end
    fuzzy_searcher.add_symbol_groups(view, out, query, limit, opts)
  end
  view.results = out
  local selected = view.selected or 1
  local target = opts.select_preceding_position
  if target then
    local best_line, best_col
    for index, result in ipairs(out) do
      local line, col = tonumber(result.line) or 1, tonumber(result.col) or 1
      local precedes = line < target.line or (line == target.line and col <= target.col)
      local is_nearer = not best_line or line > best_line or (line == best_line and col > best_col)
      if precedes and is_nearer then
        selected, best_line, best_col = index, line, col
      end
    end
  end
  view.selected = common.clamp(selected, 1, math.max(1, #out))
  view:ensure_selection_visible()
  if status == "fresh" or status == "stale" then
    local count = own
    local suffix = source_label and source_label ~= "" and (" — " .. source_label) or ""
    view.status = string.format("%d symbol%s%s", count, count == 1 and "" or "s", suffix)
  elseif reason then
    view.status = tostring(reason)
  end
  view:schedule_update(true)
end

local function project_symbol_pending_status(reason, meta)
  if reason == "aggregate-dirty" or reason == "query-artifact-not-ready" then
    return "Finishing Project symbol index…"
  end
  if reason == "indexing" then
    local files_scanned = 0
    local seen = {}
    for _, root in ipairs((meta and meta.roots) or {}) do
      local index = root and root.index
      if index and not seen[index] then
        seen[index] = true
        files_scanned = files_scanned + (tonumber(index.files_scanned) or 0)
      end
    end
    local index = meta and meta.index
    if index and not seen[index] then
      files_scanned = files_scanned + (tonumber(index.files_scanned) or 0)
    end
    if files_scanned > 0 then
      return string.format("Indexing Project symbols… %d files scanned", files_scanned)
    end
    return "Indexing Project symbols…"
  end
  return tostring(reason or "Indexing Project symbols…")
end

function fuzzy_searcher.cancel_symbol_search()
  symbol_generation = symbol_generation + 1
  local request = active_view and active_view.symbol_search_request
  if request and request.cancel then request:cancel() end
  if active_view then active_view.symbol_search_request = nil end
end

function FSView:start_symbol_search(query, reset_selection, path_query)
  fuzzy_searcher.cancel_symbol_search()
  local gen = symbol_generation
  local limit = self:max_result_limit()
  query = trim_query(query)
  path_query = trim_query(path_query)
  if path_query ~= "" then path_query = fuzzy_searcher.search.path_query(path_query) end
  local buffer = self.source_buffer or (self.source_view and self.source_view.buffer)
  local provider = require("core.language_intelligence").providers_for("project_symbols", buffer)[1]
  if provider then
    local results, reason, status = provider.project_symbols(buffer, query, {
      limit = limit + 1, case_sensitive = self.case_sensitive,
    })
    if status == "pending" and provider.prepare_project_symbols then
      local source, pane, sensitive = self.source_view, self.source_pane, self.case_sensitive
      self:close()
      provider.prepare_project_symbols(source, function()
        fuzzy_searcher.open_project_symbols(query, { source_view = source, source_pane = pane, case_sensitive = sensitive })
      end)
    else
      set_symbol_results(self, query, results, provider.name or provider.id, status, reason, limit, {
        scope = "project", path_query = path_query, case_sensitive = self.case_sensitive,
      })
    end
    return
  end
  -- A multiword query can use the declaration line to identify a symbol.
  local search_declaration = query:find("%s") ~= nil
  local candidate_limit = path_query ~= ""
    and math.max(limit + 1, fuzzy_searcher.fuzzy_candidate_limit or 500)
    or (limit + 1)
  if query == "" then
    self:cancel_deferred_loading_feedback()
    self.results = {}
    self.has_more = false
    self.hovered_result = nil
    if reset_selection then
      self.selected = 1
      self.viewport_offset = 1
    end
    self.status = "Type after $ to find Project symbols"
    fuzzy_searcher.add_symbol_groups(self, self.results, query, limit, { scope = "project", case_sensitive = self.case_sensitive })
    self:schedule_update(true)
    return
  end
  self:defer_loading_feedback("Finding Project symbols…")

  core.add_thread(function()
    local results, reason, status, source_label

    -- Project-symbol search should be local and predictable.  Tree-sitter is
    -- the first-party project index, while LSP workspace/symbol providers can
    -- stay pending for seconds or return an authoritative empty result.  Use
    -- Tree-sitter first so an already-indexed project produces results without
    -- waiting on LSP.
    do
      local ts_symbols = require "core.treesitter.symbol_index"
      local deadline = math.huge
      while system.get_time() < deadline do
        if gen ~= symbol_generation or active_view ~= self then return end
        local async_request, meta
        if ts_symbols.workspace_symbols_async then
          async_request, reason, status, meta = ts_symbols.workspace_symbols_async(query, {
            force = false,
            limit = candidate_limit,
            allow_stale = false,
            search_declaration = search_declaration,
            case_sensitive = self.case_sensitive,
          })
        else
          results, reason, status, meta = ts_symbols.workspace_symbols(query, {
            force = false,
            limit = candidate_limit,
            allow_stale = false,
            search_declaration = search_declaration,
            case_sensitive = self.case_sensitive,
          })
        end
        if async_request then
          self.symbol_search_request = async_request
          self:set_pending_status("Searching Project symbols…")
          while not async_request.done and system.get_time() < deadline do
            if gen ~= symbol_generation or active_view ~= self then
              async_request:cancel()
              return
            end
            coroutine.yield(0.03)
          end
          if gen ~= symbol_generation or active_view ~= self then
            async_request:cancel()
            return
          end
          if self.symbol_search_request == async_request then
            self.symbol_search_request = nil
          end
          if async_request.done and async_request.status == "fresh" then
            results = async_request.results
            reason = async_request.reason
            status = async_request.status
            break
          else
            reason = async_request.reason or reason
            status = async_request.status or status
          end
          if async_request.cancel then async_request:cancel() end
          if status == "unavailable" then break end
        elseif status == "fresh" then
          break
        elseif status == "unavailable" then
          break
        end
        self:set_pending_status(project_symbol_pending_status(reason, meta))
        coroutine.yield(0.05)
      end
      source_label = "Tree-sitter"
    end

    if gen ~= symbol_generation or active_view ~= self then return end
    if status == "fresh" or status == "stale" then
      set_symbol_results(self, query, results, source_label, status, reason, limit, {
        scope = "project",
        path_query = path_query,
        search_declaration = search_declaration,
        case_sensitive = self.case_sensitive,
      })
    else
      self:cancel_deferred_loading_feedback()
      self.results = {}
      self.status = reason and ("Project symbols unavailable: " .. tostring(reason)) or "Project symbols unavailable"
      fuzzy_searcher.add_symbol_groups(self, self.results, query, limit, {
        scope = "project", path_query = path_query, case_sensitive = self.case_sensitive,
      })
      self:schedule_update(true)
    end
    if reason and status ~= "fresh" then core.log_quiet("Fuzzy Project symbols: %s", tostring(reason)) end
  end)
end

function FSView:start_current_buffer_symbol_search(query, reset_selection)
  symbol_generation = symbol_generation + 1
  local gen = symbol_generation
  local limit = self:max_result_limit()
  query = trim_query(query)
  local search_declaration = query:find("%s") ~= nil
  if query == "" then
    if reset_selection then self.current_buffer_caret_selection_pending = true end
  else
    self.current_buffer_caret_selection_pending = false
  end
  self:defer_loading_feedback("Finding current Buffer symbols…")

  core.add_thread(function()
    local buffer = self.source_buffer or (self.source_view and self.source_view.buffer) or (core.active_view and core.active_view.buffer)
    local treesitter = require "core.treesitter"
    if buffer then treesitter.attach_or_update_buffer(buffer, "current-buffer-symbol-search") end
    local deadline = system.get_time() + 3
    while buffer and buffer.treesitter and buffer.treesitter.status ~= "ready" and system.get_time() < deadline do
      if gen ~= symbol_generation or active_view ~= self then return end
      treesitter.poll_buffer(buffer)
      coroutine.yield(0.03)
    end
    if gen ~= symbol_generation or active_view ~= self then return end
    local ts_symbols = require "core.treesitter.symbol_index"
    local results, reason, status = ts_symbols.current_buffer_symbols(buffer, query, {
      limit = limit + 1,
      search_declaration = search_declaration,
      case_sensitive = self.case_sensitive,
    })
    if status == "fresh" or status == "stale" then
      set_symbol_results(self, query, results, "current Buffer", status, reason, limit, {
        scope = "buffer",
        buffer = buffer,
        search_declaration = search_declaration,
        case_sensitive = self.case_sensitive,
        select_preceding_position = query == "" and self.current_buffer_caret_selection_pending and {
          line = self.source_file_line,
          col = self.source_file_col,
        } or nil,
      })
      self.current_buffer_caret_selection_pending = false
      if #self.results == 0 and reason then self.status = "No current Buffer symbols: " .. tostring(reason) end
    else
      self:cancel_deferred_loading_feedback()
      self.results = {}
      self.status = reason or "No current Buffer symbols"
      self:schedule_update(true)
    end
  end)
end

function FSView:refresh_static()
  self:cancel_deferred_loading_feedback()
  self.results = self.static_results or {}
  self.has_more = false
  self.hovered_result = nil
  self.status = self.static_status or ""
  self.selected = common.clamp(self.selected or 1, 1, math.max(1, #self.results))
  self:ensure_selection_visible()
end

function FSView:set_static_results(results, status)
  if not self.static_mode then return end
  self.static_results = results or {}
  self.static_status = status or ""
  self.dirty = true
  self:refresh_static()
  self:schedule_update(true)
end

function FSView:start_modifier_search(base, line, col, grep, reset_selection, external_path)
  if self.modifier_job then self.modifier_job:cancel() end
  if self.open_revision_job then self.open_revision_job:cancel(); self.open_revision_job = nil end
  self.revision_open_token = nil
  kill_file_search()
  kill_grep()
  kill_fuzzy_grep_jobs()
  fuzzy_searcher.cancel_symbol_search()
  if self.path_search_query_key then self:clear_path_search_results(true) end
  local path_plan = not external_path and not self.query_modifiers.commit and path_search.plan(base, {
    include_ignored = self.include_ignored and not grep,
  })
  self.path_search_active = path_plan and path_plan.external == true
  self:cancel_deferred_loading_feedback()
  self:clear_preview_view()
  self:cancel_preview_probe()
  if reset_selection then self.selected, self.viewport_offset = 1, 1 end
  self.has_more = false
  self.status = self.query_modifiers.error or "Searching files…"
  if self.query_modifiers.error or (path_plan and path_plan.off_machine) then
    self.results = {}
    self.status = self.query_modifiers.error or path_search.OFF_MACHINE
    return
  end
  if path_plan and path_plan.external and everything.state == "unknown" then probe_everything(self) end
  if path_plan and not path_plan.external then base = path_plan.query end
  if not external_path and not self.query_modifiers.commit and not self.path_search_active then
    sync_project_file_subscriptions(project_paths.search_roots())
  end
  self.modifier_metadata = self.modifier_metadata or {}
  self.modifier_history = self.modifier_history or {}
  local job
  job = fuzzy_searcher.search.start({
    base = base, line = line, col = col, grep = grep, options = self.query_modifiers,
    case_sensitive = self.case_sensitive,
    include_ignored = self.include_ignored, metadata = self.modifier_metadata,
    limit = grep and self:max_result_limit() or self:result_limit(),
    matcher = grep and fuzzy_searcher.compile_grep(grep, self.case_sensitive), rg = fuzzy_searcher.rg,
    grep_less = fuzzy_searcher.grep_order.better,
    grep_results = fuzzy_searcher.grep_order.results,
    path_match_class = fuzzy_searcher.grep_order.path_match_class,
    external_path = external_path,
    path_plan = path_plan, everything_endpoint = everything_endpoint(),
    everything_available = everything.state == "available",
    project = core.root_project().path, history = self.modifier_history,
    refresh_files = not self.modifier_first_scan,
  }, function(results, status, has_more, done)
    if self.modifier_job ~= job or active_view ~= self or self.closing then return end
    if not done and (#results == 0 or self:holds_saved_screen()) then
      self.status = status
      self:schedule_update(true)
      return
    end
    local selected = self.selection_moved and self:selected_result()
    for _, result in ipairs(results) do
      if result.kind == "path" then
        result.size_label = not result.is_folder and format_size(result.file_size) or ""
        result.modified_label = compact_age(result.file_modified)
      end
    end
    self.results, self.status, self.has_more = results, status, has_more
    if not selected then self.selected = 1 end
    if selected then
      for i, result in ipairs(results) do
        if result.file == selected.file and result.line == selected.line then self.selected = i; break end
      end
    end
    if self.pending_select_index then
      self.selected, self.pending_select_index = self.pending_select_index, nil
    end
    self.selected = common.clamp(self.selected, 1, math.max(1, #results))
    self:ensure_selection_visible()
    self:schedule_update(true)
  end)
  self.modifier_first_scan = true
  self.modifier_job = job
end

function FSView:navigation_history_inputs(pane, text, symbol_index)
  local values = {}
  local function add(value) values[#values + 1] = tostring(value) end
  add(pane)
  add(pane and pane.history.index)
  add(text)
  add(self.case_sensitive)
  add(project_paths.generation())
  local project = core.root_project()
  add(project and project.path)
  for _, root in ipairs(project_paths.search_roots("symbols")) do
    local index = symbol_index.status(root.path or root)
    add(index.root)
    add(index.generation)
    add(index.native_snapshot)
    add(index.overlay_generation)
    add(index.symbol_status)
  end
  for _, entry in ipairs(pane and pane.history.entries or {}) do
    local state, buffer = entry.state or {}, entry.view.buffer
    add(entry)
    add(entry.view:get_name())
    add(state.current_dir)
    add(state.root)
    local selection = state.selection_state
    add(selection ~= nil)
    local offset = ((selection and selection.last_selection or 1) - 1) * 4 + 1
    local selections = selection and selection.selections or {}
    add(selections[offset])
    add(selections[offset + 1])
    add(buffer)
    if buffer then
      add(buffer.abs_filename)
      add(buffer:get_change_id())
      add(buffer.disable_language_services)
      add(buffer.disable_treesitter)
      add(buffer.treesitter and buffer.treesitter.status)
    end
  end
  return table.concat(values, "\0")
end

function FSView:refresh_navigation_history(text, reset_selection)
  local pane = panes.find(self.source_pane)
  local selected = not reset_selection and self:selected_result()
  local parsed = fuzzy_searcher.modifiers.parse(text)
  local query = trim_query(text:sub(parsed.marker_last + 1))
  local symbol_index = require "core.treesitter.symbol_index"
  if not self.navigation_history_started then
    for _, root in ipairs(project_paths.search_roots("symbols")) do
      symbol_index.ensure_scan(root.path or root)
    end
    self.navigation_history_started = true
    core.log_quiet("Navigation History Search: opened pane=%s", pane and pane.id or "none")
  end

  local signature = self:navigation_history_inputs(pane, text, symbol_index)
  if not reset_selection and self.navigation_history_signature == signature then return end
  local started = system.get_time()

  local rows, locations, location_rows, remembered = {}, {}, {}, {}
  for index = #(pane and pane.history.entries or {}), 1, -1 do
    local entry = pane.history.entries[index]
    local view, state = entry.view, entry.state or {}
    local label = view:get_name()
    local row = {
      kind = "navigation_place", view = view, history_entry = entry,
      history_index = index, current = index == pane.history.index,
      label = label, text = "", query = query,
    }
    local selection = state.selection_state
    if selection and view.buffer then
      local selections = selection.selections or {}
      local offset = ((selection.last_selection or 1) - 1) * 4 + 1
      row.buffer = view.buffer
      row.line = common.clamp(selections[offset] or 1, 1, #row.buffer.lines)
      row.col = selections[offset + 1] or 1
      row.abs_path = common.normalize_path(row.buffer.abs_filename)
      local project = core.root_project()
      row.file = row.abs_path and project and common.path_belongs_to(row.abs_path, project.path)
        and common.relative_path(project.path, row.abs_path) or row.abs_path or label
      row.text = (row.buffer:get_utf8_line(row.line) or ""):gsub("[\r\n]+$", "")
        :sub(1, fuzzy_searcher.fuzzy_line_max_chars)
      if row.abs_path then
        if not remembered[row.buffer] then
          symbol_index.remember_open_buffer(row.buffer)
          remembered[row.buffer] = true
        end
        locations[#locations + 1] = { path = row.abs_path, line = row.line, col = row.col }
        location_rows[#location_rows + 1] = row
      end
    else
      row.text = state.current_dir or state.root or ""
      if type(row.text) ~= "string" then row.text = "" end
    end
    rows[#rows + 1] = row
  end

  local symbols = symbol_index.enclosing_symbols(locations, { kinds = { "function", "method" } })
  for i, result in ipairs(symbols) do location_rows[i].enclosing_symbol = result.symbol end

  local out = {}
  for _, row in ipairs(rows) do
    local label = row.label
    local best
    for _, value in ipairs({ row.file or label, row.text,
      row.enclosing_symbol and fuzzy_searcher.symbol_declaration_text(row.enclosing_symbol, false) or "" }) do
      local score = fuzzy_match(query, value, self.case_sensitive)
      if score and (not best or score > best) then best = score end
    end
    if best then
      row.score = best
      local _, path_spans = fuzzy_match(query, row.file or label, self.case_sensitive)
      local _, content_spans = fuzzy_match(query, row.text, self.case_sensitive)
      row.match_spans, row.content_spans = path_spans or {}, content_spans or {}
      row.file_spans = row.match_spans
      out[#out + 1] = row
    end
  end
  if query ~= "" then
    table.sort(out, function(a, b)
      if a.score ~= b.score then return a.score > b.score end
      return a.history_index > b.history_index
    end)
  end
  self.results, self.has_more = out, false
  self.selected = 1
  for index, row in ipairs(out) do
    if selected and row.history_entry == selected.history_entry
      or reset_selection and query == "" and row.current then
      self.selected = index
      break
    end
  end
  self.status = string.format("%d Navigation Places — source Pane", #out)
  self:ensure_selection_visible()
  if reset_selection and query == "" then
    self.list_scroll.y = (self.viewport_offset - 1) * self:list_metrics().lh
    self.list_scroll.move_data_y = nil
  end
  -- A lookup can schedule overlays. Save the signature after that work.
  self.navigation_history_signature = self:navigation_history_inputs(pane, text, symbol_index)
  local elapsed = (system.get_time() - started) * 1000
  if elapsed > 10 then
    core.log_quiet("Navigation History Search: refreshed places=%d matches=%d elapsed_ms=%.1f",
      #rows, #out, elapsed)
  end
end

function FSView:refresh_bookmarks(text, reset_selection)
  local bookmarks = require "core.bookmarks"
  local query = select(3, fuzzy_searcher.split_prompt_mode_marker(text))
  local selected = not reset_selection and self:selected_result()
  local now = system.get_time()
  if now >= (self.next_bookmark_probe or 0) then
    bookmarks.refresh()
    self.next_bookmark_probe = now + 1
  end
  local rows = {}
  local statuses = { file_missing = " [File missing]", location_missing = " [Location missing]", checking = " [Checking location]" }
  for _, mark in ipairs(bookmarks.list()) do
    local file = project_paths.display_path(mark.path, { kind = "files" }).text
    local content = (mark.name ~= "" and mark.name .. " — " or "") .. (mark.text or "") .. (statuses[mark.status] or "")
    local score = fuzzy_match(query, mark.name .. " " .. file .. " " .. (mark.text or ""), self.case_sensitive)
    if score then
      local _, file_spans = fuzzy_match(query, file, self.case_sensitive)
      local _, content_spans = fuzzy_match(query, content, self.case_sensitive)
      rows[#rows + 1] = {
        kind = "bookmark", bookmark = mark, file = file, abs_path = mark.path,
        line = mark.line, col = 1, buffer = mark.buffer, text = content, label = mark.name,
        file_spans = file_spans, content_spans = content_spans, score = score,
      }
    end
  end
  table.sort(rows, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.bookmark.id > b.bookmark.id
  end)
  self.results, self.has_more, self.selected = rows, false, 1
  if selected then
    for index, row in ipairs(rows) do
      if row.bookmark == selected.bookmark then self.selected = index; break end
    end
  end
  self.status = string.format("%d Bookmarks — right-click for actions", #rows)
  self.bookmark_generation = bookmarks.generation()
  self:ensure_selection_visible()
end

function FSView:refresh(text)
  local bookmarks = require "core.bookmarks"
  if self.static_mode then
    self:refresh_static()
    self.dirty = false
    self.force_refresh = false
    return
  end
  text = text or self.input:get_text()
  self.query_modifiers = self.file_picker and { active = false } or fuzzy_searcher.modifiers.parse(text)
  local files_changed = self.last_files_generation ~= fuzzy_searcher.files_generation
  local files_scope_changed = self.last_files_scope_generation ~= fuzzy_searcher.files_scope_generation
  local base, line, col, grep, symbol
  if self.file_picker then
    -- A File Picker has one fixed mode. Its input is only a path query.
    base = "@" .. tostring(text or "")
  else
    base, line, col, grep, symbol = parse_query(text)
  end
  local query_key = table.concat({ text, base, tostring(line or ""), tostring(col or ""), tostring(grep or ""), tostring(symbol or "") }, "\0")
  local query_changed = query_key ~= self.current_query_key

  if self:is_navigation_history_mode() and system.get_time() >= (self.next_navigation_refresh or 0) then
    self.dirty = true
    self.next_navigation_refresh = system.get_time() + 0.25
  end
  if self:is_bookmark_mode() and (self.bookmark_generation ~= bookmarks.generation()
      or system.get_time() >= (self.next_bookmark_refresh or 0)) then
    self.dirty = true
    self.next_bookmark_refresh = system.get_time() + 1
  end

  if query_changed then
    -- Rows of other Projects belong to the query that asked for them.
    self.other_projects = nil
    if self.bookmark_open_cancel then self.bookmark_open_cancel(); self.bookmark_open_cancel = nil end
    self.bookmark_activation = nil
    if self.open_revision_job then self.open_revision_job:cancel(); self.open_revision_job = nil end
    self.revision_open_token = nil
    self.current_query_key = query_key
    -- Until the user moves the selection, the first row stays selected while rows arrive above it.
    self.selection_moved = nil
    self:reset_pagination()
    -- A Saved Screen belongs to its query.
    if self.restore and self.restore.text ~= text then self.restore = nil end
    if self.restore then self:show_saved_screen() end
  end

  if not self.force_refresh and not self.dirty and not files_changed and not files_scope_changed then return end
  local force_refresh = self.force_refresh
  self.force_refresh = false
  self.dirty = false
  self.last_files_generation = fuzzy_searcher.files_generation
  self.last_files_scope_generation = fuzzy_searcher.files_scope_generation

  local external_path = grep and not self.query_modifiers.commit and fuzzy_searcher.search.external_text_path(base)

  if self:is_navigation_history_mode() or self:is_bookmark_mode() then
    if self.modifier_job then self.modifier_job:cancel(); self.modifier_job = nil end
    self.path_search_active = false
    if self.path_search_query_key then self:clear_path_search_results(true) end
    fuzzy_searcher.cancel_symbol_search()
    kill_file_search()
    kill_grep()
    kill_fuzzy_grep_jobs()
    self:cancel_deferred_loading_feedback()
    if self:is_bookmark_mode() then self:refresh_bookmarks(text, query_changed)
    else self:refresh_navigation_history(text, query_changed) end
  elseif external_path then
    if query_changed or force_refresh then
      self:start_modifier_search(base, line, col, grep, query_changed, external_path)
    end
  elseif self.query_modifiers.active then
    if files_changed or files_scope_changed then self.modifier_metadata = nil end
    if query_changed or force_refresh or files_changed or files_scope_changed then
      self:start_modifier_search(base, line, col, grep, query_changed)
    end
  elseif grep ~= nil then
    if self.modifier_job then self.modifier_job:cancel(); self.modifier_job = nil end
    self.path_search_active = false
    if self.path_search_query_key then self:clear_path_search_results(true) end
    fuzzy_searcher.cancel_symbol_search()
    local scoped_index_changed = (base ~= "" or line ~= nil) and files_scope_changed
    if query_changed or force_refresh or scoped_index_changed then self:start_grep(base, line, grep) end
  elseif symbol ~= nil then
    if self.modifier_job then self.modifier_job:cancel(); self.modifier_job = nil end
    self.path_search_active = false
    if self.path_search_query_key then self:clear_path_search_results(true) end
    if fuzzy_searcher.files_indexing
    and fuzzy_searcher.files_scan_reason ~= "project-prewarm" then
      core.log_quiet("Fuzzy file index scan cancelled after switching to Project Symbol Search")
      cancel_file_index_scan()
    end
    kill_file_search()
    kill_grep()
    kill_fuzzy_grep_jobs()
    if query_changed or force_refresh then self:start_symbol_search(symbol, query_changed, base) end
  else
    if self.modifier_job then self.modifier_job:cancel(); self.modifier_job = nil end
    fuzzy_searcher.cancel_symbol_search()
    kill_grep()
    kill_fuzzy_grep_jobs()
    self:refresh_normal(base, line, col, query_changed, force_refresh)
  end
end

function FSView:supports_text_input()
  return true
end

function FSView:on_text_input(text)
  if self.closing then return false end
  if self.static_mode then return true end
  -- Text input is the authoritative path for all printable characters,
  -- especially layout-dependent ones like AltGr, dead keys and IME output.
  self._awaiting_textinput = nil
  local find_input = core.active_view
  if find_input and find_input.local_find_input and self.preview_view
      and find_input.local_find_state.owner_view == self.preview_view then
    return find_input:on_text_input(text)
  end
  fuzzy_focus_log("text-input-before", self, "bytes=" .. tostring(#tostring(text or "")))
  ensure_input_focus(self)
  self.input:on_text_input(text)
  fuzzy_focus_log("text-input-after", self, "bytes=" .. tostring(#tostring(text or "")))
  return true
end

function fuzzy_searcher.apply_prompt_history_text(view, text, select_query, restore)
  text = tostring(text or "")
  view._applying_prompt_history = true
  view.input:set_text(text)
  view._applying_prompt_history = false
  if restore then view:start_restore() end

  local buffer = view.input and view.input.textview and view.input.textview.buffer
  if buffer then
    local col = select_query and fuzzy_searcher.prompt_query_start(text) or (#text + 1)
    buffer:set_selection(1, col, 1, #text + 1)
  end
  view.dirty = true
  view.force_refresh = true
  view:refresh(text)
  view:schedule_update(true)
end

function FSView:record_prompt_history()
  if self.static_mode or self.file_picker or self._prompt_history_recorded then return end
  self._prompt_history_recorded = true
  if self.input then fuzzy_searcher.record_prompt_history_text(self.input:get_text()) end
end

function FSView:prompt_history_session()
  local text = self.input and self.input:get_text() or ""
  local mode = fuzzy_searcher.prompt_mode(text)
  local session = self._prompt_history_session
  if session and session.mode == mode then return session end

  local entries = { text }
  for _, entry in ipairs(fuzzy_searcher.prompt_history_for_mode(mode)) do
    if entry ~= text then entries[#entries + 1] = entry end
  end
  session = { mode = mode, entries = entries, index = 1 }
  self._prompt_history_session = session
  return session
end

function FSView:navigate_prompt_history(delta)
  if self.static_mode or self.file_picker or not self.input then return false end
  local session = self:prompt_history_session()
  local index = common.clamp(session.index + delta, 1, #session.entries)
  if index == session.index then return false end
  session.index = index
  self:save_screen()
  fuzzy_searcher.apply_prompt_history_text(self, session.entries[index], false, true)
  return true
end

function FSView:close(reason)
  if self.closed or self.closing then return end
  self.closing = true
  -- A Project switch closes the picker at once. The shell shows this Window's last frame until the selected
  -- Project presents, so that frame must not show a half-closed picker.
  local animate = reason ~= "replaced" and reason ~= "project_switch"
    and fuzzy_searcher.open_transition.begin_close(self)
  if self:is_preview_focused() then self:set_preview_interactive(false) end
  local cancel
  if self.file_picker and not self.file_picker_finished then
    self.file_picker_finished = true
    cancel = self.file_picker.cancel
  end
  fuzzy_focus_log("close", self)
  self.close_input_view = self.input and self.input.textview
  core.root_panel:pop_modal_input(self)
  core.root_panel:hide_app_overlay(self)
  self:save_screen()
  self:record_prompt_history()
  self:cancel_deferred_loading_feedback()
  self:cancel_deferred_everything_loading()
  if self.modifier_job then self.modifier_job:cancel(); self.modifier_job = nil end
  if self.open_revision_job then self.open_revision_job:cancel(); self.open_revision_job = nil end
  self.revision_open_token = nil
  if self.bookmark_open_cancel then self.bookmark_open_cancel(); self.bookmark_open_cancel = nil end
  self.bookmark_activation = nil
  kill_file_search()
  kill_grep()
  kill_fuzzy_grep_jobs()
  self:swap_active_child(nil)
  if active_view == self then active_view = nil end
  if core.fuzzy_searcher_active_view == self then core.fuzzy_searcher_active_view = nil end
  if cancel then
    core.log_quiet("File Picker: cancelled reason=%s", tostring(reason or "cancelled"))
    cancel(reason or "cancelled")
  end
  if animate then
    core.redraw = true
  else
    self:finish_close()
  end
end

function FSView:finish_close()
  if self.closed then return end
  self.closed = true
  self:clear_preview_view()
  fuzzy_searcher.terminals.forget()
  self:hide()
  self:destroy()
  if active_view == self then active_view = nil end
  if core.fuzzy_searcher_active_view == self then core.fuzzy_searcher_active_view = nil end
  if not panes.contains(self.source_pane)
      and (core.active_view == self or core.active_view == self.close_input_view) then
    core.clear_active_view(core.active_view)
  end
end

function FSView:can_toggle_ignored_files()
  if self.static_mode or self.file_picker then return false end
  if self.query_modifiers and self.query_modifiers.commit then return false end
  local mode = fuzzy_searcher.prompt_mode(self.input and self.input:get_text() or "")
  return mode == "#" or (mode == "" and not self:is_path_search())
end

function FSView:active_search_modifiers()
  local modifiers = {}
  if self.include_ignored and self:can_toggle_ignored_files() then
    modifiers[#modifiers + 1] = "Ignored files included"
  end
  if self.case_sensitive and self:can_toggle_case_sensitive() then
    modifiers[#modifiers + 1] = "Case Sensitive"
  end
  if self.query_modifiers and self.query_modifiers.commit then
    modifiers[#modifiers + 1] = "Commit " .. self.query_modifiers.commit:sub(1, 8) .. " — read-only"
  end
  return modifiers
end

function FSView:search_modifier_text()
  return table.concat(self:active_search_modifiers(), "  ·  ")
end

function FSView:toggle_ignored_files()
  if not self:can_toggle_ignored_files() then return false end
  self.include_ignored = not self.include_ignored
  kill_grep()
  kill_fuzzy_grep_jobs()
  local text = self.input and self.input:get_text() or ""
  local base, _, _, grep = parse_query(text)
  if (grep == nil or base ~= "") and not (grep and fuzzy_searcher.search.external_text_path(base))
      and not path_search.plan(base, { include_ignored = self.include_ignored }).project_scope then
    cancel_file_index_scan()
    fuzzy_searcher.files_cache_root = nil
    fuzzy_searcher.refresh_file_index_for_picker_open()
  end
  self.current_query_key = nil
  self.force_refresh = true
  self.dirty = true
  self:schedule_update(true)
  core.log_quiet("Fuzzy Searcher: %s ignored files for this search",
    self.include_ignored and "included" or "excluded")
  return true
end

function FSView:selected_file_path()
  return self:result_file_path(self:selected_result())
end

function FSView:result_file_path(r)
  if not r or r.revision or r.terminal then return end

  if r.file or r.abs_path then
    return common.normalize_path(fullpath(r))
  end

  -- A folder that Path Search found outside the file index.
  if r.kind == "path" and r.is_folder then return common.normalize_path(r.path) end

  local path = r.buffer and r.buffer.abs_filename
  if path and path ~= "" then return common.normalize_path(path) end
end

---The selected rows when the row is one of them, or else only that row.
function FSView:target_results(index)
  local rows, included = {}, false
  for _, i in ipairs(self:get_selected_result_indices()) do
    rows[#rows + 1] = self.results[i]
    included = included or i == index
  end
  return included and rows or { self.results[index] }
end

function FSView:reveal_selected_in_explorer()
  local path = self:selected_file_path()
  if not path then return end
  -- Explorer shows only this PC's folders.
  local r = self:selected_result()
  if require("core.fs").on_machine(path)
    or r.other_project and require("core.machine_project").is_key(r.other_project) then
    core.error("Explorer cannot show a file on another Machine: %s", path)
    return false
  end

  self:close()
  command.perform("editor:reveal_active_file_in_explorer", path)
end

-- A drag takes the selected rows when it starts on one of them, or else only its own row. Files on another
-- Machine have no path on this PC, so they stay out.
function FSView:drag_file_paths(index)
  local paths, seen = {}, {}
  for _, r in ipairs(self:target_results(index)) do
    local path = self:result_file_path(r)
    local key = path and common.path_compare_key(path)
    if path and not seen[key] and not require("core.fs").on_machine(path)
      and not (r.other_project and require("core.machine_project").is_key(r.other_project)) then
      seen[key] = true
      paths[#paths + 1] = path
    end
  end
  return paths
end

function FSView:start_file_drag()
  local paths = self:drag_file_paths(self.pressed_result)
  self.drag_press = nil
  if #paths == 0 then return end
  self.file_dragging = system.drag_files(core.window, paths)
  core.log_quiet("Fuzzy Searcher: file drag files=%d started=%s", #paths, tostring(self.file_dragging))
end

function FSView:open_selected_in_filetree()
  local r = self:selected_result()
  -- The row's own Project shows it, from its own files.
  if r and r.other_project and not r.terminal then
    self:close()
    return fuzzy_searcher.other_projects.open(r, true)
  end
  local path = self:selected_file_path()
  local info = path and project_files.info(path)
  if not info or info.type ~= "file" then return false end

  core.log_quiet("Fuzzy Searcher: opening selected file in File Tree path_len=%d", #path)
  local context = {
    source_view = self.source_view,
    source_pane = panes.find(self.source_pane) or panes.active(),
    placement = "current",
  }
  self:close()
  return command.perform_with_context("filetree:open_at_current_path", context, path)
end

---Opens the selected file in the Pane to the right, or in a new split.
function FSView:open_selected_right()
  local r, path = self:selected_result(), self:selected_file_path()
  local source = panes.find(self.source_pane) or panes.active()
  if not path or not source then return false end
  local right = panes.neighbor(source, "right")
  self:close()
  return core.open_file(path, {
    pane = right or source,
    placement = right and "current" or "split",
    direction = not right and "right" or nil,
    line = r.line, col = r.col,
    focus = true,
    reason = "fuzzy-searcher-open-right",
  }) ~= nil
end

function FSView:restore_activation_focus(new_group)
  if not new_group or self.closed or self.closing then return end
  if self.preview_view and self.preview_view:extends(TextView) then
    self.preview_view:set_interactive(false)
  end
  ensure_input_focus(self, "alternate-activation")
end

function FSView:restore_opened_preview_position(view, restore, line, col, line2, col2)
  if restore and restore.scroll then
    view.scroll.x, view.scroll.y = restore.scroll.x, restore.scroll.y
    view.scroll.to.x, view.scroll.to.y = restore.scroll.x, restore.scroll.y
    return
  end
  if restore and restore.reveal_selection then
    local index = ((restore.last_selection or 1) - 1) * 4 + 1
    local selection_line = restore.selections[index] or line
    local selection_col = restore.selections[index + 1] or col
    local selection_line2 = restore.selections[index + 2] or selection_line
    local selection_col2 = restore.selections[index + 3] or selection_col
    if view.scroll_to_line then view:scroll_to_line(selection_line, false, true) end
    if view.scroll_to_make_visible then
      view:scroll_to_make_visible(selection_line, selection_col, true, {
        line2 = selection_line2, col2 = selection_col2, vertical = false,
      })
    end
    return
  end
  if view.scroll_to_line then view:scroll_to_line(line, false, false) end
  if view.scroll_to_make_visible then
    view:scroll_to_make_visible(line, col, false, {
      line2 = line2 or line, col2 = col2 or col, vertical = false,
    })
  end
end

function FSView:open_historical_result(result, new_group, restore, done)
  if self.open_revision_job then self.open_revision_job:cancel() end
  local token = {}
  self.revision_open_token = token
  self.status = "Opening historical text…"
  local opened_view
  self.open_revision_job = require("plugins.git.backend").file_at(
    result.repo, result.revision, result.revision_path, { env = { GIT_NO_LAZY_FETCH = "1" } }, function(text, err)
      if self.revision_open_token ~= token or self.closing or self.closed then return end
      self.open_revision_job = nil
      local historical = require "plugins.git.historical_buffer"
      local buffer
      if text then buffer, err = historical.create_buffer(result.repo, result.revision, result.revision_path, text) end
      if not buffer then
        self.status = err and err.message or "Cannot open historical text"
        core.log_quiet("Commit Search open failed: %s", self.status)
        self:schedule_update(true)
        if done then done(nil) end
        return
      end
      if not new_group then self:close() end
      local view, open_error = panes.place(function() return historical.View(buffer) end, {
        pane = self.source_pane, placement = new_group and "new" or "current", focus = true,
      })
      if not view then
        core.error("Cannot open Historical Buffer: %s", tostring(open_error))
        if done then done(nil) end
        return
      end
      opened_view = view
      local line, col, line2, col2 = result.line or 1, result.col or 1
      if result.kind == "grep" then line, col, line2, col2 = grep_accept_range(result) end
      view:with_selection_state(function()
        if restore and restore.selections then
          buffer:set_selection_list(restore.selections, restore.last_selection, { sanitized = true })
        else
          buffer:set_selection(line, col, line2 or line, col2 or col)
        end
      end)
      self:restore_opened_preview_position(view, restore, line, col, line2, col2)
      self:restore_activation_focus(new_group)
      if done then done(view) end
    end
  )
  return opened_view
end

function FSView:open_buffer_result(r, new_group)
  local buffer = r.buffer
  local source_pane = self.source_pane
  local file_open = fuzzy_searcher._perf_file_open_begin(
    buffer.abs_filename or buffer.filename, "fuzzy_searcher"
  )
  local close_stage = fuzzy_searcher._perf_file_open_stage_begin("fuzzy_close_picker")
  if not new_group then self:close() end
  fuzzy_searcher._perf_file_open_stage_end(close_stage)
  fuzzy_searcher._perf_file_open_mark("open_buffer_requested", string.format("line=%d col=%d", r.line, r.col or 1))
  local view = core.root_panel:open_buffer(buffer, {
    pane = source_pane,
    placement = new_group and "new" or "current",
    focus = true,
    line = r.line, col = r.col, line2 = r.line2, col2 = r.col2,
  })
  fuzzy_searcher._perf_file_open_attach_view(view)
  fuzzy_searcher._perf_file_open_mark("open_buffer_state_restored")
  if file_open and not view then fuzzy_searcher._perf_file_open_fail("no_view") end
  return view
end

function FSView:open_file_result(r, new_group, restore, done)
  if r.revision then return self:open_historical_result(r, new_group, restore, done) end
  local path = fullpath(r)
  local file_open = fuzzy_searcher._perf_file_open_begin(path, "fuzzy_searcher")
  local line, col, line2, col2 = r.line or 1, r.col or 1, nil, nil
  if r.kind == "grep" then
    line, col, line2, col2 = grep_accept_range(r)
  end
  local source_view = self.source_view
  local source_pane = self.source_pane
  local close_stage = fuzzy_searcher._perf_file_open_stage_begin("fuzzy_close_picker")
  if not new_group then self:close() end
  fuzzy_searcher._perf_file_open_stage_end(close_stage)
  fuzzy_searcher._perf_file_open_mark("open_file_requested", string.format("line=%d col=%d", line, col))
  local function navigate(view)
    if restore and restore.selections then
      view.buffer:set_selection_list(restore.selections, restore.last_selection, { sanitized = true })
    else
      view.buffer:set_selection(line, col, line2 or line, col2 or col)
    end
    self:restore_opened_preview_position(view, restore, line, col, line2, col2)
  end
  local opened, view = xpcall(function()
    local open_stage = fuzzy_searcher._perf_file_open_stage_begin("fuzzy_core_open_file")
    local open = core.open_file
    if ImageView.is_supported(path) then
      open = core.open_image
      core.log_quiet("Fuzzy Searcher opening image %q", path)
    end
    local result = table.pack(open(path, {
      pane = source_pane,
      placement = new_group and "new" or "current",
      line = line,
      col = col,
      line2 = line2,
      col2 = col2,
      navigate = navigate,
      focus = true,
    }))
    fuzzy_searcher._perf_file_open_stage_end(open_stage)
    return table.unpack(result, 1, result.n)
  end, debug.traceback)
  if not opened then
    local open_error = view
    local project = core.root_project()
    local abs_path = project:absolute_path(project:normalize_path(path))
    local buffer = core.buffer_registry:find(abs_path)
    local pane = panes.find(source_pane)
    local active = core.active_view
    if active and active.buffer == buffer then
      view = active
    elseif pane and pane.current_view and pane.current_view.buffer == buffer then
      view = pane.current_view
    else
      fuzzy_searcher._perf_file_open_fail("core_open_file_error")
      error(open_error, 0)
    end
    core.log_quiet("Fuzzy Searcher recovered opened preview target after error: %s", open_error)
  end
  if view and view.buffer then
    fuzzy_searcher._perf_file_open_attach_view(view)
    fuzzy_searcher._perf_file_open_mark("open_file_state_restored")
  end
  if file_open and not view then fuzzy_searcher._perf_file_open_fail("no_view") end
  self:restore_activation_focus(new_group)
  return view
end

function FSView:open_focused_preview(new_group)
  if self:is_navigation_history_mode() or self:is_bookmark_mode() then return self:confirm() end
  local preview = self.preview_view
  local result = self:selected_result()
  -- Another Project opens its own file.
  if result and result.other_project then return self:confirm(new_group) end
  if not (preview and preview:extends(TextView) and result and result.file) then return false end

  local state = preview:get_selection_state()
  local restore = {
    selections = { table.unpack(state.selections or {}) },
    last_selection = state.last_selection,
    scroll = not preview.__fuzzy_markdown_preview
      and { x = preview.scroll.x, y = preview.scroll.y } or nil,
    reveal_selection = preview.__fuzzy_markdown_preview == true,
  }
  return self:open_file_result(result, new_group, restore)
end

function FSView:activate_create_path(r, new_group)
  local path = common.normalize_path(r.abs_path or r.path)
  local info = path and project_files.info(path)
  if info then
    if info.type == "dir" then
      if new_group then
        core.open_project_in_new_window(path)
        return
      end
      self:close("project_switch")
      -- Request the Project after the next frame, which no longer shows the picker.
      core.add_thread(function() core.open_project_in_same_window(path) end)
      return
    end
    return self:open_file_result({ kind = "path", file = path, abs_path = path, line = r.line }, new_group)
  end

  -- Enter can reach this row by mistake, so the disk changes only after a confirmation.
  core.nag_view:show(r.is_folder and "Create Folder?" or "Create File?", common.home_encode(path), {
    { text = "Create", default_yes = true },
    { text = "Cancel", default_no = true },
  }, function(option)
    if option.default_yes then self:create_path(r, path, new_group) end
  end)
end

function FSView:create_path(r, path, new_group)
  -- On a Machine each change waits for the Machine's reply, so it runs in a thread.
  local file_ops = require("core.file_ops")
  file_ops.run(path, function()
    if r.is_folder then
      local created, err = file_ops.mkdirp(path)
      if not created then
        core.error("Cannot create selected folder: %s", path_search.creation_error_label(err))
        return
      end
      core.log_quiet("Fuzzy Path Search: created folder path_len=%d", #path)
      path_search.forget_direct_info(path)
      self.force_refresh = true
      self.dirty = true
      self:refresh(self.input:get_text())
      self:schedule_update(true)
      return
    end

    local parent = common.dirname(path)
    local parent_info = parent and file_ops.info(parent)
    if not parent_info then
      local created, err = file_ops.mkdirp(parent)
      if not created then
        core.error("Cannot create parent folders: %s", path_search.creation_error_label(err))
        return
      end
    elseif parent_info.type ~= "dir" then
      core.error("Cannot create file because its parent is not a folder")
      return
    end

    local created, err = file_ops.create(path)
    if not created then
      core.error("Cannot create selected file: %s", path_search.creation_error_label(err))
      return
    end
    core.log_quiet("Fuzzy Path Search: created file path_len=%d", #path)
    path_search.forget_direct_info(path)
    self:open_file_result({ kind = "path", file = path, abs_path = path, line = r.line }, new_group)
  end)
end

-- The Machine adds the folder to its Projects, then the folder opens as a Project, as the Machines dialog opens one.
function FSView:open_machine_folder(r, new_group)
  local client = require("core.fs").machine
  if not client then return false end
  if not new_group then self:close("project_switch") end
  client:request("projects.add", { path = r.path }, nil, function(err, result)
    if err then return core.error("Cannot open %s: %s", r.path, err.message or err.code) end
    local key = require("core.machine_project").key(r.machine, result.path)
    core.log_quiet("Fuzzy Searcher: opening a folder of the Machine as a Project")
    core.add_thread(function()
      if new_group then core.open_project_in_new_window(key) else core.open_project_in_same_window(key) end
    end)
  end)
  return true
end

function FSView:confirm_folder_open(r, new_group)
  local path = r.abs_path or r.path or r.project
  -- A Machine Project's key is not a path on this PC. Normalization would change its separators.
  if not require("core.machine_project").is_key(path) then path = common.normalize_path(path) end
  if not path then return false end
  -- Normal activation selects the Project here. Alternate activation opens a new Window.
  local shell = system.is_hosted_surface()
  if shell and (r.kind == "project" or r.kind == "new_project") then
    core.log_quiet("Fuzzy Searcher: opening Project in %s Anvil Window without a prompt",
      new_group and "a new" or "this")
    if not new_group then self:close("project_switch") end
    core.add_thread(function()
      if new_group then
        core.open_project_in_new_window(path)
      else
        core.open_project_in_same_window(path)
      end
      self:restore_activation_focus(new_group)
    end)
    return true
  end
  local default_action = r.kind == "folder" and "filetree"
    or ((new_group or r.kind == "new_project") and not shell and "project_new" or "project_here")
  local context = {
    source_view = self.source_view,
    source_pane = panes.find(self.source_pane) or panes.active(),
    placement = new_group and "new" or "current",
  }
  local options = {
    { text = "Open File Tree", action = "filetree", default_yes = default_action == "filetree" },
    { text = shell and "Open Project" or "Open Project in This Window", action = "project_here",
      default_yes = default_action == "project_here" },
  }
  if not shell then
    options[#options + 1] = { text = "Open Project in New Window", action = "project_new",
      default_yes = default_action == "project_new" }
  end
  options[#options + 1] = { text = "Cancel", action = "cancel", default_no = true }

  core.nag_view:show(
    "Open Folder",
    string.format("How do you want to open \"%s\"?", common.home_encode(path)),
    options,
    function(option)
      if option.action == "cancel" then return end
      if self.closed then return end
      if not new_group then self:close() end
      core.add_thread(function()
        core.log_quiet("Fuzzy Searcher: selected folder action=%s", tostring(option.action))
        if option.action == "filetree" then
          command.perform_with_context("filetree:open_at_choose_path", context, path)
        elseif option.action == "project_here" then
          core.open_project_in_same_window(path)
        elseif option.action == "project_new" then
          core.open_project_in_new_window(path)
        end
        self:restore_activation_focus(new_group)
      end)
    end
  )
  return true
end

function FSView:confirm(new_group)
  -- Enter right after typing a path opens that path, even before its worker read ends.
  -- A selection below the first row shows that the user chose another row.
  local function first_row()
    local index = 1
    while self.results[index] and (self.results[index].header or self.results[index].create_path) do
      index = index + 1
    end
    return index
  end
  if self.direct_path_pending and self.selected <= first_row() then
    local query = self.direct_path_query
    local direct = self:direct_path_for(query.base, query.line, query.col, true)
    self.direct_path_result, self.direct_path_pending = direct, nil
    if direct then
      self.results = path_search.prepend_direct(self.results, direct)
      self.selected = 1
      self:skip_create_path_row()
    end
  end
  if self:can_mark_result(self.selected) then
    local indices = self:get_selected_result_indices()
    if #indices > 1 then return self:open_selected_results(indices) end
  end
  local result = self:activate_selected_result(new_group)
  self:restore_activation_focus(new_group)
  return result
end

function FSView:can_toggle_case_sensitive()
  return not self.static_mode
end

function FSView:toggle_case_sensitive()
  if not self:can_toggle_case_sensitive() then return false end
  self.case_sensitive = not self.case_sensitive
  self.current_query_key = nil
  self.force_refresh = true
  self.dirty = true
  self:schedule_update(true)
  core.log_quiet("Fuzzy Searcher: case-sensitive search %s",
    self.case_sensitive and "on" or "off")
  return true
end

function FSView:open_selected_results(indices)
  local results = {}
  local focused
  for _, index in ipairs(indices) do
    if index == self.selected then focused = self.results[index]
    else results[#results + 1] = self.results[index] end
  end
  if focused then results[#results + 1] = focused end

  local opened = {}
  local index = 0
  local function advance()
    while not self.closing and not self.closed do
      index = index + 1
      if index > #results then
        self:close()
        local last = opened[#opened]
        local pane = last and panes.pane_for_view(last)
        if pane then panes.focus(pane) end
        core.log_quiet("Fuzzy Searcher opened %d of %d selected results in new Panes", #opened, #results)
        return
      end

      local result = results[index]
      if result.revision then
        self:open_historical_result(result, true, nil, function(view)
          if view then opened[#opened + 1] = view end
          advance()
        end)
        return
      end
      local ok, view = pcall(function()
        if result.buffer and result.line then
          return core.root_panel:open_buffer(result.buffer, {
            pane = self.source_pane, placement = "new", focus = true,
            line = result.line, col = result.col, line2 = result.line2, col2 = result.col2,
          })
        end
        return self:open_file_result(result, true)
      end)
      if ok and view then opened[#opened + 1] = view
      else core.error("Cannot open selected result: %s", tostring(view or "open failed")) end
    end
  end
  advance()
  return true
end

function FSView:activate_selected_result(new_group)
  local r = self:selected_result()
  if not r then return end
  if r.activate then
    local source = self.source_view
    self:close()
    return r.activate(source, new_group and { placement = "new", focus = true } or nil)
  end
  if self.bookmark_open_cancel then self.bookmark_open_cancel(); self.bookmark_open_cancel = nil end
  self.bookmark_activation = nil
  if r.kind == "bookmark" then
    local token, completed = {}, false
    local query = self.input:get_text()
    self.bookmark_activation = token
    self.status = "Checking Bookmark location…"
    local cancel = require("core.bookmarks").open_target(r.bookmark, function(target, reason)
      completed = true
      if self.closed or self.closing or self.bookmark_activation ~= token then return end
      self.bookmark_activation, self.bookmark_open_cancel = nil, nil
      if self.input:get_text() ~= query or not panes.contains(self.source_pane) then return end
      local selected = self:selected_result()
      if not selected or selected.bookmark ~= r.bookmark then return end
      if not target then
        self.status = reason
        self:schedule_update(true)
        return
      end
      self:open_buffer_result({ buffer = target.buffer, line = target.line, col = 1 }, new_group)
      self:restore_activation_focus(new_group)
    end)
    if not completed then self.bookmark_open_cancel = cancel end
    return true
  end
  if r.kind == "navigation_place" then
    local pane = panes.find(self.source_pane)
    local view, err, destination
    if new_group then
      destination, err = panes.copy_history_entry(pane, r.history_entry)
      view = destination and destination.current_view
    else
      view, err = panes.go_to_history_entry(pane, r.history_entry)
    end
    if not view then
      self.status = err
      self.dirty = true
      self:schedule_update(true)
      core.log_quiet("Navigation History Search: activation failed: %s", err)
      return false
    end
    if new_group then
      core.log_quiet("Navigation History Search: copied place from pane=%s to pane=%s",
        pane.id, destination.id)
    else
      self:close()
      panes.focus(pane)
      core.log_quiet("Navigation History Search: restored pane=%s index=%d",
        pane.id, pane.history.index)
    end
    return true
  end
  if r.kind == "command" then
    local cmd = r.command
    local metadata = command.get_metadata(cmd) or {}
    local placement = new_group and metadata.supports_placement and "new" or "current"
    local context = {
      source_view = self.source_view,
      source_pane = panes.find(self.source_pane) or panes.active(),
      placement = placement,
    }
    if not new_group then self:close() end
    if command.perform_with_context(cmd, context) then
      remember_command(cmd)
      fuzzy_searcher.record_command_use(cmd)
    end
    return
  end
  if self.file_picker then
    local candidate = path_search.file_picker_candidate(self.file_picker, r)
    if not candidate then return end
    local path = candidate.path
    local info = project_files.info(path)
    if not info or (candidate.type == "folder" and info.type ~= "dir")
        or (candidate.type == "file" and info.type ~= "file") then
      self.force_refresh = true
      self.dirty = true
      self:refresh(self.input:get_text())
      self:schedule_update(true)
      return
    end
    if not path_search.file_picker_accepts(self.file_picker, candidate) then
      if candidate.type == "folder" and self.file_picker.select == "file" then
        self.input:set_text(common.normalize_path(path) .. PATHSEP)
        ensure_input_focus(self, "file-picker-browse-folder")
      end
      return
    end
    local picker = self.file_picker
    local context = {
      source_view = self.source_view,
      source_pane = panes.find(self.source_pane) or panes.active(),
      placement = new_group and "new" or "current",
    }
    self.file_picker_finished = true
    if not new_group then self:close() end
    core.log_quiet("File Picker: selected type=%s", candidate.type)
    picker.submit(common.normalize_path(path), context)
    return
  end
  if r.kind == "create_path" then
    return self:activate_create_path(r, new_group)
  end
  if r.kind == "machine_folder" then return self:open_machine_folder(r, new_group) end
  if r.kind == "folder" or r.kind == "project" or r.kind == "new_project"
      or (r.kind == "path" and r.is_folder and r.project) then
    return self:confirm_folder_open(r, new_group)
  end
  if r.terminal then
    self:close()
    return fuzzy_searcher.terminals.open(r)
  end
  if r.kind == "more" then return fuzzy_searcher.other_projects.more(self, r) end
  if r.other_project then
    self:close()
    return fuzzy_searcher.other_projects.open(r)
  end
  if r.buffer and r.line then
    return self:open_buffer_result(r, new_group)
  end
  if r.file then
    if not r.revision and (r.kind == "path" or r.kind == "file")
      and core.try_open_file_in_project(fullpath(r), {
        line = r.line, col = r.col, placement = new_group and "new" or "current",
      }) then
      self:close()
      return true
    end
    return self:open_file_result(r, new_group)
  end
end

function FSView:search_status_label()
  local status = self.status or ""
  return status:match("^(Searching.-…)") or status:match("^(Indexing.-…)")
end

function FSView:poll_modifier_result_metadata()
  local options = self.query_modifiers
  if not (options and options.active and not options.commit)
    or not (options.min_size or options.sort == "size" or options.sort == "date")
  then
    self.next_modifier_metadata_poll = nil
    return
  end
  local now = system.get_time()
  if now < (self.next_modifier_metadata_poll or 0) then return end
  self.next_modifier_metadata_poll = now + 0.5
  for _, result in ipairs(self.results or {}) do
    local path = result.abs_path or result.path
    if path and not result.is_folder then
      local info = project_files.info(path)
      local size_changed = options.min_size or options.sort == "size"
      size_changed = size_changed and info and info.size ~= result.file_size
      local date_changed = options.sort == "date"
        and info and info.modified ~= result.file_modified
      if not info or size_changed or date_changed then
        self.modifier_metadata = nil
        self.force_refresh = true
        self.dirty = true
        core.log_quiet("Fuzzy Searcher refreshed changed result metadata: %s", path)
        return
      end
    end
  end
end

function FSView:prepare_visible_grep_context(metrics)
  if not self:is_visible() then return end
  local first, shift = self:displayed_list_offset(metrics)
  local last = math.min(#self.results, first + metrics.result_rows - 1 + (shift > 0 and 1 or 0))
  local locations, rows = {}, {}
  for i = first, last do
    local result = self.results[i]
    if result.kind == "grep" and not result.header then
      result.enclosing_symbol = nil
      if result.abs_path and not result.terminal then
        locations[#locations + 1] = {
          path = result.abs_path,
          line = tonumber(result.line) or 1,
          col = tonumber(result.col or result.content_match_start) or 1,
        }
        rows[#rows + 1] = result
      end
    end
  end
  if #locations == 0 then return end

  -- Share one open-Buffer snapshot across visible rows. Painting only reads
  -- these results; the index keeps context current after edits and rescans.
  local perf = core.perf_frame_stats and package.loaded["core.perf"]
  local started = perf and system.get_time()
  local symbols = require("core.treesitter.symbol_index").enclosing_symbols(
    locations, { kinds = { "function", "method" } }
  )
  for i, entry in ipairs(symbols) do
    local symbol = entry.symbol
    if symbol and symbol.name and symbol.name ~= "" then rows[i].enclosing_symbol = symbol end
  end
  if perf then
    perf.add_detail("fuzzy_grep_context_ms", (system.get_time() - started) * 1000)
    perf.add_detail("fuzzy_grep_context_rows", #locations)
  end
end

function FSView:update()
  if self.closing then
    local _, _, complete = self:closing_transition()
    if complete then
      self:finish_close()
      return
    end
    self:layout()
    FSView.super.update(self)
    return
  end
  self:layout()
  FSView.super.update(self)
  if self._awaiting_textinput and not self._awaiting_textinput.logged and system.get_time() - self._awaiting_textinput.time > 0.25 then
    local a = self._awaiting_textinput
    a.logged = true
    fuzzy_focus_log("textinput-missing-after-key", self,
      "key=" .. tostring(a.key) ..
      " stroke=" .. tostring(a.stroke) ..
      " before_len=" .. tostring(a.text_len) ..
      " mods=" .. modal_modkeys_string())
  end
  local expected_preview_focus = self:is_preview_focused()
  if self.input and core.active_view ~= self.input.textview and not expected_preview_focus then
    local state = view_label(core.active_view) .. "|" .. view_label(self.child_active)
    if state ~= self._last_unexpected_focus_state then
      self._last_unexpected_focus_state = state
      fuzzy_focus_log("update-unexpected-active", self)
    end
    if core.root_panel:modal_input_owner() == self then
      ensure_input_focus(self, "update-restore-input")
    end
  else
    self._last_unexpected_focus_state = nil
  end
  self:poll_modifier_result_metadata()
  self:refresh(self.input:get_text())
  self:restore_position()
  if self.marked_results_snapshot ~= self.results then
    self.marked_results_snapshot = self.results
    self:prune_result_marks()
  end
  local metrics = self:list_metrics()
  self.list_scroll.y = common.clamp(self.list_scroll.y, 0,
    math.max(0, #self.results - metrics.result_rows) * metrics.lh)
  self:move_towards(self.list_scroll, "y", (self.viewport_offset - 1) * metrics.lh, 0.2, "scroll")
  self:update_selected_preview()
  self:prepare_visible_grep_context(metrics)
  if self:is_visible() and self:search_status_label() then
    core.redraw = true
  end

  local hit = self:result_at_point(self.mouse.x, self.mouse.y)
  self.hovered_result = type(hit) == "number"
    and self.results[hit] and not self.results[hit].header and hit or nil
  if self.hovered_result then
    self.cursor = "hand"
    core.request_cursor(self.cursor)
  end
end

function FSView:draw()
  if not self:is_visible() then return false end
  local scale, visible
  if self.closing then
    scale, visible = self:closing_transition()
  else
    scale, visible = self:opening_transition()
  end
  if not visible then return false end
  local inset_x = self.size.x * (1 - scale) / 2
  local inset_y = self.size.y * (1 - scale) / 2
  require("core.card").show_above_sidebar(self.position.x + inset_x, self.position.y + inset_y,
    self.size.x * scale, self.size.y * scale, fuzzy_searcher.card_radius() * scale)
  self.drawing_scale = scale
  local drawn = fuzzy_searcher.open_transition.draw(self, scale, function()
    return self:draw_open_content()
  end)
  self.drawing_scale = nil
  return drawn
end

---Draw part of the card's surface: the background and wallpaper, like the surface behind an Editor.
---The image stays fixed while the card scales, so the transform is lifted for it.
function FSView:draw_surface(x, y, w, h)
  if config.wallpaper == "none" then
    renderer.draw_rect(x, y, w, h, style.background)
    return
  end
  local scale = self.drawing_scale or 1
  if scale == 1 then
    core.root_panel:draw_wallpaper_region(x, y, w, h)
  else
    local cx, cy = self.position.x + self.size.x / 2, self.position.y + self.size.y / 2
    renderer.pop_transform()
    core.root_panel:draw_wallpaper_region(cx + (x - cx) * scale, cy + (y - cy) * scale, w * scale, h * scale)
    renderer.push_transform(cx, cy, scale, 1)
  end
  renderer.draw_rect(x, y, w, h, style.wallpaper_surface(style.background, 0.5))
end

---Fit the status and the active Search Modifiers into a width.
function FSView:status_layout(font, max_width)
  local full_status = tostring(self.status or "")
  -- "No matches" is true only for this Project's files. The rows of providers and other Projects show below it.
  local added = self.item_rows
  if full_status:match("^No ") and self.own_results
      and (#self.own_results == 0 and #self.results > 0 or added and added.joined == self.own_results) then
    full_status = ""
  end
  local modifier = self:search_modifier_text()
  if modifier ~= "" and (self.modifier_font_base ~= font or self.modifier_font_size ~= font:get_size()) then
    self.modifier_font = font:copy(font:get_size(), { italic = true })
    self.modifier_font_base = font
    self.modifier_font_size = font:get_size()
  end
  local modifier_font = modifier ~= "" and self.modifier_font or font
  local gap = modifier ~= "" and full_status ~= "" and font:get_width("  ") or 0
  if modifier ~= "" then
    local available = max_width
    if full_status ~= "" and font:get_width(full_status) + modifier_font:get_width(modifier) + gap > max_width then
      available = max_width / 2
    end
    modifier = truncate_text(modifier_font, modifier, available)
  end
  if modifier == "" then gap = 0 end
  local status = truncate_text(font, full_status, max_width - modifier_font:get_width(modifier) - gap)
  local status_w = status ~= "" and font:get_width(status) or 0
  return {
    status = status, modifier = modifier, modifier_font = modifier_font, gap = gap, status_w = status_w,
    width = status_w + gap + (modifier ~= "" and modifier_font:get_width(modifier) or 0),
  }
end

---Draw the status so that it ends at `right`.
function FSView:draw_status(font, right, y, max_width)
  local layout = self:status_layout(font, max_width)
  local status, modifier, modifier_font = layout.status, layout.modifier, layout.modifier_font
  local x = right - layout.width
  local label = status:match("^(Searching.-…)") or status:match("^(Indexing.-…)")
  if not label then
    renderer.draw_text(font, status, x, y, style.dim)
  else
    local width = font:get_width(label)
    local radius = font:get_width("MMMM")
    -- Start and finish outside the label so the repeated wave fades cleanly.
    local center = (system.get_time() % 0.6) / 0.6 * (width + radius * 2) - radius
    for first, letter in label:gmatch("()([%z\1-\127\194-\244][\128-\191]*)") do
      local offset = font:get_width(label:sub(1, first - 1))
      local distance = math.abs(offset + font:get_width(letter) / 2 - center)
      local amount = math.max(0, 1 - distance / radius)
      amount = amount * amount * (3 - 2 * amount)
      renderer.draw_text(font, letter, x + offset, y, common.lerp(style.dim, style.accent, amount))
    end
    renderer.draw_text(font, status:sub(#label + 1), x + width, y, style.dim)
  end
  if modifier ~= "" then
    renderer.draw_text(modifier_font, modifier, x + layout.status_w + layout.gap, y,
      common.lerp(style.dim, style.accent, 0.6))
  end
end

function FSView:draw_open_content()
  if not self:is_visible() then return false end
  local draw_scope = fuzzy_searcher._perf_scope_begin("fuzzy_searcher", true)

  local card = require "core.card"
  local phase_scope = fuzzy_searcher._perf_scope_begin("widget_chrome")
  if self.updated and self.size.x > 0 and self.size.y > 0 then
    card.draw(self.position.x, self.position.y, self.size.x, self.size.y, fuzzy_searcher.card_radius(),
      function(bx, by, bw, bh) self:draw_surface(bx, by, bw, bh) end)
  end
  local widget_drawn = FSView.super.draw(self)
  fuzzy_searcher._perf_scope_end(phase_scope)
  if not widget_drawn then
    fuzzy_searcher._perf_scope_end(draw_scope)
    return false
  end

  phase_scope = fuzzy_searcher._perf_scope_begin("list_setup")
  local pad = style.padding.x
  local inset = fuzzy_searcher.card_inset()
  local font = style.code_font
  local m = self:list_metrics(font)
  local x, y, w, h = m.x, m.y, m.w, m.h
  local top, list_w, lh = m.top, m.list_w, m.lh
  local row_padding = m.row_padding
  self:ensure_selection_visible()
  local first, scroll_shift = self:displayed_list_offset(m)

  local project = self:chip_project()
  if project then
    local textview = self.input.textview
    local _, line_y = textview:get_line_screen_position(1)
    fuzzy_searcher.projects.draw_query_chip(project, x + pad, line_y + textview:get_line_text_y_offset(),
      textview:get_font(), self.size.x * 0.25)
  end
  local status_font = style.view_text_font
  self:draw_status(status_font, x + w - pad,
    self.input.position.y + math.floor((self.input.size.y - status_font:get_height()) / 2), w * 0.45)
  local border = card.border_width()
  renderer.draw_rect(x + border, m.divider_y, w - 2 * border, border, style.card_border)
  local full_width_mode = self:is_full_width_mode()
  local vertical_preview = m.vertical_preview
  local command_mode = self:is_command_mode()

  core.push_clip_rect(x, top, list_w, m.list_h)
  local row_text_w = list_w - (pad * 2)
  local pane_markers = fuzzy_searcher.current_file_pane_markers(pad)
  local header_font = style.get_small_font(style.view_text_font)
  local row_radius = 4 * SCALE
  fuzzy_searcher._perf_scope_end(phase_scope)

  phase_scope = fuzzy_searcher._perf_scope_begin("result_scan")
  local last = math.min(#self.results, first + m.result_rows - 1 + (scroll_shift > 0 and 1 or 0))
  local has_visible_split = false
  for idx = first, last do
    local r = self.results[idx]
    if r and (r.kind == "grep" or r.kind == "bookmark" or r.kind == "navigation_place" and r.buffer) then
      has_visible_split = true; break
    end
  end
  local grep_edit_metadata_width = has_visible_split and fuzzy_searcher.grep_edit_metadata_width(font)
  fuzzy_searcher._perf_scope_end(phase_scope)

  local results_scope = fuzzy_searcher._perf_scope_begin("result_rows")
  local metadata_rows, metadata_columns = fuzzy_searcher.visible_file_metadata(
    self, font, first, last
  )
  core.push_clip_rect(x, m.results_top, list_w, m.result_rows * lh)
  -- Each file group starts at its first visible result, not at its off-screen head.
  local previous_rendered_file_kind = nil
  local previous_rendered_file = nil
  local previous_rendered_line_x = nil
  local previous_rendered_context_x = nil
  local function reset_rendered_file_group()
    previous_rendered_file_kind = nil
    previous_rendered_file = nil
    previous_rendered_line_x = nil
    previous_rendered_context_x = nil
  end
  -- Row backgrounds go below the highlights, which glide across them in list coordinates.
  local row_x, row_w = x + inset, list_w - 2 * inset
  local range_first = self.range_anchor and math.min(self.range_anchor, self.selected)
  local range_last = self.range_anchor and math.max(self.range_anchor, self.selected)
  for idx = first, last do
    local r = self.results[idx]
    if not r.header and idx ~= self.selected and (range_first and idx >= range_first and idx <= range_last
        or self:can_mark_result(idx) and self.marked_result_keys[self:result_selection_key(r)]) then
      renderer.draw_rounded_rect(row_x, m.results_top + (idx - first) * lh - scroll_shift, row_w, lh, row_radius,
        style.fuzzy_searcher_result_mark_background)
    end
  end
  local list_top = m.results_top - (first - 1) * lh - scroll_shift
  local function highlight_row(highlight, idx, color)
    local r = idx and self.results[idx]
    if r and not r.header then highlight:step((idx - 1) * lh, lh) else highlight:step() end
    highlight:draw(row_x, list_top, row_w, row_radius, color)
  end
  highlight_row(self.selection_highlight, self.selected, style.card_selection)
  highlight_row(self.hover_highlight, self.hovered_result, style.fuzzy_searcher_result_hover_background)
  for idx = first, last do
    local r = self.results[idx]
    local yy = m.results_top + (idx - first) * lh - scroll_shift
    local row_y = yy + row_padding
    local row_scope
    if core.perf_draw_scope_active then
      row_scope = fuzzy_searcher._perf_scope_begin(
        r.header and "header" or ("kind:" .. tostring(r.kind or "default"))
      )
    end
    if r.header then
      reset_rendered_file_group()
      if r.separator then
        renderer.draw_rect(x + pad, yy + math.floor(lh / 2), math.max(0, row_text_w), border, style.card_border)
      elseif r.project then
        fuzzy_searcher.projects.draw_chip(r.project, x + pad,
          yy + math.floor((lh - header_font:get_height()) / 2), row_text_w, header_font, style.dim)
      else
        renderer.draw_text(header_font, truncate_text(header_font, r.label, row_text_w), x + pad,
          yy + math.floor((lh - header_font:get_height()) / 2), style.dim)
      end
    else
      r._copy_x = nil
      if not r.revision and (r.kind == "file" or (r.kind == "path" and r.file)) then
        local path = fullpath(r)
        local marker = path and pane_markers[common.path_compare_key(path)]
        if marker then
          local marker_width = marker.font:get_width(marker.text)
          renderer.draw_text(
            marker.font, marker.text,
            x + pad - marker_width,
            yy + math.floor((lh - marker.font:get_height()) / 2),
            style.titlebar_pane_number
          )
        end
      end
      if r.kind == "bookmark" then
        reset_rendered_file_group()
        draw_grep_result_row(font, r, x + pad, row_y, row_text_w, false, nil, nil, 0)
      elseif r.kind == "grep" or r.kind == "navigation_place" and r.buffer then
        local file = fuzzy_searcher.group_key(r)
        local collapse_file = file ~= "" and previous_rendered_file_kind == r.kind
          and file == previous_rendered_file
        previous_rendered_line_x, previous_rendered_context_x = draw_grep_result_row(
          font, r, x + pad, row_y, row_text_w, collapse_file,
          previous_rendered_line_x, previous_rendered_context_x,
          r.kind == "navigation_place" and 0 or grep_edit_metadata_width)
        previous_rendered_file_kind = r.kind
        previous_rendered_file = file
      elseif r.kind == "navigation_place" then
        reset_rendered_file_group()
        local cx = x + pad
        local prefix = r.current and "● " or "^ "
        cx = renderer.draw_text(font, prefix, cx, row_y, style.dim)
        local icon = view_icons.for_view(r.view)
        local icon_width = view_icons.draw(icon, cx, row_y, font:get_height())
        if icon_width > 0 then cx = cx + icon_width + style.padding.x end
        local path_w, gap, text_w = grep_row_columns(math.max(0, x + pad + row_text_w - cx))
        fuzzy_searcher.set_copy_span(r, cx,
          draw_highlighted_text(style.view_text_font, r.label, cx, row_y, path_w, style.text, r.match_spans))
        draw_highlighted_text(style.get_small_font(font), r.text, cx + path_w + gap,
          row_y, text_w, style.dim, r.content_spans)
      elseif r.kind == "file" then
        reset_rendered_file_group()
        local file_text_w = fuzzy_searcher.draw_file_metadata(
          font, r, x + pad, row_y, row_text_w, metadata_rows[idx], metadata_columns, true)
        local _, name_end, text_x = draw_file_result_row(
          font, r.file or r.label, r.match_spans, "", x + pad, row_y,
          file_text_w, nil, r.prefix_span, r.root_role, true, nil, r.revision
        )
        if text_x then fuzzy_searcher.set_copy_span(r, text_x, name_end) end
      elseif r.kind == "folder" then
        reset_rendered_file_group()
        local file_text_w = fuzzy_searcher.draw_file_metadata(
          font, r, x + pad, row_y, row_text_w, metadata_rows[idx], metadata_columns, true)
        draw_path_result_row(font, r, x + pad, row_y, file_text_w)
      elseif r.kind == "symbol" then
        local symbol_x = x + pad
        local symbol_path_w, symbol_gap = grep_row_columns(row_text_w, 0.33)
        local file = tostring(r.file or "")
        local collapse_file = file ~= "" and previous_rendered_file_kind == "symbol"
          and file == previous_rendered_file
        previous_rendered_line_x = fuzzy_searcher.draw_symbol_result_row(
          font, r, symbol_x, row_y, row_text_w, lh, collapse_file,
          previous_rendered_line_x, metadata_rows[idx], metadata_columns
        )
        previous_rendered_context_x = nil
        previous_rendered_file_kind = "symbol"
        previous_rendered_file = file
        renderer.draw_rect(
          symbol_x + symbol_path_w + math.floor(symbol_gap / 2),
          yy, style.divider_size, lh, style.divider)
      elseif r.kind == "command" then
        reset_rendered_file_group()
        draw_command_result_row(font, r, x + pad, row_y, row_text_w)
      elseif r.kind == "project" then
        reset_rendered_file_group()
        draw_project_result_row(font, r, x + pad, row_y, row_text_w)
      elseif r.kind == "path" or r.kind == "create_path" then
        reset_rendered_file_group()
        draw_path_result_row(font, r, x + pad, row_y, row_text_w)
      elseif r.kind == "new_project" or r.kind == "machine_folder" then
        reset_rendered_file_group()
        draw_new_project_result_row(font, r, x + pad, row_y, row_text_w)
      elseif r.kind == "item" then
        reset_rendered_file_group()
        local name_x, name_end = fuzzy_searcher.item_rows.draw(font, r, x + pad, row_y, row_text_w,
          fuzzy_searcher.file_icons.column_width(font:get_height()), draw_highlighted_text)
        fuzzy_searcher.set_copy_span(r, name_x, name_end)
      elseif r.kind == "more" then
        reset_rendered_file_group()
        -- The label lines up with the file names above it, in their font.
        local indent, label_font = fuzzy_searcher.file_icons.column_width(font:get_height()), style.view_text_font
        fuzzy_searcher.set_copy_span(r, x + pad + indent, renderer.draw_text(label_font,
          truncate_text(label_font, r.label, row_text_w - indent), x + pad + indent,
          row_y + math.floor((font:get_height() - label_font:get_height()) / 2), style.dim))
      else
        local label, spans, prefix = result_list_label_and_spans(r)
        fuzzy_searcher.set_copy_span(r, x + pad + font:get_width(prefix or ""),
          draw_prefixed_highlighted_text(font, prefix, label, x + pad, row_y, row_text_w, style.text, spans))
        reset_rendered_file_group()
      end
      -- Draw after the row so copied-result feedback takes precedence over
      -- fuzzy-match backgrounds as well as the selected-row background.
      local flash_color = self:copy_flash_color(idx)
      if flash_color and r._copy_x and r._copy_w > 0 then
        renderer.draw_rect(r._copy_x, yy + 1, r._copy_w, math.max(1, lh - 2), flash_color)
      end
    end
    fuzzy_searcher._perf_scope_end(row_scope)
  end
  if has_visible_split then
    local path_w, gap = grep_row_columns(row_text_w)
    local sx = x + pad + path_w + gap / 2
    renderer.draw_rect(
      sx, m.results_top, card.border_width(),
      math.max(0, last - first + 1) * lh, style.card_border
    )
  end
  core.pop_clip_rect()
  local track = self:list_scroll_track(m)
  if track then
    renderer.draw_rounded_rect(track.x, track.thumb_y, track.w, track.thumb_h, track.w / 2, style.scrollbar)
  end
  core.pop_clip_rect()
  fuzzy_searcher._perf_scope_end(results_scope)

  phase_scope = fuzzy_searcher._perf_scope_begin("preview")
  local r = self:selected_result()
  local px, py, preview_w, preview_h = self:preview_bounds()
  if not (full_width_mode and not vertical_preview) and preview_w > 0 and preview_h > 0 then
    if r and r.kind == "navigation_place" and not r.buffer then
      fuzzy_searcher.draw_preview_info(px, py, preview_w, preview_h, r.label, style.accent,
        r.text, r.content_spans, nil, "Enter: restore")
    elseif r and r.kind == "command" then
      fuzzy_searcher.draw_preview_info(px, py, preview_w, preview_h, "Command", style.accent,
        r.command, r.match_spans, r.info or command_preview_info(r.command))
    elseif r and r.kind == "create_path" then
      fuzzy_searcher.draw_preview_info(px, py, preview_w, preview_h, r.is_folder and "Create Folder" or "Create File",
        style.good, display_root(r.path), nil, nil,
        r.is_folder and "Enter: create" or "Enter: create  ·  Ctrl+Enter: create and open in a new Pane Group")
    elseif r and r.kind == "project" then
      fuzzy_searcher.projects.draw_preview(fuzzy_searcher.projects.of(r), px, py, preview_w, preview_h)
    elseif r and r.kind == "machine_folder" then
      fuzzy_searcher.draw_preview_info(px, py, preview_w, preview_h, "Open as Project", style.accent,
        display_root(r.path), nil, nil, nil)
    elseif r and r.kind == "path" and r.is_folder then
      fuzzy_searcher.draw_preview_info(px, py, preview_w, preview_h, "Folder",
        style.accent, display_root(r.project or r.path), r.match_spans, nil,
        "Enter: open here  ·  Ctrl+Enter: open in a new Anvil Window")
    else
      local preview = self.preview_view
      local preview_phase_scope
      if preview then
        preview_phase_scope = fuzzy_searcher._perf_scope_begin("preview_draw")
        draw_view_in_rect(preview, px, py, preview_w, preview_h, r)
        fuzzy_searcher._perf_scope_end(preview_phase_scope)
      elseif self.preview_blocked then
        preview_phase_scope = fuzzy_searcher._perf_scope_begin("preview_placeholder")
        core.push_clip_rect(px, py, preview_w, preview_h)
        draw_preview_placeholder("Preview unavailable", self.preview_blocked.reason .. " — " .. basename(self.preview_blocked.path), px, py, preview_w, preview_h)
        core.pop_clip_rect()
        fuzzy_searcher._perf_scope_end(preview_phase_scope)
      end
    end
    -- A line divides the list from the preview, like the line below the query.
    local edge = card.border_width()
    if vertical_preview then
      renderer.draw_rect(x + edge, m.top + m.list_h + math.floor(fuzzy_searcher.card_inset() / 2), w - 2 * edge, edge,
        style.card_border)
    else
      renderer.draw_rect(x + list_w, m.divider_y, edge, y + h - edge - m.divider_y, style.card_border)
    end
  end
  fuzzy_searcher._perf_scope_end(phase_scope)
  fuzzy_searcher._perf_scope_end(draw_scope)
  return true
end


local function picker_active()
  return current_picker() ~= nil
end

local function picker_close()
  local view = current_picker()
  if view then view:close() end
end

local function picker_confirm()
  local view = current_picker()
  if view then view:confirm(false) end
end

local function picker_confirm_new_group()
  local view = current_picker()
  if view then view:confirm(true) end
end

poi.add_activation_provider("fuzzy-searcher-result", {
  priority = 300,
  point_at_caret = function(_, focused_view)
    local view = current_picker()
    if not view then return nil end
    if view:is_preview_focused() and focused_view == view.preview_view then
      local line, col, line2, col2 = focused_view.buffer:get_selection()
      return {
        kind = "fuzzy-preview-position",
        alternate_placement = "new",
        line = line,
        col = col,
        line2 = line2,
        col2 = col2,
        text_bounds = true,
        activate = function(_, _, opts)
          return view:open_focused_preview(opts and opts.placement == "new") ~= false
        end,
      }
    end
    if view:is_preview_focused() then return nil end
    return {
      kind = "fuzzy-search-result",
      alternate_placement = "new",
      line = 1,
      col = 1,
      line2 = 1,
      col2 = 2,
      text_bounds = true,
      activate = function(_, _, opts)
        view:confirm(opts and opts.placement == "new")
        return true
      end,
    }
  end,
})

local function picker_reveal_selected_in_explorer()
  local view = current_picker()
  if view then view:reveal_selected_in_explorer() end
end

function fuzzy_searcher.select_in_picker(method, ...)
  local view = current_picker()
  if not view then return end
  view.selection_moved = true
  view[method](view, ...)
  view:schedule_update(true)
end

local function picker_next() fuzzy_searcher.select_in_picker("select_delta", 1) end
local function picker_previous() fuzzy_searcher.select_in_picker("select_delta", -1) end

local function selected_text_for_search()
  local view = core.active_view
  local buffer = view and view.buffer
  if not buffer then return "" end
  local text = buffer:get_text(table.unpack({ buffer:get_selection() })) or ""
  return text
end

local function quote_exact_query(text)
  text = tostring(text or "")
  return '"' .. text:gsub('"', '""') .. '"'
end

function fuzzy_searcher.prompt_with_search_query(mode, query, before)
  if mode == "#" or mode == "$" then
    if before == nil then
      before = fuzzy_searcher.split_prompt_mode_marker(fuzzy_searcher.restored_prompt_text(mode))
    end
  else
    before = ""
  end
  return before .. mode .. query
end

local function switch_picker_prefix(view, prefix)
  prefix = prefix or ""
  if view.file_picker then
    ensure_input_focus(view, "file-picker-fixed-mode")
    return false
  end
  local old_text = view.input and view.input:get_text() or ""
  local before, old_mode, query = fuzzy_searcher.split_prompt_mode_marker(old_text)
  if old_mode == "" then
    before, query = "", old_text
  elseif old_mode ~= "#" and old_mode ~= "$" then
    before = ""
  end
  if prefix == "" then
    fuzzy_searcher.record_prompt_history_text(old_text)
    fuzzy_searcher.apply_prompt_history_text(view, "", false)
    ensure_input_focus(view, "switch-prefix-files-empty")
    return
  end
  if old_mode == prefix then
    ensure_input_focus(view, "switch-prefix-same-mode")
    return
  end
  fuzzy_searcher.record_prompt_history_text(old_text)

  local new_text, select_query
  if query == "" and before == "" then
    new_text, select_query = fuzzy_searcher.restored_prompt_text(prefix)
  else
    new_text = fuzzy_searcher.prompt_with_search_query(prefix, query, before ~= "" and before or nil)
    select_query = true
  end

  core.log_quiet("Fuzzy Searcher: switched mode %s to %s; query starts at %d",
    old_mode, prefix, fuzzy_searcher.prompt_query_start(new_text))
  fuzzy_searcher.apply_prompt_history_text(view, new_text, select_query)
  ensure_input_focus(view, "switch-prefix")
end

local function current_file_query(path)
  path = path and common.normalize_path(path)
  if not path then return "" end
  local resolved = project_paths.resolve(path)
  if resolved and resolved.entry and resolved.entry.role == "root" then
    return resolved.relpath
  end
  return path
end

local function open_current_file()
  local view = current_picker()
  local path = view and (view:selected_file_path() or view.source_context_path)
    or file_context.current_context_path()
  if view and view.static_mode then
    view:close()
    view = nil
  end
  if view then switch_picker_prefix(view, "")
  else open(""); view = current_picker() end
  if not view then return nil end

  local query = current_file_query(path)
  view.input:set_text(query, false)
  local info = path and project_files.info(path)
  if info and info.type == "file" then
    local name = common.basename(query)
    local start_col = #query - #name + 1
    view.input.textview.buffer:set_selection(1, #query + 1, 1, start_col)
  end
  view.current_query_key = nil
  view.force_refresh = true
  view.dirty = true
  view:schedule_update(true)
  ensure_input_focus(view, "open-current-file")
  return view
end

function open(prefix, opts)
  prefix = prefix or ""
  opts = opts or {}
  local select_seeded_query = false
  local view = current_picker()
  if view and view.file_picker then
    view:close("replaced")
    view = nil
  end
  if view then
    switch_picker_prefix(view, prefix)
    return view
  end
  if prefix == "#" then
    local selection = selected_text_for_search()
    if selection ~= "" then
      prefix = fuzzy_searcher.prompt_with_search_query(prefix, quote_exact_query(selection))
      select_seeded_query = true
      core.log_quiet("Text Search: seeded selected text; query starts at %d",
        fuzzy_searcher.prompt_query_start(prefix))
    end
  end
  local initial_text, select_restored_query
  if prefix == "" or prefix == "@" then
    initial_text, select_restored_query = prefix, false
  else
    initial_text, select_restored_query = fuzzy_searcher.restored_prompt_text(prefix)
  end
  active_view = FSView(initial_text, opts)
  core.fuzzy_searcher_active_view = active_view
  if select_seeded_query then
    -- Keep the saved file scope and marker outside the selected search text.
    active_view.input.textview.buffer:set_selection(
      1, #initial_text + 1, 1, fuzzy_searcher.prompt_query_start(initial_text)
    )
  end
  if select_restored_query then
    fuzzy_searcher.apply_prompt_history_text(active_view, initial_text, true)
  end
  return active_view
end

function fuzzy_searcher.open_project_symbols(symbol, opts)
  opts = opts or {}
  local view = current_picker()
  if view then view:close("replaced") end
  local prompt = fuzzy_searcher.prompt_with_search_query("$", tostring(symbol or ""))
  core.log_quiet("Project Symbol Search: opened code symbol; query starts at %d",
    fuzzy_searcher.prompt_query_start(prompt))
  active_view = FSView(prompt, {
    source_view = opts.source_view,
    source_pane = opts.source_pane,
    case_sensitive = opts.case_sensitive == true,
  })
  core.fuzzy_searcher_active_view = active_view
  return active_view
end

function fuzzy_searcher.normalize_file_picker_options(opts)
  opts = opts or {}
  local select_type = opts.select or "any"
  assert(select_type == "any" or select_type == "file" or select_type == "folder",
    "File Picker select must be 'any', 'file', or 'folder'")
  assert(type(opts.submit) == "function", "File Picker requires submit")
  assert(opts.cancel == nil or type(opts.cancel) == "function", "File Picker cancel must be a function")

  local extensions, extension_list
  if opts.extensions ~= nil then
    assert(select_type ~= "folder", "a folder File Picker cannot filter file extensions")
    assert(type(opts.extensions) == "table", "File Picker extensions must be a list")
    extensions, extension_list = {}, {}
    for _, value in ipairs(opts.extensions) do
      local extension = tostring(value):lower():gsub("^%.", "")
      assert(extension ~= "" and not extension:find("[/\\]", 1),
        "File Picker extensions must contain extension names")
      if not extensions[extension] then
        extensions[extension] = true
        extension_list[#extension_list + 1] = extension
      end
    end
    assert(#extension_list > 0, "File Picker extensions must not be empty")
  end

  return {
    select = select_type,
    submit = opts.submit,
    cancel = opts.cancel,
    label = opts.label,
    extensions = extensions,
    extension_query = extension_list and ("ext:" .. table.concat(extension_list, ";")) or nil,
  }
end

function fuzzy_searcher.open_file_picker(opts)
  opts = opts or {}
  local picker = fuzzy_searcher.normalize_file_picker_options(opts)
  local view = current_picker()
  if view then view:close("replaced") end
  core.log_quiet("File Picker: open select=%s extensions=%s", picker.select,
    tostring(picker.extension_query or "none"))
  active_view = FSView(tostring(opts.query or ""), {
    source_view = opts.source_view,
    source_pane = opts.source_pane,
    file_picker = picker,
  })
  core.fuzzy_searcher_active_view = active_view
  return active_view
end

function open_static_results(title, results, opts)
  opts = opts or {}
  title = title or "Results"
  local view = current_picker()
  if view then view:close("replaced") end
  active_view = FSView(title, {
    static = true,
    results = results or {},
    status = opts.status or title,
  })
  core.fuzzy_searcher_active_view = active_view
  return active_view
end

command.add(nil, {
  ["fuzzy:open"] = function() open("") end,
  ["fuzzy:open_files"] = command.palette(function() open("") end, { opens_view = true }),
  ["fuzzy:open_current_file"] = command.palette(open_current_file, { opens_view = true }),
  ["fuzzy:open_paths"] = command.palette(function() open("@") end, { opens_view = true }),
  ["fuzzy:open_grep"] = command.palette(function() open("#") end, { opens_view = true }),
  ["fuzzy:open_symbols"] = command.palette(function() open("$") end, { opens_view = true }),
  ["fuzzy:open_current_buffer_symbols"] = command.palette(function() open("$$") end, { opens_view = true }),
  ["fuzzy:open_navigation_history"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    return open("^", { source_view = context.source_view, source_pane = context.source_pane })
  end, { opens_view = true, keywords = { "navigation history", "checkpoint", "back", "forward" } }),
  ["fuzzy:open_bookmarks"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    return open("º", { source_view = context.source_view, source_pane = context.source_pane })
  end, { opens_view = true, keywords = { "bookmark", "saved location" } }),
  ["fuzzy:open_commands"] = {
    perform = function() open(">") end,
    metadata = { record_last = false },
  },
})

command.add(picker_active, {
  ["fuzzy:close"] = picker_close,
})

command.add(function()
  local view = current_picker()
  return view ~= nil and not view:is_preview_focused()
end, {
  ["fuzzy:confirm"] = picker_confirm,
  ["fuzzy:confirm_new_group"] = picker_confirm_new_group,
  ["fuzzy:reveal_selected_in_explorer"] = picker_reveal_selected_in_explorer,
  ["fuzzy:open_selected_right"] = function()
    local view = current_picker()
    if view then return view:open_selected_right() end
  end,
  ["fuzzy:fill_prompt_from_selected"] = function()
    local view = current_picker()
    if view then return view:fill_prompt_from_selected() end
  end,
  ["fuzzy:copy_selected"] = function()
    local view = current_picker()
    if view then view:copy_selected() end
  end,
  ["fuzzy:next"] = picker_next,
  ["fuzzy:previous"] = picker_previous,
  ["fuzzy:page_next"] = function() fuzzy_searcher.select_in_picker("select_page", 1) end,
  ["fuzzy:page_previous"] = function() fuzzy_searcher.select_in_picker("select_page", -1) end,
  ["fuzzy:first"] = function() fuzzy_searcher.select_in_picker("select_delta", -math.huge) end,
  ["fuzzy:last"] = function() fuzzy_searcher.select_in_picker("select_last") end,
  ["fuzzy:select_next"] = function() fuzzy_searcher.select_in_picker("select_delta", 1, true) end,
  ["fuzzy:select_previous"] = function() fuzzy_searcher.select_in_picker("select_delta", -1, true) end,
  ["fuzzy:toggle_result_marks"] = function()
    local view = current_picker()
    if view then return view:toggle_result_marks() end
  end,
  ["fuzzy:prompt_history_previous"] = function()
    local view = current_picker()
    if view then view:navigate_prompt_history(1) end
  end,
  ["fuzzy:prompt_history_next"] = function()
    local view = current_picker()
    if view then view:navigate_prompt_history(-1) end
  end,
})

-- Picker controls select commands but are not the command to repeat.
command.set_metadata("fuzzy:close", { record_last = false })
command.set_metadata("fuzzy:confirm", { record_last = false })
command.set_metadata("fuzzy:confirm_new_group", { record_last = false })
command.set_metadata("fuzzy:next", { record_last = false })
command.set_metadata("fuzzy:previous", { record_last = false })
command.set_metadata("fuzzy:select_next", { record_last = false })
command.set_metadata("fuzzy:select_previous", { record_last = false })
command.set_metadata("fuzzy:toggle_result_marks", { record_last = false })
command.set_metadata("fuzzy:fill_prompt_from_selected", { record_last = false })
command.set_metadata("fuzzy:close_and_perform", { record_last = false })
command.set_metadata("fuzzy:prompt_history_previous", { record_last = false })
command.set_metadata("fuzzy:prompt_history_next", { record_last = false })

-- Performs another command for the selected row. The row's path takes the place of the command's source View.
command.add(function(name, ...)
  return picker_active() and type(name) == "string" and command.is_valid(name, ...)
end, {
  ["fuzzy:close_and_perform"] = function(name, ...)
    local view = current_picker()
    local context = {
      source_view = view:selected_file_path(),
      source_pane = panes.find(view.source_pane) or panes.active(),
      placement = "current",
    }
    view:close()
    return command.perform_with_context(name, context, ...)
  end,
})

command.add(picker_active, {
  ["fuzzy:open_selected_in_filetree"] = function()
    local view = current_picker()
    if view then view:open_selected_in_filetree() end
  end,
})

command.add(function()
  local view = current_picker()
  return view and not view:is_preview_focused() and view:can_toggle_ignored_files()
end, {
  ["fuzzy:toggle_ignored_files"] = function()
    local view = current_picker()
    if view then view:toggle_ignored_files() end
  end,
})

command.add(function()
  local view = current_picker()
  return view and not view:is_preview_focused() and view:can_toggle_case_sensitive()
end, {
  ["fuzzy:toggle_case_sensitive"] = function()
    local view = current_picker()
    if view then view:toggle_case_sensitive() end
  end,
})

-- Global open shortcuts intentionally override conflicting defaults.
core.fuzzy_searcher_install_global_keymaps = function()
  keymap.add({
    ["ctrl+shift+e"] = "fuzzy:open_paths",
    ["ctrl+e"] = "fuzzy:open_files",
    ["ctrl+l"] = "fuzzy:open_current_file",
    ["ctrl+shift+j"] = "fuzzy:open_symbols",
    ["ctrl+j"] = "fuzzy:open_current_buffer_symbols",
    ["ctrl+h"] = "fuzzy:open_navigation_history",
    ["ctrl+shift+f"] = "fuzzy:open_grep",
    ["ctrl+shift+a"] = "fuzzy:open_commands",
  }, true)
end
core.fuzzy_searcher_install_global_keymaps()

-- Picker-local navigation. These are prepended, not overwritten: when the
-- picker predicate is false, Anvil falls through to the normal bindings.
core.fuzzy_searcher_install_picker_keymaps = function()
  keymap.add({
    ["escape"] = "fuzzy:close",
    ["return"] = "fuzzy:confirm",
    ["keypad enter"] = "fuzzy:confirm",
    ["ctrl+return"] = "fuzzy:confirm_new_group",
    ["ctrl+l"] = "fuzzy:open_current_file",
    ["ctrl+shift+l"] = "fuzzy:reveal_selected_in_explorer",
    ["ctrl+\\"] = "fuzzy:open_selected_in_filetree",
    ["ctrl+;"] = "fuzzy:open_selected_in_filetree",
    ["ctrl+c"] = "fuzzy:copy_selected",
    ["ctrl+i"] = "fuzzy:toggle_ignored_files",
    ["ctrl+u"] = "fuzzy:toggle_case_sensitive",
    ["tab"] = "fuzzy:fill_prompt_from_selected",
    ["up"] = "fuzzy:previous",
    ["down"] = "fuzzy:next",
    ["shift+up"] = "fuzzy:select_previous",
    ["shift+down"] = "fuzzy:select_next",
    ["pageup"] = "fuzzy:page_previous",
    ["pagedown"] = "fuzzy:page_next",
    ["ctrl+home"] = "fuzzy:first",
    ["ctrl+end"] = "fuzzy:last",
    ["ctrl+space"] = "fuzzy:toggle_result_marks",
    ["alt+left"] = "fuzzy:prompt_history_previous",
    ["alt+right"] = "fuzzy:prompt_history_next",
  })
end
core.fuzzy_searcher_install_picker_keymaps()

local cli = package.loaded["core.cli"]
if not ((cli and cli.last_command == "test")
  or (type(ARGS) == "table" and ARGS[2] == "test"))
then
  core.add_background_thread(function()
    -- Workspace Project Paths are restored just after plugins load. Let that
    -- settle, then build the first immutable file snapshot before the picker
    -- is needed.
    coroutine.yield(0.5)
    if core.projects and core.projects[1] then prewarm_file_index() end
  end)
end

return {
  open = open,
  open_project_symbols = fuzzy_searcher.open_project_symbols,
  open_file_picker = fuzzy_searcher.open_file_picker,
  open_static_results = open_static_results,
  _test = {
    path_search = path_search,
    everything_folder_search_params = everything_folder_search_params,
    everything_folder_search_query = everything_folder_search_query,
    everything_file_search_params = everything_file_search_params,
    everything_file_search_query = everything_file_search_query,
    everything_endpoint = everything_endpoint,
    everything_path_depth = everything_path_depth,
    sort_path_results = sort_path_results,
    everything_result_from_item = everything_result_from_item,
    everything_state = function() return everything.state end,
    set_everything_state = function(state)
      everything.state = state
      everything.retry = false
      everything.search_generation = everything.search_generation + 1
    end,
    git_kind_for_file = fuzzy_searcher.git_kind_for_file,
    file_metadata_parts = fuzzy_searcher.file_metadata_parts,
    draw_file_metadata = fuzzy_searcher.draw_file_metadata,
    draw_file_result_row = draw_file_result_row,
    draw_grep_symbol_context = fuzzy_searcher.draw_grep_symbol_context,
    draw_grep_result_row = draw_grep_result_row,
    split_mode_prefix = split_mode_prefix,
    prompt_uses_file_index = prompt_uses_file_index,
    normalize_prompt_history = fuzzy_searcher.normalize_prompt_history,
    clear_prompt_history = function()
      fuzzy_searcher.prompt_history_loaded = true
      fuzzy_searcher.prompt_history = {}
      fuzzy_searcher.saved_screens = {}
      storage.save("fuzzy_searcher", "prompt_history", {
        version = 2,
        modes = fuzzy_searcher.prompt_history,
      })
    end,
    prompt_history = function(mode)
      local history = fuzzy_searcher.prompt_history_for_mode(mode)
      return { table.unpack(history) }
    end,
    file_display_item = fuzzy_searcher.file_display_item,
    fullpath = fullpath,
    file_result_key = file_result_key,
    file_scan_command = file_scan_command,
    file_index_status = function()
      return {
        indexing = fuzzy_searcher.files_indexing,
        files = fuzzy_searcher.files_cache,
        count = file_index_count(),
        folder_count = folder_index_count(),
        native = native_project_file_index_ready(),
        materialized = fuzzy_searcher.files_materialized_generation == fuzzy_searcher.files_generation,
        diagnostics = fuzzy_searcher.files_last_scan_diagnostics,
        root_signature = fuzzy_searcher.files_cache_root,
        generation = fuzzy_searcher.files_generation,
      }
    end,
    refresh_file_index_for_test = function()
      fuzzy_searcher.files_cache_test_override = false
      return fuzzy_searcher.refresh_file_index_for_picker_open()
    end,
    prewarm_file_index_for_test = function()
      fuzzy_searcher.files_cache_test_override = false
      return prewarm_file_index()
    end,
    cancel_file_index_for_test = cancel_file_index_scan,
    clear_file_subscriptions_for_test = function()
      cancel_file_index_scan()
      sync_project_file_subscriptions({})
      clear_native_file_index()
    end,
    build_scope = build_scope,
    decorate_grep_result = decorate_grep_result,
    grep_path_match_class = fuzzy_searcher.grep_order.path_match_class,
    order_grep_results = fuzzy_searcher.grep_order.results,
    retain_top_grep_result = fuzzy_searcher.grep_order.retain_top,
    symbol_result_from_item = symbol_result_from_item,
    result_main_text = fuzzy_searcher.result_main_text,
    set_file_cache_for_test = function(files)
      -- Invalidate any filesystem scan started by an earlier test before publishing
      -- the deterministic fixture cache.
      cancel_file_index_scan()
      fuzzy_searcher.files_generation = fuzzy_searcher.files_generation + 1
      clear_native_file_index()
      fuzzy_searcher.files_cache_root = fuzzy_searcher.file_roots_signature(project_paths.search_roots("files"))
      fuzzy_searcher.files_cache = files or {}
      fuzzy_searcher.files_cache_test_override = true
      fuzzy_searcher.files_scope_generation = fuzzy_searcher.files_scope_generation + 1
    end,
    set_file_fuzzy_index_for_test = function(index)
      fuzzy_searcher.files_fuzzy_index = index
      fuzzy_searcher.files_fuzzy_index_generation = fuzzy_searcher.files_generation
      fuzzy_searcher.files_fuzzy_index_kind = index and "project" or nil
    end,
    file_search_rows = function(query, files, limit)
      local recent_matches, skip_keys = collect_recent_file_matches(query or "", nil)
      local general_matches = {}
      local empty_query = trim_query(query or "") == ""
      for _, item in ipairs(files or {}) do
        local key = file_result_key(item)
        if key and not skip_keys[key] then
          local score, spans = 0, {}
          if not empty_query then score, spans = fuzzy_match_file_fast(query, item) end
          if score then
            general_matches[#general_matches+1] = { item = item, text = item, score = fuzzy_searcher.adjusted_file_score(score, item), spans = spans or {} }
          end
        end
      end
      if not empty_query then
        table.sort(general_matches, function(a, b) return fuzzy_result_better(a, b) end)
      end
      return build_sectioned_file_results(recent_matches, general_matches, limit or 30, query or "", nil)
    end,
  },
}
