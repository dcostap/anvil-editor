local core = require "core"
local BufferRegistry = require "core.buffer_registry"
local command = require "core.command"
local menu = require "core.context_menu"
local Editor = require "core.editor"
local panes = require "core.panes"
local Preview = require "plugins.tabular_data_preview"
local style = require "core.style"
local test = require "core.test"
local view_icons = require "core.view_icons"

local function write_file(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function wait_until(predicate, timeout)
  local deadline = system.get_time() + (timeout or 1)
  while not predicate() and system.get_time() < deadline do coroutine.yield(0.01) end
  return predicate()
end

local function wait_ready(view)
  return wait_until(function() return view.parse_status == "ready" end, 2)
end

test.describe("Tabular Data Preview", function()
  local saved
  local path
  local root
  local extra_path
  local editor
  local previews

  test.before_each(function()
    panes.reset_for_tests()
    saved = {
      buffers = core.buffers,
      buffer_registry = core.buffer_registry,
      active_view = core.active_view,
      set_active_view = core.set_active_view,
      renderer_draw_rect = renderer.draw_rect,
      renderer_draw_rounded_rect = renderer.draw_rounded_rect,
      renderer_draw_text = renderer.draw_text,
      renderer_set_clip_rect = renderer.set_clip_rect,
      clipboard = system.get_clipboard(),
    }
    core.buffers = {}
    core.buffer_registry = BufferRegistry(core.buffers)
    core.set_active_view = function(view) core.active_view = view end
    previews = {}
    extra_path = nil
    local suffix = system.get_process_id() .. "-" .. math.floor(system.get_time() * 1000000)
    root = USERDIR .. PATHSEP .. "tabular-preview-" .. suffix
    test.ok(require("core.common").mkdirp(root))
    path = root .. PATHSEP .. "people.csv"
    write_file(path, "Name,Age,Note\nAda,37,first\nBob,40,second\n")
    editor = core.open_file(path)
  end)

  test.after_each(function()
    menu.close()
    for _, view in ipairs(previews) do view:on_close() end
    panes.reset_for_tests()
    core.buffers = saved.buffers
    core.buffer_registry = saved.buffer_registry
    core.active_view = saved.active_view
    core.set_active_view = saved.set_active_view
    renderer.draw_rect = saved.renderer_draw_rect
    renderer.draw_rounded_rect = saved.renderer_draw_rounded_rect
    renderer.draw_text = saved.renderer_draw_text
    renderer.set_clip_rect = saved.renderer_set_clip_rect
    system.set_clipboard(saved.clipboard or "")
    test.ok(test.remove_tree(root))
  end)

  local function remember(view)
    previews[#previews + 1] = view
    return view
  end

  test.it("opens a file link directly as a table and keeps line links in the Editor", function()
    local links = require "core.file_link_menu"
    local target = root .. PATHSEP .. "Vehicles.TSV"
    write_file(target, "ID\tName\n1\tBus\n")
    test.ok(menu.open(10, 10, links.items(target)))
    test.equal(menu.labels()[3], "Open as Table")
    test.ok(menu.choose("Open as Table"))
    local view = remember(panes.active().current_view)
    test.ok(view:is(Preview))
    test.ok(wait_ready(view))
    test.equal(view:cell_value(1, 2), "Bus")
    test.equal(panes.back(), editor)
    test.ok(menu.open(10, 10, links.items(path, { target_line = 2 })))
    test.equal(menu.labels()[3], "Open at line 2 in Anvil")
  end)

  test.it("honors the file opener's Pane placement with and without a current Pane", function()
    panes.reset_for_tests()
    local first = remember(test.not_nil(core.open_file(path, { as_table = true })))
    test.equal(panes.active().current_view, first)
    local second = remember(test.not_nil(core.open_file(path, { as_table = true, placement = "new" })))
    test.not_equal(first, second)
    test.equal(second.buffer, first.buffer)
    test.equal(panes.count(), 2)
  end)

  test.it("opens the live Buffer from its Editor menu and finds a sorted multiline record in the source", function()
    editor.buffer:insert(3, #editor.buffer.lines[3], '\nZoe,20,"two\nlines"')
    test.ok(menu.open(10, 10, editor:context_menu()))
    test.ok(menu.choose("Open as Table"))
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:cycle_sort(2)
    view:select_cell(1, 3)
    test.ok(command.perform("tabular_data:show_source"))
    test.equal(core.active_view, editor)
    test.equal(editor:get_selection_state().selections[1], 4)
  end)

  test.it("sorts numeric text exactly, keeps blanks last and summarizes the visible selection", function()
    write_file(path, "Value,Group\n10,A\n2,A\n,B\n9007199254740993,B\n9007199254740992,B\n")
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:cycle_sort(1)
    test.equal(view:cell_value(1, 1), "2")
    test.equal(view:cell_value(3, 1), "9007199254740992")
    test.equal(view:cell_value(5, 1), "")
    view:cycle_sort(1)
    test.equal(view:cell_value(5, 1), "")
    view:toggle_filter_value(2, "A")
    test.equal((view:footer_summary()), "2 of 5 rows · 2 columns")
    view:select_span("columns", 1)
    test.equal((view:footer_summary()), "2 cells · Sum 12 · Avg 6 · Min 2 · Max 10")
    test.ok(command.perform("tabular_data:view_as_json"))
    test.equal(core.active_view.buffer:get_text(1, 1, math.huge, math.huge),
      '[\n  {"Value": "10", "Group": "A"},\n  {"Value": "2", "Group": "A"}\n]\n')
  end)

  test.it("changes the separator and first row without editing the file and restores both", function()
    write_file(path, '001;"a;b"\n002;two\n')
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    test.ok(command.perform("tabular_data:set_delimiter", ";"))
    test.ok(command.perform("tabular_data:toggle_header"))
    test.ok(wait_ready(view))
    test.same(view.model.headers, { "Column 1", "Column 2" })
    test.equal(view:cell_value(1, 2), "a;b")
    local copy = remember(test.not_nil(Preview.from_state(view:get_state())))
    test.ok(wait_ready(copy))
    test.equal(copy:cell_value(1, 1), "001")
    test.equal(copy:cell_value(2, 2), "two")
    test.not_ok(editor.buffer:is_dirty())
  end)

  test.it("keeps the active row above the footer when moving to the last row", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.size.y = view:header_height() + view:row_height() + view:footer_height()
    command.perform("tabular_data:move_to_end")
    view.scroll.y = view.scroll.to.y
    local _, y, _, h = view:cell_screen_rect(2, 1)
    test.ok(y + h <= view.position.y + view.size.y - view:footer_height())
  end)

  test.it("filters by the selected value and clears an empty result from the footer", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.size.x, view.size.y = 760, 400
    view:cycle_sort(2)
    view:select_cell(2, 1)
    test.ok(menu.open(10, 10, view:cell_menu_items()))
    test.ok(menu.choose("Filter by This Value"))
    test.equal(view:row_count(), 1)
    test.equal(view:cell_value(1, 1), "Bob")
    view:toggle_filter_value(2, "37")
    test.equal(view:row_count(), 0)
    for _, button in ipairs(view:footer_buttons()) do
      if button.label == "Reset" then
        test.ok(view:on_mouse_pressed("left", button.x + button.w / 2, button.y + button.h / 2, 1))
      end
    end
    test.equal(view:row_count(), 2)
    test.is_nil(view.sort)
  end)

  test.it("registers both commands as View openers", function()
    for _, name in ipairs {
      "tabular_data:open_preview",
      "tabular_data:open_preview_to_the_side",
    } do
      local metadata = test.not_nil(command.get_metadata(name))
      test.equal(metadata.opens_view, true)
    end
    test.not_nil(view_icons.get("tabular_data"))
  end)

  test.it("does not expose Preview commands for unsupported Editors", function()
    extra_path = path:gsub("%.csv$", ".txt")
    write_file(extra_path, "plain text\n")
    local unsupported = core.open_file(extra_path)
    test.ok(unsupported:is(Editor))
    test.not_ok(command.is_valid("tabular_data:open_preview"))
    test.not_ok(command.is_valid("tabular_data:open_preview_to_the_side"))
  end)

  test.it("opens in the current Pane and Back restores the source Editor", function()
    test.ok(command.is_valid("tabular_data:open_preview"))
    test.ok(command.perform("tabular_data:open_preview"))
    local view = remember(panes.active().current_view)
    test.ok(view:is(Preview))
    test.equal(view.buffer, editor.buffer)
    test.equal(panes.history_length(panes.active()), 2)
    test.equal(panes.back(), editor)
    test.equal(panes.forward(), view)
  end)

  test.it("opens to the side with the same Buffer", function()
    local source_pane = panes.active()
    test.ok(command.perform("tabular_data:open_preview_to_the_side"))
    local preview_pane = panes.active()
    local view = remember(preview_pane.current_view)
    test.not_equal(preview_pane, source_pane)
    test.equal(view.buffer, editor.buffer)
    test.equal(source_pane.current_view, editor)
  end)

  test.it("creates a side Preview when one exists in source history", function()
    command.perform("tabular_data:open_preview")
    local current_preview = remember(panes.active().current_view)
    panes.back()

    command.perform("tabular_data:open_preview_to_the_side")
    local side_preview = remember(panes.active().current_view)
    test.not_equal(side_preview, current_preview)
    test.equal(panes.count(), 2)
    test.equal(side_preview.buffer, editor.buffer)
  end)

  test.it("reuses a matching Preview in the source Pane", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    panes.back()
    command.perform("tabular_data:open_preview")
    test.equal(panes.active().current_view, view)
  end)

  test.it("updates after source Buffer edits", function()
    command.perform("tabular_data:open_preview_to_the_side")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    editor.buffer:insert(3, #editor.buffer.lines[3], "\nCara,25,third")
    test.ok(wait_until(function()
      return view:row_count() == 3 and view:cell_value(3, 1) == "Cara"
    end, 2))
    test.equal(view:row_count(), 3)
    test.equal(view:cell_value(3, 1), "Cara")
  end)

  test.it("updates while suspended behind its source Editor", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    panes.back()
    editor.buffer:insert(3, #editor.buffer.lines[3], "\nCara,25,third")
    test.ok(wait_until(function()
      return view:row_count() == 3 and view:cell_value(3, 1) == "Cara"
    end, 2))
    test.equal(view:cell_value(3, 1), "Cara")
  end)

  test.it("sorts and filters displayed rows without changing source data", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:cycle_sort(2)
    test.equal(view:cell_value(1, 1), "Ada")
    view:cycle_sort(2)
    test.equal(view:cell_value(1, 1), "Bob")
    view:cycle_sort(2)
    test.equal(view:cell_value(1, 1), "Ada")

    view:toggle_filter_value(1, "Bob")
    test.equal(view:row_count(), 1)
    test.equal(view:cell_value(1, 2), "40")
    test.equal(
      table.concat(editor.buffer.lines),
      "Name,Age,Note\nAda,37,first\nBob,40,second\n"
    )
  end)

  test.it("uses OR within one column and AND across columns", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:toggle_filter_value(1, "Ada")
    view:toggle_filter_value(1, "Bob")
    test.equal(view:row_count(), 2)
    view:toggle_filter_value(2, "37")
    test.equal(view:row_count(), 1)
    test.equal(view:cell_value(1, 1), "Ada")
  end)

  test.it("keeps missing values after real values in both sort directions", function()
    write_file(path, "A,B\nx\nz,1\ny,2\n")
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:cycle_sort(2)
    test.equal(view:cell_value(1, 1), "z")
    test.equal(view:cell_value(3, 1), "x")
    test.equal(view:cell_value(3, 2), false)
    view:cycle_sort(2)
    test.equal(view:cell_value(1, 1), "y")
    test.equal(view:cell_value(3, 1), "x")
  end)

  test.it("opens a Pane-scoped value filter prompt", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    local prompt = core.global_prompt_bar
    local ok, err = pcall(function()
      test.ok(view:open_filter_prompt(1))
      test.equal(prompt.pane_scope, panes.active())
      prompt:on_text_input("Bob")
      command.perform("core:submit_prompt")
      test.equal(view:row_count(), 1)
      test.equal(view:cell_value(1, 1), "Bob")
    end)
    prompt:exit(true)
    test.ok(ok, err)
  end)

  test.it("offers column and cell actions in Context Menus", function()
    local context_menu = require "core.context_menu"
    write_file(path, 'Name,Note\nAda,"first\nsecond"\nBob,x\n')
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    local ok, err = pcall(function()
      local hx, hy, _, hh = view:column_screen_rect(2)
      test.ok(view:on_mouse_pressed("right", hx + 10, hy + hh / 2, 1))
      test.ok(context_menu.is_open())
      local _, my = context_menu.rect()
      test.ok(my >= hy + hh, "The menu covers its column's header")
      test.ok(context_menu.choose("Copy Column Name"))
      test.equal(system.get_clipboard(), "Note")
      hx = view:column_screen_rect(1)
      test.ok(view:on_mouse_pressed("right", hx + 10, hy + hh / 2, 1))
      test.ok(context_menu.choose("Sort Descending"))
      test.equal(view:cell_value(1, 1), "Bob")
      test.ok(view:on_mouse_pressed("right", hx + 10, hy + hh / 2, 1))
      test.ok(context_menu.choose("Select Column"))
      test.same({ view:selection_bounds() }, { 1, 1, 2, 1 })

      local x, y, w, h = view:cell_screen_rect(2, 2)
      test.ok(view:on_mouse_pressed("right", x + w / 2, y + h / 2, 1))
      test.same({ view:selection_bounds() }, { 2, 2, 2, 2 })
      test.ok(context_menu.choose("Copy"))
      test.equal(system.get_clipboard(), "first\nsecond")
      test.ok(view:on_mouse_pressed("right", x + w / 2, y + h / 2, 1))
      test.ok(context_menu.choose("Reset Sorting and Filters"))
      test.equal(view:cell_value(1, 1), "Ada")
    end)
    context_menu.close()
    test.ok(ok, err)
  end)

  test.it("selects a dragged cell range and copies it as TSV", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }

    local x1, y1, w1, h1 = view:cell_screen_rect(1, 1)
    local x2, y2, w2, h2 = view:cell_screen_rect(2, 2)
    test.ok(view:on_mouse_pressed("left", x1 + w1 / 2, y1 + h1 / 2, 1))
    test.ok(view:on_mouse_moved(x2 + w2 / 2, y2 + h2 / 2, 0, 0))
    test.ok(view:on_mouse_released("left", x2 + w2 / 2, y2 + h2 / 2))

    test.same({ view:selection_bounds() }, { 1, 1, 2, 2 })
    test.ok(view:copy_selection())
    test.equal(system.get_clipboard(), "Ada\t37\nBob\t40")
  end)

  test.it("copies a selection with its headers, as Markdown and as a comma list", function()
    write_file(path, 'Name,Age,Note\nAda,37,a|b\n"Bo, b",,"two\nlines"\n')
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:select_cell(1, 1)
    view:select_cell(2, 3, true)
    test.ok(command.perform("tabular_data:copy_with_headers"))
    test.equal(system.get_clipboard(), 'Name\tAge\tNote\nAda\t37\ta|b\nBo, b\t\t"two\nlines"')
    command.perform("tabular_data:copy_as_markdown")
    test.equal(system.get_clipboard(),
      "| Name | Age | Note |\n|---|---|---|\n| Ada | 37 | a\\|b |\n| Bo, b |  | two<br>lines |")
    command.perform("tabular_data:copy_as_comma_list")
    -- A value with a comma, a quote or a line break is quoted, so each value stays one value.
    test.equal(system.get_clipboard(), 'Ada, "Bo, b"\n37\na|b, "two\nlines"')
    view:select_cell(1, 2)
    command.perform("tabular_data:copy_column_name")
    test.equal(system.get_clipboard(), "Age")
  end)

  test.it("moves and extends the active cell through Preview commands", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))

    test.ok(view:select_cell(1, 1))
    command.perform("tabular_data:move_right")
    test.same({ view:selection_bounds() }, { 1, 2, 1, 2 })
    command.perform("tabular_data:extend_down")
    test.same({ view:selection_bounds() }, { 1, 2, 2, 2 })
    command.perform("tabular_data:select_all")
    test.same({ view:selection_bounds() }, { 1, 1, 2, 3 })
  end)

  test.it("selects whole rows from the row header, all cells from the corner, and a row or column by command", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    local x, y, w, h = view:cell_screen_rect(1, 1)
    local header_x = x - view:source_column_width() / 2
    test.ok(view:on_mouse_pressed("left", header_x, y + h / 2, 1))
    test.same({ view:selection_bounds() }, { 1, 1, 1, 3 })
    test.ok(view:on_mouse_moved(header_x, y + h * 1.5, 0, 0))
    view:on_mouse_released("left", header_x, y + h * 1.5)
    test.same({ view:selection_bounds() }, { 1, 1, 2, 3 })
    test.ok(view:copy_selection())
    test.equal(system.get_clipboard(), "Ada\t37\tfirst\nBob\t40\tsecond")
    command.perform("tabular_data:move_down")
    test.same({ view:selection_bounds() }, { 2, 1, 2, 1 })

    test.ok(view:on_mouse_pressed("left", header_x, view:header_height() / 2, 1))
    test.same({ view:selection_bounds() }, { 1, 1, 2, 3 })

    view:select_cell(1, 2)
    command.perform("tabular_data:select_column")
    test.same({ view:selection_bounds() }, { 1, 2, 2, 2 })
    command.perform("tabular_data:select_row")
    test.same({ view:selection_bounds() }, { 1, 1, 1, 3 })
  end)

  test.it("marks a column filter while it is active, and offers one on the hovered header", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    -- The marks that each column's header draws beside its name.
    local function marks()
      local drawn, saved = {}, { renderer.draw_text, renderer.draw_rect, renderer.set_clip_rect }
      renderer.draw_text = function(font, text, x, y, color)
        drawn[#drawn + 1] = { text = text, x = x, color = color }
        return x + font:get_width(text)
      end
      renderer.draw_rect = function() end
      renderer.set_clip_rect = function() end
      local ok, err = pcall(function() view:draw_header() end)
      renderer.draw_text, renderer.draw_rect, renderer.set_clip_rect = saved[1], saved[2], saved[3]
      test.ok(ok, err)
      local result = {}
      for column = 1, 3 do
        local x, _, w = view:column_screen_rect(column)
        result[column] = {}
        for _, call in ipairs(drawn) do
          if call.x >= x and call.x < x + w and not call.text:find(view.model.headers[column], 1, true) then
            table.insert(result[column], call)
          end
        end
      end
      return result
    end
    local shown = marks()
    test.equal(#shown[1] + #shown[2] + #shown[3], 0)
    test.ok(view:toggle_filter_value(2, "37"))
    shown = marks()
    test.equal(#shown[1] + #shown[3], 0)
    test.equal(#shown[2], 1)
    test.same(shown[2][1].color, require("core.style").accent)
    local x, _, w, h = view:column_screen_rect(1)
    view:on_mouse_moved(x + w / 2, h / 2, 0, 0)
    test.equal(#marks()[1], 1)
  end)

  test.it("moves the active cell to the edges of the table", function()
    write_file(path, "A,B,C\n1,2,3\n4,5,6\n7,8,9\n")
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    view:select_cell(2, 2)
    command.perform("tabular_data:move_to_row_end")
    test.same({ view:selection_bounds() }, { 2, 3, 2, 3 })
    command.perform("tabular_data:move_to_row_start")
    test.same({ view:selection_bounds() }, { 2, 1, 2, 1 })
    command.perform("tabular_data:move_to_last_row")
    test.same({ view:selection_bounds() }, { 3, 1, 3, 1 })
    command.perform("tabular_data:move_to_first_row")
    test.same({ view:selection_bounds() }, { 1, 1, 1, 1 })
    command.perform("tabular_data:select_to_end")
    test.same({ view:selection_bounds() }, { 1, 1, 3, 3 })
    command.perform("tabular_data:move_to_start")
    test.same({ view:selection_bounds() }, { 1, 1, 1, 1 })
    command.perform("tabular_data:page_down")
    test.same({ view:selection_bounds() }, { 3, 1, 3, 1 })
    command.perform("tabular_data:select_page_up")
    test.same({ view:selection_bounds() }, { 1, 1, 3, 1 })
  end)

  test.it("draws the table after horizontal and vertical scrolling", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 10, y = 20 }
    view.size = { x = 420, y = 180 }
    view.scroll.x, view.scroll.to.x = 60, 60
    view.scroll.y, view.scroll.to.y = 10, 10
    renderer.draw_rect = function() end
    renderer.draw_rounded_rect = function() end
    local drawn = 0
    renderer.draw_text = function(font, text, x)
      drawn = drawn + 1
      return x + font:get_width(text)
    end
    renderer.set_clip_rect = function() end
    view:update()
    view:draw()
    test.ok(drawn > 0, "the scrolled table drew no text")
  end)

  test.it("resizes one column through mouse input", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    local _, _, first = view:column_screen_rect(1)
    local _, _, second = view:column_screen_rect(2)
    local x, y = view:column_divider_screen_position(1)
    test.ok(view:on_mouse_pressed("left", x, y, 1))
    view:on_mouse_moved(x + 40, y, 40, 0)
    view:on_mouse_released("left", x + 40, y)
    local _, _, resized_first = view:column_screen_rect(1)
    local _, _, resized_second = view:column_screen_rect(2)
    test.equal(resized_first, first + 40)
    test.equal(resized_second, second)
  end)

  test.it("fits columns to their names and values", function()
    local description = "a much longer description than the id"
    write_file(path, "Id,Description\n1," .. description .. "\n2,short\n")
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view.position = { x = 0, y = 0 }
    view.size = { x = 900, y = 400 }
    local _, _, id_width = view:column_screen_rect(1)
    local _, _, description_width = view:column_screen_rect(2)
    test.ok(id_width < description_width)
    test.ok(description_width >= style.code_font:get_width(description))

    local x, y = view:column_divider_screen_position(2)
    test.ok(view:on_mouse_pressed("left", x, y, 1))
    view:on_mouse_moved(x + 50, y, 50, 0)
    view:on_mouse_released("left", x + 50, y)
    x, y = view:column_divider_screen_position(2)
    test.ok(view:on_mouse_pressed("left", x, y, 2))
    view:on_mouse_released("left", x, y)
    test.equal(select(3, view:column_screen_rect(2)), description_width)

    view.column_widths[1], view.column_widths[2] = 300, 300
    view:rebuild_column_offsets()
    test.ok(command.perform("tabular_data:fit_all_columns"))
    test.equal(select(3, view:column_screen_rect(1)), id_width)
    test.equal(select(3, view:column_screen_rect(2)), description_width)
  end)

  test.it("restores its file and presentation state", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:cycle_sort(2)
    view:cycle_sort(2)
    view:toggle_filter_value(1, "Ada")
    view:toggle_filter_value(1, "Bob")
    view.position = { x = 0, y = 0 }
    view.size = { x = 700, y = 400 }
    local expected_width = select(3, view:column_screen_rect(1))
    local divider_x, divider_y = view:column_divider_screen_position(1)
    test.ok(view:on_mouse_pressed("left", divider_x, divider_y, 1))
    view:on_mouse_moved(divider_x + 20, divider_y, 20, 0)
    view:on_mouse_released("left", divider_x + 20, divider_y)
    expected_width = select(3, view:column_screen_rect(1))
    view.scroll.x, view.scroll.to.x = 12, 12
    local state = view:get_state()

    local restored = remember(test.not_nil(Preview.from_state(state)))
    test.ok(wait_ready(restored))
    test.equal(restored.buffer, view.buffer)
    test.equal(restored:row_count(), 2)
    test.equal(restored:cell_value(1, 1), "Bob")
    test.equal(restored:cell_value(2, 1), "Ada")
    test.equal(select(3, restored:column_screen_rect(1)), expected_width)
    test.equal(restored.scroll.x, 12)
  end)

  test.it("restores a filter for missing cells", function()
    write_file(path, "A,B\nx\nz,1\n")
    editor.buffer:reload()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    test.ok(wait_ready(view))
    view:toggle_filter_value(2, false)
    local restored = remember(test.not_nil(Preview.from_state(view:get_state())))
    test.ok(wait_ready(restored))
    test.equal(restored:row_count(), 1)
    test.equal(restored:cell_value(1, 1), "x")
    test.equal(restored:cell_value(1, 2), false)
  end)

  test.it("removes listeners and Buffer retention when closed", function()
    command.perform("tabular_data:open_preview")
    local view = remember(panes.active().current_view)
    local before = core.buffer_registry:reference_count(editor.buffer)
    test.ok(before >= 2)
    view:on_close()
    test.equal(core.buffer_registry:reference_count(editor.buffer), before - 1)
    test.is_nil(editor.buffer.text_change_listeners[view.listener_id])
    test.is_nil(editor.buffer.metadata_listeners[view.listener_id])
  end)
end)
