local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local panes = require "core.panes"
local storage = require "core.storage"
local launcher = require "core.project_launcher"
local test = require "core.test"
require "plugins.workspace"

local function open_project(path)
  core.set_project(path)
  local deadline = system.get_time() + 30
  while not core.workspace_restored and system.get_time() < deadline do coroutine.yield(0.01) end
  test.ok(core.workspace_restored)
end

local function find(label)
  for _, item in ipairs(launcher.items()) do
    if item.label == label then return item end
  end
end

local function click(item)
  local x, y = item.x + item.w / 2, item.y + item.h / 2
  core.on_event("mousemoved", x, y, 0, 0)
  core.on_event("mousepressed", "left", x, y, 1)
  core.on_event("mousereleased", "left", x, y)
end

test.describe("Project Launcher", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    -- An earlier test's View would take the keys.
    core.clear_active_view()
    context.cwd = system.getcwd()
    context.recent_projects = core.recent_projects
    context.transitions, config.transitions = config.transitions, false
    context.content_rect = core.root_panel.content_rect
    core.root_panel.content_rect = { x = 0, y = 40, w = 1200, h = 900 }
    context.root = USERDIR .. PATHSEP .. "project-launcher-" .. math.floor(system.get_time() * 1000000)
    context.project_path = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.project_path))
    storage.clear("ws")
    -- Terminals start real shells, so these commands record their launch instead.
    context.ran, context.saved_commands = {}, {}
    for _, name in ipairs { "terminal:open_at_project_root", "terminal:open_pi", "terminal:open_pi_in_split" } do
      context.saved_commands[name] = command.map[name]
      command.add(nil, { [name] = function()
        context.ran[#context.ran + 1] = { name, command.get_invocation_context().placement }
      end })
    end
  end)

  test.after_each(function(context)
    keymap.unbind("launcher_confirm")
    keymap.unbind("launcher_entry")
    keymap.unbind("launcher_guide")
    for name, saved in pairs(context.saved_commands) do command.map[name] = saved end
    config.transitions = context.transitions
    core.root_panel.content_rect = context.content_rect
    panes.reset_for_tests()
    core.set_project(context.cwd)
    core.recent_projects = context.recent_projects
    storage.clear("ws")
    test.ok(test.remove_tree(context.root, 30))
  end)

  test.it("shows in a new Project with no selection, and a move then Enter opens a File Tree at its root",
    function(context)
    open_project(context.project_path)
    test.equal(panes.count(), 0)
    test.ok(launcher.shown())

    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 0, "Enter without a selection opens nothing")
    -- The first move selects the first button, whatever its direction.
    core.on_event("keypressed", "left", {})
    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 1)
    local view = panes.active().current_view
    test.equal(view:get_module(), "plugins.filetree")
    test.equal(core.active_view, view)
    test.ok(common.path_equals(view:get_state().root, context.project_path))
    test.ok(not launcher.shown())
  end)

  test.it("selects the first button when the Sidebar enters the Project with the keyboard", function(context)
    open_project(context.project_path)
    core.on_event("panerequest", common.serialize {action = "open_project", keyboard = true}, -1, -1, 0)
    test.equal(panes.count(), 0, "Entering the Project must not activate a button")
    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 1)
    test.equal(panes.active().current_view:get_module(), "plugins.filetree")
  end)

  test.it("keeps no selection when the Sidebar enters the Project with the mouse", function(context)
    open_project(context.project_path)
    core.on_event("panerequest", common.serialize {action = "open_project"}, -1, -1, 0)
    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 0)
  end)

  test.it("selects the first button after a Sidebar key gives the Project the keyboard", function(context)
    open_project(context.project_path)
    keymap.add_direct {launcher_entry = function() return true end}
    core.on_event("panerequest", common.serialize {action = "key", stroke = "launcher_entry", keep_sidebar = true}, -1, -1, 0)
    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 0, "A key that keeps the Sidebar keyboard must not select a button")
    core.on_event("panerequest", common.serialize {action = "key", stroke = "launcher_entry"}, -1, -1, 0)
    keymap.unbind("launcher_entry")
    core.on_event("keypressed", "return", {})
    test.equal(panes.count(), 1)
    test.equal(panes.active().current_view:get_module(), "plugins.filetree")
  end)

  for _, name in ipairs { "core:activate_point_of_interest", "core:submit_prompt" } do
    test.it("opens the keyboard-selected item through " .. name, function(context)
      open_project(context.project_path)
      keymap.add_direct { launcher_confirm = name }
      core.on_event("keypressed", "launcher_confirm", {})
      test.equal(panes.count(), 0, "Confirmation without a selection opens nothing")
      core.on_event("keypressed", "left", {})
      core.on_event("keypressed", "launcher_confirm", {})
      test.equal(panes.count(), 1)
      local view = panes.active().current_view
      test.equal(view:get_module(), "plugins.filetree")
      test.equal(core.active_view, view)
      test.ok(common.path_equals(view:get_state().root, context.project_path))
    end)
  end

  test.it("moves its selection with Tab and opens the clicked button in a new Pane", function(context)
    open_project(context.project_path)
    core.on_event("keypressed", "tab", {})
    core.on_event("keypressed", "tab", {})
    core.on_event("keypressed", "return", {})
    local pi = launcher.items()[3]
    local x, y = pi.x + pi.w / 2, pi.y + pi.h / 2
    core.on_event("mousepressed", "left", x, y, 1)
    core.on_event("mousereleased", "left", x, y)
    test.same(context.ran, { { "terminal:open_at_project_root", "new" }, { "terminal:open_pi", "new" } })
  end)

  test.it("shows no folder buttons in the Scratch Project", function()
    local scratch = USERDIR .. PATHSEP .. "scratch"
    test.ok(common.mkdirp(scratch))
    open_project(scratch)
    test.ok(find("Terminal") and find("Pi") and find("Run any command"))
    for _, label in ipairs { "File Tree", "Open in OS File Explorer", "Search in all files", "See Git changes and history" } do
      test.is_nil(find(label), label)
    end
  end)

  test.it("runs a row of the Guide with a click, but not a row that needs a Tab", function(context)
    open_project(context.project_path)
    click(find("Start Pi beside the current Tab"))
    test.same(context.ran, {})
    click(find("Start Pi"))
    test.same(context.ran, { { "terminal:open_pi", "new" } })
  end)

  test.it("shows the user's own shortcut, and hides a row that cannot teach or run anything", function(context)
    open_project(context.project_path)
    local bindings = keymap.reverse_map["terminal:open_pi_in_split"]
    test.ok(find("Start Pi beside the current Tab"))
    keymap.reverse_map["terminal:open_pi_in_split"] = nil
    test.is_nil(find("Start Pi beside the current Tab"))
    keymap.reverse_map["terminal:open_pi_in_split"] = bindings

    bindings = keymap.reverse_map["settings:open"]
    keymap.reverse_map["settings:open"] = nil
    test.equal(find("Change settings").kbd:content_width(), 0)
    keymap.add { launcher_guide = "settings:open" }
    local row = find("Change settings")
    test.ok(row.kbd:content_width() > 0)
    test.same(row.kbd.parts, { "Launcher_guide" })
    keymap.unbind("launcher_guide")
    keymap.reverse_map["settings:open"] = bindings
  end)

  test.it("offers to reopen a Tab only after one was closed", function(context)
    open_project(context.project_path)
    test.not_ok(find("Reopen a closed Tab").runs)
    click(find("File Tree"))
    panes.close(panes.active(), { force = true })
    -- The new Pane gave the area the size of the test window.
    core.root_panel.content_rect = { x = 0, y = 40, w = 1200, h = 900 }
    local row = find("Reopen a closed Tab")
    test.ok(row.runs)
    click(row)
    test.equal(panes.count(), 1)
  end)

  test.it("moves between the buttons and the Guide with the arrow keys", function(context)
    open_project(context.project_path)
    -- One column, so the first row is below each button.
    core.root_panel.content_rect = { x = 0, y = 40, w = 600, h = 2000 }
    context.ran_command, context.saved_commands["fuzzy:open_commands"] = 0, command.map["fuzzy:open_commands"]
    command.add(nil, { ["fuzzy:open_commands"] = function() context.ran_command = context.ran_command + 1 end })
    core.on_event("keypressed", "down", {})
    core.on_event("keypressed", "right", {})
    core.on_event("keypressed", "down", {})
    core.on_event("keypressed", "return", {})
    test.equal(context.ran_command, 1)
    core.on_event("keypressed", "up", {})
    core.on_event("keypressed", "return", {})
    test.ok(context.ran[1] or panes.count() == 1, "Up from the first row did not reach a button")
  end)

  test.it("scrolls to its end with the wheel and to a row that the keyboard selects", function(context)
    open_project(context.project_path)
    local rect = { x = 0, y = 40, w = 600, h = 300 }
    core.root_panel.content_rect = rect
    local function visible(item) return item.y >= rect.y and item.y + item.h <= rect.y + rect.h end
    local last = "See Git changes and history"
    test.not_ok(visible(find(last)))
    core.on_event("mousemoved", 300, 200, 0, 0)
    core.on_event("mousewheel", -100, 0)
    test.ok(visible(find(last)))
    test.not_ok(visible(find("File Tree")))
    -- The first move selects the first button, and Shift+Tab goes from there to the last item.
    core.on_event("keypressed", "tab", {})
    test.ok(visible(find("File Tree")))
    core.on_event("keypressed", "tab", { alt = false, ctrl = false, shift = true, modifiers = 1 })
    test.ok(visible(find(last)))
  end)
end)
