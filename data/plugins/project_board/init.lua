-- mod-version:3
-- The Project Board: the agent sessions of a Project as cards, in a column for each Tab Group. It takes the place of the
-- Project Launcher while the Project has a session. Beside the columns it shows the work that the main branch does not
-- have yet, or the Conversation of the card that the user opened.
local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local context_menu = require "core.context_menu"
local json = require "core.json"
local keymap = require "core.keymap"
local launcher = require "core.project_launcher"
local panes = require "core.panes"
local tab_groups = require "core.tab_groups"
local wakeup = require "core.wakeup"
local worker_pool = require "core.worker_pool"
local ui = require "core.ui"
local conversations = require "plugins.pi_conversation"
local unmerged = require "plugins.git.unmerged"
local cards = require "plugins.project_board.cards"

local board = {
  -- What each session said last, and when the user read one here, by Terminal Session ID.
  replies = {}, read = {},
  -- The cards and columns of this frame, the places that take a click, and how each part moves.
  cards = {}, columns = {}, zones = {count = 0}, places = {}, fades = {}, scroll = {x = 0, to = 0, max = 0}, column_scroll = {},
}

local SNOOZE_HOURS = {1, 4, 24, 72, 168}
local GIT_PAUSE = 30
local DRAG_DISTANCE = 5

---Whether the board shows in place of the Project Launcher.
function board.shown()
  return launcher.shown() and not config.simple_mode and cards.any()
end

local function redraw() core.redraw = true end

------------------------------------------------------------------------------------------------------------------
-- Data

