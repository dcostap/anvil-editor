-- A hosted Project sends its Tabs to the shell, which shows them in the Project Sidebar. The Sidebar sends Pane
-- actions back through the shell.
local core = require "core"
local common = require "core.common"
local fs = require "core.fs"
local panes = require "core.panes"
local tab = require "core.tab"
local recent_panes = require "core.recent_panes"
local pane_history = require "core.pane_history"
local sidebar_git = require "core.sidebar_git"

local pane_report = {}

-- The report must fit the shell's bound. A Project with more Panes reports the first ones.
local TAB_LIMIT = 64
local TEXT_LIMIT = 16 * 1024 - 1
-- A Project that does not render still reports changes, at most this often.
local SUSPENDED_INTERVAL = 1

local sent, built_at
local closed = {}
local wakes
local git, watching

-- The directory of each Pi in a Pane, by its Terminal Session ID.
local function pi_directories()
  local sessions = {}
  for _, pane in ipairs(panes.ordered()) do
    local view = pane.current_view
    if view.terminal_view and view.session_id and view.agent_app == "pi" and view.reported_local_directory then
      sessions[view.session_id] = view:reported_local_directory()
    end
  end
  return sessions
end

-- Puts each Pi of `sessions` with the Tabs of its branch, from the repository's status `value`.
function pane_report.arrange(sessions, value)
  if not value or not value.root then return panes.set_branches(nil) end
  local known = {}
  for id in pairs(sessions) do
    local place = value.sessions[id]
    known[id] = place and sidebar_git.place_name(place) or false
  end
  panes.set_branches(known)
end

-- Collect directories outside drawing. A suspended Project still sends changes to its Sidebar.
local function watch_git()
  local project = core.root_project()
  if not project or fs.machine or core.is_scratch_project(project.path) then return end
  watching = true
  core.add_background_thread(function()
    local status = require "plugins.git.session_status"
    while core.root_project() == project do
      local sessions = pi_directories()
      local busy = true
      status.load(project.path, sessions, function(value)
        busy = false
        if core.root_project() ~= project then return end
        git = value
        pane_report.arrange(sessions, value)
        pane_report.publish(false)
      end)
      while busy do coroutine.yield(0.5) end
      -- A Pi that starts or moves shows its place at once, also after a start that restores its Terminal late.
      local deadline, known = system.get_time() + (git and 8 or 45), common.serialize(sessions, {sort = true})
      repeat coroutine.yield(1)
      until system.get_time() >= deadline or common.serialize(pi_directories(), {sort = true}) ~= known
    end
    git, watching = nil, nil
  end)
end

-- The registry scan can still list a Terminal after its Project writes the Close marker.
-- Keep the latest changes, up to the number of sessions the scan can list for one Project.
function pane_report.set_session_closed(id, marked)
  for i, session in ipairs(closed) do
    if session == id then table.remove(closed, i); break end
  end
  if marked then
    closed[#closed + 1] = id
    if #closed > 32 then table.remove(closed, 1) end
  end
end

-- The report: one Tab item per Pane in Pane order, each with its Pane Group's one-based index and the time it last
-- took focus, `snoozed` for a Snoozed Pane, its Tab Group's ID, and the branch of an agent outside the main branch. `tab_groups` lists the Tab Groups in order.
-- `active` is the active Pane's position and `visible` the visible Pane Group's index. `held` lists the Terminal Sessions that Panes keep in their history but do not show. `history` holds
-- the Project's Pane History entries.
-- A Project on a Machine also sends `terminals`, the Machine's Terminal Sessions of the Project. The shell's scan
-- reads only this PC's session records.
function pane_report.build()
  local report, groups, held = {navigation_window = system.get_anvil_window_id()}, {}, {}
  local active, visible = panes.active(), panes.visible_group()
  for number, pane in ipairs(panes.ordered()) do
    if number > TAB_LIMIT then break end
    if not groups[pane.group] then
      groups[#groups + 1] = pane.group
      groups[pane.group] = #groups
    end
    local item = tab.describe(pane)
    item.group, item.focused = groups[pane.group], recent_panes.focused_at(pane)
    item.snoozed, item.tab_group, item.branch = pane.group.snoozed, pane.group.tab_group, panes.branch(pane)
    if pane == active then report.active = number end
    if pane.group == visible then report.visible = item.group end
    report[number] = item
    for _, view in ipairs(panes.views(pane)) do
      if view.terminal_view and view ~= pane.current_view then held[#held + 1] = view.session_id end
    end
  end
  for _, group in ipairs(panes.tab_groups) do
    report.tab_groups = report.tab_groups or {}
    -- The Pane that follows an empty Tab Group gives its place. The row shows only that a prompt exists.
    local before = panes.groups_by_id[group.before]
    report.tab_groups[#report.tab_groups + 1] = {id = group.id, name = group.name, color = group.color,
      wake = group.wake, prompt = group.prompt and true or nil,
      before = before and require("core.pane_layout").leaves(before.root)[1].id or nil}
  end
  if #held > 0 then report.held = held end
  if #closed > 0 then report.closed = closed end
  report.wakes = wakes
  local history = pane_history.entries()
  if #history > 0 then report.history = {table.unpack(history)} end
  if fs.machine then report.terminals = require("core.machine_terminal").sessions(fs.machine, fs.roots[1]) end
  report.git = git
  return report
end

-- Sends the report when it changed. `suspended` limits how often a Project that does not render builds it.
function pane_report.publish(suspended, force)
  recent_panes.observe(panes.active())
  if not system.is_hosted_surface() then return end
  if not watching then watch_git() end
  local now = system.get_time()
  if suspended and built_at and now - built_at < SUSPENDED_INTERVAL then return end
  built_at = now
  local report = pane_report.build()
  local text = common.serialize(report, {sort = true})
  if #text > TEXT_LIMIT and report.git then
    report.git = nil
    text = common.serialize(report, {sort = true})
  end
  -- Drop old Close markers before they can displace the Project's other data.
  while #text > TEXT_LIMIT and report.closed do
    local tail = {table.unpack(report.closed, math.ceil(#report.closed / 2) + 1)}
    report.closed = #tail > 0 and tail or nil
    text = common.serialize(report, {sort = true})
  end
  -- The oldest Terminal Sessions of a Machine and the oldest Pane History entries go first, so the Tabs still fit.
  local terminals = report.terminals
  while #text > TEXT_LIMIT and terminals and #terminals > 0 do
    terminals = {table.unpack(terminals, 1, math.floor(#terminals / 2))}
    report.terminals = terminals
    text = common.serialize(report, {sort = true})
  end
  local history = report.history
  while #text > TEXT_LIMIT and history and #history > 0 do
    history = {table.unpack(history, math.floor(#history / 2) + 1)}
    report.history = history
    text = common.serialize(report, {sort = true})
  end
  if text == sent and not force then return end
  if #text > TEXT_LIMIT then
    core.log_quiet("Pane report not sent: %d bytes exceed the limit", #text)
    return
  end
  if system.set_project_panes(text) then sent = text end
end

-- Makes the Sidebar look at its files again. The shell drops a report that did not change, so this one counts.
function pane_report.wake_sidebar()
  wakes = (wakes or 0) + 1
  pane_report.publish()
end

function pane_report.reset_for_tests()
  sent, built_at, wakes = nil, nil, nil
  closed = {}
end

return pane_report
