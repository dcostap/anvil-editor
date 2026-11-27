local core = require "core"
local config = require "core.config"
local panes = require "core.panes"
local poi = require "core.poi"
local View = require "core.view"
local GitView = require "plugins.git.view"
local DiffViewModule = require "plugins.diffview"
local test = require "core.test"

local function wait_until(predicate, timeout, message)
  local deadline = system.get_time() + timeout
  repeat
    if predicate() then return true end
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  return predicate(), message
end

local function selected_line(view)
  return view:get_selection_state().selections[1]
end

test.describe("Commit remote POIs", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    context.diff_layout = config.plugins.diffview.layout
    context.diffview_load_workspace_state = DiffViewModule.load_workspace_state
    DiffViewModule.load_workspace_state = function(layout)
      local result = context.diffview_load_workspace_state(layout)
      if context.force_side_by_side_layout then
        config.plugins.diffview.layout = "side-by-side"
      end
      return result
    end
    context.root = core.root_panel
    context.root_rect = {
      context.root.position.x, context.root.position.y,
      context.root.size.x, context.root.size.y,
    }
    context.root.size.x, context.root.size.y = 800, 600
    context.source = GitView(core.root_project(), {
      defer_refresh = true, tab_id = "test-commit",
      backend = {
        WORKING_TREE = "WORKING_TREE", EMPTY_TREE = "EMPTY_TREE",
        file_at = function(_, revision, path, _, callback)
          callback(revision .. " " .. path .. "\n", nil)
        end,
      },
    })
    local source = context.source
    source.model.repo = { root = core.root_project().path }
    context.tab = {
      id = "test-commit", kind = "commit_diff", title = "Commit", closable = true,
      left = "before", right = "after", selected_file = 1,
      changed_files = {
        { status = "modified", old_path = "src/a.lua", new_path = "src/a.lua" },
        { status = "modified", old_path = "src/b.lua", new_path = "src/b.lua" },
      },
    }
    source.model.tabs[#source.model.tabs + 1] = context.tab
    panes.create { factory = function() return source end }
    source:on_resume()
    -- These cases read the new side through buffer_view_b. Wait for both
    -- source files to appear in the resumed View before changing the layout.
    test.ok(wait_until(function()
      local list = source:pane_view("file-list")
      local text = list and list.buffer and table.concat(list.buffer.lines) or ""
      return text:find("a.lua", 1, true) and text:find("b.lua", 1, true)
    end, 10), "Git View did not restore its file list")
    config.plugins.diffview.layout = "side-by-side"
  end)

  test.after_each(function(context)
    panes.reset_for_tests()
    config.plugins.diffview.layout = context.diff_layout
    context.force_side_by_side_layout = false
    DiffViewModule.load_workspace_state = context.diffview_load_workspace_state
    context.root.position.x, context.root.position.y = context.root_rect[1], context.root_rect[2]
    context.root.size.x, context.root.size.y = context.root_rect[3], context.root_rect[4]
    context.root:update_layout()
  end)

  for _, source_kind in ipairs { "Commit Diff View", "Git Log" } do
  test.it("continues local changes across files from " .. source_kind, function(context)
    if source_kind == "Git Log" then
      local source = context.source
      source.tab_id = "log"
      local log = source.model:log_tab()
      log.commits = {{ hash = "after", parents = { "before" }, subject = "Change",
        changed_files = context.tab.changed_files, changed_files_loaded = true }}
      log.selected_commit = 1
      source.model.backend.diff_endpoint_for_commit = function()
        return { left = "before", right = "after" }
      end
      source:update_pane_buffers(true)
      poi.set_remote_source(source:pane_view("details"))
    end
    context.source.model.backend.file_at = function(_, revision, path, _, callback)
      local unchanged = {}
      for index = 1, 20 do unchanged[index] = "stable " .. index end
      callback("same\n" .. revision .. " " .. path .. "\n"
        .. table.concat(unchanged, "\n") .. "\n" .. revision .. " end\n")
    end
    local destination = panes.create { factory = function() return View() end }
    config.plugins.diffview.layout = "side-by-side"
    local function ready()
      local view = destination.current_view
      test.equal(panes.pane_for_view(view), destination,
        "the comparison must be attached through normal Pane placement")
      test.ok(core.root_panel:contains_view(view),
        "the comparison must be visible in the Root Panel")
      test.ok(wait_until(function()
        config.plugins.diffview.layout = "side-by-side"
        core.root_panel:update()
        local points = poi.points_for_view(view.buffer_view_b)
        local changes = {}
        for _, point in ipairs(points or {}) do
          if point.kind == "diff-change" then changes[#changes + 1] = point.line end
        end
        return changes[1] == 2 and changes[2] == 23
      end, 3), "Diff View did not publish its local changes")
      test.not_ok(view.unified, "the reveal checks require a visible Diff Side")
      return view, view.buffer_view_b
    end
    test.equal(config.plugins.diffview.layout, "side-by-side",
      "the test must select side-by-side layout before remote navigation")
    context.force_side_by_side_layout = true
    test.ok(poi.navigate_remote(1))
    destination = panes.active()
    local first, side = ready()
    local reveal_failures = {}
    local function expect_line(view, diff_view, expected, label)
      local actual = selected_line(view)
      if actual ~= expected then
        reveal_failures[#reveal_failures + 1] = string.format(
          "%s: Diff Side=%s, Buffer=%s, pending=%s",
          label, tostring(actual), tostring(view.buffer:get_selection()),
          tostring(diff_view.pending_first_change_reveal)
        )
      end
    end
    local function expect_value(actual, expected, label)
      if actual ~= expected then
        reveal_failures[#reveal_failures + 1] = string.format(
          "%s: expected %s, got %s", label, tostring(expected), tostring(actual)
        )
      end
    end
    expect_line(side, first, 2, "forward entry must reveal the first local change")
    local next_change = poi.next(side, 1)
    expect_value(next_change and next_change.line, 23,
      "forward navigation must find the next local change")
    while next_change do
      poi.navigate(side, 1)
      next_change = poi.next(side, 1)
    end
    test.equal(destination.current_view, first)
    test.equal(selected_line(side), 23)
    -- Moving the source selection must not change this comparison's position.
    local tree = poi.get_remote_source()
    poi.navigate(tree, 1)
    poi.navigate(side, 1)
    test.equal(destination.current_view, first)
    local deadline = system.get_time() + 3
    while destination.current_view == first and system.get_time() < deadline do coroutine.yield(0.01) end
    test.not_equal(destination.current_view, first)
    test.not_nil(destination.current_view.diff_model)
    test.equal(destination.current_view.pending_first_change_reveal, false)
    local second
    second, side = ready()
    test.contains(table.concat(side.buffer.lines), "after src/b.lua")
    expect_line(side, second, 2, "forward file navigation must reveal its first local change")
    poi.navigate(side, -1)
    test.equal(destination.current_view, second)
    deadline = system.get_time() + 3
    while destination.current_view == second and system.get_time() < deadline do coroutine.yield(0.01) end
    test.not_equal(destination.current_view, second)
    first, side = ready()
    test.contains(table.concat(side.buffer.lines), "after src/a.lua")
    expect_line(side, first, 23, "reverse entry must reveal the last local change")
    if selected_line(side) == 23 then
      poi.navigate(side, -1)
      test.equal(selected_line(side), 2)
      poi.navigate(side, -1)
      test.equal(destination.current_view, first)
      poi.navigate(side, 1)
      poi.clear_remote_source(tree)
      poi.navigate(side, 1)
      test.equal(destination.current_view, first)
    else
      poi.clear_remote_source(tree)
    end
    test.equal(table.concat(reveal_failures, "\n"), "")
  end)
  end

  for _, activation in ipairs {
    "POI activation", "double-click", "commit activation", "commit activation after loading files", "commit activation peek",
  } do
  test.it("continues through Git Log files after " .. activation, function(context)
    local source = context.source
    source.tab_id = "log"
    local log = source.model:log_tab()
    log.commits = {{ hash = "after", parents = { "before" }, subject = "Change",
      changed_files = context.tab.changed_files, changed_files_loaded = true }}
    log.selected_commit = 1
    source.model.backend.diff_endpoint_for_commit = function()
      return { left = "before", right = "after" }
    end
    source.model.backend.changed_files = function(_, _, _, _, callback)
      callback(context.tab.changed_files)
    end
    source:update_pane_buffers(true)
    local tree = source:pane_view("details")
    for line = 1, #tree.buffer.lines do
      local row = tree:path_tree_row(line)
      if row and row.type == "dir" then tree:toggle_path_tree_folder(line); break end
    end
    test.ok(poi.navigate(tree, 1))
    test.equal(panes.active().current_view, source)
    if activation:find("commit activation", 1, true) then
      test.ok(poi.navigate(tree, 1))
      local complete_listing
      if activation == "commit activation after loading files" then
        log.commits[1].changed_files, log.commits[1].changed_files_loaded = nil, nil
        source.model.backend.changed_files = function(_, _, _, _, callback)
          complete_listing = callback
        end
      end
      core.active_view = source:pane_view("log-list")
      core.active_view.buffer:set_selection(1, 1)
      if activation == "commit activation peek" then
        local list = core.active_view
        test.ok(require("core.command").perform("core:activate_point_of_interest_alternate"))
        test.equal(core.active_view, list)
        test.equal(panes.count(), 2)
        return
      end
      test.ok(require("core.command").perform("core:activate_point_of_interest"))
      if activation == "commit activation after loading files" then
        test.not_nil(complete_listing)
        complete_listing(context.tab.changed_files)
      end
    elseif activation == "double-click" then
      tree.position.x, tree.position.y = 0, 0
      tree.size.x, tree.size.y = 600, 400
      tree.scroll.x, tree.scroll.y = 0, 0
      tree.scroll.to.x, tree.scroll.to.y = 0, 0
      -- The row selection puts the caret after the text. Click the row's text.
      local x, y = tree:get_line_screen_position((tree.buffer:get_selection()), 1)
      x, y = x + 8, y + tree:get_line_height() / 2
      test.ok(source:on_mouse_pressed("left", x, y, 2))
      test.ok(source:on_mouse_released("left", x, y))
    else
      test.ok(poi.activate(tree))
    end
    test.equal(poi.get_remote_source(), tree)
    local destination = panes.active()
    test.contains(table.concat(destination.current_view.buffer_view_b.buffer.lines), "after src/a.lua")
    test.ok(poi.navigate_remote(1))
    test.contains(table.concat(destination.current_view.buffer_view_b.buffer.lines), "after src/b.lua")
    test.equal(tree:path_tree_record_for_line(tree.buffer:get_selection()).new_path, "src/b.lua")
    test.ok(poi.navigate_remote(-1))
    test.contains(table.concat(destination.current_view.buffer_view_b.buffer.lines), "after src/a.lua")
    test.equal(source:can_discard_from_history(), false)
    source:on_close()
    test.equal(poi.get_remote_source(), nil)
  end)
  end

  test.it("keeps the tree local and opens remote comparisons in their own Pane", function(context)
    local source = context.source
    local tree = source:pane_view("file-list")
    test.equal(poi.get_remote_source(), tree)
    test.equal(#source:get_surface_focus_targets(), 1)
    test.ok(poi.navigate(tree, 1))
    test.equal(panes.active().current_view, source)
    poi.set_remote_source(tree)
    local destination = panes.create { factory = function() return View() end }
    test.ok(poi.navigate_remote(1))
    test.not_equal(panes.active(), destination)
    destination = panes.active()
    local first = destination.current_view
    test.not_equal(first, source)
    test.contains(table.concat(first.buffer_view_b.buffer.lines), "after src/a.lua")
    test.ok(poi.navigate_remote(1))
    test.contains(table.concat(destination.current_view.buffer_view_b.buffer.lines), "after src/b.lua")
    test.equal(context.tab.selected_file, 2)
    test.equal(tree:path_tree_record_for_line(tree.buffer:get_selection()).new_path, "src/b.lua")
    test.ok(panes.close(panes.pane_for_view(source), { force = true }))
    test.contains(table.concat(first.buffer_view_b.buffer.lines), "after src/a.lua")
    test.equal(poi.get_remote_source(), nil)
  end)

  test.it("reveals a changed file inside a collapsed source folder", function(context)
    local tree = context.source:pane_view("file-list")
    tree:toggle_path_tree_folder(1)
    local destination = panes.create { factory = function() return View() end }
    test.ok(poi.navigate_remote(1))
    test.not_nil(panes.active().current_view.buffer_view_a)
    test.equal(tree:path_tree_record_for_line(tree.buffer:get_selection()).new_path, "src/a.lua")
  end)

  test.it("does not replace a View opened while comparison content loads", function(context)
    local pending = {}
    context.source.model.backend.file_at = function(_, revision, path, _, callback)
      pending[#pending + 1] = function() callback(revision .. " " .. path .. "\n") end
    end
    local destination = panes.create { factory = function() return View() end }
    test.ok(poi.navigate_remote(1))
    local other = View()
    panes.present(other, { pane = destination })
    for _, complete in ipairs(pending) do complete() end
    test.equal(destination.current_view, other)
  end)

  test.it("keeps historical image files until the standalone comparison closes", function(context)
    local file = assert(io.open(DATADIR .. "/core/assets/wallpaper.jpg", "rb"))
    local bytes = file:read("*a")
    file:close()
    context.tab.changed_files = {{ status = "modified", old_path = "a.jpg", new_path = "a.jpg", binary = true }}
    context.source.model.backend.file_at = function(_, _, _, _, callback) callback(bytes) end
    context.source:update_pane_buffers(true)
    local destination = panes.create { factory = function() return View() end }
    test.ok(poi.navigate_remote(1))
    destination = panes.active()
    local comparison = destination.current_view
    test.equal(tostring(comparison), "ImageComparisonView")
    local path = comparison.left_view.path
    test.not_nil(comparison.left_view.image)
    test.ok(panes.close(panes.pane_for_view(context.source), { force = true }))
    test.not_nil(system.get_file_info(path))
    test.ok(panes.close(destination, { force = true }))
    test.equal(system.get_file_info(path), nil)
  end)
end)
