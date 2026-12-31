local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local look = require "core.project_look"
local ui = require "core.ui"
local ui_layout = require "core.ui.layout"
local Kbd = require "core.ui.kbd"

-- The Project Launcher: what the Project area shows while no Pane Group shows. It shows the Project's badge and name,
-- or only the name for Scratch, a row of buttons, and the Guide. Each button opens one of the Project's main Views in
-- a new Pane, or its folder in File Explorer. The Guide is a short tutorial: each row names a thing to do and shows
-- the user's own shortcut for it, and a click runs it. The Launcher scrolls when its area is too short.
-- The Root Panel draws it over the wallpaper and sends it pointer and keyboard input. Keys use the
-- bindings of Dialogs, activation, prompt submission and caret moves.
local launcher = {}

local function open_folder()
  local path = core.root_project().path
  if not common.open_in_system(path) then core.error("Could not open %s in File Explorer", path) end
end

-- `folder` items act on the Project's folder, so the Scratch Project, whose folder holds no work, has none.
-- `local_folder` items need a folder on this PC. `sidebar` items need the Project Sidebar, which a Window without the
-- shell does not have. Simple Mode shows the `simple` items and no `advanced` items.
local BUTTONS = {
  { label = "New File", icon = "\u{F0EED}", command = "editor:open", simple = true },
  { label = "File Tree", icon = "\u{F0645}", command = "filetree:open_at_project_root", folder = true },
  { label = "Terminal", icon = "\u{F018D}", command = "terminal:open_at_project_root", advanced = true },
  { label = "Pi", agent = "pi", command = "terminal:open_pi", advanced = true },
  { label = "Open in OS File Explorer", icon = ui.icons.reveal, run = open_folder, folder = true, local_folder = true },
}

local function panes() return core.panes or require "core.panes" end

-- A `tip` row only teaches: its command needs a Pane, so it cannot run from here. `keys` names a pointer gesture.
-- `ready` tells whether the command has something to act on.
local GUIDE = {
  { title = "Basics",
    { label = "Run any command", command = "fuzzy:open_commands", advanced = true },
    { label = "Find a file", command = "fuzzy:open_files" },
    { label = "Search in all files", command = "fuzzy:open_grep", folder = true },
    { label = "See every shortcut", command = "keyboard_map:open" },
    { label = "Change settings", command = "settings:open" },
  },
  { title = "Terminals and agents",
    { label = "Start Pi", command = "terminal:open_pi", advanced = true },
    { label = "Start Pi beside the current Tab", command = "terminal:open_pi_in_split", tip = true, advanced = true },
    { label = "Open a Terminal", command = "terminal:open_at_current_path", advanced = true },
    { label = "Switch Pi between chat and terminal", command = "terminal:toggle_conversation", tip = true, advanced = true },
    { label = "Go to the agent that needs you", command = "pane:focus_number_1", tip = true, advanced = true },
    { label = "Let agents control Anvil", command = "anvil:mcp_server", advanced = true },
  },
  { title = "Tabs",
    { label = "Go to the next Tab", command = "pane:focus_next", tip = true },
    { label = "Put two Tabs side by side", keys = "Drag", tip = true },
    { label = "Snooze, tag or unload a Terminal", keys = "Right-click", tip = true, sidebar = true, advanced = true },
    { label = "Close a Tab", command = "pane:close", tip = true },
    { label = "Reopen a closed Tab", command = "core:reopen_last_closed_pane", ready = function() return panes().can_reopen() end },
  },
  { title = "Projects",
    { label = "Open a folder as a Project", command = "core:open_project_folder_system_file_picker" },
    { label = "Go to a Project in the Sidebar", command = "core:focus_project_sidebar", sidebar = true },
    { label = "Show or hide the Sidebar", command = "core:toggle_project_sidebar", sidebar = true },
    { label = "See Git changes and history", command = "git:open_log", folder = true },
  },
}

