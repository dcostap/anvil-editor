-- Private renderer check for the Project Sidebar: a fixed model with every row kind.
local style = require "core.style"
local View = require "core.view"
local SidebarView = require "core.sidebar_view"

local Scene = View:extend()
function Scene:get_name() return "Project Sidebar" end

local MINUTE, DAY = 60, 24 * 60 * 60
local POWERSHELL = [[C:\Program Files\WindowsApps\Microsoft.PowerShell_7.6.6.0_x64__package\pwsh.exe]]

local function terminal(id, title, age, fields)
  local item = {id = id, title = title, cwd = "C:/Projects/anvil-editor", state = "running", busy = 0,
    attached = true, activity = os.time() - age}
  for key, value in pairs(fields or {}) do item[key] = value end
  return item
end

local function project(row_id, path, state, age, window_id, terminals, panes)
  return {row_id = row_id, id = row_id, path = path, state = state, exists = true, window_id = window_id or 0,
    activity = os.time() - age, terminals = terminals or {}, panes = panes or {}}
end

local function editor(index, group, name, fields)
  local item = {id = "pane-" .. index, group = group, name = name,
    icon = {kind = "file", path = name}}
  for key, value in pairs(fields or {}) do item[key] = value end
  return item
end

-- `focused` is the time the Pane last took focus. The latest is the current Pane.
local function terminal_tab(index, group, session, title, age, busy, focused)
  return {id = "pane-" .. index, group = group, name = title, focused = focused,
    terminal = {session = session, state = "running", busy = busy, activity = os.time() - age}}
end

local function scratch(item)
  item.scratch = true
  return item
end

