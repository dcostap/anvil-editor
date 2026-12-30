local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local color_theme = require "core.color_theme"
local tab = require "core.tab"
local numbered_panes = require "core.numbered_panes"
local system_icons = require "core.system_icons"
local View = require "core.view"

local TitleBar = View:extend()

local CAPTION_COUNT = 3
local DRAG_THRESHOLD = 6
local DRAG_SCROLL_EDGE = 28
local DRAG_SCROLL_INTERVAL = 0.12
-- Text metrics and layout geometry can differ by a subpixel at fractional
-- Zoom. Keep one pixel outside content-sized labels and ignore subpixel noise.
local TEXT_FIT_RESERVE = 1
local TEXT_OVERFLOW_TOLERANCE = 0.5
local function tab_group_gap() return math.max(4, math.floor(8 * SCALE)) end
local caption_glyphs = {
  "\238\164\161", -- U+E921 ChromeMinimize
  "\238\164\162", -- U+E922 ChromeMaximize
  "\238\164\163", -- U+E923 ChromeRestore
  "\238\162\187", -- U+E8BB ChromeClose
}
local SIDEBAR_GLYPH = "\238\156\128" -- U+E700 GlobalNavigationButton

local function panes()
  return core.panes or require "core.panes"
end

local function simple_menu() return require "core.simple_menu" end
local function context_menu() return require "core.context_menu" end

local function window_frame_metrics()
  if core.window and system.get_window_frame_metrics then
    return system.get_window_frame_metrics(core.window)
  end
end

local function bar_height()
  local _, native_height = window_frame_metrics()
  return math.max(style.font:get_height() + style.padding.y * 2, math.floor(native_height or 32 * SCALE))
end

local function caption_width()
  local native_width = window_frame_metrics()
  return math.floor(math.max(native_width or 0, 46 * SCALE))
end

local function project_name()
  return core.get_window_title()
end

local function project_title_font()
  return style.get_small_font(style.view_text_font)
end

local function contains(rect, x, y)
  return rect and x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h
end

local function draw_centered_text(font, text, rect, color)
  local width = font:get_width(text)
  local height = font:get_height()
  renderer.draw_text(font, text, rect.x + math.max(0, (rect.w - width) / 2),
    rect.y + math.floor((rect.h - height) / 2), color)
end

-- Windows draws its caption buttons with the system icon font at 10 px.
local function get_caption_font()
  return system_icons.font(10 * SCALE)
end

local function draw_glyph_line(x, y, w, h, color)
  renderer.draw_rect(math.floor(x), math.floor(y),
    math.max(1, math.floor(w)), math.max(1, math.floor(h)), color)
end

-- Three bars: the shell's Project Sidebar toggle.
local function draw_sidebar_glyph(rect, color)
  local font = get_caption_font()
  if font then
    draw_centered_text(font, SIDEBAR_GLYPH, rect, color)
    return
  end
  local width, line = math.floor(12 * SCALE), math.max(1, math.floor(SCALE))
  local x = math.floor(rect.x + (rect.w - width) / 2)
  local y = math.floor(rect.y + rect.h / 2)
  for row = -1, 1 do draw_glyph_line(x, y + row * math.floor(4 * SCALE), width, line, color) end
end

local function draw_caption_glyph(index, rect, color)
  local font = get_caption_font()
  local glyph = index == 1 and caption_glyphs[1]
    or index == 2 and caption_glyphs[core.window_mode == "maximized" and 3 or 2]
    or caption_glyphs[4]
  if font and glyph then
    draw_centered_text(font, glyph, rect, color)
    return
  end
  local scale = math.max(1, math.floor(SCALE))
  local width = math.floor(10 * SCALE)
  local height = math.floor(10 * SCALE)
  local x = math.floor(rect.x + (rect.w - width) / 2)
  local y = math.floor(rect.y + (rect.h - height) / 2)
  if index == 1 then
    draw_glyph_line(x, y + height - SCALE, width, scale, color)
  elseif index == 2 and core.window_mode ~= "maximized" then
    draw_glyph_line(x, y, width, scale, color)
    draw_glyph_line(x, y + height - scale, width, scale, color)
    draw_glyph_line(x, y, scale, height, color)
    draw_glyph_line(x + width - scale, y, scale, height, color)
  elseif index == 2 then
    local offset = math.floor(3 * SCALE)
    draw_glyph_line(x + offset, y, width - offset, scale, color)
    draw_glyph_line(x + width - scale, y, scale, height - offset, color)
    draw_glyph_line(x + offset, y + height - offset - scale, width - offset, scale, color)
    draw_glyph_line(x, y + offset, width - offset, scale, color)
    draw_glyph_line(x, y + height - scale, width - offset, scale, color)
    draw_glyph_line(x, y + offset, scale, height - offset, color)
    draw_glyph_line(x + width - offset - scale, y + offset, scale, height - offset, color)
  else
    for i = 0, width do
      draw_glyph_line(x + i, y + i, scale, scale, color)
      draw_glyph_line(x + width - i, y + i, scale, scale, color)
    end
  end
