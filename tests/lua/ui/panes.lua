local panes = require "core.panes"
local core = require "core"
local command = require "core.command"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local layout = require "core.pane_layout"
local View = require "core.view"
local test = require "core.test"

local FakeView = View:extend()

function FakeView:new(name)
  FakeView.super.new(self)
  self.name = name
end

function FakeView:get_name()
  return self.name
end

function FakeView:get_navigation_state()
  return { place = self.place }
end

function FakeView:set_navigation_state(state)
  self.place = state and state.place
end

function FakeView:duplicate()
  if not self.copy_name then return nil end
  local copy = FakeView(self.copy_name)
  copy.place = self.place
  return copy
end

function FakeView:try_close(close)
  close()
end

local function factory(name)
  return function() return FakeView(name) end
end

local function names(values)
  local result = {}
  for _, pane in ipairs(values) do result[#result + 1] = pane.current_view:get_name() end
  return result
end

-- Panes in the order of their creation. A new Pane comes first without this.
local function append(opts)
  opts.after_group = panes.groups[#panes.groups]
  return panes.create(opts)
end

test.describe("Pane manager", function()
  local set_active_view
  local global_prompt_enter
  local project_sidebar

  test.before_each(function()
    panes.reset_for_tests()
    set_active_view = core.set_active_view
    global_prompt_enter = core.global_prompt_bar.enter
    project_sidebar = core.project_sidebar
    core.set_active_view = function(view) core.active_view = view end
  end)

  test.after_each(function()
    panes.reset_for_tests()
    core.set_active_view = set_active_view
    core.global_prompt_bar.enter = global_prompt_enter
    core.project_sidebar = project_sidebar
  end)

  test.it("owns Pane commands under the pane prefix", function()
    for _, name in ipairs {
      "pane:close", "pane:new_group", "pane:split_right",
      "pane:copy_view_to", "pane:move_view_to", "pane:move_view_to_split_right",
      "pane:move_view_to_split_down", "pane:move_to",
      "pane:move_before", "pane:move_after", "pane:focus_next",
    } do
      test.not_nil(command.map[name], name)
    end
  end)

  test.it("accepts zero Panes", function()
    test.equal(panes.count(), 0)
    test.same(panes.ordered(), {})
    test.is_nil(panes.active())
    test.is_nil(panes.visible_group())
    test.ok(panes.validate())
  end)

  test.it("creates Pane 1 in one group", function()
    local first = panes.create { factory = factory("one") }
    test.equal(panes.count(), 1)
    test.equal(panes.number(first), 1)
    test.equal(first.current_view:get_name(), "one")
    test.equal(panes.active(), first)
    test.equal(panes.visible_group(), first.group)
    test.same(names(panes.ordered()), { "one" })
    test.ok(panes.validate())
  end)

  test.it("puts each new Pane first, as a singleton group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.create { factory = factory("two") }
    test.same(names(panes.ordered()), { "two", "one" })
    test.equal(panes.number(two), 1)
    test.equal(panes.number(one), 2)
    test.not_equal(one.group, two.group)
    -- A Pane that leaves its Pane Group for a new one is a new Tab too.
    local split = panes.split(one, "right", { factory = factory("split") })
    panes.detach(split)
    test.same(names(panes.ordered()), { "split", "two", "one" })
    panes.present(FakeView("moved"), { pane = one })
    panes.move_current_view_to_new_group(one)
    test.same(names(panes.ordered()), { "moved", "split", "two", "one" })
  end)

  test.it("puts a View that cannot open in its Pane first in the Project", function()
    local one = panes.create { factory = factory("one") }
    panes.create { factory = factory("two") }
    -- A Terminal with a running program keeps its Pane.
    one.current_view.can_open_view = function() return false end
    test.ok(panes.place(factory("three"), { pane = one }))
    test.same(names(panes.ordered()), { "three", "two", "one" })
  end)

  test.it("splits next to the source in deterministic order", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local zero = panes.split(one, "left", { factory = factory("zero") })
    test.same(names(panes.ordered()), { "zero", "one", "two" })
    test.equal(one.group, two.group)
    test.equal(one.group, zero.group)
    test.equal(panes.visible_group(), one.group)
  end)

  test.it("rebalances a Pane Group after reordering a Pane", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = panes.split(one, "down", { factory = factory("three") })
    local group = one.group
    group.root.a.ratio = 0.2

    test.equal(panes.reorder(two, one, "left"), two)

    layout.update_rects(group.root, { x = 0, y = 0, w = 200, h = 100 })
    test.equal(two.size.x, 100)
    test.equal(two.size.y, 20)
    test.equal(one.size.x, 100)
    test.equal(one.size.y, 80)
    test.equal(three.size.x, 100)
    test.equal(three.size.y, 100)
  end)

  test.it("splits with an independent Editor for the same Buffer", function()
    local buffer = Buffer(nil, nil, true)
    buffer:insert(1, 1, "line one\nline two")
    local source = panes.create { factory = function() return Editor(buffer) end }
    source.current_view:set_selection_state { selections = { 2, 5, 2, 5 } }
    source.current_view.scroll.x, source.current_view.scroll.y = 12, 34

    test.ok(command.perform("pane:copy_view_to_split_right"))

    local destination = panes.active()
    local copy = destination.current_view
    test.not_equal(copy, source.current_view)
    test.equal(copy.buffer, buffer)
    test.same(copy:get_selection_state().selections, { 2, 5, 2, 5 })
    test.equal(copy.scroll.x, 12)
    test.equal(copy.scroll.y, 34)
    test.equal(panes.history_length(source), 1)
    test.equal(panes.history_length(destination), 1)
  end)

  test.it("does not create a split for a View that cannot be copied", function()
    local source = panes.create { factory = factory("source") }

    test.ok(command.perform("pane:copy_view_to_split_down"))

    test.equal(panes.count(), 1)
    test.equal(panes.active(), source)
    test.equal(source.current_view:get_name(), "source")
  end)

  test.it("opens and focuses an untitled Editor in a new Pane Group", function()
    panes.create { factory = factory("Existing") }
    local previous = panes.active()
    test.ok(command.perform("pane:new_group"))
    test.equal(panes.count(), 2)
    test.ok(panes.active() ~= previous)
    test.ok(panes.active().current_view:is(Editor))
    test.equal(core.active_view, panes.active().current_view)
  end)

  test.it("copies the Current View into a new Pane Group without copying history", function()
    local source = panes.create { factory = factory("previous") }
    local original = FakeView("current")
    original.copy_name = "current copy"
    original.place = 42
    panes.present(original, { pane = source })

    test.ok(command.perform("pane:copy_view_to_new_group"))

    local destination = panes.active()
    test.equal(panes.count(), 2)
    test.not_equal(destination.group, source.group)
    test.equal(panes.visible_group(), destination.group)
    test.equal(source.current_view, original)
    test.not_equal(destination.current_view, original)
    test.equal(destination.current_view:get_name(), "current copy")
    test.equal(destination.current_view.place, 42)
    test.equal(panes.history_length(source), 2)
    test.equal(panes.history_length(destination), 1)
    test.ok(panes.validate())
  end)

  test.it("moves the Current View to a new split and keeps the source Pane", function()
    local source = panes.create { factory = factory("source") }
    local moved = source.current_view

    test.ok(command.perform("pane:move_view_to_split_down"))

    local destination = panes.active()
    test.equal(panes.count(), 2)
    test.ok(panes.contains(source))
    test.not_equal(destination, source)
    test.equal(destination.current_view, moved)
    test.equal(panes.pane_for_view(moved), destination)
    test.equal(source.group, destination.group)
    test.ok(source.current_view:extends(Editor))
    test.not_equal(source.current_view, moved)
    test.ok(panes.validate())
  end)

  test.it("reveals source history when moving the Current View to a split", function()
    local source = panes.create { factory = factory("source") }
    local moved = FakeView("moved")
    panes.present(moved, { pane = source })

    test.ok(command.perform("pane:move_view_to_split_right"))

    local destination = panes.active()
    test.equal(source.current_view:get_name(), "source")
    test.equal(destination.current_view, moved)
    test.equal(panes.history_length(source), 1)
    test.equal(panes.history_length(destination), 1)
    test.ok(panes.validate())
  end)

  test.it("moves the Current View and reveals the source history", function()
    local source = panes.create { factory = factory("source") }
    local moved = FakeView("moved")
    panes.present(moved, { pane = source })
    local destination = panes.create { factory = factory("destination") }

    test.equal(panes.move_current_view(source, destination), moved)

    test.equal(source.current_view:get_name(), "source")
    test.equal(destination.current_view, moved)
    test.equal(panes.pane_for_view(moved), destination)
    test.equal(panes.history_length(source), 1)
    test.equal(panes.history_length(destination), 2)
    test.equal(panes.back(destination):get_name(), "destination")
    test.ok(panes.validate())
  end)

  test.it("closes the source Pane after moving its only View", function()
    local source = panes.create { factory = factory("source") }
    local moved = source.current_view
    local destination = panes.create { factory = factory("destination") }

    test.equal(panes.move_current_view(source, destination), moved)

    test.not_ok(panes.contains(source))
    test.equal(panes.count(), 1)
    test.equal(destination.current_view, moved)
    test.equal(panes.pane_for_view(moved), destination)
    test.equal(panes.back(destination):get_name(), "destination")
  end)

  test.it("keeps both Panes unchanged when the destination cancels replacement", function()
    local source = panes.create { factory = factory("source") }
    local destination = panes.create { factory = factory("destination") }
    local blocker = destination.current_view
    function blocker:can_suspend() return false end
    function blocker:can_close() end

    local result = panes.move_current_view(source, destination)

    test.is_nil(result)
    test.equal(source.current_view:get_name(), "source")
    test.equal(destination.current_view, blocker)
    test.equal(panes.count(), 2)
    test.ok(panes.validate())
  end)

  test.it("moves the Current View into a new Pane Group", function()
    local source = panes.create { factory = factory("source") }
    local moved = FakeView("moved")
    panes.present(moved, { pane = source })

    local destination = panes.move_current_view_to_new_group(source)

    test.equal(source.current_view:get_name(), "source")
    test.equal(destination.current_view, moved)
    test.not_equal(source.group, destination.group)
    test.equal(panes.active(), destination)
    test.equal(panes.pane_for_view(moved), destination)
    test.ok(panes.validate())
  end)

  test.it("copies the Current View to a numbered destination Pane", function()
    local destination = append { factory = factory("destination") }
    local source = append { factory = factory("source") }
    source.current_view.copy_name = "source copy"
    local prompt
    core.global_prompt_bar.enter = function(_, _, options)
      prompt = { options = options }
    end

    test.ok(command.perform("pane:copy_view_to"))
    test.ok(prompt.options.validate("1"))
    prompt.options.submit("1")

    test.equal(source.current_view:get_name(), "source")
    test.equal(destination.current_view:get_name(), "source copy")
    test.equal(panes.history_length(source), 1)
    test.equal(panes.history_length(destination), 2)
  end)

  test.it("moves the Current View to a new Pane Group from the destination prompt", function()
    local source = panes.create { factory = factory("source") }
    local moved = FakeView("moved")
    panes.present(moved, { pane = source })
    local prompt
    core.global_prompt_bar.enter = function(_, _, options)
      prompt = { options = options }
    end

    test.ok(command.perform("pane:move_view_to"))
    local item = test.not_nil(prompt.options.suggest("New Pane Group")[1])
    prompt.options.submit(item.text, item)

    test.equal(source.current_view:get_name(), "source")
    test.equal(panes.active().current_view, moved)
    test.not_equal(source.group, panes.active().group)
  end)

  test.it("focuses one member while presenting its complete group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = panes.create { factory = factory("three") }
    panes.focus(one)
    test.equal(panes.visible_group(), one.group)
    panes.focus(two)
    test.equal(panes.visible_group(), one.group)
    test.equal(panes.active(), two)
    panes.focus(three)
    test.equal(panes.visible_group(), three.group)
  end)

  test.it("does not leave a Pane Group with no other local focus target", function()
    local one = panes.create { factory = factory("one") }
    panes.create { factory = factory("two") }
    panes.focus(one)

    test.ok(command.perform("pane:focus_local_next"))
    test.ok(command.perform("pane:focus_local_previous"))
    test.equal(panes.active(), one)
  end)

  test.it("wraps Local Focus Cycle through ordinary Panes in one Pane Group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    panes.focus(one)

    test.ok(command.perform("pane:focus_local_next"))
    test.equal(panes.active(), two)
    test.ok(command.perform("pane:focus_local_next"))
    test.equal(panes.active(), one)
    test.ok(command.perform("pane:focus_local_previous"))
    test.equal(panes.active(), two)
  end)

  test.it("rotates only the active Pane Group clockwise through fixed split positions", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local four = panes.split(one, "down", { factory = factory("four") })
    local three = panes.split(two, "down", { factory = factory("three") })
    local group = one.group
    local outside = panes.create { factory = factory("outside") }
    layout.update_rects(group.root, { x = 0, y = 0, w = 400, h = 400 })
    panes.focus(one)

    test.ok(command.perform("pane:rotate_group_clockwise"))

    test.equal(layout.pane_at(group.root, 100, 100).current_view:get_name(), "four")
    test.equal(layout.pane_at(group.root, 300, 100).current_view:get_name(), "one")
    test.equal(layout.pane_at(group.root, 300, 300).current_view:get_name(), "two")
    test.equal(layout.pane_at(group.root, 100, 300).current_view:get_name(), "three")
    test.equal(panes.active(), one)
    test.equal(panes.visible_group(), group)
    test.equal(outside.current_view:get_name(), "outside")
    test.not_equal(outside.group, group)
    test.ok(panes.validate())
  end)

  test.it("swaps the positions in a two-Pane Group rotation", function()
    local left = panes.create { factory = factory("left") }
    local right = panes.split(left, "right", { factory = factory("right") })
    local group = left.group
    layout.update_rects(group.root, { x = 0, y = 0, w = 400, h = 200 })
    panes.focus(left)

    test.ok(command.perform("pane:rotate_group_clockwise"))

    test.equal(layout.pane_at(group.root, 100, 100), right)
    test.equal(layout.pane_at(group.root, 300, 100), left)
    test.equal(panes.active(), left)
  end)

  test.it("moves a complete Pane to an existing Pane through the destination prompt", function()
    local destination = append { factory = factory("X") }
    panes.present(FakeView("Y"), { pane = destination })
    panes.present(FakeView("Z"), { pane = destination })
    panes.back(destination)

    local source = append { factory = factory("A") }
    panes.present(FakeView("B"), { pane = source })
    panes.present(FakeView("C"), { pane = source })
    panes.present(FakeView("D"), { pane = source })
    panes.back(source)

    local prompt
    core.global_prompt_bar.enter = function(_, _, options)
      prompt = { options = options }
    end

    test.ok(command.perform("pane:move_to"))
    test.ok(prompt.options.validate("1"))
    prompt.options.submit("1")

    test.not_ok(panes.contains(source))
    test.equal(panes.count(), 1)
    test.equal(panes.active(), destination)
    test.equal(destination.current_view:get_name(), "C")
    for _, expected in ipairs { "B", "A", "Z", "Y", "X" } do
      test.not_nil(panes.back(destination))
      test.equal(destination.current_view:get_name(), expected)
    end
    for _, expected in ipairs { "Y", "Z", "A", "B", "C", "D" } do
      test.not_nil(panes.forward(destination))
      test.equal(destination.current_view:get_name(), expected)
    end
    test.ok(panes.validate())
  end)

  test.it("discards only a disposable destination placeholder during a merge", function()
    test.ok(command.perform("pane:new_group"))
    local destination = panes.active()
    local placeholder = destination.current_view
    local buffer = placeholder.buffer
    buffer:insert(1, 1, "x")
    buffer:remove(1, 1, 1, 2)
    test.ok(panes.is_disposable(destination))

    local source = panes.create { factory = factory("source") }
    test.equal(panes.move_and_merge(source, destination), destination)

    test.equal(panes.history_length(destination), 1)
    test.equal(destination.current_view:get_name(), "source")
    test.is_nil(panes.pane_for_view(placeholder))
    test.not_ok(panes.contains(source))
  end)

  test.it("keeps unsaved Untitled text visible when a Pane merge would hide it", function()
    test.ok(command.perform("pane:new_group"))
    local destination = panes.active()
    local editor = destination.current_view
    editor.buffer:insert(1, 1, "keep this text")
    local source = panes.create { factory = factory("source") }

    test.not_ok(panes.move_and_merge(source, destination))

    test.equal(destination.current_view, editor)
    test.equal(editor.buffer:get_text(1, 1, 1, math.huge), "keep this text")
    test.ok(panes.contains(source))
    test.ok(panes.validate())
  end)

  test.it("renumbers after closing and permits zero Panes", function()
    local one = append { factory = factory("one") }
    local two = append { factory = factory("two") }
    local three = append { factory = factory("three") }
    test.ok(panes.close(two))
    test.same(names(panes.ordered()), { "one", "three" })
    test.equal(panes.number(three), 2)
    test.ok(panes.close(one))
    test.ok(panes.close(three))
    test.equal(panes.count(), 0)
    test.is_nil(panes.active())
    test.is_nil(panes.visible_group())
  end)

  test.it("stays in the same Pane Group after closing its last ordered Pane", function()
    local one = panes.create { factory = factory("one") }
    local group = one.group
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = panes.create { factory = factory("three") }
    panes.focus(two)

    test.ok(panes.close(two))

    test.equal(panes.active(), one)
    test.equal(panes.visible_group(), group)
    test.not_equal(panes.visible_group(), three.group)
  end)

  test.it("switches Pane Groups after closing a group sole Pane", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.create { factory = factory("two") }
    panes.focus(one)
    test.ok(panes.close(one))

    test.equal(panes.active(), two)
    test.same(names(panes.ordered()), { "two" })
    test.ok(panes.validate())
    test.equal(panes.visible_group(), two.group)
  end)

  test.it("skips attention marks only outside the closed Pane's Pane Group", function()
    local function mark(pane, id)
      pane.current_view.terminal_view, pane.current_view.session_id = true, id
      pane.current_view.state, pane.current_view.bell_at = "running", os.time()
    end
    local closing = panes.create { factory = factory("closing") }
    local sibling = panes.split(closing, "right", { factory = factory("sibling") })
    mark(sibling, "close-sibling")
    mark(panes.create { factory = factory("unread") }, "close-unread")
    local next_pane = panes.create { factory = factory("next") }
    panes.focus(closing)

    test.ok(panes.close(closing, { force = true }))
    test.equal(panes.active(), sibling, "a marked Pane of the same Pane Group must take focus")

    test.ok(panes.close(sibling, { force = true }))
    test.equal(panes.active(), next_pane, "automatic selection consumed an attention mark in another group")
  end)

  test.it("shows the Launcher after a close leaves only attention marks and Snoozed Panes", function()
    local closing = append { factory = factory("closing") }
    local parked = append { factory = factory("parked") }
    panes.snooze(parked)
    local unread = append { factory = factory("unread") }
    unread.current_view.terminal_view, unread.current_view.session_id = true, "last-unread"
    unread.current_view.state, unread.current_view.bell_at = "running", os.time()
    panes.focus(closing)

    test.ok(panes.close(closing, { force = true }))

    test.is_nil(panes.active(), "automatic selection must leave the Unread Result alone")
    test.is_nil(core.active_view, "the closed View must not keep keyboard input")
    test.ok(require("core.project_launcher").shown())
    test.same(panes.ordered(), {parked, unread})
    test.ok(panes.validate())
  end)

  test.it("rejects duplicate Pane membership", function()
    local one = panes.create { factory = factory("one") }
    local group = one.group
    group.root = {
      kind = "split", axis = "x", ratio = 0.5,
      a = { kind = "pane", pane = one },
      b = { kind = "pane", pane = one },
    }
    test.not_ok(pcall(panes.validate))
  end)

  test.it("removes focus-target ownership when its View closes", function()
    local pane = panes.create { factory = factory("one") }
    local child = FakeView("child")
    panes.register_focus_target(pane.current_view, child)
    test.equal(panes.pane_for_view(child), pane)
    panes.close(pane, { force = true })
    test.is_nil(panes.pane_for_view(child))
    test.ok(panes.validate())
  end)

  test.it("drops focus targets whose owners were never placed", function()
    local pane = panes.create { factory = factory("one") }
    local owner = FakeView("unplaced owner")
    local child = FakeView("child")
    panes.register_focus_target(owner, child)

    pane.current_view.place = 1
    test.ok(panes.record_location(pane))
    test.is_nil(panes.pane_for_view(child))
    test.ok(panes.contains(pane))
  end)

  test.it("moves the current contiguous View history region", function()
    local moved = FakeView("A")
    moved.copy_name = "A copy"
    moved.place = 111
    local source = panes.create { factory = function() return moved end }
    panes.present(FakeView("B"), { pane = source })
    moved.place = 22
    panes.present(moved, { pane = source })
    moved.place = 100
    panes.record_location(source)

    local destination = panes.create { factory = factory("Z") }
    panes.present(FakeView("O"), { pane = destination })

    test.equal(panes.move_current_view(source, destination), moved)

    test.equal(destination.current_view, moved)
    test.equal(destination.current_view.place, 100)
    test.equal(panes.back(destination), moved)
    test.equal(destination.current_view.place, 22)
    test.equal(panes.back(destination):get_name(), "O")
    test.equal(panes.back(destination):get_name(), "Z")

    test.equal(source.current_view:get_name(), "B")
    local old_region = panes.back(source)
    test.not_equal(old_region, moved)
    test.equal(old_region:get_name(), "A copy")
    test.equal(old_region.place, 111)
    test.ok(panes.validate())
  end)

  test.it("preserves source and destination Forward places when moving a View", function()
    local moved = FakeView("A")
    moved.copy_name = "A copy"
    moved.place = 111
    local source = panes.create { factory = function() return moved end }
    panes.present(FakeView("B"), { pane = source })
    moved.place = 22
    panes.present(moved, { pane = source })
    moved.place = 100
    panes.record_location(source)
    panes.back(source)

    local destination = panes.create { factory = factory("Z") }
    panes.present(FakeView("O"), { pane = destination })
    panes.present(FakeView("destination forward"), { pane = destination })
    panes.back(destination)

    test.equal(panes.move_current_view(source, destination), moved)

    test.equal(destination.current_view.place, 22)
    test.equal(panes.forward(destination), moved)
    test.equal(destination.current_view.place, 100)
    test.equal(panes.forward(destination):get_name(), "destination forward")
    test.equal(panes.back(destination), moved)
    test.equal(destination.current_view.place, 100)
    test.equal(panes.back(destination), moved)
    test.equal(destination.current_view.place, 22)
    test.equal(panes.back(destination):get_name(), "O")
    test.ok(panes.validate())
  end)

  test.it("moves the contiguous View history region into a new split", function()
    local moved = FakeView("A")
    moved.place = 10
    local source = panes.create { factory = factory("source") }
    panes.present(moved, { pane = source })
    moved.place = 20
    panes.record_location(source)

    local destination = panes.move_current_view_to_split(source, "right")

    test.equal(destination.current_view, moved)
    test.equal(destination.current_view.place, 20)
    test.equal(panes.history_length(destination), 2)
    test.equal(panes.back(destination), moved)
    test.equal(destination.current_view.place, 10)
    test.equal(source.current_view:get_name(), "source")
    test.ok(panes.validate())
  end)

  test.it("removes separate history regions for a moved non-duplicatable View", function()
    local moved = FakeView("A")
    moved.place = 10
    local source = panes.create { factory = function() return moved end }
    panes.present(FakeView("B"), { pane = source })
    moved.place = 20
    panes.present(moved, { pane = source })
    local destination = panes.create { factory = factory("destination") }

    test.equal(panes.move_current_view(source, destination), moved)

    test.equal(source.current_view:get_name(), "B")
    test.equal(panes.history_length(source), 1)
    test.equal(destination.current_view, moved)
    test.equal(destination.current_view.place, 20)
    test.ok(panes.validate())
  end)

  test.it("moves the contiguous history region over a non-suspendable View", function()
    local moved = FakeView("A")
    moved.place = 10
    local source = panes.create { factory = function() return moved end }
    moved.place = 20
    panes.record_location(source)
    local destination = panes.create { factory = factory("destination") }
    function destination.current_view:can_suspend() return false end
    function destination.current_view:can_close(approve) approve() end

    test.equal(panes.move_current_view(source, destination), moved)

    test.equal(destination.current_view, moved)
    test.equal(destination.current_view.place, 20)
    test.equal(panes.history_length(destination), 2)
    test.equal(panes.back(destination), moved)
    test.equal(destination.current_view.place, 10)
    test.ok(panes.validate())
  end)

  test.it("attaches a nested focus target to its Pane View", function()
    local pane = panes.create { factory = factory("one") }
    local child = FakeView("child")
    local nested = FakeView("nested")
    panes.register_focus_target(pane.current_view, child)

    panes.register_focus_target(child, nested)

    test.equal(panes.pane_for_view(nested), pane)
    test.ok(panes.validate())
  end)

  test.it("clears a closed final Pane View from global focus", function()
    local pane = panes.create { factory = factory("one") }
    core.active_view = pane.current_view
    local clear_active_view = core.clear_active_view
    core.clear_active_view = function(view)
      if core.active_view == view then core.active_view = nil; return true end
      return false
    end
    panes.close(pane, { force = true })
    core.clear_active_view = clear_active_view
    test.is_nil(core.active_view)
  end)

  test.it("closes the Current View and restores the previous View", function()
    local pane = panes.create { factory = factory("one") }
    local first = pane.current_view
    local second = FakeView("two")
    function second:on_close() self.closed = (self.closed or 0) + 1 end
    panes.present(second, { pane = pane })

    test.ok(panes.close_view(pane, { force = true }))
    test.equal(pane.current_view, first)
    test.equal(panes.history_length(pane), 1)
    test.equal(second.closed, 1)
  end)

  test.it("does not focus an Unread Result revealed when the Current View closes", function()
    local pane = panes.create { factory = factory("unread") }
    local unread = pane.current_view
    unread.terminal_view, unread.session_id, unread.state = true, "history-unread", "running"
    panes.present(FakeView("closing"), {pane = pane})
    unread.bell_at = os.time()
    local next_pane = panes.create { factory = factory("next") }
    core.project_sidebar = {{path = core.root_project().path, selected = true}}
    panes.focus(pane)

    test.ok(panes.close_view(pane, {force = true}))

    test.equal(panes.active(), next_pane, "the history fallback consumed an Unread Result")
    test.equal(pane.current_view, unread, "the Unread Result must stay available in its Pane")
    panes.focus(pane)
    test.equal(panes.active(), pane, "manual selection must still reach the revealed View")
  end)
end)