-- `selected` is the keyboard selection. The Launcher starts with none unless the keyboard explicitly enters it.
local state = { selected = nil, buttons = {}, sections = {}, path = nil }

---Whether the Project area shows the Launcher.
function launcher.shown()
  return core.root_project() ~= nil and panes().shown_group() == nil
end

local function reset()
  state.selected, state.hovered, state.pressed = nil, nil, nil
  if state.scroll then state.scroll:reset() end
end

-- Finds the buttons and the Guide's sections that this Project shows, in order.
local function update_items()
  local project = core.root_project()
  local path = project and project.path
  local simple = config.simple_mode
  if state.path == path and state.simple == simple then return end
  state.path, state.simple, state.buttons, state.sections = path, simple, {}, {}
  reset()
  local scratch = path and core.is_scratch_project(path)
  local machine = path and require("core.fs").on_machine(path)
  local function add_shown(items, list)
    for _, item in ipairs(items) do
      if not (item.folder and scratch) and not (item.local_folder and machine)
          and not (item.advanced and simple) and not (item.simple and not simple)
          and (not item.command or command.map[item.command]) then
        list[#list + 1] = setmetatable({}, { __index = item })
      end
    end
    return list
  end
  add_shown(BUTTONS, state.buttons)
  for _, section in ipairs(GUIDE) do
    local rows = add_shown(section, { title = section.title })
    for _, row in ipairs(rows) do row.kbd = Kbd { command = row.command, keys = row.keys } end
    if #rows > 0 then state.sections[#state.sections + 1] = rows end
  end
end

-- Whether a click runs the item now.
local function can_run(item)
  if item.run then return true end
  return not item.tip and command.is_valid(item.command) and (not item.ready or item.ready())
end

local function metrics()
  local font = ui.font()
  return {
    font = font,
    title_font = style.get_scaled_font(style.prose_heading_font, math.floor(30 * SCALE + 0.5)),
    badge_font = style.get_scaled_font(style.view_text_font, math.floor(20 * SCALE + 0.5), "bold"),
    badge = math.floor(44 * SCALE + 0.5),
    title_gap = math.floor(16 * SCALE + 0.5),
    heading_gap = math.floor(28 * SCALE + 0.5),
    button_h = math.floor(36 * SCALE + 0.5),
    pad_x = math.floor(14 * SCALE + 0.5),
    icon_size = math.floor(17 * SCALE + 0.5),
    icon_gap = math.floor(8 * SCALE + 0.5),
    gap = math.floor(6 * SCALE + 0.5),
    radius = math.floor(8 * SCALE + 0.5),
    outline = math.max(1, math.floor(SCALE + 0.5)),
    margin = math.floor(28 * SCALE + 0.5),
    -- The Guide's columns.
    guide_gap = math.floor(32 * SCALE + 0.5),
    column_w = math.floor(390 * SCALE + 0.5),
    column_gap = math.floor(24 * SCALE + 0.5),
    section_gap = math.floor(20 * SCALE + 0.5),
    title_h = math.floor(28 * SCALE + 0.5),
    row_h = math.floor(32 * SCALE + 0.5),
    row_pad = math.floor(12 * SCALE + 0.5),
  }
end

-- The Project as the Project Sidebar shows it, for its badge and name.
local function project_record()
  local path = core.root_project().path
  return { path = require("core.machine_project").root_key(path), scratch = core.is_scratch_project(path), state = "ready", exists = true }
end

-- Everything that the Launcher shows, as the child of its Scroll. `shown` lists the items in Tab order.
local Content = ui_layout.Node:extend()

-- Places the buttons and the Guide below `y`, in the middle of the width. The buttons wrap to more rows when the area
-- is narrow. The Guide takes two columns when they fit, and each section goes into the shorter one. Returns the bottom.
local function place_items(self, x, y, w)
  local m = self.m
  local shown = {}
  self.shown = shown
  local rows, row = {}, nil
  for _, item in ipairs(state.buttons) do
    item.w = math.min(w, m.font:get_width(item.label) + m.icon_size + m.icon_gap + 2 * m.pad_x)
    item.h = m.button_h
    if not row or row.w + m.gap + item.w > w then
      row = { w = item.w }
      rows[#rows + 1] = row
    else
      row.w = row.w + m.gap + item.w
    end
    row[#row + 1] = item
    shown[#shown + 1] = item
  end
  for _, r in ipairs(rows) do
    local item_x = math.floor(x + (w - r.w) / 2)
    for _, item in ipairs(r) do
      item.x, item.y = item_x, y
      item_x = item_x + item.w + m.gap
    end
    y = y + m.button_h + m.gap
  end
  y = y + m.guide_gap - m.gap

  local count = 2 * m.column_w + m.column_gap <= w and #state.sections > 1 and 2 or 1
  local column_w = math.min(w, m.column_w)
  local left = math.floor(x + (w - count * column_w - (count - 1) * m.column_gap) / 2)
  local bottoms = { y, count == 2 and y or math.huge }
  for _, section in ipairs(state.sections) do
    local column = bottoms[2] < bottoms[1] and 2 or 1
    local column_x = left + (column - 1) * (column_w + m.column_gap)
    local row_y = bottoms[column] + m.title_h
    local first_y = row_y
    for _, item in ipairs(section) do
      item.runs = can_run(item)
      item.kbd_w = item.kbd:content_width()
      -- A row that cannot run and has no shortcut tells nothing.
      item.visible = (item.runs or item.kbd_w > 0) and (not item.sidebar or system.is_hosted_surface())
      if item.visible then
        item.x, item.y, item.w, item.h = column_x, row_y, column_w, m.row_h
        item.kbd:place(column_x + column_w - m.row_pad - item.kbd_w, row_y, item.kbd_w, m.row_h)
        shown[#shown + 1] = item
        row_y = row_y + m.row_h
      end
    end
    section.visible = row_y > first_y
    section.x, section.y = column_x, bottoms[column]
    if section.visible then bottoms[column] = row_y + m.section_gap end
  end
  return math.max(bottoms[1], count == 2 and bottoms[2] or 0) - m.section_gap
end

function Content:content_height(w)
  self.m = metrics()
  local m = self.m
  -- The Scroll measures before it scrolls to the selection, so the items keep their last places here.
  local top = self.top or 0
  return place_items(self, self.x, top + m.badge + m.heading_gap, w) - top + 2 * m.margin
end

-- The Scroll makes the content at least as tall as the area. It then stands a little above the middle.
function Content:place(x, y, w, h)
  local height = self:content_height(w)
  Content.super.place(self, x, y, w, h)
  local m = self.m
  self.top = math.floor(y + m.margin + (h - height) * 0.45)
  place_items(self, x, self.top + m.badge + m.heading_gap, w)
end

-- The items that the keyboard and the pointer can choose.
function Content:collect(list)
  for _, item in ipairs(self.shown) do
    if can_run(item) then list[#list + 1] = item end
  end
end

-- Places the Launcher in the content area. Returns its Scroll and its content.
local function layout()
  update_items()
  local rect = core.root_panel.content_rect
  state.scroll = state.scroll or ui_layout.Scroll { Content() }
  local margin = math.floor(16 * SCALE + 0.5)
  ui.layout_focus = state.selected
  state.scroll:place(rect.x + margin, rect.y, math.max(1, rect.w - 2 * margin), rect.h)
  ui.layout_focus = nil
  return state.scroll, state.scroll:child()
end

---The buttons and the Guide's rows that this Project shows, in order. Each has its `label` and its rect `x`, `y`,
---`w`, `h`. A row of the Guide has its key caps in `kbd`.
function launcher.items()
  local _, content = layout()
  return content.shown
end

local function item_at(x, y)
  if not launcher.shown() then return nil end
  local scroll = layout()
  if y < scroll.y or y >= scroll.y + scroll.h then return nil end
  for _, item in ipairs(scroll.controls) do
    if x >= item.x and y >= item.y and x < item.x + item.w and y < item.y + item.h then return item end
  end
end

local function activate(item)
  core.log_quiet("Project Launcher: %s", item.label)
  if item.run then
    item.run()
  else
    command.perform_with_context(item.command, { placement = "new" })
  end
  return true
end

---The Launcher has the keyboard when this Project has it and no other View takes it.
local function has_keyboard()
  local root = core.root_panel
  return core.active_window == core.window and system.window_has_focus(core.window)
    and not root:modal_input_owner() and root:keyboard_target() == nil
end

-- Draws the background and outline of an item. Returns the color of its text, which is `color` at rest.
local function draw_item(item, m, focused, color)
  local x, y, w, h, r = item.x, item.y, item.w, item.h, m.radius
  local hover = ui.approach(item, "hover_amount", item == state.hovered and 1 or 0, 30)
  -- The keyboard selection is a thin, faint accent outline. It fades as it moves, so it stays quiet.
  local selected = ui.approach(item, "selected_amount", focused and item == state.selected and 1 or 0, 30)
  if selected > 0 then
    ui.draw_rounded_outline(x, y, w, h, r, m.outline, ui.fade(style.accent, 0.5 * selected))
  end
  if item == state.pressed and item == state.hovered then
    renderer.draw_rounded_rect(x, y, w, h, r, style.button_pressed)
  elseif hover > 0 then
    renderer.draw_rounded_rect(x, y, w, h, r, ui.fade(style.button, hover))
  end
  return ui.mix(color, style.text, math.max(selected, hover))
end

function Content:draw_node()
  local m = self.m
  local project = project_record()
  local badge_w = project.scratch and 0 or m.badge + m.title_gap
  local name = ui.fit_text(m.title_font, look.name(project), math.max(0, self.w - badge_w))
  local heading_w = badge_w + m.title_font:get_width(name)
  local hx = math.floor(self.x + (self.w - heading_w) / 2)
  if not project.scratch then look.draw_badge(project, hx, self.top, m.badge, m.badge_font, style.background) end
  common.draw_text(m.title_font, style.text, name, "left", hx + badge_w, self.top, 0, m.badge)
  local focused = has_keyboard()
  for _, item in ipairs(state.buttons) do
    local color = draw_item(item, m, focused, style.card_text)
    local icon_x = item.x + m.pad_x
    local y, h = item.y, item.h
    local cy = y + h / 2
    if item.agent then
      -- The mark fills its square, so it draws smaller than the glyphs, which leave a margin in their cell.
      local size = math.floor(m.icon_size * 0.8)
      require("core.agent_icons").draw_mark(item.agent, icon_x + (m.icon_size - size) / 2, cy - size / 2, size)
    else
      local font = style.get_scaled_font(style.menu_icon_font, math.floor(m.icon_size * 1.7))
      common.draw_text(font, color, item.icon, "center", icon_x - m.icon_size / 2, y, m.icon_size * 2, h)
    end
    common.draw_text(m.font, color, item.label, "left", icon_x + m.icon_size + m.icon_gap, y, 0, h)
  end
  for _, section in ipairs(state.sections) do
    if section.visible then
      common.draw_text(ui.role_font("strong"), style.text, section.title, "left",
        section.x + m.row_pad, section.y, 0, m.title_h)
      for _, item in ipairs(section) do
        if item.visible then
          -- A row that a click runs is brighter than a row that only teaches.
          local color = draw_item(item, m, focused, item.runs and style.text or style.card_text)
          local label = ui.fit_text(m.font, item.label, item.w - item.kbd_w - 3 * m.row_pad)
          common.draw_text(m.font, color, label, "left", item.x + m.row_pad, item.y, 0, item.h)
          item.kbd:draw_node()
        end
      end
    end
  end
end

function launcher.draw()
  -- A scroll moves the items below a resting pointer.
  if state.mouse_x then state.hovered = item_at(state.mouse_x, state.mouse_y) end
  layout():draw_node()
end

local function set_hovered(item)
  if state.hovered ~= item then
    state.hovered = item
    core.redraw = true
  end
end

function launcher.on_mouse_moved(x, y)
  local item = item_at(x, y)
  state.mouse_x, state.mouse_y = x, y
  set_hovered(item)
  core.request_cursor(item and "hand" or "arrow")
end

function launcher.on_mouse_wheel(x, y, dy)
  return launcher.shown() and layout():on_wheel(x, y, dy)
end

function launcher.on_mouse_left()
  state.mouse_x, state.mouse_y = nil, nil
  set_hovered(nil)
end

function launcher.on_mouse_pressed(button, x, y)
  local item = button == "left" and item_at(x, y)
  if not item then return false end
  state.pressed = item
  core.redraw = true
  return true
end

function launcher.on_mouse_released(button, x, y)
  local pressed = state.pressed
  if button ~= "left" or not pressed then return false end
  state.pressed = nil
  core.redraw = true
  if item_at(x, y) == pressed then activate(pressed) end
  return true
end

local function select(item)
  state.selected = item
  core.redraw = true
  return true
end

-- Selects the next or previous item, and wraps at the ends. Without a selection, any move selects the first button.
local function step(delta)
  local items = layout().controls
  if #items == 0 then return false end
  for index, item in ipairs(items) do
    if item == state.selected then return select(items[(index - 1 + delta) % #items + 1]) end
  end
  return select(items[1])
end

-- Selects the nearest item in a direction. Items in the same row or column go first.
local function move(dx, dy)
  local scroll = layout()
  local from = state.selected
  if not from then return step(1) end
  -- The space between two items along one axis. It is negative when they overlap.
  local function space(a, a_size, b, b_size) return math.max(b - (a + a_size), a - (b + b_size)) end
  local best, best_score
  for _, item in ipairs(scroll.controls) do
    local ahead = dx ~= 0 and (item.x - from.x) * dx or dy ~= 0 and (item.y - from.y) * dy
    if ahead > 0 then
      local across = math.max(0, space(from.x, from.w, item.x, item.w))
      local down = math.max(0, space(from.y, from.h, item.y, item.h))
      local score = ahead + 4 * (dx ~= 0 and down or across)
      if not best or score < best_score then best, best_score = item, score end
    end
  end
  if best then return select(best) end
  -- Nothing else to select there. Show the end of the content.
  if dy ~= 0 then
    scroll.scroll_to = dy > 0 and scroll:max_scroll() or 0
    core.redraw = true
  end
  return true
end

---Forgets the selection, hover, press and scroll while the Launcher does not show, so it shows again with none.
launcher.hide = reset

---Selects the first button when a keyboard action enters this Project without a Pane.
function launcher.focus_from_keyboard()
  if not launcher.shown() then return false end
  state.selected = nil
  if not step(1) then return false end
  core.log_quiet("Project Launcher: keyboard entry selected the first button")
  return true
end

function launcher.on_key_pressed(key, event)
  if not launcher.shown() or keymap.is_modifier_key(key) then return false end
  update_items()
  for _, name in ipairs(keymap.map[keymap.stroke_for_event(key, event)] or {}) do
    if name == "dialog:confirm" or name == "core:activate_point_of_interest" or name == "core:submit_prompt" then
      return state.selected and can_run(state.selected) and activate(state.selected) or false
    end
    if name == "dialog:focus_next" then return step(1) end
    if name == "dialog:focus_previous" then return step(-1) end
    if name == "core:move_to_next_char" then return move(1, 0) end
    if name == "core:move_to_previous_char" then return move(-1, 0) end
    if name == "core:move_to_next_line" then return move(0, 1) end
    if name == "core:move_to_previous_line" then return move(0, -1) end
  end
  return false
end

return launcher