end

local function fit_text(font, text, max_width)
  if max_width <= 0 then return "" end
  if font:get_width(text) <= max_width + TEXT_OVERFLOW_TOLERANCE then return text end
  local ellipsis = "…"
  if font:get_width(ellipsis) > max_width + TEXT_OVERFLOW_TOLERANCE then return "" end
  local low, high = 0, text:ulen()
  while low < high do
    local middle = math.ceil((low + high) / 2)
    if font:get_width(text:usub(1, middle) .. ellipsis)
      <= max_width + TEXT_OVERFLOW_TOLERANCE
    then
      low = middle
    else
      high = middle - 1
    end
  end
  return text:usub(1, low) .. ellipsis
end

local function pane_name(pane)
  local view = pane.current_view
  return view.get_name and view:get_name() or "View"
end

local function pane_label(number, pane)
  return number and string.format("%d %s", number, pane_name(pane)) or pane_name(pane)
end

function TitleBar.pane_marker_font()
  local size = math.max(common.round(8 * SCALE), common.round(style.font:get_size() * 0.8))
  return style.get_scaled_font(style.prose_heading_font, size)
end

local function draw_pane_label(number, pane, rect, name_color)
  local opts = tab.bar_fonts()
  opts.name_color, opts.clock = name_color, system.get_time()
  tab.draw(tab.describe(pane, number), rect.x, rect.y, rect.w, rect.h, opts)
end

local function preferred_tab_width(number, pane, row_height)
  return tab.bar_width(tab.describe(pane, number), row_height)
end

-- The Title Bar shows Tabs only when they are enabled and no Project Sidebar shows them.
local function tabs_shown()
  return not config.hide_tabs and system.get_window_content_x() <= 0
end

local draw_tab_tile = tab.draw_tile

function TitleBar:__tostring() return "TitleBar" end

function TitleBar:new()
  TitleBar.super.new(self)
  self.visible = true
  self.hovered_entry = nil
  self.hovered_caption = nil
  self.pressed_caption = nil
  self.pressed_pane = nil
  self.dragged_pane = nil
  self.drag_target = nil
  self.entries = {}
  self.caption_rects = {}
  self.menu_rects = {}
  self.tab_scroll = 0
  self.tab_scroll_target = 0
  self.tab_scroll_max = 0
end

function TitleBar:get_pane_entries()
  local result = {}
  local active = panes().active()
  local visible = panes().visible_group()
  local ordered = panes().navigable()
  local numbers = numbered_panes.local_numbers()
  for i, pane in ipairs(ordered) do
    local geometry = self.entries[i] or {}
    result[i] = {
      pane = pane,
      number = numbers[pane.id],
      label = pane_label(numbers[pane.id], pane),
      active = pane == active,
      visible = pane.group == visible,
      x = geometry.x,
      y = geometry.y,
      w = geometry.w,
      h = geometry.h,
      group_start = i == 1 or ordered[i - 1].group ~= pane.group,
    }
  end
  return result
end

