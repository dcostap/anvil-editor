local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local config = require "core.config"
local style = require "core.style"
local test = require "core.test"
local MessageBox = require "widget.messagebox"
local LineWrapping = require "core.linewrapping"
local Editor = require "core.editor"
local navigation_history = require "core.navigation_history"
local panes = require "core.panes"

require "plugins.intellij_find"

local function track(context, kind, value)
  context[kind] = context[kind] or {}
  table.insert(context[kind], value)
  return value
end

local function remove_buffer(buffer)
  for i = #core.buffers, 1, -1 do
    if core.buffers[i] == buffer then
      table.remove(core.buffers, i)
      buffer:on_close()
      return
    end
  end
end

local function open_editor(context, text)
  local buffer = track(context, "buffers", core.open_buffer())
  if text and text ~= "" then buffer:text_input(text) end
  local view = track(context, "views", panes.place(function() return Editor(buffer) end,
    { placement = "new", focus = true }))
  view.position.x, view.position.y = 0, 0
  view.size.x, view.size.y = 360, 180
  view.scroll.x, view.scroll.to.x = 0, 0
  view.scroll.y, view.scroll.to.y = 0, 0
  return view, buffer
end

local function selection_range(view)
  return view:with_selection_state(function()
    local line1, col1, line2, col2 = view.buffer:get_selection(true)
    return { line1, col1, line2, col2 }
  end)
end

local function assert_selection(view, line1, col1, line2, col2)
  test.same({ line1, col1, line2, col2 }, selection_range(view))
end

local function repeat_find_from(view, line, col)
  view:with_selection_state(function() view.buffer:set_selection(line, col) end)
  test.ok(command.perform("editor:repeat_find"))
  return selection_range(view)
end

local function active_find_input_for(owner_view)
  local view = core.active_view
  test.ok(view and view.local_find_input, "expected a local find input to be focused")
  test.equal(view.local_find_state and view.local_find_state.owner_view, owner_view)
  return view
end

local function type_into_active_view(text)
  core.root_panel:on_text_input(text)
end

