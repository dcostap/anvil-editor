local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local context_menu = require "core.context_menu"
local keymap = require "core.keymap"
local panes = require "core.panes"
local fuzzy = require "plugins.fuzzy_searcher"
local test = require "core.test"

local function write_file(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text or "")
  file:close()
end

local function row_center(picker, index)
  local m = picker:list_metrics()
  return m.x + 20, m.results_top + (index - picker.viewport_offset + 0.5) * m.lh
end

local function right_click(picker, index)
  local x, y = row_center(picker, index)
  core.on_event("mousepressed", "right", x, y, 1)
  core.on_event("mousereleased", "right", x, y)
end

local function press_alt_enter()
  local previous = keymap.modkeys.alt
  keymap.modkeys.alt = true
  core.on_event("keypressed", "return", { alt = true })
  keymap.modkeys.alt = previous
end

local function offers(label)
  for _, shown in ipairs(context_menu.labels()) do
    if shown == label then return true end
  end
  return false
end

test.describe("Fuzzy Searcher file menu", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    context.transitions, config.transitions = config.transitions, false
    context.trash, config.plugins.filetree.delete_to_trash = config.plugins.filetree.delete_to_trash, false
    context.clipboard = system.get_clipboard()
    context.show_in_folder, context.open_in_system = common.show_in_folder, common.open_in_system
    context.size = { core.root_panel.size.x, core.root_panel.size.y }
    core.root_panel.size.x, core.root_panel.size.y = 1400, 900
    context.root = USERDIR .. PATHSEP .. "fuzzy-file-menu-"
      .. system.get_process_id() .. "-" .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(context.root .. PATHSEP .. "docs"))
    function context.path(name) return common.normalize_path(context.root .. PATHSEP .. name) end
    for _, name in ipairs { "one.txt", "two.txt", "three.txt" } do write_file(context.path(name), name) end
    function context.open(names)
      local rows = {}
      for i, name in ipairs(names or { "one.txt", "two.txt", "three.txt" }) do
        rows[i] = { kind = "file", file = name, label = name, abs_path = context.path(name), line = 1, col = 1 }
      end
      return fuzzy.open_static_results("Results", rows)
    end
  end)

  test.after_each(function(context)
    context_menu.close()
    if core.nag_view.visible then command.perform("core:select_dialog_no") end
    if core.fuzzy_searcher_active_view then core.fuzzy_searcher_active_view:close() end
    config.transitions = context.transitions
    config.plugins.filetree.delete_to_trash = context.trash
    common.show_in_folder, common.open_in_system = context.show_in_folder, context.open_in_system
    system.set_clipboard(context.clipboard or "")
    core.root_panel.size.x, core.root_panel.size.y = context.size[1], context.size[2]
    panes.reset_for_tests()
    for _, buffer in ipairs({ table.unpack(core.buffers) }) do
      if buffer.abs_filename and common.path_belongs_to(buffer.abs_filename, context.root) then buffer:clean() end
    end
    test.ok(test.remove_tree(context.root))
  end)

  test.it("opens for the selected row with Alt+Enter", function(context)
    local picker = context.open()
    picker:select_result(2)
    press_alt_enter()
    test.ok(context_menu.is_open(), "Alt+Enter must open the menu")
    test.ok(context_menu.choose("Copy Path"))
    test.equal(system.get_clipboard(), context.path("two.txt"))
    test.equal(core.fuzzy_searcher_active_view, picker, "a copy keeps the picker open")
  end)

  test.it("selects the right-clicked row, and moves to another right-clicked row", function(context)
    local picker = context.open()
    right_click(picker, 3)
    test.ok(context_menu.is_open())
    test.equal(picker.selected, 3)
    context_menu.close()

    -- The menu of row 3 opens below it, so row 1 is free for the next press.
    right_click(picker, 3)
    right_click(picker, 1)
    test.ok(context_menu.is_open(), "a right-click on another row must open that row's menu")
    test.equal(picker.selected, 1)
    test.equal(core.fuzzy_searcher_active_view, picker)
  end)

  test.it("offers no menu on rows without a file", function()
    local picker = fuzzy.open_static_results("Results", { { kind = "command", label = "core:copy", command = "core:copy" } })
    press_alt_enter()
    right_click(picker, 1)
    test.not_ok(context_menu.is_open())
    test.equal(core.fuzzy_searcher_active_view, picker)
  end)

  test.it("reveals the row's file and opens it with the default app", function(context)
    local revealed, opened
    common.show_in_folder = function(path) revealed = path; return true end
    common.open_in_system = function(path) opened = path; return true end
    right_click(context.open(), 2)
    test.ok(context_menu.choose("Reveal in Explorer"))
    test.equal(revealed, context.path("two.txt"))
    right_click(context.open(), 1)
    test.ok(context_menu.choose("Open with OS Default App"))
    test.equal(opened, context.path("one.txt"))
  end)

  test.it("opens the row's file to the right", function(context)
    test.not_nil(core.open_file(context.path("one.txt")))
    local source = panes.active()
    core.root_panel:update()
    right_click(context.open(), 2)
    test.ok(context_menu.choose("Open to the Right"))
    core.root_panel:update()
    local right = panes.neighbor(source, "right")
    test.not_nil(right)
    test.ok(common.path_equals(right.current_view.buffer.abs_filename, context.path("two.txt")))
  end)

  test.it("renames the file, and its open Buffer follows", function(context)
    local buffer = core.open_buffer(context.path("two.txt"))
    right_click(context.open(), 2)
    test.ok(context_menu.choose("Rename…"))
    test.is_nil(core.fuzzy_searcher_active_view)
    test.equal(core.global_prompt_bar:get_text(), "two.txt")
    core.global_prompt_bar:set_text("renamed.txt")
    command.perform("core:submit_prompt")
    test.is_nil(system.get_file_info(context.path("two.txt")))
    test.equal(system.get_file_info(context.path("renamed.txt")).type, "file")
    test.ok(common.path_equals(buffer.abs_filename, context.path("renamed.txt")))
  end)

  test.it("does not rename over an existing file", function(context)
    right_click(context.open(), 2)
    test.ok(context_menu.choose("Rename…"))
    core.global_prompt_bar:set_text("one.txt")
    command.perform("core:submit_prompt")
    test.not_nil(system.get_file_info(context.path("two.txt")))
    local file = assert(io.open(context.path("one.txt"), "rb"))
    local text = file:read("*a")
    file:close()
    test.equal(text, "one.txt")
  end)

  test.it("deletes all selected files, only after a confirmation", function(context)
    local picker = context.open()
    picker:select_result(1)
    picker:select_result(3, false, true)
    right_click(picker, 3)
    test.not_ok(offers("Rename…"), "a rename needs one file")
    test.ok(context_menu.choose("Delete"))
    test.ok(core.nag_view.visible)
    test.not_nil(system.get_file_info(context.path("one.txt")))
    command.perform("core:select_dialog_yes")
    test.is_nil(system.get_file_info(context.path("one.txt")))
    test.not_nil(system.get_file_info(context.path("two.txt")))
    test.is_nil(system.get_file_info(context.path("three.txt")))
  end)

  test.it("starts a new file in the folder of the row", function(context)
    write_file(context.path("docs" .. PATHSEP .. "deep.txt"), "deep")
    right_click(context.open { "docs" .. PATHSEP .. "deep.txt" }, 1)
    test.ok(context_menu.choose("New File…"))
    local text = common.home_expand(core.global_prompt_bar:get_text())
    test.ok(common.path_equals(core.project_absolute_path(text .. "x"), context.path("docs" .. PATHSEP .. "x")), text)
    core.global_prompt_bar:exit(false)
  end)

  test.it("opens a Terminal in the folder of the row", function(context)
    local terminal = require "plugins.terminal"
    local open, cwd = terminal.open, nil
    terminal.open = function(options) cwd = options.cwd; return {} end
    write_file(context.path("docs" .. PATHSEP .. "deep.txt"), "deep")
    right_click(context.open { "docs" .. PATHSEP .. "deep.txt" }, 1)
    local chosen = context_menu.choose("Open Terminal Here")
    terminal.open = open
    test.ok(chosen)
    test.ok(cwd and common.path_equals(cwd, context.path("docs")), tostring(cwd))
  end)

  test.it("offers folder actions for a folder", function(context)
    fuzzy.open_static_results("Results", { { kind = "folder", label = "docs", path = context.path("docs"),
      abs_path = context.path("docs"), is_folder = true } })
    press_alt_enter()
    test.ok(offers("Copy Path") and offers("Delete") and offers("Add to Project Paths"))
    test.not_ok(offers("Open with OS Default App") or offers("Open to the Right"))
  end)

  test.it("does not change files of another Project", function(context)
    local picker = context.open { "one.txt" }
    picker.results[1].other_project = context.root
    press_alt_enter()
    test.ok(offers("Open") and offers("Copy Path"))
    test.not_ok(offers("Rename…") or offers("Delete") or offers("New File…"))
  end)
end)
