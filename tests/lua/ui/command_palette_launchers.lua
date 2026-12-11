local command = require "core.command"
local common = require "core.common"
local core = require "core"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local panes = require "core.panes"
local Project = require "core.project"
local project_paths = require "core.project_paths"
local test = require "core.test"
local View = require "core.view"

local filetree = require "plugins.filetree"
local fuzzy_searcher = require "plugins.fuzzy_searcher"
local terminal = require "plugins.terminal"

local function set_query(picker, text)
  picker.input:set_text(text)
  picker.current_query_key = nil
  picker.force_refresh = true
  picker.dirty = true
  picker:refresh(text)
end

test.describe("Command Palette View launchers", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    context.projects = core.projects
    context.cwd = system.getcwd()
    context.terminal_open = terminal.open
    context.root = common.normalize_path(USERDIR .. PATHSEP
      .. "command-palette-launchers-" .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000))
    context.folder = context.root .. PATHSEP .. "outside"
    context.file = context.folder .. PATHSEP .. "file.txt"
    context.detached = context.root .. "-detached"
    context.detached_file = context.detached .. PATHSEP .. "detached.txt"
    test.ok(common.mkdirp(context.folder))
    test.ok(common.mkdirp(context.detached))
    local fp = assert(io.open(context.file, "wb"))
    fp:write("test\n")
    fp:close()
    fp = assert(io.open(context.detached_file, "wb"))
    fp:write("detached\n")
    fp:close()
    core.projects = { Project(context.root) }
    project_paths.configure_workspace {}
    fuzzy_searcher._test.clear_prompt_history()
  end)

  test.after_each(function(context)
    if core.fuzzy_searcher_active_view then core.fuzzy_searcher_active_view:close() end
    terminal.open = context.terminal_open
    panes.reset_for_tests()
    project_paths.configure_workspace {}
    core.projects = context.projects
    if context.cwd then pcall(system.chdir, context.cwd) end
    test.ok(test.remove_tree(context.root))
    test.ok(test.remove_tree(context.detached))
  end)

  test.it("shows raw launcher identifiers in the Command Palette", function()
    fuzzy_searcher.open(">file tree path")
    local picker = core.fuzzy_searcher_active_view
    local found
    for _, result in ipairs(picker.results) do
      if result.command == "filetree:open_at_choose_path" then found = result; break end
    end
    test.not_nil(found)
    test.equal(found.label, "filetree:open_at_choose_path")
    test.equal(found.info, nil)
    test.equal(command.get_metadata(found.command).supports_placement, true)
    test.ok(command.get_metadata(found.command).opens_view)
  end)

  test.it("exposes Diff comparison actions in the Command Palette", function()
    local compare_commands = {
      "diff:select_text_for_compare",
      "diff:compare_text_with_selected",
      "diff:select_file_for_compare",
      "diff:compare_file_with_selected",
      "diff:compare_selection_with_clipboard",
      "diff:compare_file_with_clipboard",
    }
    for _, name in ipairs(compare_commands) do
      local metadata = test.not_nil(command.get_metadata(name), name)
      test.equal(metadata.palette, true, name)
    end
  end)

  test.it("exposes contextual Diff actions in the Command Palette", function()
    for _, name in ipairs {
      "diff:swap_sides",
      "diff:toggle_folding",
      "diff:open_file_at_caret",
      "diff:replace_left_with_file",
      "diff:replace_right_with_file",
    } do
      local metadata = test.not_nil(command.get_metadata(name), name)
      test.equal(metadata.palette, true, name)
    end
  end)

  test.it("offers selection comparisons for a selected Editor", function(context)
    local editor = Editor(core.open_buffer(context.file))
    editor.buffer:set_selection(1, 1, 1, 5)
    core.active_view = editor

    local valid = {}
    for _, name in ipairs(command.get_all_valid()) do valid[name] = true end
    for _, name in ipairs {
      "diff:select_text_for_compare",
      "diff:compare_selection_with_clipboard",
      "diff:compare_file_with_clipboard",
    } do
      test.ok(valid[name], name)
    end
  end)

  test.it("offers clipboard comparison for a selected Untitled Buffer", function()
    local editor = Editor(Buffer())
    editor.buffer:insert(1, 1, "selected text")
    editor.buffer:set_selection(1, 1, 1, 9)
    core.active_view = editor

    test.ok(command.is_valid("diff:compare_selection_with_clipboard"))
  end)

  test.it("uses the current File Tree command names and search keywords", function()
    test.not_nil(command.map["filetree:apply_changes"])
    test.not_nil(command.map["filetree:open_at_current_path"])

    local metadata = test.not_nil(command.get_metadata("filetree:open_at_current_path"))
    test.ok(metadata.opens_view)
    local keywords = {}
    for _, keyword in ipairs(metadata.keywords or {}) do keywords[keyword] = true end
    test.ok(keywords.reveal)
  end)

  test.it("reveals an Editor file with open at current path", function(context)
    local source = View()
    source.path = context.file
    local pane = panes.create { factory = function() return source end }

    test.ok(command.perform_with_context("filetree:open_at_current_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.file))
  end)

  test.it("opens the current file when the command receives a key event", function(context)
    local source = View()
    source.path = context.file
    local pane = panes.create { factory = function() return source end }

    test.ok(command.perform_with_context("filetree:open_at_current_path", {
      source_pane = pane, source_view = source, placement = "current",
    }, { key = "semicolon" }))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.file))
  end)

  test.it("opens a source directory with open at current path", function(context)
    local source = View()
    source.current_dir = context.folder
    local pane = panes.create { factory = function() return source end }

    test.ok(command.perform_with_context("filetree:open_at_current_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.folder))
  end)

  test.it("reveals a selected File Tree folder from the Project root", function(context)
    local source = test.not_nil(filetree.new(context.root))
    local _, _, snapshot = source:build_entries(false)
    local selected
    for _, entry in pairs(snapshot.by_line) do
      if common.path_equals(entry.abs, context.folder) then selected = entry; break end
    end
    selected = test.not_nil(selected)
    source.buffer:set_selection(selected.line, 1)
    local pane = panes.create { factory = function() return source end }

    test.ok(command.perform_with_context("filetree:open_at_current_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.folder))
  end)

  test.it("keeps an outside file rooted at its parent", function(context)
    local source = View()
    source.path = context.detached_file
    local pane = panes.create { factory = function() return source end }

    test.ok(command.perform_with_context("filetree:open_at_current_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.detached))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.detached_file))
  end)

  test.it("opens a Project folder at the Project root with the folder expanded", function(context)
    local pane = panes.create { factory = function() return View() end }
    test.ok(command.perform_with_context("filetree:open_at_choose_path", {
      source_pane = pane, placement = "current",
    }, context.folder))

    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local entry = tree:entry_for_line(tree.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.folder))
    test.ok(tree:capture_expanded_paths()[common.normalize_path(context.folder)])
  end)

  test.it("keeps an outside folder as its own root", function(context)
    local pane = panes.create { factory = function() return View() end }
    test.ok(command.perform_with_context("filetree:open_at_choose_path", {
      source_pane = pane, placement = "current",
    }, context.detached))

    test.equal(pane.current_view.root_dir, common.normalize_path(context.detached))
  end)

  test.it("reveals External and Vendored Project Directory files from the Root Project", function(context)
    local targets = {}
    local spec = { external = {}, vendored = {} }
    for _, role in ipairs({ "external", "vendored" }) do
      local folder = context.root .. PATHSEP .. role
      local path = folder .. PATHSEP .. role .. ".lua"
      test.ok(common.mkdirp(folder))
      local fp = assert(io.open(path, "wb"))
      fp:write("return true\n")
      fp:close()
      spec[role][1] = { path = folder, label = role }
      targets[#targets + 1] = path
    end
    project_paths.configure_workspace(spec)

    for _, path in ipairs(targets) do
      panes.reset_for_tests()
      local source = View()
      source.path = path
      local pane = panes.create { factory = function() return source end }

      test.ok(command.perform_with_context("filetree:open_at_current_path", {
        source_pane = pane, source_view = source, placement = "current",
      }))

      local tree = pane.current_view
      test.equal(tree.root_dir, common.normalize_path(context.root))
      local entry = tree:entry_for_line(tree.buffer:get_selection(true))
      test.ok(entry and common.path_equals(entry.abs, path))
    end
  end)

  test.it("opens a Standard Editor in the requested Pane", function()
    local source = View()
    local pane = panes.create { factory = function() return source end }
    test.ok(command.perform_with_context("editor:open", {
      source_pane = pane,
      source_view = source,
      placement = "current",
    }))
    test.ok(panes.active().current_view:extends(Editor))
    test.equal(panes.active(), pane)
    test.equal(panes.back(pane), source)
  end)

  test.it("reuses a matching File Tree from the source Pane history", function(context)
    local source = View()
    local pane = panes.create { factory = function() return source end }
    local invocation = { source_pane = pane, source_view = source, placement = "current" }

    test.ok(command.perform_with_context("filetree:open_at_project_root", invocation))
    local tree = pane.current_view
    test.equal(tree.root_dir, common.normalize_path(context.root))
    local replacement = View()
    panes.present(replacement, { pane = pane })

    invocation.source_view = replacement
    test.ok(command.perform_with_context("filetree:open_at_project_root", invocation))
    test.equal(pane.current_view, tree)
  end)

  test.it("opens placement-capable Views in a new Pane Group from the Command Palette", function(context)
    local source = View()
    panes.create { factory = function() return source end }
    fuzzy_searcher.open(">file tree project root")
    local picker = core.fuzzy_searcher_active_view
    for index, result in ipairs(picker.results) do
      if result.command == "filetree:open_at_project_root" then picker.selected = index; break end
    end
    picker:confirm(true)

    test.equal(panes.count(), 2)
    local found
    for _, pane in ipairs(panes.ordered()) do
      if pane.current_view.root_dir
          and common.path_equals(pane.current_view.root_dir, context.root) then
        found = pane.current_view
      end
    end
    test.not_nil(found)
    test.not_equal(panes.pane_for_view(found).group, panes.pane_for_view(source).group)
  end)

  test.it("opens a File Tree at a selected file path", function(context)
    local source = View()
    source.current_dir = context.root
    local pane = panes.create { factory = function() return source end }
    test.ok(command.perform_with_context("filetree:open_at_choose_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local picker = core.fuzzy_searcher_active_view
    set_query(picker, context.file)
    local selected
    for index, result in ipairs(picker.results) do
      local path = result.abs_path or result.file or result.path
      if path and common.path_equals(path, context.file) then
        selected = result
        picker.selected = index
        break
      end
    end
    test.not_nil(selected)
    test.equal(selected.is_folder, false)
    picker:confirm(false)

    test.equal(pane.current_view.root_dir, common.normalize_path(context.root))
    local entry = pane.current_view:entry_for_line(pane.current_view.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.file))
    test.equal(core.root_project().path, common.normalize_path(context.root))
  end)

  test.it("keeps File Picker mode independent of its query text", function(context)
    local source = View()
    local pane = panes.create { factory = function() return source end }
    test.ok(command.perform_with_context("filetree:open_at_choose_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local picker = core.fuzzy_searcher_active_view
    set_query(picker, context.folder)
    -- The typed folder's row shows after a worker reads it.
    local selected
    local deadline = system.get_time() + 5
    repeat
      for index, result in ipairs(picker.results) do
        local path = result.abs_path or result.file or result.path
        if path and common.path_equals(path, context.folder) then
          selected = result
          picker.selected = index
          break
        end
      end
      if not selected then coroutine.yield(0.02) end
    until selected or system.get_time() > deadline
    test.not_nil(selected)
    picker:confirm(false)

    local entry = pane.current_view:entry_for_line(pane.current_view.buffer:get_selection(true))
    test.ok(entry and common.path_equals(entry.abs, context.folder))
  end)

  test.it("opens one Terminal in the common folder of selected File Tree rows", function(context)
    local left, right = context.folder .. PATHSEP .. "left", context.folder .. PATHSEP .. "right"
    test.ok(common.mkdirp(left))
    test.ok(common.mkdirp(right))
    local tree = assert(filetree.new(context.folder))
    panes.create { factory = function() return tree end }
    local _, _, snapshot = tree:build_entries(false)
    local a = snapshot.by_abs[common.path_compare_key(left)].line
    local b = snapshot.by_abs[common.path_compare_key(right)].line
    local cwd
    terminal.open = function(options) cwd = options.cwd; return View() end
    local function expect(path)
      test.ok(command.perform("terminal:open_at_current_path"))
      test.ok(common.path_equals(cwd, path), "Terminal started in " .. tostring(cwd))
    end
    tree.buffer:set_selection(a, 1)
    expect(left)
    tree.buffer:add_selection(b, 1)
    expect(context.folder)
    tree.buffer:set_selection(a, 1, b, 2)
    expect(context.folder)
    tree.buffer:set_selection(1, 1)
    expect(context.folder) -- The parent row means here, not one folder up.
  end)

  test.it("distinguishes the current file folder from the Project root for Terminal launches", function(context)
    local source = Editor(core.open_buffer(context.file))
    local pane = panes.create { factory = function() return source end }
    local options
    terminal.open = function(value) options = value; return View() end
    local invocation = { source_pane = pane, source_view = source, placement = "current" }

    test.ok(command.perform_with_context("terminal:open_at_current_path", invocation))
    test.ok(common.path_equals(options.cwd, context.folder))

    test.ok(command.perform_with_context("terminal:open_at_project_root", invocation))
    test.ok(common.path_equals(options.cwd, context.root))
  end)

  test.it("opens a Terminal at the Sidebar row's folder after the active View leaves the Project", function(context)
    local editor = Editor(core.open_buffer(context.detached_file))
    local pane = panes.create {factory = function() return editor end}
    local cwd
    terminal.open = function(options) cwd = options.cwd; return View() end
    local keymap = require "core.keymap"
    local stroke, name = "ctrl+alt+shift+f11", "terminal:open_at_current_path"
    keymap.add {[stroke] = name}
    local function send(target)
      target.action, target.stroke = "key", stroke
      core.on_event("panerequest", common.serialize(target), -1, -1, 0)
      return cwd
    end
    local from_pane = send {pane = pane.id}
    cwd = nil
    local from_project = send {project_row = true}
    keymap.unbind(stroke, name)
    test.ok(common.path_equals(from_pane, context.detached))
    test.ok(from_project and common.path_equals(from_project, context.root), "Project row used " .. tostring(from_project))
    test.ok(command.perform("terminal:open_at_current_path"))
    test.ok(common.path_equals(cwd, context.detached), "The next command kept the Sidebar source")
    test.ok(command.perform_with_context("filetree:open_at_current_path", {project_row = true}))
    test.ok(common.path_equals(pane.current_view.root_dir, context.root))
  end)

  test.it("opens a Terminal at a selected folder with new Pane Group placement", function(context)
    local source = View()
    local pane = panes.create { factory = function() return source end }
    local options
    terminal.open = function(value) options = value; return View() end
    test.ok(command.perform_with_context("terminal:open_at_choose_path", {
      source_pane = pane, source_view = source, placement = "current",
    }))

    local picker = core.fuzzy_searcher_active_view
    set_query(picker, context.folder)
    picker.selected = 1
    picker:confirm(true)

    test.equal(options.cwd, common.normalize_path(context.folder))
    test.equal(options.pane, pane)
    test.equal(options.placement, "new")
  end)
end)
