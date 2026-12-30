local core = require "core"
local command = require "core.command"
local common = require "core.common"
local panes = require "core.panes"
local pane_report = require "core.pane_report"
local tab_groups = require "core.tab_groups"
local layout = require "core.pane_layout"
local dialog = require "core.ui.dialog"
local storage = require "core.storage"
local RootPanel = require "core.rootpanel"
local View = require "core.view"
local test = require "core.test"

local Tab = View:extend()
function Tab:new(name)
  Tab.super.new(self)
  self.name, self.terminal_view, self.session_id = name, true, name
end
function Tab:get_name() return self.name end

local function open(name) return panes.create {factory = function() return Tab(name) end} end

-- The Project's Tabs as the Sidebar lists them: "a [work: b c] d", with "b+c" for a split.
local function shown()
  local parts, seen, inside = {}, {}, nil
  local report = pane_report.build()
  local function empty(before)
    for _, group in ipairs(report.tab_groups or {}) do
      local used = false
      for _, item in ipairs(report) do used = used or item.tab_group == group.id end
      if not used and group.before == before and not seen[group.id] then
        seen[group.id] = true
        parts[#parts + 1] = "[" .. group.name .. "]"
      end
    end
  end
  local previous
  for _, item in ipairs(report) do
    if item.tab_group ~= inside then
      if inside then parts[#parts] = parts[#parts] .. "]" end
      if not item.tab_group then empty(item.id) end
      inside = item.tab_group
      if inside then
        empty(item.id)
        parts[#parts + 1] = "[" .. tab_groups.find(inside).name .. ":"
      end
    else empty(item.id) end
    if previous == item.group then parts[#parts] = parts[#parts] .. "+" .. item.name
    else parts[#parts + 1] = item.name end
    previous = item.group
  end
  if inside then parts[#parts] = parts[#parts] .. "]" end
  empty(nil)
  return table.concat(parts, " ")
end

-- Seam: shell requests delivered through the public event handler.
local function request(value) core.on_event("panerequest", common.serialize(value, {escape = true}), -1, -1, 0) end

test.describe("Tab Groups", function()
  local saved
  test.before_each(function()
    panes.reset_for_tests()
    saved = {root = core.root_panel, focus = core.set_active_view, active = core.active_view}
    core.set_active_view = function(view) core.active_view = view end
    core.root_panel = RootPanel()
    storage.clear("sidebar", "snoozes")
  end)
  test.after_each(function()
    panes.reset_for_tests()
    core.root_panel, core.set_active_view, core.active_view = saved.root, saved.focus, saved.active
    storage.clear("sidebar", "snoozes")
  end)

  local function filled()
    local d, c, b, a = open "d", open "c", open "b", open "a"
    local work = test.ok(tab_groups.create {name = "work"})
    test.ok(panes.set_tab_group({b, c}, work.id))
    test.ok(panes.move_tab_group(work.id))
    return work, a, b, c, d
  end

  test.it("comes first in the Project, and so does a new Tab in it", function()
    local work = filled()
    test.ok(tab_groups.create {name = "idle"})
    test.equal(shown(), "[idle] a d [work: b c]")
    open "e"
    test.equal(shown(), "e [idle] a d [work: b c]")
    command.add(nil, {["test:open_tab"] = function() open "new" end})
    request {action = "perform", command = "test:open_tab", tab_group = work.id}
    test.equal(shown(), "e [idle] a d [work: new b c]")
    test.ok(tab_groups.create {name = "last"})
    test.equal(shown(), "[last] e [idle] a d [work: new b c]")
    for _, group in ipairs(tab_groups.list()) do
      if group.name == "idle" then
        request {action = "perform", command = "test:open_tab", tab_group = group.id}
      end
    end
    test.equal(shown(), "[last] e [idle: new] a d [work: new b c]")
    command.map["test:open_tab"] = nil
  end)

  test.it("keeps its Tabs together and stays when it is empty", function()
    local work, a, b, c, d = filled()
    test.equal(shown(), "a d [work: b c]")
    request {action = "move", pane = a.id, target = {mode = "group", tab_group = work.id}}
    test.equal(shown(), "d [work: b c a]")
    for _, pane in ipairs {a, b, c} do panes.close(pane, {force = true}) end
    test.equal(shown(), "d [work]")
    open "e"
    test.equal(shown(), "e d [work]")
    test.ok(tab_groups.remove(work.id))
    test.equal(shown(), "e d")
  end)

  test.it("leaves its Tabs in place when the user removes it", function()
    local work, _, b = filled()
    test.ok(tab_groups.remove(work.id))
    test.equal(shown(), "a d b c")
    test.equal(tab_groups.of(b), nil)
    -- A Tab from another Project can name a group that this Project does not have.
    local moved = panes.create {factory = function() return Tab "moved" end, tab_group = "tabs-elsewhere"}
    test.equal(moved.group.tab_group, nil)
  end)

  test.it("takes a Tab dropped among its Tabs and gives back one dropped outside", function()
    local work, a, b, c, d = filled()
    request {action = "move", pane = d.id, target = {mode = "group", anchor = c.id, side = "before"}}
    test.equal(shown(), "a [work: b d c]")
    request {action = "move", pane = b.id, target = {mode = "group", anchor = a.id, side = "before"}}
    test.equal(shown(), "b a [work: d c]")
    -- The last Tab leaves the group at the group's edge.
    request {action = "move", pane = c.id, target = {mode = "group", anchor = c.id, side = "after", tab_group = false}}
    test.equal(shown(), "b a [work: d] c")
    -- A Tab beside the group joins it without another move.
    request {action = "move", pane = c.id, target = {mode = "group", anchor = d.id, side = "after"}}
    test.equal(shown(), "b a [work: d c]")
    request {action = "move", pane = d.id, target = {mode = "group"}}
    test.equal(shown(), "b a [work: c] d")
  end)

  test.it("moves as one block and never into another group", function()
    local work, a, b, c, d = filled()
    local home = test.ok(tab_groups.create {name = "home"})
    panes.set_tab_group({a, d}, home.id)
    test.equal(shown(), "[home: a d] [work: b c]")
    request {action = "tab_group", op = "move", id = home.id}
    test.equal(shown(), "[work: b c] [home: a d]")
    request {action = "tab_group", op = "move", id = home.id, anchor = c.id, side = "before"}
    test.equal(shown(), "[home: a d] [work: b c]")
    request {action = "tab_group", op = "move", id = home.id, anchor = work.id, side = "after"}
    test.equal(shown(), "[work: b c] [home: a d]")
    request {action = "tab_group", op = "move", id = work.id}
    test.equal(shown(), "[home: a d] [work: b c]")
  end)

  test.it("moves an empty group and keeps its place", function()
    local b, a = open "b", open "a"
    local idle = test.ok(tab_groups.create {name = "idle"})
    test.equal(shown(), "[idle] a b")
    request {action = "tab_group", op = "move", id = idle.id, anchor = b.id, side = "before"}
    test.equal(shown(), "a [idle] b")
    panes.close(a, {force = true})
    test.equal(shown(), "[idle] b")
    panes.close(b, {force = true})
    test.equal(shown(), "[idle]")
  end)

  test.it("keeps a split together and takes one Tab out of it", function()
    local work, a, b, c = filled()
    panes.split(b, "right", {factory = function() return Tab "b2" end})
    test.equal(shown(), "a d [work: b+b2 c]")
    request {action = "tab_group", op = "leave", tab = b.id}
    test.equal(shown(), "a d [work: c] b+b2")
    request {action = "move", pane = b.id, target = {mode = "group", tab_group = work.id}}
    test.equal(shown(), "a d [work: c b] b2")
  end)

  test.it("keeps a Snoozed Tab in its group and wakes it there", function()
    local work, a, b, c = filled()
    storage.save("sidebar", "snoozes", {b = os.time() + 3600})
    request {action = "snooze", pane = b.id}
    test.ok(b.group.snoozed)
    test.equal(tab_groups.of(b), work)
    request {action = "unsnooze", pane = b.id}
    test.not_ok(b.group.snoozed)
    test.equal(shown(), "a d [work: b c]")
    test.equal(#layout.leaves(b.group.root), 1)
  end)

  -- A Tab Group whose Panes b and c are Snoozed in one split.
  local function snoozed_split()
    local work, a, b, c, d = filled()
    for _, pane in ipairs {b, c} do request {action = "snooze", pane = pane.id} end
    request {action = "move", pane = c.id, target = {mode = "join", anchor = b.id, side = "after"}}
    panes.focus(a)
    test.equal(shown(), "a d [work: b+c]"); test.ok(panes.is_snoozed(b))
    return work, a, b, c, d
  end

  test.it("wakes a Snoozed split in its group, whole or one Tab at a time", function()
    local snoozed_panes = require "core.snoozed_panes"
    local _, _, b, c = snoozed_split()
    snoozed_panes.check {b = os.time() - 5, c = os.time() - 5}
    test.equal(shown(), "a d [work: b+c]", "The Wakeup of the group broke the split")
    test.not_ok(panes.is_snoozed(b)); test.not_ok(panes.is_snoozed(c))

    panes.reset_for_tests()
    _, _, b, c = snoozed_split()
    snoozed_panes.check {b = os.time() - 5, c = os.time() + 3600}
    test.equal(shown(), "a d [work: c b]")
    test.not_ok(panes.is_snoozed(b)); test.ok(panes.is_snoozed(c))
  end)

  test.it("keeps the Snooze and the group of a Tab that leaves a Snoozed split", function()
    local work, _, b, c = snoozed_split()
    request {action = "move", pane = c.id, target = {mode = "group", anchor = b.id, side = "before"}}
    test.equal(shown(), "a d [work: c b]")
    test.ok(panes.is_snoozed(b)); test.ok(panes.is_snoozed(c))
    -- Also for Terminals that a restart cannot load.
    request {action = "move", pane = c.id, target = {mode = "join", anchor = b.id, side = "after"}}
    local function save(view) return {module = "plugins.terminal", state = {session_id = view.session_id}} end
    local state = panes.save_workspace_state(save)
    test.ok(panes.restore_workspace_state(state, function(item)
      if item.state.session_id == "b" or item.state.session_id == "c" then error("no Terminal") end
      return Tab(item.state.session_id)
    end))
    local kept = 0
    for _, group in ipairs(panes.save_workspace_state(save).groups) do
      if group.snoozed and group.tab_group == work.id then kept = kept + 1 end
    end
    test.equal(kept, 2)
  end)

  test.it("survives a restart, with an empty group in its place", function()
    local work, a, b, c, d = filled()
    test.ok(tab_groups.update(work.id, {color = "green", wake = {minute = 540, days = {2, 6}}, prompt = "Go on\nplease"}))
    local idle = test.ok(tab_groups.create {name = "idle"})
    panes.move_tab_group(idle.id, d.id, "before")
    local before = shown()
    test.equal(before, "a [idle] d [work: b c]")
    local state = panes.save_workspace_state(function(view) return {module = "test", state = {name = view.name}} end)
    panes.reset_for_tests()
    test.equal(#tab_groups.list(), 0)
    test.ok(panes.restore_workspace_state(state, function(record) return Tab(record.state.name) end))
    test.equal(shown(), before)
    local restored = tab_groups.find(work.id)
    test.equal(restored.color, "green"); test.equal(restored.prompt, "Go on\nplease")
    test.same(restored.wake, {minute = 540, days = {2, 6}})
  end)

  test.it("starts with a Tab in its place and asks for the name", function()
    local c, b, a = open "c", open "b", open "a"
    request {action = "tab_group", op = "create", tab = b.id}
    local shown_dialog = test.ok(dialog.current())
    test.equal(shown(), "a [New Group: b] c")
    shown_dialog:perform("select_all")
    shown_dialog.name:on_text("Night work")
    shown_dialog.colors:toggle(1)
    shown_dialog:confirm()
    test.equal(dialog.current(), nil)
    test.equal(shown(), "a [Night work: b] c")
    test.equal(tab_groups.of(b).color, tab_groups.COLORS[1])
    -- The same color again removes it. An empty name is refused.
    request {action = "tab_group", op = "customize", id = tab_groups.of(b).id}
    shown_dialog = dialog.current()
    shown_dialog.colors:toggle(1)
    test.equal(tab_groups.of(b).color, nil)
    shown_dialog.name:set_text("x"); shown_dialog:perform("select_all"); shown_dialog:perform("backspace")
    test.not_ok(shown_dialog.name:submit())
    shown_dialog:close()
    test.equal(shown(), "a [Night work: b] c")
  end)

  test.it("sets a Wakeup, its days, and removes it in the Dialog", function()
    local work = filled()
    request {action = "tab_group", op = "customize", id = work.id}
    local shown_dialog = test.ok(dialog.current())
    local function shows(control)
      dialog.update()
      for _, other in ipairs(shown_dialog.live) do if other == control then return true end end
      return false
    end
    -- Without a Wakeup, its settings do not show.
    test.not_ok(shows(shown_dialog.time)); test.not_ok(shows(shown_dialog.days)); test.not_ok(shows(shown_dialog.prompt))
    test.ok(shown_dialog.wakes:toggle())
    test.ok(shows(shown_dialog.time)); test.ok(shows(shown_dialog.days)); test.ok(shows(shown_dialog.prompt))
    test.same(work.wake, {minute = 540})
    test.equal(shown_dialog.focused, shown_dialog.time, "The time takes the next typed digits")
    -- The week starts on Monday, so 6 and 7 are the weekend.
    shown_dialog.days:toggle(6); shown_dialog.days:toggle(7)
    test.same(work.wake, {minute = 540, days = {2, 3, 4, 5, 6}})
    -- A new time keeps the days. It applies when the focus leaves it.
    shown_dialog:focus(shown_dialog.time)
    shown_dialog.time:on_text("18:30")
    dialog.update()
    test.equal(work.wake.minute, 540); test.equal(shown_dialog.time.value, 1110)
    shown_dialog:focus(shown_dialog.name)
    test.same(work.wake, {minute = 1110, days = {2, 3, 4, 5, 6}})
    -- Off and on again gives the same Wakeup back.
    test.ok(shown_dialog.wakes:toggle()); test.equal(work.wake, nil)
    test.not_ok(shows(shown_dialog.time))
    test.ok(shown_dialog.wakes:toggle())
    test.same(work.wake, {minute = 1110, days = {2, 3, 4, 5, 6}})
    -- An agent's change shows.
    test.ok(tab_groups.update(work.id, {wake = {minute = 1125, days = work.wake.days}})); dialog.update()
    test.equal(shown_dialog.time.value, 1125)
    -- The last day stays on.
    for index = 1, 5 do shown_dialog.days:toggle(index) end
    test.same(work.wake.days, {6})
    -- Enter starts a line in the prompt. Escape closes the Dialog and keeps the text.
    test.equal(work.since, nil)
    shown_dialog:focus(shown_dialog.prompt)
    shown_dialog.prompt:on_text("Check the build")
    shown_dialog:confirm()
    shown_dialog.prompt:on_text("and report")
    shown_dialog:cancel()
    test.equal(dialog.current(), nil)
    test.equal(work.prompt, "Check the build\nand report")
    -- The prompt starts with the next Wakeup. Its text can change without a new start.
    test.ok(work.since and work.since <= os.time())
    work.since = 5
    test.ok(tab_groups.update(work.id, {prompt = "Other"})); test.equal(work.since, 5)
    test.ok(tab_groups.update(work.id, {wake = {minute = 60}})); test.ok(work.since > 5)
    request {action = "tab_group", op = "customize", id = work.id}
    shown_dialog = dialog.current()
    test.equal(shown_dialog.prompt:get_text(), "Other")
    test.ok(shown_dialog.wakes:toggle())
    test.equal(work.wake, nil)
    shown_dialog:close()
  end)

  test.it("moves the Snoozes that wait for it when its Wakeup changes", function()
    local work, _, b = filled()
    local sent, send = {}, system.pane_request
    system.pane_request = function(route, _, text)
      sent[#sent + 1] = {route, require("core.json").decode(text)}
      return true
    end
    local ok, err = pcall(function()
      test.ok(tab_groups.update(work.id, {wake = {minute = 540}}))
      test.equal(#sent, 0, "Nothing waits yet")
      panes.snooze(b)
      test.ok(tab_groups.update(work.id, {name = "renamed"}))
      test.equal(#sent, 0)
      test.ok(tab_groups.update(work.id, {wake = {minute = 600}}))
      test.equal(sent[1][1], "sidebar")
      test.same(sent[1][2].sessions, {"b"})
      test.equal(os.date("%H:%M", sent[1][2].from) .. " " .. os.date("%H:%M", sent[1][2].to), "09:00 10:00")
      -- Without a Wakeup the saved times stay, so no Tab can wait forever.
      test.ok(tab_groups.update(work.id, {wake = false}))
      test.equal(#sent, 1)
    end)
    system.pane_request = send
    assert(ok, err)
  end)

  test.it("takes the View that its menu opens", function()
    local work = filled()
    request {action = "perform", command = "editor:open", tab_group = work.id}
    test.equal(#tab_groups.members(work.id), 3)
  end)

  test.it("refuses an invalid change and keeps the old values", function()
    local work = filled()
    test.not_ok(tab_groups.update(work.id, {name = "  "}))
    test.not_ok(tab_groups.update(work.id, {wake = {minute = 5000}}))
    test.not_ok(tab_groups.update(work.id, {color = "plaid"}))
    test.equal(tab_groups.find(work.id).name, "work")
    test.ok(tab_groups.update(work.id, {wake = {minute = 5}, color = "red"}))
    test.ok(tab_groups.update(work.id, {wake = false, color = false}))
    test.equal(work.wake, nil); test.equal(work.color, nil)
    test.not_ok(tab_groups.create {name = ""})
    test.not_ok(panes.set_tab_group({panes.ordered()[1]}, "missing"))
  end)
end)

test.describe("Tabs by branch", function()
  local saved
  test.before_each(function()
    panes.reset_for_tests()
    saved = {root = core.root_panel, focus = core.set_active_view, active = core.active_view}
    core.set_active_view = function(view) core.active_view = view end
    core.root_panel = RootPanel()
  end)
  test.after_each(function()
    panes.reset_for_tests()
    core.root_panel, core.set_active_view, core.active_view = saved.root, saved.focus, saved.active
  end)

  test.it("keeps the main branch first, then each branch together, then the Tab Groups", function()
    local e, d, c, b, a = open "e", open "d", open "c", open "b", open "a"
    local work = test.ok(tab_groups.create {name = "work"})
    test.ok(panes.set_tab_group({b}, work.id))
    test.equal(shown(), "[work: b] a c d e")
    panes.set_branches {a = "side", d = "side", c = "fix", e = false}
    test.equal(shown(), "e a d c [work: b]")
    test.equal(panes.branch(d), "side")
    test.equal(pane_report.build()[2].branch, "side")
    -- A drop anywhere lands in the Tab's own branch.
    request {action = "move", pane = b.id, target = {mode = "group"}}
    test.equal(shown(), "e b a d c [work]")
    panes.set_branches {b = "fix"}
    test.equal(shown(), "e a d b c [work]", "A moved agent did not go to its branch")
    -- A split stays with its first Pane.
    request {action = "move", pane = c.id, target = {mode = "join", anchor = a.id, side = "after"}}
    test.equal(shown(), "e a+c d b [work]")
  end)

  test.it("moves a complete branch, but not before the main branch", function()
    local d, c, b, a = open "d", open "c", open "b", open "a"
    panes.set_branches {b = "side", c = "fix", d = "side"}
    test.equal(shown(), "a b d c")
    request {action = "branch", pane = c.id, anchor = b.id, side = "before"}
    test.equal(shown(), "a c b d")
    request {action = "branch", pane = c.id, anchor = b.id, side = "after"}
    test.equal(shown(), "a b d c")
    request {action = "branch", pane = c.id, anchor = a.id, side = "before"}
    test.equal(shown(), "a c b d")
    test.not_ok(panes.move_branch(a, b, "after"))
  end)

  test.it("keeps the order when the Project has no known repository", function()
    open "c"
    local b = open "b"
    open "a"
    panes.set_branches {b = "side"}
    test.equal(shown(), "a c b")
    panes.set_branches(nil)
    panes.focus(b)
    request {action = "move", pane = b.id, target = {mode = "group", anchor = panes.ordered()[1].id, side = "before"}}
    test.equal(shown(), "b a c")
    test.is_nil(pane_report.build()[1].branch)
  end)

  test.it("remembers the branch of an agent that has not started yet", function()
    open "b"
    open "a"
    panes.set_branches {a = "side", b = false}
    local function save()
      return panes.save_workspace_state(function(view) return {module = "test", state = {session_id = view.name}} end)
    end
    local state = save()
    test.same(state.branches, {a = "side"})
    test.ok(panes.restore_workspace_state(state, function(saved) return Tab(saved.state.session_id) end))
    test.equal(shown(), "b a")
    -- The Terminal of "a" did not report its folder yet.
    panes.set_branches {b = false}
    test.equal(shown(), "b a")
    test.equal(pane_report.build()[2].branch, "side")
    panes.set_branches {a = false, b = false}
    test.is_nil(pane_report.build()[2].branch)
    test.is_nil(save().branches)
  end)
end)