function TitleBar:update_geometry()
  local h = self.size.y
  local button_width = caption_width()
  local caption_start = self.position.x + self.size.x - button_width * CAPTION_COUNT
  self.caption_rects = {}
  local shell_x, shell_y, shell_w, shell_h = system.get_window_controls()
  self.shell_controls = shell_x and {x = shell_x, y = shell_y, w = shell_w, h = shell_h} or nil
  -- The shell reports its controls in surface coordinates, like the Project's own layout.
  if self.shell_controls then caption_start = shell_x end
  for i = 1, self.shell_controls and 0 or CAPTION_COUNT do
    self.caption_rects[i] = {
      x = caption_start + (i - 1) * button_width,
      y = self.position.y,
      w = button_width,
      h = h,
    }
  end

  -- Inside the shell, the Title Bar starts with the Project Sidebar toggle.
  self.sidebar_toggle_rect = self.shell_controls
    and {x = self.position.x, y = self.position.y, w = math.min(h, math.max(0, caption_start - self.position.x)), h = h}
    or nil
  local project_x = self.position.x + (self.sidebar_toggle_rect and self.sidebar_toggle_rect.w or 0)
  local project_font = project_title_font()
  local project_width = math.min(220 * SCALE, math.ceil(
    project_font:get_width(project_name()) + style.padding.x * 2 + TEXT_FIT_RESERVE
  ))
  self.project_rect = {
    x = project_x,
    y = self.position.y,
    w = self.shell_controls and math.min(project_width, math.max(0, caption_start - project_x)) or project_width,
    h = h,
  }
  local start_x = self.project_rect.x + self.project_rect.w
  -- Simple Mode's Menu Bar follows the Project name, so it shows also while the Sidebar is hidden. A gap on each
  -- side keeps it apart from the name and the Tabs.
  self.menu_rects = {}
  if config.simple_mode then
    local x = start_x + style.padding.x
    for i, menu in ipairs(simple_menu().MENUS) do
      local w = math.min(math.ceil(style.font:get_width(menu.label) + style.padding.x * 1.5),
        math.max(0, caption_start - x))
      self.menu_rects[i] = {x = x, y = self.position.y, w = w, h = h}
      x = x + w
    end
    start_x = math.min(caption_start, x + style.padding.x)
  end
  local available = math.max(0, caption_start - start_x)
  self.tab_lane = { x = start_x, y = self.position.y, w = available, h = h }
  local ordered = tabs_shown() and panes().ordered() or {}
  local count = #ordered
  self.entries = {}
  if count > 0 and available > 0 then
    local widths, starts, total = {}, {}, 0
    local numbers = numbered_panes.local_numbers()
    for i, pane in ipairs(ordered) do
      if i > 1 and ordered[i - 1].group ~= pane.group then total = total + tab_group_gap() end
      starts[i] = total
      widths[i] = preferred_tab_width(numbers[pane.id], pane, h)
      total = total + widths[i]
    end
    self.tab_scroll_max = math.max(0, total - available)
    local active = panes().active()
    if active ~= self.last_active_pane or available ~= self.last_lane_width then
      self.last_active_pane = active
      self.last_lane_width = available
      local active_index = panes().number(active)
      if active_index then
        local left = starts[active_index]
        local right = left + widths[active_index]
        self.tab_scroll_target = common.clamp(self.tab_scroll_target,
          math.min(left, right - available), left)
      end
    end
    self.tab_scroll_target = common.clamp(self.tab_scroll_target, 0, self.tab_scroll_max)
    self.tab_scroll = common.clamp(self.tab_scroll, 0, self.tab_scroll_max)
    for i = 1, count do
      local x = start_x + starts[i] - self.tab_scroll
      if x < start_x + available and x + widths[i] > start_x then
        self.entries[i] = { x = x, y = self.position.y, w = widths[i], h = h }
      end
    end
  else
    self.tab_scroll, self.tab_scroll_target, self.tab_scroll_max = 0, 0, 0
  end
end

function TitleBar:configure_hit_test(enabled)
  if not core.window or not system.set_window_hit_test then return end
  if enabled == nil then enabled = self.visible end
  if not enabled then
    if self.hit_test_signature ~= "disabled" then
      self.hit_test_signature = "disabled"
      system.set_window_hit_test(core.window)
    end
    return
  end
  -- The first client region holds the Menu Bar and the Tabs after it. The Project name between the toggle and the
  -- Menu Bar still drags the Window.
  local interactive_x, interactive_right
  for _, rect in ipairs(self.menu_rects) do
    interactive_x = math.min(interactive_x or rect.x, rect.x)
    interactive_right = math.max(interactive_right or rect.x + rect.w, rect.x + rect.w)
  end
  for _, rect in pairs(self.entries) do
    local left = math.max(rect.x, self.tab_lane.x)
    local right = math.min(rect.x + rect.w, self.tab_lane.x + self.tab_lane.w)
    interactive_x = math.min(interactive_x or left, left)
    interactive_right = math.max(interactive_right or right, right)
  end
  local interactive_width = interactive_x and interactive_right - interactive_x or 0
  interactive_x = interactive_x or 0
  local toggle = self.sidebar_toggle_rect
  local toggle_x, toggle_width = toggle and toggle.x or 0, toggle and toggle.w or 0
  local _, _, resize_border = window_frame_metrics()
  local signature = table.concat({
    tostring(core.window), tostring(self.size.y), tostring(interactive_x),
    tostring(interactive_width), tostring(resize_border), tostring(caption_width()),
    tostring(toggle_x), tostring(toggle_width)
  }, ":")
  if signature == self.hit_test_signature then return end
  self.hit_test_signature = signature
  system.set_window_hit_test(core.window, math.floor(self.size.y), caption_width() * CAPTION_COUNT,
    math.floor(resize_border or 8 * SCALE), math.floor(interactive_x), math.floor(interactive_width),
    math.floor(toggle_x), math.floor(toggle_width))
end

-- The shell draws the Window controls, so it needs the Color Theme's colours. Sends them when they change.
function TitleBar:sync_shell_colors()
  if color_theme.same_shell_colors(style, self.shell_colors) then return end
  local colors = color_theme.shell_colors(style)
  self.shell_colors = colors
  local delivered = system.set_shell_colors(colors)
  core.log_quiet("Shell colours sent: delivered=%s background=%s text=%s", tostring(delivered),
    table.concat(colors.background, ","), table.concat(colors.text, ","))
end

