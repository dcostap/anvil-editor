local core = require "core"
local common = require "core.common"
local command = require "core.command"
local panes = require "core.panes"
local layout = require "core.pane_layout"
local pane_report = require "core.pane_report"
local numbered = require "core.numbered_panes"
local storage = require "core.storage"
local RootPanel = require "core.rootpanel"
local View = require "core.view"
local test = require "core.test"

-- A View that stands for a Terminal View with its Terminal Session.
local FakeTerminal = View:extend()
function FakeTerminal:new(session)
  FakeTerminal.super.new(self)
  self.terminal_view, self.session_id = true, session
end
function FakeTerminal:get_name() return self.session_id end

-- Panes in the order of their creation. A new Pane comes first without this.
local function append(opts)
  opts.after_group = panes.groups[#panes.groups]
  return panes.create(opts)
end

local function file() return append {factory = function() return View() end} end
local function terminal(session) return append {factory = function() return FakeTerminal(session) end} end

-- Seam: shell requests delivered through the public event handler.
local function request(value, x, y)
  core.on_event("panerequest", common.serialize(value, {escape = true}), x or -1, y or -1, 0)
end

local function snooze(pane) request {action = "snooze", pane = pane.id} end

local function report_item(pane)
  for _, item in ipairs(pane_report.build()) do
    if item.id == pane.id then return item end
  end
end

-- Runs one check of the saved times as the Project does, with `during` between its request and its result.
local function refresh(during)
  local snoozed_panes, worker_pool = require "core.snoozed_panes", require "core.worker_pool"
  worker_pool.system()
  local check = coroutine.create(snoozed_panes.refresh)
  local deadline = system.get_time() + 30
  while coroutine.status(check) ~= "dead" and system.get_time() < deadline do
    test.ok(coroutine.resume(check))
    if during then during(); during = nil end
    worker_pool.system():drain()
    coroutine.yield(0.01)
  end
  test.equal(coroutine.status(check), "dead", "the check did not finish")
end

local function members(pane) return layout.leaves(pane.group.root) end

test.describe("Snoozed Panes", function()
  local saved
  test.before_each(function()
    panes.reset_for_tests()
    saved = {root = core.root_panel, focus = core.set_active_view, active = core.active_view,
      sidebar = core.project_sidebar}
    core.set_active_view = function(view) core.active_view = view end
    core.root_panel = RootPanel()
    storage.clear("sidebar", "snoozes")
  end)
  test.after_each(function()
    panes.reset_for_tests()
    core.root_panel, core.set_active_view, core.active_view = saved.root, saved.focus, saved.active
    core.project_sidebar = saved.sidebar
    storage.clear("sidebar", "snoozes")
  end)

  test.it("moves a snoozed Terminal's Pane to its own Pane Group that navigation skips", function()
    local a = file()
    local t = panes.split(a, "right", {factory = function() return FakeTerminal("t") end})
    local b = file()
    panes.focus(t)
    snooze(t)
    test.same(members(t), {t})
    test.same(members(a), {a})
    test.ok(report_item(t).snoozed, "the report does not mark the Snoozed Pane")
    test.is_nil(report_item(a).snoozed)
    test.equal(panes.active(), a, "focus did not go to the Pane beside the Snoozed Pane")
    local visited = {}
    for _ = 1, 4 do
      command.perform("pane:focus_next")
      visited[#visited + 1] = panes.active()
    end
    test.same(visited, {b, a, b, a})
  end)

  test.it("does not snooze a Pane without a Terminal", function()
    local a, b = file(), file()
    snooze(b)
    test.is_nil(report_item(b).snoozed)
    test.same(panes.navigable(), {a, b})
  end)

  test.it("skips attention marks outside its Pane Group when a Snoozed Pane gives up selection", function()
    local t = terminal("snoozing")
    local question = panes.split(t, "right", {factory = function() return FakeTerminal("question") end})
    local result, bell, next_file = terminal("result"), terminal("bell"), file()
    for _, pane in ipairs {question, result, bell} do pane.current_view.state = "running" end
    bell.current_view.bell_at = os.time()
    core.project_sidebar = {{path = core.root_project().path, terminals = {
      {id = "question", state = "running", agent_state = "blocked", agent_since = os.time()},
      {id = "result", state = "running", agent_state = "done", agent_since = os.time()},
    }}}
    panes.focus(t)
    snooze(t)
    test.equal(panes.active(), question, "a marked Pane of the same Pane Group must take focus")
    snooze(question)
    test.equal(panes.active(), next_file, "automatic selection consumed an attention mark in another group")
    request {action = "focus", pane = result.id}
    test.equal(panes.active(), result, "manual selection must still reach an Unread Result")
  end)

  test.it("shows the Project Launcher when Snooze leaves no Pane without an attention mark", function()
    local t, unread = terminal("snoozing"), terminal("unread")
    unread.current_view.state, unread.current_view.bell_at = "running", os.time()
    panes.focus(t)
    snooze(t)
    test.is_nil(panes.active(), "automatic selection must leave the Unread Result alone")
    test.is_nil(core.active_view, "the Snoozed View must not keep keyboard input")
    test.ok(require("core.project_launcher").shown())
    test.equal(panes.count(), 2, "showing the Launcher must retain the Panes")
    panes.focus(unread)
    snooze(unread)
    test.ok(require("core.project_launcher").shown(), "only Snoozed Panes remain")
    test.ok(panes.validate())
  end)

  test.it("unloads a Snoozed Pi only after it stays idle, and never while the user looks at it", function()
    local snoozed_panes = require "core.snoozed_panes"
    local a, t, awake = file(), terminal("t"), terminal("awake")
    local blocker, unloaded, now, get_time = nil, {}, 1000, system.get_time
    for _, pane in ipairs {t, awake} do
      local view = pane.current_view
      view.agent_app = "pi"
      function view:can_unload() return true end
      function view:unload_blocker() return blocker end
      function view:unload() unloaded[#unloaded + 1] = self.session_id end
    end
    snooze(t)
    system.get_time = function() return now end
    local ok, err = pcall(function()
      local function check(seconds) now = now + seconds; snoozed_panes.unload_idle() end
      panes.focus(t)
      check(0); check(3600)
      test.same(unloaded, {}, "The shown Pi was unloaded")
      panes.focus(a)
      check(0); check(snoozed_panes.IDLE - 1)
      -- A session move looks idle, then works again.
      blocker = "working"; check(0.5)
      blocker = nil; check(0.4); check(snoozed_panes.IDLE - 1)
      test.same(unloaded, {}, "A short idle time between two turns unloaded Pi")
      check(2)
      test.same(unloaded, {"t"})
    end)
    system.get_time = get_time
    test.ok(ok, err)
  end)

  test.it("shows a Snoozed Pane on request and keeps it snoozed", function()
    local a, t = file(), terminal("t")
    snooze(t)
    request {action = "focus", pane = t.id}
    test.equal(panes.active(), t)
    test.equal(panes.visible_group(), t.group)
    test.ok(report_item(t).snoozed)
    test.same(panes.navigable(), {a})
  end)

  test.it("wakes a Snoozed Pane that the Sidebar drops on the work area", function()
    local title, projects = core.title_bar, core.projects
    core.title_bar, core.projects = require("core.titlebar")(), {{path = "C:/Project"}}
    local a, t = file(), terminal("t")
    snooze(t)
    panes.focus(a)
    layout.update_rects(a.group.root, {x = 0, y = 50, w = 200, h = 100})
    -- A drop on the middle swaps the two Panes.
    request({action = "drag", phase = "drop", source = "C:/Project", pane = t.id}, 100, 100)
    core.title_bar, core.projects = title, projects
    test.is_nil(report_item(t).snoozed)
    test.is_nil(report_item(a).snoozed, "the swap hid the other Pane")
    test.equal(panes.active(), t)
  end)

  test.it("keeps a Snoozed Pane snoozed when the Sidebar moves it beside another one", function()
    local first, a, second = terminal("first"), file(), terminal("second")
    snooze(first)
    snooze(second)
    panes.focus(a)
    request {action = "move", pane = second.id, target = {mode = "group", anchor = first.id, side = "before"}}
    test.same(panes.ordered(), {second, first, a})
    test.ok(report_item(second).snoozed, "the move ended the Snooze")
    test.ok(report_item(first).snoozed)
    test.same(panes.navigable(), {a})
  end)

  -- Snoozes a Terminal for each of `names`, puts them in one Pane Group, and focuses a file.
  local function snoozed_group(...)
    local a, list = file(), {}
    for _, name in ipairs {...} do
      local t = terminal(name)
      snooze(t)
      if list[1] then
        request {action = "move", pane = t.id, target = {mode = "join", anchor = list[#list].id, side = "after"}}
      end
      list[#list + 1] = t
    end
    panes.focus(a)
    return a, table.unpack(list)
  end

  test.it("groups Snoozed Panes that the Sidebar joins, and keeps one snoozed that leaves the group", function()
    local a, x, y, z = snoozed_group("x", "y", "z")
    test.same(members(x), {x, y, z})
    test.same(panes.navigable(), {a}, "joining ended a Snooze")
    request {action = "move", pane = y.id, target = {mode = "group", anchor = x.id, side = "before"}}
    test.same(members(y), {y})
    test.same(members(x), {x, z})
    test.same(panes.navigable(), {a}, "leaving the group ended a Snooze")
  end)

  test.it("wakes only the due Pane of a Snoozed Pane Group", function()
    for _, look in ipairs {false, true} do
      panes.reset_for_tests()
      local a, x, y, z = snoozed_group("x", "y", "z")
      if look then panes.focus(y) end
      local now = os.time()
      storage.save("sidebar", "snoozes", {x = now + 3600, y = now - 10, z = now + 7200})
      require("core.snoozed_panes").check()
      test.same(members(y), {y})
      test.same(members(x), {x, z})
      test.same(panes.navigable(), look and {a, y} or {y, a}, "a hidden Pane did not wake first, or a shown one moved")
      test.equal(panes.active(), look and y or a)
      test.ok(panes.is_visible(panes.active()), "the active Pane does not show")
    end
  end)

  test.it("wakes a Snoozed Pane Group with its layout when all its Panes are due", function()
    local a, x, y = snoozed_group("x", "y")
    local single = terminal("single")
    snooze(single)
    panes.focus(a)
    local now = os.time()
    storage.save("sidebar", "snoozes", {x = now - 10, y = now - 30, single = now - 20})
    require("core.snoozed_panes").check()
    test.same(members(x), {x, y})
    test.same(members(single), {single})
    test.same(panes.navigable(), {x, y, single, a})
  end)

  test.it("keeps a new Pane beside a shown Snoozed Pane until the user leaves, and never hides it", function()
    local a, t = file(), terminal("t")
    snooze(t)
    storage.save("sidebar", "snoozes", {t = os.time() + 3600})
    panes.focus(t)
    local new = panes.split(t, "right", {factory = function() return View() end})
    local snoozed_panes = require "core.snoozed_panes"
    snoozed_panes.check()
    test.same(members(t), {t, new}, "the new Pane left while the user looked at it")
    panes.focus(a)
    snoozed_panes.check()
    test.same(members(t), {t})
    test.same(panes.navigable(), {new, a})
  end)

  test.it("gives a Snoozed Pane no Pane number", function()
    local projects = {{path = "C:/A", panes = {
      {id = "current", focused = 100},
      {id = "snoozed", focused = 90, snoozed = true, terminal = {session = "s", state = "running", bell = 10}},
      {id = "recent", focused = 80},
    }}}
    local numbers = numbered.numbers(projects, {}, {})
    test.equal(numbers[numbered.key("C:/A", "recent")], 1)
    test.is_nil(numbers[numbered.key("C:/A", "snoozed")])
  end)

  test.it("wakes due Snoozed Panes together in Pane Groups of at most three, oldest Snooze first", function()
    local a = file()
    local t1, t2, t3, t4, t5 = terminal("t1"), terminal("t2"), terminal("t3"), terminal("t4"), terminal("t5")
    for _, pane in ipairs {t1, t2, t3, t4, t5} do snooze(pane) end
    panes.focus(a)
    local now = os.time()
    storage.save("sidebar", "snoozes", {t1 = now - 10, t2 = now - 40, t3 = now - 30, t4 = now - 20, t5 = now + 3600})
    require("core.snoozed_panes").check()
    test.same(members(t2), {t2, t3, t4})
    test.same(members(t1), {t1})
    test.is_nil(report_item(t1).snoozed)
    test.is_nil(report_item(t2).snoozed)
    test.ok(report_item(t5).snoozed, "a Snooze that is not due ended")
    test.same(panes.navigable(), {t2, t3, t4, t1, a}, "the woken Panes are not first")
    test.equal(panes.active(), a, "a woken Pane took focus")
  end)

  test.it("leaves a shown Snoozed Pane in place when it wakes", function()
    local a, t1, t2 = file(), terminal("t1"), terminal("t2")
    snooze(t1); snooze(t2)
    panes.focus(t1)
    local now = os.time()
    storage.save("sidebar", "snoozes", {t1 = now - 20, t2 = now - 10})
    require("core.snoozed_panes").check()
    test.same(members(t1), {t1})
    test.same(members(t2), {t2})
    test.same(panes.navigable(), {t2, a, t1})
    test.equal(panes.active(), t1)
  end)

  test.it("wakes a Snoozed Pane when the user removes its Snooze", function()
    local a, t = file(), terminal("t")
    storage.save("sidebar", "snoozes", {t = os.time() + 3600})
    snooze(t)
    storage.clear("sidebar", "snoozes")
    request {action = "unsnooze", pane = t.id}
    test.is_nil(report_item(t).snoozed)
    test.same(panes.navigable(), {t, a})
  end)

  test.it("keeps Snoozed Panes in the Workspace", function()
    local a, t = file(), terminal("t")
    snooze(t)
    local state = panes.save_workspace_state(function(view)
      return {module = "test", state = {session = view.session_id}}
    end)
    test.ok(panes.restore_workspace_state(state, function(saved_view)
      return saved_view.state.session and FakeTerminal(saved_view.state.session) or View()
    end))
    local restored = panes.ordered()
    test.equal(#restored, 2)
    test.is_nil(report_item(restored[1]).snoozed)
    test.ok(report_item(restored[2]).snoozed, "the restored Pane is not snoozed")
    test.ok(a)
  end)

  test.it("keeps a Snoozed Pane Group in the Workspace", function()
    snoozed_group("x", "y")
    local state = panes.save_workspace_state(function(view)
      return {module = "test", state = {session = view.session_id}}
    end)
    test.ok(panes.restore_workspace_state(state, function(saved_view)
      return saved_view.state.session and FakeTerminal(saved_view.state.session) or View()
    end))
    local restored = panes.ordered()
    test.same(members(restored[2]), {restored[2], restored[3]})
    test.same(panes.navigable(), {restored[1]})
  end)

  test.it("applies a saved Snooze when the Workspace or a recovered Terminal has no Snooze flag", function()
    local a, t = file(), terminal("t")
    panes.focus(a)
    test.ok(storage.save("sidebar", "snoozes", {t = os.time() + 3600}))
    require("core.snoozed_panes").check()
    test.ok(report_item(t).snoozed, "the saved Snooze did not hide the recovered Terminal")
    test.equal(panes.active(), a, "recovery changed focus")
  end)

  test.it("keeps a Snoozed Pane when its saved times cannot be read", function()
    file()
    local t = terminal("t")
    snooze(t)
    local load_file = system.load_file
    system.load_file = function(path, ...)
      if path:match("[/\\]sidebar[/\\]snoozes$") then return nil, "Access denied", "access" end
      return load_file(path, ...)
    end
    local ok, err = pcall(require("core.snoozed_panes").check)
    system.load_file = load_file
    test.ok(ok, err)
    test.ok(report_item(t).snoozed, "a failed read woke the Pane")
  end)

  test.it("checks the saved times without a file call on the UI thread", function()
    local blocking_calls = require "core.blocking_calls"
    file()
    local due, later = terminal("due"), terminal("later")
    snooze(due); snooze(later)
    storage.save("sidebar", "snoozes", {due = os.time() - 10, later = os.time() + 3600})
    refresh() -- Loads the modules that the check needs.
    snooze(due)
    blocking_calls.start()
    local ok, err = pcall(refresh)
    local callers = blocking_calls.callers()
    blocking_calls.stop()
    test.ok(ok, err)
    for _, caller in ipairs(callers) do
      test.not_ok(caller.stack:find("snoozed_panes", 1, true), caller.name .. " at " .. caller.stack)
    end
    test.is_nil(report_item(due).snoozed)
    test.ok(report_item(later).snoozed)
  end)

  test.it("does not undo a Snooze or a wake that comes while the saved times are read", function()
    file()
    local t = terminal("t")
    refresh(function() snooze(t) end)
    test.ok(report_item(t).snoozed, "times from before the Snooze woke the Pane")
    storage.save("sidebar", "snoozes", {t = os.time() + 3600})
    refresh(function() request {action = "unsnooze", pane = t.id} end)
    test.is_nil(report_item(t).snoozed, "times from before the wake hid the Pane")
  end)

  test.it("keeps a Snoozed Pane when the worker cannot read its saved times", function()
    file()
    local t = terminal("t")
    snooze(t)
    local path = USERDIR .. PATHSEP .. "storage" .. PATHSEP .. "sidebar" .. PATHSEP .. "snoozes"
    storage.save("sidebar", "snoozes", {})
    local broken = assert(io.open(path, "wb")); broken:write("return {"); broken:close()
    refresh()
    test.ok(report_item(t).snoozed, "a failed read woke the Pane")
  end)

  test.it("wakes a due Pane when another saved time is invalid", function()
    file()
    local due = terminal("due")
    snooze(due)
    storage.save("sidebar", "snoozes", {due = os.time() - 1, broken = "tomorrow"})
    refresh()
    test.is_nil(report_item(due).snoozed, "one invalid time stopped every Snooze")
  end)

  test.it("wakes a Pane at its last known time when the saved times become unreadable", function()
    file()
    local t = terminal("t")
    snooze(t)
    storage.save("sidebar", "snoozes", {t = os.time() + 2})
    refresh()
    test.ok(report_item(t).snoozed)
    local path = USERDIR .. PATHSEP .. "storage" .. PATHSEP .. "sidebar" .. PATHSEP .. "snoozes"
    local broken = assert(io.open(path, "wb")); broken:write("return {"); broken:close()
    local deadline = system.get_time() + 20
    repeat coroutine.yield(0.2); refresh() until not report_item(t).snoozed or system.get_time() > deadline
    test.is_nil(report_item(t).snoozed, "the Snooze never ended")
  end)

  test.it("restores a shown Terminal's Snooze without taking focus away", function()
    file()
    local t = terminal("t")
    panes.focus(t)
    test.ok(storage.save("sidebar", "snoozes", {t = os.time() + 3600}))
    require("core.snoozed_panes").check()
    test.ok(report_item(t).snoozed)
    test.equal(panes.active(), t, "Snooze recovery took focus away")
    test.equal(panes.visible_group(), t.group)
  end)

  test.it("does not hide a file whose Pane history holds a Snoozed Terminal", function()
    local a, t = file(), terminal("t")
    panes.present(View(), {pane = t, focus = true})
    test.ok(storage.save("sidebar", "snoozes", {t = os.time() + 3600}))
    require("core.snoozed_panes").check()
    test.is_nil(report_item(t).snoozed, "a history Terminal hid the current View")
    test.same(panes.navigable(), {a, t})
    test.equal(panes.active(), t)
  end)
end)
