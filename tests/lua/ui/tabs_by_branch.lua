local core = require "core"
local command = require "core.command"
local common = require "core.common"
local panes = require "core.panes"
local pane_report = require "core.pane_report"
local RootPanel = require "core.rootpanel"
local View = require "core.view"
local test = require "core.test"

local Tab = View:extend()
function Tab:new(name)
  Tab.super.new(self)
  self.name, self.terminal_view, self.session_id = name, true, name
end
function Tab:get_name() return self.name end

-- The Project's Tabs as the Sidebar lists them, with "b+c" for a split.
local function shown()
  local parts, previous = {}, nil
  for _, item in ipairs(pane_report.build()) do
    if previous == item.group then parts[#parts] = parts[#parts] .. "+" .. item.name
    else parts[#parts + 1] = item.name end
    previous = item.group
  end
  return table.concat(parts, " ")
end

-- Seam: shell requests delivered through the public event handler.
local function request(value) core.on_event("panerequest", common.serialize(value, {escape = true}), -1, -1, 0) end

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

  local function trees(...)
    local list = {{path = "C:/shop"}, {path = "C:/shop/trees/side", branch = "side"}, {path = "C:/shop-fix", branch = "fix"}}
    for _, tree in ipairs {...} do list[#list + 1] = tree end
    panes.set_trees(list)
  end
  -- A Terminal whose shell or agent works in `folder`.
  local function terminal(name, folder)
    return panes.create {factory = function()
      local view = Tab(name)
      function view:reported_local_directory() return self.folder end
      view.folder = folder
      return view
    end}
  end

  test.it("keeps the main branch first, then each branch together", function()
    local e, d, c = terminal("e", "C:/shop/src"), terminal("d", "C:/shop/trees/side"), terminal("c", "C:/shop-fix/src")
    local b, a = terminal("b", "C:/elsewhere"), terminal("a", "C:/shop/trees/side/src")
    test.equal(shown(), "a b c d e")
    trees()
    test.equal(shown(), "b e a d c")
    test.equal(panes.branch(d), "side")
    test.equal(pane_report.build()[3].branch, "side")
    -- A drop anywhere lands in the Tab's own branch.
    request {action = "move", pane = b.id, target = {mode = "group", anchor = c.id, side = "after"}}
    test.equal(shown(), "e b a d c")
    b.current_view.folder = "C:/shop-fix"
    pane_report.publish()
    panes.sort_branches()
    test.equal(shown(), "e a d b c", "A moved agent did not go to its branch")
    -- A split stays with its first Pane.
    request {action = "move", pane = c.id, target = {mode = "join", anchor = a.id, side = "after"}}
    test.equal(shown(), "e a+c d b")
    -- A new Tab goes before the others of its branch, and its branch keeps its place.
    terminal("f", "C:/shop-fix")
    test.equal(shown(), "e a+c d f b")
  end)

  test.it("puts a Tab that comes back to the main branch on top of it", function()
    local c, b, a = terminal("c", "C:/shop-fix"), terminal("b", "C:/shop"), terminal("a", "C:/shop")
    trees()
    test.equal(shown(), "a b c")
    c.current_view.folder = "C:/shop/src"
    panes.sort_branches()
    test.equal(shown(), "c a b")
    -- It then keeps the place that the user gives it.
    request {action = "move", pane = c.id, target = {mode = "group", anchor = a.id, side = "after"}}
    test.equal(shown(), "a c b")
  end)

  test.it("puts a Tab first in its branch without moving the branch", function()
    local d2, d1 = terminal("d2", "C:/shop/trees/side"), terminal("d1", "C:/shop/trees/side")
    local c, a = terminal("c", "C:/shop-fix"), terminal("a", "C:/shop")
    trees()
    test.equal(shown(), "a c d1 d2")
    request {action = "move", pane = d2.id, target = {mode = "group"}}
    test.equal(shown(), "a c d2 d1")
    request {action = "move", pane = d1.id, target = {mode = "join", anchor = d2.id, side = "after"}}
    panes.detach(d1)
    test.equal(shown(), "a c d1 d2")
    panes.snooze(d2)
    test.equal(panes.wake {d2}, 1)
    test.equal(shown(), "a c d2 d1")
  end)

  test.it("places files, File Trees and Git Views by their folder", function()
    local function view(name, fields)
      return panes.create {factory = function()
        local opened = View()
        opened.get_name = function() return name end
        for key, value in pairs(fields) do opened[key] = value end
        return opened
      end}
    end
    local file, tree = view("file", {path = "C:/shop-fix/a.lua"}), view("tree", {root_dir = "C:/shop/trees/side"})
    local log, empty = view("log", {project = {path = "C:/shop-fix"}}), view("empty", {})
    trees()
    test.equal(panes.branch(file), "fix")
    test.equal(panes.branch(tree), "side")
    test.equal(panes.branch(log), "fix")
    test.is_nil(panes.branch(empty))
    test.equal(shown(), "empty log file tree")
  end)

  test.it("moves a complete branch, but not before the main branch", function()
    local d, c = terminal("d", "C:/shop/trees/side"), terminal("c", "C:/shop-fix")
    local b, a = terminal("b", "C:/shop/trees/side"), terminal("a", "C:/shop")
    trees()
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
    terminal("c", "C:/shop")
    local b = terminal("b", "C:/shop-fix")
    terminal("a", "C:/shop")
    trees()
    test.equal(shown(), "a c b")
    panes.set_trees(nil)
    panes.focus(b)
    request {action = "move", pane = b.id, target = {mode = "group", anchor = panes.ordered()[1].id, side = "before"}}
    test.equal(shown(), "b a c")
    test.is_nil(pane_report.build()[1].branch)
  end)

  test.it("opens a branch's Terminal, Pi and File Tree in its folder, below the branch", function()
    local folder = USERDIR .. PATHSEP .. "branch-commands"
    test.ok(common.mkdirp(folder))
    terminal("a", "C:/shop")
    pane_report.arrange {root = {}, branches = {}, sessions = {}, trees = {{path = "C:/shop"}, {path = folder, branch = "fix"}},
      checkouts = {fix = {path = folder, name = "fix"}}}
    local terminals = require "plugins.terminal"
    local original, opened = terminals.open, {}
    terminals.open = function(options) opened[#opened + 1] = options; return true end
    request {action = "perform", command = "terminal:open_at_project_root", branch = "fix"}
    request {action = "perform", command = "terminal:open_pi", branch = "fix"}
    terminals.open = original
    test.equal(#opened, 2)
    test.equal(opened[1].cwd, folder)
    test.is_nil(opened[1].pi)
    test.equal(opened[2].cwd, folder)
    test.ok(opened[2].pi)
    request {action = "perform", command = "filetree:open_at_project_root", branch = "fix"}
    local tree = panes.ordered()[2]
    test.ok(common.path_equals(tree.current_view.root_dir, folder))
    test.equal(panes.branch(tree), "fix")
    local set_clipboard, copied = system.set_clipboard, nil
    system.set_clipboard = function(text) copied = text end
    request {action = "perform", command = "git:copy_checkout_path", branch = "fix"}
    system.set_clipboard = set_clipboard
    test.ok(common.path_equals(copied, folder))
    panes.close(tree, {force = true})
    test.ok(test.remove_tree(folder))
  end)

  test.it("runs a branch's commands in its folder and unloads only its Terminals", function()
    local a, b = terminal("a", "C:/shop"), terminal("b", "C:/shop-fix")
    panes.snooze(terminal("snoozed", "C:/shop-fix"))
    local checkout = {path = "C:/shop-fix", name = "fix", ahead = 1, head = "1234"}
    pane_report.arrange {root = {}, branches = {}, sessions = {}, trees = {{path = "C:/shop"}, {path = "C:/shop-fix", branch = "fix"}},
      checkouts = {["/main"] = {path = "C:/shop"}, fix = checkout}}
    local seen
    command.add(nil, {["test:branch"] = function() seen = command.get_invocation_context() end})
    request {action = "perform", command = "test:branch", branch = "fix"}
    test.equal(seen.directory, "C:/shop-fix")
    test.equal(seen.checkout, checkout)
    test.equal(seen.placement, "new")
    seen = nil
    request {action = "perform", command = "test:branch", branch = "gone"}
    test.is_nil(seen, "A command ran without its branch")
    command.map["test:branch"] = nil
    local terminals = require "plugins.terminal"
    local unload, views = terminals.unload, nil
    terminals.unload = function(list) views = list; return true end
    request {action = "unload_terminals", branch = "fix"}
    local fix = views
    request {action = "unload_terminals", branch = "/main"}
    terminals.unload = unload
    test.equal(#fix, 1)
    test.equal(fix[1], b.current_view)
    test.equal(#views, 1)
    test.equal(views[1], a.current_view)
  end)
end)