local function read_replies()
  if board.reply_job then return end
  local list = {}
  for _, card in ipairs(board.cards) do
    if card.app == "pi" and card.session and not card.view:shell_machine() then list[#list + 1] = card.session end
  end
  if #list == 0 then return end
  local known = {}
  for id, reply in pairs(board.replies) do known[id] = reply.stamp end
  local function done() board.reply_job = nil end
  board.reply_job = worker_pool.system():submit {kind = "core.workers.agent_replies", priority = "background",
    payload = {userdir = USERDIR, sessions = list, known = known},
    on_result = function(message)
      for id, reply in pairs(message.payload.changed) do board.replies[id] = reply; redraw() end
    end,
    on_complete = done, on_error = done, on_cancelled = done}
end

---Reads the work that is not in the main branch again.
function board.read_git()
  local project = core.root_project()
  if not project or board.git_busy or core.is_scratch_project(project.path) then return end
  if require("core.fs").on_machine(project.path) then return end
  board.git_busy, board.git_next = true, system.get_time() + GIT_PAUSE
  unmerged.load(project.path, function(overview)
    board.git_busy = nil
    if core.root_project() == project then board.git = overview; redraw() end
  end)
end

local function sidebar_request(request)
  local project = core.root_project()
  local key = require("core.machine_project").root_key(project.path)
  request.path = key
  if system.pane_request("sidebar", key, json.encode(request)) then return true end
  core.warn("Anvil's Project Sidebar is unavailable")
end

-- The open Conversation reads its session's result.
local function read_open_card(card)
  if not card or not card.session or card.state ~= "unread" or not system.window_has_focus(core.window) then return end
  local now = os.time()
  if card.snooze and now - system.get_idle_time() < card.snooze then return end
  if sidebar_request {action = "read", session = card.session} then
    board.read[card.session], board.collected = now, nil
    redraw()
  end
end

function board.find(id)
  for _, card in ipairs(board.cards) do if card.id == id then return card end end
end

function board.collect()
  board.collected = system.get_time()
  board.cards = cards.collect(board.read, os.time())
  board.worktrees = {}
  local drag = board.drag
  board.columns = cards.columns(board.cards, drag and drag.id and drag.moved)
  if drag and drag.moved and not (drag.group and tab_groups.find(drag.group) or board.find(drag.id)) then board.drag = nil end
  if board.selected and not board.find(board.selected) then board.selected = nil end
end

-- The times in the cards change each second, and the replies while an agent works.
core.add_background_thread(function()
  while true do
    if board.shown() and system.window_should_render(core.window) then
      read_replies()
      if system.get_time() >= (board.git_next or 0) then board.read_git() end
      redraw()
    end
    coroutine.yield(1)
  end
end)

------------------------------------------------------------------------------------------------------------------
-- The open Conversation

---The card whose Conversation shows, or nil.
function board.open_card() return board.panel and board.find(board.panel.id) end

function board.close_panel()
  local panel = board.panel
  if not panel then return end
  board.panel = nil
  conversations.release(panel.view)
  if not panes.visible_group() and core.active_view and core.active_view.in_conversation == panel.conversation then
    core.clear_active_view()
  end
  redraw()
end

---Opens the Conversation of a Pi beside the columns. Another agent has none, so its Pane shows.
function board.open(card)
  board.selected = card.id
  if card.app ~= "pi" then return panes.focus(card.pane) end
  if board.panel and board.panel.view == card.view then return end
  -- A new Conversation takes the place of the old one without another slide.
  local amount = board.panel and board.panel.amount or 0
  board.close_panel()
  card.view:resume_deferred_session()
  board.panel = {id = card.id, view = card.view, conversation = conversations.borrow(card.view), amount = amount,
    amount_time = system.get_time()}
  core.set_active_view(board.panel.conversation.focused)
  redraw()
end

---Shows the Pane of `card`, with its Terminal or its Conversation as the user left it.
function board.show_pane(card) panes.focus(card.pane) end

function board.hide()
  if board.zones.count == 0 and not board.panel and not board.collected then return end
  -- A Peek of another Pane from the Sidebar ends without a change here.
  if panes.visible_group() == nil and panes.peek_pane() then return end
  if board.panel then board.close_panel() end
  board.drag, board.pressed, board.collected = nil, nil, nil
  -- Zone callbacks and cards hold Terminal Views. Do not retain them while those Panes can close.
  board.cards, board.columns, board.zones, board.worktrees = {}, {}, {count = 0}, nil
  board.hovered, board.git_next = nil, nil
end

function board.update()
  local panel = board.panel
  if not panel then return end
  local pane = panes.pane_for_view(panel.view)
  if not pane or pane.current_view ~= panel.view or panel.view.conversation ~= panel.conversation
      or panel.view.agent_app ~= "pi" and not panel.view:launching_pi() then return board.close_panel() end
  local rect = panel.rect
  if rect then
    local conversation = panel.conversation
    conversation.position.x, conversation.position.y, conversation.size.x, conversation.size.y = rect.x, rect.y, rect.w, rect.h
    conversation:update()
  end
end

------------------------------------------------------------------------------------------------------------------
-- Actions

---Opens a new Pi in the Tab Group `id`, or outside the groups.
function board.new_pi(id)
  local before = {}
  for _, pane in ipairs(panes.ordered()) do before[pane] = true end
  command.perform_with_context("terminal:open_pi", {placement = "new"})
  local opened = {}
  for _, pane in ipairs(panes.ordered()) do if not before[pane] then opened[#opened + 1] = pane end end
  if id and #opened > 0 then panes.set_tab_group(opened, id, true) end
end

function board.snooze(card, time)
  if card.session then
    sidebar_request {action = "snooze", pane = card.id, session = card.session, until_time = time}
  end
end

---Moves `card` to the Tab Group `group`, or out of the groups with false: before the card `before`, or to the end.
function board.move(card, group, before)
  local anchor, side = before, "before"
  if not anchor then
    for _, other in ipairs(board.cards) do
      if other.group == group and not other.snoozed and other.id ~= card.id then anchor, side = other, "after" end
    end
  end
  local moved, err
  if anchor then moved, err = panes.move_to_group_boundary(card.id, anchor.id, side, group)
  elseif group then moved, err = panes.move_to_tab_group(card.id, group)
  else moved, err = panes.set_tab_group({card.id}, nil) end
  if not moved then core.warn("%s", err) end
  -- A move shows the Pane. Here the board stays.
  panes.show_launcher()
  board.collect()
end

local function snooze_items(card)
  local items, group, now = {}, card.group and tab_groups.find(card.group), os.time()
  if group and group.wake then
    local time = wakeup.next(group.wake, now)
    items[1] = {label = "Until group's scheduled wake up", detail = wakeup.when_text(time, now), command = "project_board:snooze",
      args = {card, time}}
  end
  for _, hours in ipairs(SNOOZE_HOURS) do
    items[#items + 1] = {label = hours == 1 and "1 Hour" or hours < 24 and hours .. " Hours" or hours == 24 and "1 Day"
      or hours == 168 and "1 Week" or hours / 24 .. " Days", command = "project_board:snooze", args = {card, now + hours * 3600}}
  end
  return items
end

local function card_items(card)
  local items = {{label = "Open Pane", icon = context_menu.icons.open, command = "project_board:show_pane", args = {card}}}
  if card.session then
    items[#items + 1] = {label = "Snooze", items = snooze_items(card)}
    if card.snooze then items[#items + 1] = {label = "Remove Snooze", command = "project_board:snooze", args = {card}} end
  end
  local groups = {}
  for _, group in ipairs(tab_groups.list()) do
    if group.id ~= card.group then
      groups[#groups + 1] = {label = group.name, command = "project_board:move", args = {card, group.id}}
    end
  end
  if #groups > 0 then groups[#groups + 1] = "-" end
  groups[#groups + 1] = {label = "New Group…", command = "project_board:new_group", args = {card}}
  items[#items + 1] = {label = "Add to Group", items = groups}
  if card.group then items[#items + 1] = {label = "Remove from Group", command = "project_board:move", args = {card, false}} end
  items[#items + 1] = "-"
  items[#items + 1] = {label = "Close", icon = context_menu.icons.close, command = "project_board:close", args = {card}}
  return items
end

local function work_items(item)
  local items, icons = {{label = "Open Diff", command = "project_board:open_work", args = {item}}}, context_menu.icons
  if item.path then
    if item.ahead > 0 and item.changes ~= 0 then
      items[#items + 1] = {label = "Open Uncommitted Changes", command = "project_board:open_changes", args = {item}}
    end
    items[#items + 1] = {label = "New Pi Here", icon = icons.pi, command = "project_board:open_terminal", args = {item, true}}
    items[#items + 1] = {label = "New Terminal Here", icon = icons.terminal, command = "project_board:open_terminal", args = {item}}
    items[#items + 1] = {label = "Open in OS File Explorer", icon = icons.reveal, command = "project_board:reveal", args = {item}}
  end
  items[#items + 1] = "-"
  if not item.detached then
    items[#items + 1] = {label = "Copy Branch Name", icon = icons.copy, command = "project_board:copy", args = {item.name}}
  end
  if item.path then
    items[#items + 1] = {label = "Copy Path", icon = icons.path, command = "project_board:copy", args = {common.normalize_path(item.path)}}
  end
  return items
end

---The sessions that work in the worktree of `item`.
function board.sessions_in(item)
  if board.worktrees[item.path] then return board.worktrees[item.path] end
  local list = {}
  board.worktrees[item.path] = list
  for _, card in ipairs(board.cards) do
    if card.folder == nil then card.folder = card.view:reported_local_directory() or false end
    local folder = card.folder
    if folder and (common.path_equals(folder, item.path) or common.path_belongs_to(folder, item.path)) then list[#list + 1] = card end
  end
  return list
end

command.add(nil, {
  ["project_board:show_pane"] = function(card) board.show_pane(card) end,
  ["project_board:snooze"] = function(card, time) board.snooze(card, time) end,
  ["project_board:move"] = function(card, group) board.move(card, group) end,
  ["project_board:new_group"] = function(card) require("core.tab_group_dialog").create(card and card.id) end,
  ["project_board:close"] = function(card) panes.close(card.pane) end,
  ["project_board:open_work"] = function(item) unmerged.open(core.root_project(), board.git.main, item) end,
  ["project_board:open_changes"] = function(item)
    require("plugins.git_view").open_local_changes {path = common.normalize_path(item.path)}
  end,
  ["project_board:open_terminal"] = function(item, pi)
    require("plugins.terminal").open {cwd = common.normalize_path(item.path), pi = pi, placement = "new", focus = true}
  end,
  ["project_board:reveal"] = function(item) common.open_in_system(common.normalize_path(item.path)) end,
  ["project_board:copy"] = function(text) system.set_clipboard(text) end,
})

command.add(nil, {
  ["project_board:show"] = command.palette(function() panes.show_launcher() end,
    {keywords = {"overview", "sessions", "pi", "agents", "kanban", "home", "launcher", "branches", "worktrees"}}),
})

-- Escape in the open Conversation closes it once it has nothing left to do there.
command.add(function()
  local box, panel = core.active_view, board.panel
  if not box or not panel or box.in_conversation ~= panel.conversation then return false end
  return panel.conversation:escape_action(box) == nil and not box:has_selection()
end, {["project_board:close_conversation"] = function() board.close_panel() end})
keymap.add {["escape"] = "project_board:close_conversation"}

------------------------------------------------------------------------------------------------------------------
-- Input. Drawing records a zone for each thing that takes a click. The newest zone under the pointer wins.

---Records a zone, cut to the part that shows. Returns whether the pointer is on it. `extra` has `card`, `menu`, `drag` and
---`cursor`.
function board.zone(id, x, y, w, h, action, extra)
  local clip = board.clip
  if clip then
    local right, bottom = math.min(x + w, clip.x + clip.w), math.min(y + h, clip.y + clip.h)
    x, y = math.max(x, clip.x), math.max(y, clip.y)
    w, h = right - x, bottom - y
    if w <= 0 or h <= 0 then return false end
  end
  local zones = board.zones
  zones.count = zones.count + 1
  local zone = zones[zones.count] or {}
  zones[zones.count] = zone
  zone.id, zone.x, zone.y, zone.w, zone.h, zone.action, zone.extra = id, x, y, w, h, action, extra
  return board.hovered == id and not board.drag
end

local function contains(rect, x, y)
  return rect ~= nil and x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h
end

local function zone_at(x, y)
  for i = board.zones.count, 1, -1 do if contains(board.zones[i], x, y) then return board.zones[i] end end
end

---How much `id` has its hover look, from 0 to 1.
function board.fade(id, on)
  local state = board.fades[id]
  if not state then
    if not on then return 0 end
    state = {amount = 0, amount_time = system.get_time()}
    board.fades[id] = state
  end
  local amount = ui.approach(state, "amount", on and 1 or 0, 24)
  if amount == 0 and not on then board.fades[id] = nil end
  return amount
end

local function set_hovered(id)
  if board.hovered ~= id then board.hovered = id; redraw() end
end

local function panel_at(x, y) return board.panel and contains(board.panel.rect, x, y) and board.panel or nil end

-- The place of a held card: the column under the pointer, and the card that comes after it.
local function drop_target(x, y)
  for _, column in ipairs(board.columns) do
    if column.x and x >= column.x and x < column.x + column.w then
      if board.drag.group then
        if not column.group or column.id == board.drag.group then return end
        return {anchor = column.id, side = x < column.x + column.w / 2 and "before" or "after"}
      end
      for _, card in ipairs(column.cards) do
        local place = board.places[card.id]
        if card.id ~= board.drag.id and place and y < place.screen_y + place.h / 2 then return {column = column.id, before = card.id} end
      end
      return {column = column.id}
    end
  end
  if not board.drag.group and contains(board.ghost, x, y) then return {new = true} end
end

function board.on_mouse_moved(x, y)
  local drag = board.drag
  if drag then
    if not drag.moved and math.max(math.abs(x - drag.start_x), math.abs(y - drag.start_y)) < DRAG_DISTANCE * SCALE then return end
    if not drag.moved then
      drag.moved = true
      board.collected = nil
      set_hovered(nil)
    end
    drag.x, drag.y = x, y
    drag.target = drop_target(x, y)
    core.request_cursor("hand")
    return redraw()
  end
  local panel = panel_at(x, y)
  if panel then
    set_hovered(nil)
    board.panel.hovered = true
    board.panel.conversation:on_mouse_moved(x, y, 0, 0)
    return core.request_cursor(board.panel.conversation.cursor or "arrow")
  end
  if board.panel and board.panel.hovered then
    board.panel.hovered = nil
    board.panel.conversation:on_mouse_left()
  end
  local zone = zone_at(x, y)
  set_hovered(zone and zone.id)
  core.request_cursor(zone and zone.action and "hand" or "arrow")
end

function board.on_mouse_left()
  set_hovered(nil)
  if board.panel and board.panel.hovered then
    board.panel.hovered = nil
    board.panel.conversation:on_mouse_left()
  end
end

function board.on_mouse_pressed(button, x, y, clicks)
  if panel_at(x, y) then
    local panel = board.panel
    core.root_panel:grab_mouse(button, panel.conversation)
    if core.active_view ~= panel.conversation.focused then core.set_active_view(panel.conversation.focused) end
    return panel.conversation:on_mouse_pressed(button, x, y, clicks)
  end
  local zone = zone_at(x, y)
  local extra = zone and zone.extra
  if button == "right" then
    local items = extra and extra.menu and extra.menu()
    if items then context_menu.open(x, y, items, {button = "right"}) end
    return true
  end
  if button ~= "left" then return true end
  board.pressed = zone and zone.id
  if extra and extra.group then
    board.drag = {group = extra.group, start_x = x, start_y = y, x = x, y = y}
  elseif extra and extra.drag then
    local place = board.places[extra.card.id]
    board.drag = {id = extra.card.id, start_x = x, start_y = y, x = x, y = y, dx = x - zone.x, dy = y - place.screen_y,
      w = place.w, h = place.h}
  end
  redraw()
  return true
end

function board.on_mouse_released(button, x, y)
  if button ~= "left" then return false end
  local drag, pressed, zone = board.drag, board.pressed, zone_at(x, y)
  board.drag, board.pressed = nil, nil
  redraw()
  if drag and drag.moved then
    board.collected = nil
    if drag.group then
      local target = drag.target
      if target then panes.move_tab_group(drag.group, target.anchor, target.side) end
      return true
    end
    local card, target = board.find(drag.id), drag.target
    local place = card and board.places[card.id]
    -- The card glides from the pointer to its new place.
    if place then place.x, place.y = x - drag.dx + board.scroll.x, y - drag.dy + (place.y - place.screen_y) end
    if not card or not target then return true end
    if target.new then command.perform("project_board:new_group", card)
    else board.move(card, target.column, target.before and board.find(target.before)) end
    return true
  end
  if not pressed then return false end
  if zone and zone.id == pressed and zone.action then zone.action() end
  return true
end

-- The wheel scrolls the column under the pointer while it has more cards, and else the columns. Shift always scrolls the
-- columns.
function board.on_mouse_wheel(y, x)
  local mouse = core.root_panel.mouse
  if panel_at(mouse.x, mouse.y) then return board.panel.conversation:on_mouse_wheel(y, x) end
  local amount = -y * config.mouse_wheel_scroll
  local function scroll(state, step)
    state.to = common.clamp(state.to + step, 0, state.max)
    redraw()
    return true
  end
  if x and x ~= 0 then scroll(board.scroll, x * config.mouse_wheel_scroll) end
  if not keymap.modkeys.shift then
    if contains(board.work_rect, mouse.x, mouse.y) then return scroll(board.scroll_state("work"), amount) end
    for _, column in ipairs(board.columns) do
      if contains(column, mouse.x, mouse.y) then
        local state = board.scroll_state(column.id)
        if state.max > 0 then return scroll(state, amount) end
      end
    end
  end
  return scroll(board.scroll, amount)
end

function board.scroll_state(id)
  local state = board.column_scroll[id]
  if not state then
    state = {y = 0, to = 0, max = 0}
    board.column_scroll[id] = state
  end
  return state
end

function board.select(card)
  board.selected, board.reveal = card.id, card.id
  redraw()
  if board.panel then board.open(card) end
end

---Selects the next card in `state`, and brings it into view.
function board.select_next(state)
  local list, index = {}, 0
  for _, column in ipairs(board.columns) do
    for _, card in ipairs(column.cards) do
      if card.state == state then
        list[#list + 1] = card
        if card.id == board.selected then index = #list end
      end
    end
  end
  if #list > 0 then board.select(list[index % #list + 1]) end
end

function board.focus_from_keyboard()
  if not board.shown() then return false end
  board.collect()
  if not board.selected and board.cards[1] then board.selected = (board.columns[1].cards[1] or board.cards[1]).id end
  board.reveal = board.selected
  redraw()
  return true
end

local function move_selection(dx, dy)
  local grid, column, row = {}, nil, 1
  for _, item in ipairs(board.columns) do
    local list = {}
    for _, card in ipairs(item.cards) do list[#list + 1] = card end
    for _, card in ipairs(item.snoozed) do list[#list + 1] = card end
    if #list > 0 then
      grid[#grid + 1] = list
      for i, card in ipairs(list) do if card.id == board.selected then column, row = #grid, i end end
    end
  end
  if #grid == 0 then return false end
  if column then column, row = common.clamp(column + dx, 1, #grid), row + dy else column = 1 end
  board.select(grid[column][common.clamp(row, 1, #grid[column])])
  return true
end

local function move_card(card, dx, dy)
  for i, column in ipairs(board.columns) do
    if column.id == card.group then
      if dx ~= 0 then
        local target = board.columns[i + dx]
        if target then board.move(card, target.id)
        elseif dx < 0 and card.group then board.move(card, false) end
      else
        for row, other in ipairs(column.cards) do
          if other == card and column.cards[row + dy] then
            board.move(card, card.group, column.cards[dy < 0 and row - 1 or row + 2])
            break
          end
        end
      end
      board.reveal = card.id
      return true
    end
  end
end

function board.on_key_pressed(key, event)
  if keymap.is_modifier_key(key) then return false end
  if key == "escape" and board.panel then board.close_panel(); return true end
  local stroke = keymap.stroke_for_event(key, event)
  local card = board.selected and board.find(board.selected)
  if card and (stroke == "space" or stroke == "r") then board.open(card); return true end
  if card and card.session and stroke == "s" then
    for i = 1, board.zones.count do
      local zone = board.zones[i]
      if zone.id == "card:" .. card.id then
        local items = snooze_items(card)
        if card.snooze then items[#items + 1] = {label = "Remove Snooze", command = "project_board:snooze", args = {card}} end
        return context_menu.open(zone.x, zone.y + zone.h, items)
      end
    end
  end
  for _, name in ipairs(keymap.map[stroke] or {}) do
    if card then
      if name == "core:select_to_previous_char" then return move_card(card, -1, 0) end
      if name == "core:select_to_next_char" then return move_card(card, 1, 0) end
      if name == "core:select_to_previous_line" then return move_card(card, 0, -1) end
      if name == "core:select_to_next_line" then return move_card(card, 0, 1) end
    end
    if name == "dialog:confirm" or name == "core:activate_point_of_interest" or name == "core:submit_prompt" then
      if card then board.open(card) end
      return card ~= nil
    end
    if name == "dialog:focus_next" or name == "core:move_to_next_line" then return move_selection(0, 1) end
    if name == "dialog:focus_previous" or name == "core:move_to_previous_line" then return move_selection(0, -1) end
    if name == "core:move_to_next_char" then return move_selection(1, 0) end
    if name == "core:move_to_previous_char" then return move_selection(-1, 0) end
  end
  return false
end

board.card_items, board.work_items, board.read_open_card = card_items, work_items, read_open_card
require("plugins.project_board.drawing")(board)
launcher.board = board

return board
