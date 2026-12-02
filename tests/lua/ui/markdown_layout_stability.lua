local core = require "core"
local command = require "core.command"
local config = require "core.config"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local markdown = require "core.markdown"
local model = require "core.markdown.model"
local wrapping = require "core.linewrapping"
local workers = require "core.worker_pool"
local test = require "core.test"

require "core.commands.text"

local function ready(instance)
  local deadline = system.get_time() + 5
  repeat
    local pool = workers.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    if instance.status == "ready" then return end
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  test.equal(instance.status, "ready", instance.reason)
end

local function prepare(view)
  view:update()
  view:with_selection_state(function()
    local first, last = view:get_visible_line_range()
    for line = first, last do view:get_line_render(line) end
  end)
end

local function settle_horizontal_extent(view)
  view:get_h_content_size()
  -- The scan runs on a worker. A loaded machine can take several seconds.
  local deadline = system.get_time() + 10
  while view:is_horizontal_extent_scan_pending() and system.get_time() < deadline do
    view:get_h_content_size()
    coroutine.yield(0.01)
  end
  test.not_ok(view:is_horizontal_extent_scan_pending(),
    "horizontal extent scan did not finish")
  view:update()
end

local function make_editor(context, buffer, width, height)
  local view = Editor(buffer)
  context.views[#context.views + 1] = view
  view.size.x, view.size.y = width, height
  view:set_wrapping_enabled(true)
  markdown.live_render.refresh_view(view)
  ready(model.peek(buffer))
  wrapping.complete_async_reconstruction(view)
  prepare(view)
  return view
end

local function fixture(name)
  local lines = {}
  for line = 1, 150 do
    lines[line] = line % 8 == 1 and "## Heading " .. line
      or string.rep("Ordinary paragraph content. ", 8)
  end
  local buffer = Buffer(name .. ".md", name .. ".md", true)
  return buffer, lines
end

local function position(view, line, col)
  return view:with_selection_state(function()
    local x, y = view:get_line_screen_position(line, col)
    return { x = x, y = y }
  end)
end

local function same_position(actual, expected, phase)
  test.ok(
    math.abs(actual.x - expected.x) < 0.01,
    string.format(
      "%s: horizontal position changed from %.2f to %.2f",
      phase, expected.x, actual.x
    )
  )
  test.ok(math.abs(actual.y - expected.y) < 0.01,
    string.format("%s: vertical position changed from %.2f to %.2f", phase, expected.y, actual.y))
end

test.describe("Markdown layout stability", function()
  test.before_each(function(context)
    context.active = core.active_view
    context.transitions = config.transitions
    context.undo_merge_timeout = config.undo_merge_timeout
    context.views = {}
    config.transitions = false
    config.undo_merge_timeout = 0
  end)

  test.after_each(function(context)
    for _, view in ipairs(context.views) do view:release_owned_features("test") end
    core.active_view = context.active
    config.transitions = context.transitions
    config.undo_merge_timeout = context.undo_merge_timeout
  end)

  test.it("keeps typed text at the blank caret after a list continuation", function(context)
    local buffer = Buffer("list-blank-caret.md", "list-blank-caret.md", true)
    buffer:insert(1, 1, " - item\n   continued\n\n\n   - next")
    local view = make_editor(context, buffer, 500, 300)
    core.set_active_view(view)
    buffer:set_selection(2, 1, 2, 4)
    local left = view:get_line_screen_position(1, 1)
    test.ok(math.abs(view:get_line_screen_position(2, 1) - left) < 0.01)
    for col = 2, 4 do
      local x = view:get_line_screen_position(2, col)
      test.ok(x > left, "each selected space must occupy part of the indent")
      left = x
    end
    buffer:set_selection(2, #buffer.lines[2])
    local item_x = view:get_line_screen_position(1, 4)
    test.ok(command.perform("core:newline"))
    local line, col = buffer:get_selection()
    local immediate_x = view:get_caret_screen_position(line, col)
    test.ok(math.abs(immediate_x - item_x) < 0.01, string.format(
      "Enter moved the caret to %.2f instead of %.2f at %d:%d", immediate_x, item_x, line, col))
    ready(model.peek(buffer))
    prepare(view)
    local margin = view:get_line_screen_position(1, 1)
    test.ok(math.abs(view:get_line_screen_position(2, 1) - margin) < 0.01,
      "the continuation starts to the right of the selectable margin")
    local blank_x = view:get_caret_screen_position(3, 1)
    test.ok(math.abs(blank_x - item_x) < 0.01,
      "Enter did not place the caret under the list text")
    test.ok(view:on_text_input("x"))
    test.equal(buffer.lines[3], "   x\n")
    test.ok(math.abs(view:get_line_screen_position(3, 4) - blank_x) < 0.01)
    ready(model.peek(buffer))
    prepare(view)
    test.ok(math.abs(view:get_line_screen_position(3, 4) - blank_x) < 0.01)
    test.ok(command.perform("core:backspace"))
    view:update()
    test.equal(buffer.lines[3], "\n")
    test.ok(math.abs(view:get_caret_screen_position(3, 1) - blank_x) < 0.01)
  end)

  for _, operation in ipairs({ "backspace", "indent", "unindent" }) do
    test.it("keeps unchanged code blocks stable while list " .. operation .. " is parsed", function(context)
      local buffer, lines = fixture("list-layout-" .. operation)
      lines[78], lines[79], lines[80] = "```sql", "select 1", "```"
      lines[83], lines[84], lines[85], lines[86] = "", "- parent", "- [ ] task", ""
      if operation == "unindent" then lines[85] = "    - [ ] task" end
      buffer:insert(1, 1, table.concat(lines, "\n"))
      local view = make_editor(context, buffer, 750, 1000)
      core.set_active_view(view)
      buffer:set_selection(85, operation == "unindent" and 11 or 7)
      prepare(view)
      local before = position(view, 84, 3)
      local delimiter_height = view:get_position_visual_row_height(78, 1)
      test.equal(command.perform("core:" .. operation), true)
      local expected_source = operation == "indent" and "    - [ ] task\n"
        or operation == "unindent" and "- [ ] task\n" or "- task\n"
      test.equal(buffer.lines[85], expected_source)
      test.equal(model.peek(buffer).status, "pending")
      same_position(position(view, 84, 3), before, "immediate")
      test.equal(view:get_position_visual_row_height(78, 1), delimiter_height)
      prepare(view)
      same_position(position(view, 84, 3), before, "pending")
      ready(model.peek(buffer))
      wrapping.complete_async_reconstruction(view)
      prepare(view)
      same_position(position(view, 84, 3), before, "published")
    end)
  end

  test.it("keeps distant wrapped content stable through parser publication in a split pane", function(context)
    local buffer, lines = fixture("split-layout")
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local editing = make_editor(context, buffer, 600, 400)
    local other = make_editor(context, buffer, 600, 400)
    local heading_height = other:get_position_visual_row_height(9, 1)
    core.set_active_view(other)
    buffer:set_selection(82, 1)
    prepare(other)
    core.set_active_view(editing)
    buffer:set_selection(10, 5)
    prepare(editing)
    prepare(other)
    editing:on_text_input("x")
    ready(model.peek(buffer))
    prepare(editing)
    prepare(other)
    local before = position(other, 82, 1)
    editing:on_text_input("\n")
    test.equal(model.peek(buffer).status, "pending")
    same_position(position(other, 83, 1), before, "split edit")
    prepare(editing)
    prepare(other)
    test.equal(other:get_position_visual_row_height(9, 1), heading_height, "heading height before publication")
    local pending = position(other, 83, 1)
    local pending_size = other:get_scrollable_size()
    ready(model.peek(buffer))
    wrapping.complete_async_reconstruction(editing)
    wrapping.complete_async_reconstruction(other)
    prepare(editing)
    prepare(other)
    test.equal(other:get_position_visual_row_height(9, 1), heading_height, "heading height after publication")
    same_position(position(other, 83, 1), pending, "split publication")
    test.equal(other:get_scrollable_size(), pending_size, "publication changed the scrollable extent")
  end)

  test.it("keeps link text and line geometry stable after an index refresh", function(context)
    local buffer, lines = fixture("local-link-refresh-layout")
    for line = #lines + 1, 1000 do
      lines[line] = string.rep("More ordinary paragraph content. ", 8)
    end
    for line = 100, 1000, 100 do
      lines[line] = "Paragraph with [[Target]] and more ordinary content."
    end
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 420, 400)
    core.set_active_view(view)
    buffer:set_selection(1, #buffer.lines[1])
    prepare(view)
    local before = position(view, 100, 1)

    view:on_text_input("x")
    local link_index = markdown.vault_index.index_for_path(buffer.abs_filename)
    link_index:notify("buffer-updated",
      { buffer = buffer, path = buffer.abs_filename, aliases_changed = true })
    ready(model.peek(buffer))
    prepare(view)
    same_position(position(view, 100, 1), before, "link refresh")
    test.equal(buffer.lines[100], "Paragraph with [[Target]] and more ordinary content.\n")
    test.not_nil(view:get_line_render(100))
  end)

  test.it("refreshes many link lines after a heading edit with one wrapped rebuild", function(context)
    local buffer, lines = fixture("heading-link-refresh-layout")
    for line = #lines + 1, 600 do
      lines[line] = string.rep("More ordinary paragraph content. ", 8)
    end
    -- Separate task lines each form one link-dependent range.
    for line = 3, 600, 3 do lines[line] = "- [ ] task " .. line .. " [[#Heading 1]]" end
    lines[302] = "- [ ] plain task"
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 420, 400)
    core.set_active_view(view)
    buffer:set_selection(1, #buffer.lines[1])
    prepare(view)
    local before = position(view, 300, 1)

    view:on_text_input("x")
    local link_plan, task_plan = view:get_line_render(300), view:get_line_render(302)
    -- An idle UI gives a slice enough time to finish this note's rebuild.
    local co_max_time = core.co_max_time
    core.co_max_time = 1
    local rebuilds = 0
    local reconstruct = wrapping.reconstruct_breaks_async
    wrapping.reconstruct_breaks_async = function(...)
      rebuilds = rebuilds + 1
      return reconstruct(...)
    end
    local link_index = markdown.vault_index.index_for_path(buffer.abs_filename)
    link_index:notify("buffer-updated",
      { buffer = buffer, path = buffer.abs_filename, subtargets_changed = true })
    wrapping.reconstruct_breaks_async = reconstruct
    core.co_max_time = co_max_time
    test.ok(rebuilds <= 1, string.format("the refresh started %d wrapped rebuilds", rebuilds))
    test.ok(view:get_line_render(300) ~= link_plan, "the heading link line kept its old plan")
    test.equal(view:get_line_render(302), task_plan, "a task line without a heading link was refreshed")
    ready(model.peek(buffer))
    wrapping.complete_async_reconstruction(view)
    prepare(view)
    same_position(position(view, 300, 1), before, "heading link refresh")
  end)

  test.it("wraps only the edited lines when typing at several carets", function(context)
    local buffer, lines = fixture("multi-caret-wrap-layout")
    for line = #lines + 1, 600 do
      lines[line] = string.rep("More ordinary paragraph content. ", 8)
    end
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 420, 400)
    core.set_active_view(view)
    buffer:set_selection(100, #buffer.lines[100])
    for line = 101, 107 do buffer:add_selection(line, #buffer.lines[line]) end
    prepare(view)

    local rebuilds = 0
    local reconstruct, reconstruct_async = wrapping.reconstruct_breaks, wrapping.reconstruct_breaks_async
    wrapping.reconstruct_breaks = function(...) rebuilds = rebuilds + 1 return reconstruct(...) end
    wrapping.reconstruct_breaks_async = function(...) rebuilds = rebuilds + 1 return reconstruct_async(...) end
    local ok, err = pcall(view.on_text_input, view, " typed at each caret")
    wrapping.reconstruct_breaks, wrapping.reconstruct_breaks_async = reconstruct, reconstruct_async
    test.ok(ok, err)
    test.equal(rebuilds, 0, "typing at 8 carets rewrapped the whole note")

    ready(model.peek(buffer))
    wrapping.complete_async_reconstruction(view)
    prepare(view)
    local typed = { position(view, 104, #buffer.lines[104]), position(view, 300, 1) }
    wrapping.reconstruct_breaks(view, view.wrapped_settings.font, view.wrapped_settings.width)
    prepare(view)
    same_position(position(view, 104, #buffer.lines[104]), typed[1], "edited line after a full rewrap")
    same_position(position(view, 300, 1), typed[2], "later line after a full rewrap")
  end)

  test.it("keeps fenced code visible after the edited Markdown parse publishes", function(context)
    local buffer, lines = fixture("local-fence-publication-layout")
    for line = #lines + 1, 600 do
      lines[line] = string.rep("More ordinary paragraph content. ", 8)
    end
    lines[10], lines[11], lines[12] = "```lua", "local value = 1", "```"
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 420, 400)
    core.set_active_view(view)
    buffer:set_selection(11, #buffer.lines[11])
    prepare(view)
    local before_tail = position(view, 500, 1)

    view:on_text_input("0")
    ready(model.peek(buffer))
    prepare(view)
    test.ok(buffer.lines[11]:find("local value = 10", 1, true))
    same_position(position(view, 500, 1), before_tail, "fenced edit")
  end)

  test.it("keeps Markdown text usable after a newline and join publish", function(context)
    local buffer, lines = fixture("local-newline-publication-layout")
    for line = #lines + 1, 600 do
      lines[line] = string.rep("More ordinary paragraph content. ", 8)
    end
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 420, 400)
    core.set_active_view(view)
    buffer:set_selection(194, 10)
    prepare(view)

    view:on_text_input("\n")
    ready(model.peek(buffer))
    prepare(view)
    test.ok(buffer.lines[194] and buffer.lines[195])
    test.not_nil(view:get_line_screen_position(194, 1))
    test.not_nil(view:get_line_screen_position(195, 1))

    buffer:set_selection(195, 1)
    test.equal(command.perform("core:backspace"), true)
    ready(model.peek(buffer))
    prepare(view)
    test.not_nil(view:get_line_screen_position(194, 1))
  end)

  for _, wrapped in ipairs({ true, false }) do
    test.it("keeps measurements across consecutive edits " .. (wrapped and "with wrapping" or "without wrapping"), function(context)
      local buffer, lines = fixture("repeated-layout-" .. tostring(wrapped))
      buffer:insert(1, 1, table.concat(lines, "\n"))
      local editing = make_editor(context, buffer, 600, 400)
      local other = make_editor(context, buffer, 420, 400)
      editing:set_wrapping_enabled(wrapped)
      other:set_wrapping_enabled(wrapped)
      core.set_active_view(other)
      buffer:set_selection(82, 1)
      prepare(other)
      core.set_active_view(editing)
      buffer:set_selection(10, 5)
      prepare(editing)
      prepare(other)
      for _ = 1, 3 do
        editing:on_text_input("\n")
        prepare(editing)
        prepare(other)
      end
      local pending = position(other, 85, 1)
      local pending_size = wrapped and other:get_scrollable_size() or nil
      ready(model.peek(buffer))
      wrapping.complete_async_reconstruction(other)
      prepare(other)
      if not wrapped then settle_horizontal_extent(other) end
      same_position(position(other, 85, 1), pending, "consecutive publication")
      if wrapped then
        test.equal(
          other:get_scrollable_size(), pending_size,
          "consecutive publication changed the wrapped scrollable extent"
        )
      end
    end)
  end

  local blocks = {
    { name = "paragraph", lines = { string.rep("**Formatted** paragraph content. ", 8), "" } },
    { name = "heading", lines = { "## Heading", "Heading body", "" } },
    { name = "list", lines = { "- parent", "    - [ ] nested task", "- next item", "" } },
    { name = "code", lines = { "```sql", "select 1", "```", "" } },
    { name = "callout", lines = { "> [!note] Note", "> Callout body", "> Another row", "" } },
    { name = "table", lines = { "| A | B |", "| --- | --- |", "| one | two |", "" } },
  }
  for _, block in ipairs(blocks) do
    test.it("keeps a distant " .. block.name .. " stable across newline, join, undo, and redo", function(context)
      local buffer, lines = fixture("matrix-layout-" .. block.name)
      lines[79] = ""
      for index, text in ipairs(block.lines) do lines[79 + index] = text end
      buffer:insert(1, 1, table.concat(lines, "\n"))
      buffer:clear_undo_redo()
      local editing = make_editor(context, buffer, 600, 400)
      local other = make_editor(context, buffer, 460, 600)
      core.set_active_view(other)
      buffer:set_selection(80, #lines[80] + 1)
      prepare(other)
      core.set_active_view(editing)
      buffer:set_selection(10, 5)
      prepare(editing)
      prepare(other)
      local expected = position(other, 80, 1)
      local operations = {
        { name = "newline", shift = 1, run = function() editing:on_text_input("\n") end },
        { name = "join", shift = 0, run = function() test.equal(command.perform("core:backspace"), true) end },
        { name = "undo", shift = 1, run = function() test.equal(command.perform("core:undo"), true) end },
        { name = "redo", shift = 0, run = function() test.equal(command.perform("core:redo"), true) end },
      }
      for _, operation in ipairs(operations) do
        operation.run()
        test.equal(#buffer.lines, 150 + operation.shift, operation.name .. " source line count")
        local line = 80 + operation.shift
        if block.name == "code" and operation.name == "newline" then
          test.equal(buffer.lines[line], "```sql\n", "the shifted code delimiter changed")
        end
        same_position(position(other, line, 1), expected, operation.name .. " immediate")
        prepare(editing)
        prepare(other)
        same_position(position(other, line, 1), expected, operation.name .. " pending")
        local pending_size = other:get_scrollable_size()
        ready(model.peek(buffer))
        wrapping.complete_async_reconstruction(other)
        prepare(other)
        same_position(position(other, line, 1), expected, operation.name .. " published")
        test.equal(other:get_scrollable_size(), pending_size, operation.name .. " changed the scrollable extent on publication")
      end
    end)
  end

  test.it("remeasures retained rows when the viewport width changes during parsing", function(context)
    local buffer = Buffer("resize-layout.md", "resize-layout.md", true)
    buffer:insert(1, 1, string.rep("Ordinary paragraph content. ", 8)
      .. "\n\n- parent\n- [ ] task\n\nFollowing paragraph.")
    local view = make_editor(context, buffer, 750, 600)
    core.set_active_view(view)
    buffer:set_selection(4, 7)
    prepare(view)
    local wide_rows = view:get_visual_row_count_for_line(1)
    test.equal(command.perform("core:backspace"), true)
    view.size.x = 350
    prepare(view)
    local narrow_rows = view:get_visual_row_count_for_line(1)
    test.ok(narrow_rows > wide_rows, "the narrower viewport reused old line breaks")
    local pending_size = view:get_scrollable_size()
    ready(model.peek(buffer))
    wrapping.complete_async_reconstruction(view)
    prepare(view)
    test.equal(view:get_visual_row_count_for_line(1), narrow_rows)
    test.equal(view:get_scrollable_size(), pending_size)
  end)

  test.it("retains offscreen heading height until new fence semantics publish", function(context)
    local buffer, lines = fixture("context-layout")
    lines[140], lines[141] = "```", "code content"
    buffer:insert(1, 1, table.concat(lines, "\n"))
    local view = make_editor(context, buffer, 600, 400)
    core.set_active_view(view)
    buffer:set_selection(1, 1)
    prepare(view)
    local code_height = view:get_position_visual_row_height(141, 1)
    local heading_height = view:get_position_visual_row_height(81, 1)
    test.ok(heading_height > code_height)
    buffer:insert(2, 1, "```\n")
    test.equal(model.peek(buffer).status, "pending")
    test.equal(view:get_position_visual_row_height(82, 1), heading_height)
    ready(model.peek(buffer))
    wrapping.complete_async_reconstruction(view)
    test.equal(view:get_position_visual_row_height(82, 1), code_height)
  end)
end)
