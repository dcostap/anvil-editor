-- mod-version:3
-- Project Git View shell with permanent Log tab.

local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local file_context = require "core.file_context"
local keymap = require "core.keymap"
local MouseRouter = require "core.mouse_router"
local style = require "core.style"
local Buffer = require "core.buffer"
local ImageComparisonView = require "core.imagecomparisonview"
local ImageView = require "core.imageview"
local TextView = require "core.textview"
local RowTextView = require "core.rowtextview"
local View = require "core.view"
local view_icons = require "core.view_icons"
local GitModel = require "plugins.git.model"
local git_graph = require "plugins.git.graph"
local git_details = require "plugins.git.details"
local path_tree = require "plugins.path_tree"
local panes = require "core.panes"
local popup = require "core.popup"
local tab_text = require "core.tab"

local GitView = View:extend()
local FILE_DIFF_LOADING_DELAY = 1
GitView.view_icon = view_icons.register("git", view_icons.file(".gitignore"))

local function reject_read_only_edit()
  return false
end

local function make_pane_buffer(name)
  local buffer = Buffer(nil, nil, true)
  buffer.git_view_pane_read_only = true
  buffer.git_view_pane_name = name
  buffer.apply_edits = reject_read_only_edit
  buffer.text_input = reject_read_only_edit
  buffer.ime_text_editing = reject_read_only_edit
  buffer.insert = reject_read_only_edit
  buffer.remove = reject_read_only_edit
  buffer.replace = reject_read_only_edit
  buffer.replace_cursor = reject_read_only_edit
  buffer.save = reject_read_only_edit
  buffer.is_dirty = function() return false end
  buffer.get_name = function(self) return self.git_view_pane_name or "Git Pane" end
  return buffer
end

