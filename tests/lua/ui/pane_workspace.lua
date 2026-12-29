local core = require "core"
local BufferRegistry = require "core.buffer_registry"
local Editor = require "core.editor"
local panes = require "core.panes"
local View = require "core.view"
local test = require "core.test"

local SavedView = View:extend()
function SavedView:new(name)
  SavedView.super.new(self)
  self.name = name
  self.location = "start"
end
function SavedView:get_name() return self.name end
function SavedView:get_navigation_state() return { location = self.location } end
function SavedView:set_navigation_state(state) self.location = state.location end

local function factory(name) return function() return SavedView(name) end end
local function save_view(view)
  if view.skip_save then return nil end
  return { module = "test.saved_view", state = { name = view.name } }
end
local function load_view(saved)
  if saved.state and saved.state.invalid then return nil end
  return SavedView(saved.state.name)
end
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

test.describe("Pane Workspace state", function()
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

  test.it("round-trips zero Panes", function()
    local state = panes.save_workspace_state(save_view)
    test.equal(state.version, 1)
    test.same(state.groups, {})
    test.same(state.panes, {})
    test.ok(panes.restore_workspace_state(state, load_view))
    test.equal(panes.count(), 0)
  end)

  test.it("round-trips ordered groups and split ratios", function()
    local one = append { factory = factory("one") }
    local two = panes.split(one, "right", { factory = factory("two") })
    one.group.root.ratio = 0.3
    local three = append { factory = factory("three") }
    panes.focus(two)
    local state = panes.save_workspace_state(save_view)

    panes.reset_for_tests()
    test.ok(panes.restore_workspace_state(state, load_view))
    test.same(names(), { "one", "two", "three" })
    test.equal(#panes.groups, 2)
    test.equal(panes.groups[1].root.ratio, 0.3)
    test.equal(panes.number(panes.ordered()[3]), 3)
    test.equal(panes.active().current_view:get_name(), "two")
    test.equal(panes.visible_group(), panes.active().group)
  end)

  test.it("restores the Pane selected after closing its previous Pane Group", function()
    local one = panes.create { factory = factory("one") }
    panes.create { factory = factory("two") }
    panes.focus(one)
    panes.close(one, { force = true })
    local state = panes.save_workspace_state(save_view)

    panes.reset_for_tests()
    test.ok(panes.restore_workspace_state(state, load_view))
    test.same(names(), { "two" })
    test.equal(panes.active().current_view.name, "two")
    test.equal(panes.visible_group(), panes.active().group)
  end)

  test.it("round-trips one Editor through its View state protocol", function()
    local old_buffers, old_registry = core.buffers, core.buffer_registry
    core.buffers = {}
    core.buffer_registry = BufferRegistry(core.buffers)
    local buffer = core.open_buffer()
    buffer:insert(1, 1, "workspace text")
    panes.create { factory = function() return Editor(buffer) end }
    local state = panes.save_workspace_state(function(view)
      return { module = view:get_module(), state = view:get_state() }
    end)
    test.ok(panes.restore_workspace_state(state, function(saved)
      return require(saved.module).from_state(saved.state)
    end))
    local editor = panes.active().current_view
    test.ok(editor:extends(Editor))
    test.equal(editor.buffer:get_text(1, 1, math.huge, math.huge), "workspace text")
    panes.reset_for_tests()
    core.buffers, core.buffer_registry = old_buffers, old_registry
  end)

  test.it("preserves normal Pane back and forward history across workspace restore", function()
    local first = SavedView("first")
    local pane = panes.create { factory = function() return first end }
    first.location = "later"
    panes.record_location(pane)

    local second = SavedView("second")
    panes.present(second, { pane = pane })
    second.location = "later"
    local third = SavedView("third")
    panes.present(third, { pane = pane })
    test.equal(panes.back(pane), second)

    local state = panes.save_workspace_state(save_view)
    test.ok(panes.restore_workspace_state(state, load_view))

    pane = panes.active()
    test.equal(pane.current_view.name, "second")
    test.equal(pane.current_view.location, "later")
    test.ok(panes.is_back_available(pane))
    test.ok(panes.is_forward_available(pane))
    test.equal(panes.back(pane).name, "first")
    test.equal(pane.current_view.location, "later")
    test.equal(panes.forward(pane).name, "second")
    test.equal(pane.current_view.location, "later")
    test.equal(panes.forward(pane).name, "third")
  end)

  test.it("restores the current location in a Constrained Pane without a navigation stop", function()
    local view = SavedView("comparison")
    view.pane_constraint = "comparison-owner"
    local pane = panes.create { factory = function() return view end }
    view.location = "jump destination"
    panes.record_location(pane)
    -- Scrolling changes the current place without adding a history entry.
    view.location = "scrolled destination"

    local state = panes.save_workspace_state(save_view)
    test.ok(panes.restore_workspace_state(state, function(saved)
      local restored = load_view(saved)
      restored.pane_constraint = "comparison-owner"
      return restored
    end))

    pane = panes.active()
    test.equal(pane.current_view.location, "scrolled destination")
    test.equal(panes.back(pane).location, "start")
    test.equal(panes.forward(pane).location, "scrolled destination")
  end)

  test.it("prunes a Pane whose Current View cannot restore", function()
    local state = {
      version = 1,
      visible_group_id = "group-a",
      focused_pane_id = "pane-b",
      panes = {
        { id = "pane-a", view = { state = { name = "one" } } },
        { id = "pane-b", view = { state = { invalid = true } } },
      },
      groups = {
        {
          id = "group-a",
          layout = {
            kind = "split", axis = "x", ratio = 0.4,
            a = { kind = "pane", pane_id = "pane-a" },
            b = { kind = "pane", pane_id = "pane-b" },
          },
        },
      },
    }
    test.ok(panes.restore_workspace_state(state, load_view))
    test.same(names(), { "one" })
    test.equal(panes.groups[1].root.kind, "pane")
    test.equal(panes.active().current_view:get_name(), "one")
  end)

  test.it("keeps a Terminal that cannot restore now, so the next start tries it again", function()
    local function terminal(id, session)
      return { id = id, view = { module = "plugins.terminal", state = { session_id = session, name = session } } }
    end
    local state = {
      version = 1,
      panes = { terminal("pane-1", "good"), terminal("pane-2", "broken"), terminal("pane-3", "asleep"),
        terminal("pane-4", "dozing") },
      groups = {
        { id = "group-1", layout = { kind = "split", axis = "x", ratio = 0.5,
          a = { kind = "pane", pane_id = "pane-1" }, b = { kind = "pane", pane_id = "pane-2" } } },
        { id = "group-9", snoozed = true, layout = { kind = "split", axis = "x", ratio = 0.5,
          a = { kind = "pane", pane_id = "pane-3" }, b = { kind = "pane", pane_id = "pane-4" } } },
      },
    }
    test.ok(panes.restore_workspace_state(state, function(saved)
      if saved.state.session_id ~= "good" then error("the Terminal host does not answer") end
      return SavedView("good")
    end))
    test.same(names(), { "good" })
    local new = append { factory = factory("new") }
    test.not_equal(new.id, "pane-2"); test.not_equal(new.id, "pane-3")
    local saved = panes.save_workspace_state(save_view)
    test.ok(panes.restore_workspace_state(saved, load_view))
    test.same(names(), { "good", "new", "broken", "asleep", "dozing" })
    test.ok(panes.is_snoozed("pane-3") and panes.is_snoozed("pane-4"), "a kept Terminal lost its Snooze")
    -- A Terminal that restored is not kept twice.
    test.equal(#panes.save_workspace_state(save_view).panes, 5)
  end)

  test.it("restores every Pane when the saved location of one View cannot restore", function()
    append { factory = factory("one") }
    append { factory = factory("bad") }
    append { factory = factory("three") }
    local state = panes.save_workspace_state(save_view)
    local ok, restored = pcall(panes.restore_workspace_state, state, function(saved)
      local view = load_view(saved)
      if view.name == "bad" then view.set_navigation_state = function() error("old location format") end end
      return view
    end)
    test.ok(ok and restored, "one bad location stopped the restore: " .. tostring(restored))
    test.same(names(), { "one", "bad", "three" })
  end)

  test.it("keeps a Terminal in the history of a Pane whose Current View cannot save or restore", function()
    local function save(view)
      if view.name == "results" then return nil end
      return { module = view.terminal_view and "plugins.terminal" or "test.saved_view",
        state = { name = view.name, session_id = view.session_id } }
    end
    local function open(name)
      local terminal = SavedView("pi")
      terminal.terminal_view, terminal.session_id = true, "pi"
      local pane = panes.create { factory = function() return terminal end }
      panes.present(SavedView(name), { pane = pane })
      test.equal(pane.current_view.name, name)
    end
    -- A View without saved state, such as query results.
    open("results")
    local state = panes.save_workspace_state(save)
    test.equal(#state.panes, 1, "the Pane left the saved layout with its Terminal")
    test.ok(panes.restore_workspace_state(state, load_view))
    test.same(names(), { "pi" })
    -- A file that is gone at the next start.
    panes.reset_for_tests()
    open("deleted.txt")
    state = panes.save_workspace_state(save)
    test.ok(panes.restore_workspace_state(state, function(saved)
      if saved.state.name == "deleted.txt" then return nil end
      return load_view(saved)
    end))
    test.same(names(), { "pi" })
  end)

  test.it("does not remove the session of a Terminal View that the restore discards", function()
    local terminal
    local state = { version = 1, groups = {}, panes = {
      { id = "pane-1", view = { module = "plugins.terminal", state = { session_id = "kept", name = "kept" } } } } }
    panes.restore_workspace_state(state, function()
      terminal = SavedView("kept")
      terminal.terminal_view, terminal.session_id = true, "kept"
      function terminal:detach_session() end
      function terminal:release_session() self.session_id = nil end
      -- A Terminal View without a live shell removes its session record on close.
      function terminal:on_close() self.removed = self.session_id end
      return terminal
    end)
    test.is_nil(terminal.removed, "the restore removed a saved Terminal Session")
  end)

  test.it("keeps a Pane's last saved state when its View cannot save", function()
    panes.create { factory = factory("one") }
    local first = panes.save_workspace_state(save_view)
    local second = panes.save_workspace_state(function() error("cannot read the folder") end)
    test.equal(#second.panes, 1)
    test.same(second.panes[1].view, first.panes[1].view)
    test.equal(#second.groups, 1)
  end)

  test.it("requests a Workspace save for a Pane that opens without focus", function()
    panes.create { factory = factory("one") }
    local request, reasons = core.request_workspace_save, {}
    core.request_workspace_save = function(reason) reasons[#reasons + 1] = reason end
    local ok, err = pcall(panes.create, { focus = false, factory = factory("background") })
    core.request_workspace_save = request
    test.ok(ok, err)
    test.ok(#reasons > 0, "a crash would lose the new Pane")
  end)

  test.it("does not attach one Pane twice from invalid group state", function()
    local state = {
      version = 1,
      panes = { { id = "pane-a", view = { state = { name = "one" } } } },
      groups = {
        { id = "group-a", layout = { kind = "pane", pane_id = "pane-a" } },
        { id = "group-b", layout = { kind = "pane", pane_id = "pane-a" } },
      },
    }
    test.ok(panes.restore_workspace_state(state, load_view))
    test.equal(panes.count(), 1)
    test.equal(#panes.groups, 1)
    test.ok(panes.validate())
  end)

  test.it("skips attention marks only when the saved selection cannot restore", function()
    local missing = panes.create {factory = factory("missing")}
    local unread = panes.create {factory = factory("unread")}
    panes.create {factory = factory("next")}
    panes.focus(missing)
    local state = panes.save_workspace_state(save_view)
    local unread_id, unread_group = unread.id, unread.group.id
    local function restore(saved)
      if saved.state.name == "missing" then return nil end
      local view = load_view(saved)
      if view.name == "unread" then
        view.terminal_view, view.session_id, view.state = true, "restore-unread", "running"
        view.bell_at = os.time()
      end
      return view
    end

    test.ok(panes.restore_workspace_state(state, restore))
    test.equal(panes.active().current_view.name, "next", "restore fallback consumed an Unread Result")

    state.focused_pane_id, state.visible_group_id = unread_id, unread_group
    test.ok(panes.restore_workspace_state(state, restore))
    test.equal(panes.active().current_view.name, "unread", "an explicit saved selection must still restore")
  end)

  test.it("ignores obsolete Left and Right state", function()
    local legacy = { panes = { left = { views = {} }, right = { views = {} } } }
    test.not_ok(panes.restore_workspace_state(legacy, load_view))
    test.equal(panes.count(), 0)
  end)
end)