function TitleBar:update()
  self.size.y = self.visible and bar_height() or 0
  self:update_geometry()
  if self.shell_controls then self:sync_shell_colors() end
  local previous_scroll = self.tab_scroll
  self:move_towards("tab_scroll", self.tab_scroll_target, 0.25, "scroll")
  if self.tab_scroll ~= previous_scroll then self:update_geometry() end
  if self.mouse_x and self.mouse_y then
    self.hovered_entry = self:entry_at(self.mouse_x, self.mouse_y)
  end
  self:configure_hit_test()
  TitleBar.super.update(self)
end

function TitleBar:entry_at(x, y)
  if not contains(self.tab_lane, x, y) then return end
  for i = 1, #panes().ordered() do
    local rect = self.entries[i]
    if contains(rect, x, y) then return i, rect end
  end
end

function TitleBar:caption_at(x, y)
  for i, rect in ipairs(self.caption_rects) do
    if contains(rect, x, y) then return i, rect end
  end
end

-- The index of the Menu Bar label at the point, or nil.
function TitleBar:menu_at(x, y)
  for i, rect in ipairs(self.menu_rects or {}) do
    if contains(rect, x, y) then return i end
  end
end

-- Opens menu `index` below its label. While it shows, the pointer on another label opens that label's menu.
function TitleBar:open_menu(index)
  local rect = self.menu_rects[index]
  self.open_menu_index = index
  core.log_quiet("Menu Bar: open %s", simple_menu().MENUS[index].label)
  context_menu().open(rect.x, rect.y + rect.h, simple_menu().items(index), {
    button = "left",
    anchor = rect,
    target = self,
    on_mouse_moved = function(x, y)
      local other = self:menu_at(x, y)
      if not other or other == self.open_menu_index then return false end
      self:open_menu(other)
      return true
    end,
  })
  core.redraw = true
end

function TitleBar:get_external_drop_target(x, y)
  if not self.visible or self.size.y <= 0 then return end
  local rect = {
    x = self.position.x, y = self.position.y,
    w = math.max(0, (self.shell_controls and self.shell_controls.x or self.caption_rects[1] and self.caption_rects[1].x
      or self.position.x + self.size.x) - self.position.x), h = self.size.y,
  }
  if contains(rect, x, y) then return { kind = "new", area = "titlebar", rect = rect } end
end

function TitleBar:on_mouse_moved(x, y, ...)
  self.mouse_x, self.mouse_y = x, y
  self.hovered_entry = self:entry_at(x, y)
  self.hovered_caption = self:caption_at(x, y)
  self.hovered_sidebar_toggle = contains(self.sidebar_toggle_rect, x, y)
  self.hovered_menu = self:menu_at(x, y)
  if self.pressed_pane then
    self.drag_x, self.drag_y = x, y
    if not self.dragged_pane and common.distance(
      x, y, self.drag_start_x, self.drag_start_y
    ) >= DRAG_THRESHOLD * SCALE then
      self.dragged_pane = self.pressed_pane
      core.log_quiet("Pane drag: started %s", self.dragged_pane.id)
    end
    if self.dragged_pane then
      local now = system.get_time()
      local lane_left = self.tab_lane.x
      local lane_right = self.caption_rects[1] and self.caption_rects[1].x
        or self.position.x + self.size.x
      if y >= self.position.y and y < self.position.y + self.size.y
      and now - (self.last_drag_scroll or 0) >= DRAG_SCROLL_INTERVAL then
        if x < lane_left + DRAG_SCROLL_EDGE * SCALE and self.tab_scroll_target > 0 then
          self:scroll_tabs(-60 * SCALE)
          self.last_drag_scroll = now
          self:update_geometry()
        elseif x > lane_right - DRAG_SCROLL_EDGE * SCALE and self.tab_scroll_target < self.tab_scroll_max then
          self:scroll_tabs(60 * SCALE)
          self.last_drag_scroll = now
          self:update_geometry()
        end
      end
      self.drag_target = self:resolve_pane_drag_target(x, y)
      core.request_cursor("hand")
      core.redraw = true
      return true
    end
  end
  core.redraw = true
  return TitleBar.super.on_mouse_moved(self, x, y, ...)
end

function TitleBar:on_mouse_left()
  self.mouse_x, self.mouse_y = nil, nil
  self.hovered_entry, self.hovered_caption, self.hovered_sidebar_toggle, self.hovered_menu = nil, nil, false, nil
  if not self.pressed_pane then self.pressed_caption, self.pressed_sidebar_toggle = nil, false end
  core.redraw = true
end

local function group_entry_edge(title, group, placement)
  local edge
  for index, pane in ipairs(panes().ordered()) do
    local rect = pane.group == group and title.entries[index] or nil
    if rect then
      local value = placement == "before" and rect.x or rect.x + rect.w
      edge = edge and (placement == "before" and math.min(edge, value)
        or math.max(edge, value)) or value
    end
  end
  return edge
end