local function set_buffer_lines(view, lines)
  local buffer = view.buffer
  local text = table.concat(lines or {}, "\n")
  if text ~= "" then text = text .. "\n" end
  if buffer.git_view_pane_text == text then return end
  local selection = view.row_selection_mode ~= nil and view:get_selection_state()
  local old_line_count = #buffer.lines
  buffer.git_view_pane_text = text
  buffer.lines = {}
  if text == "" then
    buffer.lines[1] = "\n"
  else
    for line in text:gmatch("[^\n]*\n") do buffer.lines[#buffer.lines + 1] = line end
  end
  if view.invalidate_path_tree_buffer then
    view:invalidate_path_tree_buffer(old_line_count)
  else
    if buffer.highlighter then buffer.highlighter:soft_reset() end
    buffer:clear_cache(1, math.max(old_line_count, #buffer.lines))
    buffer.text_revision = (buffer.text_revision or 0) + 1
    buffer:sanitize_selection()
    view:invalidate_line_render("git-pane-buffer")
    view:invalidate_visual_metrics("git-pane-buffer")
  end
  buffer:clear_undo_redo()
  buffer:clean()
  local current_line = buffer:get_selection()
  local line = math.max(1, math.min(#buffer.lines, current_line or 1))
  if selection then view:set_selection_state(selection)
  else buffer:set_selection(line, 1, line, 1) end
  if view.row_selection_mode then view:normalize_row_selection(true) end
  if view.scroll_to_make_visible then view:scroll_to_make_visible(line, 1, true) end
end

local function draw_segments(view, x, y, segments)
  local default_font = view:get_font()
  local tx = x
  for index = 1, #(segments or {}) do
    local segment = segments[index]
    local font = segment.font or default_font
    local ty = y + (view:get_line_height() - font:get_height()) / 2
    local text = segment.text or ""
    if text ~= "" and not text:find("%S") then
      tx = tx + font:get_width(text, { tab_offset = tx - x })
    else
      tx = renderer.draw_text(font, text, tx, ty, segment.color or style.text, {
        tab_offset = tx - x,
      })
    end
  end
  return view:get_line_height()
end

local function ref_color(kind)
  if kind == "head" then return style.git_ref_head or style.good end
  if kind == "tag" then return style.git_ref_tag or style.warn end
  if kind == "remote" then return style.git_ref_remote or style.accent end
  return style.git_ref_branch or style.accent
end

local function build_commit_packet(view, render_line)
  if not (renderer.display_packet and renderer.display_packet.new) then return nil end
  local builder = renderer.display_packet.new()
  local default_font = view:get_font()
  local line_height = view:get_line_height()
  local _, tab_size = view.buffer:get_indent_info()
  local tx = 0
  for index = 1, #(render_line.fragments or {}) do
    local segment = render_line.fragments[index]
    local font = segment.font or default_font
    local text = segment.text or ""
    if text ~= "" and not text:find("%S") then
      tx = tx + font:get_width(text, { tab_offset = tx })
    else
      tx = builder:add_text(
        0, 1, font, text, tx,
        (line_height - font:get_height()) / 2,
        segment.color or style.text, nil, tab_size or 2
      )
    end
  end
  return builder:seal(), line_height, default_font
end

-- Ref labels sit on tinted pills. The wider gaps around each label hold the pill's padding.
local function ref_pills(view, render_line)
  local default_font, line_height = view:get_font(), view:get_line_height()
  local pills = render_line.__git_ref_pills
  if pills and pills.font == default_font and pills.line_height == line_height
      and pills.theme == core.color_theme_generation then
    return pills
  end
  pills = { font = default_font, line_height = line_height, theme = core.color_theme_generation }
  local padding = 4 * SCALE
  local tx = 0
  for _, segment in ipairs(render_line.fragments or {}) do
    local font = segment.font or default_font
    local width = font:get_width(segment.text or "", { tab_offset = tx })
    if segment.ref_kind then
      local h = font:get_height() + 4 * SCALE
      local color = ref_color(segment.ref_kind)
      pills[#pills + 1] = {
        x = tx - padding, y = math.floor((line_height - h) / 2), w = width + padding * 2, h = h,
        fill = { color[1], color[2], color[3], math.floor((color[4] or 255) * 0.14) },
      }
    end
    tx = tx + width
  end
  render_line.__git_ref_pills = pills
  return pills
end

local function draw_ref_pills(view, render_line, x, y)
  for _, pill in ipairs(ref_pills(view, render_line)) do
    renderer.draw_rounded_rect(x + pill.x, y + pill.y, pill.w, pill.h, pill.h / 2, pill.fill)
  end
end

local function draw_commit_segments(view, render_line, x, y, rebuilding)
  local line_height = view:get_line_height()
  local cached = render_line.__git_commit_packet
  if not cached or cached.line_height ~= line_height
  or cached.default_font ~= view:get_font() then
    if cached and cached.packet then cached.packet:release() end
    render_line.__git_commit_packet = nil
    local ok, packet, height, font = pcall(build_commit_packet, view, render_line)
    if not ok or not packet then
      return draw_segments(view, x, y, render_line.fragments)
    end
    cached = { packet = packet, line_height = height, default_font = font }
    render_line.__git_commit_packet = cached
  end
  local ok, reason = cached.packet:draw(x, y, 0, 1, 1)
  if ok then return line_height end
  if reason == "stale_font" then
    cached.packet:release()
    render_line.__git_commit_packet = nil
    if not rebuilding then
      return draw_commit_segments(view, render_line, x, y, true)
    end
  end
  if reason == "frame_failed" then
    core.redraw = true
    return line_height
  end
  return draw_segments(view, x, y, render_line.fragments)
end

local function ref_text(ref)
  local marker = (ref.kind == "tag" or ref.kind == "remote") and "◇ " or "● "
  return marker .. tostring(ref.label or "")
end

-- A commit row shows its short hash, its ref labels and its subject. Ref labels have wider gaps, which hold their pills.
local function commit_row_parts(commit)
  local parts = {}
  local hash = commit.short_hash or commit.hash or ""
  if hash ~= "" then parts[#parts + 1] = { text = hash, role = "hash" } end
  for _, ref in ipairs(commit.ref_labels or {}) do
    if ref.label and ref.label ~= "" then parts[#parts + 1] = { text = ref_text(ref), role = "ref", kind = ref.kind } end
  end
  local subject = commit.subject or ""
  if subject ~= "" then parts[#parts + 1] = { text = subject, role = "subject" } end
  return parts
end

local function part_separator(previous, part)
  if previous.role == "ref" and part.role == "ref" then return "    " end
  if previous.role == "ref" or part.role == "ref" then return "   " end
  return "  "
end

local COMMIT_LINE_RENDER_PROVIDER = {
  line_generation = function(_, view, line)
    return view.git_commit_line_meta and view.git_commit_line_meta[line]
  end,
  render_line = function(_, view, line)
    local meta = view.git_commit_line_meta and view.git_commit_line_meta[line]
    if not (meta and meta.role == "commit") then return nil end
    local fragments = {}
    local col = 1
    local previous
    for _, part in ipairs(commit_row_parts(meta)) do
      if previous then
        local separator = part_separator(previous, part)
        fragments[#fragments + 1] = {
          source_col1 = col, source_col2 = col + #separator,
          text = separator, color = style.dim,
        }
        col = col + #separator
      end
      local fragment = { source_col1 = col, source_col2 = col + #part.text, text = part.text }
      if part.role == "hash" then
        fragment.color, fragment.font = style.accent, style.code_font
      elseif part.role == "ref" then
        fragment.color, fragment.font = ref_color(part.kind), style.get_small_font(view:get_font())
        fragment.ref_kind = part.kind
      else
        fragment.color = style.text
      end
      fragments[#fragments + 1] = fragment
      col = col + #part.text
      previous = part
    end
    return { fragments = fragments }
  end,
}

local MAX_GRAPH_LANES = 16

local function graph_lane_x(x, lane, phase)
  local spacing = math.max(8, 10 * SCALE)
  local center = x + style.padding.x * 0.4 + (math.min(lane, MAX_GRAPH_LANES) - 0.5) * spacing
  return math.floor(center - phase + 0.5) + phase
end

local function graph_color(index)
  local colors = style.git_graph_colors or { style.accent, style.good, style.warn, style.error }
  return colors[((tonumber(index) or 1) - 1) % #colors + 1]
end

local function draw_graph_line(x1, y1, x2, y2, width, color)
  if x1 == x2 then
    renderer.draw_rect(x1 - width / 2, y1, width, y2 - y1, color)
    return
  end
  local dx, dy = x2 - x1, y2 - y1
  local length = math.sqrt(dx * dx + dy * dy)
  local half = width / 2
  local px, py = -dy / length * half, dx / length * half
  local floor = math.floor
  renderer.draw_poly({
    { floor(x1 + px + 0.5), floor(y1 + py + 0.5) },
    { floor(x2 + px + 0.5), floor(y2 + py + 0.5) },
    { floor(x2 - px + 0.5), floor(y2 - py + 0.5) },
    { floor(x1 - px + 0.5), floor(y1 - py + 0.5) },
  }, color)
end

local function graph_gutter_width(view)
  local rows = view.git_graph_rows
  if not rows then return 0 end
  local lanes = math.min(rows.max_lanes or 0, MAX_GRAPH_LANES)
  if lanes < 1 then return 0 end
  return style.padding.x * 0.8 + lanes * math.max(8, 10 * SCALE)
end

local function draw_graph_gutter(view, line, x, y)
  view:draw_row_selection(line, x, y, view:get_gutter_width())
  local row = view.git_graph_rows and view.git_graph_rows[line]
  local height = view:get_line_height()
  if not row then return height end
  -- The stroke and dot need the same pixel center: half-integer for odd widths.
  local width = math.max(1, math.floor(1.3 * SCALE + 0.5))
  local phase = width % 2 / 2
  local radius = math.floor(math.max(3, 3 * SCALE) - phase + 0.5) + phase
  local middle = math.floor(y + height / 2 - phase + 0.5) + phase
  local top, bottom = y, y + height
  for _, segment in ipairs(row.segments or {}) do
    local from_x = graph_lane_x(x, segment.from_lane, phase)
    local to_x = graph_lane_x(x, segment.to_lane, phase)
    local color = graph_color(segment.color)
    if segment.kind == "continuation" then
      draw_graph_line(from_x, top, to_x, bottom, width, color)
    else
      draw_graph_line(from_x, middle, to_x, bottom, width, color)
    end
  end
  local node_x = graph_lane_x(x, row.node_lane, phase)
  local node_color = graph_color(row.node_color)
  if row.incoming then draw_graph_line(node_x, top, node_x, middle, width, node_color) end
  renderer.draw_rounded_rect(node_x - radius, middle - radius, radius * 2, radius * 2, radius, node_color)
  return height
end

local function commit_line_hint(view, line)
  local meta = view.git_commit_line_meta and view.git_commit_line_meta[line]
  if not (meta and meta.role == "commit") then return nil end
  local font = style.get_small_font(view:get_font())
  local date_font = style.get_small_font(style.code_font)
  local cached = meta.hint_cache
  if cached and cached.font == font and cached.date_font == date_font
    and cached.color == style.dim then
    return cached.segments
  end
  local segments = {
    truncate = "left", gap_spaces = 2, __normalized_line_hint = true,
  }
  if meta.author and meta.author ~= "" then
    segments[#segments + 1] = { text = meta.author, font = font, color = style.dim }
  end
  if meta.date and meta.date ~= "" then
    if #segments > 0 then
      segments[#segments].text = segments[#segments].text .. "   "
    end
    segments[#segments + 1] = { text = meta.date, font = date_font, color = style.dim }
  end
  local result = #segments > 0 and segments or nil
  meta.hint_cache = { font = font, date_font = date_font, color = style.dim, segments = result }
  return result
end

function GitView:new(project, opts)
  self.__hide_right_pane_on_focus = true
  GitView.super.new(self)
  self.mouse_router = MouseRouter(self, function(owner, x, y)
    return owner:mouse_surface_at(x, y)
  end)
  opts = opts or {}
  self.project = project
  self.model = opts.model or GitModel.new(project, opts)
  self.tab_id = opts.tab_id or "log"
  if opts.on_update then
    self.model.on_update = opts.on_update
  elseif not opts.model or not self.model.on_update then
    self.model.on_update = function() core.redraw = true end
  end
  self.scrollable = true
  if not opts.defer_refresh and self.tab_id == "log" then self:set_refresh_pending() end
end

function GitView:__tostring()
  return "GitView"
end

function GitView:model_tab()
  return self.model:find_tab(self.tab_id) or (self.tab_id == "log" and self.model:log_tab() or nil)
end

function GitView:pane_view(name)
  self.pane_views = self.pane_views or {}
  local view = self.pane_views[name]
  if not view then
    local commit_list = name == "log-list" or name == "history-list"
    local ViewType = (name == "file-list" or name == "details") and path_tree.View
      or commit_list and RowTextView or TextView
    view = ViewType(make_pane_buffer("Git " .. name))
    view.font = "view_text_font"
    view:set_wrapping_enabled(false)
    view.git_owner_view = self
    view.git_pane = name
    view.peek_alternate = true
    view.context_menu = function(v, x, y)
      local items = TextView.context_menu(v, x, y)
      if not items then return nil end
      self:sync_selection_from_pane()
      local icons = require("core.context_menu").icons
      local actions = {}
      if name == "log-list" or name == "history-list" then
        local commit = self.model:selected_commit(self:model_tab())
        if commit and commit.hash then
          actions[#actions + 1] = { label = "Copy Commit Hash", icon = icons.copy,
            command = "git:copy_selected_commit_hash" }
          actions[#actions + 1] = { label = "Copy Commit Message", icon = icons.copy,
            command = "git:copy_selected_commit_message" }
        end
        actions[#actions + 1] = { label = "Copy Range Patch", icon = icons.copy,
          command = "git:copy_range_patch" }
      elseif name == "file-list" then
        local line = v.buffer:get_selection()
        local file_row = not v.git_file_line_to_index or v.git_file_line_to_index[line]
        local request = file_row and self.model:selected_historical_buffer(self:model_tab())
        if request then
          actions[#actions + 1] = { label = "Open Historical File", icon = icons.file,
            command = "git:open_selected_historical_buffer" }
        end
      elseif name == "details" then
        actions[#actions + 1] = { label = "Commit Selected Files", icon = icons.run,
          command = "git:commit_selected_files" }
        actions[#actions + 1] = { label = "Amend Selected Files", icon = icons.check,
          command = "git:commit_amend_selected_files" }
      end
      actions[#actions + 1] = "-"
      for i, item in ipairs(actions) do table.insert(items, i, item) end
      return items
    end
    if commit_list then
      -- Commit rows have room around their text and ref pills, like list rows in the Project Sidebar.
      view.get_line_height = function(v) return TextView.get_line_height(v) + math.floor(6 * SCALE) end
      view.get_row_count = function()
        local tab = name == "log-list" and self.model:log_tab() or self:model_tab()
        return tab and #(tab.commits or {}) or 0
      end
    elseif name == "details" then
      view:set_row_selection_mode(true)
      view:add_visual_metric_provider("git-details-card", {
        generation = function(_, v) return git_details.metric_generation(v) end,
        line_height = function(_, v, line) return git_details.row_height(v, line) end,
      })
      -- Card rows wrap to the pane. Only the changed-file rows can be wider than the pane.
      view.get_h_content_size = function(v)
        local font = v:get_font()
        local cache = v.git_tree_width
        if not (cache and cache.revision == v.buffer.text_revision and cache.font == font
          and cache.size == font:get_size()) then
          local width = 0
          for line = (v.path_tree_line_offset or 0) + 1, #v.buffer.lines do
            if not (v.git_detail_line_meta and v.git_detail_line_meta[line]) then
              width = math.max(width, v:get_col_x_offset(line, #v.buffer.lines[line]))
            end
          end
          cache = { revision = v.buffer.text_revision, font = font, size = font:get_size(), width = width }
          v.git_tree_width = cache
        end
        local _, _, scrollbar_w = v.v_scrollbar:get_track_rect()
        return v:get_gutter_width() + cache.width + math.max(style.padding.x, scrollbar_w or 0)
      end
    end
    view.open_text_capture = function()
      return self:open_text_capture()
    end
    view.get_path_target = function(v) return self:path_target_for_pane(v) end
    view.get_point_of_interest_at = function(v, line)
      return self:point_of_interest_for_pane(v, line)
    end
    if name == "details" then
      view.remote_poi_source = true
      view.get_points_of_interest = function() return self:detail_file_points() end
      view.next_point_of_interest = function(v, direction)
        return self:next_detail_file_point(v, direction)
      end
      view.select_point_of_interest = function(_, point) self:select_detail_file_point(point) end
    elseif name == "file-list" then
      view.remote_poi_source = true
      view.get_points_of_interest = function() return self:changed_file_points() end
      view.next_point_of_interest = function(v, direction)
        local points = self:changed_file_points()
        if #points == 0 then return nil, "empty" end
        local tab = self:model_tab()
        local record = v:path_tree_record_for_line(v.buffer:get_selection())
        local selected = record or tab.changed_files[tab.selected_file]
        for index, point in ipairs(points) do
          if point.record == selected then
            return points[index + direction], "boundary"
          end
        end
        return direction > 0 and points[1] or points[#points], "empty"
      end
      view.select_point_of_interest = function(_, point) self:select_changed_file_point(point) end
    end
    if ViewType == TextView or ViewType == RowTextView then
      if name == "log-list" then
        view.get_gutter_width = graph_gutter_width
        view.draw_line_gutter = draw_graph_gutter
      else
        view.get_gutter_width = function() return style.padding.x end
        view.draw_line_gutter = function(v) return v:get_line_height() end
      end
      view.get_line_hint = commit_line_hint
      view:add_line_render_provider("git-commit-line", COMMIT_LINE_RENDER_PROVIDER)
    end
    local draw_line_text = view.draw_line_text
    view.draw_line_text = function(v, line, x, y)
      local commit_meta = v.git_commit_line_meta and v.git_commit_line_meta[line]
      if commit_meta and commit_meta.role == "message" then
        return draw_segments(v, x, y, { { text = commit_meta.text or "", color = commit_meta.error and style.error or style.dim } })
      elseif commit_meta and commit_meta.role == "commit" then
        local render_line = v:get_line_render(line)
        if render_line then
          draw_ref_pills(v, render_line, x, y)
          return draw_commit_segments(v, render_line, x, y)
        end
      end
      local card_height = git_details.draw(v, line, x, y)
      if card_height then return card_height end
      return draw_line_text(v, line, x, y)
    end
    -- The Row Text View draws the hover below the row, where a click acts.
    view.get_hovered_row = function(v)
      if v.git_pressed_action_line then return v.git_pressed_action_line, true end
      return v.git_hovered_action_line, false
    end
    -- Rows have rounded highlights inset from the pane's edges. An edge line through them would cut each row.
    view.draw_content_left_edge = function() end
    local on_mouse_left = view.on_mouse_left
    view.on_mouse_left = function(v, ...)
      local result = on_mouse_left(v, ...)
      if v.git_hovered_action_line then
        v.git_hovered_action_line = nil
        core.redraw = true
      end
      return result
    end
    self.pane_views[name] = view
  end
  view.git_owner_view = self
  return view
end

function GitView:set_pane_lines(name, lines)
  local view = self:pane_view(name)
  set_buffer_lines(view, lines)
  return view
end

function GitView:get_name()
  local tab = self:model_tab()
  if not tab then return "Git" end
  if tab and tab.id ~= "log" then return tab.title or tab.kind or "Git" end
  local path = type(self.project) == "table" and self.project.path or tostring(self.project or "")
  return "Git Log: " .. common.basename(path)
end

function GitView:text_capture()
  self:update_pane_buffers()
  return require("plugins.git.text_capture").build(self)
end

function GitView:open_text_capture()
  local capture, err = self:text_capture()
  if not capture then
    core.error("Could not capture Git View text: %s", tostring(err or "unknown error"))
    return false
  end
  local pane = panes.pane_for_view(self)
  if not pane then return false end
  local view, open_error = require("core.text_capture").open(capture, {
    pane = pane,
    owner = panes.constraint(pane),
    reason = "git-view-text-capture",
  })
  if not view then
    core.error("Could not open Git View text: %s", tostring(open_error or "unknown error"))
    return false
  end
  local tab = self:model_tab()
  core.log_quiet(
    "Git View text capture opened: kind=%s title=%s",
    tostring(tab and tab.kind or "unknown"), tostring(tab and tab.title or self:get_name())
  )
  return true
end

function GitView:get_pane_constraint()
  return self
end

function GitView:set_refresh_pending(callback, force)
  if callback then
    self.refresh_callbacks = self.refresh_callbacks or {}
    self.refresh_callbacks[#self.refresh_callbacks + 1] = callback
  end
  if self.refresh_inflight then return end
  if self.refresh_started and not callback and not force then return end
  self.refresh_started = true
  self.refresh_inflight = true
  self.model:refresh_log(function(_, err)
    self.refresh_inflight = false
    local callbacks = self.refresh_callbacks or {}
    self.refresh_callbacks = nil
    for _, cb in ipairs(callbacks) do cb(self, err) end
    core.redraw = true
  end)
end

function GitView:get_focus_view()
  self:update_pane_buffers()
  local current = self:model_tab()
  if current and current.kind == "commit_diff" then return self:pane_view("file-list") end
  local active = core.active_view
  if active and active.git_owner_view == self and active.git_pane then return active end
  if self.focused_pane_name and self.pane_views and self.pane_views[self.focused_pane_name] then
    return self.pane_views[self.focused_pane_name]
  end
  local tab = self.model and self:model_tab()
  if tab and tab.kind == "file_history" then
    return self:pane_view("history-list")
  end
  return self:pane_view("log-list")
end

function GitView:on_suspend()
  self.refresh_after_resume = true
end

function GitView:on_resume()
  local tab = self:model_tab()
  if tab and tab.kind == "commit_diff" and not self.remote_source_registered then
    self:update_pane_buffers()
    require("core.poi").set_remote_source(self:pane_view("file-list"))
    self.remote_source_registered = true
  end
  if self.git_session and self.git_session.syncing_tabs then return end
  if not self.refresh_after_resume then return end
  self.refresh_after_resume = false
  self:set_refresh_pending(nil, true)
end

function GitView:file_loading_indicator_visible(tab, now)
  if not (tab and tab.loading_file and tab.file_loading_started_at) then return false end
  return (now or system.get_time()) - tab.file_loading_started_at >= FILE_DIFF_LOADING_DELAY
end

function GitView:get_state()
  local session = self.git_session
  return {
    project_path = self.project and self.project.path,
    tab_id = self.tab_id,
    session = session and session.git_model and {
      kind = "git",
      session_key = session.key,
      hidden = self.git_session and self.git_session.hidden == true or false,
      model = session.git_model:get_state(),
    } or nil,
  }
end

function GitView.from_state(state)
  if not (state and state.project_path) then return nil end
  local project
  for _, candidate in ipairs(core.projects or {}) do
    if candidate.path == state.project_path then project = candidate; break end
  end
  if not project then return nil end
  local manager = require "plugins.git_view"
  local session = manager.restore_state(project, state.session or {}, { focus = false })
  if not session then return nil end
  local tab = session.git_model and session.git_model:find_tab(state.tab_id or "log")
  return tab and manager.ensure_tab_view(session, tab, false) or session.git_view
end

function GitView:dispose_tab_resources(tab)
  if not tab then return end
  for _, child in ipairs { tab.diff_view, tab.history_diff_view, tab.history_diff_view_pending } do
    if child then
      if child == tab.history_diff_view then
        local pane = panes.pane_for_view(child)
        if pane then panes.close_view(pane, { view = child, force = true, focus = false }) end
      end
      child:dispose_integrations()
      child:dispose_owned_buffers()
    end
  end
  tab.diff_view, tab.history_diff_view, tab.history_diff_view_pending = nil, nil, nil
  tab.image_comparison_view = nil
  tab.history_diff_view_pending_generation = nil
  tab.history_diff_view_pending_started_at = nil
end

function GitView:on_close()
  if self.pane_views and self.pane_views["file-list"] then
    require("core.poi").clear_remote_source(self.pane_views["file-list"])
  end
  if self.pane_views and self.pane_views.details then
    require("core.poi").clear_remote_source(self.pane_views.details)
  end
  self.comparison_request = nil
  if self.tab_id == "log" then
    if self.git_session then
      local session = self.git_session
      session.hidden = true
      core.log_quiet("Git Log hidden for Project %s", tostring(session.project_key))
      return true
    end
    return true
  end
  for i, tab in ipairs(self.model.tabs) do
    if tab.id == self.tab_id and tab.closable then
      self:dispose_tab_resources(tab)
      self.model:dispose_tab(tab)
      table.remove(self.model.tabs, i)
      if self.git_session and self.git_session.git_tab_views then
        self.git_session.git_tab_views[self.tab_id] = nil
      end
      core.redraw = true
      return true
    end
  end
  return true
end

function GitView:can_discard_from_history()
  for _, view in pairs(self.pane_views or {}) do
    if require("core.poi").is_selected_remote_source(view) then return false end
  end
  return true
end

function GitView:commit_list_y()
  return self.position.y + style.view_text_font:get_height() + style.padding.y * 2
end

function GitView:row_height()
  local tab = self:model_tab()
  local pane = tab and tab.kind == "file_history" and "history-list"
    or tab and tab.kind == "commit_diff" and "file-list"
    or "log-list"
  return self:pane_view(pane):get_line_height()
end

function GitView:get_scrollable_size()
  local active = self:model_tab()
  if active and (active.kind == "commit_diff" or active.kind == "file_history") then return self.size.y end
  local tab = self.model:log_tab()
  local rows = #tab.commits + ((tab.has_more or tab.loading_more) and 1 or 0)
  return self.size.y + math.max(0, rows * self:row_height() - (self.size.y - (self:commit_list_y() - self.position.y)))
end

local function scroll_pane_view(view, y, x)
  local handled = view:on_mouse_wheel(y, x)
  if handled ~= nil then return handled end
  if not view.scrollable then return false end
  if y ~= 0 then
    local max_y = math.max(0, view:get_scrollable_size() - view.size.y)
    view.scroll.to.y = common.clamp(view.scroll.to.y + (-y * config.mouse_wheel_scroll), 0, max_y)
  end
  if x ~= 0 and view.get_h_scrollable_size then
    local max_x = math.max(0, view:get_h_scrollable_size() - view.size.x)
    view.scroll.to.x = common.clamp(view.scroll.to.x + (-x * config.mouse_wheel_scroll), 0, max_x)
  end
  return y ~= 0 or x ~= 0
end

local function point_in_view(view, x, y)
  return view and x >= view.position.x and y >= view.position.y
    and x < view.position.x + view.size.x
    and y < view.position.y + view.size.y
end

function GitView:actionable_pane_line(view, line)
  if not (view and view.git_owner_view == self and view.git_pane) then return false end
  local tab = self:model_tab()
  if not tab then return false end
  if view.git_pane == "log-list" then
    return self.model:log_tab().commits[line] ~= nil
  end
  if view.git_pane == "history-list" then
    return tab.kind == "file_history" and tab.commits and tab.commits[line] ~= nil
  end
  if view.git_pane == "file-list" then
    return tab.kind == "commit_diff" and view.path_tree_row and view:path_tree_row(line) ~= nil
  end
  if view.git_pane == "details" then
    return self:details_tree_item(view, line) ~= nil
  end
  return false
end

function GitView:action_row_at_point(view, x, y)
  if not view or view.mouse_selecting
      or view:scrollbar_hovering() or view:scrollbar_dragging()
      or not point_in_view(view, x, y)
  then
    return nil
  end
  local line = view:resolve_screen_position(x, y)
  if not self:actionable_pane_line(view, line) then return nil end
  local text = view.buffer.lines[line] or ""
  if #text <= 1 then return nil end
  local x1, y1 = view:get_line_screen_position(line, 1)
  local x2 = view:get_line_screen_position(line, #text)
  if y < y1 or y >= y1 + view:get_line_height() then return nil end
  if x < math.min(x1, x2) or x >= math.max(x1, x2) then return nil end
  return line
end

function GitView:update_pane_action_hover(view, x, y)
  local line = self:action_row_at_point(view, x, y)
  if line ~= view.git_hovered_action_line then
    view.git_hovered_action_line = line
    core.redraw = true
  end
  if line then
    view.cursor = "hand"
  elseif not view:scrollbar_hovering() and not view:scrollbar_dragging() then
    view.cursor = (view.row_selection_mode or view.hovering_gutter) and "arrow" or "ibeam"
  end
  return line
end

function GitView:mouse_surface_at(x, y)
  local tab = self:model_tab()
  if not tab then return nil end
  local list_name = tab.kind == "commit_diff" and "file-list"
    or tab.kind == "file_history" and "history-list"
    or "log-list"
  local list = self:pane_view(list_name)
  if point_in_view(list, x, y) then return list end
  if tab.kind == "commit_diff" then
    return nil
  end
  if tab.kind == "file_history" then return nil end
  local details = self:pane_view("details")
  return point_in_view(details, x, y) and details or nil
end

function GitView:get_autoscroll_target(x, y)
  return self:mouse_surface_at(x, y)
end

function GitView:on_mouse_wheel(y, x)
  local tab = self:model_tab()
  local has_pointer = self.mouse_router:has_pointer()
  local surface = self.mouse_router:wheel_target()
  if surface then
    local handled = scroll_pane_view(surface, y, x)
    if tab and tab.kind == "commit_diff" and surface.git_pane == "file-list" then
      tab.file_scroll = surface.scroll.to.y
    elseif tab and tab.kind == "file_history" and surface.git_pane == "history-list" then
      tab.scroll = surface.scroll.to.y
    end
    return handled
  end
  if has_pointer then return false end
  local active = core.active_view
  if active and active.git_owner_view == self and active.git_pane and active.on_mouse_wheel then
    local handled = scroll_pane_view(active, y, x)
    if tab and tab.kind == "file_history" and active.git_pane == "history-list" then
      tab.scroll = active.scroll.to.y
    end
    return handled
  end
  tab = self:model_tab()
  if tab and tab.kind == "file_history" then
    if y == 0 then return false end
    self:clamp_history_scroll(tab)
    local visible = self:history_visible_height()
    local pending_row = tab.has_more or (tab.loading and not tab.refreshing)
    local max_scroll = math.max(0, (#(tab.commits or {}) + (pending_row and 1 or 0)) * self:row_height() - visible)
    tab.scroll = common.clamp((tab.scroll or 0) + (-y * config.mouse_wheel_scroll), 0, max_scroll)
    return true
  end
  if tab and tab.kind == "commit_diff" then
    return scroll_pane_view(self:pane_view("file-list"), y, x)
  end
  if y == 0 then return false end
  self.scroll.to.y = self.scroll.to.y + (-y * config.mouse_wheel_scroll)
  return true
end

function GitView:on_mouse_moved(x, y, dx, dy)
  local handled, surface = self.mouse_router:move(x, y, dx, dy)
  if surface then
    if surface.git_pane then self:update_pane_action_hover(surface, x, y) end
    self.cursor = self.mouse_router:cursor_for(surface, x, y)
    return handled ~= false
  end
  self.cursor = "arrow"
  return GitView.super.on_mouse_moved(self, x, y, dx, dy)
end

function GitView:on_mouse_released(button, x, y)
  local captured = self.mouse_router:captured_target()
  if captured then
    local pressed_line = captured.git_pressed_action_line
    local pressed_clicks = captured.git_pressed_action_clicks or 1
    captured.git_pressed_action_line = nil
    captured.git_pressed_action_clicks = nil
    local result = self.mouse_router:release(button, x, y)
    local released_line = pressed_line and self:action_row_at_point(captured, x, y) or nil
    if captured.git_pane then self:update_pane_action_hover(captured, x, y) end
    if button == "left" and pressed_line and released_line == pressed_line and pressed_clicks >= 2 then
      local point = self:point_of_interest_for_pane(captured, released_line)
      if point then
        require("core.poi").activate(captured, point, { preserve_focus = false })
      else
        local source_tab = self:model_tab()
        local diff_tab = self:activate_selected(function() core.redraw = true end)
        if source_tab and source_tab.kind ~= "commit_diff" and diff_tab and self.on_model_tab_open then
          self:on_model_tab_open(diff_tab)
        end
      end
    end
    core.redraw = true
    return result ~= false
  end
  return GitView.super.on_mouse_released(self, button, x, y)
end

function GitView:on_mouse_left()
  self.mouse_router:leave()
  return GitView.super.on_mouse_left(self)
end

function GitView:on_mouse_pressed(button, x, y, clicks)
  self:update_pane_buffers()
  local hovered = self.mouse_router:press_target(x, y)
  local pane = hovered and hovered.git_pane and hovered or nil
  if pane then
    if self.mouse_router:call(pane, "on_local_find_mouse_pressed", button, x, y, clicks) then
      return true
    end
    self.focused_pane_name = pane.git_pane
    self.focus_pane = "buffer"
    if panes.pane_for_view(self) then panes.register_focus_target(self, pane) end
    core.set_active_view(pane)
    local scrollbar, handled = self.mouse_router:press_scrollbar(pane, button, x, y, clicks)
    if scrollbar then
      core.redraw = true
      return handled == true
    end
    pane.git_pressed_action_line = nil
    pane.git_pressed_action_clicks = nil
    local modified = keymap.modkeys.ctrl or keymap.modkeys.cmd or keymap.modkeys.shift
    local action_line = button == "left" and not modified
      and self:action_row_at_point(pane, x, y) or nil
    local content_click = action_line ~= nil
    local tree_line = pane.row_selection_mode and pane.path_tree_row and pane:resolve_screen_position(x, y)
    local tree_row = tree_line and pane:path_tree_row(tree_line)
    if tree_row and tree_row.type == "dir" then
      if button == "left" and not modified and (clicks or 1) == 1 then
        self:toggle_details_tree_folder(pane, tree_line)
      end
      content_click = true
    elseif pane.row_selection_mode then
      pane:on_mouse_pressed(button, x, y, clicks)
      content_click = true
      if action_line then
        pane.git_pressed_action_line = action_line
        pane.git_pressed_action_clicks = clicks or 1
      end
    elseif action_line and pane.row_selection_mode == nil then
      -- The changed-file list selects the clicked row. A double click opens a
      -- file or toggles a folder on release.
      local text = pane.buffer.lines[action_line] or ""
      pane.buffer:clear_search_selections()
      pane.buffer:set_selection(action_line, 1, action_line, #text)
      pane.mouse_selecting = nil
      -- The clicked row is visible. Do not apply keyboard caret scroll context.
      pane.last_line1, pane.last_col1, pane.last_line2, pane.last_col2 =
        pane.buffer:get_selection()
      pane.git_pressed_action_line = action_line
      pane.git_pressed_action_clicks = clicks or 1
      core.blink_reset()
    elseif button == "left" and pane.buffer and pane.resolve_screen_position then
      local cmd = clicks == 2 and "core:set_cursor_word" or clicks and clicks >= 3 and "core:set_cursor_line" or "core:set_cursor"
      if pane.row_selection_mode == false then
        if keymap.modkeys.shift then cmd = "core:select_to_cursor"
        elseif keymap.modkeys.ctrl or keymap.modkeys.cmd then cmd = "core:split_cursor" end
      end
      content_click = command.perform(cmd, x, y, clicks)
    end
    self.mouse_router:capture(pane)
    if not content_click then pane:on_mouse_pressed(button, x, y, clicks) end
    self:sync_selection_from_pane()
    core.redraw = true
    return true
  end
  local selected_tab = self:model_tab()
  local list_width = math.floor(self.size.x * 0.45)
  if selected_tab and selected_tab.kind == "file_history" then
    if button ~= "left" then return true end
    if x < self.position.x or x > self.position.x + self.size.x then return true end
    if y < self:history_commits_y() then return true end
    self:clamp_history_scroll(selected_tab)
    local index = math.floor((y - self:history_commits_y() + (selected_tab.scroll or 0)) / self:row_height()) + 1
    if index >= 1 and index <= #(selected_tab.commits or {}) then
      self.model:select_history_index(selected_tab, index, function() core.redraw = true end)
      core.redraw = true
    elseif index == #(selected_tab.commits or {}) + 1 and selected_tab.has_more then
      self.model:load_file_history(selected_tab, function() core.redraw = true end)
    end
    return true
  end

  if selected_tab and selected_tab.kind == "commit_diff" then
    return false
  end

  if button ~= "left" then return true end
  local scrollbar_handled = GitView.super.on_mouse_pressed(self, button, x, y, clicks)
  if scrollbar_handled then return true end
  local tab = self.model:log_tab()
  if x < self.position.x or x > self.position.x + list_width then return true end
  local row_height = self:row_height()
  local index = math.floor((y - self:commit_list_y() + self.scroll.y) / row_height) + 1
  if index >= 1 and index <= #tab.commits then
    local commit = self.model:select_log_index(index, function() core.redraw = true end)
    if clicks and clicks > 1 and commit then
      self:focus_pane_view("log-list")
      self:activate_selected_point(function() core.redraw = true end)
      self.scroll.to.y, self.scroll.y = 0, 0
    end
    core.redraw = true
  elseif index == #tab.commits + 1 and tab.has_more then
    self.model:load_more_log(function() core.redraw = true end)
  end
  return true
end

local function commit_label(commit)
  local text, previous = {}, nil
  for _, part in ipairs(commit_row_parts(commit)) do
    if previous then text[#text + 1] = part_separator(previous, part) end
    text[#text + 1] = part.text
    previous = part
  end
  return table.concat(text)
end

-- Commit objects can change in place. Compare source values, including refs,
-- before reusing their rendered row. Weak keys release unloaded log pages.
local commit_rows = setmetatable({}, { __mode = "k" })

local function commit_line_metadata(commit)
  local timestamp = tonumber(commit.commit_time or commit.author_time)
  local cached = commit_rows[commit]
  local hash = commit.short_hash or commit.hash or ""
  local subject = commit.subject or ""
  local author = commit.author_name or ""
  local refs = commit.ref_labels
  local unchanged = cached and cached.timestamp == timestamp
    and cached.hash == hash and cached.subject == subject and cached.author == author
    and #cached.ref_labels == (refs and #refs or 0)
  if unchanged and refs then
    for index, ref in ipairs(refs) do
      local previous = cached.ref_labels[index]
      if previous.label ~= ref.label or previous.kind ~= ref.kind then
        unchanged = false
        break
      end
    end
  end
  if unchanged then return cached end
  local date = timestamp and timestamp > 0 and os.date("%Y-%m-%d %H:%M", timestamp) or ""
  local meta = {
    role = "commit",
    hash = hash,
    subject = subject,
    author = author,
    timestamp = timestamp,
    date = date,
    ref_labels = {},
  }
  for index, ref in ipairs(refs or {}) do
    meta.ref_labels[index] = { label = ref.label, kind = ref.kind }
  end
  meta.text = commit_label(meta)
  commit_rows[commit] = meta
  return meta
end

local function changed_file_path(file)
  return file and (file.path or file.new_path or file.old_path) or ""
end

local function changed_file_side_path(file, side)
  if not file then return nil end
  if side == "left" then return file.old_path or file.path or file.new_path end
  return file.new_path or file.path or file.old_path
end

local function committed_source(model, rev, relpath)
  if not (model and model.repo and model.repo.root and relpath) then return nil end
  if rev == model.backend.EMPTY_TREE then return nil end
  rev = model:resolve_historical_rev(rev)
  if type(rev) ~= "string" or (#rev ~= 40 and #rev ~= 64)
      or not rev:match("^%x+$") then return nil end
  return { repo = model.repo.root, rev = rev, relpath = relpath }
end

function GitView:absolute_repo_path(path)
  if not path or path == "" then return nil end
  if common.is_absolute_path(path) then return common.normalize_path(path) end
  local repo = self.model and self.model.repo
  local root = repo and repo.root or self.project and self.project.path
  if not root or root == "" then return nil end
  return common.normalize_path(root .. PATHSEP .. path)
end

function GitView:path_target_for_pane(view)
  if not (view and view.git_owner_view == self and view.git_pane) then return nil end
  local tab = self:model_tab()
  if view.git_pane == "history-list" and tab and tab.kind == "file_history" then
    local path = self:absolute_repo_path(tab.relpath)
    return path and { path = path } or nil
  end
  if view.git_pane ~= "file-list" and view.git_pane ~= "details" then return nil end

  local line = view.buffer and view.buffer:get_selection() or 1
  local row = view.path_tree_row and view:path_tree_row(line)
  local record = view.path_tree_record_for_line and view:path_tree_record_for_line(line)
  local relpath = record and changed_file_path(record) or row and row.path
  local path = self:absolute_repo_path(relpath)
  return path and { path = path } or nil
end

function GitView:get_path_target()
  local focus = self:get_focus_view()
  if not focus or focus == self then return nil end
  return file_context.view_path_target(focus)
end

local function changed_file_tree(files, collapsed)
  return path_tree.build(files or {}, {
    record_path = changed_file_path,
    collapsed = collapsed,
    compact_directories = true,
  })
end

local function refresh_changed_file_tree_cache(cache)
  local tree = cache and cache.tree
  if not tree then return cache end
  cache.lines = tree:lines()
  cache.line_to_index = tree.line_to_record
  cache.index_to_line = tree.record_to_line
  cache.index_to_visible_line = {}
  for index = 1, #tree.records do
    cache.index_to_visible_line[index] = tree:visible_line_for_record(index)
  end
  cache.line_meta = tree.rows
  return cache
end

local function changed_file_tree_cache(view, files, collapsed)
  files = files or {}
  local cache = view.git_changed_file_tree_cache
  if cache and cache.files == files
      and (cache.collapsed_source == collapsed or cache.tree.collapsed == collapsed) then
    return cache
  end
  cache = refresh_changed_file_tree_cache({
    files = files,
    collapsed_source = collapsed,
    tree = changed_file_tree(files, collapsed),
  })
  view.git_changed_file_tree_cache = cache
  core.log_quiet("Git View rebuilt %s Path Tree with %d changed files", view.git_pane or "changed-file", #files)
  return cache
end

local function refresh_view_changed_file_tree_cache(view)
  local cache = view and view.git_changed_file_tree_cache
  if not (cache and cache.tree == view.path_tree) then return nil end
  cache.collapsed_source = cache.tree.collapsed
  return refresh_changed_file_tree_cache(cache)
end

local function sync_changed_file_tree_mappings(tab, cache)
  tab.file_line_to_index = cache and cache.line_to_index or nil
  tab.file_index_to_line = cache and cache.index_to_line or nil
  tab.file_index_to_visible_line = cache and cache.index_to_visible_line or nil
  tab.file_line_meta = cache and cache.line_meta or nil
end

local function commit_details_lines(commit, view, selection_error)
  local lines, line_meta = {}, {}
  local tree, tree_offset
  local function add(text, meta)
    lines[#lines + 1] = text
    line_meta[#lines] = meta
  end
  if not commit then
    local text = selection_error and selection_error.message or "Select a commit"
    add(text, { role = "message", text = text, error = selection_error ~= nil })
    return lines, line_meta
  end
  git_details.append_card(commit, add)
  local files = commit.changed_files or {}
  if commit.changed_files_loading then
    add("Loading changed files...", { role = "message", text = "Loading changed files..." })
  elseif commit.changed_files_error then
    local text = "Git error: " .. tostring(commit.changed_files_error.message or commit.changed_files_error.kind or commit.changed_files_error)
    add(text, { role = "message", text = text, error = true })
  elseif #files == 0 then
    local text = commit.changed_files_loaded and "No changed files" or "Select a commit to load changed files"
    add(text, { role = "message", text = text })
  else
    local summary = git_details.files_meta(files)
    add(summary.text, summary)
    local cache = changed_file_tree_cache(view, files, commit.details_tree_collapsed)
    tree = cache.tree
    tree_offset = #lines
    for _, text in ipairs(cache.lines) do add(text, nil) end
  end
  return lines, line_meta, tree, tree_offset
end

local function detail_key(commit)
  if not commit then return nil end
  if commit.kind == "commit_range" then return commit.left .. ":" .. commit.right end
  return commit.local_scope or (commit.kind == "working_tree" and "WORKING_TREE" or commit.hash)
end

function GitView:detail_commit_for_tab(tab)
  if not tab then return nil end
  local commit
  if tab.kind == "file_history" then
    commit = tab.commits and tab.commits[tab.selected_commit]
    if tab.selected_commit_hash and (not commit or commit.hash ~= tab.selected_commit_hash) then return nil end
  else
    commit = self.model:selected_log_revision()
  end
  local key = detail_key(commit)
  local collapsed = key and self.model.details_tree_collapsed and self.model.details_tree_collapsed[key]
  if collapsed then commit.details_tree_collapsed = collapsed end
  return commit
end

local function sync_inactive_pane_line(view, line)
  if core.active_view == view then return end
  line = math.max(1, math.min(#view.buffer.lines, tonumber(line) or 1))
  local current_line, current_col = view.buffer:get_selection()
  if current_line ~= line then
    view.buffer:set_selection(line, math.max(1, math.min(current_col or 1, #view.buffer.lines[line])))
  end
end

function GitView:details_tree_item(view, line)
  if not (view and view.git_pane == "details" and view.path_tree_row) then return nil end
  local row = view:path_tree_row(line)
  if not row then return nil end
  local commit = self:detail_commit_for_tab(self:model_tab())
  local record = view:path_tree_record_for_line(line)
  return commit, row, record
end

function GitView:selected_unstaged_paths(view)
  view = view or core.active_view
  if not (view and view.git_owner_view == self and view.git_pane == "details") then return {}, 0 end
  local commit = self:detail_commit_for_tab(self:model_tab())
  if not (commit and commit.kind == "working_tree" and commit.local_scope == "unstaged") then return {}, 0 end
  local paths, seen, file_count = {}, {}, 0
  local function add(path)
    if path and path ~= "" and not seen[path] then
      paths[#paths + 1] = path
      seen[path] = true
    end
  end
  for _, line in ipairs(view:get_selected_rows()) do
    local record = view:path_tree_record_for_line(line)
    if record then
      file_count = file_count + 1
      add(record.old_path)
      add(record.new_path or record.path)
    end
  end
  return paths, file_count
end

function GitView:toggle_details_tree_folder(view, line)
  local commit, row = self:details_tree_item(view, line)
  if not (commit and row and row.type == "dir" and view:toggle_path_tree_folder(line)) then return false end
  refresh_view_changed_file_tree_cache(view)
  commit.details_tree_collapsed = view.path_tree.collapsed
  local key = detail_key(commit)
  if key then
    self.model.details_tree_collapsed = self.model.details_tree_collapsed or {}
    self.model.details_tree_collapsed[key] = commit.details_tree_collapsed
  end
  core.log_quiet("Git View details Path Tree folder %s", view:path_tree_row(line).expanded and "expanded" or "collapsed")
  core.redraw = true
  return true
end

function GitView:sync_selection_from_pane()
  local active = core.active_view
  if not (active and active.git_owner_view == self and active.git_pane) then return end
  local line = active.buffer and active.buffer:get_selection() or 1
  local tab = self:model_tab()
  if active.git_pane == "log-list" then
    self:sync_log_selection()
  elseif active.git_pane == "history-list" and tab and tab.kind == "file_history" then
    if line >= 1 and line <= #(tab.commits or {}) and line ~= tab.selected_commit then
      self.model:select_history_index(tab, line, function() core.redraw = true end)
    end
  elseif active.git_pane == "file-list" and tab and tab.kind == "commit_diff" then
    local index = active.git_file_line_to_index and active.git_file_line_to_index[line]
    if not index and not active.git_file_line_to_index then index = line end
    if index and index >= 1 and index <= #(tab.changed_files or {}) and index ~= tab.selected_file then
      self.model:select_diff_file(tab, index, function() core.redraw = true end)
    end
  elseif active.git_pane == "details" then
    local commit, _, record = self:details_tree_item(active, line)
    if commit and record then commit.selected_changed_file_path = changed_file_path(record) end
  end
end

function GitView:sync_log_selection()
  local list = self:pane_view("log-list")
  local state = list:get_selection_state()
  local focus = state.selections[(state.last_selection - 1) * 4 + 1]
  return self.model:select_log_rows(list:get_selected_rows(), focus)
end

function GitView:activate_selected(callback, opts)
  self:sync_selection_from_pane()
  if self.tab_id == "log" and self.model:log_tab().selection_error then
    return nil, self.model:log_tab().selection_error
  end
  local active = core.active_view
  local details_commit, details_row, details_record = self:details_tree_item(
    active, active and active.buffer and active.buffer:get_selection() or 1
  )
  if active and active.git_pane == "details" and active.row_selection_mode and not details_record then return nil end
  if details_row and details_row.type == "dir" then
    self:toggle_details_tree_folder(active, active.buffer:get_selection())
    return nil
  end
  local details_path = details_record and changed_file_path(details_record)
  local tab = self:model_tab()
  if tab.kind == "file_history" then
    local open_opts = { focus = not (opts and opts.preserve_focus) }
    if not tab.preview_loading and not tab.preview_error
        and (tab.preview_left_text ~= nil or tab.preview_right_text ~= nil) then
      local diff, err = self:open_history_diff_view(tab, open_opts)
      return diff and tab, err
    end
    local loading = self.model:load_history_preview(tab, function(model, err)
      if not err and core.active_view == active and not tab.disposed then
        self:open_history_diff_view(tab, open_opts)
      end
      if callback then callback(model, err) end
    end)
    return loading and tab
  end
  if tab.kind == "commit_diff" then
    local active = core.active_view
    if active and active.git_owner_view == self and active.git_pane == "file-list" then
      local line = active.buffer and active.buffer:get_selection() or 1
      if active.git_file_line_to_index and not active.git_file_line_to_index[line] then
        if active.toggle_path_tree_folder and active:toggle_path_tree_folder(line) then
          tab.file_tree_collapsed = active.path_tree.collapsed
          local cache = refresh_view_changed_file_tree_cache(active)
          sync_changed_file_tree_mappings(tab, cache)
          active.git_file_line_to_index = tab.file_line_to_index or {}
          active.git_file_index_to_line = tab.file_index_to_line or {}
          active.git_file_index_to_visible_line = tab.file_index_to_visible_line or {}
          active.git_file_line_meta = tab.file_line_meta or {}
          core.log_quiet("Git View Path Tree folder %s", active:path_tree_row(line).expanded and "expanded" or "collapsed")
          core.redraw = true
          return tab
        end
        return nil
      end
    end
    for _, point in ipairs(self:changed_file_points()) do
      if point.index == tab.selected_file then self:open_changed_file(point, opts); break end
    end
    return tab
  end
  if details_commit then
    return self.model:open_commit_diff(details_commit, callback or function() core.redraw = true end, {
      selected_file_path = details_path or details_commit.selected_changed_file_path,
    })
  end
  return self.model:open_selected_commit_diff(tab, callback or function() core.redraw = true end)
end

function GitView:activate_selected_point(callback, opts)
  self:sync_selection_from_pane()
  if self.tab_id == "log" and self.model:log_tab().selection_error then
    return nil, self.model:log_tab().selection_error
  end
  local source = core.active_view
  local commit, _, record = self:details_tree_item(
    source, source and source.buffer and source.buffer:get_selection() or 1
  )
  if source and source.git_pane == "details" and source.row_selection_mode and not record then return nil end
  if commit and record then
    local path = changed_file_path(record)
    return self:open_file_comparison(source, function(done)
      return self.model:open_commit_diff(commit, function(_, err, tab)
        done(tab, err)
        if callback then callback(self.model, err) end
      end, { selected_file_path = path })
    end, function()
      return self:detail_commit_for_tab(self:model_tab()) == commit
        and commit.selected_changed_file_path == path
    end, opts)
  end
  if source and source.git_pane == "log-list" then
    local log_commit = self.model:selected_log_revision()
    if not log_commit then return nil end
    local function open_first_changed_file()
      local first_point = self:detail_file_points()[1]
      local record = first_point and first_point.record
      local path = record and changed_file_path(record)
      if not path then return nil end
      self:select_detail_file_point(first_point)
      return self:open_file_comparison(self:pane_view("details"), function(done)
        return self.model:open_commit_diff(log_commit, function(_, err, tab)
          done(tab, err)
          if callback then callback(self.model, err) end
        end, { selected_file_path = path })
      end, function()
        return self.model:selected_log_revision() == log_commit
          and log_commit.selected_changed_file_path == path
      end, opts)
    end
    if log_commit.changed_files or log_commit.changed_files_loaded then
      return open_first_changed_file()
    end
    self.model:load_commit_changed_files(log_commit, function(_, err)
      if err then
        if callback then callback(self.model, err) end
        return
      end
      if self.model:selected_log_revision() == log_commit then open_first_changed_file() end
    end)
    return true
  end
  local source_tab = self:model_tab()
  local diff_tab, err = self:activate_selected(callback, opts)
  if source_tab.kind == "log" and diff_tab and self.on_model_tab_open then
    self:on_model_tab_open(diff_tab)
  end
  return diff_tab, err
end

function GitView:next_detail_file_point(view, direction)
  local points = self:detail_file_points()
  local commit = self:detail_commit_for_tab(self:model_tab())
  local record = view:path_tree_record_for_line(view.buffer:get_selection())
  local path = record and changed_file_path(record) or (commit and commit.selected_changed_file_path)
  for index, point in ipairs(points) do
    if changed_file_path(point.record) == path then return points[index + direction], "boundary" end
  end
  return direction > 0 and points[1] or points[#points], "empty"
end

function GitView:detail_file_points()
  local commit = self:detail_commit_for_tab(self:model_tab())
  if not commit then return {} end
  local tree = changed_file_tree(commit.changed_files or {}, {})
  local points = {}
  for line, row in ipairs(tree.rows) do
    local index = tree.line_to_record[line]
    if index then
      points[#points + 1] = {
        line = line, col = 1, kind = "git-changed-file", label = row.text,
        record = commit.changed_files[index], commit = commit,
        activate = function(_, point, opts)
          self:select_detail_file_point(point)
          local path = changed_file_path(point.record)
          return self:open_file_comparison(self:pane_view("details"), function(done)
            return self.model:open_commit_diff(commit, function(_, err, tab) done(tab, err) end,
              { selected_file_path = path })
          end, function()
            return self:detail_commit_for_tab(self:model_tab()) == commit
              and commit.selected_changed_file_path == path
          end, opts)
        end,
      }
    end
  end
  return points
end

function GitView:select_detail_file_point(point)
  local view = self:pane_view("details")
  local path = changed_file_path(point.record)
  point.commit.selected_changed_file_path = path
  for prefix in path:gmatch("()/") do
    if view.path_tree then view.path_tree:set_expanded(path:sub(1, prefix - 1), true) end
  end
  refresh_view_changed_file_tree_cache(view)
  self:update_pane_buffers(true)
  for line = 1, #view.buffer.lines do
    if view:path_tree_record_for_line(line) == point.record then
      point.line = line
      view.buffer:set_selection(line, 1)
      break
    end
  end
end

function GitView:changed_file_points()
  local tab = self:model_tab()
  if not tab or tab.kind ~= "commit_diff" then return {} end
  local tree = changed_file_tree(tab.changed_files, {})
  local points = {}
  for line, row in ipairs(tree.rows) do
    local index = tree.line_to_record[line]
    if index then
      points[#points + 1] = {
        line = line, col = 1, kind = "git-changed-file", label = row.text,
        record = tab.changed_files[index], index = index,
        activate = function(_, point, opts) return self:open_changed_file(point, opts) end,
      }
    end
  end
  return points
end

function GitView:select_changed_file_point(point)
  local tab = self:model_tab()
  local list = self:pane_view("file-list")
  tab.selected_file = point.index
  tab.selected_file_path = changed_file_path(point.record)
  local path = tab.selected_file_path:gsub("\\", "/")
  for prefix in path:gmatch("()/") do
    if list.path_tree then list.path_tree:set_expanded(path:sub(1, prefix - 1), true) end
  end
  tab.file_tree_collapsed = list.path_tree and list.path_tree.collapsed or {}
  list.git_changed_file_tree_cache = nil
  self:update_pane_buffers(true)
  point.line = list.git_file_index_to_line[point.index] or point.line
  if point.line then
    list.buffer:set_selection(point.line, 1)
    list:scroll_to_make_visible(point.line, 1, false)
    tab.file_scroll = list.scroll.to.y
  end
end

local function selected_file_is_image(tab)
  if not (tab and tab.non_text and tab.non_text.kind == "binary") then return false end
  local file = tab.changed_files and tab.changed_files[tab.selected_file]
  if not file then return false end
  local left = changed_file_side_path(file, "left")
  local right = changed_file_side_path(file, "right")
  if left and ImageView.is_supported(left) then return true end
  return right ~= nil and ImageView.is_supported(right) or false
end

function GitView:open_changed_file(point, opts)
  opts = opts or {}
  self:select_changed_file_point(point)
  local tab = self:model_tab()
  return self:open_file_comparison(self:pane_view("file-list"), function(done)
    return self.model:load_selected_diff_file(tab, function(_, err) done(tab, err) end)
  end, function()
    return tab.selected_file == point.index and tab.changed_files[point.index] == point.record
  end, opts)
end

function GitView:open_file_comparison(source, load, selection_is_current, opts)
  opts = opts or {}
  local destination = opts.pane or panes.pane_for_view(self) or panes.active()
  local destination_view = destination and destination.current_view
  local request = {}
  local trace_started = system.get_time()
  local trace_previous = trace_started
  local trace_path = self:model_tab().selected_file_path
  local function trace(phase)
    local now = system.get_time()
    core.log_quiet("Git transition: request=%s path=%s phase=%s elapsed_ms=%.3f delta_ms=%.3f",
      tostring(request), tostring(trace_path), phase,
      (now - trace_started) * 1000, (now - trace_previous) * 1000)
    trace_previous = now
  end
  trace("requested")
  self.comparison_request = request
  local placement = opts.placement or "current"
  local project = core.root_project()
  local poi = require "core.poi"
  if not opts.remote then
    poi.set_remote_source(source, { from_start = false })
  end
  local function request_is_current()
    return self.comparison_request == request and panes.contains(destination)
      and destination.current_view == destination_view
      and (not source.remote_poi_source or poi.get_remote_source(project) == source)
      and selection_is_current()
  end
  local function present(comparison, tab, prepared)
    if not comparison then return end
    if not prepared and opts.change_direction and comparison.buffer_view_b
        and destination_view and destination_view.buffer_view_b then
      -- Keep the visible comparison until the next change has a usable layout.
      core.add_thread(function()
        local deadline = system.get_time() + 0.1
        while request_is_current() and comparison.updater_idx
            and system.get_time() < deadline do
          coroutine.yield(0.001)
        end
        if not request_is_current() then
          trace("cancelled_before_placement")
          comparison:dispose_integrations()
          comparison:dispose_owned_buffers()
          return
        end
        present(comparison, tab, true)
      end)
      return
    end
    require("plugins.git.comparison").attach(comparison, self, tab, source)
    local target = panes.pane_for_constraint(comparison.pane_constraint) or destination
    if comparison.buffer_view_b then
      comparison.initial_change_direction = opts.change_direction
      if opts.change_direction then comparison.pending_first_change_reveal = true end
    end
    if prepared then
      comparison.position.x, comparison.position.y = destination_view.position.x, destination_view.position.y
      comparison.size.x, comparison.size.y = destination_view.size.x, destination_view.size.y
      comparison:update()
    end
    local placed, reason = panes.place(function() return comparison end, {
      pane = target, placement = placement, focus = opts.preserve_focus ~= true,
      reason = "git-file-comparison",
    })
    if not placed then
      trace("placement_failed")
      comparison:on_close()
      core.log_quiet("Git comparison placement failed: %s", tostring(reason))
    else
      trace("placed")
      core.log_quiet("Git comparison opened: path=%s placement=%s", tab.selected_file_path, placement)
    end
  end
  return load(function(tab, err)
    trace("content_load_complete")
    if not request_is_current() then trace("superseded") return end
    if err or tab.file_error then
      trace("load_failed")
      core.error("Could not open Git comparison: %s", tostring((err or tab.file_error).message))
      return
    end
    if tab.non_text then
      if selected_file_is_image(tab) then
        self.model:load_selected_binary_files(tab, function(_, image_err)
          if not request_is_current() then return end
          if image_err then core.error("Could not open Git image comparison: %s", tostring(image_err.message)); return end
          local comparison = self:ensure_image_comparison_view(tab)
          if not comparison then return end
          local paths = tab.binary_temp_paths or {}
          tab.binary_temp_paths, tab.binary_paths, tab.image_comparison_view = nil, nil, nil
          local on_close = comparison.on_close
          comparison.on_close = function(view)
            on_close(view)
            for _, path in ipairs(paths) do os.remove(path) end
          end
          present(comparison, tab)
        end)
        return
      end
      core.warn("%s", tab.non_text.message)
      return
    end
    trace("comparison_creation_start")
    local comparison = self:ensure_diff_view(tab, trace)
    trace("comparison_creation_complete")
    tab.diff_view = nil
    present(comparison, tab)
  end)
end

function GitView:point_of_interest_for_pane(view, line)
  local tab = self:model_tab()
  if not tab then return nil end
  local kind
  if view.git_pane == "log-list" then
    if not self.model:log_tab().commits[line] then return nil end
    kind = "git-commit"
  elseif view.git_pane == "history-list" then
    if tab.kind ~= "file_history" or not (tab.commits and tab.commits[line]) then return nil end
    kind = "git-commit"
  elseif view.git_pane == "file-list" then
    if tab.kind ~= "commit_diff" then return nil end
    local index = view.git_file_line_to_index and view.git_file_line_to_index[line]
    if not index or not (tab.changed_files and tab.changed_files[index]) then return nil end
    for _, point in ipairs(self:changed_file_points()) do
      if point.index == index then point.line = line; return point end
    end
    return nil
  elseif view.git_pane == "details" then
    local _, row, record = self:details_tree_item(view, line)
    if not (row and row.type == "file" and record) then return nil end
    for _, point in ipairs(self:detail_file_points()) do
      if point.record == record then point.line = line; return point end
    end
    return nil
  else
    return nil
  end
  local text = (view.buffer:get_utf8_line(line) or ""):gsub("\n$", "")
  return {
    kind = kind,
    line = line,
    col = 1,
    line2 = line,
    col2 = math.max(2, #text + 1),
    text_bounds = true,
    activate = function(_, _, opts)
      local opened, err = self:activate_selected_point(function() core.redraw = true end, opts)
      if not opened and err then
        core.log_quiet("Git View: Point of Interest Activation skipped: %s", err.message or err.kind)
      end
      return opened ~= nil
    end,
  }
end

local function pane_buffer_state(view, tab)
  local log_tab = view.model:log_tab()
  local detail = view:detail_commit_for_tab(tab)
  return {
    tab = tab,
    tab_kind = tab and tab.kind,
    tab_loading = tab and tab.loading,
    tab_error = tab and tab.error,
    tab_local_changes_error = tab and tab.local_changes_error,
    tab_commits = tab and tab.commits,
    tab_commit_count = tab and #(tab.commits or {}) or 0,
    tab_selected_commit = tab and tab.selected_commit,
    tab_changed_files = tab and tab.changed_files,
    tab_changed_file_count = tab and #(tab.changed_files or {}) or 0,
    tab_selected_file = tab and tab.selected_file,
    tab_file_loading = tab and tab.loading_file,
    tab_file_error = tab and tab.file_error,
    log_commits = log_tab and log_tab.commits,
    log_commit_count = log_tab and #(log_tab.commits or {}) or 0,
    log_graph_revision = log_tab and log_tab.graph_revision,
    log_loading = log_tab and log_tab.loading,
    log_loading_more = log_tab and log_tab.loading_more,
    log_error = log_tab and log_tab.error,
    log_selected_commit = log_tab and log_tab.selected_commit,
    log_selection_error = log_tab and log_tab.selection_error,
    detail = detail,
    detail_files = detail and detail.changed_files,
    detail_file_count = detail and #(detail.changed_files or {}) or 0,
    detail_files_loading = detail and detail.changed_files_loading,
    detail_files_loaded = detail and detail.changed_files_loaded,
    detail_files_error = detail and detail.changed_files_error,
  }
end

local function same_pane_buffer_state(a, b)
  if not (a and b) then return false end
  for key, value in pairs(a) do
    if b[key] ~= value then return false end
  end
  for key, value in pairs(b) do
    if a[key] ~= value then return false end
  end
  return true
end

local function remap_commit_selection(list, commits, focus)
  local ids, indices = {}, {}
  for i, commit in ipairs(commits) do
    local id = commit.hash or commit.local_scope or commit
    ids[i], indices[id] = id, i
  end
  local old_ids = list.git_row_ids
  list.git_row_ids = ids
  if not old_ids then return end
  local same = #old_ids == #ids
  for i, id in ipairs(ids) do same = same and old_ids[i] == id end
  if same then return end
  local state = list:get_selection_state()
  local fallback = { selections = { focus, 1, focus, 1 } }
  local mapped = {}
  for i = 1, #state.selections, 4 do
    local s = state.selections
    local head, anchor = indices[old_ids[s[i]]], indices[old_ids[s[i + 2]]]
    if not head or not anchor then
      core.log_quiet("Git commit list selection cleared: a selected row is no longer available")
      return fallback
    end
    if math.abs(head - anchor) == math.abs(s[i] - s[i + 2]) then
      for _, value in ipairs { head, s[i + 1], anchor, s[i + 3] } do mapped[#mapped + 1] = value end
    else
      -- Preserve the selected commits, not new rows inserted between them.
      for row = math.min(s[i], s[i + 2]), math.max(s[i], s[i + 2]) do
        local index = indices[old_ids[row]]
        if not index then return fallback end
        for _, value in ipairs { index, math.huge, index, 1 } do mapped[#mapped + 1] = value end
      end
    end
  end
  return { selections = mapped, last_selection = state.last_selection }
end

local function set_commit_list_lines(view, name, tab, lines, line_meta)
  local list = view:pane_view(name)
  local selection = remap_commit_selection(list, tab.commits or {}, tab.selected_commit or 1)
  view:set_pane_lines(name, lines)
  list.git_commit_line_meta = line_meta
  if selection then list:set_selection_state(selection)
  else sync_inactive_pane_line(list, tab.selected_commit) end
  if list.row_selection_mode then list:normalize_row_selection() end
  return list
end

function GitView:update_pane_buffers(force)
  local tab = self:model_tab()
  if not tab then return end
  local state = pane_buffer_state(self, tab)
  if force == false and same_pane_buffer_state(state, self.__pane_buffer_state) then
    if tab.kind == "file_history" then
      local list = self.pane_views and self.pane_views["history-list"]
      if list then tab.scroll = list.scroll.to.y end
    end
    return false
  end
  if tab.kind == "file_history" then
    local lines = {}
    local line_meta = {}
    if tab.loading and #(tab.commits or {}) == 0 then
      lines[1] = "Loading file history..."
      line_meta[1] = { role = "message", text = lines[1] }
    elseif tab.error then
      lines[1] = "Git error: " .. tostring(tab.error.message or tab.error.kind or tab.error)
      line_meta[1] = { role = "message", text = lines[1], error = true }
    elseif #(tab.commits or {}) == 0 then
      lines[1] = "No file history"
      line_meta[1] = { role = "message", text = lines[1] }
    else
      for _, commit in ipairs(tab.commits or {}) do
        local meta = commit_line_metadata(commit)
        lines[#lines + 1] = meta.text
        line_meta[#lines] = meta
      end
      if tab.local_changes_error then
        lines[#lines + 1] = "Local Changes unavailable: "
          .. tostring(tab.local_changes_error.message or tab.local_changes_error.kind or tab.local_changes_error)
        line_meta[#lines] = { role = "message", text = lines[#lines], error = true }
      end
      if tab.loading and not tab.refreshing then
        lines[#lines + 1] = "Loading more commits..."
        line_meta[#lines] = { role = "message", text = lines[#lines] }
      end
    end
    local list_view = set_commit_list_lines(self, "history-list", tab, lines, line_meta)
    if tab.restored_scroll ~= nil then
      list_view.scroll.y = tab.restored_scroll
      list_view.scroll.to.y = tab.restored_scroll
      tab.restored_scroll = nil
    end
    tab.scroll = list_view.scroll.to.y
  elseif tab.kind == "commit_diff" then
    local lines = {}
    local cache
    tab.file_line_to_index = nil
    tab.file_index_to_line = nil
    tab.file_index_to_visible_line = nil
    tab.file_line_meta = nil
    if tab.loading and #(tab.changed_files or {}) == 0 then
      lines[1] = "Loading changed files..."
    elseif tab.error then
      lines[1] = "Git error: " .. tostring(tab.error.message or tab.error.kind or tab.error)
    elseif #(tab.changed_files or {}) == 0 then
      lines[1] = "No changed files"
    else
      cache = changed_file_tree_cache(self:pane_view("file-list"), tab.changed_files, tab.file_tree_collapsed)
      lines = cache.lines
      sync_changed_file_tree_mappings(tab, cache)
    end
    local list_view = self:set_pane_lines("file-list", lines)
    local tree = cache and cache.tree or nil
    if list_view.path_tree ~= tree or list_view.path_tree_line_offset ~= 0 then
      list_view:set_path_tree(tree, 0)
    end
    list_view.git_file_line_to_index = tab.file_line_to_index or {}
    list_view.git_file_index_to_line = tab.file_index_to_line or {}
    list_view.git_file_index_to_visible_line = tab.file_index_to_visible_line or {}
    list_view.git_file_line_meta = tab.file_line_meta or {}
    list_view.git_file_records = tab.changed_files or {}
    sync_inactive_pane_line(
      list_view,
      list_view.git_file_index_to_line[tab.selected_file]
        or list_view.git_file_index_to_visible_line[tab.selected_file]
        or tab.selected_file
    )
  else
    local log_tab = self.model:log_tab()
    local lines = {}
    local line_meta = {}
    local graph_key = tostring(log_tab.commits) .. ":" .. tostring(log_tab.graph_revision or 0)
    if log_tab.graph_layout_key ~= graph_key then
      log_tab.graph_rows = git_graph.layout(log_tab.commits)
      log_tab.graph_layout_key = graph_key
    end
    local graph_rows = log_tab.graph_rows or git_graph.layout(log_tab.commits)
    if log_tab.loading and #log_tab.commits == 0 then
      lines[1] = "Loading Git log..."
      line_meta[1] = { role = "message", text = lines[1] }
    elseif log_tab.error then
      lines[1] = "Git error: " .. tostring(log_tab.error.message or log_tab.error.kind or log_tab.error)
      line_meta[1] = { role = "message", text = lines[1], error = true }
    elseif #log_tab.commits == 0 then
      lines[1] = "No commits"
      line_meta[1] = { role = "message", text = lines[1] }
    else
      for _, commit in ipairs(log_tab.commits) do
        local meta = commit_line_metadata(commit)
        lines[#lines + 1] = meta.text
        line_meta[#lines] = meta
      end
      if log_tab.loading_more then
        lines[#lines + 1] = "Loading more commits..."
        line_meta[#lines] = { role = "message", text = lines[#lines] }
      end
    end
    local list_view = set_commit_list_lines(self, "log-list", log_tab, lines, line_meta)
    list_view.git_graph_rows = graph_rows
    self:sync_log_selection()
    local details = self:pane_view("details")
    local detail_commit = self:detail_commit_for_tab(log_tab)
    local detail_lines, detail_meta, detail_tree, detail_tree_offset = commit_details_lines(
      detail_commit, details, log_tab.selection_error
    )
    -- Another commit's rows replace the pane. Its highlight starts on its own row, without a glide.
    if details.git_detail_key ~= detail_key(detail_commit) then
      details.git_detail_key = detail_key(detail_commit)
      details.row_focus_highlight:reset()
    end
    local detail_selection = details:get_path_tree_selection()
    local detail_revision = details.buffer.text_revision
    self:set_pane_lines("details", detail_lines)
    details.git_detail_line_meta = detail_meta
    if details.path_tree ~= detail_tree or details.path_tree_line_offset ~= (detail_tree_offset or 0)
        or details.buffer.text_revision ~= detail_revision then
      details:set_path_tree(detail_tree, detail_tree_offset or 0, detail_selection)
    end
  end
  self.__pane_buffer_state = pane_buffer_state(self, tab)
  return true
end

function GitView:maybe_load_more_commits()
  local tab = self:model_tab()
  if not (tab and (tab.kind == "log" or tab.kind == "file_history")
      and tab.has_more and not tab.loading and not tab.loading_more) then
    return false
  end
  local list_name = tab.kind == "file_history" and "history-list" or "log-list"
  local list = self.pane_views and self.pane_views[list_name]
  if not (list and list.size.y > 0) then return false end
  local row_height = list:get_line_height()
  local viewport_bottom = math.max(list.scroll.y or 0, list.scroll.to.y or 0) + list.size.y
  local trigger_y = math.max(0, (#tab.commits - 10) * row_height)
  if viewport_bottom < trigger_y then return false end
  if tab.kind == "file_history" then
    return self.model:load_file_history(tab, function() core.redraw = true end)
  end
  return self.model:load_more_log(function() core.redraw = true end)
end

function GitView:update()
  self.model:flush_shared_refresh()
  self:update_pane_buffers(false)
  self:maybe_load_more_commits()
  self:sync_selection_from_pane()
  local tab = self:model_tab()
  local diff_view
  local pending_diff_view = tab and tab.history_diff_view_pending
  if pending_diff_view and not pending_diff_view.owned_buffers_disposed then
    pending_diff_view:update()
  end
  if tab and tab.kind == "commit_diff" then
    self:layout_diff_tab(tab, self.position.x + style.padding.x)
    if tab.loading_file and not self:file_loading_indicator_visible(tab) then
      core.redraw = true
    end
  elseif tab and tab.kind == "file_history" and not tab.preview_loading and not tab.preview_error
      and tab.history_diff_view
      and not tab.history_diff_view.owned_buffers_disposed
      and (tab.preview_left_text ~= nil or tab.preview_right_text ~= nil) then
    diff_view = self:ensure_history_diff_view(tab)
    if tab.history_diff_view_pending and not tab.history_diff_view_pending.owned_buffers_disposed then
      core.redraw = true
    end
  end
  for _, view in pairs(self.pane_views or {}) do view:update() end
  if diff_view then diff_view:update() end
  GitView.super.update(self)
end

function GitView:select_relative(delta)
  local tab = self:model_tab()
  delta = tonumber(delta) or 0
  if tab.kind == "log" then
    if #tab.commits == 0 then return nil end
    local index = common.clamp((tab.selected_commit or 1) + delta, 1, #tab.commits)
    local commit = self.model:select_log_index(index, function() core.redraw = true end)
    self:update_pane_buffers()
    local list = self:pane_view("log-list")
    list.buffer:set_selection(index, 1, index, 1)
    local row_y = (index - 1) * self:row_height()
    local visible = self.size.y - (self:commit_list_y() - self.position.y) - style.padding.y
    self.scroll.to.y = common.clamp(self.scroll.to.y, math.max(0, row_y - visible + self:row_height()), row_y)
    core.redraw = true
    return commit
  elseif tab.kind == "file_history" then
    if #(tab.commits or {}) == 0 then return nil end
    local index = common.clamp((tab.selected_commit or 1) + delta, 1, #tab.commits)
    self.model:select_history_index(tab, index, function() core.redraw = true end)
    self:update_pane_buffers()
    local list = self:pane_view("history-list")
    list.buffer:set_selection(index, 1, index, 1)
    list:scroll_to_make_visible(index, 1, false)
    tab.scroll = list.scroll.to.y
    core.redraw = true
    return tab.commits[index]
  elseif tab.kind == "commit_diff" then
    if #(tab.changed_files or {}) == 0 then return nil end
    local index = tab.selected_file or 1
    local line = tab.file_index_to_line and tab.file_index_to_line[index]
    if not line then
      local list = self:pane_view("file-list")
      line = list.buffer and list.buffer:get_selection() or nil
    end
    local direction = delta < 0 and -1 or 1
    local remaining = math.abs(delta)
    while line and remaining > 0 do
      repeat line = line + direction until not tab.file_line_to_index or tab.file_line_to_index[line] or line < 1 or line > #(tab.file_line_meta or {})
      local candidate = tab.file_line_to_index and tab.file_line_to_index[line]
      if not candidate then break end
      index = candidate
      remaining = remaining - 1
    end
    if not line then index = index + delta end
    local file = self.model:select_diff_file(tab, index, function() core.redraw = true end)
    self:update_pane_buffers()
    local list = self:pane_view("file-list")
    local line = list.git_file_index_to_line and list.git_file_index_to_line[tab.selected_file]
      or list.git_file_index_to_visible_line and list.git_file_index_to_visible_line[tab.selected_file]
      or tab.selected_file or 1
    list.buffer:set_selection(line, 1, line, 1)
    list:scroll_to_make_visible(line, 1, false)
    tab.file_scroll = list.scroll.to.y
    core.redraw = true
    return file
  end
end

function GitView:log_commit_count_text(tab)
  local count = tab and tonumber(tab.total_commits)
  if not count then return "" end
  return count == 1 and "1 commit" or string.format("%d commits", count)
end

function GitView:draw_log_tab(tab, x, y)
  local list_width = math.floor(self.size.x * 0.45)
  local detail_x = self.position.x + list_width + style.padding.x
  local list_right = detail_x - style.padding.x
  local top = self:commit_list_y()
  local list = self:pane_view("log-list")
  local details = self:pane_view("details")
  list.position.x, list.position.y = x, top
  list.size.x, list.size.y = math.max(0, list_width - style.padding.x), self.position.y + self.size.y - top - style.padding.y
  details.position.x, details.position.y = detail_x + style.padding.x, self.position.y + style.padding.y
  details.size.x, details.size.y = self.position.x + self.size.x - details.position.x - style.padding.x, self.size.y - style.padding.y * 2
  local header_height = top - self.position.y
  local header_y = self.position.y + (header_height - style.view_text_font:get_height()) / 2
  renderer.draw_rect(self.position.x, self.position.y, list_width, header_height, style.background2)
  renderer.draw_text(style.view_text_font, "Commits", x, header_y, style.text)
  local status = self:log_commit_count_text(tab)
  if status ~= "" then
    renderer.draw_text(
      style.view_text_font, status,
      list.position.x + list.size.x - style.view_text_font:get_width(status) - style.padding.x,
      header_y,
      style.dim
    )
  end
  core.push_clip_rect(list.position.x, list.position.y, list.size.x, list.size.y)
  list:draw()
  core.pop_clip_rect()
  renderer.draw_rect(list_right, self.position.y, 1 * SCALE, self.size.y, style.divider)
  details:draw()
end

local function attach_text_capture_owner(surface, owner)
  if not surface then return end
  surface.git_owner_view = owner
  surface.open_text_capture = function()
    return owner:open_text_capture()
  end
end

function GitView:ensure_image_comparison_view(tab)
  if not selected_file_is_image(tab) then return nil end
  if not tab.binary_paths then
    if not tab.binary_loading and not tab.binary_error then
      self.model:load_selected_binary_files(tab, function() core.redraw = true end)
    end
    return nil
  end
  if tab.image_comparison_view
      and tab.image_comparison_seen_generation == tab.binary_generation_value then
    return tab.image_comparison_view
  end
  local view = ImageComparisonView {
    left_path = tab.binary_paths.left,
    right_path = tab.binary_paths.right,
    left_title = "Before — " .. (tab.left_name or "File did not exist"),
    right_title = "After — " .. (tab.right_name or "File does not exist"),
  }
  tab.image_comparison_view = view
  tab.image_comparison_seen_generation = tab.binary_generation_value
  return view
end

function GitView:ensure_diff_view(tab, transition_trace)
  if tab.diff_view and tab.diff_view_seen_generation == tab.diff_generation then
    if transition_trace then
      tab.diff_view.request.user_data.transition_trace = transition_trace
      transition_trace("comparison_reused")
    end
    return tab.diff_view
  end
  local selected_file = tab.changed_files and tab.changed_files[tab.selected_file]
  local selected_file_path = tab.selected_file_path
    or selected_file and changed_file_path(selected_file)
  local presentation
  if tab.diff_view then
    local old = tab.diff_view
    local old_data = old.request and old.request.user_data or {}
    if (selected_file_path and old_data.selected_file_path == selected_file_path)
        or (not selected_file_path and old_data.selected_file == selected_file) then
      local function scroll_state(side)
        return {
          x = side.scroll.x,
          y = side.scroll.y,
          to_x = side.scroll.to.x,
          to_y = side.scroll.to.y,
        }
      end
      presentation = {
        left = scroll_state(old.buffer_view_a),
        right = scroll_state(old.buffer_view_b),
      }
    end
    tab.diff_view:dispose_integrations()
    tab.diff_view:dispose_owned_buffers()
  end
  local diffview = require "plugins.diffview"
  local left_source_path = self:absolute_repo_path(changed_file_side_path(selected_file, "left"))
  local right_source_path = self:absolute_repo_path(changed_file_side_path(selected_file, "right"))
  local function source(text, current_path, name, source_path, revision)
    if current_path then
      return diffview.content.file(self:absolute_repo_path(current_path), {
        name = name,
        editable = true,
        source_path = self:absolute_repo_path(current_path),
      })
    end
    return diffview.content.text(text or "", {
      name = name,
      editable = false,
      read_only_reason = "Historical Git content is read-only",
      source_path = source_path,
      git_revision = revision,
    })
  end
  local status = selected_file and (selected_file.status or selected_file.kind)
  local view = diffview.open({
    title = tab.title or "Commit Diff View",
    kind = "git",
    compare_type = diffview.Viewer.type.STRING_STRING,
    contents = {
      left = source(tab.left_text, tab.left_current_path, tab.left_name, left_source_path,
        status ~= "added" and status ~= "untracked"
          and committed_source(self.model, tab.left, changed_file_side_path(selected_file, "left")) or nil),
      right = source(tab.right_text, tab.right_current_path, tab.right_name, right_source_path,
        status ~= "deleted"
          and committed_source(self.model, tab.right, changed_file_side_path(selected_file, "right")) or nil),
    },
    content_titles = { left = tab.left_name, right = tab.right_name },
    editable_policy = "content",
    notes = tab.notes and selected_file_path and tab.notes[selected_file_path] or nil,
    auto_reveal_first_change = presentation == nil,
    user_data = {
      transition_trace = transition_trace,
      source = "git",
      tab = tab,
      selected_file = selected_file,
      selected_file_index = tab.selected_file,
      selected_file_path = selected_file_path,
      left_revision = tab.left,
      right_revision = tab.right,
      read_only_reason = "Historical Git content is read-only",
    },
  }, true)
  if presentation then
    local function restore_scroll(side, state)
      side.scroll.x, side.scroll.y = state.x, state.y
      side.scroll.to.x, side.scroll.to.y = state.to_x, state.to_y
    end
    restore_scroll(view.buffer_view_a, presentation.left)
    restore_scroll(view.buffer_view_b, presentation.right)
  end
  tab.diff_view = view
  tab.diff_view_seen_generation = tab.diff_generation
  return view
end

local function history_diff_view_ready(view)
  return view and not view.owned_buffers_disposed
    and not view.updater_idx
    and (view.diff_model or view.comparison_message)
end

local function dispose_history_diff_view(view)
  if not view then return end
  view:dispose_integrations()
  view:dispose_owned_buffers()
end

function GitView:ensure_history_diff_view(tab)
  local target_generation = tab.preview_generation_value
  local old_view = tab.history_diff_view
  local pending_view = tab.history_diff_view_pending
  if pending_view and (
      pending_view.owned_buffers_disposed
      or tab.history_diff_view_pending_generation ~= target_generation
    ) then
    dispose_history_diff_view(pending_view)
    tab.history_diff_view_pending = nil
    tab.history_diff_view_pending_generation = nil
    tab.history_diff_view_pending_started_at = nil
    pending_view = nil
  end

  if old_view
      and not old_view.owned_buffers_disposed
      and tab.history_diff_view_seen_generation == target_generation
      and not pending_view then
    return old_view
  end
  -- A Diff View behind another View in its Pane's history refreshes when it
  -- shows again. A refresh now would replace the View in front of it.
  local old_pane = old_view and panes.pane_for_view(old_view)
  if old_pane and old_pane.current_view ~= old_view then return old_view end

  local function promote(view)
    -- Read each setting at placement: the old sides stay interactive while the diff loads.
    if old_view and not old_view.owned_buffers_disposed then
      for _, side in ipairs { "buffer_view_a", "buffer_view_b", "unified_view" } do
        local wrap = old_view[side]:is_wrapping_enabled()
        if view[side]:is_wrapping_enabled() ~= wrap then view[side]:set_wrapping_enabled(wrap) end
      end
    end
    local old_pane = old_view and panes.pane_for_view(old_view)
    if not old_view or not old_pane then
      tab.history_diff_view = view
      tab.history_diff_view_seen_generation = target_generation
      tab.history_diff_view_pending = nil
      tab.history_diff_view_pending_generation = nil
      tab.history_diff_view_pending_started_at = nil
      dispose_history_diff_view(old_view)
      return view
    end
    local old_focused = core.active_view == old_view
      or core.active_view == old_view.buffer_view_a
      or core.active_view == old_view.buffer_view_b
      or core.active_view == old_view.unified_view
    -- Pane layout runs before this update. Copy the old View geometry so the
    -- replacement can render in the same frame instead of waiting for the
    -- next layout pass with a zero-sized View.
    view.position.x, view.position.y = old_view.position.x, old_view.position.y
    view.size.x, view.size.y = old_view.size.x, old_view.size.y
    view:update()
    local placed, reason = panes.place(function() return view end, {
      pane = old_pane,
      placement = "current",
      focus = old_focused,
      reason = "git-history-diff-refresh",
    })
    if not placed then
      core.log_quiet("Git history Diff View refresh failed: %s", tostring(reason))
      return old_view
    end
    tab.history_diff_view = view
    tab.history_diff_view_seen_generation = target_generation
    tab.history_diff_view_pending = nil
    tab.history_diff_view_pending_generation = nil
    tab.history_diff_view_pending_started_at = nil
    dispose_history_diff_view(old_view)
    return view
  end

  if pending_view then
    local pending_started_at = tab.history_diff_view_pending_started_at or system.get_time()
    local pending_timed_out = system.get_time() - pending_started_at >= FILE_DIFF_LOADING_DELAY
    if not history_diff_view_ready(pending_view) and not pending_timed_out then
      return old_view
    end
    return promote(pending_view)
  end

  local diffview = require "plugins.diffview"
  local commit = tab.commits and tab.commits[tab.selected_commit]
  local left_rev = commit and (commit.kind == "local_changes" and "HEAD"
    or commit.parents and commit.parents[1] or self.model.backend.EMPTY_TREE)
  local right_rev = commit and (commit.kind == "local_changes"
    and self.model.backend.WORKING_TREE or commit.hash)
  local right_path = commit and (commit.kind == "local_changes" and tab.relpath
    or commit.history_path or tab.relpath)
  local left_path = commit and (commit.kind == "local_changes"
    and (tab.local_changes_head_path or tab.relpath)
    or commit.history_parent_path or right_path)
  local function source(text, current_path, fragment, name, revision, source_line)
    if fragment then
      local path = self:absolute_repo_path(tab.relpath)
      local buffer = core.open_buffer(path)
      local end_line = math.min(#buffer.lines, fragment.end_line)
      local end_col = #(buffer.lines[end_line] or "")
      return diffview.content.fragment(
        buffer, fragment.start_line, 1, end_line, end_col,
        { name = name, source_path = path }
      )
    end
    if current_path then
      local path = self:absolute_repo_path(current_path)
      return diffview.content.file(path, {
        name = name, editable = true, source_path = path,
      })
    end
    return diffview.content.text(text or "", {
      name = name, editable = false,
      read_only_reason = "Historical Git content is read-only",
      -- Open File opens today's file. A renamed commit keeps its old path
      -- only in git_revision, for opening the committed file.
      source_path = self:absolute_repo_path(tab.relpath),
      source_line = source_line,
      git_revision = revision,
    })
  end
  local view = diffview.open({
    title = tab.title or "File History View",
    kind = "git-history",
    contents = {
      source(tab.preview_left_text, nil, nil, tab.preview_left_name,
        tab.preview_left_name ~= "File did not exist" and committed_source(self.model, left_rev, left_path) or nil,
        tab.preview_left_source_line or tab.preview_source_line),
      source(tab.preview_right_text, tab.preview_right_current_path, tab.preview_right_fragment, tab.preview_right_name,
        tab.preview_right_name ~= "File did not exist" and committed_source(self.model, right_rev, right_path) or nil,
        tab.preview_source_line),
    },
    content_titles = { tab.preview_left_name, tab.preview_right_name },
    editable_policy = "content",
    user_data = { source = "git-history", tab = tab },
  }, true)
  attach_text_capture_owner(view, self)
  attach_text_capture_owner(view.buffer_view_a, self)
  attach_text_capture_owner(view.buffer_view_b, self)
  attach_text_capture_owner(view.unified_view, self)
  if old_view and panes.pane_for_view(old_view) then
    tab.history_diff_view_pending = view
    tab.history_diff_view_pending_generation = target_generation
    tab.history_diff_view_pending_started_at = system.get_time()
    return old_view
  end
  return promote(view)
end

function GitView:open_history_diff_view(tab, opts)
  opts = opts or {}
  if not (tab and tab.kind == "file_history") then
    return nil, "Git history Diff View requires a file history tab"
  end
  if tab.preview_loading then return nil, "Git history preview is still loading" end
  if tab.preview_error then return nil, tab.preview_error end
  if tab.preview_left_text == nil and tab.preview_right_text == nil then
    return nil, "Git history preview is not available"
  end

  local view = self:ensure_history_diff_view(tab)
  local pane = panes.pane_for_view(view)
  if pane then
    if opts.focus ~= false then panes.present(view, { pane = pane, focus = true, reuse = true }) end
    return view
  end

  local source_pane = panes.pane_for_view(self) or panes.active()
  if not source_pane then return nil, "Git history View has no source Pane" end
  local direction = opts.direction or "right"
  local ratio = opts.ratio
  if ratio == nil and (direction == "left" or direction == "right") then
    local width = source_pane.size and source_pane.size.x or 0
    if width <= 0 then width = math.max(self.size.x, core.root_panel.size.x, 1) end
    local hash_width = style.code_font:get_width("00000000") + 3 * style.padding.x + style.scrollbar_size
    local list_ratio = math.min(0.5, hash_width / width)
    ratio = direction == "left" and 1 - list_ratio or list_ratio
  end
  local placed, reason = panes.place(function() return view end, {
    pane = source_pane,
    placement = "split",
    direction = direction,
    ratio = ratio,
    focus = opts.focus ~= false,
    reason = "git-history-diff",
  })
  if not placed then
    tab.history_diff_view = nil
    tab.history_diff_view_seen_generation = nil
    view:dispose_integrations()
    view:dispose_owned_buffers()
    return nil, reason
  end
  core.log_quiet("Git history Diff View opened separately: %s", tostring(tab.title or tab.relpath))
  return view
end

local function with_git_session_event_window(session, fn)
  local previous_event_window = core.event_window
  local previous_active_window = core.active_window
  local window = session and session.window
  local ok = false
  if window and system.get_window_id then ok = pcall(system.get_window_id, window) end
  if ok then
    core.event_window = window
  else
    core.event_window = core.window
    if previous_active_window == window then core.active_window = core.window end
  end
  local result = fn()
  core.event_window = previous_event_window
  return result
end

function GitView:focus_diff_pane(side)
  local tab = self:model_tab()
  if not tab then return false end
  local view
  if tab.kind == "commit_diff" then
    for _, point in ipairs(self:changed_file_points()) do
      if point.index == tab.selected_file then return self:open_changed_file(point) end
    end
    return false
  elseif tab.kind == "file_history" then
    if tab.preview_loading or tab.preview_error
        or (tab.preview_left_text == nil and tab.preview_right_text == nil) then return false end
    view = self:ensure_history_diff_view(tab)
    if not panes.pane_for_view(view) then
      view = self:open_history_diff_view(tab, { focus = false })
    end
  else
    return false
  end
  local focus
  if side == "right" or side == "b" or side == 2 then
    focus = view and view.buffer_view_b
  elseif side == "left" or side == "a" or side == 1 then
    focus = view and view.buffer_view_a
  else
    focus = self.focused_diff_buffer_view or view and view.get_focus_view and view:get_focus_view()
  end
  if not focus then return false end
  if view.unified then
    if focus == view.buffer_view_a or focus == view.buffer_view_b then view.unified_view:select_source(focus) end
    focus = view:get_focus_view()
  end
  self.focused_pane_name = nil
  self.focus_pane = "diff"
  self.focused_diff_buffer_view = focus
  focus.git_owner_view = self
  return with_git_session_event_window(self.git_session, function()
    view:focus_side(focus)
    if core.active_view then core.active_view.git_owner_view = self end
    return true
  end)
end

function GitView:focus_pane_view(name)
  self:update_pane_buffers()
  local view = self:pane_view(name)
  self.focused_pane_name = name
  self.focus_pane = "buffer"
  view.git_owner_view = self
  if panes.pane_for_view(self) then panes.register_focus_target(self, view) end
  return with_git_session_event_window(self.git_session, function()
    core.set_active_view(view)
    return true
  end)
end

function GitView:get_surface_focus_targets()
  self:update_pane_buffers()
  local tab = self:model_tab()
  if not tab then return {} end
  if tab.kind == "commit_diff" then
    return { self:pane_view("file-list") }
  elseif tab.kind == "file_history" then
    return { self:pane_view("history-list") }
  end
  return { self:pane_view("log-list"), self:pane_view("details") }
end

function GitView:focus_surface_target(target)
  if target and target.git_owner_view == self and target.git_pane then
    return self:focus_pane_view(target.git_pane)
  end
  return false
end

function GitView:focus_list_pane()
  local tab = self:model_tab()
  self.focus_pane = "list"
  if tab and tab.kind == "file_history" then return self:focus_pane_view("history-list") end
  if tab and tab.kind == "commit_diff" then return self:focus_pane_view("file-list") end
  return self:focus_pane_view("log-list")
end

function GitView:history_commits_y()
  return self.position.y
end

function GitView:history_visible_height()
  return self.size.y - (self:history_commits_y() - self.position.y) - style.padding.y
end

function GitView:clamp_history_scroll(tab)
  if not tab then return end
  local rows = #(tab.commits or {}) + ((tab.has_more or (tab.loading and not tab.refreshing)) and 1 or 0)
  local max_scroll = math.max(0, rows * self:row_height() - self:history_visible_height())
  tab.scroll = common.clamp(tab.scroll or 0, 0, max_scroll)
  local list = self:pane_view("history-list")
  list.scroll.y = tab.scroll
  list.scroll.to.y = tab.scroll
end

local function draw_history_label(list, label, x, y)
  local root, font = core.root_panel, list:get_font()
  local pad = style.padding.x
  local width = math.max(1, root.size.x - 2 * pad)
  local size = font:get_size()
  local card = list.git_history_label
  if not card or card.label ~= label or card.width ~= width or card.font ~= font or card.size ~= size then
    local lines = tab_text.wrap(font, label, width, math.huge)
    card = { label = label, width = width, font = font, size = size, lines = lines,
      w = math.min(width, font:get_width(label)) + 2 * pad }
    list.git_history_label = card
  end
  local h = list:get_line_height()
  x, y = popup.place(root, x - pad, y, card.w, #card.lines * h)
  renderer.draw_rect(x, y, card.w, #card.lines * h, style.background2)
  for i, text in ipairs(card.lines) do
    renderer.draw_text(font, text, x + pad, y + (i - 1) * h + (h - font:get_height()) / 2, style.text)
  end
end

function GitView:history_overflow_label(list)
  if core.active_view ~= list then return end
  local line = list.buffer:get_selection()
  local meta = list.git_commit_line_meta and list.git_commit_line_meta[line]
  if not meta or meta.role ~= "commit" then return end
  local lx, ly = list:get_line_screen_position(line)
  if ly < list.position.y or ly >= list.position.y + list.size.y then return end
  local _, _, scrollbar = list.v_scrollbar:get_track_rect()
  local right = list.position.x + list.size.x - (scrollbar or 0)
  local stop = list:get_line_hint_text_end_x(line, lx)
  local hint = list:get_line_hint(line)
  if hint then stop = stop + list:get_line_hint_gap(line, hint) + list:measure_line_hint_segments(hint) + style.padding.x end
  if lx >= list.position.x and stop <= right then return end
  if not meta.full_label then
    meta.full_label = meta.text .. (meta.author ~= "" and "   " .. meta.author or "")
      .. (meta.date ~= "" and "   " .. meta.date or "")
  end
  return meta.full_label, math.max(list.position.x, lx), ly
end

function GitView:draw_history_tab(tab, x, y)
  local top = self:history_commits_y()
  local list = self:pane_view("history-list")
  list.position.x, list.position.y = x, top
  list.size.x, list.size.y = math.max(0, self.position.x + self.size.x - x - style.padding.x),
    self.position.y + self.size.y - top - style.padding.y
  list:draw()
  local label, lx, ly = self:history_overflow_label(list)
  if label then core.root_panel:defer_draw(draw_history_label, list, label, lx, ly) end
end

function GitView:layout_diff_tab(tab, x)
  local list = self:pane_view("file-list")
  list.position.x, list.position.y = x, self.position.y
  list.size.x, list.size.y = math.max(0, self.position.x + self.size.x - x - style.padding.x),
    math.max(0, self.size.y - style.padding.y)
  if not tab.file_scroll_applied then
    list.scroll.y = tab.file_scroll or 0
    list.scroll.to.y = list.scroll.y
    tab.file_scroll_applied = true
  end
  return list
end

local function draw_diff_status(text, color, x, y)
  local font = style.view_text_font
  local pad_x = style.padding.x * 0.75
  local pad_y = style.padding.y * 0.5
  local width = font:get_width(text) + pad_x * 2
  local height = font:get_height() + pad_y * 2
  renderer.draw_rect(x, y, width, height, style.background)
  renderer.draw_rect(x, y + height - SCALE, width, SCALE, style.divider)
  renderer.draw_text(font, text, x + pad_x, y + pad_y, color)
end

function GitView:draw_diff_tab(tab, x, y)
  local list = self:layout_diff_tab(tab, x)
  list:draw()
  local diff_x, diff_y = x, y

  if tab.loading_file then
    if self:file_loading_indicator_visible(tab) then
      draw_diff_status(
        "Loading file diff...", style.dim,
        diff_x + style.padding.x, diff_y + style.padding.y
      )
    end
    return
  end
  if tab.file_error then
    draw_diff_status(
      "Git error: " .. tostring(tab.file_error.message or tab.file_error.kind or tab.file_error),
      style.error, diff_x + style.padding.x, diff_y + style.padding.y
    )
    return
  end
  if tab.non_text then
    if selected_file_is_image(tab) then
      if tab.binary_loading then
        draw_diff_status(
          "Loading image comparison...", style.dim,
          diff_x + style.padding.x, diff_y + style.padding.y
        )
      elseif tab.binary_error then
        draw_diff_status(
          "Image error: " .. tostring(tab.binary_error.message or tab.binary_error.kind or tab.binary_error),
          style.error, diff_x + style.padding.x, diff_y + style.padding.y
        )
      end
      return
    end
    draw_diff_status(
      tab.non_text.message or "This file cannot use the text Diff View",
      style.dim, diff_x + style.padding.x, diff_y + style.padding.y
    )
    return
  end
end

function GitView:draw()
  self:draw_background(style.background)
  local x = self.position.x + style.padding.x
  local y = self.position.y + style.padding.y
  local tab = self:model_tab()
  if not tab then
    renderer.draw_text(style.view_text_font, "Git tab is no longer available", x, y, style.dim)
  elseif tab.kind == "commit_diff" then
    self:draw_diff_tab(tab, x, y)
  elseif tab.kind == "file_history" then
    self:draw_history_tab(tab, x, y)
  else
    self:draw_log_tab(self.model:log_tab(), x, y)
  end
end

return GitView
