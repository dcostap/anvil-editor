local core = require "core"
local command = require "core.command"
local layout = require "core.pane_layout"
local panes = require "core.panes"
local View = require "core.view"
local test = require "core.test"

local NamedView = View:extend()
function NamedView:new(name)
  NamedView.super.new(self)
  self.name = name
end
function NamedView:get_name() return self.name end
local function factory(name) return function() return NamedView(name) end end
local function names()
  local result = {}
  for _, pane in ipairs(panes.ordered()) do result[#result + 1] = pane.current_view:get_name() end
  return result
end

-- Panes in the order of their creation. A new Pane comes first without this.
local function append(opts)
  opts.after_group = panes.groups[#panes.groups]
  return panes.create(opts)
end

test.describe("Pane navigation and movement", function()
  local set_active_view

  test.before_each(function()
    panes.reset_for_tests()
    set_active_view = core.set_active_view
    core.set_active_view = function(view) core.active_view = view end
  end)

  test.after_each(function()
    panes.reset_for_tests()
    core.set_active_view = set_active_view
  end)

  test.it("focuses geometric neighbors inside the visible group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = panes.split(one, "down", { factory = factory("three") })
    layout.update_rects(one.group.root, { x = 0, y = 0, w = 300, h = 200 })
    panes.focus(one)
    test.equal(panes.focus_direction("right"), two)
    panes.focus(one)
    test.equal(panes.focus_direction("down"), three)
  end)

  test.it("moves the nearest matching divider without changing focus", function()
    local left = panes.create { factory = factory("left") }
    panes.split(left, "right", { factory = factory("right") })
    local bottom = panes.split(left, "down", { factory = factory("bottom") })
    layout.update_rects(left.group.root, { x = 20, y = 30, w = 400, h = 200 })
    panes.focus(bottom)
    local width, height = bottom.size.x, bottom.size.y
    test.ok(command.perform("pane:resize_right"))
    test.ok(bottom.size.x > width)
    test.equal(bottom.size.y, height)
    test.ok(command.perform("pane:resize_left"))
    test.equal(bottom.size.x, width)
    test.ok(command.perform("pane:resize_up"))
    test.ok(bottom.size.y > height)
    test.ok(command.perform("pane:resize_down"))
    test.equal(bottom.size.y, height)
    test.equal(panes.active(), bottom)
  end)

  for _, case in ipairs { { "left", "right", "x" }, { "down", "up", "y" } } do
    local before, after, axis = case[1], case[2], case[3]
    test.it("moves one divider back and forth from the middle Pane on " .. axis, function()
      local first = panes.create { factory = factory("first") }
      local middle = panes.split(first, after, { factory = factory("middle") })
      local last = panes.split(middle, after, { factory = factory("last") })
      layout.update_rects(first.group.root, { x = 0, y = 0, w = 600, h = 600 })
      panes.focus(middle)
      local outer, active, sibling = first.size[axis], middle.size[axis], last.size[axis]
      test.ok(command.perform("pane:resize_" .. before))
      test.equal(first.size[axis], outer)
      test.ok(middle.size[axis] < active and last.size[axis] > sibling)
      test.ok(command.perform("pane:resize_" .. after))
      test.equal(middle.size[axis], active)
      test.equal(last.size[axis], sibling)
      test.equal(panes.active(), middle)
    end)
  end

  test.it("acts on the active Pane for a shortcut, whose command gets the key event", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    panes.focus(two)
    local function press(key)
      core.on_event("keypressed", key, {modifiers = 0, scancode = 0, ctrl = true, shift = false, alt = false,
        super = false, altgr = false, ["repeat"] = false})
      core.on_event("keyreleased", key, {modifiers = 0, scancode = 0})
    end
    press("w")
    test.same(names(), { "one" })
    test.equal(panes.active(), one)
    -- A Pane that closed is not valid as a target, and the active Pane does not take its place.
    test.not_ok(command.perform("pane:close", two))
    test.same(names(), { "one" })
  end)

  test.it("moves a singleton Pane into another Pane Group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.create { factory = factory("two") }
    test.equal(#panes.groups, 2)
    test.equal(panes.move(two, one, "right"), two)
    test.equal(#panes.groups, 1)
    test.equal(one.group, two.group)
    test.same(names(), { "one", "two" })
    test.equal(panes.number(two), 2)
  end)

  test.it("reorders a Pane within one split layout", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = panes.split(two, "right", { factory = factory("three") })
    one.group.root.ratio = 0.35
    one.group.root.b.ratio = 0.7
    panes.reorder(three, one, "left")
    test.same(names(), { "three", "one", "two" })
    test.equal(three.group, one.group)
    test.equal(one.group.root.ratio, 1 / 3)
    test.equal(one.group.root.b.ratio, 0.5)
  end)

  test.it("detaches one Pane as a new singleton group", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    panes.detach(one)
    test.equal(#panes.groups, 2)
    test.not_equal(one.group, two.group)
    test.same(names(), { "one", "two" })
  end)

  test.it("uses edge drop zones to move a Pane", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.create { factory = factory("two") }
    panes.focus(one)
    layout.update_rects(one.group.root, { x = 0, y = 0, w = 200, h = 100 })
    local target, direction = panes.drop_target_at(190, 50)
    test.equal(target, one)
    test.equal(direction, "right")
    test.equal(panes.drop(two, 190, 50), two)
    test.same(names(), { "one", "two" })
  end)

  test.it("splits a Pane of the same Pane Group at an edge drop", function()
    local one = panes.create { factory = factory("one") }
    local three = panes.split(one, "down", { factory = factory("three") })
    local two = panes.split(one, "right", { factory = factory("two") })
    local group = one.group
    layout.update_rects(group.root, { x = 0, y = 0, w = 200, h = 200 })

    local target, direction = panes.drop_target_at(50, 95)
    test.equal(target, one)
    test.equal(direction, "down")
    test.equal(panes.drop(two, 50, 95), two)

    layout.update_rects(group.root, { x = 0, y = 0, w = 200, h = 300 })
    test.same(names(), { "one", "two", "three" })
    for _, pane in ipairs { one, two, three } do test.equal(pane.size.x, 200) end
    test.ok(one.position.y < two.position.y and two.position.y < three.position.y)
  end)

  test.it("swaps split positions through the work-area center", function()
    local one = panes.create { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local group = one.group
    group.root.ratio = 0.35
    layout.update_rects(group.root, { x = 0, y = 0, w = 200, h = 100 })

    local target, direction = panes.drop_target_at(50, 50)
    test.equal(target, one)
    test.equal(direction, "center")
    test.equal(panes.drop(two, 50, 50), two)
    test.same(names(), { "two", "one" })
    test.equal(group.root.ratio, 0.35)
    test.equal(panes.active(), two)
    test.equal(panes.visible_group(), group)
  end)

  test.it("swaps complete Panes across Pane Groups through the work-area center", function()
    local one = append { factory = factory("one") }
    local two = append { factory = factory("two") }
    local one_group, two_group = one.group, two.group
    panes.focus(one)
    layout.update_rects(one.group.root, { x = 0, y = 0, w = 200, h = 100 })

    local target, direction = panes.drop_target_at(100, 50)
    test.equal(target, one)
    test.equal(direction, "center")
    test.equal(panes.drop(two, 100, 50), two)
    test.same(names(), { "two", "one" })
    test.not_equal(one.group, two.group)
    test.equal(two.group, one_group)
    test.equal(one.group, two_group)
    test.equal(panes.active(), two)
    test.equal(panes.visible_group(), one_group)
  end)

  test.it("moves a Pane to a Pane Group boundary as a singleton", function()
    local one = append { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    local three = append { factory = factory("three") }

    test.equal(panes.move_to_group_boundary(two, three, "before"), two)
    test.same(names(), { "one", "two", "three" })
    test.equal(#panes.groups, 3)
    test.not_equal(one.group, two.group)
    test.not_equal(two.group, three.group)
  end)

  test.it("does not mutate layout when a split factory fails", function()
    local one = panes.create { factory = factory("one") }
    local before = layout.serialize(one.group.root)
    local result, err = panes.split(one, "right", {
      factory = function() error("factory failed") end,
    })
    test.is_nil(result)
    test.ok(err:find("factory failed", 1, true))
    test.same(layout.serialize(one.group.root), before)
    test.same(names(), { "one" })
  end)

  test.it("rejects an invalid split before constructing or registering a Pane", function()
    local one = panes.create { factory = factory("one") }
    local constructed = false
    local result, err = panes.split(one, "diagonal", {
      factory = function() constructed = true; return NamedView("bad") end,
    })
    test.is_nil(result)
    test.ok(err)
    test.not_ok(constructed)
    test.equal(panes.count(), 1)
    test.ok(panes.validate())
  end)

  test.it("creates a new singleton Pane through the canonical command", function()
    local first = panes.create { factory = factory("one") }
    test.ok(command.perform("pane:new_group"))
    local created = panes.active()
    test.not_equal(created, first)
    test.equal(panes.count(), 2)
    test.equal(#panes.groups, 2)
    test.ok(created.current_view.buffer.intellij_untitled)
  end)

  test.it("splits the active Pane through the canonical command", function()
    local first = panes.create { factory = factory("one") }
    test.ok(command.perform("pane:split_right"))
    local created = panes.active()
    test.not_equal(created, first)
    test.equal(panes.count(), 2)
    test.equal(created.group, first.group)
    test.equal(first.current_view:get_name(), "one")
    test.ok(created.current_view.buffer.intellij_untitled)
  end)
end)