function TitleBar:resolve_pane_drag_target(x, y)
  local source = self.dragged_pane
  if not source then return nil end
  local destination, direction = panes().drop_target_at(x, y)
  if destination then
    if destination == source then return nil end
    -- A View can take the dropped Pane itself, such as SQL results that take another results Pane as Tabs.
    -- Its target has a `rect` to highlight.
    local view = destination.current_view
    local own = view.pane_drop_target and view:pane_drop_target(source, x, y)
    if own then
      own.kind, own.view = "view", view
      return own
    end
    local rect = {
      x = destination.position.x, y = destination.position.y,
      w = destination.size.x, h = destination.size.y,
    }
    if direction == "left" then
      rect.w = rect.w * 0.3
    elseif direction == "right" then
      rect.x, rect.w = rect.x + rect.w * 0.7, rect.w * 0.3
    elseif direction == "up" then
      rect.h = rect.h * 0.3
    elseif direction == "down" then
      rect.y, rect.h = rect.y + rect.h * 0.7, rect.h * 0.3
    else
      rect.x, rect.y = rect.x + rect.w * 0.2, rect.y + rect.h * 0.2
      rect.w, rect.h = rect.w * 0.6, rect.h * 0.6
    end
    return { kind = "work", pane = destination, direction = direction, rect = rect }
  end

  local index, rect = self:entry_at(x, y)
  local target = index and panes().ordered()[index]
  if not target then
    local lane_left = self.tab_lane.x
    local lane_right = self.caption_rects[1] and self.caption_rects[1].x
      or self.position.x + self.size.x
    if y >= self.position.y and y < self.position.y + self.size.y
    and x >= lane_left and x < lane_right then
      local first_index, last_index
      for entry_index in pairs(self.entries) do
        first_index = math.min(first_index or entry_index, entry_index)
        last_index = math.max(last_index or entry_index, entry_index)
      end
      local first_rect = first_index and self.entries[first_index]
      local last_rect = last_index and self.entries[last_index]
      local placement = first_rect and x < first_rect.x and "before"
        or last_rect and x >= last_rect.x + last_rect.w and "after" or nil
      local boundary_index = placement == "before" and first_index or last_index
      target = boundary_index and panes().ordered()[boundary_index] or nil
      if target and placement then
        return {
          kind = "group-boundary", pane = target, placement = placement,
          indicator_x = group_entry_edge(self, target.group, placement),
        }
      end
    end
    return nil
  end
  if target == source then return nil end
  if target.group == source.group then
    local placement = x < rect.x + rect.w / 2 and "before" or "after"
    return {
      kind = "reorder", pane = target,
      direction = placement == "before" and "left" or "right",
      indicator_x = placement == "before" and rect.x or rect.x + rect.w,
    }
  end
  local placement = x < rect.x + rect.w / 2 and "before" or "after"
  return {
    kind = "group-boundary", pane = target, placement = placement,
    indicator_x = group_entry_edge(self, target.group, placement),
  }
end

function TitleBar:apply_pane_drag_target(target)
  local source = self.dragged_pane
  if not source or not target then return nil end
  if target.kind == "work" then
    return panes().drop(source, self.drag_x, self.drag_y)
  elseif target.kind == "view" then
    return target.view:accept_pane_drop(source, target)
  elseif target.kind == "reorder" then
    return panes().reorder(source, target.pane, target.direction)
  elseif target.kind == "group-boundary" then
    return panes().move_to_group_boundary(source, target.pane, target.placement)
  end
end

-- A Tab that the Project Sidebar drags over this Project: the same overlay and drop as a Tab dragged from here.
-- `pane` is nil when the Tab belongs to another Project. `phase` is "move", "drop" or "leave".
function TitleBar:sidebar_pane_drag(pane, phase, x, y)
  if not pane or phase == "leave" then
    if self.sidebar_dragging then
      self.sidebar_dragging = false
      self:clear_pane_drag("cancelled")
    end
    return
  end
  self.sidebar_dragging = true
  self.dragged_pane, self.drag_x, self.drag_y = pane, x, y
  self.drag_target = self:resolve_pane_drag_target(x, y)
  core.redraw = true
  if phase == "drop" then
    -- A dropped Snoozed Pane wakes first, so a swap cannot put the other Pane in its Snoozed group. The Sidebar's
    -- own wake request can arrive later.
    if self.drag_target and pane.group.snoozed then require("core.snoozed_panes").wake(pane) end
    local outcome = self:apply_pane_drag_target(self.drag_target)
    self.sidebar_dragging = false
    self:clear_pane_drag(outcome and "dropped" or "cancelled")
  end
end

function TitleBar:clear_pane_drag(outcome)
  local dragged = self.dragged_pane
  self.pressed_pane = nil
  self.dragged_pane = nil
  self.drag_target = nil
  self.drag_start_x, self.drag_start_y = nil, nil
  self.drag_x, self.drag_y = nil, nil
  self.last_drag_scroll = nil
  if dragged then
    core.log_quiet("Pane drag: finished %s outcome=%s", dragged.id, tostring(outcome))
  end
  core.request_cursor("arrow")
  core.redraw = true