-- Every row kind: the Scratch Project, loaded Projects in two Windows, a starting Project, and Dormant Projects of
-- each age.
function Scene.model()
  local model = {
    project(1, "C:/Projects/anvil-editor", "ready", MINUTE, 1, {
      terminal("a", "[40 s] \u{03C0} - GLP4", 30, {busy = 1, agent_app = "pi", agent_model = "GPT Test", agent_state = "working", agent_since = os.time() - 400,
        agent_step = "bash: npm test -- --watch=false", agent_step_since = os.time() - 42}),
      terminal("b", POWERSHELL, 20 * MINUTE),
      terminal("deepseek", "DeepSeek", 30, {agent_app = "pi", agent_model = "DeepSeek-V3", agent_state = "idle",
        agent_since = os.time() - MINUTE}),
      terminal("build", [[.\gradlew.bat runAppiDesktop --console=rich --info]], 30,
        {command_started=os.time() - 180, command_finished=os.time() - 30, command_exit=0}),
      terminal("c", "npm run dev", 3 * DAY),
      terminal("d", "", 2 * DAY, {state = "exited"}),
      terminal("e", "build log", 10 * DAY),
      terminal("f", "\u{03C0} - review", 40 * DAY, {agent_app = "pi", agent_model = "Claude Test", agent_state = "done",
        agent_since = os.time() - 5 * MINUTE}),
      terminal("g", "old shell", 45 * DAY),
    }, {active = 2, visible = 1,
      editor(1, 1, "init.lua", {focused = 30}),
      editor(2, 1, "sidebar_view.lua", {color = {0xe2, 0xc0, 0x8d, 255}, focused = 50,
        dir = "data" .. PATHSEP .. "core" .. PATHSEP}),
      terminal_tab(3, 2, "a", "[40 s] \u{03C0} - GLP4", 30, true, 40),
      terminal_tab(4, 3, "b", POWERSHELL, 20 * MINUTE, false, 20),
      editor(5, 4, "removed.md", {missing = true, dir = "docs" .. PATHSEP}),
      -- A Pi that Anvil just started.
      {id = "pane-7", group = 6, name = "\u{03C0} - anvil-editor", focused = 10,
        terminal = {session = "starting", state = "new", app = "pi", starting = true, activity = os.time()}},
    }),
    project(2, "D:/Work/Israel Mallo Mart\u{00ED}nez - ManualSistemas", "ready", 2 * 60 * 60, 2, {
      terminal("h", "\u{03C0} - Israel Mallo Mart\u{00ED}nez", 5 * MINUTE, {agent_state = "blocked",
        agent_app = "pi", agent_model = "Claude Test", agent_kind = "permission", agent_message = "Allow write to src/main.c?", agent_since = os.time() - 90}),
    }, {active = 1, visible = 1, terminal_tab(1, 1, "h", "\u{03C0} - Israel Mallo Mart\u{00ED}nez", 5 * MINUTE)}),
    project(7, "C:/Projects/api-server", "starting", 3 * MINUTE, 1),
    project(3, "C:/Projects/notes", "dormant", 2 * DAY, 0, {
      terminal("i", "pi", 3 * 60 * 60, {busy = 1}),
      terminal("j", "pwsh", 5 * 60 * 60),
    }),
    project(4, "C:/Projects/website", "dormant", 12 * DAY),
    scratch(project(5, "C:/Users/me/anvil/scratch", "ready", 20 * MINUTE, 1, {
      terminal("k", "pwsh", 20 * MINUTE),
    }, {active = 1, visible = 1, editor(1, 1, "download.csv", {dir = "Downloads" .. PATHSEP})})),
    project(6, "C:/Projects/old-tool", "dormant", 60 * DAY),
    project(8, "C:/Projects/docs-site", "ready", 30 * MINUTE, 1, {
      terminal("l", "\u{03C0} - docs", 2 * MINUTE, {agent_app = "pi", agent_model = "Claude Test",
        agent_state = "blocked", agent_kind = "question", agent_message = "Which locale?", agent_since = os.time() - 60}),
    }, {active = 1, visible = 1,
      editor(1, 1, "index.md"), editor(2, 2, "style.css")}),
    windows = {{id = 1, selected_project = 1}, {id = 2, selected_project = 2}},
  }
  local now = os.time()
  -- Branches with waiting commits, with changed lines, with a file without lines, and old ones.
  model[1].panes.git = {root = {branch = "master", added = 276, removed = 12, time = now - 16 * 60 * MINUTE}, branches = {
    {branch = "fix/pi-revival-reattach", ahead = 2, time = now - 16 * 60 * MINUTE},
    {branch = "layout-providers", ahead = 1, added = 670, removed = 1, time = now - 9 * DAY},
    {branch = "icons", files = 3, time = now - 12 * DAY},
    {branch = "perf/markdown-layout", ahead = 2, time = now - 63 * DAY, old = true},
    {branch = "experiment/lean-simulation", ahead = 1, time = now - 80 * DAY, old = true},
  }, sessions = {a = {branch = "fix/pi-revival-reattach"}}}
  for _, item in ipairs(model[1].panes) do
    if item.terminal and item.terminal.session == "a" then item.branch = "fix/pi-revival-reattach" end
  end
  model[#model].panes.git = {root = {branch = "main", time = now - 56 * DAY}, branches = {}, sessions = {}}
  return model
end

-- Tab Groups in a loaded Project: a scheduled one with a split, a Snoozed Terminal and a Terminal that needs the user,
-- a folded one and an empty one.
local function add_tab_groups(model)
  local panes = model[1].panes
  for index, id in pairs({[1] = "work", [2] = "work", [3] = "work", [4] = "old", [6] = "work"}) do
    panes[index].tab_group = id
  end
  table.insert(panes, 4, table.remove(panes, 6))
  for index, item in ipairs(panes) do if item.group > 1 then item.group = index end end
  -- Two Snoozed Tabs share a split in the group's Snoozed fold.
  for index, title in ipairs {"npm run watch", "npm run lint"} do
    local item = terminal_tab(20 + index, 20, "snoozed-" .. index, title, 2 * DAY, false, 5)
    item.snoozed, item.tab_group = true, "work"
    table.insert(panes, 4 + index, item)
  end
  panes.tab_groups = {
    {id = "work", name = "Nightly checks", color = "green", wake = {minute = 540, days = {2, 3, 4, 5, 6}}, prompt = true},
    {id = "old", name = "Reviews", color = "purple", wake = {minute = 1050}},
    {id = "idle", name = "Later"},
  }
end

-- mode is nil, "wide", "search", "drag", "reorder", "groups", "menu" or "unload". The second Project is collapsed, so it shows only its agent's question and its
-- count. docs-site is collapsed in the main list, and its agent asks a question. The first Project's "npm run dev" Pane is snoozed, and its DeepSeek
-- Terminal came back from a Snooze. A Dormant Project in the collapsed "Last week" group has an Unread Result.
function Scene:new(mode)
  Scene.super.new(self)
  local model = Scene.model()
  local snoozed = terminal_tab(6, 5, "c", "npm run dev", 3 * DAY, false, 10)
  snoozed.snoozed = true
  table.insert(model[1].panes, snoozed)
  model[4].terminals[2] = terminal("j", "\u{03C0} - notes", 5 * 60 * 60, {agent_app = "pi", agent_state = "done",
    agent_since = os.time() - 4 * 60 * 60})
  self.sidebar = SidebarView(function(action, items, x, y, button, _, place)
    if action ~= "menu" then return end
    require("core.context_menu").open(x, y, items,
      {button = button, anchor = place.anchor, side = place.side, target = place.target})
  end,
    {["branch:C:/Projects/anvil-editor:/older"] = false,
      ["branch:C:/Projects/anvil-editor:fix/pi-revival-reattach"] = mode == "wide",
      ["tab_group:C:/Projects/anvil-editor:old"] = true, ["snoozed:C:/Projects/anvil-editor:work"] = false,
      ["snoozed:C:/Projects/anvil-editor"] = mode ~= "wide",
      ["project:D:/Work/Israel Mallo Mart\u{00ED}nez - ManualSistemas"] = true, ["project:C:/Projects/docs-site"] = true},
    {},
    {c = os.time() + 3 * 60 * 60, ["snoozed-1"] = os.time() + 5 * 60 * 60, ["snoozed-2"] = os.time() + 5 * 60 * 60}, {deepseek = {from = os.time() - 3 * DAY - 25 * MINUTE, to = os.time() - 25 * MINUTE}},
    mode == "groups" and {deepseek = {error = "Pi is not connected to Anvil"}} or nil)
  if mode == "groups" or mode == "menu" then add_tab_groups(model) end
  self.sidebar:set_model(model, 1)
  self.wide = mode == "wide"
  if mode == "search" then
    self.sidebar:on_focus(true)
    self.sidebar:on_text_input("shell")
    -- Part of the query is selected, so the scene shows the selection and a caret inside the text.
    self.sidebar:edit("select_to_previous_char")
    self.sidebar:edit("select_to_previous_char")
  end
  if mode == "unload" then
    self.sidebar:set_helper("PC-035")
    -- The Project without Tabs asks to unload.
    self.sidebar:on_focus(true)
    while self.sidebar:get_cursor().project.id ~= 7 do self.sidebar:on_key_pressed("down") end
    self.sidebar:on_key_pressed("left")
  end
  self.unload = mode == "unload"
  self.drag = mode == "drag"
  self.reorder = mode == "reorder"
  self.menu = mode == "menu"
  self.pills = mode == "pills"
  self.hover_arrow = mode == nil
end

local function tab_y(sidebar, id, part)
  for index, row in ipairs(sidebar.rows) do
    if row.kind == "tab" and row.tab.id == id then return sidebar:row_y(index) + row.h * part end
  end
end

-- Holds removed.md over the line between the first group's two Tabs, with all motion finished.
function Scene:start_drag(width, height)
  local sidebar = self.sidebar
  sidebar:set_size(width, height)
  local x, start = 110 * SCALE, tab_y(sidebar, "pane-5", 0.5)
  sidebar:on_mouse_pressed("left", x, start)
  sidebar:on_mouse_moved(x, start - 10 * SCALE)
  sidebar:on_mouse_moved(x + 24 * SCALE, tab_y(sidebar, "pane-1", 0.85))
  for _ = 1, 90 do sidebar:step(1 / 30) end
end

local function project_y(sidebar, id)
  for index, row in ipairs(sidebar.rows) do
    if row.kind == "project" and row.project.id == id then return sidebar:row_y(index) + row.h / 2 end
  end
end

-- Holds docs-site part of the way over api-server, after api-server moved down out of its way.
function Scene:start_reorder(width, height)
  local sidebar = self.sidebar
  sidebar:set_size(width, height)
  local x, start = 110 * SCALE, project_y(sidebar, 8)
  sidebar:on_mouse_pressed("left", x, start)
  sidebar:on_mouse_moved(x, start - 10 * SCALE)
  sidebar:on_mouse_moved(x, project_y(sidebar, 7) + 8 * SCALE)
  for _ = 1, 90 do sidebar:step(1 / 30) end
end

function Scene:draw()
  renderer.draw_rect(self.position.x, self.position.y, self.size.x, self.size.y, style.background)
  local width, height = math.floor((self.wide and 520 or 280) * SCALE), math.floor(self.position.y + self.size.y)
  if self.drag then
    self.drag = false
    self:start_drag(width, height)
  end
  if self.reorder then
    self.reorder = false
    self:start_reorder(width, height)
  end
  if self.menu then
    -- The Context Menu of a Tab that is not selected, in a Tab Group with a Wakeup.
    self.menu = false
    self.sidebar:set_size(width, height)
    self.sidebar:on_mouse_pressed("right", 150 * SCALE, tab_y(self.sidebar, "pane-3", 0.6))
    for _ = 1, 90 do self.sidebar:step(1 / 30) end
  end
  if self.pills then
    -- The list scrolls to the first Project's Unread Result. The collapsed docs-site's question stays below it.
    self.pills = false
    self.sidebar:set_size(width, height)
    self.sidebar:on_mouse_wheel(-3, height, 100 * SCALE)
    for _ = 1, 90 do self.sidebar:step(1 / 30) end
  end
  if self.hover_arrow then
    self.hover_arrow = false
    self.sidebar:set_size(width, height)
    self.sidebar:on_mouse_moved(width - 20 * SCALE, self.sidebar:row_y(1) + self.sidebar.rows[1].h / 2)
  end
  -- The question stays open until the capture.
  if self.unload then self.sidebar.unload_ask.deadline = system.get_time() + 1 end
  self.sidebar:draw(width, height)
end

return Scene