test.describe("TextView Prompt Bar find", function()
  test.after_each(function(context)
    if context.warning then MessageBox.warning = context.warning end
    if core.active_view and core.active_view.local_find_input then
      command.perform("editor:find_close")
    end

    panes.reset_for_tests()
    for _, buffer in ipairs(context.buffers or {}) do
      if buffer:is_dirty() then buffer:clean() end
      remove_buffer(buffer)
    end
  end)

  test.it("keeps Markdown list actions available after Find installs its commands", function(context)
    local view, buffer = open_editor(context, "- task")
    buffer:set_filename("task.md", nil)
    core.intellij_find_install_shortcut_override()
    for _, binding in ipairs(keymap.get_bindings("markdown:alternate_list_item_checkbox")) do
      view:with_selection_state(function()
        buffer:apply_lines({ "- task\n" })
        buffer:set_selection(1, 3)
      end)
      test.ok(keymap.perform(binding))
      test.equal(table.concat(buffer.lines), "- [ ] task\n")
    end
  end)

  test.it("keeps line insertion available outside Find", function(context)
    local view, buffer = open_editor(context, "  alpha")
    core.intellij_find_install_shortcut_override()
    for _, binding in ipairs(keymap.get_bindings("core:newline_below")) do
      view:with_selection_state(function()
        buffer:apply_lines({ "  alpha\n" })
        buffer:set_selection(1, 4)
      end)
      test.ok(keymap.perform(binding))
      test.equal(table.concat(buffer.lines), "  alpha\n  \n")
      assert_selection(view, 2, 3, 2, 3)
    end
  end)

  test.it("confirms Replace All instead of inserting text through the editor's configured actions", function(context)
    local view, buffer = open_editor(context, "alpha")
    core.intellij_find_install_shortcut_override()
    test.ok(command.perform("editor:replace"))
    active_find_input_for(view):set_text("alpha")
    test.ok(command.perform("editor:find_toggle_replace_field"))
    active_find_input_for(view):set_text("omega")
    context.warning = MessageBox.warning
    MessageBox.warning = function(_, _, callback) callback(nil, 1) end

    for _, binding in ipairs(keymap.get_bindings("core:newline_below")) do
      view:with_selection_state(function() buffer:apply_lines({ "alpha\n" }) end)
      test.ok(keymap.perform(binding))
      test.equal(table.concat(buffer.lines), "omega\n")
      test.equal(core.active_view:get_text(), "omega")
    end
  end)

  test.it("refines incremental input from the search origin instead of preserving a global match ordinal", function(context)
    local prefix = {}
    for i = 1, 12 do prefix[#prefix + 1] = "i before\n" end
    local origin_line = #prefix + 1
    local view, buffer = open_editor(
      context,
      table.concat(prefix) .. "cursor input middle\n" .. "cursor input last\n"
    )
    view:with_selection_state(function()
      buffer:set_selection(origin_line, 1, origin_line, 1)
    end)

    test.ok(command.perform("editor:find"))
    core.root_panel:on_text_input("i")
    core.root_panel:on_text_input("n")

    assert_selection(view, origin_line, 8, origin_line, 10)
  end)

  test.it("opens on the currently selected match when the caret is at the selection end", function(context)
    local view, buffer = open_editor(context, "input first\ninput second\n")
    view:with_selection_state(function() buffer:set_selection(1, 6, 1, 1) end)

    test.ok(command.perform("editor:find"))

    assert_selection(view, 1, 1, 1, 6)
  end)

  test.it("submitting Find moves to the next match and keeps the input focused", function(context)
    local view, buffer = open_editor(context, "hit first\nhit second\n")
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(view)
    input:set_text("hit")
    assert_selection(view, 1, 1, 1, 4)

    test.ok(command.perform("editor:find_submit_or_replace"))
    assert_selection(view, 2, 1, 2, 4)
    test.equal(core.active_view, input)

    test.ok(command.perform("editor:find_submit_or_replace"))
    assert_selection(view, 1, 1, 1, 4)
    test.equal(core.active_view, input)
    test.equal(table.concat(buffer.lines), "hit first\nhit second\n\n")
  end)

  test.it("finds accent variants in unsaved text and selects the full source spelling", function(context)
    local view, buffer = open_editor(context, "café\ncafe\204\129\nCAFÉ\nniño\nnino")
    view:with_selection_state(function() buffer:set_selection(1, 1) end)
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(view)
    input:set_text("cafe")
    assert_selection(view, 1, 1, 1, 6)
    test.ok(command.perform("editor:find_field_next"))
    assert_selection(view, 2, 1, 2, 7)
    test.ok(command.perform("editor:find_field_next"))
    assert_selection(view, 3, 1, 3, 6)
    test.ok(command.perform("editor:toggle_sensitivity"))
    assert_selection(view, 1, 1, 1, 6)
    test.equal(input.local_find_state.info, "1 / 2")
    test.ok(command.perform("editor:toggle_regex"))
    input:set_text("^cafe$")
    test.equal(input.local_find_state.info, "No results")
    test.ok(command.perform("editor:toggle_regex"))
    input:set_text("nino")
    assert_selection(view, 5, 1, 5, 5)
    test.equal(input.local_find_state.info, "1 / 1")
  end)

  test.it("requires an opt-in to replace different accents", function(context)
    local view, buffer = open_editor(context, "café\ncafe\ncafe\204\129")
    view:with_selection_state(function() buffer:set_selection(1, 1) end)
    test.ok(command.perform("editor:find"))
    active_find_input_for(view):set_text("cafe")
    test.ok(command.perform("editor:replace"))
    local input = active_find_input_for(view)
    test.equal(input:get_text(), "cafe")
    assert_selection(view, 2, 1, 2, 5)
    test.ok(command.perform("editor:find_toggle_replace_field"))
    active_find_input_for(view):set_text("X")
    context.warning = MessageBox.warning
    MessageBox.warning = function(_, _, callback) callback(nil, 1) end
    test.ok(command.perform("editor:find_replace_all_confirm"))
    test.equal(table.concat(buffer.lines), "café\nX\ncafe\204\129\n")
    local toggle
    for _, option in ipairs(view:get_local_find_layout().toggles) do
      if option.key == "ignore_accents" then toggle = option; break end
    end
    test.not_nil(toggle)
    test.ok(view:on_local_find_mouse_pressed("left", toggle.x + toggle.w / 2, toggle.y + toggle.h / 2, 1))
    test.ok(command.perform("editor:find_replace_all_confirm"))
    test.equal(table.concat(buffer.lines), "X\nX\nX\n")
  end)

  test.it("preserves the position before local find when closing the search", function(context)
    local old_options = config.plugins.navigation_history
    config.plugins.navigation_history = {
      enabled = true,
      far_lines = 5,
      far_columns = 80,
      near_lines = 2,
      near_columns = 4,
    }
    navigation_history.reset()

    local lines = {}
    for i = 1, 20 do lines[i] = "xxxxx" end
    lines[20] = "NEEDLE"
    local view, buffer = open_editor(context, table.concat(lines, "\n"))
    view:with_selection_state(function() buffer:set_selection(10, 1) end)

    test.ok(command.perform("editor:find"))
    type_into_active_view("NEEDLE")
    test.ok(command.perform("editor:find_close"))

    test.equal(panes.history_length(panes.pane_for_view(view)), 3)
    test.ok(command.perform("core:navigate_back"))
    assert_selection(view, 10, 1, 10, 1)

    config.plugins.navigation_history = old_options
    navigation_history.reset()
  end)

  test.it("keeps local find focus ownership valid when opening another View", function(context)
    local view = open_editor(context, "first\n")
    view.buffer:set_filename("find-source.txt", USERDIR .. PATHSEP .. "find-source.txt")
    test.ok(command.perform("editor:find"))
    active_find_input_for(view)

    local buffer = track(context, "buffers", core.open_buffer())
    local opened = core.root_panel:open_buffer(buffer, { placement = "current" })
    test.equal(opened.buffer, buffer)
    test.ok(panes.validate())
  end)

  test.it("finds new matches after edits that do not record undo", function(context)
    local view, buffer = open_editor(context, "hit\nmiss\nhit")
    test.ok(command.perform("editor:find"))
    active_find_input_for(view):set_text("hit")
    buffer:apply_edits({
      { line1 = 2, col1 = 1, line2 = 2, col2 = 5, text = "hit" },
    }, { record_undo = false })
    view:update()
    view:with_selection_state(function() buffer:set_selection(1, 4, 1, 1) end)
    test.ok(command.perform("editor:repeat_find"))
    assert_selection(view, 2, 1, 2, 4)
  end)

  test.it("keeps Find results current through batched line changes and undo", function(context)
    local view, buffer = open_editor(context, "hit\nmiss\nhit\nmiss\nhit")
    buffer:clear_undo_redo()
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(view)
    input:set_text("hit")
    buffer:apply_edits({
      { line1 = 2, col1 = 1, line2 = 2, col2 = 5, text = "hit\nhit" },
      { line1 = 4, col1 = 1, line2 = 5, col2 = 1, text = "" },
    }, { merge_undo = false })
    view:update()
    local function expect_next(start, lines)
      local line, col = start, 4
      for _, expected in ipairs(lines) do
        local found = repeat_find_from(view, line, col)
        test.same({ expected, 1, expected, 4 }, found)
        line, col = found[1], found[4]
      end
    end
    expect_next(1, { 2, 3, 4, 5, 1 })
    buffer:undo()
    view:update()
    expect_next(1, { 3, 5, 1 })
    buffer:redo()
    view:update()
    expect_next(1, { 2, 3, 4, 5, 1 })
    buffer:apply_edits({
      { line1 = 2, col1 = 1, line2 = 2, col2 = 2, text = "H" },
      { line1 = 2, col1 = 3, line2 = 2, col2 = 4, text = "T" },
    })
    view:update()
    expect_next(1, { 2, 3, 4, 5, 1 })
  end)

  test.it("keeps each Pane's query independent after shared Buffer edits", function(context)
    local view, buffer = open_editor(context, "cat\ndog\ncat")
    test.ok(command.perform("editor:find"))
    local first = active_find_input_for(view)
    first:set_text("cat")
    local sibling = track(context, "views", panes.place(function() return Editor(buffer) end,
      { placement = "new", focus = true }))
    test.ok(command.perform("editor:find"))
    local second = active_find_input_for(sibling)
    second:set_text("dog")
    buffer:apply_edits({ { line1 = 1, col1 = 1, line2 = 1, col2 = 4, text = "dog\ncat" } })
    view:update()
    sibling:update()
    core.set_active_view(view)
    test.ok(command.perform("editor:find"))
    active_find_input_for(view)
    local found = repeat_find_from(view, 2, 4)
    test.same({ 4, 1, 4, 4 }, found)
    found = repeat_find_from(view, found[1], found[4])
    test.same({ 2, 1, 2, 4 }, found)

    core.set_active_view(sibling)
    test.ok(command.perform("editor:find"))
    active_find_input_for(sibling)
    found = repeat_find_from(sibling, 1, 4)
    test.same({ 3, 1, 3, 4 }, found)
    found = repeat_find_from(sibling, found[1], found[4])
    test.same({ 1, 1, 1, 4 }, found)
  end)

  test.it("updates regex matches and honors changed search options", function(context)
    local view, buffer = open_editor(context, "Cat1\ncat2\nnone")
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(view)
    input:set_text("cat[0-9]")
    test.ok(command.perform("editor:toggle_regex"))
    local found = repeat_find_from(view, 3, 1)
    test.same({ 1, 1, 1, 5 }, found)
    found = repeat_find_from(view, found[1], found[4])
    test.same({ 2, 1, 2, 5 }, found)
    test.ok(command.perform("editor:toggle_sensitivity"))
    found = repeat_find_from(view, 3, 1)
    test.same({ 2, 1, 2, 5 }, found)
    buffer:apply_edits({ { line1 = 3, col1 = 1, line2 = 3, col2 = 5, text = "cat3\nCat4" } })
    view:update()
    found = repeat_find_from(view, 2, 5)
    test.same({ 3, 1, 3, 5 }, found)
    input:set_text("[")
    view:with_selection_state(function() buffer:set_selection(1, 1) end)
    local invalid_start = selection_range(view)
    command.perform("editor:repeat_find")
    test.same(selection_range(view), invalid_start)
    input:set_text("missing")
    buffer:apply_edits({ { line1 = 1, col1 = 1, line2 = 1, col2 = 5, text = "missing" } })
    view:update()
    test.same(repeat_find_from(view, 1, 1), { 1, 1, 1, 8 })
  end)

  test.it("toggles regex and case matching from the find bar", function(context)
    local view = open_editor(context, "Cat1\ncat2\nnone")
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(view)
    input:set_text("cat[0-9]")

    local function click_label(label)
      local found
      local draw_text = renderer.draw_text
      renderer.draw_text = function(font, text, x, y, ...)
        if text == label then found = { x = x + font:get_width(text) / 2, y = y + font:get_height() / 2 } end
        return draw_text(font, text, x, y, ...)
      end
      view:update()
      local window = renwindow.create("find-bar-test", 400, 200)
      renderer.begin_frame(window)
      local ok, err = pcall(view.draw, view)
      renderer.end_frame()
      renderer.draw_text = draw_text
      if not ok then error(err, 0) end
      test.ok(found, "expected the find bar to show " .. label)
      test.ok(view:on_mouse_pressed("left", found.x, found.y, 1))
      view:on_mouse_released("left", found.x, found.y)
    end

    click_label(".*")
    local found = repeat_find_from(view, 3, 1)
    test.same({ 1, 1, 1, 5 }, found)
    test.same(repeat_find_from(view, found[1], found[4]), { 2, 1, 2, 5 })
    click_label("Aa")
    test.same(repeat_find_from(view, 3, 1), { 2, 1, 2, 5 })
    test.equal(core.active_view, input)
  end)

  test.it("cycles through visible prompt inputs and Pane Views in both directions", function(context)
    local view = open_editor(context, "alpha beta alpha\n")
    local sibling_buffer = track(context, "buffers", core.open_buffer())
    local sibling = panes.split(panes.pane_for_view(view), "right", {
      factory = function() return track(context, "views", Editor(sibling_buffer)) end,
      focus = false,
    })

    test.ok(command.perform("editor:replace"))
    local find = active_find_input_for(view)
    type_into_active_view("alpha")
    test.ok(command.perform("editor:find_toggle_replace_field"))
    local replace = active_find_input_for(view)
    for _, cycle in ipairs { "pane:focus_local_next", "pane:focus_local_previous" } do
      local visited = {}
      for _ = 1, 4 do
        test.ok(command.perform(cycle))
        visited[core.active_view] = true
      end
      test.ok(visited[view] and visited[find] and visited[replace] and visited[sibling.current_view],
        "cycle must include both inputs and both Pane Views")
      test.equal(core.active_view, replace)
      test.ok(command.perform("editor:find_toggle_replace_field"), "returning must activate input commands")
      test.equal(core.active_view, find)
      test.ok(command.perform("editor:find_toggle_replace_field"))
    end
    test.ok(command.perform("editor:find_close"))
    for _ = 1, 4 do
      test.ok(command.perform("pane:focus_local_next"))
      test.ok(core.active_view == view or core.active_view == sibling.current_view,
        "hidden prompts must not receive focus")
    end
  end)

  test.it("includes a Diff Side's visible prompt in the compound View focus cycle", function(context)
    local diffview = require "plugins.diffview"
    local diff = diffview.string_to_string("alpha", "beta", "Left", "Right", true)
    track(context, "buffers", diff.buffer_view_a.buffer)
    track(context, "buffers", diff.buffer_view_b.buffer)
    panes.place(function() return diff end, { placement = "new", focus = true })
    test.ok(diff:focus_surface_target(diff.buffer_view_a))
    test.ok(command.perform("editor:find"))
    local input = active_find_input_for(diff.buffer_view_a)
    type_into_active_view("alpha")
    local visited = {}
    for _ = 1, 3 do
      test.ok(command.perform("pane:focus_local_next"))
      visited[core.active_view] = true
    end
    test.ok(visited[input] and visited[diff.buffer_view_a] and visited[diff.buffer_view_b],
      "cycle must include the prompt and both Diff Sides")
    test.equal(core.active_view, input)
    core.set_active_view(diff.buffer_view_a)
    test.equal(core.active_view, diff.buffer_view_a)
    test.ok(command.perform("editor:find_close"))
  end)

  test.it("find navigation treats matches near the bottom edge as not already visible", function(context)
    local lines = {}
    for i = 1, 30 do lines[i] = "line " .. i end
    lines[1] = "NEEDLE first"
    lines[12] = "NEEDLE bottom edge"
    local view, buffer = open_editor(context, table.concat(lines, "\n"))
    view:with_selection_state(function() buffer:set_selection(1, 1, 1, 1) end)

    test.ok(command.perform("editor:find"))
    type_into_active_view("NEEDLE")
    assert_selection(view, 1, 1, 1, 7)

    local lh = view:get_line_height()
    local target_line = 12
    local start_scroll = math.max(0, (target_line - 1) * lh + style.padding.y - view.size.y)
    view.scroll.y, view.scroll.to.y = start_scroll, start_scroll
    local _, maxline = view:get_visible_line_range()
    test.equal(maxline, target_line)

    test.ok(command.perform("editor:repeat_find"))

    assert_selection(view, target_line, 1, target_line, 7)
    test.ok(view.scroll.to.y > start_scroll, "expected bottom-edge match navigation to scroll with context")
  end)

  test.it("replace all batches local find matches into one text change", function(context)
    local view, buffer = open_editor(context, "alpha beta alpha\nalpha\n")
    local changes = 0
    function buffer:on_text_change()
      changes = changes + 1
    end

    test.ok(command.perform("editor:replace"))
    active_find_input_for(view)
    type_into_active_view("alpha")
    test.ok(command.perform("editor:find_toggle_replace_field"))
    active_find_input_for(view)
    type_into_active_view("omega")

    local warning = MessageBox.warning
    MessageBox.warning = function(title, message, callback)
      callback(nil, 1)
    end
    test.ok(command.perform("editor:find_replace_all_confirm"))
    MessageBox.warning = warning

    test.equal(table.concat(buffer.lines), "omega beta omega\nomega\n\n")
    test.equal(changes, 1)
  end)

  test.it("does not draw competing highlights over local find matches", function(context)
    local view = open_editor(context, "pl pl\n")
    test.ok(command.perform("editor:find"))
    type_into_active_view("pl")

    local selection_highlights = 0
    local current_line_highlights = 0
    local old_draw_rect = renderer.draw_rect
    local old_draw_text = renderer.draw_text
    local old_draw_text_known_bounds = renderer.draw_text_known_bounds
    renderer.draw_rect = function(x, y, w, h, color)
      if color == style.selectionhighlight then
        selection_highlights = selection_highlights + 1
      elseif color == style.line_highlight then
        current_line_highlights = current_line_highlights + 1
      end
    end
    renderer.draw_text = function(font, text, x)
      return x + font:get_width(text)
    end
    renderer.draw_text_known_bounds = function(_, _, x, _, _, _, w)
      return x + w
    end
    local ok, err = pcall(view.draw_line_body, view, 1, 0, 0)
    renderer.draw_rect = old_draw_rect
    renderer.draw_text = old_draw_text
    renderer.draw_text_known_bounds = old_draw_text_known_bounds
    if not ok then error(err, 0) end

    test.equal(selection_highlights, 0)
    test.equal(current_line_highlights, 0)
  end)

  test.it("shows all search locations in the scrollbar and keeps the selected match on top", function(context)
    local lines = { "NEEDLE NEEDLE" }
    for i = 2, 80 do lines[i] = "plain" end
    lines[70] = "NEEDLE"
    local view = open_editor(context, table.concat(lines, "\n"))
    view:with_selection_state(function() view.buffer:set_selection(1, 1) end)
    test.ok(command.perform("editor:find"))
    type_into_active_view("NEEDLE")
    view:sync_scrollbar_geometry()

    local function markers()
      local rects = {}
      local draw_rect = renderer.draw_rect
      local draw_rounded_rect = renderer.draw_rounded_rect
      renderer.draw_rounded_rect = function() end
      renderer.draw_rect = function(x, y, w, h, color)
        if color == style.search_overview or color == style.search_overview_secondary then
          rects[#rects + 1] = { x = x, y = y, w = w, h = h, selected = color == style.search_overview }
        end
      end
      local ok, err = pcall(view.draw_scrollbar, view)
      renderer.draw_rect = draw_rect
      renderer.draw_rounded_rect = draw_rounded_rect
      if not ok then error(err, 0) end
      return rects
    end

    local sx, sy, sw, sh = view.v_scrollbar:get_track_rect()
    local rects = markers()
    test.ok(#rects >= 2, "expected search markers, including an off-screen match")
    local first, last
    for _, rect in ipairs(rects) do
      test.equal(rect.x, sx)
      test.equal(rect.w, sw)
      test.ok(rect.h > 0 and rect.y >= sy and rect.y + rect.h <= sy + sh)
      first = math.min(first or rect.y, rect.y)
      last = math.max(last or rect.y, rect.y)
    end
    test.ok(last > first, "expected separate whole-file locations")
    test.ok(rects[#rects].selected, "selected marker must cover overlapping matches")
    test.equal(rects[#rects].y, first)

    core.set_active_view(view)
    test.equal(core.active_view, view)
    test.same(markers(), rects, "leaving search input must retain the markers")

    test.ok(command.perform("editor:repeat_find"))
    test.ok(command.perform("editor:repeat_find"))
    rects = markers()
    test.ok(rects[#rects].selected)
    test.equal(rects[#rects].y, last)

    type_into_active_view("removed")
    view:update()
    test.ok(view.buffer.lines[70]:find("removed", 1, true), "typing must edit the buffer")
    rects = markers()
    test.ok(#rects > 0, "remaining matches must stay visible after an edit")
    for _, rect in ipairs(rects) do
      test.equal(rect.y, first, "the removed match must leave no marker")
    end

    test.ok(command.perform("editor:find_close"))
    test.equal(#markers(), 0)
  end)

  test.it("splits find highlights across Wrapped Visual Rows", function(context)
    local view = open_editor(context, "xxxxxxNEEDLE")
    local wrapping = config.plugins.linewrapping
    local previous = {
      mode = wrapping.mode,
      width_override = wrapping.width_override,
      indent = wrapping.indent,
      wrapping_indent = wrapping.wrapping_indent,
      require_tokenization = wrapping.require_tokenization,
    }
    wrapping.mode = "letter"
    wrapping.width_override = view:get_font():get_width("xxxxxxxx")
    wrapping.indent = false
    wrapping.wrapping_indent = 0
    wrapping.require_tokenization = false
    view:set_wrapping_enabled(true)
    LineWrapping.update_textview_breaks(view)

    local rects = {}
    local old_draw_rect = renderer.draw_rect
    renderer.draw_rect = function(x, y, w, h, color)
      if color == style.search_selection_secondary then
        rects[#rects + 1] = { x = x, y = y, w = w, h = h }
      end
    end
    local ok, err = pcall(view.draw_search_match_background, view, 1, 7, 13, false)
    renderer.draw_rect = old_draw_rect
    wrapping.mode = previous.mode
    wrapping.width_override = previous.width_override
    wrapping.indent = previous.indent
    wrapping.wrapping_indent = previous.wrapping_indent
    wrapping.require_tokenization = previous.require_tokenization
    if not ok then error(err, 0) end

    test.equal(#rects, 2)
    test.ok(rects[2].y > rects[1].y)
  end)
end)
