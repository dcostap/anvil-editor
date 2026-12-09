local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local keymap = require "core.keymap"
local markdown = require "core.markdown"
local test = require "core.test"
local worker_pool = require "core.worker_pool"
local blocking_calls = require "core.blocking_calls"

local fuzzy_searcher = require "plugins.fuzzy_searcher"
local Buffer = require "core.buffer"
local TextView = require "core.textview"
local panes = require "core.panes"
local file_context = require "core.file_context"
local View = require "core.view"

local function temp_file_path(name)
  local base = system.absolute_path(".")
  return base .. PATHSEP .. name
end

local function write_file(path, text)
  local fp = assert(io.open(path, "wb"))
  fp:write(text)
  fp:close()
end

local function remove_file(path)
  pcall(os.remove, path)
end

local function close_file_views_and_buffers(path)
  for _, pane in ipairs(panes.ordered()) do
    for _, view in ipairs(panes.views(pane)) do
      local view_path = view.path or (view.buffer and view.buffer.abs_filename)
      if view_path == path then
        if view:extends(TextView) and view.buffer:is_dirty() then view.buffer:clean() end
        panes.close_view(pane, { view = view, force = true })
        break
      end
    end
  end
  for i = #core.buffers, 1, -1 do
    local buffer = core.buffers[i]
    if buffer.abs_filename == path then
      if buffer:is_dirty() then buffer:clean() end
      table.remove(core.buffers, i)
      buffer:on_close()
    end
  end
end

local function selection_state(view)
  return view:get_selection_state().selections
end

local function visible_text_right(view)
  local _, _, scroll_w = view.v_scrollbar:get_track_rect()
  return view.scroll.x + math.max(0, view.size.x - scroll_w)
end

local function range_x(view, line, col1, col2)
  local gw = view:get_gutter_width()
  local x1 = view:get_col_x_offset(line, col1) + gw
  local x2 = view:get_col_x_offset(line, col2) + gw
  return math.min(x1, x2), math.max(x1, x2)
end

local function wait_for_markdown(view)
  local model = test.not_nil(markdown.model.peek(view.buffer))
  local deadline = system.get_time() + 30
  while model.status ~= "ready" and system.get_time() < deadline do
    local pool = worker_pool.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    if model.status ~= "ready" then coroutine.yield(0.01) end
  end
  test.equal(model.status, "ready", model.reason)
  view:reconcile_visible_line_layout()
end

local load_preview = dofile("tests/fixtures/fuzzy_preview.lua")

