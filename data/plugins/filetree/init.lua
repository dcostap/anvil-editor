-- mod-version:3
-- Editable, dired/mini.files-like project file panel.

local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local Buffer = require "core.buffer"
local file_context = require "core.file_context"
local view_icons = require "core.view_icons"
local project_paths = require "core.project_paths"
local panes = require "core.panes"
local storage = require "core.storage"
local DirWatch = require "core.dirwatch"
local file_ops = require "core.file_ops"
local fs = require "core.fs"
local machine_folders = require "core.machine_folders"
local project_files = require "core.project_files"
local linewrapping = require "core.linewrapping"
local file_git_status = require "plugins.file_git_status"
local path_tree = require "plugins.path_tree"

local FILETREE_SETTINGS_MODULE = "filetree"
local FILETREE_SETTINGS_KEY = "settings"
local DEFAULT_SORT_MODE = "name"
local SORT_LABELS = {
  name = "filename",
  modified = "date modified",
}

local function normalize_sort_mode(mode)
  if mode == "name" or mode == "modified" then return mode end
  return nil
end

local function load_saved_sort_mode()
  local settings = storage.load(FILETREE_SETTINGS_MODULE, FILETREE_SETTINGS_KEY)
  if type(settings) == "table" then
    return normalize_sort_mode(settings.sort_mode)
  end
end

local function save_sort_mode(sort_mode)
  storage.save(FILETREE_SETTINGS_MODULE, FILETREE_SETTINGS_KEY, {
    sort_mode = sort_mode,
  })
end

local filetree_config = config.plugins.filetree
filetree_config.sort_mode = normalize_sort_mode(filetree_config.sort_mode)
  or load_saved_sort_mode()
  or DEFAULT_SORT_MODE

local INDENT = 1
local INDENT_TEXT = "\t"
local NO_META = false

local function perf_stats()
  return core.textview_frame_stats
end

local function perf_add(stats, key, amount)
  if stats then stats[key] = (stats[key] or 0) + (amount or 1) end
end

local function perf_start(stats)
  return stats and system.get_time()
end

local function perf_finish(stats, key, start)
  if stats and start then stats[key] = (stats[key] or 0) + (system.get_time() - start) * 1000 end
end

local function perf_call(stats, key)
  perf_add(stats, key, 1)
  return perf_start(stats)
end

local function perf_phase_finish(key, started)
  if not started then return end
  local perf = package.loaded["core.perf"]
  if perf then perf.frame_add(key, (system.get_time() - started) * 1000) end
end

local function indent_prefix(level)
  return string.rep(INDENT_TEXT, level)
end

local function indent_size()
  return math.max(1, tonumber(config and config.indent_size) or 4)
end

local function parse_leading_indent(text)
  local raw = text:match("^([\t ]*)") or ""
  local spaces = 0
  local level = 0

  for i = 1, #raw do
    local ch = raw:sub(i, i)
    if ch == "\t" then
      level = level + 1
    else
      spaces = spaces + 1
    end
  end

  local size = indent_size()
  if spaces % size ~= 0 then
    return nil, #raw + 1, string.format(
      "space indentation must be a multiple of %d", size
    )
  end

  return level + (spaces / size), #raw + 1
end

local function leading_indent_level(text)
  local level = parse_leading_indent(text)
  if level then return level end

  local raw = text:match("^([\t ]*)") or ""
  local tabs = 0
  local spaces = 0
  for i = 1, #raw do
    local ch = raw:sub(i, i)
    if ch == "\t" then tabs = tabs + 1 else spaces = spaces + 1 end
  end
  return tabs + math.ceil(spaces / indent_size())
end

