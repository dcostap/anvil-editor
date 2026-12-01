local core = require "core"
local Buffer = require "core.buffer"
local TextView = require "core.textview"
local test = require "core.test"

test.describe("POI previews", function()
  test.it("measures the card at its displayed width in a centered Editor", function()
    local preview = require "core.poi_preview"
    local centered = require "plugins.centered_editor"
    local config = require "core.config"
    local worker_pool = require "core.worker_pool"
    local saved = config.plugins.centered_editor
    config.plugins.centered_editor = setmetatable({
      enabled = true, pane_views_only = false, max_width = 350,
      scale_width = false,
    }, { __index = saved })
    local source = require("core.editor")(Buffer())
    source.size.x, source.size.y = 1200, 1000
    source:set_wrapping_enabled(true)
    local target = Buffer("preview-layout.md", nil, true)
    target:insert(1, 1, "#### Metadata\n- [x] First task\n"
      .. "- [x] A longer task with enough words to wrap onto several rows in this preview.\n"
      .. "\tFollowing paragraph.\n")
    local ok, err = pcall(function()
      preview.location(source, { line = 1, target_buffer = target })
      local deadline = system.get_time() + 5
      local host_height, displayed_height
      repeat
        local pool = worker_pool.current_system()
        if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
        host_height = source:get_visual_row_height(3)
        displayed_height = centered.with_editor_geometry(source, function()
          return source:get_visual_row_height(3)
        end)
        system.sleep(0.001)
      until displayed_height > source:get_line_height() * 3 or system.get_time() >= deadline
      test.ok(displayed_height > source:get_line_height() * 3, "expected rendered task content")
      test.equal(host_height, displayed_height, "card measurement changed inside centered drawing")
    end)
    preview.dismiss(source)
    source:on_close()
    core.buffer_registry:remove(source.buffer, true)
    target:on_close()
    config.plugins.centered_editor = saved
    if not ok then error(err, 0) end
  end)

  test.it("renders a linked Markdown heading and body without opening the note", function()
    local preview = require "core.poi_preview"
    local worker_pool = require "core.worker_pool"
    local source = require("core.editor")(Buffer("preview-source.md", nil, true))
    source.size.x, source.size.y = 800, 600
    source.buffer:insert(1, 1, "reference\n")
    require("core.markdown.live_render").attach(source)
    local target = Buffer("linked-preview.md", nil, true)
    target:insert(1, 1, "Before the destination\n\n### Sales series\n\n**Unsaved description**\n- First item\n")
    target:set_selection(1, 2)
    local focused, buffer_count = core.active_view, #core.buffers
    local ok, err = pcall(function()
      test.ok(preview.location(source, { line = 1, target_buffer = target, target_line = 3 }))
      local drawn = {}
      local function draw_preview()
        drawn = {}
        local old_draw_text = renderer.draw_text
        local old_draw_rect, old_set_clip_rect = renderer.draw_rect, renderer.set_clip_rect
        renderer.draw_rect = function() end
        renderer.set_clip_rect = function() end
        renderer.draw_text = function(font, text, x, y, color, opts)
          drawn[#drawn + 1] = text
          return x + font:get_width(text, opts)
        end
        local success, failure = pcall(function()
          for entry in source:iter_visible_visual_rows() do
            if entry.type == "provider" then
              entry.provider_row.draw(source, entry.provider_row, 0, entry.y, 800, entry.height)
            end
          end
        end)
        renderer.draw_text = old_draw_text
        renderer.draw_rect, renderer.set_clip_rect = old_draw_rect, old_set_clip_rect
        if not success then error(failure, 0) end
      end
      local deadline = system.get_time() + 5
      repeat
        local pool = worker_pool.current_system()
        if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
        draw_preview()
        if table.concat(drawn, "\n"):find("\nSales series\n", 1, true) then break end
        system.sleep(0.001)
      until system.get_time() >= deadline
      local text = table.concat(drawn, "\n")
      test.contains(text, "\nSales series\n")
      test.contains(text, "Unsaved description")
      test.equal(text:find("###", 1, true), nil)
      test.equal(text:find("**", 1, true), nil)
      test.equal(text:find("Before the destination", 1, true), nil)
      test.equal(target:get_selection(), 1)
      test.equal(select(2, target:get_selection()), 2)
      test.equal(source.buffer:get_selection(), 1)
      test.equal(core.active_view, focused)
      test.equal(#core.buffers, buffer_count)
      test.ok(preview.dismiss(source))
      test.not_equal(source:get_visual_row_entry(2).type, "provider")
    end)
    preview.dismiss(source)
    source:on_close()
    core.buffer_registry:remove(source.buffer, true)
    target:on_close()
    if not ok then error(err, 0) end
  end)

  test.it("shows an unsaved file excerpt without changing either caret or focus", function()
    local preview = require "core.poi_preview"
    local source = TextView(Buffer())
    source.buffer:insert(1, 1, "reference\n")
    source.buffer:set_selection(1, 1)
    local target = Buffer()
    target:insert(1, 1, "one\nunsaved two\nthree\n")
    target:set_selection(3, 2)
    local focused = core.active_view
    test.ok(preview.location(source, { line = 1, target_buffer = target, target_line = 2 }))
    local content = preview.for_view(source)
    test.equal(content.line, 1)
    test.contains(table.concat(content.lines, "\n"), "unsaved two")
    test.equal(target:get_selection(), 3)
    test.equal(source.buffer:get_selection(), 1)
    test.equal(core.active_view, focused)
    test.equal(source:get_visual_row_entry(2).type, "provider")
    test.ok(preview.dismiss(source))
    test.equal(preview.for_view(source), nil)
    test.not_equal(source:get_visual_row_entry(2).type, "provider")
    source.buffer:on_close()
    target:on_close()
  end)
end)

test.describe("file change POIs", function()
  test.it("wraps the baseline text in the editor column and reflows it on resize", function()
    local config = require "core.config"
    local centered = require "plugins.centered_editor"
    local gitdiff = require "plugins.gitdiff_highlight"
    local poi = require "core.poi"
    local preview = require "core.poi_preview"
    local style = require "core.style"
    local saved = config.plugins.centered_editor
    config.plugins.centered_editor = setmetatable({
      enabled = true, pane_views_only = false, max_width = 350,
      scale_width = false, min_margin = 0,
    }, { __index = saved })
    local editor = require("core.editor")(Buffer())
    editor.size.x, editor.size.y = 1200, 1000
    editor:set_wrapping_enabled(true)
    editor.buffer:insert(1, 1, "before\n\tNew phrase at the end.\nafter\n")
    editor.buffer:set_selection(1, 1)
    local baseline = "\tOld café text " .. string.rep("with more words ", 6) .. "at the end."
    gitdiff._set_state_for_tests(editor.buffer, {
      is_in_repo = true, base_lines = { "before\n", baseline .. "\n", "after\n" },
      ranges = {{ type = "modification", current_start = 2, current_end = 3, base_start = 2, base_end = 3 }},
      line_index = {},
    })
    local old_draw_text, old_draw_rect = renderer.draw_text, renderer.draw_rect
    local ok, err = pcall(function()
      test.ok(poi.navigate(editor, 1))
      local function draw_rows(check_width)
        local text, count, marked = {}, 0, 0
        local width = editor:compute_wrap_width()
        local lane = editor:get_presentation_viewport_width() - editor:get_gutter_width()
        renderer.draw_rect = function(x, _, w, _, color)
          if check_width and color == style.diff_delete_background then test.equal(w, lane) end
          if color == style.diff_delete_inline and w > 0 then
            if check_width then test.ok(x + w <= width + 1, "highlight exceeds the editor column") end
            marked = marked + 1
          end
        end
        renderer.draw_text = function(font, part, x, _, _, opts)
          text[#text + 1] = part
          local right = x + font:get_width(part, opts)
          if check_width then test.ok(right <= width + 1, "baseline text exceeds the editor column") end
          return right
        end
        for entry in editor:iter_visible_visual_rows() do
          if entry.type == "provider" then
            count = count + 1
            entry.provider_row.draw(editor, entry.provider_row, 0, entry.y, editor.size.x, entry.height)
          end
        end
        test.equal(table.concat(text), baseline)
        if check_width then test.ok(marked > 1, "the highlight must continue across wrapped rows") end
        return count
      end
      test.ok(draw_rows(false) > 1, "the baseline must occupy multiple visual rows")
      local wide_rows = draw_rows(true)
      editor.size.x = 250
      editor:update_wrap_cache()
      test.ok(draw_rows(true) > wide_rows, "narrowing the editor must reflow the open preview")
      editor:set_wrapping_enabled(false)
      test.equal(draw_rows(false), 1)
    end)
    renderer.draw_text, renderer.draw_rect = old_draw_text, old_draw_rect
    preview.dismiss(editor)
    editor:on_close()
    core.buffer_registry:remove(editor.buffer, true)
    config.plugins.centered_editor = saved
    if not ok then error(err, 0) end
  end)

  test.it("highlights changed words on both sides until the preview closes", function()
    local Editor = require "core.editor"
    local gitdiff = require "plugins.gitdiff_highlight"
    local poi = require "core.poi"
    local preview = require "core.poi_preview"
    local editor = Editor(Buffer())
    editor.size.x, editor.size.y = 800, 600
    editor.buffer:insert(1, 1, "unchanged\n\tvalue = new_name + same\n")
    editor.buffer:set_selection(1, 1)
    gitdiff._set_state_for_tests(editor.buffer, {
      is_in_repo = true, base_lines = { "unchanged\n", "\tvalue = old_name + same\n" },
      ranges = {{ type = "modification", current_start = 2, current_end = 3, base_start = 2, base_end = 3 }},
      line_index = {},
    })
    test.ok(poi.navigate(editor, 1))
    local row = editor:get_visual_row_entry(3).provider_row
    test.same(row.inline_ranges, {{ col1 = 10, col2 = 18, tag = "modify" }})
    local function current_ranges()
      local result = {}
      for _, entry in ipairs(editor:decoration_provider_entries()) do
        if entry.provider.inline_ranges then
          for _, range in ipairs(entry.provider:inline_ranges(editor, 2) or {}) do
            result[#result + 1] = { col1 = range.col1, col2 = range.col2 }
          end
        end
      end
      return result
    end
    test.same(current_ranges(), {{ col1 = 10, col2 = 18 }})
    preview.dismiss(editor)
    test.same(current_ranges(), {})
    editor.buffer:on_close()
  end)

  test.it("previews a local file change without replacing the remote source", function()
    local Editor = require "core.editor"
    local gitdiff = require "plugins.gitdiff_highlight"
    local poi = require "core.poi"
    local preview = require "core.poi_preview"
    local editor = Editor(Buffer())
    editor.size.x, editor.size.y = 800, 600
    editor.buffer:insert(1, 1, "unchanged\nnew\n")
    editor.buffer:set_selection(1, 1)
    gitdiff._set_state_for_tests(editor.buffer, {
      is_in_repo = true, base_lines = { "unchanged\n", "old\n" },
      ranges = {{ type = "modification", current_start = 2, current_end = 3, base_start = 2, base_end = 3 }},
      line_index = {},
    })
    local remote = poi.get_remote_source()
    test.ok(poi.navigate(editor, 1))
    local content = preview.for_view(editor)
    test.same(content.lines, { "old\n" })
    local entry = editor:get_visual_row_entry(3)
    test.equal(entry.type, "provider")
    test.equal(poi.get_remote_source(), remote)
    preview.dismiss(editor)
    editor.buffer:on_close()
  end)

  test.it("previews a deleted Git range before its next surviving line", function()
    local Editor = require "core.editor"
    local gitdiff = require "plugins.gitdiff_highlight"
    local poi = require "core.poi"
    local preview = require "core.poi_preview"
    local editor = Editor(Buffer())
    editor.size.x, editor.size.y = 800, 600
    editor.buffer:insert(1, 1, "before\nafter\n")
    editor.buffer:set_selection(1, 1)
    gitdiff._set_state_for_tests(editor.buffer, {
      is_in_repo = true, base_lines = { "before\n", "deleted\n", "after\n" },
      ranges = {{ type = "deletion", current_start = 2, current_end = 2, base_start = 2, base_end = 3 }},
      line_index = {},
    })

    test.ok(poi.navigate(editor, 1))
    test.equal(editor.buffer:get_selection(), 2)
    test.equal(editor:get_visual_row_entry(2).type, "provider")
    test.equal(editor:get_visual_row_entry(3).line, 2)

    preview.dismiss(editor)
    editor.buffer:on_close()
  end)

  test.it("navigates pure additions without showing a preview", function()
    local Editor = require "core.editor"
    local gitdiff = require "plugins.gitdiff_highlight"
    local poi = require "core.poi"
    local preview = require "core.poi_preview"
    local editor = Editor(Buffer())
    editor.buffer:insert(1, 1, "unchanged\nadded\n")
    gitdiff._set_state_for_tests(editor.buffer, {
      is_in_repo = true, base_lines = { "unchanged\n" },
      ranges = {{ type = "addition", current_start = 2, current_end = 3, base_start = 2, base_end = 2 }},
      line_index = {},
    })
    editor.buffer:set_selection(1, 1)
    test.ok(poi.navigate(editor, 1))
    test.equal(editor.buffer:get_selection(), 2)
    test.equal(preview.for_view(editor), nil)
    preview.dismiss(editor)
    editor.buffer:on_close()
  end)
end)