local function visible_render_text(view, line)
  local rendered = test.not_nil(view:get_line_render(line))
  local text = {}
  for _, fragment in ipairs(view:iter_line_render_fragments(rendered)) do
    if not fragment.hidden then text[#text + 1] = fragment.text or "" end
  end
  return table.concat(text)
end

local function drawn_line_text(view, line)
  local x, y = view:get_line_screen_position(line)
  local drawn, old_draw_text = {}, renderer.draw_text
  renderer.draw_text = function(font, text, ...)
    drawn[#drawn + 1] = text
    return old_draw_text(font, text, ...)
  end
  local ok, err = pcall(function()
    renderer.begin_frame(core.window)
    view:draw_line_text(line, x, y)
    renderer.end_frame()
  end)
  renderer.draw_text = old_draw_text
  if not ok then error(err, 0) end
  return table.concat(drawn)
end

local function press_command_binding(name)
  local bindings = keymap.get_bindings(name)
  test.ok(bindings and bindings[1], "expected command to have an input binding: " .. name)

  local modifiers = {
    ctrl = true, shift = true, alt = true, altgr = true,
    super = true, cmd = true, option = true,
  }
  local previous = {}
  for modifier in pairs(modifiers) do
    previous[modifier] = keymap.modkeys[modifier]
    keymap.modkeys[modifier] = false
  end

  local key
  for part in bindings[1]:gmatch("[^+]+") do
    if modifiers[part] then
      keymap.modkeys[part] = true
    else
      key = part
    end
  end

  local ok, result = pcall(core.on_event, "keypressed",
    assert(key, "expected a bound non-modifier key"), keymap.modkeys)
  for modifier in pairs(modifiers) do keymap.modkeys[modifier] = previous[modifier] end
  if not ok then error(result, 0) end
  return result
end

test.describe("Fuzzy Searcher preview", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    context.source_pane = panes.create { factory = function() return View() end }
    context.linewrapping_enable_by_default = config.plugins.linewrapping.enable_by_default
    context.fuzzy_searcher_markdown_preview = config.fuzzy_searcher_markdown_preview
  end)

  test.after_each(function(context)
    blocking_calls.stop()
    config.plugins.linewrapping.enable_by_default = context.linewrapping_enable_by_default
    config.fuzzy_searcher_markdown_preview = context.fuzzy_searcher_markdown_preview
    if context.original_buffer_load_async then
      Buffer.load_async = context.original_buffer_load_async
    end
    if context.open_project_in_same_window then
      core.open_project_in_same_window = context.open_project_in_same_window
    end
    if context.open_project_in_new_window then
      core.open_project_in_new_window = context.open_project_in_new_window
    end
    local active_preview_buffer = core.fuzzy_searcher_active_view
      and core.fuzzy_searcher_active_view.preview_view
      and core.fuzzy_searcher_active_view.preview_view.buffer
    if core.fuzzy_searcher_active_view then
      core.fuzzy_searcher_active_view:close()
    end
    if context.stale_preview_buffer and context.stale_preview_buffer ~= active_preview_buffer then
      context.stale_preview_buffer:on_close()
    end
    panes.reset_for_tests()
    for _, buffer in ipairs(context.buffers or {}) do buffer:on_close() end
    for _, path in ipairs(context.files or {}) do
      close_file_views_and_buffers(path)
      remove_file(path)
    end
  end)

  test.it("selects a single contiguous content match when accepting a grep result", function(context)
    local path = temp_file_path("fuzzy-confirm-select-match-test.txt")
    context.files = { path }
    write_file(path, "alpha NEEDLE omega\n")

    fuzzy_searcher.open("#")
    local picker = core.fuzzy_searcher_active_view
    picker.results = {
      {
        kind = "grep",
        file = path,
        line = 1,
        col = 7,
        grep_query = "NEEDLE",
        exact = true,
        content_selection_span = { 7, 12 },
        content_match_start = 7,
        text = "alpha NEEDLE omega",
      }
    }
    picker.selected = 1

    picker:confirm(false)

    local view = core.active_view
    test.ok(view and view.buffer and view.buffer.abs_filename == path, "expected accepted grep result to open its file")
    test.same(selection_state(view), { 1, 7, 1, 13 })
  end)

  test.it("uses a vertical full-width preview layout for deep code search modes", function(context)
    fuzzy_searcher.open("#")
    local picker = core.fuzzy_searcher_active_view
    local metrics = picker:list_metrics()
    local px, py, pw, ph = picker:preview_bounds()

    test.ok(metrics.vertical_preview, "expected grep search to use vertical preview layout")
    test.equal(metrics.list_w, metrics.w)
    test.ok(py > metrics.top, "expected preview below the results list")
    test.ok(px >= metrics.x, "expected preview to stay inside the picker")
    test.ok(pw > 0, "expected a visible preview pane")
    test.ok(ph > 0)
  end)

  test.it("uses a vertical preview layout for narrow file searches", function(context)
    fuzzy_searcher.open("")
    local picker = core.fuzzy_searcher_active_view
    local narrow_width = math.max(1, (fuzzy_searcher.min_width or 1200 * SCALE) / 2)
    picker:set_size(narrow_width, picker.size.y)

    local metrics = picker:list_metrics()
    local px, py, pw, ph = picker:preview_bounds()
    test.ok(metrics.vertical_preview, "expected narrow file search to use vertical preview layout")
    test.equal(metrics.list_w, metrics.w)
    test.ok(py > metrics.top, "expected preview below the narrow results list")
    test.ok(px >= metrics.x, "expected preview to stay inside the picker")
    test.ok(pw > 0, "expected a visible preview pane")
    test.ok(ph > 0)
  end)

  test.it("keeps its margins after the display scale drops", function()
    local scale = require "plugins.scale"
    local root_panel, backdrop_rect = core.root_panel, core.root_panel.backdrop_rect
    local start_scale = scale.get()
    local ok, err = pcall(function()
      -- An RDP session starts Anvil at a high scale; the local display then reports a lower one.
      scale.set(start_scale / 2.25)
      local w, h = 1600 * SCALE, 900 * SCALE
      root_panel.backdrop_rect = function() return 0, 0, w, h end
      fuzzy_searcher.open("")
      local picker = core.fuzzy_searcher_active_view
      picker:layout()
      test.ok(picker.size.x < w * 0.95, "expected side margins, got the full window width")
      test.ok(picker.size.y < h * 0.95, "expected top and bottom margins, got the full window height")
    end)
    root_panel.backdrop_rect = backdrop_rect
    scale.set(start_scale)
    test.ok(ok, err)
  end)

  test.it("keeps the picker focused after opening an Editor in a new Pane Group", function(context)
    local path = temp_file_path("fuzzy-confirm-side-focus-test.txt")
    context.files = { path }
    write_file(path, "side target\n")

    fuzzy_searcher.open("")
    local picker = core.fuzzy_searcher_active_view
    picker.results = {
      {
        kind = "file",
        file = path,
        text = path,
      }
    }
    picker.selected = 1

    test.ok(command.perform("core:activate_point_of_interest_alternate"))

    local view = panes.active().current_view
    test.ok(view and view.buffer and view.buffer.abs_filename == path, "expected file in the new Pane Group")
    test.not_equal(panes.pane_for_view(view), context.source_pane)
    test.not_equal(panes.pane_for_view(view).group, context.source_pane.group)
    test.equal(panes.count(), 2)
    test.ok(file_context.is_editor_view(view), "expected accepted file to open as an Editor")
    test.equal(core.fuzzy_searcher_active_view, picker)
    test.equal(core.active_view, picker.input.textview)
  end)

  test.it("routes Point of Interest Activation through modal picker input", function(context)
    local project = temp_file_path("fuzzy-project-activation-test")
    local opened
    context.open_project_in_same_window = core.open_project_in_same_window
    core.open_project_in_same_window = function(path) opened = path end

    fuzzy_searcher.open_static_results("Projects", {
      { kind = "project", label = project, project = project },
    })

    test.ok(press_command_binding("core:activate_point_of_interest"), "expected activation input to be handled")
    core.nag_view:change_hovered(2)
    test.ok(command.perform("core:select_dialog_entry"))
    local deadline = system.get_time() + 5
    while not opened and system.get_time() < deadline do coroutine.yield(0.02) end
    test.equal(opened, project)
    test.is_nil(core.fuzzy_searcher_active_view, "expected activation to close the picker")
  end)

  test.it("routes alternate Point of Interest Activation through modal picker input", function(context)
    local project = temp_file_path("fuzzy-project-alternate-activation-test")
    local opened
    context.open_project_in_new_window = core.open_project_in_new_window
    core.open_project_in_new_window = function(path) opened = path end

    fuzzy_searcher.open_static_results("Projects", {
      { kind = "project", label = project, project = project },
    })

    test.ok(press_command_binding("core:activate_point_of_interest_alternate"), "expected alternate activation input to be handled")
    core.nag_view:change_hovered(3)
    test.ok(command.perform("core:select_dialog_entry"))
    local deadline = system.get_time() + 5
    while not opened and system.get_time() < deadline do coroutine.yield(0.02) end
    test.equal(opened, project)
    test.not_nil(core.fuzzy_searcher_active_view, "expected alternate activation to keep the picker open")
  end)

  test.it("moves to the leftmost fuzzy chunk without selecting separated chunks", function(context)
    local path = temp_file_path("fuzzy-confirm-separated-chunks-test.txt")
    context.files = { path }
    write_file(path, "alpha beta\n")

    fuzzy_searcher.open("#")
    local picker = core.fuzzy_searcher_active_view
    picker.results = {
      {
        kind = "grep",
        file = path,
        line = 1,
        col = 7,
        grep_query = "ab",
        exact = false,
        content_spans = { { 1, 1 }, { 7, 7 } },
        content_match_start = 1,
        text = "alpha beta",
      }
    }
    picker.selected = 1

    test.ok(command.perform("core:activate_point_of_interest"))

    local view = core.active_view
    test.ok(view and view.buffer and view.buffer.abs_filename == path, "expected accepted grep result to open its file")
    test.same(selection_state(view), { 1, 1, 1, 1 })
  end)

  test.it("returns from a file selection before its preview file is read", function(context)
    local path = temp_file_path("fuzzy-preview-async-test.txt")
    context.files = { path }
    write_file(path, "loaded later\n")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = path, text = path },
    })
    local picker = core.fuzzy_searcher_active_view

    -- A busy disk or a virus scan can make any file call take seconds.
    blocking_calls.start()
    local shown = picker:update_preview_view()
    local calls = blocking_calls.callers()
    blocking_calls.stop()
    test.is_nil(shown, "the selection waited for the file read")
    test.same(calls, {}, "the selection must not call the disk on the UI thread")
    test.is_nil(picker.preview_blocked)
    local preview = test.not_nil(load_preview(picker))
    test.equal(table.concat(preview.buffer.lines), "loaded later\n")
  end)

  test.it("probes selected files on a worker and names why one has no text preview", function(context)
    local binary = temp_file_path("fuzzy-preview-probe-binary-test.dat")
    local large = temp_file_path("fuzzy-preview-probe-large-test.txt")
    local missing = temp_file_path("fuzzy-preview-probe-missing-test.txt")
    context.files = { binary, large }
    write_file(binary, "text\0binary")
    -- Larger than the 2 MB text preview limit.
    write_file(large, string.rep("x\n", 1024 * 1024 + 1))

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = binary, text = binary },
      { kind = "file", file = large, text = large },
      { kind = "file", file = missing, text = missing },
    })
    local picker = core.fuzzy_searcher_active_view
    local reasons = {}
    blocking_calls.start()
    for index = 1, 3 do
      picker.selected = index
      test.is_nil(load_preview(picker))
      reasons[index] = picker.preview_blocked and picker.preview_blocked.reason
    end
    -- Other editor parts run while the test waits. Only the preview's calls count.
    local calls = {}
    for _, caller in ipairs(blocking_calls.callers()) do
      if caller.stack:find("fuzzy_searcher", 1, true) then
        calls[#calls + 1] = caller.name .. " at " .. caller.stack
      end
    end
    blocking_calls.stop()

    test.same(reasons, { "Binary file", "Large file (2.0 MB)", "Cannot open file" })
    test.same(calls, {}, "the preview must not call the disk on the UI thread:\n" .. table.concat(calls, "\n"))
  end)

  test.it("shows the selected file when an earlier preview load finishes late", function(context)
    local first = temp_file_path("fuzzy-preview-late-first-test.txt")
    local second = temp_file_path("fuzzy-preview-late-second-test.txt")
    context.files = { first, second }
    write_file(first, "first\n")
    write_file(second, "second\n")

    local pending = {}
    context.original_buffer_load_async = Buffer.load_async
    Buffer.load_async = function(buffer, path, on_finish)
      pending[#pending + 1] = { buffer = buffer, path = path, on_finish = on_finish }
    end

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = first, text = first },
      { kind = "file", file = second, text = second },
    })
    local picker = core.fuzzy_searcher_active_view
    -- A worker first probes the file. The read starts in a later update.
    local function update_until_reads(count)
      local deadline = system.get_time() + 10
      picker:update()
      while #pending < count and system.get_time() < deadline do
        coroutine.yield(0.001)
        picker:update()
      end
    end
    update_until_reads(1)
    test.equal(#pending, 1, "expected the first preview read to start")
    picker.selected = 2
    update_until_reads(2)
    test.equal(#pending, 2, "expected selection to start the second preview read")

    pending[1].buffer:replace_snapshot("first\n")
    pending[1].on_finish(true, nil, { total_ms = 0 })
    context.stale_preview_buffer = pending[1].buffer
    test.is_nil(picker.preview_view, "the late first read must not replace the selected preview")

    pending[2].buffer:replace_snapshot("second\n")
    pending[2].on_finish(true, nil, { total_ms = 0 })
    local preview = test.not_nil(picker.preview_view)
    picker:update()
    preview:update()
    test.ok(drawn_line_text(preview, 1):find("second", 1, true),
      "the visible preview must match the selected file")
  end)

  test.it("does not offer to restore a save backup for a previewed file", function(context)
    local path = temp_file_path("fuzzy-preview-backup-test.txt")
    local backup = temp_file_path(".fuzzy-preview-backup-test.txt.1.1.anvil-bak")
    context.files = { path, backup }
    write_file(path, "current\n")
    write_file(backup, "older\n")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = path, text = path },
    })
    local preview = test.not_nil(load_preview(core.fuzzy_searcher_active_view))

    test.equal(table.concat(preview.buffer.lines), "current\n")
    test.not_equal(core.nag_view:get_title(), "Save Backup Found")
  end)

  test.it("keeps Markdown previews raw, read-only, and unwrapped when Live Preview is disabled", function(context)
    config.fuzzy_searcher_markdown_preview = false
    local path = temp_file_path("fuzzy-preview-markdown-raw-test.md")
    context.files = { path }
    write_file(path, "# Preview heading\n\nPlain **strong** text.\n")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = path, text = path },
    })
    local picker = core.fuzzy_searcher_active_view
    local preview = test.not_nil(load_preview(picker))

    test.ok(not markdown.live_render.is_live_mode(preview),
      "expected raw Markdown preview text")
    test.equal(preview:is_wrapping_enabled(), false)
    local original_text = table.concat(preview.buffer.lines)
    preview:on_text_input("changed ")
    test.equal(table.concat(preview.buffer.lines), original_text,
      "preview input must not edit the source Buffer")
  end)

  test.it("presents Markdown files with the same live formatting as Editors", function(context)
    config.fuzzy_searcher_markdown_preview = true
    local path = temp_file_path("fuzzy-preview-markdown-live-test.md")
    context.files = { path }
    write_file(path, "# Preview heading\n\nPlain **strong** text.\n")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = path, text = path },
    })
    local picker = core.fuzzy_searcher_active_view

    local preview = test.not_nil(load_preview(picker))

    test.ok(markdown.live_render.is_live_mode(preview),
      "expected Markdown Live Preview formatting")
    test.ok(preview:is_wrapping_enabled(),
      "expected Markdown preview prose to wrap")
    wait_for_markdown(preview)
    test.equal(visible_render_text(preview, 1), "Preview heading")

    blocking_calls.start()
    picker:clear_preview_view()
    local calls = blocking_calls.callers()
    blocking_calls.stop()
    test.same(calls, {}, "closing a read-only preview must not access the disk")
  end)

  test.it("reveals matched Markdown syntax in a formatted preview", function(context)
    config.fuzzy_searcher_markdown_preview = true
    local path = temp_file_path("fuzzy-preview-markdown-match-test.md")
    context.files = { path }
    write_file(path, "# Matched heading\n")

    fuzzy_searcher.open_static_results("Files", { {
      kind = "grep", file = path, line = 1, grep_query = "#",
      exact = true, content_spans = { { 1, 1 } }, text = "# Matched heading",
    } })
    local picker = core.fuzzy_searcher_active_view
    local preview = test.not_nil(load_preview(picker))
    wait_for_markdown(preview)

    test.equal(visible_render_text(preview, 1), "# Matched heading")
    test.not_nil(next(preview.buffer.search_selections))
  end)

  test.it("keeps Markdown block context when jumping to distant preview results", function(context)
    config.fuzzy_searcher_markdown_preview = true
    local path = temp_file_path("fuzzy-preview-distant-block-test.md")
    context.files = { path }
    write_file(path, "# Near\n\n" .. string.rep("Plain text\n", 600)
      .. "```text\n# Not a heading\n```\n\n# Far\n")
    fuzzy_searcher.open_static_results("Matches", {
      { kind = "file", file = path, line = 604, text = "Not a heading" },
      { kind = "file", file = path, line = 607, text = "Far" },
      { kind = "file", file = path, line = 1, text = "Near" },
    })
    local picker = core.fuzzy_searcher_active_view
    for index, expected in ipairs({ "# Not a heading", "Far", "Near" }) do
      picker.selected = index
      local preview = test.not_nil(load_preview(picker))
      wait_for_markdown(preview)
      local target = picker:selected_result().line
      local first, last = preview:get_visible_line_range()
      test.ok(target >= first and target <= last, "the selected result must remain visible")
      test.equal(visible_render_text(preview, target), expected)
    end
  end)

  test.it("keeps extreme lines out of automatic previews and preserves search results", function(context)
    local path = temp_file_path("fuzzy-preview-minified-test.js")
    local normal = temp_file_path("fuzzy-preview-normal-test.txt")
    context.files = { path, normal }
    write_file(path, "header\n" .. string.rep("x", 1024 * 1024) .. "_lg\n")
    write_file(normal, "_lg\n")
    fuzzy_searcher.open("#")
    local picker = core.fuzzy_searcher_active_view
    local result = { kind = "grep", file = path, line = 2,
      grep_query = "_lg", exact = true, text = "_lg" }
    picker.results = { result, { kind = "grep", file = normal, line = 1,
      grep_query = "_lg", exact = true, text = "_lg" } }
    picker.selected = 1

    test.equal(load_preview(picker), nil)
    test.ok(picker.preview_blocked and picker.preview_blocked.reason)
    test.equal(picker:selected_result(), result)
    result.grep_query = "_l"
    test.equal(picker:update_preview_view(), nil)

    picker.selected = 2
    test.ok(load_preview(picker), "normal results must still show a preview")
    test.equal(picker.preview_blocked, nil)
  end)

  test.it("updates the selected file preview before drawing", function(context)
    local first = temp_file_path("fuzzy-preview-update-first-test.txt")
    local second = temp_file_path("fuzzy-preview-update-second-test.txt")
    context.files = { first, second }
    write_file(first, "first preview\n")
    write_file(second, "CURRENT_PREVIEW_SENTINEL\n")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = first, text = first },
      { kind = "file", file = second, text = second },
    })
    local picker = core.fuzzy_searcher_active_view
    picker.selected = 1

    picker:update()
    test.ok(load_preview(picker))
    picker.selected = 2
    picker:update()

    local preview = test.not_nil(load_preview(picker))
    preview:update()
    test.ok(drawn_line_text(preview, 1):find("CURRENT_PREVIEW_SENTINEL", 1, true),
      "the selected file's content must appear in the next draw")
  end)

  test.it("does not reopen an unchanged selected file while its preview remains loaded", function(context)
    local text_path = temp_file_path("fuzzy-preview-reuse-text-test.txt")
    local binary_path = temp_file_path("fuzzy-preview-reuse-binary-test.dat")
    context.files = { text_path, binary_path }
    write_file(text_path, "preview only\n")
    write_file(binary_path, "binary\0data")

    fuzzy_searcher.open_static_results("Files", {
      { kind = "file", file = text_path, text = text_path },
      { kind = "file", file = binary_path, text = binary_path },
    })
    local picker = core.fuzzy_searcher_active_view
    for selected, path in ipairs({ text_path, binary_path }) do
      picker.selected = selected
      load_preview(picker)
      local opens, open = 0, io.open
      io.open = function(name, ...)
        if name == path then opens = opens + 1 end
        return open(name, ...)
      end
      local ok, err = pcall(function()
        for _ = 1, 5 do picker:update_preview_view() end
      end)
      io.open = open
      test.ok(ok, err)
      test.equal(opens, 0, path)
    end
    test.ok(picker.preview_blocked, "expected the binary file preview to stay blocked")
  end)

  test.it("horizontally reveals off-screen content matches in the TextView preview", function(context)
    config.plugins.linewrapping.enable_by_default = false

    local prefix = string.rep("x", 120)
    local query = "NEEDLE"
    local path = temp_file_path("fuzzy-preview-long-line-test.txt")
    context.files = { path }
    write_file(path, prefix .. query .. "\n")

    fuzzy_searcher.open("#")
    local picker = core.fuzzy_searcher_active_view
    picker:layout()
    local col1 = #prefix + 1
    local col2 = col1 + #query
    picker.results = {
      {
        kind = "grep",
        file = path,
        line = 1,
        grep_query = query,
        exact = true,
        content_spans = { { col1, col2 - 1 } },
        text = prefix .. query,
      }
    }
    picker.selected = 1

    local preview = load_preview(picker)

    test.ok(preview and preview.buffer, "expected a TextView preview")
    local x1, x2 = range_x(preview, 1, col1, col2)
    test.ok(preview.scroll.x > 0, "expected preview to scroll horizontally to the content match")
    test.ok(x1 >= preview.scroll.x, "expected preview match start to be visible")
    test.ok(x2 <= visible_text_right(preview) + 1, "expected preview match end to be visible")
  end)
end)