local function strip_indent_levels(text, levels)
  local raw = text:match("^([\t ]*)") or ""
  local consumed = 0
  local spaces = 0

  for i = 1, #raw do
    local ch = raw:sub(i, i)
    if ch == "\t" then
      consumed = consumed + 1
      spaces = 0
    else
      spaces = spaces + 1
      if spaces == indent_size() then
        consumed = consumed + 1
        spaces = 0
      end
    end

    if consumed == levels then
      return text:sub(i + 1)
    end
  end

  return text:sub(#raw + 1)
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function has_dir_suffix(s)
  return s:sub(-1) == "/" or s:sub(-1) == "\\"
end

local function strip_dir_suffix(s)
  if has_dir_suffix(s) then return s:sub(1, -2) end
  return s
end

local function normalize_slashes(s)
  local sep = common.posix_machine and "/" or PATHSEP
  return (s:gsub("[\\/]+", sep))
end

local function path_join(a, b)
  local sep = common.posix_machine_path(a) and "/" or PATHSEP
  if a:sub(-1) == sep then return a .. b end
  return a .. sep .. b
end

-- File Tree parents are always absolute normalized paths. Keep child path
-- construction lexical: calling the native absolute-path API for every row is
-- needlessly expensive and does not add filesystem identity guarantees (the
-- Project Paths model intentionally uses lexical path identity too).
local function child_path(parent, name)
  if name ~= "." and name ~= ".." and not name:find("[\\/:%z]") then
    return path_join(parent, name)
  end
  local ok, path = pcall(common.normalize_path, path_join(parent, name))
  return ok and path or nil
end

local function path_depth(path)
  local n, i = 0, 1
  local sep = common.posix_machine_path(path) and "/" or PATHSEP
  while true do
    local s = path:find(sep, i, true)
    if not s then break end
    n, i = n + 1, s + 1
  end
  return n
end

local function line_text(line)
  line = line or ""
  return line:sub(-1) == "\n" and line:sub(1, -2) or line
end

local function set_buffer_lines(buffer, lines)
  buffer:reset()
  buffer.lines = #lines > 0 and lines or { "\n" }
  buffer.clean_lines = {}
  buffer.highlighter:soft_reset()
  buffer:clear_undo_redo()
  buffer:clean()
  buffer:set_selection(1, 1)
end

local function item_name_less(a, b)
  if a.sort_name ~= b.sort_name then return a.sort_name < b.sort_name end
  return a.name < b.name
end

local function item_modified_less(a, b)
  local am = tonumber(a.modified) or -math.huge
  local bm = tonumber(b.modified) or -math.huge
  if am ~= bm then return am > bm end
  return item_name_less(a, b)
end

local function filetree_item_less(a, b)
  if a.type ~= b.type then return a.type == "dir" end
  if filetree_config.sort_mode == "modified" then
    return item_modified_less(a, b)
  end
  return item_name_less(a, b)
end

local function list_dir_metadata(path)
  if fs.on_machine(path) then return machine_folders.list(path) end
  return system.list_dir_info(path, 2147483647, nil, nil, true)
end

local function sorted_dir(path, show_hidden)
  local started = system.get_time()
  local items = {}
  local entries = list_dir_metadata(path) or {}
  for _, info in ipairs(entries) do
    local name = info.name
    if info.modified ~= nil and (show_hidden or name:sub(1, 1) ~= ".") then
      local abs = path_join(path, name)
      table.insert(items, {
        name = name,
        sort_name = name:lower(),
        abs = abs,
        type = info.type,
        size = info.size,
        modified = info.modified,
        display = name .. (info.type == "dir" and "/" or "")
      })
    end
  end
  table.sort(items, filetree_item_less)
  local elapsed_ms = (system.get_time() - started) * 1000
  if elapsed_ms >= 25 then
    core.log_quiet(
      "File Tree directory loaded entries=%d elapsed=%.1fms path=%s",
      #entries, elapsed_ms, path
    )
  end
  return items
end

local file_metadata = require "plugins.file_metadata"
local folder_counts = require "plugins.folder_counts"

local function path_key(path)
  return common.path_compare_key(path) or tostring(path)
end

local function path_comparisons()
  local keys = {}
  local function key(path)
    if not path then return nil end
    if not keys[path] then keys[path] = path_key(path) end
    return keys[path]
  end
  local function equals(a, b)
    return a ~= nil and b ~= nil and key(a) == key(b)
  end
  local function belongs_to(path, parent)
    local child_key, parent_key = key(path), key(parent)
    if not child_key or not parent_key or child_key == "" or parent_key == ""
        or child_key == parent_key then return false end
    local prefix = common.folder_prefix(parent_key)
    return child_key:sub(1, #prefix) == prefix
  end
  return key, equals, belongs_to
end

local function in_project(abs, project_root)
  return common.path_equals(abs, project_root) or common.path_belongs_to(abs, project_root)
end

local function update_open_buffers_after_rename(old_abs, new_abs, entry_type)
  for _, buffer in ipairs(core.buffers) do
    local filename = buffer.abs_filename
    local mapped
    if common.path_equals(filename, old_abs) then
      mapped = new_abs
    elseif entry_type == "dir" and filename and common.path_belongs_to(filename, old_abs) then
      mapped = new_abs .. filename:sub(#old_abs + 1)
    end
    if mapped then
      buffer:set_filename(core.normalize_to_project_dir(mapped), mapped)
      buffer:reset_syntax()
    end
  end
end

local function parent_dir(path)
  return common.dirname(path)
end

local function parent_navigation_target(path)
  if PLATFORM == "Windows" and path:match("^%a:[\\/]?$") then return nil end
  local parent = parent_dir(path)
  if not parent or common.path_equals(parent, path) then return nil end
  return parent
end

local function rel_path(path)
  local root = core.root_project and core.root_project()
  if root and in_project(path, root.path) then
    return common.relative_path(root.path, path)
  end
  return path
end

local function op_path(path)
  local path = rel_path(path):gsub("\\", "/")
  return path
end

local function is_rename_op(op)
  local from_dir, to_dir = common.dirname(op.from), common.dirname(op.to)
  return from_dir == to_dir or common.path_equals(from_dir, to_dir)
end

local function clone_meta(meta, seen)
  if type(meta) ~= "table" then return NO_META end
  seen = seen or {}
  if seen[meta] then return seen[meta] end
  local copy = {}
  seen[meta] = copy
  for k, v in pairs(meta) do
    copy[k] = type(v) == "table" and clone_meta(v, seen) or v
  end
  return copy
end

local function make_meta(item)
  return {
    original_abs = item.abs,
    original_type = item.type,
    original_size = item.size,
    original_modified = item.modified,
    expanded = false,
    project_path_role = item.project_path_role,
    project_path_label = item.project_path_label,
    project_path_id = item.project_path_id,
    project_path_separator = item.project_path_separator,
    project_path_separator_before = item.project_path_separator_before,
    project_path_root = item.project_path_root,
    project_path_missing = item.project_path_missing,
    project_path_readonly = item.project_path_readonly,
    project_path_display = item.project_path_display,
  }
end

local function cached_info_from_meta(meta, abs, entry_type)
  if type(meta) ~= "table" then return nil end
  if not meta.original_abs or meta.original_type ~= entry_type then return nil end
  if meta.original_abs ~= abs and not common.path_equals(meta.original_abs, abs) then return nil end
  if meta.original_modified == nil then return nil end
  return {
    type = entry_type,
    size = meta.original_size,
    modified = meta.original_modified,
  }
end

local function filetree_clipboard_metas_for_lines(view, lines, start, count)
  local payload = core.filetree_clipboard
  local items = payload and payload.items
  if not items or #items == 0 or count <= 0 or count % #items ~= 0 then return nil end

  if view.last_text_change_type ~= "undo" then
    local clipboard = system.get_clipboard()
    if not payload.text or clipboard ~= payload.text then return nil end
  end

  local metas = {}
  for i = 1, count do
    local item = items[((i - 1) % #items) + 1]
    if line_text(lines[start + i - 1] or "") ~= item.text then return nil end
    metas[i] = clone_meta(item.meta)
  end
  return metas
end

local function ordered_moves_or_cycle(moves)
  local path_key, path_equals, path_belongs_to = path_comparisons()
  local by_from = {}
  for _, op in ipairs(moves or {}) do by_from[path_key(op.from)] = op end

  local ordered, visiting, visited = {}, {}, {}
  local function visit(op)
    local from_key = path_key(op.from)
    if visited[from_key] then return true end
    if visiting[from_key] then
      return nil, "move cycle detected involving " .. op_path(op.from) .. " -> " .. op_path(op.to), op
    end
    visiting[from_key] = true

    -- If this move targets another source, or a descendant of another source,
    -- that source must be vacated first. If this move's source is inside a
    -- destination created by another move, that parent move must happen first.
    -- This supports chains like A->B, B->C and moved-away subtrees, while
    -- rejecting ancestor cycles like A->B, B->A/child.
    for dep_from, dep in pairs(by_from) do
      local needs_dep = dep ~= op and (
        path_equals(op.to, dep_from)
        or path_belongs_to(op.to, dep_from)
        or path_belongs_to(op.from, dep.to)
      )
      if needs_dep then
        local ok, err, err_op = visit(dep)
        if not ok then return nil, err, err_op or op end
      end
    end

    visiting[from_key] = nil
    visited[from_key] = true
    ordered[#ordered + 1] = op
    return true
  end

  table.sort(moves, function(a, b) return a.from < b.from end)
  for _, op in ipairs(moves or {}) do
    local ok, err, err_op = visit(op)
    if not ok then return nil, err, err_op end
  end
  return ordered
end

local function parse_text(text)
  local level, name_col, indent_err = parse_leading_indent(text)
  if indent_err then
    return nil, indent_err
  end

  local body = trim(text)
  if body == "" then return nil end

  local wants_dir = has_dir_suffix(body)
  local name = normalize_slashes(strip_dir_suffix(body))
  if name == "" then return nil, "empty name" end
  if name == "." or name == ".." then return nil, "invalid name: " .. name end
  if name:find("%z") then return nil, "invalid NUL byte" end

  return {
    indent = level,
    level = level,
    name = name,
    name_col = name_col,
    wants_dir = wants_dir,
  }
end

local function recover_known_line_meta(view)
  local root = { abs = view.current_dir, type = "dir", level = -1 }
  local stack = {}

  for i, line in ipairs(view.buffer.lines) do
    local parsed, err = parse_text(line_text(line))
    if err then stack = {} end
    if parsed then
      local deeper = parsed.level
      while stack[deeper] do
        stack[deeper] = nil
        deeper = deeper + 1
      end
      local parent = parsed.level == 0 and root or stack[parsed.level - 1]
      if parent and parent.type == "dir" then
        local meta = type(view.line_meta[i]) == "table" and view.line_meta[i] or nil
        local abs = meta and meta.project_path_root and meta.original_abs
          or child_path(parent.abs, parsed.name)
        if not abs then goto continue end
        local needs_original = not meta or (not meta.original_abs and not meta.force_create)
        local known = needs_original and view.known_originals[path_key(abs)]
        -- A typed filename can briefly match a folder name. Recover folder
        -- metadata only when the row also has the folder separator.
        local entry_type = parsed.wants_dir and "dir" or "file"

        if (not meta or (not meta.original_abs and not meta.force_create))
          and known and known.type == entry_type
        then
          view.line_meta[i] = {
            original_abs = known.abs,
            original_type = known.type,
            original_size = known.size,
            original_modified = known.modified,
            expanded = false,
          }
          meta = view.line_meta[i]
        end

        local entry = { abs = abs, type = entry_type, level = parsed.level }
        stack[parsed.level] = entry
      end
    end
    ::continue::
  end
end

local FileTreeView = path_tree.View:extend()
FileTreeView.view_icon = view_icons.register("filetree", view_icons.ui("d"))
FileTreeView.context = "workspace"
FileTreeView.show_line_numbers = false

function FileTreeView:__tostring() return "FileTreeView" end

local PROJECT_PATH_SEPARATOR_PROVIDER = {
  generation = function(_, view)
    return view.project_path_separator_generation or 0
  end,
  visual_rows = function(_, view, line, placement)
    if placement ~= "before" then return nil end
    local meta = view:current_line_meta()[line]
    if not (type(meta) == "table" and meta.project_path_separator_before) then return nil end
    return {
      {
        id = "project-path-separator",
        draw = function(v, _row, x, y, w, h)
          local thickness = math.max(1, style.divider_size or 1)
          renderer.draw_rect(x, y + math.floor((h - thickness) / 2), math.max(0, w), thickness, style.divider)
        end,
      },
    }
  end,
  -- The rows of a line come from its own metadata. An edit changes only the
  -- metadata of its lines, and a refresh rebuilds every row.
  dependent_lines = function(_, _, line1, line2)
    return line1, line2
  end,
}

function FileTreeView:new(opts)
  opts = opts or {}
  local buffer = Buffer()
  FileTreeView.super.new(self, buffer)
  self:add_visual_row_provider("filetree-project-path-separators", PROJECT_PATH_SEPARATOR_PROVIDER)
  self.visible = true
  self.navigation_scope_kind = "file-tree"
  file_context.exclude_content_view(self)
  self.root_dir = common.normalize_path(opts.root or core.root_project().path)
  self.current_dir = self.root_dir
  -- On a Machine, a listing arrives after a wait. Its watch reports the folder then, so the tree lists it again.
  local machine = fs.on_machine(self.root_dir)
  self.original_entries = {}
  self.original_by_name = {}
  self.known_originals = {}
  self.line_meta = {}
  self.entry_snapshot_generation = 0
  self.entry_snapshots = {}
  self.last_lines = nil
  self.status_cache = nil
  self.git_status = { generation = 0 }
  self.has_possible_edits = false
  self.filesystem_watch = machine and machine_folders.watch() or DirWatch()
  self.filesystem_watched_dirs = {}
  self.filesystem_dir_signatures = {}
  self.filesystem_watch_running = false
  self.filesystem_sync_deferred = false
  self.filesystem_watch_update_suppressed = 0
  self.filesystem_watch_update_deferred = false
  self:set_caption "File Tree"

  local view = self
  function buffer:on_text_change(type, transaction)
    view.last_text_change_type = type
    view.last_text_transaction = transaction
    view.status_cache = nil
    view.has_possible_edits = true
  end

  self:refresh()
  if opts.select_path then self:sync_path(opts.select_path, "create") end
  self:start_filesystem_watch()
end

function FileTreeView:get_state()
  return {
    root = self.root_dir,
    current_dir = self.current_dir,
    expanded_paths = self:capture_expanded_paths(),
    selection_paths = self:capture_selection_paths(),
    scroll = { x = self.scroll.x, y = self.scroll.y },
  }
end

function FileTreeView:get_navigation_state()
  return self:get_state()
end

function FileTreeView:set_navigation_state(state)
  if type(state) ~= "table" or type(state.root) ~= "string" then return false end
  -- A live edit takes priority over a saved directory, expansion or selection.
  -- Rebuilding the tree here would discard the edit and its undo history.
  if self.has_possible_edits then
    core.log_quiet("File Tree Navigation kept pending edits: directory=%s", self.current_dir)
    return false
  end
  local root_info = project_files.info(state.root)
  local current_info = state.current_dir and project_files.info(state.current_dir)
  if not (root_info and root_info.type == "dir" and current_info and current_info.type == "dir") then
    core.log_quiet("File Tree could not restore a missing Navigation Place")
    return false
  end

  local root = common.normalize_path(state.root)
  local current = common.normalize_path(state.current_dir)
  local reuse = common.path_equals(self.root_dir, root)
    and common.path_equals(self.rendered_dir, current)
    and self.rendered_project_paths_generation == project_paths.generation()
    and self.rendered_show_hidden == filetree_config.show_hidden
    and self.rendered_sort_mode == self:get_sort_mode()
  if reuse then
    local expanded = self:capture_expanded_paths()
    local wanted = state.expanded_paths or {}
    for path in pairs(expanded) do
      if not wanted[path] then reuse = false; break end
    end
    for path in pairs(wanted) do
      if not expanded[path] then reuse = false; break end
    end
  end
  self.root_dir, self.current_dir = root, current
  if not reuse then
    self:refresh(false, false)
    self:restore_expanded_paths(state.expanded_paths)
  end
  core.log_quiet("File Tree Navigation restored: reused=%s directory=%s", tostring(reuse), current)
  if state.selection_paths then self:restore_selection_paths(state.selection_paths) end
  if state.scroll then
    self.scroll.x, self.scroll.to.x = state.scroll.x or 0, state.scroll.x or 0
    self.scroll.y, self.scroll.to.y = state.scroll.y or 0, state.scroll.y or 0
  end
  return true
end

local function restore_folders(view, state)
  view:restore_expanded_paths(state.expanded_paths)
  if state.selection_paths then view:restore_selection_paths(state.selection_paths) end
  if state.scroll then
    view.scroll.x, view.scroll.to.x = state.scroll.x or 0, state.scroll.x or 0
    view.scroll.y, view.scroll.to.y = state.scroll.y or 0, state.scroll.y or 0
  end
end

-- On a Machine the file list and the folder listings arrive later, so no metadata tells that a saved folder is
-- gone. The tree waits for the listings of its saved folders, then restores them as a local tree does.
-- A saved root that is gone shows an empty tree. The restore replaces the tree's text, so the tree takes no
-- edits until it ends.
local function restore_on_machine(view, state)
  view:add_edit_guard("filetree-restore", function() return false, "File Tree: the folders are still loading" end)
  core.add_thread(function()
    local ok, err = pcall(function()
      local current = state.current_dir and common.normalize_path(state.current_dir)
      if current and in_project(current, view.root_dir) then
        local info = file_ops.info(current)
        if info and info.type == "dir" then view.current_dir = current end
      end
      machine_folders.wait(view.current_dir)
      for path in pairs(state.expanded_paths or {}) do machine_folders.wait(path) end
      view:refresh(false, false)
      restore_folders(view, state)
    end)
    view:remove_edit_guard("filetree-restore")
    if not ok then return core.error("File Tree: cannot restore %s: %s", view.current_dir, err) end
    core.log_quiet("File Tree on a Machine restored: %s", view.current_dir)
  end)
end

function FileTreeView.from_state(state)
  if type(state) ~= "table" or type(state.root) ~= "string" then return nil end
  if fs.on_machine(state.root) then
    local view = FileTreeView { root = state.root }
    restore_on_machine(view, state)
    return view
  end
  if not project_files.info(state.root) then return nil end
  local view = FileTreeView { root = state.root }
  local current_info = state.current_dir and project_files.info(state.current_dir)
  if current_info and current_info.type == "dir"
      and in_project(state.current_dir, view.root_dir) then
    view.current_dir = common.normalize_path(state.current_dir)
    view:refresh(false, false)
  end
  restore_folders(view, state)
  return view
end

function FileTreeView:duplicate()
  return FileTreeView.from_state(self:get_state())
end

function FileTreeView:on_close()
  self.filesystem_watch_running = false
  local filesystem_watch = self.filesystem_watch
  self.filesystem_watch = nil
  if filesystem_watch and filesystem_watch.__gc then filesystem_watch:__gc() end
  FileTreeView.super.on_close(self)
end

function FileTreeView:get_name()
  return "File Tree: " .. common.relative_path(core.root_project().path, self.current_dir)
end

function FileTreeView:get_gutter_width()
  return path_tree.status_gutter_width(self)
end

function FileTreeView:get_inline_file_icon_generation(line)
  local entry = self:get_line_hint_entry(line)
  return table.concat({
    entry and entry.abs or "",
    entry and entry.type or "",
    tostring(self:project_path_line_color(line)),
    tostring(self.git_status and self.git_status.generation or 0),
  }, "\0")
end

function FileTreeView:get_inline_file_render(line, context)
  local parsed = self:parse_line(line)
  if not parsed or self:line_is_dir(line) then return nil end
  local project_path_color = self:project_path_line_color(line)
  local git = self:get_git_info_for_line(line)
  return path_tree.inline_file_render(
    self,
    context.source_text,
    parsed.name_col,
    parsed.name,
    project_path_color or path_tree.row_text_color(git and git.kind, false)
  )
end

function FileTreeView:git_root()
  return self.root_dir or self.current_dir
end

function FileTreeView:schedule_git_status_refresh(reason)
  file_git_status:request(self:git_root(), reason)
end

function FileTreeView:get_git_info_for_entry(entry)
  if not entry then return nil end
  return file_git_status:lookup(entry.abs, entry.type == "dir")
end

function FileTreeView:get_git_info_for_line(line)
  local entry = self:get_line_hint_entry(line)
  return self:get_git_info_for_entry(entry)
end

function FileTreeView:git_text_color(kind)
  return path_tree.git_text_color(kind)
end

function FileTreeView:update()
  local stats = core.perf_frame_stats
  local started = perf_start(stats)
  FileTreeView.super.update(self)
  perf_phase_finish("filetree_super_update_ms", started)
  started = perf_start(stats)
  file_git_status:lookup(self:git_root(), true)
  local generation = file_git_status.generation
  if generation ~= self.git_status.generation then
    self.git_status = { generation = generation }
    core.redraw = true
  end
  perf_phase_finish("filetree_git_update_ms", started)
end

function FileTreeView:filesystem_reveal_paths(path)
  if not path then return nil end
  return { path }
end

function FileTreeView:queue_filesystem_sync(path, reason)
  file_git_status:request(path, reason or "filesystem")
  if self.has_possible_edits then
    if not self.filesystem_sync_deferred then
      core.log_quiet("File Tree filesystem sync deferred because the editable tree has unapplied edits")
    end
    self.filesystem_sync_deferred = true
    return false
  end

  core.log_quiet("File Tree filesystem sync from %s: %s", reason or "watch", tostring(path))
  self:refresh_preserving_selection_paths(true, self:filesystem_reveal_paths(path), nil, nil, true)
  self.filesystem_sync_deferred = false
  return true
end

function FileTreeView:sync_path(path, reason)
  if type(path) ~= "string" or path == "" then return false end
  local expanded = common.home_expand(path)
  -- A Machine path has no local file to resolve.
  path = common.normalize_path(not fs.on_machine(expanded) and system.absolute_path(expanded) or expanded)
  if not in_project(path, self.root_dir) then
    local root = core.root_project and core.root_project()
    local resolved = root and common.path_equals(self.root_dir, root.path)
      and project_paths.resolve(path)
    if not resolved then return false end
  end
  return self:queue_filesystem_sync(path, reason or "notification")
end

function FileTreeView:filesystem_dir_signature(dir)
  local started = system.get_time()
  local entries = list_dir_metadata(dir)
  if not entries then return nil end
  table.sort(entries, function(a, b) return a.name < b.name end)

  local parts = {}
  for _, info in ipairs(entries) do
    local name = info.name
    if info.modified ~= nil
        and (filetree_config.show_hidden or name:sub(1, 1) ~= ".") then
      parts[#parts + 1] = table.concat({
        name,
        info.type or "",
        tostring(info.size or ""),
        tostring(info.modified or ""),
      }, "\0")
    end
  end
  local elapsed_ms = (system.get_time() - started) * 1000
  if elapsed_ms >= 25 then
    core.log_quiet(
      "File Tree directory signature scanned entries=%d elapsed=%.1fms path=%s",
      #entries, elapsed_ms, dir
    )
  end
  return table.concat(parts, "\1")
end

function FileTreeView:watch_filesystem_dir(dir)
  if not self.filesystem_watch or self.filesystem_watched_dirs[dir] then return end
  if not project_files.info(dir) then return end
  self.filesystem_watch:watch(dir)
  self.filesystem_watched_dirs[dir] = true
  self.filesystem_dir_signatures[dir] = self:filesystem_dir_signature(dir)
end

function FileTreeView:update_folder_filesystem_watch(dir, expanded)
  if not self.filesystem_watch then return end
  if (self.filesystem_watch_update_suppressed or 0) > 0 then
    self.filesystem_watch_update_deferred = true
    return
  end
  if expanded then
    self:watch_filesystem_dir(dir)
    return
  end
  for watched_dir in pairs(self.filesystem_watched_dirs) do
    if in_project(watched_dir, dir) then
      self.filesystem_watch:unwatch(watched_dir)
      self.filesystem_watched_dirs[watched_dir] = nil
      self.filesystem_dir_signatures[watched_dir] = nil
    end
  end
end

function FileTreeView:update_filesystem_watches()
  if not self.filesystem_watch then return end
  if (self.filesystem_watch_update_suppressed or 0) > 0 then
    self.filesystem_watch_update_deferred = true
    return
  end
  self.filesystem_watch_update_deferred = false

  local wanted = {}
  wanted[self.current_dir] = true
  local entries = self:build_entries(false)
  for _, entry in ipairs(entries) do
    if entry.type == "dir" and type(entry.meta) == "table" and entry.meta.expanded then
      wanted[entry.abs] = true
    end
  end

  for dir in pairs(self.filesystem_watched_dirs) do
    if not wanted[dir] then
      self.filesystem_watch:unwatch(dir)
      self.filesystem_watched_dirs[dir] = nil
      self.filesystem_dir_signatures[dir] = nil
    end
  end
  for dir in pairs(wanted) do
    self:watch_filesystem_dir(dir)
  end
end

function FileTreeView:handle_filesystem_watch_change(changed_dir, changed_path, precise, kind)
  changed_dir = changed_dir and common.normalize_path(changed_dir)
  if not changed_dir or not self.filesystem_watched_dirs[changed_dir] then return end

  local old_signature = self.filesystem_dir_signatures[changed_dir]
  local new_signature = self:filesystem_dir_signature(changed_dir)
  if old_signature == new_signature then return end

  self.filesystem_dir_signatures[changed_dir] = new_signature
  core.log_quiet(
    "File Tree directory changed: directory=%s path=%s precise=%s kind=%s",
    changed_dir, tostring(changed_path), tostring(precise), tostring(kind)
  )
  self:queue_filesystem_sync(changed_dir, "watch")
end

function FileTreeView:start_filesystem_watch()
  if self.filesystem_watch_running or not self.filesystem_watch then return end
  self.filesystem_watch_running = true
  local view = self
  core.add_thread(function()
    while view.filesystem_watch_running and view.filesystem_watch do
      local ok, err = pcall(function()
        view.filesystem_watch:check(function(changed_dir, changed_path, precise, kind)
          view:handle_filesystem_watch_change(changed_dir, changed_path, precise, kind)
        end)
      end)
      if not ok then
        core.log_quiet("File Tree filesystem watch failed: %s", tostring(err))
        coroutine.yield(5)
      else
        coroutine.yield(0.25)
      end
    end
  end)
end

function FileTreeView:set_caption(text)
  self.caption = text
end

function FileTreeView:invalidate_entry_snapshots()
  self.entry_snapshot_generation = (self.entry_snapshot_generation or 0) + 1
  self.entry_snapshots = {}
  self.status_cache, self.status_cache_snapshot = nil, nil
end

function FileTreeView:snapshot_lines()
  self.last_lines = {}
  for i, line in ipairs(self.buffer.lines) do
    self.last_lines[i] = line_text(line)
    if self.line_meta[i] == nil then self.line_meta[i] = NO_META end
  end
  for i = #self.buffer.lines + 1, #self.line_meta do
    self.line_meta[i] = nil
  end
  self.last_change_id = self.buffer:get_change_id()
  self:invalidate_entry_snapshots()
end

-- Give the metadata of the old lines to the new lines, from their text.
-- Return nil when the text is the same.
local function map_line_meta(view, old_lines, old_meta, new_lines)
  local same = #old_lines == #new_lines
  if same then
    for i = 1, #old_lines do
      if old_lines[i] ~= new_lines[i] then same = false; break end
    end
  end
  if same then return nil end

  local prefix = 0
  while prefix < #old_lines and prefix < #new_lines
    and old_lines[prefix + 1] == new_lines[prefix + 1]
  do
    prefix = prefix + 1
  end

  local old_tail, new_tail = #old_lines, #new_lines
  while old_tail > prefix and new_tail > prefix
    and old_lines[old_tail] == new_lines[new_tail]
  do
    old_tail = old_tail - 1
    new_tail = new_tail - 1
  end

  local new_meta = {}
  for i = 1, prefix do new_meta[i] = old_meta[i] or NO_META end

  local old_count = old_tail - prefix
  local new_count = new_tail - prefix
  local old_by_text = {}
  for i = 1, old_count do
    local idx = prefix + i
    local text = old_lines[idx]
    old_by_text[text] = old_by_text[text] or {}
    old_by_text[text][#old_by_text[text] + 1] = old_meta[idx] or NO_META
  end

  if old_count == new_count then
    local unchanged = 0
    for i = 1, new_count do
      local list = old_by_text[new_lines[prefix + i]]
      if list and #list > 0 then unchanged = unchanged + 1 end
    end
    local treat_as_reorder = unchanged == new_count
    for i = 1, new_count do
      local text = new_lines[prefix + i]
      local list = old_by_text[text]
      if treat_as_reorder and list and #list > 0 then
        new_meta[prefix + i] = table.remove(list, 1)
      else
        new_meta[prefix + i] = old_meta[prefix + i] or NO_META
      end
    end
  else
    -- Insertions/deletions can touch several disjoint ranges before we sync
    -- metadata. Preserve unchanged lines inside the changed block by matching
    -- their text in order, and use structured filetree clipboard metadata for
    -- genuinely inserted rows when available.
    local inserted_meta = filetree_clipboard_metas_for_lines(view, new_lines, prefix + 1, new_count)
    for i = 1, new_count do
      local text = new_lines[prefix + i]
      local list = old_by_text[text]
      if list and #list > 0 then
        new_meta[prefix + i] = table.remove(list, 1)
      else
        new_meta[prefix + i] = (inserted_meta and inserted_meta[i]) or NO_META
      end
    end
  end

  local suffix_count = #new_lines - new_tail
  for i = 0, suffix_count - 1 do
    new_meta[new_tail + 1 + i] = old_meta[old_tail + 1 + i] or NO_META
  end
  return new_meta
end

local function current_line_texts(view)
  local lines = {}
  for i, line in ipairs(view.buffer.lines) do lines[i] = line_text(line) end
  return lines
end

---Return the metadata of the current lines. sync_meta moves line_meta to
---the current lines at the next command or draw. Until then, line_meta has
---the positions of the old lines. This function does not change line_meta.
function FileTreeView:current_line_meta()
  if not self.last_lines or self.last_change_id == self.buffer:get_change_id() then
    return self.line_meta
  end
  local revision = self.buffer.text_revision
  local cache = self.mapped_line_meta
  if not (cache and cache.revision == revision and cache.source == self.line_meta) then
    local meta = map_line_meta(self, self.last_lines, self.line_meta, current_line_texts(self))
    cache = { revision = revision, source = self.line_meta, meta = meta or self.line_meta }
    self.mapped_line_meta = cache
  end
  return cache.meta
end

function FileTreeView:sync_meta()
  if self.last_lines and self.last_change_id == self.buffer:get_change_id() then return end
  if not self.last_lines then
    self:snapshot_lines()
    return
  end

  local new_meta = map_line_meta(self, self.last_lines, self.line_meta, current_line_texts(self))
  if not new_meta then
    self.last_change_id = self.buffer:get_change_id()
    return
  end

  self.line_meta = new_meta
  for _, meta in ipairs(new_meta) do
    if not meta or (not meta.original_abs and not meta.force_create and not meta.parent_directory) then
      recover_known_line_meta(self)
      break
    end
  end
  self:snapshot_lines()
  self.status_cache = nil
end

function FileTreeView:remember_original(item)
  if item.project_path_separator or item.project_path_readonly then return end
  self.known_originals[path_key(item.abs)] = {
    abs = item.abs,
    type = item.type,
    size = item.size,
    modified = item.modified,
  }
end

function FileTreeView:capture_expanded_paths()
  if self.rendered_dir ~= self.current_dir and not common.path_equals(self.rendered_dir, self.current_dir) then return {} end

  local expanded = {}
  local entries = self:build_entries(false)
  for _, entry in ipairs(entries) do
    if entry.type == "dir" and type(entry.meta) == "table" and entry.meta.expanded then
      expanded[entry.abs] = true
    end
  end
  return expanded
end

function FileTreeView:add_reveal_paths(expanded, paths)
  for _, target in ipairs(paths or {}) do
    if target and in_project(target, self.current_dir) then
      local dir = parent_dir(target)
      while dir and not common.path_equals(dir, self.current_dir) and in_project(dir, self.current_dir) do
        expanded[dir] = true
        dir = parent_dir(dir)
      end
    elseif target then
      local resolved = project_paths.resolve(target)
      local entry = resolved and resolved.entry
      if entry and entry.role ~= "root" then
        expanded[entry.path] = true
        local dir = parent_dir(target)
        while dir and not common.path_equals(dir, entry.path) and in_project(dir, entry.path) do
          expanded[dir] = true
          dir = parent_dir(dir)
        end
      end
    end
  end
end

function FileTreeView:restore_expanded_paths(expanded)
  local paths = {}
  for path in pairs(expanded or {}) do
    if not common.path_equals(path, self.current_dir) then paths[#paths + 1] = path end
  end
  table.sort(paths, function(a, b)
    local da, db = path_depth(a), path_depth(b)
    if da ~= db then return da < db end
    return #a < #b
  end)

  local index = 1
  while index <= #paths do
    local depth = path_depth(paths[index])
    local _, _, snapshot = self:build_entries(false)
    local pending = {}
    while index <= #paths and path_depth(paths[index]) == depth do
      local path = paths[index]
      local entry = snapshot.by_abs[path_key(path)]
      if entry and entry.type == "dir" then
        local meta = self.line_meta[entry.line]
        if type(meta) == "table" and not meta.expanded and project_files.info(path) then
          pending[#pending + 1] = entry
        end
      end
      index = index + 1
    end
    -- Expanding from the bottom keeps every earlier line number valid while
    -- allowing all folders at one depth to share a single resolved snapshot.
    table.sort(pending, function(a, b) return a.line > b.line end)
    for _, entry in ipairs(pending) do
      self:expand_folder(entry.line, entry, false)
    end
  end
end

function FileTreeView:capture_selection_paths()
  local _, errors, snapshot = self:build_entries(false)
  local by_line = snapshot.by_line

  local selections = {}
  for idx, line1, col1, line2, col2 in self.buffer:get_selections(false) do
    local entry1 = not errors[line1] and by_line[line1]
    local entry2 = not errors[line2] and by_line[line2]
    if not entry1 or not entry2 then return nil end
    selections[idx] = {
      line1_abs = entry1.abs,
      col1 = col1,
      line2_abs = entry2.abs,
      col2 = col2,
    }
  end
  if #selections == 0 then return nil end
  return {
    selections = selections,
    last_selection = self.buffer.last_selection,
  }
end

function FileTreeView:get_context_path()
  local snapshot = self:capture_selection_paths()
  local selection = snapshot and snapshot.selections[snapshot.last_selection or 1]
  if selection then
    -- The parent row navigates up, but path actions use the displayed folder.
    local line = self.buffer:get_selection(false)
    local meta = self.line_meta[line]
    if type(meta) == "table" and meta.parent_directory then return self.current_dir end
  end
  return selection and selection.line1_abs or nil
end

function FileTreeView:get_path_target()
  local path = self:get_context_path()
  return path and { path = path } or nil
end

function FileTreeView:restore_selection_paths(snapshot, reveal_selection)
  if not snapshot or not snapshot.selections then return false end

  local _, _, entries_snapshot = self:build_entries(false)
  local by_abs = entries_snapshot.by_abs

  local function restore(selections, last_selection)
    local restored = {}
    local primary_line, primary_col
    for idx, selection in ipairs(selections) do
      local entry1 = by_abs[path_key(selection.line1_abs)]
      local entry2 = by_abs[path_key(selection.line2_abs)]
      if not entry1 or not entry2 then return false end
      restored[#restored + 1] = entry1.line
      restored[#restored + 1] = selection.col1
      restored[#restored + 1] = entry2.line
      restored[#restored + 1] = selection.col2
      if idx == last_selection then
        primary_line, primary_col = entry1.line, selection.col1
      end
    end
    if #restored == 0 then return false end

    last_selection = common.clamp(math.floor(tonumber(last_selection) or 1), 1, #restored / 4)
    self:set_selection_state({ selections = restored, last_selection = last_selection })
    if primary_line and reveal_selection ~= false then
      self:scroll_to_make_visible(primary_line, primary_col or 1)
    end
    return true
  end

  if restore(snapshot.selections, snapshot.last_selection) then return true end

  local primary = snapshot.selections[snapshot.last_selection or 1]
  if primary then
    return restore({ primary }, 1)
  end
  return false
end

function FileTreeView:remap_selection_paths(snapshot, path_map)
  if not snapshot or not snapshot.selections or not path_map then return snapshot end

  local function remap_path(abs)
    local direct = path_map[path_key(abs)]
    if direct then return direct end
    for _, move in ipairs(path_map.__moves or {}) do
      if common.path_belongs_to(abs, move.from) then
        local suffix = abs:sub(#move.from + 1)
        if suffix:match("^[/\\]") then
          return common.normalize_path(move.to .. suffix)
        end
      end
    end
    return abs
  end

  local remapped = {
    selections = {},
    last_selection = snapshot.last_selection,
  }
  for idx, selection in ipairs(snapshot.selections) do
    remapped.selections[idx] = {
      line1_abs = remap_path(selection.line1_abs),
      col1 = selection.col1,
      line2_abs = remap_path(selection.line2_abs),
      col2 = selection.col2,
    }
  end
  return remapped
end

local function project_path_role_for_abs(abs)
  local display = project_paths.display_path(abs, { kind = "filetree" })
  return display and display.root_role, display
end

local function project_path_root_item(entry)
  local info = project_files.info(entry.path)
  local missing = not (info and info.type == "dir")
  return {
    name = entry.label,
    sort_name = (entry.label or ""):lower(),
    abs = entry.path,
    type = "dir",
    size = info and info.size,
    modified = info and info.modified,
    display = entry.label .. "/" .. "\n",
    project_path_role = entry.role,
    project_path_label = entry.label,
    project_path_id = entry.id,
    project_path_root = true,
    project_path_missing = missing,
    project_path_readonly = true,
    project_path_display = entry.label .. "/",
    project_path_separator_before = entry.project_path_separator_before,
  }
end

function FileTreeView:append_project_path_sections(out)
  local root = core.root_project and core.root_project()
  if not root or not common.path_equals(self.root_dir, root.path) then return end
  local entries_by_role = { vendored = {}, external = {} }
  for _, entry in ipairs(project_paths.entries({ include_root = false })) do
    if entries_by_role[entry.role] then
      entries_by_role[entry.role][#entries_by_role[entry.role] + 1] = entry
    end
  end

  for _, role in ipairs({ "vendored", "external" }) do
    local entries = entries_by_role[role]
    if #entries > 0 then
      table.sort(entries, function(a, b) return (a.label or "") < (b.label or "") end)
      for index, entry in ipairs(entries) do
        entry.project_path_separator_before = index == 1
        local item = project_path_root_item(entry)
        out[#out + 1] = item.display
        self.line_meta[#out] = make_meta(item)
      end
    end
  end
end

function FileTreeView:refresh_preserving_selection_paths(preserve_expansion, reveal_paths, path_map, selection_paths, preserve_scroll)
  local x, y, to_x, to_y = self.scroll.x, self.scroll.y, self.scroll.to.x, self.scroll.to.y
  selection_paths = selection_paths or self:capture_selection_paths()
  self:refresh(false, preserve_expansion, reveal_paths)
  selection_paths = self:remap_selection_paths(selection_paths, path_map)
  if selection_paths and not self:restore_selection_paths(selection_paths, not preserve_scroll) then
    core.log_quiet("File Tree refresh could not restore selection by path")
  end
  if preserve_scroll then
    self.scroll.x, self.scroll.y, self.scroll.to.x, self.scroll.to.y = x, y, to_x, to_y
    -- Row changes from filesystem updates are not user caret movement.
    self.last_line1, self.last_col1, self.last_line2, self.last_col2 = self.buffer:get_selection()
    self.last_line_end = linewrapping.has_wrapped_line_end_affinity(self, self.last_line1, self.last_col1)
    local _, _, position_row = self:get_position_line_render_row(self.last_line1, self.last_col1)
    self.last_position_row = position_row
  end
end

function FileTreeView:refresh(keep_selection, preserve_expansion, reveal_paths)
  local l, c = self.buffer:get_selection()
  local expanded = preserve_expansion == false and {} or self:capture_expanded_paths()
  self:add_reveal_paths(expanded, reveal_paths)

  self.original_entries = sorted_dir(self.current_dir, filetree_config.show_hidden)
  self.original_by_name = {}
  self.known_originals = {}
  self.line_meta = {}

  local out = {}
  local parent = parent_navigation_target(self.current_dir)
  if parent then
    out[#out + 1] = "../\n"
    self.line_meta[#out] = {
      parent_directory = true,
      parent_abs = parent,
      original_type = "dir",
    }
  end
  for i, item in ipairs(self.original_entries) do
    local role, display = project_path_role_for_abs(item.abs)
    item.project_path_role = role
    item.project_path_label = display and display.root_label
    item.project_path_id = display and display.root_id
    item.project_path_readonly = false
    self.original_by_name[item.name] = i
    self:remember_original(item)
    out[#out + 1] = item.display .. "\n"
    self.line_meta[#out] = make_meta(item)
  end
  self:append_project_path_sections(out)
  set_buffer_lines(self.buffer, out)
  for i = #out + 1, #self.buffer.lines do self.line_meta[i] = NO_META end
  self.project_path_separator_generation = (self.project_path_separator_generation or 0) + 1
  self:invalidate_visual_rows("filetree-project-path-separators")
  self.rendered_dir = self.current_dir
  self.rendered_project_paths_generation = project_paths.generation()
  self.rendered_show_hidden = filetree_config.show_hidden
  self.rendered_sort_mode = self:get_sort_mode()
  self:snapshot_lines()
  self.status_cache = nil
  self.filesystem_watch_update_suppressed = (self.filesystem_watch_update_suppressed or 0) + 1
  self:restore_expanded_paths(expanded)
  self.filesystem_watch_update_suppressed = math.max(0, (self.filesystem_watch_update_suppressed or 1) - 1)
  self.has_possible_edits = false

  if keep_selection then
    self.buffer:set_selection(math.min(l, #self.buffer.lines), c)
  end
  self:update_filesystem_watches()
end

function FileTreeView:get_sort_mode()
  return filetree_config.sort_mode
end

function FileTreeView:apply_sort_mode(sort_mode)
  local requested_sort_mode = sort_mode
  sort_mode = normalize_sort_mode(sort_mode)
  if not sort_mode then
    core.warn("File Tree: unknown sort mode: %s", tostring(requested_sort_mode))
    return false
  end
  if filetree_config.sort_mode == sort_mode then return true end

  if self.has_possible_edits then
    core.warn("File Tree: apply or refresh edits before changing sort")
    core.log_quiet("File Tree sort change blocked because the editable tree has unapplied edits")
    return false
  end

  local previous = filetree_config.sort_mode
  local selection_paths = self:capture_selection_paths()
  filetree_config.sort_mode = sort_mode
  save_sort_mode(sort_mode)
  core.log_quiet("File Tree sort changed from %s to %s", previous, sort_mode)

  self:refresh(false, true)
  if selection_paths and not self:restore_selection_paths(selection_paths) then
    core.log_quiet("File Tree sort changed but selection path restore did not find the prior entry")
  end
  core.log("File Tree: sorted by %s", SORT_LABELS[sort_mode] or sort_mode)
  return true
end

function FileTreeView:set_sort_mode(sort_mode)
  return self:with_selection_state(function()
    return self:apply_sort_mode(sort_mode)
  end)
end

function FileTreeView:buffer_splice(at, remove, insert_lines, insert_meta)
  insert_lines = insert_lines or {}
  insert_meta = insert_meta or {}
  common.splice(self.buffer.lines, at, remove, insert_lines)
  if remove > 0 then self.buffer.highlighter:remove_notify(at, remove) end
  if #insert_lines > 0 then self.buffer.highlighter:insert_notify(at, #insert_lines) end
  self.buffer:clear_cache(at, math.max(remove, #insert_lines))
  self.buffer:sanitize_selection()

  for i = 1, #insert_lines do
    if insert_meta[i] == nil then insert_meta[i] = NO_META end
  end
  common.splice(self.line_meta, at, remove, insert_meta)
  if #self.buffer.lines == 0 then
    self.buffer.lines[1] = "\n"
    self.line_meta[1] = NO_META
  end
  self.buffer.text_revision = (self.buffer.text_revision or 0) + 1
  -- Expand/collapse is navigation, not filesystem editing. It rewrites the
  -- backing text buffer outside Buffer's undo machinery, so stale undo entries can
  -- point at removed lines. Drop them to avoid corrupt undo history.
  self.buffer:clear_undo_redo()
  self:snapshot_lines()
  self.status_cache = nil
end

function FileTreeView:copy_line_payload(slots)
  local payload = { text = "", items = {}, slots = {} }
  local chunks = {}
  for _, slot in ipairs(slots) do
    local slot_chunks, slot_items = {}, {}
    for line = slot.first, slot.last do
      local text = self.buffer.lines[line] or "\n"
      local item = {
        text = line_text(text),
        meta = clone_meta(self.line_meta[line]),
      }
      chunks[#chunks + 1] = text
      payload.items[#payload.items + 1] = item
      slot_chunks[#slot_chunks + 1] = text
      slot_items[#slot_items + 1] = item
    end
    payload.slots[#payload.slots + 1] = {
      text = table.concat(slot_chunks),
      items = slot_items,
    }
  end
  payload.text = table.concat(chunks)
  return payload
end

local function merge_line_ranges(ranges)
  table.sort(ranges, function(a, b) return a.first < b.first end)
  local merged = {}
  for _, range in ipairs(ranges) do
    local prev = merged[#merged]
    if prev and range.first <= prev.last + 1 then
      prev.last = math.max(prev.last, range.last)
    else
      merged[#merged + 1] = { first = range.first, last = range.last }
    end
  end
  return merged
end

function FileTreeView:selected_whole_line_slots()
  self:sync_meta()
  local slots = {}
  for _, line1, col1, line2, col2 in self.buffer:get_selections(true) do
    local first, last
    if line1 == line2 and col1 == col2 then
      first, last = line1, line1
    elseif col1 == 1 then
      if line2 > line1 and col2 == 1 then
        first, last = line1, line2 - 1
      elseif col2 >= #(self.buffer.lines[line2] or "") then
        first, last = line1, line2
      end
    end
    if not first or first > last then return nil end
    first = math.max(1, first)
    last = math.min(#self.buffer.lines, last)
    slots[#slots + 1] = { first = first, last = last }
  end

  table.sort(slots, function(a, b) return a.first < b.first end)
  return slots
end

function FileTreeView:selected_covered_line_slots()
  self:sync_meta()
  local slots = {}
  for _, line1, col1, line2, col2 in self.buffer:get_selections(true) do
    local first, last = line1, line2
    if line1 ~= line2 and col2 <= 1 then
      last = line2 - 1
    end
    if first <= last then
      first = math.max(1, first)
      last = math.min(#self.buffer.lines, last)
      slots[#slots + 1] = { first = first, last = last }
    end
  end

  table.sort(slots, function(a, b) return a.first < b.first end)
  return slots
end

-- Folder rows stand for themselves. File rows stand for their containing folders.
function FileTreeView:selected_directory()
  local function parent(path)
    if PLATFORM == "Windows" and path:match("^\\\\[^\\]+\\[^\\]+\\?$") then return nil end
    local dir = parent_navigation_target(path)
    if dir and dir:match("^%a:$") then return dir .. PATHSEP end
    return dir
  end
  local slots = merge_line_ranges(self:selected_covered_line_slots())
  local _, _, snapshot = self:build_entries(false)
  local shared
  for _, slot in ipairs(slots) do
    for line = slot.first, slot.last do
      local entry = snapshot.by_line[line]
      if entry then
        local path = entry.original_abs or entry.abs
        local dir = entry.parent_directory and self.current_dir or entry.type == "dir" and path or parent(path)
        if dir then
          if not shared then shared = dir end
          while not common.path_equals(dir, shared) and not common.path_belongs_to(dir, shared) do
            shared = parent(shared)
            if not shared then return self.current_dir end -- Different drives or shares.
          end
        end
      end
    end
  end
  -- A draft folder does not exist until the File Tree saves its edits.
  while shared do
    local info = project_files.info(shared)
    if info and info.type == "dir" then return shared end
    shared = parent(shared)
  end
  return self.current_dir
end

function FileTreeView:remove_line_range(first, last)
  if first > last then return end
  if first == 1 and last >= #self.buffer.lines then
    self.buffer:remove(1, 1, #self.buffer.lines, math.huge)
  elseif last < #self.buffer.lines then
    self.buffer:remove(first, 1, last + 1, 1)
  else
    self.buffer:remove(first - 1, math.huge, last, math.huge)
  end
end

function FileTreeView:copy_or_cut_lines(delete)
  local slots = self:selected_whole_line_slots()
  if not slots or #slots == 0 then
    core.filetree_clipboard = nil
    return false
  end
  for _, slot in ipairs(slots) do
    for line = slot.first, slot.last do
      local meta = self.line_meta[line]
      if type(meta) == "table" and meta.parent_directory then
        core.warn("File Tree: the parent directory row cannot be copied or cut")
        return true
      end
    end
  end
  local ranges = merge_line_ranges(slots)
  local payload = self:copy_line_payload(slots)
  payload.mode = delete and "cut" or "copy"
  system.set_clipboard(payload.text)
  core.cursor_clipboard = {}
  core.cursor_clipboard_whole_line = {}
  core.filetree_clipboard = payload

  if delete then
    local edits = {}
    for _, range in ipairs(ranges) do
      if range.first == 1 and range.last >= #self.buffer.lines then
        edits[#edits + 1] = { line1 = 1, col1 = 1, line2 = #self.buffer.lines, col2 = math.huge, text = "" }
      elseif range.last < #self.buffer.lines then
        edits[#edits + 1] = { line1 = range.first, col1 = 1, line2 = range.last + 1, col2 = 1, text = "" }
      else
        edits[#edits + 1] = { line1 = range.first - 1, col1 = math.huge, line2 = range.last, col2 = math.huge, text = "" }
      end
    end
    self.buffer:apply_edits(edits, { type = "remove", merge_cursors = true })
    for i = #ranges, 1, -1 do
      local range = ranges[i]
      common.splice(self.line_meta, range.first, range.last - range.first + 1)
    end
    if #self.line_meta == 0 then self.line_meta[1] = NO_META end
    self:snapshot_lines()
  end
  return true
end

function FileTreeView:paste_lines_with_metadata()
  local payload = core.filetree_clipboard
  local clipboard = system.get_clipboard()
  if not payload or not payload.items or #payload.items == 0 then return false end
  if clipboard ~= payload.text then return false end

  local function cloned_metas(items)
    local metas = {}
    for i, item in ipairs(items or {}) do metas[i] = clone_meta(item.meta) end
    return metas
  end

  local lines = {}
  for idx in self.buffer:get_selections() do
    local line = self.buffer:get_selection_idx(idx)
    if line then lines[#lines + 1] = line end
  end
  table.sort(lines)

  local records = {}
  if payload.slots and #payload.slots == #lines then
    for i, line in ipairs(lines) do
      local slot = payload.slots[i]
      records[#records + 1] = {
        line = line,
        text = (slot.text or ""):gsub("\r", ""),
        metas = cloned_metas(slot.items),
      }
    end
  else
    for _, line in ipairs(lines) do
      records[#records + 1] = {
        line = line,
        text = (payload.text or ""):gsub("\r", ""),
        metas = cloned_metas(payload.items),
      }
    end
  end

  local edits = {}
  for _, record in ipairs(records) do
    edits[#edits + 1] = { line1 = record.line, col1 = 1, line2 = record.line, col2 = 1, text = record.text }
  end
  self.buffer:apply_edits(edits, { type = "insert", merge_cursors = false })

  table.sort(records, function(a, b) return a.line > b.line end)
  for _, record in ipairs(records) do
    common.splice(self.line_meta, record.line, 0, record.metas)
  end
  self:snapshot_lines()
  self.status_cache = nil
  return true
end

function FileTreeView:parse_line(line)
  local parsed = parse_text(line_text(self.buffer.lines[line]))
  return parsed
end

function FileTreeView:line_is_dir(line)
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_line_is_dir_calls")
  local meta = self.line_meta[line]
  if type(meta) == "table" and meta.project_path_separator then
    perf_finish(stats, "filetree_line_is_dir_ms", start)
    return false
  end
  local parsed = self:parse_line(line)
  local result = (parsed and parsed.wants_dir) or (type(meta) == "table" and meta.original_type == "dir")
  perf_finish(stats, "filetree_line_is_dir_ms", start)
  return result
end

function FileTreeView:get_line_hint_entry(line)
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_line_hint_entry_calls")
  local _, errors, snapshot = self:build_entries(false)
  local entry
  if not errors[line] then
    entry = snapshot.by_line[line]
  end
  perf_finish(stats, "filetree_line_hint_entry_ms", start)
  return entry
end

local HINT_PARTS_KEY_FIELDS = 16
local MAX_HINT_PARTS = 4096

-- Rows keep the same metadata for many frames. Reuse a row's parts while
-- every value that `file_metadata.parts` reads is unchanged.
function FileTreeView:get_hint_parts(path, info, git, count, pending, edited)
  local stat = git and git.stat
  local now = os.time()
  local key = {
    info.type, info.size, info.modified,
    git and git.kind, stat and stat.additions, stat and stat.deletions,
    git and git.error, git and git.stale,
    count, pending, edited, now,
    style.filetree_git_line_additions, style.filetree_git_line_deletions, style.warn,
    style.filetree_git_status_ignored,
  }
  local cache = self.hint_parts_cache
  if not cache or self.hint_parts_count >= MAX_HINT_PARTS then
    cache = {}
    self.hint_parts_cache, self.hint_parts_count = cache, 0
  end
  local cached = cache[path]
  if cached then
    local same = true
    for index = 1, HINT_PARTS_KEY_FIELDS do
      if cached.key[index] ~= key[index] then same = false; break end
    end
    if same then return cached.parts end
  end
  local parts = file_metadata.parts {
    type = info.type, size = info.size, modified = info.modified, git = git,
    count = count, count_pending = pending, last_edited = edited, now = now,
  }
  if not cached then self.hint_parts_count = self.hint_parts_count + 1 end
  cache[path] = { key = key, parts = parts }
  return parts
end

function FileTreeView:get_line_hint(line)
  if self.metadata_hints then return self.metadata_hints[line] end
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_line_hint_calls")
  local function finish(result)
    perf_finish(stats, "filetree_line_hint_ms", start)
    return result
  end

  if not filetree_config.show_line_hints then return finish(nil) end
  if self.has_possible_edits and self:get_line_status(line) == "invalid" then return finish(nil) end

  local entry = self:get_line_hint_entry(line)
  if not entry then return finish(nil) end

  local info = entry.cached_info
  if not info or info.type ~= entry.type then return finish(nil) end

  local git_start = perf_start(stats)
  local git = self:get_git_info_for_entry(entry)
  perf_finish(stats, "filetree_line_hint_git_ms", git_start)
  local counts, pending
  if info.type == "dir" then
    counts, pending = folder_counts.get(entry.abs, info.modified, filetree_config.show_hidden)
  end
  local edited = file_metadata.recent_times(entry.abs)
  local parts = self:get_hint_parts(entry.abs, info, git, counts and counts.count, pending, edited)
  if self.metadata_columns then
    file_metadata.include_columns(self.metadata_columns, self:get_font(), parts)
  end
  return finish(file_metadata.line_hint(self:get_font(), parts, self.metadata_columns))
end

function FileTreeView:draw()
  local stats = perf_stats()
  local started = perf_start(stats)
  local perf = package.loaded["core.perf"]
  local scope = core.perf_draw_scope_active and perf and perf.scope_begin("filetree_metadata_prepare", true)
  local hints = {}
  self.metadata_columns = {}
  local first, last = self:get_visible_line_range()
  for line = first, last do hints[line] = self:get_line_hint(line) end
  self.metadata_hints = hints
  if scope then perf.scope_end(scope) end
  perf_phase_finish("filetree_metadata_prepare_ms", started)
  started = perf_start(stats)
  scope = core.perf_draw_scope_active and perf and perf.scope_begin("filetree_super_draw", true)
  local result = FileTreeView.super.draw(self)
  if scope then perf.scope_end(scope) end
  perf_phase_finish("filetree_super_draw_ms", started)
  self.metadata_hints, self.metadata_columns = nil, nil
  return result
end

function FileTreeView:draw_folder_row_background(line, x, y, width)
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_folder_row_background_calls")
  if not path_tree.draw_folder_row_background(self, self:line_is_dir(line), x, y, width) then
    perf_finish(stats, "filetree_folder_row_background_ms", start)
    return false
  end
  perf_add(stats, "filetree_folder_row_background_rects", 1)
  perf_finish(stats, "filetree_folder_row_background_ms", start)
  return true
end

function FileTreeView:draw_line_body(line, x, y)
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_draw_line_body_calls")
  local gw = self:get_gutter_width()
  self:draw_folder_row_background(
    line,
    x + self.scroll.x,
    y,
    math.max(0, self.size.x - gw)
  )
  if line == self.hovered_entry_line or line == self.pressed_entry_line then
    local text = self.buffer.lines[line] or ""
    local width = math.max(0, self:get_col_x_offset(line, #text))
    if width > 0 then
      local color = line == self.pressed_entry_line
        and (style.interactive_hover_overlay or style.interactive_hover_background)
        or style.interactive_hover_background
      renderer.draw_rect(x, y, width, self:get_line_height(), color)
    end
  end
  local result = FileTreeView.super.draw_line_body(self, line, x, y)
  perf_finish(stats, "filetree_draw_line_body_ms", start)
  return result
end

function FileTreeView:entry_row_at_point(x, y)
  if self:scrollbar_hovering() or self:scrollbar_dragging() then return nil end
  if x < self.position.x or y < self.position.y
      or x >= self.position.x + self.size.x or y >= self.position.y + self.size.y
  then
    return nil
  end

  local line = self:resolve_screen_position(x, y)
  local entry = self:entry_for_line(line)
  if not entry then return nil end
  local text = self.buffer.lines[line] or ""
  if #text <= 1 then return nil end
  local x1, y1 = self:get_line_screen_position(line, 1)
  local x2 = self:get_line_screen_position(line, #text)
  if y < y1 or y >= y1 + self:get_line_height() then return nil end
  if x < math.min(x1, x2) or x >= math.max(x1, x2) then return nil end
  return line, entry
end

-- A drag takes the selected rows when it starts on one of them, or else only its own row. Rows that
-- are not on disk yet and files on another Machine stay out.
function FileTreeView:drag_line_slots(line)
  local slots = merge_line_ranges(self:selected_covered_line_slots())
  for _, slot in ipairs(slots) do
    if line >= slot.first and line <= slot.last then return slots end
  end
  return { { first = line, last = line } }
end

function FileTreeView:drag_file_paths(line)
  local paths, seen = {}, {}
  for _, slot in ipairs(self:drag_line_slots(line)) do
    for row = slot.first, slot.last do
      local entry = self:entry_for_line(row)
      local info = entry and not entry.parent_directory and not fs.on_machine(entry.abs)
        and project_files.info(entry.abs)
      local key = info and common.path_compare_key(entry.abs)
      if key and (info.type == "file" or info.type == "dir") and not seen[key] then
        seen[key] = true
        paths[#paths + 1] = entry.abs
      end
    end
  end
  return paths
end

function FileTreeView:start_file_drag()
  local paths = self:drag_file_paths(self.pressed_entry_line)
  self.drag_press = nil
  if #paths == 0 then return end
  self.file_dragging = system.drag_files(core.window, paths)
  self.dragged_paths = self.file_dragging and paths or nil
  core.log_quiet("File Tree: file drag files=%d started=%s", #paths, tostring(self.file_dragging))
end

function FileTreeView:on_mouse_moved(x, y, dx, dy)
  local press = self.drag_press
  -- The pointer moves 6 px from a press on a row before the row drags out, as Fuzzy Searcher rows do.
  if press and math.max(math.abs(x - press.x), math.abs(y - press.y)) >= 6 * SCALE then
    self:start_file_drag()
  end
  if self.file_dragging then return true end
  local handled = FileTreeView.super.on_mouse_moved(self, x, y, dx, dy)
  local over_find = self.on_local_find_mouse_moved and self:on_local_find_mouse_moved(x, y)
  if over_find or self.mouse_selecting or self.hovering_gutter
      or self:scrollbar_hovering() or self:scrollbar_dragging()
  then
    if self.hovered_entry_line then
      self.hovered_entry_line = nil
      core.redraw = true
    end
    return handled
  end

  local line = self:entry_row_at_point(x, y)
  if line ~= self.hovered_entry_line then
    self.hovered_entry_line = line
    core.redraw = true
  end
  if line then self.cursor = "hand" end
  return handled or line ~= nil
end

function FileTreeView:on_mouse_left()
  FileTreeView.super.on_mouse_left(self)
  if self.hovered_entry_line then
    self.hovered_entry_line = nil
    core.redraw = true
  end
end

function FileTreeView:on_mouse_pressed(button, x, y, clicks)
  self.pressed_entry_line = nil
  self.pressed_entry_clicks = 0
  self.drag_press, self.file_dragging, self.dragged_paths, self.pressed_keeps_selection = nil, nil, nil, nil
  if self.on_local_find_mouse_pressed and self:on_local_find_mouse_pressed(button, x, y, clicks) then return true end
  local modified = keymap.modkeys.ctrl or keymap.modkeys.cmd or keymap.modkeys.shift
  local line = button == "left" and not modified and self:entry_row_at_point(x, y) or nil
  if not line then return FileTreeView.super.on_mouse_pressed(self, button, x, y, clicks) end

  -- A press on a row of a multi-row selection keeps the selection, so a drag can take all its rows.
  -- The release selects only the row.
  local slots = self:drag_line_slots(line)
  if #slots > 1 or slots[1].last > slots[1].first then
    self.pressed_keeps_selection = true
  else
    self:select_entry_row(line)
  end
  self.mouse_selecting = nil
  self.pressed_entry_line = line
  self.pressed_entry_clicks = clicks or 1
  self.drag_press = { x = x, y = y }
  core.blink_reset()
  core.redraw = true
  return true
end

function FileTreeView:select_entry_row(line)
  local text = self.buffer.lines[line] or ""
  self.buffer:clear_search_selections()
  self.buffer:set_selection(line, 1, line, #text)
  -- The clicked row is already visible. Do not add caret scroll context.
  self.last_line1, self.last_col1, self.last_line2, self.last_col2 =
    self.buffer:get_selection()
end

function FileTreeView:on_mouse_released(button, x, y)
  local pressed_line = self.pressed_entry_line
  if not pressed_line then
    return FileTreeView.super.on_mouse_released(self, button, x, y)
  end

  local released_line = self:entry_row_at_point(x, y)
  local clicks = self.pressed_entry_clicks or 1
  local dragged, keeps_selection = self.file_dragging, self.pressed_keeps_selection
  self.pressed_entry_line = nil
  self.pressed_entry_clicks = 0
  self.drag_press, self.file_dragging, self.pressed_keeps_selection = nil, nil, nil
  FileTreeView.super.on_mouse_released(self, button, x, y)
  core.redraw = true
  if dragged then return true end
  if keeps_selection and released_line == pressed_line then self:select_entry_row(pressed_line) end
  if button == "left" and released_line == pressed_line and clicks >= 2 then
    return self:open_item()
  end
  return true
end

function FileTreeView:project_path_line_color(line)
  local meta = self.line_meta[line]
  if type(meta) ~= "table" then return nil end
  if meta.project_path_missing then return style.project_path_missing end
  if meta.project_path_separator then return nil end
  if meta.project_path_role == "external" then return style.project_path_external end
  if meta.project_path_role == "vendored" then return style.project_path_vendored end
  return nil
end

function FileTreeView:draw_line_text(line, x, y)
  local stats = perf_stats()
  local start = perf_call(stats, "filetree_draw_line_text_calls")
  local render_line = self:get_line_render(line)
  if render_line then
    local result = FileTreeView.super.draw_line_text(self, line, x, y)
    local filename_fragment = render_line.fragments and render_line.fragments[#render_line.fragments]
    perf_add(stats, filename_fragment and filename_fragment.color
      and "filetree_draw_line_text_colored_calls"
      or "filetree_draw_line_text_plain_calls", 1)
    perf_finish(stats, "filetree_draw_line_text_ms", start)
    return result
  end
  local git_start = perf_start(stats)
  local git = self:get_git_info_for_line(line)
  perf_finish(stats, "filetree_draw_line_text_git_ms", git_start)
  local text = line_text(self.buffer:get_utf8_line(line))
  local project_path_color = self:project_path_line_color(line)
  if project_path_color then
    renderer.draw_text(
      self:get_font(), text, x, y + self:get_line_text_y_offset(), project_path_color,
      { tab_offset = 0 }
    )
    perf_add(stats, "filetree_draw_line_text_colored_calls", 1)
    perf_finish(stats, "filetree_draw_line_text_ms", start)
    return self:get_line_height()
  end
  if not path_tree.draw_row_text(self, text, x, y, git and git.kind, self:line_is_dir(line)) then
    perf_add(stats, "filetree_draw_line_text_plain_calls", 1)
    local result = FileTreeView.super.draw_line_text(self, line, x, y)
    perf_finish(stats, "filetree_draw_line_text_ms", start)
    return result
  end

  perf_add(stats, "filetree_draw_line_text_colored_calls", 1)
  perf_finish(stats, "filetree_draw_line_text_ms", start)
  return self:get_line_height()
end

function FileTreeView:draw_line_gutter(line, x, y, width)
  local lh = self:get_line_height()
  local gw = self:get_gutter_width()
  self:draw_folder_row_background(line, self.position.x, y, gw)
  local status = self:get_line_status(line)
  if status then
    local color = path_tree.git_gutter_color(status) or style.git_change_deletion
    local w = style.gitdiff_width
    renderer.draw_rect(x + style.padding.x * 0.5, y, w, lh, color)
  end
  return lh
end

function FileTreeView:collect_draft_rows(rows, draft, base_indent, parent_line)
  if not draft then return end
  for i, rel in ipairs(draft.lines or {}) do
    local meta = (draft.meta and draft.meta[i]) or NO_META
    local text = indent_prefix(base_indent) .. line_text(rel)
    rows[#rows + 1] = {
      line = parent_line,
      text = text,
      meta = meta,
      hidden = true,
      parent_line = parent_line,
      draft = draft,
      draft_index = i,
    }
    if type(meta) == "table" and meta.draft and not meta.expanded then
      local parsed = parse_text(text)
      if parsed then
        self:collect_draft_rows(rows, meta.draft, parsed.indent + INDENT, parent_line)
      end
    end
  end
end

function FileTreeView:collect_rows(include_hidden)
  local rows = {}
  for i, line in ipairs(self.buffer.lines) do
    local meta = self.line_meta[i] or NO_META
    local text = line_text(line)
    rows[#rows + 1] = { line = i, text = text, meta = meta, hidden = false }
    if include_hidden and type(meta) == "table" and meta.draft and not meta.expanded then
      local parsed = parse_text(text)
      if parsed then
        self:collect_draft_rows(rows, meta.draft, parsed.indent + INDENT, i)
      end
    end
  end
  return rows
end

function FileTreeView:build_entries(include_hidden)
  self:sync_meta()
  include_hidden = not not include_hidden
  local stats = perf_stats()
  local cache_key = include_hidden and "hidden" or "visible"
  local generation = self.entry_snapshot_generation or 0
  local change_id = self.buffer:get_change_id()
  local project_paths_generation = project_paths.generation()
  local current_indent_size = indent_size()
  local cached = self.entry_snapshots and self.entry_snapshots[cache_key]
  if cached
      and cached.generation == generation
      and cached.change_id == change_id
      and cached.current_dir == self.current_dir
      and cached.root_dir == self.root_dir
      and cached.project_paths_generation == project_paths_generation
      and cached.indent_size == current_indent_size then
    perf_add(stats, "filetree_entry_snapshot_hits", 1)
    return cached.entries, cached.errors, cached
  end

  local build_start = perf_call(stats, "filetree_entry_snapshot_builds")
  local diagnostic_start = system.get_time()
  local rows = self:collect_rows(include_hidden)
  local entries, errors = {}, {}
  local root = { abs = self.current_dir, type = "dir", level = -1 }
  local stack = {}
  local project = core.root_project and core.root_project()
  local root_tree = project and common.path_equals(self.root_dir, project.path)
  -- Retain only paths used by this snapshot. Edits reuse path results without
  -- retaining every intermediate name typed during the lifetime of the View.
  local previous = self.entry_paths
  local old_paths = previous and previous.root_dir == self.root_dir
    and previous.project_root == (project and project.path)
    and previous.project_paths_generation == project_paths_generation
    and previous.paths or {}
  local paths = {}
  local function resolve_path(parent, name, explicit_path)
    local id = explicit_path or (parent .. "\0" .. name)
    local cached_path = paths[id] or old_paths[id]
    if not cached_path then
      local abs = explicit_path or child_path(parent, name)
      cached_path = { abs = abs }
      if abs then
        cached_path.key = path_key(abs)
        cached_path.browsable = not not (root_tree and project_paths.resolve(abs)
          or (not root_tree and in_project(abs, self.root_dir)))
      end
    end
    paths[id] = cached_path
    return cached_path
  end

  for _, row in ipairs(rows) do
    local meta = type(row.meta) == "table" and row.meta or nil
    if meta and meta.project_path_separator then goto continue end

    if meta and meta.parent_directory then
      entries[#entries + 1] = {
        line = row.line,
        text = "..",
        abs = meta.parent_abs,
        type = "dir",
        level = 0,
        meta = meta,
        parent_directory = true,
        readonly = true,
      }
      goto continue
    end

    local parsed, err = parse_text(row.text)
    if err then
      errors[row.line] = err
      stack = {}
      goto continue
    end
    if not parsed then goto continue end -- blank lines are ignored

    local deeper = parsed.level
    while stack[deeper] do
      stack[deeper] = nil
      deeper = deeper + 1
    end

    local parent = parsed.level == 0 and root or stack[parsed.level - 1]
    if not parent or parent.type ~= "dir" then
      errors[row.line] = "missing folder parent for indentation"
      goto continue
    end

    local resolved = resolve_path(parent.abs, parsed.name,
      meta and meta.project_path_root and meta.original_abs)
    local abs = resolved.abs
    if not abs then
      errors[row.line] = "invalid path"
      goto continue
    end
    if not resolved.browsable then
      errors[row.line] = "path escapes Project Paths"
      goto continue
    end

    local entry_type = parsed.wants_dir and "dir" or "file"
    if meta and meta.original_type and meta.original_type ~= entry_type then
      errors[row.line] = "changing file/folder type is not supported"
    end

    local entry = {
      line = row.line,
      parent_line = row.parent_line,
      hidden = row.hidden,
      text = parsed.name,
      abs = abs,
      key = resolved.key,
      type = entry_type,
      level = parsed.level,
      meta = meta,
      original_abs = meta and meta.original_abs,
      original_key = meta and meta.original_abs
        and (meta.original_abs == abs and resolved.key or path_key(meta.original_abs)),
      original_type = meta and meta.original_type,
      original_size = meta and meta.original_size,
      original_modified = meta and meta.original_modified,
      cached_info = cached_info_from_meta(meta, abs, entry_type),
      draft = row.draft,
      draft_index = row.draft_index,
      readonly = (meta and meta.project_path_readonly) or parent.readonly or false,
      project_path_role = meta and meta.project_path_role or parent.project_path_role,
      project_path_root = meta and meta.project_path_root or false,
      project_path_missing = meta and meta.project_path_missing or false,
    }
    entries[#entries + 1] = entry

    if not errors[row.line] then stack[parsed.level] = entry end

    ::continue::
  end

  local by_line, by_abs = {}, {}
  for _, entry in ipairs(entries) do
    by_line[entry.line] = entry
    by_abs[entry.key or path_key(entry.abs)] = entry
  end
  self.entry_paths = {
    root_dir = self.root_dir,
    project_root = project and project.path,
    project_paths_generation = project_paths_generation,
    paths = paths,
  }
  local snapshot = {
    generation = generation,
    change_id = change_id,
    current_dir = self.current_dir,
    root_dir = self.root_dir,
    project_paths_generation = project_paths_generation,
    indent_size = current_indent_size,
    entries = entries,
    errors = errors,
    by_line = by_line,
    by_abs = by_abs,
  }
  self.entry_snapshots = self.entry_snapshots or {}
  self.entry_snapshots[cache_key] = snapshot
  perf_add(stats, "filetree_entry_snapshot_rows", #rows)
  perf_finish(stats, "filetree_entry_snapshot_build_ms", build_start)
  local elapsed_ms = (system.get_time() - diagnostic_start) * 1000
  if elapsed_ms >= 25 then
    core.log_quiet(
      "File Tree entry snapshot rebuilt rows=%d hidden=%s elapsed=%.1fms generation=%d",
      #rows, tostring(include_hidden), elapsed_ms, generation
    )
  end
  return entries, errors, snapshot
end

function FileTreeView:plan_changes(status_only)
  -- Comparisons and disk reads are local to this validation. A later command
  -- must see current disk state, not the result of a previous validation.
  local path_key, path_equals, path_belongs_to = path_comparisons()
  local info_cache = {}
  local function file_info(path)
    local key = path_key(path)
    if info_cache[key] == nil then info_cache[key] = project_files.info(path) or false end
    return info_cache[key] or nil
  end
  local entries, errors = self:build_entries(true)
  local status = {}
  local invalid = false
  local invalid_reasons = {}
  local ambiguities = {}

  local function draw_line(e)
    return e.hidden and e.parent_line or e.line
  end

  local function mark_invalid(line_or_entry, reason)
    local line = type(line_or_entry) == "table" and draw_line(line_or_entry) or line_or_entry
    if line then status[line] = "invalid" end
    invalid = true
    if reason then
      invalid_reasons[#invalid_reasons + 1] = line and string.format("line %d: %s", line, reason) or reason
    end
  end

  for line, err in pairs(errors) do mark_invalid(line, err) end

  local mutable_entries = {}
  local seen_project_path_roots = {}
  local project_path_label_updates = {}
  for _, e in ipairs(entries) do
    if e.parent_directory then
      -- The parent row is navigation, not an editable filesystem entry.
    elseif e.project_path_root then
      local id = e.meta and e.meta.project_path_id
      if id then seen_project_path_roots[id] = true end
      if id and e.original_type == e.type and path_equals(e.abs, e.original_abs) then
        local old_label = e.meta and e.meta.project_path_label
        local new_label = e.text:gsub("/+$", "")
        if new_label ~= "" and new_label ~= old_label then
          project_path_label_updates[#project_path_label_updates + 1] = { id = id, label = new_label, line = draw_line(e) }
          status[draw_line(e)] = status[draw_line(e)] or "modification"
        end
      else
        mark_invalid(e, "Project Path roots can only be renamed or deleted")
      end
    elseif e.readonly then
      if not e.original_abs
          or not path_equals(e.abs, e.original_abs)
          or e.original_type ~= e.type then
        mark_invalid(e, "Project Path Role sections are browse/open-only")
      end
    else
      mutable_entries[#mutable_entries + 1] = e
    end
  end
  entries = mutable_entries

  local project_path_removals = {}
  for _, entry in ipairs(project_paths.entries({ include_root = false })) do
    if (entry.role == "external" or entry.role == "vendored") and not seen_project_path_roots[entry.id] then
      project_path_removals[#project_path_removals + 1] = { id = entry.id, label = entry.label, path = entry.path }
    end
  end

  local by_abs = {}
  for _, e in ipairs(entries) do
    local key = path_key(e.abs)
    by_abs[key] = by_abs[key] or {}
    table.insert(by_abs[key], e)
  end
  local merged_dir_targets = {}
  for key, list in pairs(by_abs) do
    if #list > 1 then
      local directories_only = true
      for _, e in ipairs(list) do
        if e.type ~= "dir" then directories_only = false; break end
      end
      if directories_only then
        merged_dir_targets[key] = true
      else
        for _, e in ipairs(list) do mark_invalid(e, "duplicate target path: " .. op_path(e.abs)) end
      end
    end
  end

  local explicit_sources = {}
  for _, e in ipairs(entries) do
    if e.original_abs then explicit_sources[path_key(e.original_abs)] = true end
  end

  local groups = {}
  local creates = {}
  local function add_group(src, e)
    local key = path_key(src)
    local group = groups[key]
    if not group then
      group = { src = src, entries = {} }
      groups[key] = group
    end
    group.entries[#group.entries + 1] = e
  end

  for _, e in ipairs(entries) do
    if status[draw_line(e)] ~= "invalid" then
      local src = e.original_abs
      local src_type = e.original_type

      -- If metadata was lost but the row still names a known original at the
      -- same path, treat it as that original instead of a conflicting create.
      local entry_key = path_key(e.abs)
      local known = self.known_originals[entry_key]
      if not src and known and known.type == e.type and not explicit_sources[entry_key] then
        src, src_type = known.abs, known.type
      end

      if src then
        if src_type ~= e.type then
          mark_invalid(e, "changing file/folder type is not supported: " .. op_path(e.abs))
        else
          add_group(src, e)
        end
      else
        local replaces_existing = explicit_sources[path_key(e.abs)]
        if file_info(e.abs) and not replaces_existing then
          mark_invalid(e, "target already exists: " .. op_path(e.abs))
        else
          creates[#creates + 1] = {
            path = e.abs,
            type = e.type,
            line = e.line,
            hidden = e.hidden,
            parent_line = e.parent_line,
            force_create = e.meta and e.meta.force_create,
            replaces_existing = replaces_existing,
            draft = e.draft,
            draft_index = e.draft_index,
          }
          status[draw_line(e)] = status[draw_line(e)] or "addition"
        end
      end
    end
  end

  local copies, moves, trashes = {}, {}, {}
  local seen_sources = {}
  local vacated_sources = {}
  for _, group in pairs(groups) do
    local src, list = group.src, group.entries
    if self.known_originals[path_key(src)] then
      local kept_original = false
      for _, e in ipairs(list) do
        if path_equals(e.abs, src) then kept_original = true; break end
      end
      if not kept_original and file_info(src) then vacated_sources[path_key(src)] = src end
    end
  end

  local function check_target(op, e, allow_vacated_target)
    if path_equals(op.to, op.from) then return false end
    if op.type == "dir" and path_belongs_to(op.to, op.from) then
      mark_invalid(e, "cannot move/copy a folder into itself: " .. op_path(op.from) .. " -> " .. op_path(op.to))
      return false
    end
    local target_vacated = vacated_sources[path_key(op.to)] ~= nil
    if allow_vacated_target and not target_vacated then
      for _, vacated in pairs(vacated_sources) do
        if path_belongs_to(op.to, vacated) then target_vacated = true; break end
      end
    end
    if file_info(op.to) and not (allow_vacated_target and target_vacated) then
      mark_invalid(e, "target already exists: " .. op_path(op.to))
      return false
    end
    return true
  end

  for _, group in pairs(groups) do
    local src, list = group.src, group.entries
    seen_sources[path_key(src)] = true
    table.sort(list, function(a, b) return (a.line or 0) < (b.line or 0) end)

    local orig = self.known_originals[path_key(src)]
    local source_known_here = orig ~= nil
    local source_type = (orig and orig.type) or (list[1] and list[1].original_type) or (list[1] and list[1].type)

    local kept_original
    local changed = {}
    for _, e in ipairs(list) do
      if path_equals(e.abs, src) then
        kept_original = e
      else
        changed[#changed + 1] = e
      end
    end
    local source_info = #changed > 0 and file_info(src) or nil

    if source_known_here and not kept_original and #changed == 0 then
      trashes[#trashes + 1] = { abs = src, type = source_type }
    elseif not source_info and #changed > 0 then
      for _, e in ipairs(changed) do mark_invalid(e, "source no longer exists: " .. op_path(src)) end
    elseif kept_original or not source_known_here then
      -- Original still exists in this editable snapshot, or the source came
      -- from stale/off-screen filetree clipboard metadata. Extra occurrences are
      -- copies; never delete/move a source that this buffer did not own.
      for _, e in ipairs(changed) do
        if source_type == "dir" and merged_dir_targets[path_key(e.abs)] then
          status[draw_line(e)] = status[draw_line(e)] or "addition"
        else
          local op = {
            from = src,
            to = e.abs,
            type = source_type,
            line = e.line,
            hidden = e.hidden,
            parent_line = e.parent_line,
          }
          if check_target(op, e, false) then
            copies[#copies + 1] = op
            status[draw_line(e)] = status[draw_line(e)] or "addition"
          end
        end
      end
    else
      -- The original row disappeared from this snapshot. One destination is the
      -- move; additional destinations are copies, matching Oil's convention of
      -- making the final occurrence the move.
      for i, e in ipairs(changed) do
        if source_type == "dir" and merged_dir_targets[path_key(e.abs)] then
          if i == #changed then
            trashes[#trashes + 1] = { abs = src, type = source_type }
            status[draw_line(e)] = status[draw_line(e)] or "modification"
          else
            status[draw_line(e)] = status[draw_line(e)] or "addition"
          end
        else
          local op = {
            from = src,
            to = e.abs,
            type = source_type,
            line = e.line,
            hidden = e.hidden,
            parent_line = e.parent_line,
          }
          if check_target(op, e, i == #changed) then
            if i == #changed then
              moves[#moves + 1] = op
              status[draw_line(e)] = status[draw_line(e)] or "modification"
            else
              copies[#copies + 1] = op
              status[draw_line(e)] = status[draw_line(e)] or "addition"
            end
          end
        end
      end
    end
  end

  for _, orig in pairs(self.known_originals) do
    local abs = orig.abs
    if not seen_sources[path_key(abs)] then
      trashes[#trashes + 1] = { abs = abs, type = orig.type }
    end
  end

  -- Do not emit child trashes when a containing folder is already trashed.
  table.sort(trashes, function(a, b) return #a.abs < #b.abs end)
  local filtered_trashes, trashed_dirs = {}, {}
  for _, op in ipairs(trashes) do
    local covered = false
    for dir in pairs(trashed_dirs) do
      if path_belongs_to(op.abs, dir) then covered = true; break end
    end
    if not covered then
      filtered_trashes[#filtered_trashes + 1] = op
      if op.type == "dir" then trashed_dirs[op.abs] = true end
    end
  end
  trashes = filtered_trashes

  -- If metadata was lost, a cut/paste can look like "create this basename" +
  -- "trash that same basename". Do not silently turn a file move/copy into
  -- destructive delete + empty create; force the user to resolve it by using
  -- filetree's metadata-preserving copy/cut/paste path.
  local creates_by_type = {}
  for _, create in ipairs(creates) do
    creates_by_type[create.type] = (creates_by_type[create.type] or 0) + 1
  end
  for _, create in ipairs(creates) do
    if not create.force_create then
      local candidates, same_type_candidates = {}, {}
      local create_name = common.basename(create.path)
      for _, trash in ipairs(trashes) do
        if trash.type == create.type then
          same_type_candidates[#same_type_candidates + 1] = { abs = trash.abs, type = trash.type }
          if common.basename(trash.abs) == create_name then
            candidates[#candidates + 1] = { abs = trash.abs, type = trash.type }
          end
        end
      end
      if #candidates == 0 and #same_type_candidates > 0 then
        candidates = same_type_candidates
      end
      if #candidates > 0 then
        local matches = {}
        for _, candidate in ipairs(candidates) do matches[#matches + 1] = op_path(candidate.abs) end
        ambiguities[#ambiguities + 1] = {
          line = create.line,
          path = create.path,
          type = create.type,
          candidates = candidates,
          draft = create.draft,
          draft_index = create.draft_index,
        }
        mark_invalid(create.line, string.format(
          "ambiguous %s '%s': create new, or move/copy from %s",
          create.type, op_path(create.path), table.concat(matches, ", ")
        ))
      end
    end
  end

  -- Parent folder moves cover unchanged child moves. If a child was also moved
  -- elsewhere, rewrite its source to the post-parent-move path.
  table.sort(moves, function(a, b) return #a.from < #b.from end)
  local filtered_moves = {}
  for _, op in ipairs(moves) do
    local skip = false
    for _, parent in ipairs(filtered_moves) do
      if parent.type == "dir" and path_belongs_to(op.from, parent.from) then
        local suffix = op.from:sub(#parent.from + 1)
        local mapped = parent.to .. suffix
        if path_equals(op.to, mapped) then
          skip = true
        else
          op.from = mapped
        end
        break
      end
    end
    if not skip then filtered_moves[#filtered_moves + 1] = op end
  end
  moves = filtered_moves

  -- If a parent folder is moved but a child row is still shown at its original
  -- path, keep the user's edited tree exact by moving that child back out of
  -- the parent's new location after the parent move.
  table.sort(moves, function(a, b) return #a.from > #b.from end)
  local move_from = {}
  for _, op in ipairs(moves) do move_from[path_key(op.from)] = true end
  for _, e in ipairs(entries) do
    if e.original_abs and path_equals(e.abs, e.original_abs) and not move_from[path_key(e.original_abs)] then
      for _, parent in ipairs(moves) do
        if parent.type == "dir" and path_belongs_to(e.original_abs, parent.from) then
          local mapped = parent.to .. e.original_abs:sub(#parent.from + 1)
          if not path_equals(mapped, e.abs) then
            moves[#moves + 1] = {
              from = mapped,
              to = e.abs,
              type = e.type,
              line = e.line,
              hidden = e.hidden,
              parent_line = e.parent_line,
            }
            status[draw_line(e)] = status[draw_line(e)] or "modification"
            move_from[path_key(e.original_abs)] = true
          end
          break
        end
      end
    end
  end

  local _, cycle_err, cycle_op = ordered_moves_or_cycle(moves)
  if cycle_err then mark_invalid(cycle_op or moves[1], cycle_err) end

  -- If a copied directory's subtree is represented in the editable buffer, do
  -- not recursively copy the whole source directory. Create the destination dir
  -- and let the visible/hidden child entries define the exact copied subtree;
  -- otherwise child renames/deletes would become additive surprises.
  local expanded_copy_dirs = {}
  for _, copy in ipairs(copies) do
    if copy.type == "dir" then
      for _, e in ipairs(entries) do
        local copied_child = e.original_abs
          and (path_equals(e.original_abs, copy.from) or path_belongs_to(e.original_abs, copy.from))
        if not path_equals(e.abs, copy.to) and path_belongs_to(e.abs, copy.to) and copied_child then
          expanded_copy_dirs[copy] = true
          creates[#creates + 1] = {
            path = copy.to,
            type = "dir",
            line = copy.line,
            hidden = copy.hidden,
            parent_line = copy.parent_line,
          }
          break
        end
      end
    end
  end

  -- Parent folder copies recursively include unchanged child copies.
  table.sort(copies, function(a, b) return #a.from < #b.from end)
  local filtered_copies = {}
  for _, op in ipairs(copies) do
    local skip = expanded_copy_dirs[op]
    for _, parent in ipairs(filtered_copies) do
      if parent.type == "dir" and path_belongs_to(op.from, parent.from) then
        local suffix = op.from:sub(#parent.from + 1)
        if path_equals(op.to, parent.to .. suffix) then
          skip = true
          break
        end
      end
    end
    if not skip then filtered_copies[#filtered_copies + 1] = op end
  end
  copies = filtered_copies

  -- Trashes inside moved directories should apply to the post-move path.
  table.sort(moves, function(a, b) return #a.from > #b.from end)
  for _, trash in ipairs(trashes) do
    for _, move in ipairs(moves) do
      if path_equals(trash.abs, move.from) or path_belongs_to(trash.abs, move.from) then
        trash.abs = move.to .. trash.abs:sub(#move.from + 1)
        break
      end
    end
  end

  -- If a copied source is also moved (or lives inside a moved folder), copy
  -- from the post-move path at apply time. Keep the displayed source unchanged
  -- so the preview still describes the user's intent.
  local ordered_for_mapping = ordered_moves_or_cycle(moves) or moves
  for _, copy in ipairs(copies) do
    local apply_from = copy.from
    for _, move in ipairs(ordered_for_mapping) do
      if path_equals(apply_from, move.from) or path_belongs_to(apply_from, move.from) then
        apply_from = move.to .. apply_from:sub(#move.from + 1)
      end
    end
    if apply_from ~= copy.from then copy.apply_from = apply_from end
  end

  if status_only then return { status = status, invalid = invalid } end
  if invalid then return nil, "fix invalid red-marked lines before applying", status, invalid_reasons, ambiguities end
  return {
    creates = creates,
    copies = copies,
    moves = moves,
    trashes = trashes,
    project_path_label_updates = project_path_label_updates,
    project_path_removals = project_path_removals,
    status = status,
  }
end

function FileTreeView:get_line_status(line)
  if not self.has_possible_edits then return nil end
  local entries, errors, snapshot = self:build_entries(false)
  if not self.status_cache or self.status_cache_snapshot ~= snapshot then
    -- Live feedback describes the draft, not a filesystem operation plan.
    -- Disk checks and hidden subtree validation belong to explicit commands.
    local status, targets, duplicate_targets, last_by_source, kept_sources = {}, {}, {}, {}, {}
    for row in pairs(errors) do status[row] = "invalid" end
    for _, entry in ipairs(entries) do
      if not entry.parent_directory then
        local key = entry.key
        if not entry.readonly and not entry.project_path_root then
          local prior = targets[key]
          if prior and (prior.type ~= "dir" or entry.type ~= "dir") then
            duplicate_targets[key] = true
          end
          targets[key] = entry
          if entry.original_abs then
            local source = entry.original_key
            last_by_source[source] = entry
            if key == source then kept_sources[source] = true end
          end
        end
        if not entry.original_abs then status[entry.line] = status[entry.line] or "addition" end
        if entry.project_path_root then
          local meta = entry.meta
          if entry.text:gsub("/+$", "") ~= meta.project_path_label then
            status[entry.line] = status[entry.line] or "modification"
          end
        elseif entry.readonly and key ~= entry.original_key then
          status[entry.line] = "invalid"
        end
        local draft = entry.meta and entry.meta.draft
        if draft and draft.status then
          if draft.status == "invalid" then status[entry.line] = "invalid"
          else status[entry.line] = status[entry.line] or draft.status end
        end
      end
    end
    for _, entry in ipairs(entries) do
      if not entry.readonly and not entry.project_path_root then
        local source = entry.original_key
        if duplicate_targets[entry.key] then
          status[entry.line] = "invalid"
        elseif source and entry.key ~= source then
          local copy = kept_sources[source] or not self.known_originals[source] or last_by_source[source] ~= entry
          status[entry.line] = status[entry.line] or (copy and "addition" or "modification")
        end
      end
    end
    self.status_cache, self.status_cache_snapshot = status, snapshot
  end
  return self.status_cache[line]
end

function FileTreeView:entry_for_line(line)
  local _, errors, snapshot = self:build_entries(false)
  if errors[line] then return nil, errors[line] end
  return snapshot.by_line[line]
end

function FileTreeView:read_folder_lines(abs, indent, parent_entry)
  local lines, metas = {}, {}
  for _, item in ipairs(sorted_dir(abs, filetree_config.show_hidden)) do
    local role, display = project_path_role_for_abs(item.abs)
    item.project_path_role = role or (parent_entry and parent_entry.project_path_role)
    item.project_path_label = display and display.root_label
    item.project_path_id = display and display.root_id
    item.project_path_readonly = parent_entry and parent_entry.readonly or false
    self:remember_original(item)
    lines[#lines + 1] = indent_prefix(indent) .. item.display .. "\n"
    metas[#metas + 1] = make_meta(item)
  end
  return lines, metas
end

function FileTreeView:relative_descendant_line(text, base_indent)
  local level = parse_leading_indent(text)
  if level and level >= base_indent then
    return strip_indent_levels(text, base_indent) .. "\n"
  end
  if not level then
    -- Keep invalid indentation invalid when a subtree collapses and expands.
    local raw = text:match("^[\t ]*")
    local _, tabs = raw:gsub("\t", "")
    local columns = #raw + tabs * (indent_size() - 1)
    local relative_columns = columns - base_indent * indent_size()
    if relative_columns < 0 then relative_columns = columns % indent_size() end
    return string.rep(" ", relative_columns)
      .. text:sub(#raw + 1) .. "\n"
  end
  return trim(text) .. "\n"
end

function FileTreeView:descendant_range(line, indent)
  local last = line
  for i = line + 1, #self.buffer.lines do
    local text = line_text(self.buffer.lines[i])
    local parsed, err = parse_text(text)
    if parsed and parsed.indent <= indent then break end
    if err then
      local level = leading_indent_level(text)
      if level <= indent then break end
    end
    last = i
  end
  return line + 1, last
end

function FileTreeView:collapse_folder(line, entry)
  local meta = self.line_meta[line]
  if type(meta) ~= "table" then
    meta = { expanded = true }
    self.line_meta[line] = meta
  end

  local first, last = self:descendant_range(line, entry.level * INDENT)
  local draft = { lines = {}, meta = {} }
  for i = first, last do
    local status = self:get_line_status(i)
    if status == "invalid" then draft.status = status
    else draft.status = draft.status or status end
    draft.lines[#draft.lines + 1] = self:relative_descendant_line(line_text(self.buffer.lines[i]), entry.level * INDENT + INDENT)
    draft.meta[#draft.meta + 1] = clone_meta(self.line_meta[i])
  end
  meta.draft = draft
  meta.expanded = false

  if last >= first then
    self:buffer_splice(first, last - first + 1, {}, {})
  else
    self:snapshot_lines()
    self.status_cache = nil
  end
  self:update_folder_filesystem_watch(entry.abs, false)
end

function FileTreeView:auto_expand_single_child_folder(parent_line, seen)
  seen = seen or {}
  local parent = self:entry_for_line(parent_line)
  if not parent or parent.type ~= "dir" or seen[parent.abs] then return end
  seen[parent.abs] = true

  local child_line, child_entry, child_count = nil, nil, 0
  for i = parent_line + 1, #self.buffer.lines do
    local parsed = self:parse_line(i)
    if parsed and parsed.level <= parent.level then break end
    if parsed and parsed.level == parent.level + 1 then
      child_count = child_count + 1
      child_line = i
      child_entry = self:entry_for_line(i)
      if child_count > 1 then return end
    end
  end

  if child_count == 1 and child_entry and child_entry.type == "dir" then
    local meta = self.line_meta[child_line]
    if type(meta) == "table" and not meta.expanded and project_files.info(child_entry.abs) then
      self:expand_folder(child_line, child_entry, true, seen)
    end
  end
end

function FileTreeView:expand_folder(line, entry, auto_single, seen)
  local meta = self.line_meta[line]
  if type(meta) ~= "table" then
    meta = { expanded = false }
    self.line_meta[line] = meta
  end

  local lines, metas = {}, {}
  local child_indent = entry.level * INDENT + INDENT
  if meta.draft then
    for i, rel in ipairs(meta.draft.lines or {}) do
      lines[#lines + 1] = indent_prefix(child_indent) .. line_text(rel) .. "\n"
      metas[#metas + 1] = clone_meta(meta.draft.meta and meta.draft.meta[i])
    end
    meta.draft = nil
  else
    lines, metas = self:read_folder_lines(entry.abs, child_indent, entry)
  end
  meta.expanded = true
  self:buffer_splice(line + 1, 0, lines, metas)
  self:update_folder_filesystem_watch(entry.abs, true)
  if auto_single and #lines == 1 then
    self:auto_expand_single_child_folder(line, seen)
  end
end

function FileTreeView:open_selected_files()
  local slots = merge_line_ranges(self:selected_covered_line_slots())
  local _, errors, snapshot = self:build_entries(false)
  local entries_by_line = snapshot.by_line

  local files, seen = {}, {}
  for _, slot in ipairs(slots) do
    for line = slot.first, slot.last do
      local entry = entries_by_line[line]
      if errors[line] then
        core.error("File Tree: %s", errors[line])
        return false
      end
      if entry and entry.type == "file" and not seen[entry.abs] then
        local info = project_files.info(entry.abs)
        if info and info.type == "file" then
          files[#files + 1] = entry
          seen[entry.abs] = true
        end
      end
    end
  end

  if #files <= 1 then return false end
  -- Each new Pane comes first, so the last file opens first to keep the files in order.
  for index = #files, 1, -1 do
    core.open_file(files[index].abs, { placement = "new", focus = false, reason = "filetree-multi-open" })
  end
  return true
end

function FileTreeView:open_item(opts)
  opts = opts or {}
  self:sync_meta()
  if self:open_selected_files() then return true end

  local line = self.buffer:get_selection(true)
  local entry, err = self:entry_for_line(line)
  if not entry then
    if err then core.error("File Tree: %s", err) end
    return false
  end

  if entry.parent_directory then return self:up_dir() end

  local info = project_files.info(entry.abs)
  if entry.type == "dir" then
    -- Opening folders is a pure UI operation. It deliberately discards/reveals
    -- subtree text without applying pending filesystem edits.
    local meta = self.line_meta[line]
    if type(meta) == "table" and meta.expanded then
      self:collapse_folder(line, entry)
    else
      if (not info or info.type ~= "dir") and not (type(meta) == "table" and meta.draft) then return false end
      self:expand_folder(line, entry, true)
    end
    return true
  else
    if info and info.type == "file" then
      local pane = panes.pane_for_view(self)
      return core.open_file(entry.abs, {
        pane = pane,
        placement = opts.placement or "current",
        direction = opts.placement == "split" and "right" or nil,
        focus = true,
        reason = "filetree-open",
      }) ~= nil
    end
  end
  return false
end

function FileTreeView:open_simple_created_file(opts)
  opts = opts or {}
  self:sync_meta()
  local plan = self:plan_changes()
  if not plan or #plan.creates ~= 1 or plan.creates[1].type ~= "file"
      or #plan.copies > 0 or #plan.moves > 0 or #plan.trashes > 0
      or #(plan.project_path_label_updates or {}) > 0
      or #(plan.project_path_removals or {}) > 0 then
    return nil
  end

  local operation = plan.creates[1]
  local pane = panes.pane_for_view(self)
  local opened
  self:apply_plan(plan, function(changed)
    opened = changed and core.open_file(operation.path, {
      pane = pane,
      placement = opts.placement or "current",
      direction = opts.placement == "split" and "right" or nil,
      focus = true,
      reason = "filetree-create-open",
    }) ~= nil
  end)
  -- On a Machine the file opens after the Machine creates it.
  if opened == nil then return true end
  return opened
end

function FileTreeView:open_selected_right()
  self:sync_meta()
  local line = self.buffer:get_selection(true)
  local entry, err = self:entry_for_line(line)
  if not entry then
    if err then core.error("File Tree: %s", err) end
    return false
  end

  local info = entry.type == "file" and project_files.info(entry.abs)
  if not (info and info.type == "file") then return false end

  local source = panes.pane_for_view(self)
  if not source then return false end
  local destination = panes.neighbor(source, "right")
  local view = core.open_file(entry.abs, {
    pane = destination or source,
    placement = destination and "current" or "split",
    direction = destination and nil or "right",
    focus = false,
    preserve_focus = true,
    reason = "filetree-open-right",
  })
  if view then
    core.log_quiet("File Tree opened selected file in right Pane: %s", entry.abs)
  end
  return view ~= nil
end

function FileTreeView:get_point_of_interest_at(line)
  local entry = self:entry_for_line(line)
  if not entry then return nil end
  local text = (self.buffer:get_utf8_line(line) or ""):gsub("\n$", "")
  return {
    kind = entry.type == "dir" and "directory" or "file",
    line = line,
    col = 1,
    line2 = line,
    col2 = math.max(2, #text + 1),
    text_bounds = true,
    activate = function(_, _, opts)
      if entry.type == "file" then
        local created = self:open_simple_created_file(opts)
        if created ~= nil then return created end
      end
      return self:open_item(opts)
    end,
  }
end

function FileTreeView:on_drop(drop)
  -- A drag from this File Tree back onto it does nothing, as in Explorer.
  local dragged = self.dragged_paths
  self.dragged_paths = nil
  if dragged and #drop.files > 0 then
    local own = {}
    for _, path in ipairs(dragged) do own[common.path_compare_key(path)] = true end
    local all_own = true
    for _, filename in ipairs(drop.files) do
      all_own = all_own and own[common.path_compare_key(common.normalize_path(filename))] or false
    end
    if all_own then return true end
  end
  if #drop.files == 0 then return false end
  local folders = {}
  for _, filename in ipairs(drop.files) do
    local path = common.normalize_path(filename)
    local info = project_files.info(path)
    if not (info and info.type == "dir") then return false end
    folders[#folders + 1] = path
  end
  for _, path in ipairs(folders) do
    command.perform("project_paths:add", path)
  end
  return true
end

function FileTreeView:change_directory(directory, opts)
  opts = opts or {}
  if self.has_possible_edits then
    core.warn("File Tree: apply or reload edits before changing the current directory")
    core.log_quiet("File Tree directory change blocked because the editable tree has unapplied edits")
    return false
  end

  directory = directory and common.normalize_path(directory)
  -- A path outside the Machine's roots names a folder of this PC, so a tree on the Machine stays in them.
  if directory and fs.on_machine(self.current_dir) and not fs.on_machine(directory) then
    core.log_quiet("File Tree directory change blocked: %s is outside the Project on the Machine", directory)
    return false
  end
  local info = directory and project_files.info(directory)
  if not (info and info.type == "dir") then return false end
  if common.path_equals(directory, self.current_dir) then return false end

  self.root_dir = directory
  self.current_dir = directory
  self.scroll.to.x, self.scroll.x = 0, 0
  self.scroll.to.y, self.scroll.y = 0, 0
  self:refresh(false, false)
  if opts.expand_path then self:restore_expanded_paths({ [opts.expand_path] = true }) end

  if opts.select_path then
    local _, _, snapshot = self:build_entries(false)
    local entry = snapshot.by_abs[path_key(opts.select_path)]
    if entry then
      self.buffer:set_selection(entry.line, 1)
      self:scroll_to_make_visible(entry.line, 1)
    end
  end

  local pane = panes.pane_for_view(self)
  if pane and pane.current_view == self then panes.record_location(pane) end
  core.log_quiet("File Tree changed current directory: %s", directory)
  return true
end

function FileTreeView:up_dir()
  local previous = self.current_dir
  local parent = parent_navigation_target(previous)
  if not parent then return false end
  return self:change_directory(parent, { expand_path = previous, select_path = previous })
end

function FileTreeView:enter_directory(entry)
  if not entry or entry.type ~= "dir" then return false end
  if entry.parent_directory then return self:up_dir() end
  return self:change_directory(entry.abs)
end

local function apply_plan_now(self, plan)
  local changed = false
  local project_paths_changed = false
  local selection_path_map = { __moves = {} }
  local selection_paths = self:capture_selection_paths()

  local ok_project_path_changes, project_path_changes = pcall(require, "plugins.project_paths")
  if ok_project_path_changes and project_path_changes then
    for _, op in ipairs(plan.project_path_label_updates or {}) do
      if project_path_changes.set_label(op.id, op.label) then
        core.log("File Tree: renamed Project Path label to %s", op.label)
        changed = true
        project_paths_changed = true
      else
        core.error("File Tree: failed to rename Project Path label: %s", tostring(op.label))
        return false
      end
    end
    for _, op in ipairs(plan.project_path_removals or {}) do
      if project_path_changes.remove(op.id) then
        core.log("File Tree: removed Project Path %s", op.label or op.path or op.id)
        changed = true
        project_paths_changed = true
      else
        core.error("File Tree: failed to remove Project Path: %s", tostring(op.label or op.path or op.id))
        return false
      end
    end
  elseif #(plan.project_path_label_updates or {}) > 0 or #(plan.project_path_removals or {}) > 0 then
    core.error("File Tree: Project Path editing is unavailable")
    return false
  end

  table.sort(plan.creates, function(a, b)
    if a.type ~= b.type then return a.type == "dir" end
    return path_depth(a.path) < path_depth(b.path)
  end)

  local function apply_create(op)
    local existing = file_ops.info(op.path)
    if existing then
      if op.type == "dir" and existing.type == "dir" then return true end
      core.error("File Tree: target already exists: %s", op.path)
      return false
    end
    local ok, err, path
    if op.type == "dir" then
      ok, err, path = file_ops.mkdirp(op.path)
      if not ok then core.error("File Tree: mkdir failed: %s: %s", path or op.path, err); return false end
    else
      local parent = parent_dir(op.path)
      if parent and not file_ops.info(parent) then
        ok, err, path = file_ops.mkdirp(parent)
        if not ok then core.error("File Tree: mkdir failed: %s: %s", path or parent, err); return false end
      end
      ok, err = file_ops.create(op.path)
      if not ok then core.error("File Tree: create failed: %s", err); return false end
    end
    core.log("File Tree: created %s", op.path)
    changed = true
    return true
  end

  -- Explicitly typed parent folders must exist before copy/move/create-file
  -- operations place children inside them.
  for _, op in ipairs(plan.creates) do
    if op.type == "dir" and not op.replaces_existing and not apply_create(op) then return end
  end


  local ordered_moves, move_order_err = ordered_moves_or_cycle(plan.moves)
  if not ordered_moves then
    core.error("File Tree: %s", move_order_err)
    return
  end
  for _, op in ipairs(ordered_moves) do
    if file_ops.info(op.to) then
      core.error("File Tree: target already exists: %s", op.to)
      return
    end
    if op.type == "dir" and common.path_belongs_to(op.to, op.from) then
      core.error("File Tree: cannot move a folder into itself: %s -> %s", op.from, op.to)
      return
    end
    local parent = parent_dir(op.to)
    if parent and not file_ops.info(parent) then
      local ok, err, path = file_ops.mkdirp(parent)
      if not ok then core.error("File Tree: mkdir failed: %s: %s", path or parent, err); return end
    end
    local ok, err = file_ops.move(op.from, op.to)
    if not ok then core.error("File Tree: move failed: %s", err); return end
    selection_path_map[path_key(op.from)] = op.to
    selection_path_map.__moves[#selection_path_map.__moves + 1] = { from = op.from, to = op.to }
    update_open_buffers_after_rename(op.from, op.to, op.type)
    require("core.bookmarks").move_path(op.from, op.to, op.type)
    core.log("File Tree: moved %s -> %s", op.from, op.to)
    changed = true
  end

  for _, op in ipairs(plan.creates) do
    if op.type == "dir" and not apply_create(op) then return end
  end

  table.sort(plan.copies, function(a, b) return path_depth(a.to) < path_depth(b.to) end)
  for _, op in ipairs(plan.copies) do
    if file_ops.info(op.to) then
      core.error("File Tree: target already exists: %s", op.to)
      return
    end
    local ok, err = file_ops.copy(op.apply_from or op.from, op.to)
    if not ok then
      core.error("File Tree: copy failed: %s%s", err,
        file_ops.info(op.to) and ("; incomplete copy remains at " .. op.to) or "")
      return
    end
    core.log("File Tree: copied %s -> %s", op.from, op.to)
    changed = true
  end

  for _, op in ipairs(plan.creates) do
    if op.type ~= "dir" and not apply_create(op) then return end
  end

  table.sort(plan.trashes, function(a, b) return #a.abs > #b.abs end)
  local trash_list = {}
  for _, op in ipairs(plan.trashes) do
    -- A Machine that does not answer does not tell that the path is gone.
    local info, err = file_ops.info(op.abs)
    if err then core.error("File Tree: trash/delete failed: %s", err); return end
    if info then trash_list[#trash_list + 1] = op.abs end
  end
  if #trash_list > 0 then
    local ok, err = file_ops.delete(trash_list, file_ops.trashes(filetree_config.delete_to_trash))
    if not ok then core.error("File Tree: trash/delete failed: %s", err); return end
    for _, path in ipairs(trash_list) do
      core.log("File Tree: %s %s", file_ops.trashes(filetree_config.delete_to_trash) and "trashed" or "deleted", path)
    end
    changed = true
  end

  local reveal_paths = {}
  for _, op in ipairs(plan.moves) do reveal_paths[#reveal_paths + 1] = op.to end
  for _, op in ipairs(plan.copies) do reveal_paths[#reveal_paths + 1] = op.to end
  for _, op in ipairs(plan.creates) do reveal_paths[#reveal_paths + 1] = op.path end
  if fs.on_machine(self.root_dir) then
    -- The Machine's change notices come later. The tree lists the changed folders again now.
    local folders = {}
    for _, path in ipairs(reveal_paths) do folders[#folders + 1] = parent_dir(path) end
    for _, op in ipairs(plan.moves) do folders[#folders + 1] = parent_dir(op.from) end
    for _, path in ipairs(trash_list) do folders[#folders + 1] = parent_dir(path) end
    machine_folders.reload(folders)
  end
  self:refresh_preserving_selection_paths(true, reveal_paths, selection_path_map, selection_paths)
  if changed then core.log("File Tree: applied edits") else core.log("File Tree: nothing to apply") end
  return changed
end

---Applies the plan's changes to the disk, then lists the tree again. `on_done(changed)` runs after it.
---Machine and Recycle Bin changes run in the background, so the result is nil; otherwise it is `changed`.
---The tree takes no edits and no second apply until the changes end, because the list that follows replaces its text.
function FileTreeView:apply_plan(plan, on_done)
  if self.applying then
    core.warn("File Tree: the earlier changes are still running")
    return nil
  end
  local changed
  self.applying = true
  self:add_edit_guard("filetree-apply", function() return false, "File Tree: the changes are still running" end)
  file_ops.run(self.root_dir, function()
    local ok, result = pcall(apply_plan_now, self, plan)
    self.applying = nil
    self:remove_edit_guard("filetree-apply")
    if not ok then error(result, 0) end
    changed = result or false
    if on_done then on_done(changed) end
  end, #plan.trashes > 0 and file_ops.trashes(filetree_config.delete_to_trash))
  return changed
end

function FileTreeView:operation_lines(plan)
  local rows = {}
  local function add_row(verb, type, from, to)
    rows[#rows + 1] = { verb = verb, type = type, from = from, to = to }
  end

  for _, op in ipairs(plan.creates) do
    if op.type == "dir" and not op.replaces_existing then
      add_row("CREATE", op.type, op_path(op.path))
    end
  end
  local ordered_moves = ordered_moves_or_cycle(plan.moves) or plan.moves
  for _, op in ipairs(ordered_moves) do
    add_row(is_rename_op(op) and "RENAME" or "MOVE", op.type, op_path(op.from), op_path(op.to))
  end
  for _, op in ipairs(plan.creates) do
    if op.type == "dir" and op.replaces_existing then
      add_row("CREATE", op.type, op_path(op.path))
    end
  end
  for _, op in ipairs(plan.copies) do
    add_row("COPY", op.type, op_path(op.from), op_path(op.to))
  end
  for _, op in ipairs(plan.creates) do
    if op.type ~= "dir" then
      add_row("CREATE", op.type, op_path(op.path))
    end
  end
  for _, op in ipairs(plan.trashes) do
    add_row("DELETE", op.type, op_path(op.abs))
  end
  for _, op in ipairs(plan.project_path_label_updates or {}) do
    add_row("RENAME", "project", tostring(op.label))
  end
  for _, op in ipairs(plan.project_path_removals or {}) do
    add_row("REMOVE", "project", tostring(op.label or op.path or op.id))
  end

  local verb_w, type_w, from_w = 0, 0, 0
  for _, row in ipairs(rows) do
    verb_w = math.max(verb_w, #row.verb)
    type_w = math.max(type_w, #row.type)
    if row.to then from_w = math.max(from_w, #row.from) end
  end

  local lines = {}
  -- string.format cannot pad wider than 99 characters, and paths are often longer.
  local function pad(text, width) return text .. string.rep(" ", width - #text) end
  for _, row in ipairs(rows) do
    local head = pad(row.verb, verb_w) .. "  " .. pad(row.type, type_w) .. "  "
    lines[#lines + 1] = row.to and (head .. pad(row.from, from_w) .. "  ->  " .. row.to) or (head .. row.from)
  end
  return lines
end

function FileTreeView:operation_count(plan)
  return #plan.creates + #plan.copies + #plan.moves + #plan.trashes
    + #(plan.project_path_label_updates or {}) + #(plan.project_path_removals or {})
end

function FileTreeView:operation_summary(plan)
  local trash_label = file_ops.trashes(filetree_config.delete_to_trash) and "Trash" or "Delete"
  return string.format(
    "Create: %d   Copy: %d   Move: %d   %s: %d",
    #plan.creates, #plan.copies, #plan.moves, trash_label, #plan.trashes
  )
end

local operation_colors = {
  CREATE = style.filetree_operation_create,
  COPY = style.filetree_operation_copy,
  MOVE = style.filetree_operation_move,
  RENAME = style.filetree_operation_rename,
  DELETE = style.filetree_operation_delete,
}

local function filetree_operation_message(lines)
  if #lines == 0 then
    return "File Tree has no filesystem operations to apply."
  end

  local message = {
    filetree_styled_nag_message = true,
    lines = {
      { { text = "File Tree will perform these filesystem operations:" } },
      {},
    }
  }

  for _, line in ipairs(lines) do
    local verb, rest = line:match("^(%S+)(.*)$")
    message.lines[#message.lines + 1] = {
      { text = verb or line, font = style.code_font, color = operation_colors[verb] or style.card_text },
      { text = rest or "", font = style.code_font, color = style.card_text },
    }
  end
  return message
end

function FileTreeView:confirm_apply_plan(plan, on_cancel)
  local lines = self:operation_lines(plan)
  local message = filetree_operation_message(lines)

  core.nag_view:show("Apply File Tree Operations", message, {
    { text = "Apply", default_yes = true },
    { text = "Cancel", default_no = true },
  }, function(item)
    if item.text == "Apply" then self:apply_plan(plan) elseif on_cancel then on_cancel() end
  end)
end

function FileTreeView:resolve_ambiguity(ambiguity)
  local lines = {
    string.format("%s '%s' could be a new empty item or a moved item.", ambiguity.type, op_path(ambiguity.path)),
    "",
    "Choose how to interpret this row:",
    "",
  }
  for i, candidate in ipairs(ambiguity.candidates or {}) do
    lines[#lines + 1] = string.format("%d. MOVE from %s", i, op_path(candidate.abs))
  end
  lines[#lines + 1] = string.format("%d. CREATE new empty %s", #(ambiguity.candidates or {}) + 1, ambiguity.type)

  local options = {}
  for i in ipairs(ambiguity.candidates or {}) do
    options[#options + 1] = {
      text = "Move " .. i,
      candidate_index = i,
      default_yes = #(ambiguity.candidates or {}) == 1,
    }
  end
  options[#options + 1] = { text = "Create", create = true }
  options[#options + 1] = { text = "Cancel", cancel = true, default_no = true }

  local function set_ambiguity_meta(meta)
    if ambiguity.draft and ambiguity.draft_index then
      ambiguity.draft.meta = ambiguity.draft.meta or {}
      ambiguity.draft.meta[ambiguity.draft_index] = meta
    else
      self.line_meta[ambiguity.line] = meta
    end
  end

  core.nag_view:show("Resolve File Tree Ambiguity", table.concat(lines, "\n"), options, function(item)
    local candidates = ambiguity.candidates or {}
    if item.candidate_index then
      local candidate = candidates[item.candidate_index]
      set_ambiguity_meta({
        original_abs = candidate.abs,
        original_type = candidate.type,
        expanded = false,
      })
      self:snapshot_lines()
      self.status_cache = nil
      core.add_thread(function() self:apply_edits() end)
    elseif item.create then
      set_ambiguity_meta({ force_create = true })
      self:snapshot_lines()
      self.status_cache = nil
      core.add_thread(function() self:apply_edits() end)
    end
  end)
end

function FileTreeView:show_plan_errors(message, reasons, ambiguities)
  if ambiguities and #ambiguities > 0 then
    self:resolve_ambiguity(ambiguities[1])
    return
  end

  local text = "File Tree cannot apply these edits."
  if message then text = text .. "\n\n" .. message end
  if reasons and #reasons > 0 then
    text = text .. "\n\n" .. table.concat(reasons, "\n")
  end
  core.nag_view:show("File Tree Invalid Operations", text, {
    { text = "OK", default_yes = true, default_no = true },
  })
end

---Applies the edited rows after a confirmation. `opts.on_cancel` runs when the user cancels it.
function FileTreeView:apply_edits(opts)
  opts = opts or {}
  self:sync_meta()
  local plan, err, status, reasons, ambiguities = self:plan_changes()
  if not plan then
    local _, _, snapshot = self:build_entries(false)
    self.status_cache, self.status_cache_snapshot = status, snapshot
    core.redraw = true
    core.log_quiet("File Tree validation rejected edits: reasons=%d", #(reasons or {}))
    self:show_plan_errors(err, reasons, ambiguities)
    return
  end

  if self:operation_count(plan) == 0 then
    self.buffer:clean()
    self.has_possible_edits = false
    self.status_cache = nil
    core.log("File Tree: nothing to apply")
    return
  end

  core.log_quiet("File Tree validated edits: operations=%d", self:operation_count(plan))
  self:confirm_apply_plan(plan, opts.on_cancel)
end

-- The selected entry that a menu command can rename or delete: an existing file or folder, not a Project Path.
function FileTreeView:selected_existing_entry()
  local line = self.buffer:get_selection(true)
  local entry = self:entry_for_line(line)
  local meta = entry and entry.meta
  if not (entry and entry.original_abs) or (type(meta) == "table" and meta.project_path_root) then return nil end
  return entry
end

-- Menu commands edit a tree without pending edits, then apply it. A cancelled confirmation reads the tree again.
function FileTreeView:apply_menu_edit(reason, edit)
  edit()
  self:apply_edits({
    on_cancel = function()
      core.log_quiet("File Tree %s cancelled", reason)
      self:refresh_preserving_selection_paths(true)
    end,
  })
end

---Asks for a new name for the selected entry, then renames it after the usual confirmation.
function FileTreeView:rename_selected()
  local entry = self:selected_existing_entry()
  if not entry then return false end
  local old_abs, old_name = entry.original_abs, common.basename(entry.original_abs)
  core.global_prompt_bar:enter("Rename", {
    text = old_name,
    select_text = true,
    submit = function(text)
      local name = trim(text)
      if name == "" or name == old_name or self.has_possible_edits then return end
      local _, _, snapshot = self:build_entries(false)
      for line, current in pairs(snapshot.by_line) do
        if current.original_abs == old_abs then
          local parsed = self:parse_line(line)
          local name_end = parsed.name_col + #strip_dir_suffix(trim(line_text(self.buffer.lines[line])))
          self:apply_menu_edit("rename", function()
            self.buffer:apply_edits({
              { line1 = line, col1 = parsed.name_col, line2 = line, col2 = name_end, text = name },
            }, { type = "insert" })
          end)
          return
        end
      end
    end,
  })
  return true
end

---Deletes the selected entries after the usual confirmation. A folder goes with its shown contents.
function FileTreeView:delete_selected()
  local ranges = {}
  for _, slot in ipairs(self:selected_covered_line_slots()) do
    for line = slot.first, slot.last do
      local entry = self:entry_for_line(line)
      if entry and entry.original_abs then
        local last = line
        if entry.type == "dir" then
          local _, descendant_last = self:descendant_range(line, entry.level)
          last = math.max(line, descendant_last)
        end
        ranges[#ranges + 1] = { first = line, last = last }
      end
    end
  end
  if #ranges == 0 then return false end
  ranges = merge_line_ranges(ranges)
  self:apply_menu_edit("delete", function()
    for i = #ranges, 1, -1 do self:remove_line_range(ranges[i].first, ranges[i].last) end
  end)
  return true
end

function FileTreeView:add_file_commit_items(items)
  local slots = merge_line_ranges(self:selected_covered_line_slots())
  local _, errors, snapshot = self:build_entries(false)
  local paths = {}
  for _, slot in ipairs(slots) do
    for line = slot.first, slot.last do
      local entry = snapshot.by_line[line]
      if errors[line] or not entry or entry.type ~= "file" then return items end
      paths[#paths + 1] = entry.abs
    end
  end
  return require("plugins.git_view").add_file_commit_items(items, paths)
end

-- The place of a row's name on the screen, below which its Context Menu opens.
function FileTreeView:row_anchor(line)
  local text = line_text(self.buffer.lines[line])
  local x, y = self:get_line_screen_position(line, #text:match("^%s*") + 1)
  return { x = x, y = y, w = math.max(0, self:get_line_screen_position(line, #text + 1) - x), h = self:get_line_height() }
end

---The Context Menu of the File Tree. A right-click on a row outside the selection selects that row.
function FileTreeView:context_menu(x, y)
  local line = x and y and self:entry_row_at_point(x, y)
  if line then
    local selected = false
    for _, slot in ipairs(self:selected_covered_line_slots()) do
      selected = selected or (line >= slot.first and line <= slot.last)
    end
    if not selected then self.buffer:set_selection(line, 1, line, #line_text(self.buffer.lines[line])) end
  end
  -- From the keyboard, the menu belongs to the caret's row. On empty space, it belongs to no row.
  local row = line or not x and self.buffer:get_selection(true)
  local icons = require("core.context_menu").icons
  local entry = self:selected_existing_entry()
  return self:add_file_commit_items({
    { label = "Open", icon = icons.open, command = "filetree:open_selected" },
    { label = "Open as Table", icon = icons.table, command = "tabular_data:open_file",
      args = { entry and entry.type == "file" and entry.original_abs or nil } },
    { label = "Open to the Right", icon = icons.split_right, command = "filetree:open_selected_right" },
    { label = "Open with OS Default App", icon = icons.open, command = "editor:open_file_in_associated_program" },
    "-",
    { label = "New File…", icon = icons.new_file, command = "editor:new_file_with_path" },
    { label = "New Folder…", icon = icons.new_folder, command = "editor:new_folder_with_path" },
    "-",
    { label = "Cut", icon = icons.cut, command = "core:cut" },
    { label = "Copy", icon = icons.copy, command = "core:copy" },
    { label = "Paste", icon = icons.paste, command = "core:paste" },
    { label = "Rename…", icon = icons.rename, command = "filetree:rename_selected" },
    { label = "Delete", icon = icons.delete, command = "filetree:delete_selected" },
    "-",
    { label = "Copy Path", icon = icons.path, command = "editor:copy_absolute_filepath" },
    { label = "Copy Relative Path", icon = icons.path, command = "editor:copy_relative_filepath" },
    { label = "Reveal in Explorer", icon = icons.reveal, command = "editor:reveal_active_file_in_explorer" },
    { label = "Open Terminal Here", icon = icons.terminal, command = "terminal:open_at_current_path" },
    { label = "Add to Project Paths", icon = icons.new_folder, command = "filetree:add_to_project_paths" },
    "-",
    { label = "Sort", icon = icons.sort, items = {
      { label = "By Name", command = "filetree:sort_by_name" },
      { label = "By Date Modified", command = "filetree:sort_by_date_modified" },
    } },
  }), row and self:row_anchor(row)
end

function FileTreeView:context_menu_point()
  local line = self.buffer:get_selection(true)
  local x, y = self:get_line_screen_position(line, 1)
  return x, y + self:get_line_height()
end

FileTreeView._module_name = "plugins.filetree"
local M = { View = FileTreeView, from_state = FileTreeView.from_state }

local function active_filetree()
  local owner = panes.owner_for_view(core.active_view) or core.active_view
  return owner and owner.extends and owner:extends(FileTreeView) and owner or nil
end

local function wrap_buffer_command(name, filetree_handler)
  local base = command.map[name]
  command.add(function(...)
    local view = active_filetree()
    if view then return true, "filetree", view end
    if not base then return false end
    local result = { base.predicate(...) }
    if table.remove(result, 1) then
      if #result > 0 then
        return true, "base", table.unpack(result)
      end
      return true, "base", ...
    end
    return false
  end, {
    [name] = function(mode, view, ...)
      if mode == "filetree" then
        if filetree_handler(view, ...) then return end
      else
        core.filetree_clipboard = nil
      end
      if base then base.perform(view, ...) end
    end
  })
end

wrap_buffer_command("core:copy", function(v)
  return v:copy_or_cut_lines(false)
end)
wrap_buffer_command("core:cut", function(v)
  return v:copy_or_cut_lines(true)
end)
wrap_buffer_command("core:paste", function(v)
  return v:paste_lines_with_metadata()
end)

local function find_entry(view, filename)
  if not filename then return nil end
  local _, _, snapshot = view:build_entries(false)
  return snapshot.by_abs[path_key(filename)]
end

local function focus_entry(view, entry, filename)
  local text = line_text(view.buffer.lines[entry.line])
  local name = common.basename(filename)
  local start_col = text:find(name, 1, true) or 1
  view.buffer:set_selection(entry.line, start_col, entry.line, start_col + #name)
  view:scroll_to_make_visible(entry.line, start_col)

  -- Bias horizontal scroll toward the start. Only scroll right if the
  -- selected filename would be completely off-screen.
  local x1 = view:get_col_x_offset(entry.line, start_col)
  local x2 = view:get_col_x_offset(entry.line, start_col + #name)
  local visible_left = view.scroll.to.x
  local visible_right = visible_left + view.size.x - view:get_gutter_width()
  if x2 < visible_left or x1 > visible_right then
    view.scroll.to.x = math.max(0, x1 - style.padding.x)
    view.scroll.x = view.scroll.to.x
  else
    view.scroll.to.x = 0
    view.scroll.x = 0
  end

  return true
end

local function focus_path(view, filename)
  filename = filename and common.normalize_path(filename)
  local root = core.root_project and core.root_project()
  local resolved = filename and project_paths.resolve(filename)
  local in_root = filename and in_project(filename, view.root_dir)
  local in_project_section = filename and root and common.path_equals(view.root_dir, root.path)
    and resolved and resolved.entry.role ~= "root"
  if not filename or not (in_root or in_project_section) then return false end

  local refreshed = false
  if in_root and not in_project(filename, view.current_dir) then
    view.current_dir = view.root_dir
  end
  if view.rendered_dir ~= view.current_dir and not common.path_equals(view.rendered_dir, view.current_dir) then
    view:refresh(false, true, { filename })
    refreshed = true
  else
    local expanded = {}
    view:add_reveal_paths(expanded, { filename })
    view:restore_expanded_paths(expanded)
  end

  local entry = find_entry(view, filename)
  if not entry and not refreshed then
    view:refresh(false, true, { filename })
    entry = find_entry(view, filename)
  end
  if entry then return focus_entry(view, entry, filename) end
  return false
end

local function target_state(target, source_view)
  local root = core.root_project and core.root_project()
  local root_path = root and root.path
  if target == nil or target == "" then return root_path, nil end
  local path = file_context.resolve_path(target, source_view)
  local info = path and project_files.info(path)
  if not info then return nil, nil, "File Tree target does not exist" end
  if info.type == "dir" then return path, nil end
  if info.type == "file" then return common.dirname(path), path end
  return nil, nil, "File Tree target is not a file or directory"
end

-- Selects the path and expands it when it is a folder.
local function reveal_target(view, path)
  if not path or not focus_path(view, path) then return end
  local info = project_files.info(path)
  if info and info.type == "dir" then view:restore_expanded_paths({ [path] = true }) end
end

function M.new(target, opts)
  opts = opts or {}
  local root, selected, err = target_state(target, opts.source_view)
  if not root then return nil, err end
  local view = FileTreeView { root = root, select_path = selected }
  if selected then focus_path(view, selected) end
  return view
end

function M.open(target, opts)
  opts = opts or {}
  local root, selected, err = target_state(target, opts.source_view)
  if not root then return nil, err end
  return panes.place(function()
    local view = FileTreeView { root = root, select_path = selected }
    if selected then focus_path(view, selected) end
    return view
  end, opts)
end

function M.instances()
  local result, seen = {}, {}
  for _, pane in ipairs(panes.ordered()) do
    for _, candidate in ipairs(panes.views(pane)) do
      if candidate.extends and candidate:extends(FileTreeView) and not seen[candidate] then
        seen[candidate] = true
        result[#result + 1] = candidate
      end
    end
  end
  return result
end

function M:refresh_preserving_selection_paths(...)
  for _, view in ipairs(M.instances()) do view:refresh_preserving_selection_paths(...) end
end

local function command_context()
  local context = command.get_invocation_context() or {}
  local pane = panes.find(context.source_pane or panes.active())
  local source_view = context.source_view or (pane and pane.current_view)
  return context, pane, source_view
end

-- A path in the Project Paths opens the Project's tree at that path. Other paths open their own tree.
local function open_root_in_context(target, context, pane, source_view)
  local root, selected, err = target_state(target, source_view)
  if not root then return nil, err end
  local project = core.root_project and core.root_project()
  local path = selected or root
  if project and project_paths.resolve(path) then
    root, selected = project.path, not common.path_equals(path, project.path) and path or nil
  end
  local placement = context.placement or "current"
  if placement == "current" then
    for _, candidate in ipairs(pane and panes.views(pane) or {}) do
      if candidate.extends and candidate:extends(FileTreeView)
          and common.path_equals(candidate.root_dir, root)
          and pane.current_view:can_open_view(candidate) then
        reveal_target(candidate, selected)
        panes.present(candidate, { pane = pane, focus = true })
        return candidate
      end
    end
  end
  local view, err = M.open(root, {
    pane = pane,
    placement = placement,
    direction = context.direction,
    focus = true,
    source_view = source_view,
    reason = context.reason or "filetree-command-open-root",
  })
  if view then reveal_target(view, selected) end
  return view, err
end

local function reveal_path_in_context(target, context, pane, source_view)
  local path = file_context.resolve_path(target, source_view)
  if not path or not project_files.info(path) then return nil, "File Tree target does not exist" end
  if (context.placement or "current") == "current" then
    for _, candidate in ipairs(pane and panes.views(pane) or {}) do
      if candidate.extends and candidate:extends(FileTreeView)
          and pane.current_view:can_open_view(candidate) and focus_path(candidate, path) then
        panes.present(candidate, { pane = pane, focus = true })
        return candidate
      end
    end
  end
  return M.open(path, {
    pane = pane,
    placement = context.placement or "current",
    direction = context.direction,
    focus = true,
    source_view = source_view,
    reason = "filetree-command-reveal-path",
  })
end

local function open_path_in_context(target, context, pane, source_view)
  local path = file_context.resolve_path(target, source_view)
  local info = path and project_files.info(path)
  if not info then return nil, "File Tree target does not exist" end
  if info.type == "dir" or project_paths.resolve(path) then
    return open_root_in_context(path, context, pane, source_view)
  end
  return reveal_path_in_context(path, context, pane, source_view)
end

-- Opens a File Tree at a path that the user chose, with the same rules as the File Tree commands.
-- `context.source_pane` names the Pane that gets the tree. Without it, the active Pane gets it.
function M.open_path(path, context)
  context = context or {}
  local pane = context.source_pane and panes.find(context.source_pane)
  return open_path_in_context(path, context, pane, pane and pane.current_view)
end

command.add(nil, {
  ["filetree:open_at_project_root"] = command.palette(function()
    local context, pane, source_view = command_context()
    return open_root_in_context(context.directory, context, pane, source_view) ~= nil
  end, {
    keywords = { "files", "folders", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  ["filetree:open_at_choose_path"] = command.palette(function(path)
    local context, pane, source_view = command_context()
    if path then
      local view, err = open_path_in_context(path, context, pane, source_view)
      if not view and err then core.error("Could not open File Tree: %s", err) end
      return view ~= nil
    end
    require("plugins.file_picker").open {
      select = "any",
      source_pane = pane,
      source_view = source_view,
      submit = function(selected, selection_context)
        local view, err = open_path_in_context(selected, selection_context, pane, source_view)
        if not view and err then core.error("Could not open File Tree: %s", err) end
      end,
    }
    return true
  end, {
    keywords = { "files", "folders", "external", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  ["filetree:open_at_current_path"] = command.palette(function(target_path)
    local context, pane, source_view = command_context()
    if context.project_row and type(target_path) ~= "string" then
      return open_root_in_context(nil, context, pane, source_view) ~= nil
    end
    local path = type(target_path) == "string" and file_context.resolve_path(target_path, source_view)
      or file_context.view_context_path(source_view)
      or file_context.source_directory(source_view)
    return path and open_path_in_context(path, context, pane, source_view) ~= nil
  end, {
    keywords = { "reveal", "locate", "current", "files", "folders", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  ["filetree:sync_path"] = function(path, source_view)
    local view = source_view and source_view.extends and source_view:extends(FileTreeView)
      and source_view or active_filetree()
    if view then view:sync_path(path, "command") end
  end,
  ["filetree:sort_by_name"] = command.palette(function()
    local view = active_filetree()
    if view then view:set_sort_mode("name") end
  end),
  ["filetree:sort_by_date_modified"] = command.palette(function()
    local view = active_filetree()
    if view then view:set_sort_mode("modified") end
  end),
})

command.add(function()
  local view = active_filetree()
  return view ~= nil, view
end, {
  ["filetree:reload"] = command.palette(function(view)
    view:refresh_preserving_selection_paths(true)
    view:schedule_git_status_refresh("manual-refresh")
  end),
  ["filetree:apply_changes"] = command.palette(function(view) view:apply_edits() end),
  ["filetree:open_selected"] = function(view) view:open_item() end,
  ["filetree:open_selected_right"] = function(view) return view:open_selected_right() end,
  ["filetree:up_dir"] = function(view) view:up_dir() end,
  ["filetree:project_root"] = function(view)
    view.current_dir = view.root_dir
    view:refresh(false, false)
  end,
  ["filetree:select_all"] = function(view)
    view.buffer:set_selection(1, 1, #view.buffer.lines, #view.buffer.lines[#view.buffer.lines])
  end,
})

-- Rename and Delete act on existing entries in a tree without pending edits. Edited rows apply with Save instead.
command.add(function()
  local view = active_filetree()
  if not view or view.has_possible_edits or not view:selected_existing_entry() then return false end
  return true, view
end, {
  ["filetree:rename_selected"] = command.palette(function(view) view:rename_selected() end),
  ["filetree:delete_selected"] = command.palette(function(view) view:delete_selected() end),
})

command.add(function()
  local view = active_filetree()
  if not view then return false end
  local entry = view:entry_for_line(view.buffer:get_selection(true))
  return entry and entry.type == "dir", view, entry
end, {
  ["filetree:enter_selected"] = command.palette(function(view, entry)
    return view:enter_directory(entry)
  end),
  ["filetree:add_to_project_paths"] = command.palette(function(_, entry)
    return command.perform("project_paths:add", entry.abs)
  end),
})

keymap.add {
  ["ctrl+\\"] = "filetree:open_at_current_path",
  -- SDL reports the physical Spanish Ñ key as the US semicolon key.
  ["ctrl+;"] = "filetree:open_at_current_path",
  ["ctrl+s"] = "filetree:apply_changes",
  ["f5"] = "filetree:reload",
  ["alt+shift+r"] = "filetree:open_selected_right",
}

return M