end

local function perform_caption(index)
  if index == 1 then
    if core.window then system.set_window_mode(core.window, "minimized") end
  elseif index == 2 then
    if core.window then
      local mode = core.window_mode == "maximized" and "normal" or "maximized"
      system.set_window_mode(core.window, mode)
    end
  elseif index == 3 then
    core.quit()
  end
end

local icons = require("core.context_menu").icons

-- The Context Menu items of a Pane's Tab. Each command gets the Pane or its file, so the Tab does not take the focus.
local function tab_menu(pane)
  local args, view = { pane }, pane.current_view
  local items = {
    { label = "Close", icon = icons.close, command = "pane:close", args = args },
    { label = "Close Others", icon = icons.close_others, command = "pane:close_others", args = args },
    { label = "Reopen Closed Pane", icon = icons.reopen, command = "core:reopen_last_closed_pane" },
    "-",
    { label = "Split Right", icon = icons.split_right, command = "pane:copy_view_to_split_right", args = args },
    { label = "Split Down", icon = icons.split_down, command = "pane:copy_view_to_split_down", args = args },
    "-",
    { label = "Copy Agent Address", icon = icons.path, command = "pane:copy_agent_address", args = args,
      detail = require("core.agent_name").for_terminal(view.session_id) },
    { label = "Copy Terminal Address", icon = icons.path, command = "pane:copy_terminal_address", args = args },
  }
  local target = require("core.file_context").view_path_target(view.get_focus_view and view:get_focus_view() or view)
  if target then
    local file = { target.path }
    for _, item in ipairs {
      { label = "Copy Path", icon = icons.path, command = "editor:copy_absolute_filepath", args = file },
      { label = "Copy Relative Path", icon = icons.path, command = "editor:copy_relative_filepath", args = file },
      { label = "Reveal in Explorer", icon = icons.reveal, command = "editor:reveal_active_file_in_explorer", args = file },
    } do items[#items + 1] = item end
  end
  return view.add_file_commit_items and view:add_file_commit_items(items) or items
end

function TitleBar:on_mouse_pressed(button, x, y, clicks)
  if button == "right" then
    local index, rect = self:entry_at(x, y)
    local pane = index and panes().ordered()[index]
    if pane then
      -- A Tab at the lane's edge shows only in part, and the menu starts at that part.
      local left = math.max(rect.x, self.tab_lane.x)
      local anchor = { x = left, y = rect.y, w = math.min(rect.x + rect.w, self.tab_lane.x + self.tab_lane.w) - left, h = rect.h }
      context_menu().open(x, y, tab_menu(pane), { button = "right", anchor = anchor, target = pane })
    end
    -- The Title Bar is not part of the focused View, so it never shows that View's menu.
    return true
  end
  if button == "middle" then
    local index = self:entry_at(x, y)
    local pane = index and panes().ordered()[index]
    if pane then
      panes().close(pane, { discard = keymap.modkeys["shift"] == true })
      return true
    end
    return false
  end
  if button ~= "left" then return false end
  local caption = self:caption_at(x, y)
  if caption then
    self.pressed_caption = caption
    core.redraw = true
    return true
  end
  if contains(self.sidebar_toggle_rect, x, y) then
    self.pressed_sidebar_toggle = true
    core.redraw = true
    return true
  end
  local menu = self:menu_at(x, y)
  if menu then
    self:open_menu(menu)
    return true
  end
  local index = self:entry_at(x, y)
  if index then
    local pane = panes().ordered()[index]
    if pane then
      self.pressed_pane = pane
      self.drag_start_x, self.drag_start_y = x, y
      self.drag_x, self.drag_y = x, y
      core.redraw = true
    end
    return true
  end
  if clicks == 2 and core.window then
    perform_caption(2)
    return true
  end
  return false
end

function TitleBar:on_mouse_released(button, x, y)
  local pressed = self.pressed_caption
  local released = button == "left" and self:caption_at(x, y) or nil
  self.pressed_caption = nil
  if pressed and released == pressed then perform_caption(pressed) end
  if pressed then core.redraw = true end
  if self.pressed_sidebar_toggle then
    self.pressed_sidebar_toggle = false
    core.redraw = true
    if button == "left" and contains(self.sidebar_toggle_rect, x, y) then
      command.perform("core:toggle_project_sidebar")
    end
    return true
  end
  if self.pressed_pane then
    local source = self.pressed_pane
    local dragged = self.dragged_pane ~= nil
    self.drag_x, self.drag_y = x, y
    local target = dragged and self:resolve_pane_drag_target(x, y) or nil
    local outcome = dragged and self:apply_pane_drag_target(target) or nil
    if not dragged and button == "left" then
      local index = self:entry_at(x, y)
      if index and panes().ordered()[index] == source then outcome = panes().focus(source) end
    end
    self:clear_pane_drag(outcome and "dropped" or "cancelled")
    return true
  end
  return pressed ~= nil or self.hovered_entry ~= nil or self.hovered_caption ~= nil
end

function TitleBar:on_focus_lost()
  self.pressed_caption = nil
  self.pressed_sidebar_toggle = false
  if self.pressed_pane then self:clear_pane_drag("cancelled") end
end

function TitleBar:on_window_configuration()
  self.hit_test_signature = nil
end

function TitleBar:on_scale_change()
  self:on_window_configuration()
end

function TitleBar:scroll_tabs(distance)
  self.tab_scroll_target = common.clamp(self.tab_scroll_target + distance, 0, self.tab_scroll_max)
  core.redraw = true
end

function TitleBar:on_mouse_wheel(y, x)
  if self.size.y <= 0 or self.tab_scroll_max <= 0 then return false end
  local delta = x and x ~= 0 and x or y
  if not delta or delta == 0 then return false end
  self:scroll_tabs(-delta * 60 * SCALE)
  return true
end

function TitleBar:draw_pane_drag()
  local pane = self.dragged_pane
  if not pane then return end
  local target = self.drag_target
  if target and target.rect then
    renderer.draw_rect(
      target.rect.x, target.rect.y, target.rect.w, target.rect.h,
      target.kind == "view" and style.drag_overlay_tab or style.drag_overlay
    )
  elseif target and target.indicator_x then
    local width = math.max(2, math.floor(2 * SCALE))
    renderer.draw_rect(
      target.indicator_x - width / 2, self.position.y + tab.top_inset(),
      width, math.max(1, self.size.y - tab.top_inset()),
      style.drag_overlay_tab
    )
  end

  local number = numbered_panes.local_numbers()[pane.id]
  local width = preferred_tab_width(number, pane, self.size.y)
  local height = self.size.y
  local x = common.clamp(
    (self.drag_x or 0) - width / 2,
    self.position.x,
    math.max(self.position.x, self.position.x + self.size.x - width)
  )
  local y = common.clamp(
    (self.drag_y or 0) - height / 2,
    self.position.y,
    math.max(self.position.y, self.position.y + self.size.y - height)
  )
  draw_tab_tile(x, y, width, height, style.titlebar_tab_hover or style.background2)
  draw_pane_label(number, pane, {
    x = x + style.padding.x, y = y,
    w = math.max(0, width - style.padding.x * 2), h = height,
  }, style.text)
end

function TitleBar:draw_external_drop()
  local root = core.root_panel
  local target = root and root.get_external_drop_target and root:get_external_drop_target()
  if not target or target.area ~= "titlebar" then return end
  local rect = target.rect
  local inset = math.min(3 * SCALE, rect.h / 4)
  local stroke = math.max(1, SCALE)
  local x, y = rect.x + inset, rect.y + inset
  local w, h = math.max(0, rect.w - inset * 2), rect.h - inset * 2
  core.push_clip_rect(rect.x, rect.y, rect.w, rect.h)
  renderer.draw_rect(rect.x, rect.y, rect.w, rect.h, style.titlebar)
  renderer.draw_rounded_rect(x, y, w, h, 6 * SCALE, style.drop_target_accent)
  renderer.draw_rounded_rect(x + stroke, y + stroke, math.max(0, w - stroke * 2),
    math.max(0, h - stroke * 2), 5 * SCALE, style.titlebar)
  renderer.draw_rounded_rect(x + stroke, y + stroke, math.max(0, w - stroke * 2),
    math.max(0, h - stroke * 2), 5 * SCALE, style.drop_target_background)

  local font = style.view_text_font
  local padding = style.padding.x
  local icon_size = math.min(12 * SCALE, h / 2)
  local icon_x, icon_y = x + padding, y + (h - icon_size) / 2
  renderer.draw_rect(icon_x, icon_y + (icon_size - stroke) / 2,
    icon_size, stroke, style.drop_target_accent)
  renderer.draw_rect(icon_x + (icon_size - stroke) / 2, icon_y,
    stroke, icon_size, style.drop_target_accent)
  local label_x = icon_x + icon_size + padding
  local detail_font = project_title_font()
  local detail = "Files · Folders · Text"
  local detail_width = detail_font:get_width(detail)
  local label = "Drop to open in new Panes"
  local show_detail = w > label_x - x + font:get_width(label) + detail_width + padding * 3
  local label_width = math.max(0, x + w - padding - label_x
    - (show_detail and detail_width + padding * 2 or 0))
  renderer.draw_text(font, fit_text(font, label, label_width), label_x,
    y + math.floor((h - font:get_height()) / 2), style.text)
  if show_detail then
    renderer.draw_text(detail_font, detail, x + w - padding - detail_width,
      y + math.floor((h - detail_font:get_height()) / 2), style.dim)
  end
  core.pop_clip_rect()
end

function TitleBar:draw()
  if self.size.y <= 0 then return end
  renderer.draw_rect(self.position.x, self.position.y, self.size.x, self.size.y,
    style.wallpaper_surface(style.titlebar))
  local font = style.font
  local project_font = project_title_font()
  local pane_entries = self:get_pane_entries()
  local toggle = self.sidebar_toggle_rect
  if toggle and toggle.w > 0 then
    if self.hovered_sidebar_toggle then
      renderer.draw_rect(toggle.x, toggle.y, toggle.w, toggle.h,
        self.pressed_sidebar_toggle and style.titlebar_control_pressed or style.titlebar_control_hover)
    end
    draw_sidebar_glyph(toggle, self.hovered_sidebar_toggle and style.text or style.dim)
  end
  local menu_target = context_menu().target()
  local menu_open = menu_target == self and self.open_menu_index
  for i, rect in ipairs(self.menu_rects) do
    if menu_open == i then
      draw_tab_tile(rect.x, rect.y, rect.w, rect.h, style.titlebar_control_pressed)
    elseif self.hovered_menu == i then
      draw_tab_tile(rect.x, rect.y, rect.w, rect.h, style.titlebar_tab_hover)
    end
    draw_centered_text(font, simple_menu().MENUS[i].label, rect, style.text)
  end
  local project_rect = self.project_rect
  local name_width = math.max(0, project_rect.w - style.padding.x * 2)
  common.draw_text(project_font, style.text, fit_text(project_font, project_name(), name_width), "left",
    project_rect.x + style.padding.x, project_rect.y, name_width, project_rect.h)
  core.push_clip_rect(self.tab_lane.x, self.tab_lane.y, self.tab_lane.w, self.tab_lane.h)
  for i, entry in ipairs(pane_entries) do
    local rect = self.entries[i]
    if rect then
      -- A Tab keeps its hover look while its Context Menu shows.
      local hovered = self.hovered_entry == i or menu_target == entry.pane
      if entry.active then
        draw_tab_tile(rect.x, rect.y, rect.w, rect.h,
          style.titlebar_tab_active or style.background)
      end
      if hovered then
        draw_tab_tile(rect.x, rect.y, rect.w, rect.h,
          self.pressed_pane == entry.pane and style.titlebar_control_pressed
            or style.titlebar_tab_hover)
      end
      local label_rect = { x = rect.x + style.padding.x, y = rect.y,
        w = math.max(0, rect.w - style.padding.x * 2), h = rect.h }
      draw_pane_label(entry.number, entry.pane, label_rect,
        (entry.active or entry.visible or hovered) and style.text or style.dim)
    end
  end
  local first_visible, last_visible
  for i, entry in ipairs(pane_entries) do
    local rect = entry.visible and self.entries[i] or nil
    if rect then
      first_visible = first_visible or rect
      last_visible = rect
    end
  end
  if first_visible then
    local height = math.max(2, math.floor(2 * SCALE))
    local left = first_visible.x + tab.side_inset()
    local right = last_visible.x + last_visible.w - tab.side_inset()
    renderer.draw_rect(
      math.floor(left), self.position.y + self.size.y - height,
      math.max(1, math.floor(right - left)), height,
      style.titlebar_group_indicator
    )
  end
  -- Soft edge shadows show that more Tabs continue outside the lane.
  local fade_width = math.min(16 * SCALE, self.tab_lane.w / 2)
  for edge = 1, 2 do
    if (edge == 1 and self.tab_scroll > 0)
      or (edge == 2 and self.tab_scroll < self.tab_scroll_max) then
      for step = 0, math.ceil(fade_width) - 1 do
        local alpha = 220 * (1 - step / fade_width) ^ 2
        local x = edge == 1 and self.tab_lane.x + step
          or self.tab_lane.x + self.tab_lane.w - step - 1
        renderer.draw_rect(x, self.position.y, 1, self.size.y,
          { style.titlebar[1], style.titlebar[2], style.titlebar[3], alpha })
      end
    end
  end
  core.pop_clip_rect()
  local window_focused = not core.window or not system.window_has_focus
    or system.window_has_focus(core.window)
  for i, rect in ipairs(self.caption_rects) do
    local hovered = self.hovered_caption == i
    local pressed = hovered and self.pressed_caption == i
    local background = pressed
      and (i == 3 and style.titlebar_close_pressed or style.titlebar_control_pressed)
      or hovered
      and (i == 3 and style.titlebar_close_hover or style.titlebar_control_hover)
      or nil
    if background then renderer.draw_rect(rect.x, rect.y, rect.w, rect.h, background) end
    local color = hovered and i == 3 and (style.titlebar_close_text or style.text)
      or window_focused and style.text or style.dim
    draw_caption_glyph(i, rect, color)
  end
  self:draw_pane_drag()
  self:draw_external_drop()
end

return TitleBar
