local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local core = require "core"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local markdown = require "core.markdown"
local fence_highlight = require "core.markdown.fence_highlight"
local markdown_model = require "core.markdown.model"
local linewrapping = require "core.linewrapping"
local markdown_rename_links = require "core.markdown.rename_links"
local Project = require "core.project"
local style = require "core.style"
local worker_pool = require "core.worker_pool"
local autocomplete = require "plugins.autocomplete"
local test = require "core.test"

require "plugins.drawwhitespace"
require "plugins.indent_guides"

local function wait_status(instance, wanted, timeout)
  local deadline = system.get_time() + (timeout or 5)
  repeat
    local pool = worker_pool.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    if instance.status == wanted then core.redraw = true return true end
    core.redraw = false
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  return instance.status == wanted
end

local function wait_until(predicate, timeout)
  local deadline = system.get_time() + (timeout or 1)
  while not predicate() and system.get_time() < deadline do
    coroutine.yield(0.01)
  end
  return predicate()
end

local function hold_vault_snapshot_delivery(root)
  local pool = worker_pool.system()
  local submit = pool.submit
  local old_submit = rawget(pool, "submit")
  local manifests = setmetatable({}, { __mode = "k" })
  local held = {}
  local restored = false

  pool.submit = function(self, spec)
    local on_result = spec.on_result
    local payload = spec.native_payload or {}
    if spec.kind == "markdown-project-file-manifest"
        and type(payload.project_root) == "string"
        and common.path_equals(payload.project_root, root) then
      spec.on_result = function(message)
        local manifest = message.manifest or (message.payload and message.payload.manifest)
        if manifest then manifests[manifest] = true end
        return on_result(message)
      end
    elseif spec.kind == "markdown-vault-index" and manifests[payload.manifest] then
      spec.on_result = function(message)
        local result = message.vault_snapshot or (message.payload and message.payload.vault_snapshot)
        if result then
          if restored then return on_result(message) end
          held[#held + 1] = { on_result = on_result, message = message }
          return
        end
        return on_result(message)
      end
    end
    return submit(self, spec)
  end

  local function wait_for_delivery(timeout)
    local deadline = system.get_time() + (timeout or 5)
    while #held == 0 and system.get_time() < deadline do coroutine.yield(0.01) end
    return #held > 0
  end

  local function release()
    local deliveries = held
    held = {}
    for _, delivery in ipairs(deliveries) do
      delivery.on_result(delivery.message)
    end
  end

  local function restore()
    if restored then return end
    pool.submit = old_submit
    if not old_submit then pool.submit = nil end
    restored = true
    release()
  end

  return wait_for_delivery, release, restore
end

local test_buffer_id = 0
local function make_view(text, filename, opts)
  test_buffer_id = test_buffer_id + 1
  local buffer
  if filename then
    local stem, extension = filename:match("^(.*)(%.[^./\\]+)$")
    local identity = (stem or filename) .. ".anvil-test-" .. test_buffer_id .. (extension or "")
    buffer = Buffer(filename, identity, true)
  else
    buffer = Buffer(nil, nil, true)
    buffer:set_filename("note.md", nil)
  end
  buffer:insert(1, 1, text)
  buffer:clear_undo_redo()
  local view = Editor(buffer)
  view.position.x, view.position.y = 0, 0
  view.size.x, view.size.y = 500, 200
  if not (opts and opts.use_default_wrapping) then
    view:set_wrapping_enabled(false)
  end
  return view, buffer
end

local function refresh(view)
  local result = markdown.live_render.refresh_view(view)
  local instance = markdown_model.peek(view.buffer)
  if instance then
    local deadline = system.get_time() + 5
    while instance.status ~= "ready" and system.get_time() < deadline do
      local pool = worker_pool.current_system()
      if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
      if instance.status ~= "ready" then system.sleep(0.001) end
    end
    test.equal(instance.status, "ready", instance.reason)
    linewrapping.complete_async_reconstruction(view)
  end
  return result
end

local function live_body_font(view)
  return style.markdown_body_font
end

local function with_inline_image_text_fixture(callback, prefix)
  local image_path = USERDIR .. PATHSEP .. "markdown-live-caret-rows-" .. system.get_process_id() .. ".png"
  local fp = test.not_nil(io.open(image_path, "wb"))
  fp:write("png")
  fp:close()
  local image_url = common.basename and common.basename(image_path)
    or image_path:match("[^" .. PATHSEP .. "]+$")
  local image_source, suffix = "![[" .. image_url .. "]]", " Testing this change"
  prefix = prefix or "aaaa "
  local source = prefix .. image_source .. suffix
  local image_end = #prefix + #image_source + 1
  local view, buffer = make_view(source .. "\nnext", USERDIR .. PATHSEP .. "caret-rows-note.md")
  view:set_wrapping_enabled(true)
  buffer:set_selection(2, 1)

  local old_load_image = canvas.load_image
  canvas.load_image = function()
    return {
      get_size = function() return 320, 240 end,
      scaled = function(self) return self end,
    }
  end
  local ok, err = pcall(function()
    refresh(view)
    callback(view, buffer, {
      source = source,
      image_end = image_end,
      suffix = suffix,
    })
  end)
  canvas.load_image = old_load_image
  os.remove(image_path)
  if not ok then error(err, 0) end
end

local function visible_render_text(view, line)
  local rendered = view:get_line_render(line)
  if not rendered or rendered.raw_passthrough then
    return (view.buffer.lines[line] or ""):gsub("\n$", "")
  end
  local visible = {}
  for _, fragment in ipairs(view:iter_line_render_fragments(rendered)) do
    if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
  end
  return table.concat(visible)
end

local function collect_render_fragments(view, line)
  local render_line = test.not_nil(view:get_line_render(line))
  local fragments = {}
  for _, fragment in ipairs(view:iter_line_render_fragments(render_line)) do
    fragments[#fragments + 1] = fragment
  end
  return render_line, fragments
end

local function fragment_shape(fragments)
  local shape = {}
  for _, fragment in ipairs(fragments) do
    shape[#shape + 1] = {
      source_col1 = fragment.source_col1,
      source_col2 = fragment.source_col2,
      text = fragment.text,
      hidden = fragment.hidden,
      text_source_col1 = fragment.text_source_col1,
      text_source_col2 = fragment.text_source_col2,
      link = fragment.link ~= nil,
    }
  end
  return shape
end

local function is_utf8_boundary(text, col)
  if col <= 1 or col > #text then return true end
  local byte = text:byte(col)
  return byte < 0x80 or byte >= 0xC0
end

test.describe("Markdown Live Preview", function()
  test.before_each(function(context)
    context.old_markdown_live_editor = config.markdown_live_editor
    context.old_markdown_live_interactive_tables = config.markdown_live_interactive_tables
    config.markdown_live_editor = true
    -- Tests here edit Buffers and delete their files. Autosave would save them, or ask about a missing file and take
    -- the focus from a later test.
    context.old_autosave = config.plugins.autosave_fast.enabled
    config.plugins.autosave_fast.enabled = false
  end)

  test.after_each(function(context)
    config.markdown_live_editor = context.old_markdown_live_editor
    config.markdown_live_interactive_tables = context.old_markdown_live_interactive_tables
    config.plugins.autosave_fast.enabled = context.old_autosave
    -- Keep presentation inputs alive until the layout reference has checked them.
    if context.cleanup then context.cleanup() end
  end)

  test.it("attaches only to Markdown Editors", function()
    local md = make_view("# Title", "note.md")
    local txt = make_view("# Title", "note.txt")
    test.equal(refresh(md), true)
    test.equal(md.__markdown_live_attached, true)
    refresh(txt)
    test.equal(txt.__markdown_live_attached, nil)
  end)

  test.it("renders a lone hyphen as plain source text", function()
    local view, buffer = make_view("-", "lone-hyphen.md")
    buffer:set_selection(1, 2)
    refresh(view)

    local render, fragments = collect_render_fragments(view, 1)
    test.equal(visible_render_text(view, 1), "-")
    test.equal(render.x_offset, nil)
    for _, fragment in ipairs(fragments) do
      test.not_ok(fragment.unordered_list_marker)
      test.not_ok(fragment.unordered_list_source_marker)
      test.equal(fragment.widget, nil)
    end
    test.equal(view:get_col_x_offset(1, 1), 0)
    test.equal(view:get_col_x_offset(1, 2), live_body_font(view):get_width("-"))
  end)

  test.it("enables soft wrapping for Live Preview", function()
    local view = make_view(
      string.rep("wrapped text ", 40), "wrapped.md",
      { use_default_wrapping = true }
    )
    test.equal(view:is_wrapping_enabled(), false)
    refresh(view)
    test.equal(view:is_wrapping_enabled(), true)
  end)

  test.it("uses the dedicated Markdown body font for plain text", function()
    local view = make_view("Plain body text", "body-font.md")
    refresh(view)
    local _, fragments = collect_render_fragments(view, 1)
    local body
    for _, fragment in ipairs(fragments) do
      if fragment.text == "Plain body text" then body = fragment break end
    end
    body = test.not_nil(body)
    test.equal(body.font, live_body_font(view))
    test.not_equal(body.font, style.view_text_font)
  end)

  test.it("hides gutter line numbers in Live Preview", function()
    local view, buffer = make_view("one\ntwo\nthree\nfour", "sparse-gutter.md")
    buffer:set_selections(1, 2, 1, 1, 1)
    buffer:set_selections(2, 4, 1, 4, 1, nil, 0)
    refresh(view)

    local old_show_line_numbers = config.show_line_numbers
    local old_draw_text = common.draw_text
    config.show_line_numbers = true
    local drawn = {}
    common.draw_text = function(_, _, text)
      drawn[#drawn + 1] = tostring(text)
    end
    local ok, err = pcall(function()
      local width = view:get_gutter_width()
      for line = 1, 4 do
        view:draw_line_gutter(line, 0, 0, width)
      end
      test.same(drawn, {})

      markdown.live_render.set_source_mode(view, true, "test-sparse-gutter")
      drawn = {}
      for line = 1, 4 do
        view:draw_line_gutter(line, 0, 0, width)
      end
      test.same(drawn, { "1", "2", "3", "4" })
    end)
    common.draw_text = old_draw_text
    config.show_line_numbers = old_show_line_numbers
    if not ok then error(err, 0) end
  end)

  test.it("toggles and persists view-local Source Mode without moving editor state", function()
    local view, buffer = make_view(
      "# Title\n[[folder/with/a/very/long/target/name/that/keeps/going/for/horizontal/scrolling/example|A]]\nplain", "note.md"
    )
    buffer:set_selection(3, 1)
    refresh(view)
    view.scroll.x, view.scroll.to.x = 7, 7
    view.scroll.y, view.scroll.to.y = 11, 11
    local selection = view:get_selection_state()
    local live_width = view:get_h_scrollable_size()
    local old_active = core.active_view
    core.active_view = view
    test.not_nil(view.view_icon)

    test.equal(command.perform("markdown:source_mode"), true)
    test.equal(markdown.live_render.is_source_mode(view), true)
    test.equal(view.view_icon, nil)
    test.equal(view:get_line_render(1), nil)
    test.equal(view:get_line_render(2), nil)
    test.same(view:get_selection_state().selections, selection.selections)
    test.equal(view.scroll.y, 11)
    test.ok(
      wait_until(function()
        return view:get_h_scrollable_size() > live_width
      end),
      "expected Source Mode horizontal extent scan to complete"
    )
    local feature_state = test.not_nil(view:get_state().owned_features)

    local split = Editor(buffer)
    split.size.x, split.size.y = 500, 200
    split:set_wrapping_enabled(false)
    refresh(split)
    test.equal(markdown.live_render.is_source_mode(split), false)
    test.not_nil(split.view_icon)
    test.equal(split:get_h_scrollable_size(), live_width)
    split:restore_owned_feature_state(feature_state)
    test.equal(markdown.live_render.is_source_mode(split), true)
    test.equal(split.view_icon, nil)
    test.equal(split:get_line_render(1), nil)

    test.equal(command.perform("markdown:live_mode"), true)
    test.equal(markdown.live_render.is_source_mode(view), false)
    test.not_nil(view.view_icon)
    test.not_nil(view:get_line_render(1))
    core.active_view = old_active
  end)

  test.it("keeps source readable while the first semantic snapshot is pending", function()
    local view, buffer = make_view("# Title\n**bold**\nplain", "note.md")
    buffer:set_selection(3, 1)
    markdown.live_render.refresh_view(view)
    local instance = test.not_nil(markdown_model.peek(view.buffer))
    test.equal(instance.status, "pending")
    test.equal(visible_render_text(view, 1), "# Title")
    test.equal(visible_render_text(view, 2), "**bold**")
    test.equal(view:get_line_render(1).markdown_provenance, "unavailable")
    test.equal(view:get_line_render(2).markdown_provenance, "unavailable")
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "Title")
    test.equal(visible_render_text(view, 2), "bold")
  end)

  test.it("draws a newly opened note rendered in its first frame", function()
    local view, buffer = make_view("# Title\n**bold**\nplain", "opened-note.md")
    buffer:set_selection(3, 1)
    markdown.live_render.refresh_view(view)
    -- Each frame finishes quick parses after input and before drawing.
    markdown_model.settle_pending()
    test.equal(visible_render_text(view, 1), "Title")
    test.equal(visible_render_text(view, 2), "bold")
  end)

  test.it("updates visible wrapped lines immediately when a long note's first parse publishes", function()
    local lines = { "# Title", "**bold**", "plain" }
    for i = 1, 2500 do
      lines[#lines + 1] = string.format("- Item %d with **strong** and *emphasis* prose for wrapping.", i)
    end
    local view, buffer = make_view(table.concat(lines, "\n") .. "\n", "long-first-publish.md")
    view.size.x, view.size.y = 800, 600
    buffer:set_selection(3, 1)
    markdown.live_render.refresh_view(view)
    view:set_wrapping_enabled(true)
    view:update()
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    -- Without waiting for offscreen sliced wrapping to finish, the visible
    -- viewport must already render from the published semantics.
    test.equal(visible_render_text(view, 1), "Title")
    test.equal(visible_render_text(view, 2), "bold")
  end)

  test.it("keeps an edited formatted paragraph rendered while semantics are pending", function()
    local view, buffer = make_view("Before **bold** after\nplain", "pending-edit.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local instance = test.not_nil(markdown_model.peek(buffer))

    buffer:set_selection(1, #buffer.lines[1])
    test.equal(visible_render_text(view, 1), "Before bold after")
    view:on_text_input("!")
    test.equal(instance.status, "pending")
    test.equal(visible_render_text(view, 1), "Before bold after!")

    view:on_text_input("?")
    test.equal(instance.status, "pending")
    test.not_nil(view:get_line_render(1))
    test.equal(visible_render_text(view, 1), "Before bold after!?")
  end)

  test.it("keeps the rendered viewport frozen and atomically adopts wrapping after reload", function()
    local path = USERDIR .. PATHSEP .. "markdown-live-external-reload-"
      .. tostring(system.get_process_id()) .. ".md"
    local function write(text)
      local fp = test.not_nil(io.open(path, "wb"))
      fp:write(text)
      fp:close()
    end
    local function fixture(prefix, repetitions)
      local lines = {
        "# " .. prefix .. " heading",
        "- [ ] " .. prefix .. " task",
        "**" .. prefix .. " text**",
      }
      for index = 1, 180 do
        lines[#lines + 1] = "- [ ] stable "
          .. string.rep("wrapped content ", repetitions) .. tostring(index)
      end
      return table.concat(lines, "\n") .. "\n"
    end
    write(fixture("Old", 10))
    local buffer = Buffer("markdown-live-external-reload.md", path)
    local view = Editor(buffer)
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 300, 200
    view:set_wrapping_enabled(true)
    buffer:set_selection(#buffer.lines, 1)
    refresh(view)
    local old_stable_row = view:get_visual_row(100, 1)
    local _, anchor_content_y = view:get_line_screen_position(100, 1)
    local anchor_scroll_y = anchor_content_y - style.padding.y
    view.scroll.y, view.scroll.to.y = anchor_scroll_y, anchor_scroll_y
    local _, anchor_screen_y = view:get_line_screen_position(100, 1)
    local frozen_visible_text = visible_render_text(view, 100)

    write(fixture("New", 2))
    buffer:load(path)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(view:get_visual_row(100, 1) > 0)
    local line1 = test.not_nil(view:get_line_render(1))
    local line2 = test.not_nil(view:get_line_render(2))
    local line3 = test.not_nil(view:get_line_render(3))
    test.equal(instance.status, "pending")
    test.equal(line1.raw_passthrough, nil)
    test.equal(line2.raw_passthrough, nil)
    test.equal(line3.raw_passthrough, nil)
    test.equal(visible_render_text(view, 100), frozen_visible_text)
    test.equal(visible_render_text(view, 1), "# New heading")
    test.equal(visible_render_text(view, 2), "- [ ] New task")
    test.equal(visible_render_text(view, 3), "**New text**")

    test.ok(wait_status(instance, "ready"), instance.reason)
    linewrapping.complete_async_reconstruction(view)
    test.equal(visible_render_text(view, 1), "New heading")
    test.equal(visible_render_text(view, 2), "New task")
    test.equal(visible_render_text(view, 3), "New text")
    test.not_equal(view:get_visual_row(100, 1), old_stable_row)
    local _, reloaded_screen_y = view:get_line_screen_position(100, 1)
    test.ok(
      math.abs(reloaded_screen_y - anchor_screen_y) < 0.01,
      string.format(
        "reload moved the anchored source line from %.2f to %.2f",
        anchor_screen_y, reloaded_screen_y
      )
    )
    os.remove(path)
  end)

  test.it("does not apply pre-reload semantics to unchanged text in a new fence", function()
    local path = USERDIR .. PATHSEP .. "markdown-live-reload-context-"
      .. tostring(system.get_process_id()) .. ".md"
    local function write(text)
      local fp = test.not_nil(io.open(path, "wb"))
      fp:write(text)
      fp:close()
    end
    write("before\nsame body\nafter\n")
    local buffer = Buffer("markdown-live-reload-context.md", path)
    local view = Editor(buffer)
    refresh(view)
    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then
        markdown_decoration = entry.provider
        break
      end
    end

    write("```lua\nsame body\n```\n")
    buffer:load(path)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    local render = test.not_nil(view:get_line_render(2))
    test.equal(render.source_text, "same body")
    test.equal(render.markdown_buffer_revision, buffer.text_revision)
    test.equal(render.x_offset, nil)
    test.equal(test.not_nil(markdown_decoration):line_background(view, 2), nil)
    test.equal(markdown_decoration:line_background(view, 4), nil)

    buffer:insert(2, #(buffer.lines[2] or ""), "!")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(test.not_nil(view:get_line_render(2)).source_text, "same body!")
    test.equal(markdown_decoration:line_background(view, 2), nil)
    test.equal(markdown_decoration:line_background(view, 4), nil)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.not_nil(test.not_nil(view:get_line_render(2)).x_offset)
    test.equal(
      markdown_decoration:line_background(view, 2),
      style.markdown_live_code_background
    )
    os.remove(path)
  end)

  test.it("keeps a newly completed highlight raw until semantics publish", function()
    local view, buffer = make_view("mark\nplain", "pending-highlight.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:apply_edits({
      { line1 = 1, col1 = 1, line2 = 1, col2 = 1, text = "==" },
      { line1 = 1, col1 = 5, line2 = 1, col2 = 5, text = "==" },
    }, { type = "highlight", merge_cursors = false })

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "==mark==")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(pending.source_text, "==mark==")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "mark")
  end)

  test.it("keeps a newly completed Markdown link raw until semantics publish", function()
    local view, buffer = make_view("Alias\nplain", "pending-link.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:apply_edits({
      { line1 = 1, col1 = 1, line2 = 1, col2 = 1, text = "[" },
      { line1 = 1, col1 = 6, line2 = 1, col2 = 6, text = "](Target.md)" },
    }, { type = "link", merge_cursors = false })

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "[Alias](Target.md)")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(pending.source_text, "[Alias](Target.md)")
    for _, fragment in ipairs(pending.fragments or {}) do
      test.equal(fragment.on_mouse_pressed, nil)
    end
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "Alias")
  end)

  test.it("reprojects references before a removed definition while pending", function()
    local view, buffer = make_view(
      "[Alias][ref]\n\n[ref]: Target.md\nplain",
      "pending-reference-definition.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)
    test.ok(wait_until(function()
      return visible_render_text(view, 1) == "Alias"
    end, 5))
    test.equal(visible_render_text(view, 1), "Alias")

    buffer:remove(3, 1, 3, #buffer.lines[3])

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "Alias")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    for _, fragment in ipairs(pending.fragments or {}) do
      test.equal(fragment.on_mouse_pressed, nil)
    end
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "[Alias][ref]")
  end)

  test.it("keeps a newly completed inline comment raw until semantics publish", function()
    local view, buffer = make_view("before hidden after\nplain", "pending-comment.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:apply_edits({
      { line1 = 1, col1 = 8, line2 = 1, col2 = 8, text = "%%" },
      { line1 = 1, col1 = 14, line2 = 1, col2 = 14, text = "%%" },
    }, { type = "comment", merge_cursors = false })

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "before %%hidden%% after")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(pending.source_text, "before %%hidden%% after")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "before  after")
  end)

  test.it("keeps newly created block syntax raw until semantics publish", function()
    local view, buffer = make_view("body\nplain", "pending-blockquote.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:insert(1, 1, "> ")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "> body")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(test.not_nil(pending.fragments[1]).widget, nil)
    test.equal(pending.source_text, "> body")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 1), "body")
    test.not_nil(test.not_nil(view:get_line_render(1)).fragments[1].widget)
  end)

  test.it("keeps a newly created callout raw until semantics publish", function()
    local view, buffer = make_view("Title\nplain", "pending-callout.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:insert(1, 1, "> [!note]+ ")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "> [!note]+ Title")
    local pending = test.not_nil(view:get_line_render(1))
    test.equal(pending.source_text, "> [!note]+ Title")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(visible_render_text(view, 1):find("Title", 1, true) ~= nil)
  end)

  test.it("keeps a newly completed thematic break raw until semantics publish", function()
    local view, buffer = make_view("body\n\n**\nplain", "pending-rule.md")
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:insert(3, 3, "*")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    local pending = test.not_nil(view:get_line_render(3))
    test.equal(test.not_nil(pending.fragments[1]).widget, nil)
    test.equal(visible_render_text(view, 3), "***")
    test.equal(pending.source_text, "***")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.not_nil(test.not_nil(view:get_line_render(3)).fragments[1].widget)
  end)

  test.it("keeps a newly created Setext heading raw until semantics publish", function()
    local view, buffer = make_view("Title\n\nplain", "pending-setext.md")
    buffer:set_selection(3, 1)
    refresh(view)

    buffer:insert(2, 1, "=")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    local pending_title = test.not_nil(view:get_line_render(1))
    test.equal(pending_title.markdown_provenance, "retained")
    test.equal(visible_render_text(view, 1), "Title")
    test.equal(visible_render_text(view, 2), "=")
    local pending_font = test.not_nil(pending_title.fragments[1].font)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local current_title = test.not_nil(view:get_line_render(1))
    test.equal(current_title.markdown_provenance, "current")
    test.ok(current_title.fragments[1].font:get_size() > pending_font:get_size())
  end)

  test.it("captures current presentation before an edit even after selection invalidation", function()
    local view, buffer = make_view("Before **bold** after\nplain", "pending-pre-edit.md")
    buffer:set_selection(2, 1)
    refresh(view)
    test.equal(visible_render_text(view, 1), "Before bold after")

    buffer:set_selection(1, #buffer.lines[1])
    view:on_text_input("!")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "Before bold after!")
  end)

  test.it("keeps revealed inline syntax stable while typing inside it", function()
    local view, buffer = make_view("Before **bold** after\nplain", "pending-inline-edit.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local instance = test.not_nil(markdown_model.peek(buffer))

    buffer:set_selection(1, 11)
    test.equal(visible_render_text(view, 1), "Before **bold** after")
    view:on_text_input("X")
    test.equal(instance.status, "pending")
    test.equal(visible_render_text(view, 1), "Before **bXold** after")
  end)

  test.it("retains rendered paragraphs and shifted resident rows while inserting a line", function()
    local view, buffer = make_view("Before **bold** after\n# Following\nplain", "pending-line-split.md")
    buffer:set_selection(3, 1)
    refresh(view)
    test.equal(visible_render_text(view, 1), "Before bold after")
    test.equal(visible_render_text(view, 2), "Following")

    buffer:set_selection(1, #buffer.lines[1])
    test.equal(visible_render_text(view, 1), "Before bold after")
    view:on_text_input("\n")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "Before bold after")
    test.equal(visible_render_text(view, 2), "")
    test.equal(visible_render_text(view, 3), "Following")
  end)

  test.it("keeps a plain heading raw while its title is selected", function()
    local source = "## Resultados"
    local view, buffer = make_view("body\n" .. source .. "\nplain", "heading-selection.md")
    buffer:set_selection(3, 1)
    refresh(view)

    buffer:set_selection(2, 4, 2, #source + 1)
    test.equal(visible_render_text(view, 2), source)
  end)

  test.it("adopts published heading and inline semantic identities", function()
    local view, buffer = make_view("# **Title**\nText with ***bold***.\nplain", "note.md")
    buffer:set_selection(3, 1)
    refresh(view)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)

    local heading = test.not_nil(view:get_line_render(1))
    test.equal(heading.semantic_generation, instance.generation)
    test.not_nil(heading.semantic_id)
    local heading_semantic_fragment
    for _, fragment in ipairs(heading.fragments or {}) do
      if fragment.semantic_id then heading_semantic_fragment = fragment break end
    end
    test.not_nil(heading_semantic_fragment)
    local inline = test.not_nil(view:get_line_render(2))
    test.equal(inline.semantic_generation, instance.generation)
    local semantic_fragment
    for _, fragment in ipairs(inline.fragments or {}) do
      if fragment.semantic_id then semantic_fragment = fragment break end
    end
    test.not_nil(semantic_fragment)

    local heading_id = heading.semantic_id
    local generation_before = instance.generation
    buffer:insert(2, #buffer.lines[2], "!")
    test.equal(test.not_nil(view:get_line_render(1)).semantic_id, heading_id)
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.generation > generation_before)
    test.equal(test.not_nil(view:get_line_render(1)).semantic_id, heading_id)
    test.equal(view:get_line_render(2).semantic_generation, instance.generation)
  end)

  test.it("re-adopts suffix semantics after structural edits rendered while pending", function()
    local view, buffer = make_view("# A\nbody\n# B\nplain", "note.md")
    buffer:set_selection(4, 1)
    refresh(view)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.not_nil(view:get_line_render(3).semantic_id)

    local previous_generation = instance.generation
    buffer:insert(1, 1, "inserted\n")
    local pending = test.not_nil(view:get_line_render(4))
    test.equal(pending.source_text, "# B")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
    test.ok(pending.markdown_provenance ~= "current")
    local split = Editor(buffer)
    split.size.x, split.size.y = 500, 200
    split:set_wrapping_enabled(false)
    markdown.live_render.refresh_view(split)
    test.equal(visible_render_text(split, 4), "# B")
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.generation > previous_generation)
    local published = test.not_nil(view:get_line_render(4))
    test.equal(published.semantic_generation, instance.generation)
    test.not_nil(published.semantic_id)
    local split_published = test.not_nil(split:get_line_render(4))
    test.equal(split_published.semantic_generation, instance.generation)
    test.not_nil(split_published.semantic_id)
  end)

  test.it("invalidates raw-block-dependent suffix rendering and wrapping", function()
    local target = string.rep("folder/", 24) .. "name"
    local source = "```\n# [[" .. target .. "|Alias]] after\n```\nplain"
    local view, buffer = make_view(source, "note.md")
    view.size.x = 500
    view:set_wrapping_enabled(true)
    buffer:set_selection(4, 1)
    refresh(view)
    test.equal(visible_render_text(view, 2), "# [[" .. target .. "|Alias]] after")
    local function break_signature()
      local first, _, count = linewrapping.get_line_idx_col_count(view, 2)
      local cols = {}
      for idx = first, first + count - 1 do
        local _, col = linewrapping.get_idx_line_col(view, idx)
        cols[#cols + 1] = col
      end
      return table.concat(cols, ",")
    end
    local raw_breaks = break_signature()
    buffer:remove(1, 1, 1, 4)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local heading = test.not_nil(view:get_line_render(2))
    test.equal(heading.raw_passthrough, nil)
    test.ok(#(heading.fragments or {}) > 0)
    local rendered_breaks = break_signature()
    test.ok(rendered_breaks ~= raw_breaks, raw_breaks .. " -> " .. rendered_breaks)
    buffer:raw_insert(1, 1, "```", buffer.undo_stack, system.get_time())
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "# [[" .. target .. "|Alias]] after")
    test.equal(break_signature(), raw_breaks)
  end)

  test.it("renders core emphasis families directly from semantic nodes", function()
    local view, buffer = make_view("**bold** *italic* ***both*** ~~strike~~\nplain", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local render_line = test.not_nil(view:get_line_render(1))
    local identities = {}
    for _, fragment in ipairs(render_line.fragments or {}) do
      if fragment.semantic_id then identities[fragment.semantic_id] = true end
    end
    local count = 0
    for _ in pairs(identities) do count = count + 1 end
    test.equal(count, 4)
  end)

  test.it("composes nested semantic formatting instead of suppressing inner styles", function()
    local source = "==mark **bold** and *italic*== plus **outer *inner***\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local seen = {}
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.text and fragment.text ~= "" then seen[fragment.text] = fragment end
    end
    test.not_nil(seen.bold)
    test.not_nil(seen.italic)
    test.not_nil(seen.inner)
    test.not_nil(seen.bold.background)
    test.not_nil(seen.italic.background)
  end)

  test.it("preserves enclosing formatting across escapes and comments", function()
    local source = "**bold \\* literal** and **before %%hide%% after**\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local seen = {}
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.text and fragment.text ~= "" then seen[fragment.text] = fragment end
    end
    test.not_nil(seen["*"])
    local before, after
    for text, fragment in pairs(seen) do
      if text:find("before", 1, true) then before = fragment end
      if text:find("after", 1, true) then after = fragment end
    end
    test.not_nil(before)
    test.not_nil(after)
    test.equal(seen.hide, nil)
  end)

  test.it("refreshes every cached line of a multiline comment when delimiters change", function()
    local view, buffer = make_view("%%hide\nstill hidden%%\nplain", "note.md")
    buffer:set_selection(3, 1)
    refresh(view)
    test.equal(view:get_col_x_offset(2, #"still hidden%%" + 1), 0)
    buffer:remove(1, 1, 1, 2)
    test.equal(visible_render_text(view, 2), "")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(
      view:get_col_x_offset(2, #"still hidden%%" + 1),
      live_body_font(view):get_width("still hidden%%")
    )
  end)

  test.it("refreshes multiline comments when ordinary edits form delimiters", function()
    local view, buffer = make_view("before %x%\nsecret\n%%\nplain", "note.md")
    buffer:set_selection(4, 1)
    refresh(view)
    test.equal(view:get_col_x_offset(2, #"secret" + 1), live_body_font(view):get_width("secret"))
    buffer:remove(1, 9, 1, 10)
    test.equal(visible_render_text(view, 2), "secret")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(view:get_col_x_offset(2, #"secret" + 1), 0)
  end)

  test.it("keeps fence source readable until new comment semantics publish", function()
    local view, buffer = make_view("%x%\n```\n# hidden\n```\n%%\nplain", "pending-comment-fence.md")
    buffer:set_selection(6, 1)
    refresh(view)

    buffer:remove(1, 2, 1, 3)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "```")
    test.equal(visible_render_text(view, 3), "# hidden")
    test.equal(visible_render_text(view, 4), "```")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 3), "")
  end)

  test.it("does not form provisional comments inside fenced code", function()
    local view, buffer = make_view("```\nprint('%x%')\n```\nplain", "pending-fence-comment.md")
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:remove(2, 9, 2, 10)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "print('%%')")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "print('%%')")
  end)

  test.it("retains edited inline code without inferring a pending comment", function()
    local view, buffer = make_view("`value %x%` after\nplain", "pending-code-comment.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:remove(1, 9, 1, 10)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 1), "`value %%` after")
    test.equal(visible_render_text(view, 2), "plain")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "plain")
  end)

  test.it("does not form provisional comments inside display math", function()
    local view, buffer = make_view("$$\nvalue %x%\n$$\nplain", "pending-math-comment.md")
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:remove(2, 8, 2, 9)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "value %%")
    test.equal(visible_render_text(view, 4), "plain")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 4), "plain")
  end)

  test.it("keeps a wrapped suffix rendered while typing after a literal percentage", function()
    local paragraph = string.rep("wrapped prose ", 20)
      .. "realmente estaba el 99% hecho"
    local view, buffer = make_view(
      paragraph .. "\n## Following heading\n**following bold text**\nplain",
      "literal-percentage.md"
    )
    view.size.x = 360
    view:set_wrapping_enabled(true)
    buffer:set_selection(4, 1)
    refresh(view)
    buffer:set_selection(1, #buffer.lines[1])

    view:on_text_input("!")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "Following heading")
    test.equal(visible_render_text(view, 3), "following bold text")

    view:on_text_input("?")
    test.equal(visible_render_text(view, 2), "Following heading")
    test.equal(visible_render_text(view, 3), "following bold text")
  end)

  test.it("invalidates comment-dependent suffix rendering when a delimiter is broken", function()
    local view, buffer = make_view("before %%hidden\nsecret\nend%%\n# after", "note.md")
    buffer:set_selection(4, 1)
    refresh(view)
    test.equal(view:get_col_x_offset(2, #"secret" + 1), 0)

    buffer:insert(1, 9, "x")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "secret")
  end)

  test.it("keeps a fenced suffix rendered while editing only the info string", function()
    local view, buffer = make_view("```lua\n# code\n```\n## Following heading\nplain", "note.md")
    buffer:set_selection(5, 1)
    refresh(view)
    buffer:set_selection(1, #buffer.lines[1])

    view:on_text_input("x")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 4), "Following heading")
  end)

  test.it("keeps the presentation of fenced code while its info string changes", function()
    local view, buffer = make_view("```lua\n# code\n```\n\nplain", "info-string-body.md")
    buffer:set_selection(5, 1)
    refresh(view)
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local function presentation(line)
      local parts = { visible_render_text(view, line) }
      for _, fragment in ipairs(view:iter_line_render_fragments(test.not_nil(view:get_line_render(line)))) do
        if not fragment.hidden then parts[#parts + 1] = tostring(fragment.font) end
      end
      return table.concat(parts, "|")
    end
    local body = presentation(2)
    buffer:set_selection(1, #buffer.lines[1])

    view:on_text_input("x")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(presentation(2), body, "the code line changed before the publication")
  end)

  test.it("keeps the quote background of other lines while typing on a quote line", function()
    local view, buffer = make_view("> first\n> second\n> third\n\nplain", "quote-typing.md")
    buffer:set_selection(5, 1)
    refresh(view)
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then decoration = entry.provider end
    end
    decoration = test.not_nil(decoration)
    local background = test.not_nil(decoration:line_background(view, 2))
    buffer:set_selection(1, #buffer.lines[1])

    view:on_text_input("x")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(decoration:line_background(view, 2), background)
    test.equal(decoration:line_background(view, 3), background)
  end)

  test.it("keeps an unchanged published footnote plan after ordinary typing publishes", function()
    local view, buffer = make_view(
      "A plain paragraph\n\nB[^b] second\n\n[^b]: two\n\nplain",
      "kept-footnote-plan.md"
    )
    buffer:set_selection(7, 1)
    refresh(view)
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local plan = test.not_nil(view:get_line_render(3))

    buffer:insert(1, 2, " word")

    test.equal(view:get_line_render(3), plan, "typing replaced an unchanged published plan")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.equal(view:get_line_render(3), plan, "publication replaced a plan with unchanged inputs")
  end)

  test.it("renumbers the footnote of another line after a typed reference publishes", function()
    local view, buffer = make_view(
      "A[^a] first\n\nB[^b] second\n\n[^a]: one\n\n[^b]: two\n\nplain",
      "typed-footnote.md"
    )
    buffer:set_selection(9, 1)
    refresh(view)
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local function badges(line)
      local numbers = {}
      for _, fragment in ipairs(test.not_nil(view:get_line_render(line)).fragments or {}) do
        if fragment.widget and fragment.footnote then numbers[#numbers + 1] = fragment.footnote end
      end
      return table.concat(numbers, ",")
    end
    test.equal(badges(3), "2")

    buffer:insert(1, 1, "X[^b] ")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    view:update()
    test.equal(badges(3), "1")
  end)

  test.it("keeps a resolved reference plan after ordinary typing publishes", function()
    local view, buffer = make_view(
      "A paragraph\n\n[Alias][ref]\n\n[ref]: Target.md\n\nplain",
      "kept-reference-plan.md"
    )
    buffer:set_selection(7, 1)
    refresh(view)
    test.ok(wait_until(function() return visible_render_text(view, 3) == "Alias" end, 15))
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local plan = test.not_nil(view:get_line_render(3))

    buffer:insert(1, 2, " word")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.equal(visible_render_text(view, 3), "Alias")
    test.equal(view:get_line_render(3), plan)
  end)

  test.it("resolves a distant reference when a definition publishes", function()
    local view, buffer = make_view("[Alias][ref]\n\nplaceholder\n\nplain", "new-reference.md")
    buffer:set_selection(5, 1)
    refresh(view)
    view:update()
    test.equal(visible_render_text(view, 1), "[Alias][ref]")

    buffer:apply_edits({
      { line1 = 3, col1 = 1, line2 = 3, col2 = #buffer.lines[3], text = "[ref]: Target.md" },
    })
    test.equal(visible_render_text(view, 1), "[Alias][ref]")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.ok(wait_until(function() return visible_render_text(view, 1) == "Alias" end, 15))
    local link
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.link then link = fragment.link end
    end
    test.equal(test.not_nil(link).raw_target, "Target.md")
  end)

  test.it("removes a distant reference resolution when its definition publishes", function()
    local view, buffer = make_view("[Alias][ref]\n\n[ref]: Target.md\n\nplain", "removed-reference.md")
    buffer:set_selection(5, 1)
    refresh(view)
    test.ok(wait_until(function() return visible_render_text(view, 1) == "Alias" end, 15))
    view:update()

    buffer:remove(3, 1, 3, #buffer.lines[3])
    test.equal(visible_render_text(view, 1), "Alias")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.equal(visible_render_text(view, 1), "[Alias][ref]")
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      test.equal(fragment.link, nil)
    end
  end)

  test.it("updates distant list numbers when the first number publishes", function()
    local view, buffer = make_view("1. first\n1. second\n1. third\n\nplain", "changed-list-number.md")
    buffer:set_selection(5, 1)
    refresh(view)
    view:update()
    local function marker(line)
      for _, fragment in ipairs(view:get_line_render(line).fragments or {}) do
        if fragment.ordered_list_marker then return fragment.text end
      end
    end
    test.equal(marker(3), "3.")

    buffer:apply_edits({ { line1 = 1, col1 = 1, line2 = 1, col2 = 2, text = "9" } })

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.equal(marker(3), "11.")
  end)

  test.it("matches fresh list numbering after control whitespace publishes", function(context)
    local view, buffer = make_view("9.foo\n\n1. one\n1. two\n\nplain", "control-list-number.md")
    buffer:set_selection(6, 1)
    refresh(view)
    view:update()
    for line = 1, #buffer.lines do view:get_line_screen_position(line, 1) end
    local function marker(owner, line)
      for _, fragment in ipairs(owner:get_line_render(line).fragments or {}) do
        if fragment.ordered_list_marker then return fragment.text end
      end
    end
    test.equal(marker(view, 3), "1.")
    test.equal(marker(view, 4), "2.")

    buffer:insert(1, 3, "\v")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    local fresh = Editor(buffer)
    context.cleanup = function() markdown.live_render.release(fresh, "test-cleanup") end
    fresh.size.x, fresh.size.y = view.size.x, view.size.y
    fresh:set_wrapping_enabled(false)
    refresh(fresh)
    test.equal(marker(fresh, 3), "10.")
    test.equal(marker(fresh, 4), "11.")
    test.equal(marker(view, 3), marker(fresh, 3))
    test.equal(marker(view, 4), marker(fresh, 4))
  end)

  test.it("updates a list continuation when its parent marker becomes wider", function()
    local view, buffer = make_view("1. parent\n   continuation\n\nplain", "changed-list-prefix.md")
    buffer:set_selection(4, 1)
    refresh(view)
    view:update()
    local before = view:get_col_x_offset(2, 4)

    buffer:insert(1, 1, "1000")

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.ok(view:get_col_x_offset(2, 4) > before,
      "the continuation did not follow its parent's wider marker")
    test.equal(view:get_col_x_offset(2, 4), view:get_col_x_offset(1, 8))
  end)

  test.it("updates a callout body when its header type publishes", function()
    local view, buffer = make_view(
      "> [!note] Title\n> body\n> more body\n\nplain", "changed-callout-header.md"
    )
    buffer:set_selection(5, 1)
    refresh(view)
    view:update()
    test.equal(test.not_nil(view:get_line_render(3).callout_record).canonical_type, "note")

    buffer:apply_edits({ { line1 = 1, col1 = 5, line2 = 1, col2 = 9, text = "warning" } })

    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), instance.reason)
    test.equal(test.not_nil(view:get_line_render(3).callout_record).canonical_type, "warning")
  end)

  test.it("updates a self-link when its heading target changes", function(context)
    local root = USERDIR .. PATHSEP .. "markdown-kept-link-target-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local old_projects = core.projects
    local views = {}
    context.cleanup = function()
      for _, view in ipairs(views) do markdown.live_render.release(view, "test-cleanup") end
      core.projects = old_projects
      test.ok(test.remove_tree(root))
    end
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("kept-link-target-test")
    for _, heading in ipairs({ "# Before", "Before\n------" }) do
      local view, buffer = make_view(heading .. "\n\n[[#Before|Alias]]\n\nplain",
        root .. PATHSEP .. "Source" .. (#views + 1) .. ".md")
      views[#views + 1] = view
      local link_line = #buffer.lines - 2
      buffer:set_selection(#buffer.lines, 1)
      refresh(view)
      view:update()
      local function resolution()
        for _, fragment in ipairs(view:get_line_render(link_line).fragments or {}) do
          if fragment.link_resolution then return fragment.link_resolution end
        end
      end
      test.ok(wait_until(function()
        local value = resolution()
        return value and value.status == "resolved" and not value.subtarget_missing
      end, 15))

      buffer:insert(1, #buffer.lines[1], " changed")

      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready", 15), instance.reason)
      test.ok(wait_until(function() return test.not_nil(resolution()).subtarget_missing end, 15))
    end
  end)

  test.it("invalidates fence-dependent suffix rendering when an opener is broken", function()
    local view, buffer = make_view("```\n# code\n```\n# after", "note.md")
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:insert(1, 1, "x")
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(visible_render_text(view, 2), "# code")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "code")
  end)

  test.it("applies semantic comments and escapes inside headings", function()
    local view, buffer = make_view("# visible %%hidden%% \\*literal*\nplain", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local visible = {}
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    test.equal(table.concat(visible), "visible  *literal*")
  end)

  test.it("expands active headings to editable rendered Markdown syntax", function()
    local view, buffer = make_view("## Title ##", "note.md")
    refresh(view)
    buffer:set_selection(1, 5)
    test.equal(visible_render_text(view, 1), "## Title ##")
  end)

  test.it("reveals every multi-cursor line without expanding lines between them", function()
    local view, buffer = make_view("## One\n## Two\n## Three", "note.md")
    refresh(view)
    buffer:set_selections(1, 1, 4, 1, 4)
    buffer:set_selections(2, 3, 4, 3, 4, nil, 0)

    test.equal(visible_render_text(view, 1), "## One")
    test.equal(visible_render_text(view, 2), "Two")
    test.equal(visible_render_text(view, 3), "## Three")
  end)

  test.it("freezes rendered layout for the lifetime of IME composition", function()
    local heading = "## " .. string.rep("Title with many words ", 10)
    local view, buffer = make_view(heading .. "\nbody", "note.md")
    view.size.x = 220
    view:set_wrapping_enabled(true)
    refresh(view)
    buffer:set_selection(1, 4)
    local function layout()
      local points = {}
      for _, col in ipairs({ 1, 4, 30, #heading }) do
        local _, y = view:get_line_screen_position(1, col)
        points[#points + 1] = y
      end
      return { rows = view:get_line_visual_row_count(1), points = points }
    end
    local before = layout()
    test.ok(before.rows > 1, "the heading must wrap for this layout check")
    view:on_ime_text_editing("x", 0, 0)
    local composing = layout()
    view:on_ime_text_editing("xy", 1, 0)
    test.same(layout(), composing)
    view:on_ime_text_editing("", 0, 0)
    test.same(layout(), before)
  end)

  test.it("does not live-render Markdown syntax inside code blocks", function()
    local view, buffer = make_view("```\n# Not Heading\n**not bold**\n``` not closing\n# Still Not Heading\n```\n# Heading\n", "note.md")
    buffer:set_selection(7, 1)
    refresh(view)
    test.equal(visible_render_text(view, 2), "# Not Heading")
    test.equal(visible_render_text(view, 3), "**not bold**")
    test.equal(visible_render_text(view, 5), "# Still Not Heading")
    test.equal(visible_render_text(view, 7), "# Heading")
  end)

  test.it("renders emphasis inside heading content", function()
    local view, buffer = make_view("## A **bold** and *italic* Heading\nbody", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local render_line = view:get_line_render(1)
    test.not_nil(render_line)
    local seen = {}
    for _, fragment in ipairs(view:iter_line_render_fragments(render_line)) do
      seen[fragment.text or ""] = fragment
    end
    test.not_nil(seen.bold)
    test.not_nil(seen.italic)
    test.ok(seen["**"] == nil)
    test.ok(seen["*"] == nil)
  end)

  test.it("keeps an inline construct rendered when the caret is elsewhere on its line", function()
    local view, buffer = make_view("See [[Note|Alias]]", "note.md")
    refresh(view)
    buffer:set_selection(1, 1)
    test.equal(visible_render_text(view, 1), "See Alias")
    test.equal(
      view:get_col_x_offset(1, #"See [[Note|Alias]]" + 1),
      live_body_font(view):get_width("See Alias")
    )
  end)

  test.it("reveals emphasis syntax only while the caret is within that construct", function()
    local source = "before **bold** after *italic* tail\nplain"
    local view, buffer = make_view(source, "localized-emphasis.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local inactive_width = view:get_col_x_offset(1, #(source:match("[^\n]+")) + 1)

    buffer:set_selection(1, 2)
    test.equal(visible_render_text(view, 1), "before bold after italic tail")
    test.equal(view:get_col_x_offset(1, #(source:match("[^\n]+")) + 1), inactive_width)

    buffer:set_selection(1, 11)
    test.equal(visible_render_text(view, 1), "before **bold** after italic tail")

    buffer:set_selection(1, 18)
    test.equal(visible_render_text(view, 1), "before bold after italic tail")
  end)

  test.it("reveals inline construct source at the caret position after its closing delimiter", function()
    local cases = {
      { source = "**bold**", inactive = "bold" },
      { source = "*italic*", inactive = "italic" },
      { source = "`code`", inactive = "code" },
      { source = "==mark==", inactive = "mark" },
      { source = "~~gone~~", inactive = "gone" },
      { source = "\\*", inactive = "*" },
      { source = "%%hidden%%", inactive = "" },
    }
    local lines = {}
    for _, case in ipairs(cases) do lines[#lines + 1] = case.source end
    lines[#lines + 1] = "plain"
    local view, buffer = make_view(table.concat(lines, "\n"), "right-edge-inline.md")
    buffer:set_selection(#lines, 1)
    refresh(view)

    for line, case in ipairs(cases) do
      test.equal(visible_render_text(view, line), case.inactive)
      buffer:set_selection(line, #case.source + 1)
      test.equal(visible_render_text(view, line), case.source)
    end
  end)

  test.it("reveals only constructs intersected by a nonempty selection", function()
    local view, buffer = make_view("- before **bold** after *italic*\nplain", "localized-selection.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:set_selection(1, 3, 1, 9)
    test.equal(visible_render_text(view, 1), "before bold after italic")
    local body_bullet
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.unordered_list_marker then body_bullet = fragment break end
    end
    test.not_nil(test.not_nil(body_bullet).widget)

    buffer:set_selection(1, 12, 1, 16)
    test.equal(visible_render_text(view, 1), "before **bold** after italic")
    local bold_bullet
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.unordered_list_marker then bold_bullet = fragment break end
    end
    test.not_nil(test.not_nil(bold_bullet).widget)

    buffer:set_selection(1, 1, 1, 2)
    test.equal(visible_render_text(view, 1), "- before bold after italic")
  end)

  test.it("expands active-line emphasis syntax before caret movement crosses spans", function()
    local view, buffer = make_view("This is **bold** and **more**\nnext", "note.md")
    buffer:set_selection(1, 11)
    refresh(view)
    local render_line = view:get_line_render(1)
    test.not_nil(render_line)
    local texts = {}
    for _, fragment in ipairs(view:iter_line_render_fragments(render_line)) do
      if not fragment.hidden then texts[#texts + 1] = fragment.text or "" end
    end
    test.same({ "This is ", "**", "bold", "**", " and ", "more" }, texts)
  end)

  test.it("reveals only the caret's link construct on a mixed line", function()
    local source = "See [[One|First]] and [[Two|Second]]\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(1, 9)
    refresh(view)
    local visible = {}
    for _, fragment in ipairs(view:iter_line_render_fragments(view:get_line_render(1))) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    test.equal(table.concat(visible), "See [[One|First]] and Second")
  end)

  test.it("preserves UTF-8 link source mappings across reveal transitions", function()
    local label = "éλ漢"
    local prefix, suffix = "See ", " now"
    local target = "folder/target"
    local source = prefix .. "[" .. label .. "](" .. target .. ")" .. suffix
    local buffer_text = source .. "\nnext"
    local expected_buffer_text = buffer_text .. "\n"
    local view, buffer = make_view(buffer_text, "utf8-link-boundaries.md")
    local label_col1 = test.not_nil(source:find(label, 1, true))
    local link_col1 = test.not_nil(source:find("[", 1, true))
    local link_col2 = test.not_nil(source:find(")", link_col1, true)) + 1
    local original_revision = buffer.text_revision
    local old_active = core.active_view
    core.active_view = view

    local function snapshot()
      local render_line, fragments = collect_render_fragments(view, 1)
      local cursor, link
      cursor = 1
      for _, fragment in ipairs(fragments) do
        test.equal(fragment.source_col1, cursor)
        test.ok(fragment.source_col2 >= fragment.source_col1)
        cursor = math.max(cursor, fragment.source_col2)
        if fragment.link and fragment.text == label then link = fragment end
      end
      test.equal(cursor, #source + 1)
      return render_line, fragments, test.not_nil(link)
    end

    local ok, err = pcall(function()
      buffer:set_selection(1, label_col1)
      refresh(view)
      test.equal(table.concat(buffer.lines), expected_buffer_text)
      test.equal(#buffer.lines, 2)
      test.equal(buffer.lines[1], source .. "\n")
      test.equal(buffer.lines[2], "next\n")
      test.equal(buffer.text_revision, original_revision)
      test.equal(test.not_nil(view:get_line_render(1)).source_text, source)
      test.equal(test.not_nil(view:get_line_render(2)).source_text, "next")

      local active_render, active_fragments, active_link = snapshot()
      test.equal(active_render.source_text, source)
      test.equal(active_link.source_col1, label_col1)
      test.equal(active_link.source_col2, label_col1 + #label)
      test.equal(active_link.text_source_col1, nil)
      test.equal(active_link.text_source_col2, nil)
      local active_shape = fragment_shape(active_fragments)

      buffer:set_selection(1, link_col2)
      local right_line, right_fragments, right_link = snapshot()
      test.equal(buffer:get_selection(), 1)
      local _, right_col = buffer:get_selection()
      test.equal(right_col, link_col2)
      test.equal(right_line.source_text, source)
      test.equal(visible_render_text(view, 1), source)
      test.same(active_shape, fragment_shape(right_fragments))
      test.equal(right_link.source_col1, label_col1)
      test.equal(right_link.source_col2, label_col1 + #label)

      buffer:set_selection(2, 1)
      local inactive_line, _, inactive_link = snapshot()
      test.equal(inactive_line.source_text, source)
      test.equal(visible_render_text(view, 1), prefix .. label .. suffix)
      test.equal(inactive_link.source_col1, link_col1)
      test.equal(inactive_link.source_col2, link_col2)
      test.equal(inactive_link.text_source_col1, label_col1)
      test.equal(inactive_link.text_source_col2, label_col1 + #label)

      buffer:set_selection(1, label_col1)
      local reentered_line, reentered_fragments, reentered_link = snapshot()
      test.equal(reentered_line.source_text, source)
      test.equal(visible_render_text(view, 1), source)
      test.same(active_shape, fragment_shape(reentered_fragments))
      test.equal(reentered_link.source_col1, label_col1)
      test.equal(reentered_link.source_col2, label_col1 + #label)

      local line, col = buffer:get_selection()
      test.equal(line, 1)
      test.equal(col, label_col1)
      test.equal(table.concat(buffer.lines), expected_buffer_text)
      test.equal(buffer.text_revision, original_revision)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("maps wrapped UTF-8 link rows to source byte boundaries", function()
    local label = "éλ漢"
    local target = ("folder/segment/"):rep(4) .. "target"
    local source = "See [" .. label .. "](" .. target .. ") after"
    local view, buffer = make_view(source .. "\nnext\n", "wrapped-utf8-link.md")
    view.size.x = 170
    view:set_wrapping_enabled(true)
    local label_col1 = test.not_nil(source:find(label, 1, true))
    local old_active = core.active_view
    core.active_view = view

    local ok, err = pcall(function()
      buffer:set_selection(1, label_col1)
      refresh(view)
      local render_line = test.not_nil(view:get_line_render(1))
      test.equal(render_line.source_text, source)

      local first_idx, _, row_count, first_col =
        linewrapping.get_line_idx_col_count(view, 1, 1)
      test.equal(first_col, 1)
      test.ok(row_count >= 2, "expected the link source to wrap into multiple rows")

      local starts, ends = {}, {}
      for offset = 0, row_count - 1 do
        local idx = first_idx + offset
        local line, start_col = linewrapping.get_idx_line_col(view, idx)
        local end_col = linewrapping.get_idx_visual_end_col(view, idx, 1)
        test.equal(line, 1)
        test.ok(end_col > start_col)
        test.ok(is_utf8_boundary(source, start_col), "wrapped row split inside UTF-8")
        test.ok(is_utf8_boundary(source, end_col), "wrapped row ended inside UTF-8")
        starts[#starts + 1] = start_col
        ends[#ends + 1] = end_col
      end
      test.equal(starts[1], 1)
      for index = 2, #starts do test.equal(starts[index], ends[index - 1]) end
      test.equal(ends[#ends], #source + 1)

      local function round_trip(idx, col)
        local x = view:get_col_x_offset(1, col)
        local hit_line, hit_col = linewrapping.get_line_col_from_index_and_x(view, idx, x)
        test.equal(hit_line, 1)
        test.equal(hit_col, col)
      end
      round_trip(first_idx, starts[1])
      round_trip(first_idx + row_count - 1, starts[#starts])
      round_trip(first_idx + row_count - 1, ends[#ends])
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("reserves the indicator lane for ordinary prose soft wraps", function()
    local wrapping = config.plugins.linewrapping
    local old = {
      indent = wrapping.indent,
      wrapping_indent = wrapping.wrapping_indent,
      width_override = wrapping.width_override,
    }
    local view = make_view(
      string.rep("ordinary rendered Markdown prose ", 16),
      "wrapped-prose-indent.md"
    )
    wrapping.indent = true
    wrapping.wrapping_indent = 6
    wrapping.width_override = view:get_font():get_width(string.rep("x", 36))
    view:set_wrapping_enabled(true)

    local ok, err = pcall(function()
      refresh(view)
      local _, _, rows = linewrapping.get_line_idx_col_count(view, 1)
      test.ok(rows > 1, "expected a wrapped Markdown prose fixture")
      local offset = view.wrapped_line_offsets[1] or 0
      local indicator_width = style.soft_wrap_indicator_font:get_width(
        wrapping.continuation_indicator .. " "
      )
      test.ok(offset >= indicator_width, "expected the soft-wrap indicator lane")
    end)
    wrapping.indent = old.indent
    wrapping.wrapping_indent = old.wrapping_indent
    wrapping.width_override = old.width_override
    if not ok then error(err, 0) end
  end)

  test.it("captures visible presentation before a structural edit when render caches are cold", function()
    local lines = { "# Heading", "", "Before **bold** after", "", "## Following" }
    for i = 1, 80 do lines[#lines + 1] = "plain line " .. i end
    local view, buffer = make_view(table.concat(lines, "\n"), "cold-structural-presentation.md")
    view.size.y = 1200
    view:set_wrapping_enabled(false)
    buffer:set_selection(3, #buffer.lines[3])
    refresh(view)
    view:invalidate_line_render("cold-structural-regression")
    view:invalidate_visual_metrics("cold-structural-regression")

    view:on_text_input("\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.not_nil(view:get_line_render(1), "a cold visible heading flashed as raw source")
    test.not_nil(view:get_line_render(6), "a shifted visible heading flashed as raw source")
  end)

  test.it("keeps Markdown rendered content inside its visual row after a structural edit", function()
    local lines = { "plain", "plain", "## Building UI (Swing)",
      "We ALWAYS use MigLayout for all layouts.", "plain" }
    for index = 1, 100 do lines[#lines + 1] = "background paragraph line " .. index end
    local view, buffer = make_view(
      table.concat(lines, "\n"), "structural-heading-metrics.md"
    )
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, #buffer.lines[2])
    refresh(view)
    view:get_visual_row_metric_cache()

    view:on_text_input("\n")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.equal(instance.status, "pending")
    -- The first frame after the edit can build metrics while the semantic
    -- model is pending. The later ready frame must replace those base rows.
    view:get_visual_row_metric_cache()
    test.ok(wait_status(instance, "ready"), instance.reason)

    local heading = test.not_nil(view:get_line_render(4))
    local row = view:get_visual_row(4, 1)
    local row_height = view:get_visual_row_height(row)
    local required_height = (heading.text_row_height or 0)
      + math.max(0, tonumber(heading.first_row_content_y_offset) or 0)
    test.ok(
      row_height >= required_height,
      string.format("heading row height=%s required=%s", row_height, required_height)
    )
  end)

  test.it("projects uncaptured lines requested while semantics are pending", function()
    local lines = { "start" }
    for line = 2, 199 do lines[line] = "prose line " .. line end
    lines[200] = "# Ending heading"
    local view, buffer = make_view(table.concat(lines, "\n"), "pending-offscreen.md")
    view.size.y = live_body_font(view):get_height() * 4
    buffer:set_selection(1, 6)
    refresh(view)

    view:on_text_input("!")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    view:invalidate_line_render("pending-offscreen-projection")
    test.equal(visible_render_text(view, 200), "Ending heading")
    local pending = test.not_nil(view:get_line_render(200))
    test.equal(pending.source_text, "# Ending heading")
    test.equal(pending.markdown_buffer_revision, buffer.text_revision)
  end)

  test.it("keeps multi-cursor list rows represented while semantics are pending", function()
    local view, buffer = make_view("- first\n- second\nplain", "pending-multicursor-list.md")
    buffer:set_selection(1, #buffer.lines[1])
    buffer:add_selection(2, #buffer.lines[2])
    refresh(view)
    local old_active = core.active_view
    core.active_view = view
    command.perform("core:newline")
    core.active_view = old_active

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    for line = 1, 4 do
      test.not_nil(view:get_line_render(line), "list row %d disappeared while parsing" .. line)
    end
  end)

  test.it("keeps a new Markdown list marker presented until semantics publish", function()
    local view, buffer = make_view("- item\nplain", "pending-list-marker.md")
    buffer:set_selection(2, 1)
    refresh(view)
    buffer:set_selection(1, #buffer.lines[1])
    local old_active = core.active_view
    core.active_view = view
    command.perform("core:newline")
    core.active_view = old_active

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    local pending_marker = test.not_nil(view:get_line_render(2)).fragments[1]
    test.ok(pending_marker.unordered_list_marker)
    test.not_nil(pending_marker.widget)
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local marker = test.not_nil(view:get_line_render(2)).fragments[1]
    test.ok(marker.unordered_list_marker)
    test.not_nil(marker.widget)
  end)

  test.it("keeps a split Markdown list suffix presented until semantics publish", function()
    local view, buffer = make_view("- first item\nplain", "pending-split-list.md")
    buffer:set_selection(2, 1)
    refresh(view)
    buffer:set_selection(1, 6)
    local old_active = core.active_view
    core.active_view = view
    command.perform("core:newline")
    core.active_view = old_active

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    local pending_marker
    for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
      if fragment.unordered_list_marker and fragment.widget then
        pending_marker = fragment
        break
      end
    end
    test.not_nil(pending_marker, "the pending suffix lost its list marker")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local marker
    for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
      if fragment.unordered_list_marker then marker = fragment break end
    end
    test.not_nil(marker)
    test.not_nil(marker.widget)
  end)

  test.it("keeps new task and parenthesized list markers presented while pending", function()
    local cases = {
      { source = "- [ ] item", field = "markdown_task_checkbox" },
      { source = "3) item", field = "ordered_list_marker" },
    }
    for _, item in ipairs(cases) do
      local view, buffer = make_view(item.source .. "\nplain", "pending-list-marker-types.md")
      buffer:set_selection(2, 1)
      refresh(view)
      buffer:set_selection(1, #buffer.lines[1])
      local old_active = core.active_view
      core.active_view = view
      command.perform("core:newline")
      core.active_view = old_active

      test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
      local pending_marker
      for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
        if fragment[item.field] then pending_marker = fragment break end
      end
      test.not_nil(pending_marker, "pending marker missing for " .. item.source)
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)
      local marker
      for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
        if fragment[item.field] then marker = fragment break end
      end
      test.not_nil(marker, "published marker missing for " .. item.source)
    end
  end)

  test.it("keeps Markdown list rows presented through rapid editing", function()
    local source_lines = { "- [ ] ", "plain" }
    for index = 1, 1000 do
      source_lines[#source_lines + 1] = "background paragraph line " .. index
    end
    local view, buffer = make_view(
      table.concat(source_lines, "\n"), "pending-rapid-list-editing.md"
    )
    view.size.y = 400
    buffer:set_selection(2, 1)
    refresh(view)
    test.not_nil(markdown_model.peek(buffer)).diagnostics.last_total_ms = math.huge
    local old_active = core.active_view
    core.active_view = view

    local ok, err = pcall(function()
      local function assert_rows(label, last_line)
        for line = 1, last_line do
          test.not_nil(
            view:get_line_render(line),
            string.format("%s: line %d fell back to raw source", label, line)
          )
        end
        local raw = view.__markdown_live_owner
          and view.__markdown_live_owner.raw_fallback_record
        local visible_line1, visible_line2 = view:get_visible_line_range()
        local raw_detail = raw and string.format(
          " count=%s range=%s-%s visible=%s-%s",
          tostring(raw.count), tostring(raw.line1), tostring(raw.line2),
          tostring(visible_line1), tostring(visible_line2)
        ) or ""
        test.equal(raw, nil, label .. ": recorded a raw fallback" .. raw_detail)
      end

      local function type_text(text, last_line)
        for index = 1, #text do
          test.equal(view:on_text_input(text:sub(index, index)), true)
          assert_rows("typing character " .. index, last_line)
          coroutine.yield(0.01)
          assert_rows("frame after character " .. index, last_line)
        end
      end

      buffer:set_selection(1, 7)
      type_text("first", 2)
      autocomplete.close()
      core.active_view = view
      test.ok(command.perform("core:newline"), "first Enter was not handled")
      assert_rows("first Enter", 3)
      coroutine.yield(0.01)
      assert_rows("frame after first Enter", 3)

      type_text("more", 3)
      autocomplete.close()
      core.active_view = view
      test.ok(command.perform("core:newline"), "second Enter was not handled")
      assert_rows("second Enter", 4)
      coroutine.yield(0.01)
      assert_rows("frame after second Enter", 4)

      test.equal(command.perform("core:indent"), true)
      assert_rows("indent at new task content start", 4)
      coroutine.yield(0.01)
      assert_rows("frame after indent", 4)
      type_text("nested", 4)
      assert_rows("typing nested item", 4)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("keeps ordered list geometry stable while typing", function()
    local source = table.concat({
      "1. Crea una carpeta",
      "2. Crea una carpeta 01_originales_pdf para guardar los PDF originales.",
    }, "\n")
    local view, buffer = make_view(source, "pending-ordered-list-geometry.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(1, #buffer.lines[1] + 1)
    refresh(view)

    local body_col = 4
    local body_x = view:get_col_x_offset(1, body_col)
    test.equal(view:on_text_input("x"), true)
    test.equal(
      view:get_col_x_offset(1, body_col), body_x,
      "typing changed the ordered list content x-position"
    )
  end)

  test.it("keeps nested task rows presented after pressing Enter", function()
    local source_lines = {
      "- [ ] Si se hace picking con el qr, seleccionará la línea y meterá las unidades a recibir",
      "- [ ] Si no se hace picking",
      "    - [ ] test",
      "    - [ ] test",
      "    - [ ] ",
      "    - [ ] suffix task",
    }
    for index = 1, 1000 do
      source_lines[#source_lines + 1] = "background paragraph line " .. index
    end
    local source = table.concat(source_lines, "\n")
    local view, buffer = make_view(source, "pending-nested-task-enter.md")
    view.size.y = view:get_line_height() * 2
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)
    refresh(view)
    buffer:set_selection(5, #buffer.lines[5])
    view:scroll_to_make_visible(5, #buffer.lines[5])
    local old_active = core.active_view
    core.active_view = view

    local ok, err = pcall(function()
      local function checkbox_x(line)
        local render = test.not_nil(view:get_line_render(line))
        for _, fragment in ipairs(render.fragments or {}) do
          if fragment.markdown_task_checkbox and fragment.widget then
            local old_draw_rounded_rect = renderer.draw_rounded_rect
            local x
            renderer.draw_rounded_rect = function(box_x)
              x = x or box_x
            end
            local drew, draw_error = pcall(
              fragment.widget.draw, fragment.widget, fragment,
              0, 0, view:get_line_height()
            )
            renderer.draw_rounded_rect = old_draw_rounded_rect
            test.ok(drew, draw_error)
            return test.not_nil(x)
          end
        end
        error("line " .. line .. " has no checkbox widget")
      end

      local function draw_frame()
        local old_draw_rect = renderer.draw_rect
        local old_draw_rounded_rect = renderer.draw_rounded_rect
        local old_draw_text = renderer.draw_text
        local old_push_clip_rect = core.push_clip_rect
        local old_pop_clip_rect = core.pop_clip_rect
        local drawn = {}
        renderer.draw_rect = function() end
        renderer.draw_rounded_rect = function() end
        renderer.draw_text = function(font, text, x)
          drawn[#drawn + 1] = text
          return x + (font and font:get_width(text) or 0)
        end
        core.push_clip_rect = function() end
        core.pop_clip_rect = function() end
        local drew, draw_error = pcall(view.draw, view)
        renderer.draw_rect = old_draw_rect
        renderer.draw_rounded_rect = old_draw_rounded_rect
        renderer.draw_text = old_draw_text
        core.push_clip_rect = old_push_clip_rect
        core.pop_clip_rect = old_pop_clip_rect
        return drew, draw_error, drawn
      end

      local function assert_presented(label)
        local drew, draw_error, drawn = draw_frame()
        test.ok(drew, label .. " draw failed: " .. tostring(draw_error))
        for line = 1, 6 do
          test.not_nil(
            view:get_line_render(line),
            string.format("%s: line %d fell back to raw source", label, line)
          )
        end
        local raw = view.__markdown_live_owner
          and view.__markdown_live_owner.raw_fallback_record
        test.equal(raw, nil, raw and string.format(
          "%s recorded raw fallback count=%d range=%d-%d scan_pending=%s",
          label, raw.count, raw.line1, raw.line2,
          tostring(view:is_horizontal_extent_scan_pending())
        ) or label .. " recorded a raw fallback")
      end

      assert_presented("before Enter")
      local nested_checkbox_x = checkbox_x(3)
      test.equal(command.perform("core:newline"), true)
      assert_presented("immediate after Enter")
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)
      local cursor_line, cursor_col = buffer:get_selection()
      view:scroll_to_make_visible(cursor_line, cursor_col)
      view:get_h_scrollable_size()
      view.draw_overlay = function() end
      assert_presented("after Enter")
      for line = 3, 4 do
        local render = test.not_nil(view:get_line_render(line))
        local checkbox
        for _, fragment in ipairs(render.fragments or {}) do
          if fragment.markdown_task_checkbox then checkbox = fragment break end
        end
        test.not_nil(checkbox, string.format(
          "line %d lost its task checkbox after Enter", line
        ))
        test.equal(
          checkbox_x(line), nested_checkbox_x,
          string.format("line %d checkbox jumped horizontally after Enter", line)
        )
      end
      coroutine.yield(0.01)
      assert_presented("frame after Enter")
      for frame = 1, 4 do
        coroutine.yield(0.01)
        assert_presented("frame after Enter " .. frame)
      end
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("does not reveal neighboring task markers when completing an empty task", function()
    local view, buffer = make_view(table.concat({
      "- [ ] informar FechaSuAlbaran. Obligado",
      "- [ ] informar SuAlbaranNo Obligado",
      "- [ ]",
      "## Albaranes.",
      "```sql",
      "select CodigoEmpresa from CabeceraAlbaranProveedor",
      "```",
    }, "\n"), "task-reveal-isolation.md")
    buffer:set_selection(3, 6)
    refresh(view)
    local old_active = core.active_view
    core.active_view = view

    local ok, err = pcall(function()
      for char in ("- [ ]"):gmatch(".") do
        test.equal(view:on_text_input(char), true)
      end
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)

      for line = 1, 2 do
        local _, fragments = collect_render_fragments(view, line)
        local checkbox, source_marker
        for _, fragment in ipairs(fragments) do
          checkbox = checkbox or fragment.markdown_task_checkbox
          source_marker = source_marker or fragment.markdown_task_source_marker
        end
        test.ok(checkbox, string.format(
          "line %d lost its checkbox when another task marker was completed", line
        ))
        test.equal(source_marker, nil, string.format(
          "line %d revealed another task's source marker", line
        ))
        test.equal(visible_render_text(view, line):find("[ ]", 1, true), nil)
      end
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("keeps a following heading's pending metric stable during an incomplete list marker", function()
    local view, buffer = make_view(table.concat({
      "- [ ] informar FechaSuAlbaran. Obligado",
      "- [ ] informar SuAlbaranNo Obligado",
      "- [ ]",
      "## Albaranes.",
      "```sql",
      "select CodigoEmpresa from CabeceraAlbaranProveedor",
      "```",
    }, "\n"), "task-heading-metric-stability.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(3, 6)
    refresh(view)
    local old_active = core.active_view
    core.active_view = view

    local function heading_provider_height()
      for _, entry in ipairs(view:visual_metric_provider_entries()) do
        if entry.id == "markdown-live" and entry.provider.line_height then
          return entry.provider:line_height(view, 4, { row_in_line = 1 })
        end
      end
    end

    local ok, err = pcall(function()
      buffer:set_selection(3, 1, 3, 6)
      test.equal(command.perform("core:backspace"), true)
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)

      local expected_height = test.not_nil(heading_provider_height())
      test.equal(view:on_text_input("-"), true)
      test.equal(instance.status, "pending")
      test.equal(
        heading_provider_height(), expected_height,
        "the provisional heading metric dropped while the parser was pending"
      )
      test.ok(wait_status(instance, "ready"), instance.reason)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("aligns Markdown continuation text with task content", function()
    local view, buffer = make_view(
      "- [ ] task\n  continuation\nplain",
      "list-continuation-alignment.md"
    )
    buffer:set_selection(3, 1)
    refresh(view)

    local task_x = view:get_col_x_offset(1, 7)
    local continuation_x = view:get_col_x_offset(2, 3)
    test.ok(
      math.abs(task_x - continuation_x) < 0.1,
      string.format("task content x=%.2f continuation x=%.2f", task_x, continuation_x)
    )
  end)

  test.it("keeps a formatted row stable when one edit crosses rendered fragments", function()
    local view, buffer = make_view("Before **bold** after\nplain", "pending-cross-fragment.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)
    refresh(view)
    buffer:set_selection(1, 11, 1, 17)
    view:on_text_input("replacement")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.not_nil(view:get_line_render(1), "the edited row flashed as raw source")
  end)

  test.it("keeps ordinary prose presented through typing, line edits, paste, and undo", function()
    local view, buffer = make_view(
      "First paragraph with ordinary words.\nSecond paragraph stays visible.\nplain",
      "pending-prose-editing.md"
    )
    view:set_wrapping_enabled(true)
    buffer:set_selection(3, 1)
    refresh(view)
    local old_active = core.active_view
    core.active_view = view

    local ok, err = pcall(function()
      local function assert_presented(label)
        local first, last = view:get_visible_line_range()
        for line = first, last do
          local render = test.not_nil(
            view:get_line_render(line),
            string.format("%s: line %d fell through to raw source", label, line)
          )
          test.ok(
            render.markdown_provenance ~= "unavailable",
            string.format("%s: line %d used unavailable source", label, line)
          )
        end
      end
      local function publish()
        local instance = test.not_nil(markdown_model.peek(buffer))
        test.ok(wait_status(instance, "ready"), instance.reason)
      end

      buffer:set_selection(1, 6)
      test.equal(view:on_text_input(" edited"), true)
      assert_presented("typing")
      publish()

      buffer:set_selection(1, 13)
      test.equal(command.perform("core:newline"), true)
      assert_presented("Enter")
      publish()

      local line, _ = buffer:get_selection()
      buffer:set_selection(line, 1)
      test.equal(command.perform("core:backspace"), true)
      assert_presented("Backspace")
      publish()

      buffer:set_selection(2, 8)
      local pasted = {}
      for index = 1, 10 do pasted[index] = "pasted prose " .. index end
      test.equal(view:on_text_input(table.concat(pasted, "\n")), true)
      assert_presented("paste")
      publish()

      test.equal(command.perform("core:undo"), true)
      assert_presented("undo")
      publish()
      test.equal(command.perform("core:redo"), true)
      assert_presented("redo")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("keeps a paragraph rendered when deleting its following blank line", function()
    local view, buffer = make_view(
      "A paragraph that must remain in the Live Preview font.\n\nFollowing paragraph.\n",
      "paragraph-line-join.md"
    )
    buffer:set_selection(2, 1)
    refresh(view)
    test.not_nil(view:get_line_render(1))

    buffer:remove(1, #buffer.lines[1], 2, 1)

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.not_nil(
      view:get_line_render(1),
      "the retained paragraph flashed as raw source after joining the blank line"
    )
  end)

  test.it("retains unrelated visible rows during a local block-context edit", function()
    local lines = { "- [ ] item", "- [ ] " }
    for line = 3, 12 do lines[line] = "plain " .. line end
    lines[13] = "### Unrelated heading"
    local view, buffer = make_view(table.concat(lines, "\n"), "local-context-retention.md")
    view.size.y = 1200
    buffer:set_selection(2, 1)
    refresh(view)
    test.equal(visible_render_text(view, 13), "Unrelated heading")
    local before = test.not_nil(view:get_line_render(13))

    buffer:remove(2, 1, 2, #buffer.lines[2])

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(view:get_line_render(13), before)
    test.equal(visible_render_text(view, 13), "Unrelated heading")
  end)

  test.it("retains prose until new fence semantics publish", function()
    local view, buffer = make_view("before\n*italic*\nafter\n", "new-fence-context.md")
    buffer:set_selection(1, 1)
    refresh(view)
    test.equal(visible_render_text(view, 2), "italic")

    buffer:insert(2, 1, "```lua\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(
      visible_render_text(view, 3), "italic"
    )
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 3), "*italic*")
  end)

  test.it("retains prose until new math semantics publish", function()
    local view, buffer = make_view("before\n*value*\n$$\nafter", "new-math-context.md")
    buffer:set_selection(4, 1)
    refresh(view)
    test.equal(visible_render_text(view, 2), "value")

    buffer:insert(2, 1, "$$\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(
      visible_render_text(view, 3), "value"
    )
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 3), "*value*")
  end)

  test.it("retains prose until new frontmatter semantics publish", function()
    local view, buffer = make_view("key: *value*\n---\n# Heading", "new-frontmatter.md")
    buffer:set_selection(3, 1)
    refresh(view)
    test.equal(visible_render_text(view, 1), "key: value")

    buffer:insert(1, 1, "---\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(
      visible_render_text(view, 2), "key: value"
    )
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 2), "key: *value*")
  end)

  test.it("retains prose until new HTML block semantics publish", function()
    local view, buffer = make_view("before\n*value*\n</div>\nafter", "new-html-block.md")
    buffer:set_selection(4, 1)
    refresh(view)
    test.equal(visible_render_text(view, 2), "value")

    buffer:insert(2, 1, "<div>\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(
      visible_render_text(view, 3), "value"
    )
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(visible_render_text(view, 3), "*value*")
  end)

  test.it("keeps fenced-code geometry after a structural edit above it", function()
    local view, buffer = make_view(
      "before\n\n```lua\nprint('ok')\n```\nafter",
      "shifted-fence-background.md"
    )
    buffer:set_selection(6, 1)
    refresh(view)

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then
        markdown_decoration = entry.provider
        break
      end
    end
    markdown_decoration = test.not_nil(markdown_decoration)
    test.equal(
      markdown_decoration:line_background(view, 4),
      style.markdown_live_code_background
    )
    local code_x_offset = test.not_nil(view:get_line_render(4)).x_offset
    view:invalidate_line_render("cold-shifted-fence")

    buffer:insert(1, 1, "inserted\n")

    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(
      markdown_decoration:line_background(view, 5),
      style.markdown_live_code_background,
      "the transaction-mapped fence lost its code background while semantics were pending"
    )
    test.equal(
      visible_render_text(view, 4), "```lua",
      "the uncached opening fence did not show current source"
    )
    test.equal(
      visible_render_text(view, 6), "```",
      "the uncached closing fence did not show current source"
    )
    test.equal(
      test.not_nil(view:get_line_render(5)).x_offset, code_x_offset,
      string.format(
        "the shifted fenced-code body jumped horizontally while semantics were pending: %s -> %s",
        tostring(code_x_offset),
        tostring(test.not_nil(view:get_line_render(5)).x_offset)
      )
    )
    test.equal(markdown_decoration:line_background(view, 7), nil)
  end)

  test.it("reveals a Wikilink at the caret position after its closing brackets", function()
    local source = "[[APPi-Sage]]"
    local view, buffer = make_view(source .. "\nplain", "right-edge-link.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:set_selection(1, #source + 1)

    test.equal(visible_render_text(view, 1), source)
  end)

  test.it("reveals heading markers with a nested inline construct", function()
    local source = "# Head **bold** tail\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(1, 11)
    refresh(view)
    local visible = {}
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    test.equal(table.concat(visible), "# Head **bold** tail")
  end)

  test.it("renders semantic code, highlight, strikethrough, and escapes", function()
    local source = "`code` ==mark== ~~gone~~ and \\*literal*\nother"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local render_line = test.not_nil(view:get_line_render(1))
    local seen = {}
    for _, fragment in ipairs(render_line.fragments or {}) do
      seen[fragment.text or ""] = fragment
    end
    test.not_nil(seen.code)
    test.not_nil(seen.code.background)
    test.not_nil(seen.mark)
    test.not_nil(seen.mark.background)
    test.equal(seen.gone.strikethrough, true)
    test.not_nil(seen["*"])
  end)

  test.it("keeps fenced and heading-looking lines hidden inside comments", function()
    local source = "%%\n```\n# hidden heading\n```\n%%\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(6, 1)
    refresh(view)
    test.equal(view:get_col_x_offset(2, #"```" + 1), 0)
    test.equal(view:get_col_x_offset(3, #"# hidden heading" + 1), 0)
    test.equal(view:get_col_x_offset(4, #"```" + 1), 0)
  end)

  test.it("composes active comment markers with enclosing formatting", function()
    local source = "**before %%hide%% after**\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(1, 13)
    refresh(view)
    local marker, content
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.text and fragment.text:find("%", 1, true) then marker = fragment end
      if fragment.text == "hide" then content = fragment end
    end
    test.not_nil(marker)
    test.not_nil(content)
  end)

  test.it("reveals and re-hides every line of a multiline comment construct", function()
    local source = "%%one\nmiddle\nend%%\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(1, 3)
    refresh(view)
    test.equal(
      view:get_col_x_offset(2, #"middle" + 1), live_body_font(view):get_width("middle")
    )
    buffer:set_selection(4, 1)
    test.equal(view:get_col_x_offset(2, #"middle" + 1), 0)
  end)

  test.it("hides multiline comments until a touched line reveals source", function()
    local source = "before %%hidden\nstill hidden%% after\nother"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(3, 1)
    refresh(view)
    local function visible_text(line)
      local out = {}
      for _, fragment in ipairs(view:iter_line_render_fragments(view:get_line_render(line))) do
        if not fragment.hidden then out[#out + 1] = fragment.text or "" end
      end
      return table.concat(out)
    end
    test.equal(visible_text(1), "before ")
    test.equal(visible_text(2), " after")
    buffer:set_selection(1, 10)
    test.equal(
      view:get_col_x_offset(1, #"before %%hidden" + 1),
      live_body_font(view):get_width("before %%hidden")
    )
  end)

  test.it("removes the line-number lane only while presenting Live Preview", function()
    local view, buffer = make_view("# Heading\nbody", "live-preview-gutter.md")
    view.show_line_numbers = true
    buffer:set_selection(2, 1)
    refresh(view)

    local live_gutter = view:get_gutter_width()
    markdown.live_render.set_source_mode(view, true, "test-gutter")
    local source_gutter = view:get_gutter_width()
    test.ok(live_gutter < source_gutter)
    test.ok(
      math.abs(
        source_gutter - live_gutter - view:get_line_number_gutter_width()
      ) < 0.01
    )
  end)

  test.it("hides closing ATX heading markers", function()
    local view, buffer = make_view("# Title #\nbody", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    test.equal(view:get_col_x_offset(1, #"# Title #" + 1), view:get_col_x_offset(1, #"# Title" + 1))
    test.ok(view:get_col_x_offset(1, #"# Title #" + 1) < view:get_font():get_width("# Title #"))
  end)

  test.it("composes enclosing formatting with decoded links", function()
    local view, buffer = make_view("**[Label](target.md)**\nplain", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local link
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.text == "Label" then link = fragment end
    end
    link = test.not_nil(link)
    test.not_nil(link.link_resolution)
    test.not_nil(link.semantic_id)
    test.equal(visible_render_text(view, 1), "Label")
  end)

  test.it("renders decoded semantic links inside headings", function()
    local view, buffer = make_view("# [Label](target.md)\nplain", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local visible = {}
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    test.equal(table.concat(visible), "Label")
  end)

  test.it("keeps visible raw source around links overlapping comments", function()
    for _, case in ipairs({
      { "[visible %%hidden%% tail](target.md)", "[visible  tail](target.md)" },
      { "[visible %%hidden%% tail][ref]", "[visible  tail][ref]" },
    }) do
      local view, buffer = make_view(case[1] .. "\nplain\n\n[ref]: target.md", "note.md")
      buffer:set_selection(2, 1)
      refresh(view)
      test.equal(visible_render_text(view, 1), case[2])
    end
  end)

  test.it("preserves empty semantic Markdown labels as full targets", function()
    local source = "[](folder/target.md)\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    test.equal(
      view:get_col_x_offset(1, #"[](folder/target.md)" + 1),
      live_body_font(view):get_width("folder/target.md")
    )
  end)

  test.it("does not take the image-only path through comments", function()
    local source = "![Alt %%hidden%% tail](foo.png)\nplain"
    local view, buffer = make_view(source, "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local visible = {}
    for _, fragment in ipairs(view:iter_line_render_fragments(view:get_line_render(1))) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    test.equal(table.concat(visible), "![Alt  tail](foo.png)")
  end)

  test.it("renders wikilink aliases when inactive and raw syntax when active", function()
    local view, buffer = make_view("See [[Note|Alias]]\nother", "note.md")
    buffer:set_selection(1, 1)
    refresh(view)
    buffer:set_selection(2, 1)

    local alias_width = live_body_font(view):get_width("See Alias")
    test.equal(view:get_col_x_offset(1, #"See [[Note|Alias]]" + 1), alias_width)

    buffer:set_selection(1, 7)
    local raw_width = live_body_font(view):get_width("See [[Note|Alias]]")
    test.equal(view:get_col_x_offset(1, #"See [[Note|Alias]]" + 1), raw_width)
  end)

  test.it("opens resolved links by command and left-click with navigation targets", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-open-link-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local target_path = root .. PATHSEP .. "Target.md"
    local source_path = root .. PATHSEP .. "Source.md"
    local fp = test.not_nil(io.open(target_path, "wb"))
    fp:write("# Heading\n")
    fp:close()
    local old_projects = core.projects
    core.projects = { Project(root) }
    local index = markdown.vault_index.get_index(root):rebuild("ui-open-link")
    local view, buffer = make_view("[[Target#Heading]]\nplain", source_path)
    buffer:set_selection(1, 5)
    refresh(view)
    test.equal(index.status, "ready")
    local old_active, old_open_file = core.active_view, core.open_file
    local opened, location
    core.active_view = view
    core.open_file = function(path, options)
      opened = path
      location = options
      return {}
    end
    local ok, err = pcall(function()
      test.equal(command.perform("markdown:open_link"), true)
      test.ok(wait_until(function() return opened ~= nil end, 10))
      test.equal(opened, common.normalize_path(target_path))
      test.same(location, { line = 1, col = 1 })

      opened = nil
      buffer:set_selection(2, 1)
      local x, y = view:get_line_screen_position(1)
      view:on_mouse_pressed("left", x + 2, y + 2, 1)
      test.ok(wait_until(function() return opened ~= nil end, 10))
      test.equal(opened, common.normalize_path(target_path))

      local target_buffer = core.buffer_registry:find(target_path)
      if target_buffer then core.buffer_registry:remove(target_buffer, true) end
      os.remove(target_path)
      opened = nil
      buffer:set_selection(1, 5)
      test.equal(command.perform("markdown:open_link"), true)
      test.equal(opened, nil)
      test.ok(common.mkdirp(target_path))
      test.equal(command.perform("markdown:open_link"), true)
      test.equal(opened, nil)
    end)
    core.open_file, core.active_view = old_open_file, old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("opens resolved Obsidian unsupported-file links in the system application", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-open-unsupported-" .. system.get_process_id()
    test.ok(common.mkdirp(root .. PATHSEP .. ".obsidian"))
    test.ok(common.mkdirp(root .. PATHSEP .. "attachments"))
    local app = test.not_nil(io.open(root .. PATHSEP .. ".obsidian" .. PATHSEP .. "app.json", "wb"))
    app:write([[{"showUnsupportedFiles":true}]])
    app:close()
    local target_path = root .. PATHSEP .. "attachments" .. PATHSEP .. "NO CONSUMOS .msg"
    local fp = test.not_nil(io.open(target_path, "wb"))
    fp:write("message")
    fp:close()
    local source_path = root .. PATHSEP .. "Source.md"
    local old_projects = core.projects
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("ui-open-unsupported-link")
    local view, buffer = make_view("[[NO CONSUMOS .msg]]\n", source_path)
    buffer:set_selection(1, 5)
    refresh(view)
    local old_active = core.active_view
    local old_open_in_system = common.open_in_system
    local old_open_file = core.open_file
    local opened_in_system, opened_in_editor
    core.active_view = view
    common.open_in_system = function(path) opened_in_system = path return true end
    core.open_file = function(path) opened_in_editor = path end
    local ok, err = pcall(function()
      test.equal(command.perform("markdown:open_link"), true)
      test.equal(opened_in_system, common.normalize_path(target_path))
      test.equal(opened_in_editor, nil)
    end)
    common.open_in_system = old_open_in_system
    core.open_file = old_open_file
    core.active_view = old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("refuses unsafe URI schemes in Markdown links", function()
    local previous_open = common.open_in_system
    local opened = {}
    common.open_in_system = function(path) opened[#opened + 1] = path return true end
    local ok, err = pcall(function()
      for _, target in ipairs({ "search-ms:query=tool", "ms-settings:appsfeatures", "javascript:alert(1)", "shell:AppsFolder",
        "file:///C:/tool.exe%00.pdf", "file:///C:/tool.exe::$DATA", "file://./C:/tool.exe" }) do
        local view, buffer = make_view("[link](" .. target .. ")\n", "unsafe-link.md")
        buffer:set_selection(1, 3)
        refresh(view)
        test.not_ok(markdown.live_render.open_link(view), target)
      end
      test.equal(#opened, 0)
      for _, target in ipairs({ "https://example.test/?a=1#part", "HTTP://example.test/", "mailto:test@example.test" }) do
        local view, buffer = make_view("[link](" .. target .. ")\n", "safe-link.md")
        buffer:set_selection(1, 3)
        refresh(view)
        test.ok(markdown.live_render.open_link(view), target)
        test.equal(opened[#opened], target)
      end
    end)
    common.open_in_system = previous_open
    if not ok then error(err, 0) end
  end)

  test.it("asks before system opening executable Markdown targets", function()
    local folder = USERDIR .. PATHSEP .. "markdown-link-programs-" .. system.get_process_id()
    local root = folder .. PATHSEP .. "vault"
    test.ok(common.mkdirp(root .. PATHSEP .. ".obsidian"))
    local app = assert(io.open(root .. PATHSEP .. ".obsidian" .. PATHSEP .. "app.json", "wb"))
    app:write([[{"showUnsupportedFiles":true}]])
    app:close()
    for _, name in ipairs({ "tool.bat", "tool.EXE", "tool.lnk", "tool.url", "tool.ps1" }) do
      local file = assert(io.open(root .. PATHSEP .. name, "wb"))
      file:write("not a real program")
      file:close()
    end
    local outside = folder .. PATHSEP .. "outside.cmd"
    local file = assert(io.open(outside, "wb"))
    file:write("not a real program")
    file:close()
    local old_projects, old_open = core.projects, common.open_in_system
    local old_nag, old_active = core.nag_view, core.active_view
    local old_next, old_last = core.next_active_view, core.last_active_view
    local old_cwd = system.getcwd()
    core.nag_view = require("core.nagview")()
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("link-programs")
    local opened = {}
    common.open_in_system = function(path) opened[#opened + 1] = path return true end
    local ok, err = pcall(function()
      local targets = { "tool.bat", "tool.EXE", "tool.lnk", "tool.url", "tool.ps1" }
      targets[#targets + 1] = root .. PATHSEP .. "tool.bat"
      targets[#targets + 1] = outside
      targets[#targets + 1] = require("core.lsp.uri").path_to_uri(root .. PATHSEP .. "tool.EXE"):gsub("EXE$", "%%45XE")
      targets[#targets + 1] = require("core.lsp.uri").path_to_uri(root .. PATHSEP .. "tool.EXE") .. "%2e%20"
      for _, target in ipairs(targets) do
        local view, buffer = make_view("[[" .. target .. "]]\n", root .. PATHSEP .. "Source.md")
        buffer:set_selection(1, 4)
        refresh(view)
        core.active_view, core.next_active_view = view, nil
        test.ok(markdown.live_render.open_link(view), target)
        test.equal(#opened, 0, target)
        test.ok(core.nag_view.visible, target)
        test.ok(command.perform("core:select_dialog_no"))
        test.equal(#opened, 0)
        test.not_ok(core.nag_view.visible, target)
      end
      local view, buffer = make_view("[[tool.bat]]\n", root .. PATHSEP .. "Source.md")
      buffer:set_selection(1, 4)
      refresh(view)
      core.active_view, core.next_active_view = view, nil
      test.ok(markdown.live_render.open_link(view))
      for i, option in ipairs(core.nag_view.options) do
        if option.action == "open" then core.nag_view:change_hovered(i) end
      end
      test.ok(command.perform("core:select_dialog_entry"))
      test.equal(#opened, 1)
      test.ok(common.path_equals(opened[1], root .. PATHSEP .. "tool.bat"))
      test.ok(markdown.live_render.open_link(view))
      test.ok(core.nag_view.visible)
      test.ok(command.perform("core:select_dialog_no"))
      test.equal(#opened, 1)
    end)
    core.nag_view.queue = {}
    if core.nag_view.visible then core.nag_view:next() end
    core.nag_view, core.active_view = old_nag, old_active
    core.next_active_view, core.last_active_view = old_next, old_last
    core.projects, common.open_in_system = old_projects, old_open
    system.chdir(old_cwd)
    test.ok(test.remove_tree(folder))
    if not ok then error(err, 0) end
  end)

  test.it("publishes semantic link POIs for generic navigation and activation", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-link-poi-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local target_path = root .. PATHSEP .. "Target.md"
    local source_path = root .. PATHSEP .. "Source.md"
    local fp = test.not_nil(io.open(target_path, "wb"))
    fp:write("# Heading\n")
    fp:close()
    local old_projects = core.projects
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("ui-link-poi")
    local view, buffer = make_view("prefix [[Target#Heading]] and `[[Target]]`\n", source_path)
    buffer:set_selection(1, 1)
    refresh(view)
    local points = view:get_points_of_interest()
    test.equal(#points, 1)
    test.equal(points[1].kind, "markdown-link")
    test.equal(points[1].text_bounds, true)
    local old_active, old_open_file = core.active_view, core.open_file
    local opened
    core.active_view = view
    core.open_file = function(path) opened = path return {
      set_selection_state = function() end,
      scroll_to_line = function() end,
    } end
    local ok, err = pcall(function()
      test.equal(command.perform("core:next_point_of_interest"), true)
      test.equal(command.perform("core:activate_point_of_interest"), true)
      test.ok(wait_until(function() return opened ~= nil end, 10))
      test.equal(opened, common.normalize_path(target_path))
      test.equal(markdown.live_render.detach(view), true)
      test.equal(#view:get_points_of_interest(), 0)
    end)
    core.open_file, core.active_view = old_open_file, old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("opens a link while the note index is still building", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-link-cold-" .. system.get_process_id()
    test.ok(common.mkdirp(root .. PATHSEP .. "Notes"))
    local target_path = root .. PATHSEP .. "Notes" .. PATHSEP .. "Target.md"
    local fp = test.not_nil(io.open(target_path, "wb"))
    fp:write("# Heading\n")
    fp:close()
    local old_projects = core.projects
    core.projects = { Project(root) }
    test.not_nil(require("core.project_files").list(root))
    local wait_for_snapshot, release_snapshot, restore_snapshot = hold_vault_snapshot_delivery(root)
    local old_active, old_open_file = core.active_view, core.open_file
    local opened
    core.open_file = function(path) opened = path return {} end
    local ok, err = pcall(function()
      local view, buffer = make_view("[[Target.md]]\nplain", root .. PATHSEP .. "Source.md")
      buffer:set_selection(1, 5)
      refresh(view)
      test.ok(wait_for_snapshot(15), "the vault snapshot did not reach the worker boundary")
      core.active_view = view
      test.equal(command.perform("markdown:open_link"), true)
      test.equal(opened, common.normalize_path(target_path))
      release_snapshot()
    end)
    restore_snapshot()
    core.open_file, core.active_view = old_open_file, old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("creates missing link notes where Obsidian would and opens duplicate names directly", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-link-actions-" .. system.get_process_id()
    local nested = root .. PATHSEP .. "PROYECTOS" .. PATHSEP .. "Castrosua IA"
    test.ok(common.mkdirp(root .. PATHSEP .. "a"))
    test.ok(common.mkdirp(root .. PATHSEP .. "long" .. PATHSEP .. "b"))
    test.ok(common.mkdirp(nested))
    local function write(path, text)
      local fp = test.not_nil(io.open(path, "wb")); fp:write(text); fp:close()
    end
    write(root .. PATHSEP .. "a" .. PATHSEP .. "Note.md", "# A\n")
    write(root .. PATHSEP .. "long" .. PATHSEP .. "b" .. PATHSEP .. "Note.md", "# B\n")
    local old_projects = core.projects
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("ui-link-actions")
    local old_active, old_open_file = core.active_view, core.open_file
    local opened
    core.open_file = function(path) opened = path return {} end
    local ok, err = pcall(function()
      local function create_from(text, col)
        opened = nil
        local view, buffer = make_view(text .. "\nplain", nested .. PATHSEP .. "Tareas.md")
        buffer:set_selection(1, col)
        refresh(view)
        core.active_view = view
        test.equal(command.perform("markdown:create_link_target"), true)
        return opened
      end
      local function at(...)
        return common.normalize_path(table.concat({ root, ... }, PATHSEP))
      end

      test.equal(create_from("[[PROYECTOS\\zabbix.md]]", 5), at("PROYECTOS", "zabbix.md"))
      test.equal(create_from("[[folder/New]]", 5), at("folder", "New.md"))
      test.equal(create_from("[[NewRoot]]", 4), at("NewRoot.md"))
      test.equal(create_from("[[Meeting 2024.01.05]]", 4), at("Meeting 2024.01.05.md"))
      test.equal(create_from("[[folder/Query.md?download]]", 5), at("folder", "Query.md"))
      test.equal(create_from("[[./Local]]", 5), at("PROYECTOS", "Castrosua IA", "Local.md"))
      test.equal(create_from("[[../../../../../../Outside]]", 5), nil)

      opened = nil
      local duplicate_view, duplicate_buffer = make_view("[[Note]]\nplain", root .. PATHSEP .. "DuplicateSource.md")
      duplicate_buffer:set_selection(1, 4)
      refresh(duplicate_view)
      core.active_view = duplicate_view
      test.equal(command.perform("markdown:open_link"), true)
      test.equal(opened, at("a", "Note.md"))
    end)
    core.open_file, core.active_view = old_open_file, old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("creates bare-name link notes in Obsidian's configured new-note folder", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-new-note-folder-" .. system.get_process_id()
    test.ok(common.mkdirp(root .. PATHSEP .. ".obsidian"))
    test.ok(common.mkdirp(root .. PATHSEP .. "notes"))
    test.ok(common.mkdirp(root .. PATHSEP .. "Inbox"))
    local function write(path, text)
      local fp = test.not_nil(io.open(path, "wb")); fp:write(text); fp:close()
    end
    local settings = root .. PATHSEP .. ".obsidian" .. PATHSEP .. "app.json"
    local old_projects = core.projects
    core.projects = { Project(root) }
    local old_active, old_open_file = core.active_view, core.open_file
    local opened
    core.open_file = function(path) opened = path return {} end
    local ok, err = pcall(function()
      local function create_with(app_json, text)
        write(settings, app_json)
        markdown.vault_index.get_index(root):rebuild("ui-new-note-folder")
        opened = nil
        local view, buffer = make_view(text .. "\nplain", root .. PATHSEP .. "notes" .. PATHSEP .. "Source.md")
        buffer:set_selection(1, 4)
        refresh(view)
        core.active_view = view
        test.equal(command.perform("markdown:create_link_target"), true)
        return opened
      end
      test.equal(create_with('{"newFileLocation":"current"}', "[[Here]]"),
        common.normalize_path(root .. PATHSEP .. "notes" .. PATHSEP .. "Here.md"))
      test.equal(create_with('{"newFileLocation":"folder","newFileFolderPath":"Inbox"}', "[[Filed]]"),
        common.normalize_path(root .. PATHSEP .. "Inbox" .. PATHSEP .. "Filed.md"))
      test.equal(create_with('{"newFileLocation":"folder","newFileFolderPath":"Inbox"}', "[[sub/Pathed]]"),
        common.normalize_path(root .. PATHSEP .. "sub" .. PATHSEP .. "Pathed.md"))
    end)
    core.open_file, core.active_view = old_open_file, old_active
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("previews affected rename files and confirms before rewriting", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-rename-preview-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local old_path, ref_path = root .. PATHSEP .. "Old.md", root .. PATHSEP .. "Ref.md"
    local function write(path, text)
      local fp = test.not_nil(io.open(path, "wb")); fp:write(text); fp:close()
    end
    write(old_path, "# Old\n")
    write(ref_path, "[[Old]]\n")
    local index = markdown.vault_index.get_index(root):rebuild("rename-preview-ui")
    local plan = test.not_nil(index:plan_note_rename(old_path, root .. PATHSEP .. "New.md"))
    local old_enter, old_show = core.global_prompt_bar.enter, core.nag_view.show
    local picker, confirmation
    core.global_prompt_bar.enter = function(_, label, opts) picker = { label = label, opts = opts } end
    core.nag_view.show = function(_, title, text, options, callback)
      confirmation = { title = title, text = text, options = options, callback = callback }
    end
    local ok, err = pcall(function()
      test.equal(markdown_rename_links.present(plan), true)
      test.equal(picker.label, "Markdown links affected by rename")
      local suggestions = picker.opts.suggest("")
      test.equal(#suggestions, 2)
      test.equal(suggestions[2].text, "Ref.md")
      picker.opts.submit("", suggestions[1])
      test.equal(confirmation.title, "Update Markdown Links")
      local before = test.not_nil(io.open(ref_path, "rb")); local before_text = before:read("*a"); before:close()
      test.equal(before_text, "[[Old]]\n")
      confirmation.callback({ text = "Update Links" })
      local after = test.not_nil(io.open(ref_path, "rb")); local after_text = after:read("*a"); after:close()
      test.equal(after_text, "[[New]]\n")
    end)
    core.global_prompt_bar.enter, core.nag_view.show = old_enter, old_show
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("keeps an empty task marker as a checkbox after semantic rendering", function()
    local view, buffer = make_view("- [ ] \nafter", "empty-task-render.md")
    buffer:set_selection(2, 1)
    refresh(view)

    local checkbox
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.markdown_task_checkbox then checkbox = fragment break end
    end
    test.not_nil(checkbox)
    test.equal(checkbox.text or "", "")
  end)

  test.it("renders task markers as consistent checkbox widgets without list bullets", function()
    local view, buffer = make_view("- item\n- [ ] todo\n- [x] done\n> quote\nplain", "blocks.md")
    buffer:set_selection(5, 1)
    refresh(view)
    local function fragments(line)
      local render_line = view:get_line_render(line)
      return render_line and render_line.fragments or {}
    end
    local function find_text(line, text)
      for _, fragment in ipairs(fragments(line)) do
        if fragment.text == text then return fragment end
      end
    end
    local bullet
    for _, fragment in ipairs(fragments(1)) do
      if fragment.unordered_list_marker then bullet = fragment break end
    end
    bullet = test.not_nil(bullet)
    test.not_nil(bullet.widget)
    test.equal(bullet.text or "", "")
    local function task_checkbox(line)
      local checkbox, list_bullet
      for _, fragment in ipairs(fragments(line)) do
        if fragment.markdown_task_checkbox then checkbox = fragment end
        if fragment.unordered_list_marker and fragment.widget then list_bullet = fragment end
      end
      test.equal(list_bullet, nil)
      return test.not_nil(checkbox)
    end
    local unchecked = task_checkbox(2)
    local checked = task_checkbox(3)
    test.equal(unchecked.text or "", "")
    test.equal(checked.text or "", "")
    test.not_nil(unchecked.widget)
    test.not_nil(checked.widget)
    test.equal(unchecked.width, checked.width)
    test.equal(unchecked.widget.width, checked.widget.width)
    local quote = test.not_nil(fragments(4)[1])
    test.equal(quote.text or "", "")
    test.not_nil(quote.widget)
  end)

  test.it("preserves list hierarchy across plain and task markers", function()
    local view, buffer = make_view(
      " - [ ] parent task\n - parent plain\n\t - child plain\n\t - [ ] child task\nplain",
      "list-hierarchy.md"
    )
    buffer.get_indent_info = function() return false, 1 end
    buffer:set_selection(5, 1)
    refresh(view)

    local parent_task_x = view:get_col_x_offset(1, 8)
    local parent_plain_x = view:get_col_x_offset(2, 4)
    local child_plain_x = view:get_col_x_offset(3, 5)
    local child_task_x = view:get_col_x_offset(4, 9)
    test.equal(parent_task_x, parent_plain_x)
    test.equal(child_task_x, child_plain_x)
    local indent_step = live_body_font(view):get_width(
      string.rep(" ", config.markdown_live_indent_spaces)
    )
    test.equal(child_plain_x - parent_plain_x, indent_step)
    test.equal(child_task_x - parent_task_x, indent_step)
  end)

  test.it("keeps formatted list content and source mappings through indentation", function()
    local source = "- See [[Target|Alias]] now"
    local view, buffer = make_view(
      "- Parent\n" .. source .. "\nplain",
      "pending-list-indent-link.md"
    )
    buffer:set_selection(3, 1)
    refresh(view)

    local before_body_x = view:get_col_x_offset(2, 3)
    test.equal(visible_render_text(view, 2), "See Alias now")

    buffer:set_selection(2, 3)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.ok(command.perform("core:indent"), "nested indent was not handled")
      test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")

      local indented = buffer.lines[2]:gsub("\n$", "")
      local indent = test.not_nil(indented:match("^([\t ]+)%- See"))
      test.equal(indented:sub(#indent + 1), source)
      test.equal(visible_render_text(view, 2), "See Alias now")
      local pending = test.not_nil(view:get_line_render(2))
      test.equal(pending.markdown_buffer_revision, buffer.text_revision)
      local pending_marker
      for _, fragment in ipairs(pending.fragments or {}) do
        if fragment.unordered_list_marker and fragment.widget then
          pending_marker = fragment
        end
        test.equal(fragment.on_mouse_pressed, nil)
        if fragment.widget then test.equal(fragment.widget.on_mouse_pressed, nil) end
      end
      test.not_nil(pending_marker, "the pending row lost its list marker")
      local body_col = #indent + 3
      local pending_body_x = view:get_col_x_offset(2, body_col)
      test.ok(pending_body_x > before_body_x)
      local end_col = #indented + 1
      local end_x = view:get_col_x_offset(2, end_col)
      test.equal(view:get_x_offset_col(2, end_x), end_col)

      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)
      test.equal(visible_render_text(view, 2), "See Alias now")
      local published = test.not_nil(view:get_line_render(2))
      test.equal(published.markdown_provenance, "current")
      test.equal(published.markdown_semantic_revision, buffer.text_revision)
      test.ok(
        math.abs(view:get_col_x_offset(2, body_col) - pending_body_x) < 0.5,
        "the list body moved when the indented semantics published"
      )
      local published_end_x = view:get_col_x_offset(2, end_col)
      test.equal(view:get_x_offset_col(2, published_end_x), end_col)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("toggles task checkboxes without moving the caret", function()
    local view, buffer = make_view("- [ ] todo\nplain", "task-toggle.md")
    buffer:set_selection(2, 3)
    refresh(view)
    local checkbox
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.markdown_task_checkbox then checkbox = fragment break end
    end
    checkbox = test.not_nil(checkbox)
    local selection = view:get_selection_state()

    local line_x, line_y = view:get_line_screen_position(1)
    local checkbox_x = line_x
      + view:get_line_render_col_x_offset(view:get_line_render(1), checkbox.source_col1) + 2
    test.equal(view:on_mouse_pressed("left", checkbox_x, line_y + 2, 1), true)
    test.equal(buffer.lines[1], "- [x] todo\n")
    test.same(view:get_selection_state(), selection)
    local immediate_checkbox
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.markdown_task_checkbox then immediate_checkbox = fragment break end
    end
    immediate_checkbox = test.not_nil(immediate_checkbox)
    test.equal(immediate_checkbox.checked, true)
    test.equal(immediate_checkbox.widget.checked, true)
  end)

  test.it("toggles a task checkbox on a line that also shows an image", function()
    local previous_images = config.markdown_live_render_images
    local previous_load = canvas.load_image_data
    config.markdown_live_render_images = true
    canvas.load_image_data = function()
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end
    local ok, err = pcall(function()
      local view, buffer = make_view(
        "- [ ] todo ![Logo](data:image/png;base64,iVBORw0K)\nplain",
        "task-image-toggle.md"
      )
      buffer:set_selection(2, 3)
      refresh(view)
      local render = test.not_nil(view:get_line_render(1))
      local checkbox
      for _, fragment in ipairs(render.fragments or {}) do
        if fragment.markdown_task_checkbox then checkbox = fragment break end
      end
      checkbox = test.not_nil(checkbox)
      local line_x, line_y = view:get_line_screen_position(1)
      local checkbox_x = line_x
        + view:get_line_render_col_x_offset(render, checkbox.source_col1) + 2
      local hit = view:get_render_widget_at_position(checkbox_x, line_y + 2)
      test.ok(hit and hit.fragment.markdown_task_checkbox,
        "the checkbox on the image line did not receive the hover hit")
      test.equal(view:on_mouse_pressed("left", checkbox_x, line_y + 2, 1), true)
      test.equal(buffer.lines[1], "- [x] todo ![Logo](data:image/png;base64,iVBORw0K)\n")
    end)
    config.markdown_live_render_images = previous_images
    canvas.load_image_data = previous_load
    if not ok then error(err, 0) end
  end)

  test.it("renders a toggled checkbox with its task row", function()
    local view, buffer = make_view(table.concat({
      "# Before",
      "```lua",
      "local value = true",
      "```",
      "",
      "- [ ] todo",
      "",
      "# After",
      "plain",
    }, "\n"), "task-toggle-layout.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(9, 1)
    refresh(view)

    local checkbox
    for _, fragment in ipairs(test.not_nil(view:get_line_render(6)).fragments or {}) do
      if fragment.markdown_task_checkbox then checkbox = fragment break end
    end
    checkbox = test.not_nil(checkbox)
    local line_x, line_y = view:get_line_screen_position(6)
    local checkbox_x = line_x
      + view:get_line_render_col_x_offset(view:get_line_render(6), checkbox.source_col1) + 2

    test.equal(view:on_mouse_pressed("left", checkbox_x, line_y + 2, 1), true)
    test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
    test.equal(buffer.lines[6], "- [x] todo\n")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready", 15), "the checkbox semantics did not publish")
    refresh(view)
    test.equal(visible_render_text(view, 6), "todo")
  end)

  test.it("shows a fenced edit after its Markdown parse publishes", function()
    local lines = { "```lua" }
    for index = 1, 300 do
      lines[#lines + 1] = "local value_" .. index .. " = " .. index
    end
    lines[#lines + 1] = "```"
    lines[#lines + 1] = "tail"
    local view, buffer = make_view(table.concat(lines, "\n"), "fence-edit-layout.md")
    view:set_wrapping_enabled(true)
    refresh(view)

    local edit_line = 301
    buffer:insert(edit_line, #buffer.lines[edit_line], "x")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    linewrapping.complete_async_reconstruction(view)
    test.equal(buffer.lines[edit_line], "local value_300 = 300x\n")
    test.equal(visible_render_text(view, edit_line), "local value_300 = 300x")
  end)

  test.it("reveals the complete task-list prefix when the caret enters its checkbox", function()
    local view, buffer = make_view(" - [ ] todo\nplain", "task-reveal.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:set_selection(1, 4)
    local task_source, checkbox
    for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
      if fragment.markdown_task_source_marker then task_source = fragment end
      if fragment.markdown_task_checkbox then checkbox = fragment end
    end
    task_source = test.not_nil(task_source)
    test.equal(task_source.text, "- [ ]")
    test.equal(task_source.unordered_list_source_marker, true)
    test.equal(task_source.widget, nil)
    test.equal(checkbox, nil)
  end)

  test.it("reveals the complete task-list prefix on the second Home", function()
    local view, buffer = make_view(
      "- [ ] parent\n    - [ ] test\nplain",
      "task-prefix-home.md"
    )
    buffer:set_selection(3, 1)
    refresh(view)

    buffer:set_selection(2, #buffer.lines[2])
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(command.perform("core:move_to_start_of_indentation"), true)
      test.same({ buffer:get_selection() }, { 2, 11, 2, 11 })
      test.equal(command.perform("core:move_to_start_of_indentation"), true)
      test.same({ buffer:get_selection() }, { 2, 5, 2, 5 })

      local prefix, checkbox
      for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
        if fragment.markdown_task_source_marker
          and fragment.unordered_list_source_marker
        then
          prefix = fragment
        end
        if fragment.markdown_task_checkbox then checkbox = fragment end
      end
      prefix = test.not_nil(prefix)
      test.equal(prefix.text, "- [ ]")
      test.equal(checkbox, nil)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("reveals a marker-only task after moving left from implicit content", function()
    local view, buffer = make_view(
      "- [ ] parent\n    - [ ]\n    - [ ] sibling\nplain",
      "empty-task-caret-edge.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)

    local inactive = test.not_nil(view:get_line_render(2))
    local inactive_checkbox
    for _, fragment in ipairs(inactive.fragments or {}) do
      if fragment.markdown_task_checkbox then inactive_checkbox = fragment break end
    end
    inactive_checkbox = test.not_nil(inactive_checkbox)
    local checkbox_x = view:get_line_render_col_x_offset(
      inactive, inactive_checkbox.source_col1
    ) + (inactive_checkbox.draw_x_offset or 0)

    buffer:set_selection(2, 10)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      local implicit = test.not_nil(view:get_line_render(2))
      local implicit_checkbox
      for _, fragment in ipairs(implicit.fragments or {}) do
        if fragment.markdown_task_checkbox then implicit_checkbox = fragment break end
      end
      test.not_nil(implicit_checkbox)

      test.equal(command.perform("core:move_to_previous_char"), true)
      test.same({ buffer:get_selection() }, { 2, 10, 2, 10 })
      local active = test.not_nil(view:get_line_render(2))
      local checkbox, task_source
      for _, fragment in ipairs(active.fragments or {}) do
        if fragment.markdown_task_checkbox then checkbox = fragment end
        if fragment.markdown_task_source_marker then task_source = fragment end
      end
      task_source = test.not_nil(task_source)
      test.equal(checkbox, nil)
      local task_source_x = view:get_line_render_col_x_offset(
        active, task_source.text_source_col1 or task_source.source_col1
      )
      test.equal(task_source_x, checkbox_x)
      test.equal(
        view:get_col_x_offset(2, 10),
        task_source_x + task_source.font:get_width("- [ ] ")
      )

      view:update()
      local old_draw_rect = renderer.draw_rect
      local old_draw_text = renderer.draw_text
      local old_draw_text_known_bounds = renderer.draw_text_known_bounds
      local bracket_frames = 0
      renderer.draw_rect = function(_, _, _, _, color)
        if color == style.bracketmatch_frame_color then
          bracket_frames = bracket_frames + 1
        end
      end
      renderer.draw_text = function(font, text, x, _, _, opts)
        return x + font:get_width(text, opts)
      end
      renderer.draw_text_known_bounds = function(_, _, x, _, _, _, width)
        return x + width
      end
      local draw_ok, draw_err = pcall(function()
        local x, y = view:get_line_screen_position(2)
        view:draw_line_text(2, x, y)
      end)
      renderer.draw_rect = old_draw_rect
      renderer.draw_text = old_draw_text
      renderer.draw_text_known_bounds = old_draw_text_known_bounds
      if not draw_ok then error(draw_err, 0) end
      test.equal(bracket_frames, 0)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("does not draw a bracket frame through a marker-only task checkbox", function()
    local view, buffer = make_view("- [ ]\nplain", "task-checkbox-bracket-frame.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:set_selection(1, 6)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      view:update()
      local old_draw_rect = renderer.draw_rect
      local old_draw_text = renderer.draw_text
      local old_draw_text_known_bounds = renderer.draw_text_known_bounds
      local bracket_frames = 0
      renderer.draw_rect = function(_, _, _, _, color)
        if color == style.bracketmatch_frame_color then
          bracket_frames = bracket_frames + 1
        end
      end
      renderer.draw_text = function(font, text, x, _, _, opts)
        return x + font:get_width(text, opts)
      end
      renderer.draw_text_known_bounds = function(_, _, x, _, _, _, width)
        return x + width
      end
      local draw_ok, draw_err = pcall(function()
        local x, y = view:get_line_screen_position(1)
        view:draw_line_text(1, x, y)
      end)
      renderer.draw_rect = old_draw_rect
      renderer.draw_text = old_draw_text
      renderer.draw_text_known_bounds = old_draw_text_known_bounds
      if not draw_ok then error(draw_err, 0) end
      test.equal(bracket_frames, 0)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("moves down onto implicit task content without revealing its prefix", function()
    local view, buffer = make_view(
      "- [ ] parent\n    - [ ] test\n    - [ ]\nplain",
      "empty-task-vertical-affinity.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:set_selection(2, 15)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(command.perform("core:move_to_next_line"), true)
      test.same({ buffer:get_selection() }, { 3, 10, 3, 10 })

      local checkbox, task_source
      for _, fragment in ipairs(test.not_nil(view:get_line_render(3)).fragments or {}) do
        if fragment.markdown_task_checkbox then checkbox = fragment end
        if fragment.markdown_task_source_marker then task_source = fragment end
      end
      test.not_nil(checkbox)
      test.equal(task_source, nil)

      test.equal(command.perform("core:move_to_previous_char"), true)
      test.same({ buffer:get_selection() }, { 3, 10, 3, 10 })
      local revealed_source
      for _, fragment in ipairs(test.not_nil(view:get_line_render(3)).fragments or {}) do
        if fragment.markdown_task_source_marker then revealed_source = fragment break end
      end
      test.equal(test.not_nil(revealed_source).text, "- [ ]")

      test.equal(command.perform("core:move_to_previous_char"), true)
      test.same({ buffer:get_selection() }, { 3, 9, 3, 9 })
      test.equal(command.perform("core:move_to_next_char"), true)
      test.same({ buffer:get_selection() }, { 3, 10, 3, 10 })
      local right_source
      for _, fragment in ipairs(test.not_nil(view:get_line_render(3)).fragments or {}) do
        if fragment.markdown_task_source_marker then right_source = fragment break end
      end
      test.equal(test.not_nil(right_source).text, "- [ ]")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("moves Home directly from implicit task content to the prefix start", function()
    local view, buffer = make_view(
      "- [ ] parent\n    - [ ] test\n    - [ ]\nplain",
      "empty-task-home-affinity.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:set_selection(2, 15)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(command.perform("core:move_to_next_line"), true)
      test.same({ buffer:get_selection() }, { 3, 10, 3, 10 })
      test.equal(command.perform("core:move_to_start_of_indentation"), true)
      test.same({ buffer:get_selection() }, { 3, 5, 3, 5 })

      local prefix
      for _, fragment in ipairs(test.not_nil(view:get_line_render(3)).fragments or {}) do
        if fragment.markdown_task_source_marker then prefix = fragment break end
      end
      test.equal(test.not_nil(prefix).text, "- [ ]")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("renders a checkbox while constructing a marker-only task", function()
    local view, buffer = make_view("\nplain", "construct-task-prefix.md")
    buffer:set_selection(2, 1)
    refresh(view)

    buffer:set_selection(1, 1)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      for _, input in ipairs({ "-", " ", "[", " ", "]" }) do
        test.equal(view:on_text_input(input), true)
      end
      test.equal(buffer.lines[1], "- [ ]\n")
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)

      local prefix, checkbox
      for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
        if fragment.markdown_task_source_marker then prefix = fragment end
        if fragment.markdown_task_checkbox then checkbox = fragment end
      end
      test.equal(prefix, nil)
      test.not_nil(checkbox)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("keeps a marker-only task rendered after backspacing from the next line", function()
    local view, buffer = make_view(
      "- [ ] text\n- [ ]\n\nplain",
      "empty-task-backspace-affinity.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:set_selection(3, 1)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(command.perform("core:backspace"), true)
      test.same({ buffer:get_selection() }, { 2, 6, 2, 6 })
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)

      local prefix, checkbox
      for _, fragment in ipairs(test.not_nil(view:get_line_render(2)).fragments or {}) do
        if fragment.markdown_task_source_marker then prefix = fragment end
        if fragment.markdown_task_checkbox then checkbox = fragment end
      end
      test.equal(prefix, nil)
      test.not_nil(checkbox)
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("inserts the implicit task gap before typing on a marker-only item", function()
    local view, buffer = make_view(
      "- [ ] parent\n    - [ ]\n    - [ ] sibling\nplain",
      "empty-task-implicit-gap.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)

    buffer:set_selection(2, 10)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(view:on_text_input("a"), true)
      test.equal(buffer.lines[2], "    - [ ] a\n")

      local function task_checkbox()
        for _, fragment in ipairs(
          test.not_nil(view:get_line_render(2)).fragments or {}
        ) do
          if fragment.markdown_task_checkbox then return fragment end
        end
      end

      test.not_nil(task_checkbox())
      test.equal(visible_render_text(view, 2), "a")
      local instance = test.not_nil(markdown_model.peek(buffer))
      test.ok(wait_status(instance, "ready"), instance.reason)
      test.not_nil(task_checkbox())
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("alternates the current Markdown line through list and task states", function()
    local cases = {
      { "text", "- text" },
      { "    text", "    - text" },
      { "* text", "* [ ] text" },
      { "+ [ ] text", "+ [x] text" },
      { "- [x] text", "- [ ] text" },
      { "- [X] text", "- [ ] text" },
      { "  12. text", "  - text" },
    }
    for index, case in ipairs(cases) do
      local view, buffer = make_view(case[1], "alternate-list-" .. index .. ".md")
      buffer:set_selection(1, #buffer.lines[1])
      local old_active = core.active_view
      core.active_view = view
      local ok, err = pcall(function()
        local old_col = select(2, buffer:get_selection())
        test.equal(command.perform("markdown:alternate_list_item_checkbox"), true)
        test.equal(buffer.lines[1], case[2] .. "\n")
        local new_line, new_col = buffer:get_selection()
        test.equal(new_line, 1)
        test.equal(new_col, old_col + #case[2] - #case[1])
      end)
      core.active_view = old_active
      if not ok then error(err, 0) end
    end
  end)

  test.it("selects and reveals the task-list prefix when dragging into it", function()
    local view, buffer = make_view(
      "- [ ] task body\n  continuation\nplain", "task-drag-selection.md"
    )
    buffer:set_selection(3, 1)
    refresh(view)

    local start_x, start_y = view:get_line_screen_position(1, 8)
    local finish_x, finish_y = view:get_line_screen_position(1, 1)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(command.perform("core:set_cursor", start_x, start_y + 2), true)
      view:on_mouse_moved(
        finish_x, finish_y + 2, finish_x - start_x, finish_y - start_y
      )
      view:on_mouse_released("left", finish_x, finish_y + 2)

      local line1, col1, line2, col2 = buffer:get_selection(true)
      test.same({ line1, col1, line2, col2 }, { 1, 1, 1, 8 })
      test.equal(buffer.lines[1], "- [ ] task body\n")

      local marker_source
      for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
        if fragment.markdown_task_source_marker then
          marker_source = fragment
          break
        end
      end
      test.equal(test.not_nil(marker_source).text, "- [ ]")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("presents ordered markers and hides inactive hard break source", function()
    local view, buffer = make_view("    local code\nplain\n\n1. first\n   2. nested\n\nline  \nnext\nplain", "remaining-blocks.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(9, 1)
    refresh(view)
    local ordered = test.not_nil(view:get_line_render(4))
    test.equal(ordered.fragments[1].text, "1.")
    local nested = test.not_nil(view:get_line_render(5))
    local has_nested_marker = false
    for _, fragment in ipairs(nested.fragments) do
      if fragment.text == "2." then has_nested_marker = true end
    end
    test.equal(has_nested_marker, true)
    local hard_break = test.not_nil(view:get_line_render(7))
    local break_fragment
    for _, fragment in ipairs(hard_break.fragments) do
      if fragment.hard_break then break_fragment = fragment break end
    end
    test.equal(test.not_nil(break_fragment).text, "")
    test.equal(break_fragment.hidden, true)
    test.equal(visible_render_text(view, 7), "line")
    test.equal(view:get_line_render(1), nil)
    buffer:set_selection(7, 6)
    test.equal(visible_render_text(view, 7), "line  ")
  end)

  test.it("numbers and spaces ordered list markers and reveals their source at the caret", function()
    local view, buffer = make_view(
      "1. first\n1. second\n   1. nested\n   1. nested second\n"
        .. "      continuation\n   1. nested third\n1. third\nplain\n1. restarted",
      "ordered-list-spacing.md"
    )
    buffer:set_selection(8, 1)
    refresh(view)

    local inactive = test.not_nil(view:get_line_render(2))
    local marker
    for _, fragment in ipairs(inactive.fragments or {}) do
      if fragment.ordered_list_marker then marker = fragment break end
    end
    marker = test.not_nil(marker)
    local content_x = view:get_col_x_offset(2, 4)
    test.equal(marker.text, "2.")
    test.ok(content_x >= live_body_font(view):get_width("1. "))
    local nested = test.not_nil(view:get_line_render(4))
    local nested_marker
    for _, fragment in ipairs(nested.fragments or {}) do
      if fragment.ordered_list_marker then nested_marker = fragment break end
    end
    test.equal(test.not_nil(nested_marker).text, "2.")
    test.equal(visible_render_text(view, 6):match("(%d+[.)])"), "3.")
    test.equal(visible_render_text(view, 7):match("(%d+[.)])"), "3.")
    test.equal(visible_render_text(view, 9):match("(%d+[.)])"), "1.")

    buffer:set_selection(2, 2)
    local active = test.not_nil(view:get_line_render(2))
    local source_marker
    for _, fragment in ipairs(active.fragments or {}) do
      if fragment.ordered_list_source_marker then source_marker = fragment break end
    end
    source_marker = test.not_nil(source_marker)
    test.equal(source_marker.text, "1. ")
    test.equal(view:get_col_x_offset(2, 4), content_x)
  end)

  test.it("resolves and presents full, collapsed, and shortcut reference links", function()
    local view, buffer = make_view("[Anvil buffers][buffers]\n[buffers][]\n[buffers]\n\n[buffers]: Guide.md \"Guide\"\nText[^note]\n[^note]: Footnote body\nplain", "references.md")
    buffer:set_selection(8, 1)
    refresh(view)
    view:get_line_render(1)
    local reference_deadline = system.get_time() + 5
    while system.get_time() < reference_deadline do
      local rendered = view:get_line_render(1)
      local ready = false
      for _, fragment in ipairs(rendered and rendered.fragments or {}) do
        if fragment.link and fragment.link.kind == "reference" then ready = true break end
      end
      if ready then break end
      coroutine.yield(0.01)
    end
    local expected = { "Anvil buffers", "buffers", "buffers" }
    for line = 1, 3 do
      local rendered = test.not_nil(view:get_line_render(line))
      local reference
      for _, fragment in ipairs(rendered.fragments) do
        if fragment.link and fragment.link.kind == "reference" then reference = fragment break end
      end
      reference = test.not_nil(reference)
      test.equal(reference.text, expected[line])
      test.equal(reference.link.raw_target, "Guide.md")
      test.equal(reference.link.reference_label, "buffers")
    end
    local definition = test.not_nil(view:get_line_render(5))
    test.equal(definition.fragments[1].reference_definition, "buffers")
    local footnote_reference = test.not_nil(view:get_line_render(6))
    local footnote
    for _, fragment in ipairs(footnote_reference.fragments) do
      if fragment.footnote then footnote = fragment break end
    end
    -- A footnote shows its number in the document, not its label.
    test.equal(test.not_nil(footnote).footnote, "1")
    local footnote_definition = test.not_nil(view:get_line_render(7))
    local definition_fragment
    for _, fragment in ipairs(footnote_definition.fragments) do
      if fragment.footnote_definition then definition_fragment = fragment break end
    end
    test.equal(test.not_nil(definition_fragment).footnote_definition, "note")
    buffer:set_selection(1, 4)
    local active_reference = test.not_nil(view:get_line_render(1))
    local active_link
    for _, fragment in ipairs(active_reference.fragments) do
      if fragment.link and fragment.link.kind == "reference" then active_link = fragment break end
    end
    active_link = test.not_nil(active_link)
    test.equal(active_link.text, "Anvil buffers")
  end)

  test.it("recognizes semantic Obsidian tags without treating numeric or word-bound hashes as tags", function()
    local view, buffer = make_view("text #project/anvil #123 C#code \\#escaped\nplain", "tags.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local rendered = test.not_nil(view:get_line_render(1))
    local tags = {}
    for _, fragment in ipairs(rendered.fragments) do
      if fragment.tag then tags[#tags + 1] = fragment end
    end
    test.equal(#tags, 1)
    test.equal(tags[1].text, "#project/anvil")
    test.equal(tags[1].tag, "project/anvil")
    buffer:set_selection(1, 8)
    local active = view:get_line_render(1)
    for _, fragment in ipairs(active and active.fragments or {}) do
      test.equal(fragment.tag, nil)
    end
  end)

  test.it("shows frontmatter as ordinary source", function()
    local view, buffer = make_view("---\naliases: [Example]\ntags:\n  - project/anvil\n---\n# Body", "properties.md")
    buffer:set_selection(6, 2)
    refresh(view)
    for line = 1, 5 do
      test.equal(
        view:get_line_render(line), nil,
        "frontmatter line " .. line .. " received a special render"
      )
    end

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    markdown_decoration = test.not_nil(markdown_decoration)
    for line = 1, 5 do
      test.equal(
        markdown_decoration:line_background(view, line), nil,
        "frontmatter line " .. line .. " received a special background"
      )
    end
    test.equal(markdown_decoration:line_background(view, 6), nil)

    buffer:set_selection(2, 3)
    test.equal(view:get_line_render(2), nil)
  end)

  test.it("presents semantic callout headers, bodies, and unknown-type fallbacks", function()
    local view, buffer = make_view("> [!note]+ Custom title\n> body [[Target]]\n\n> [!mystery]\n> fallback\n\nplain", "callouts.md")
    buffer:set_selection(7, 1)
    refresh(view)
    local header = test.not_nil(view:get_line_render(1))
    local callout_fragment
    for _, fragment in ipairs(header.fragments) do
      if fragment.callout_type then callout_fragment = fragment break end
    end
    callout_fragment = test.not_nil(callout_fragment)
    test.not_nil(callout_fragment.text)
    test.equal(callout_fragment.callout_type, "note")
    test.equal(callout_fragment.callout_known_type, true)

    local body = test.not_nil(view:get_line_render(2))
    local has_callout_prefix, has_link = false, false
    for _, fragment in ipairs(body.fragments) do
      has_callout_prefix = has_callout_prefix or fragment.callout_semantic_id ~= nil
      has_link = has_link or fragment.link ~= nil
    end
    test.equal(has_callout_prefix, true)
    test.equal(has_link, true)

    local unknown = test.not_nil(view:get_line_render(4))
    local unknown_fragment
    for _, fragment in ipairs(unknown.fragments) do
      if fragment.callout_type then unknown_fragment = fragment break end
    end
    unknown_fragment = test.not_nil(unknown_fragment)
    test.not_nil(unknown_fragment.text)
    test.equal(unknown_fragment.callout_known_type, false)

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    markdown_decoration = test.not_nil(markdown_decoration)
    test.equal(markdown_decoration:line_background(view, 7), nil)

    buffer:set_selection(1, 5)
    test.equal(visible_render_text(view, 1), "> [!note]+ Custom title")
  end)

  test.it("shows the callout type as the title when the header has none", function()
    local view, buffer = make_view("> [!note]\n> body\n\nplain", "callout-default-title.md")
    view.size.x = 600
    view:set_wrapping_enabled(true)
    buffer:set_selection(4, 1)
    refresh(view)
    local drawn = {}
    local old_draw_text = renderer.draw_text
    renderer.draw_text = function(font, text, x, ...)
      drawn[#drawn + 1] = text
      return x + font:get_width(text)
    end
    local ok, err = pcall(function() view:draw_line_text(1, 0, 0) end)
    renderer.draw_text = old_draw_text
    if not ok then error(err, 0) end
    test.ok(table.concat(drawn):find("Note", 1, true) ~= nil, table.concat(drawn, "|"))
  end)

  test.it("normalizes callout aliases case-insensitively and gives unknown types note appearance", function()
    local view, buffer = make_view(
      "> [!TLDR] Summary\n\n> [!Important] Important\n\n> [!CITE] Citation\n\n> [!custom-kind] Custom\n\nplain",
      "callout-types.md"
    )
    buffer:set_selection(9, 1)
    refresh(view)

    local function callout_fragment(line)
      for _, fragment in ipairs(test.not_nil(view:get_line_render(line)).fragments) do
        if fragment.callout_type then return fragment end
      end
    end

    local abstract = test.not_nil(callout_fragment(1))
    test.equal(abstract.callout_type, "tldr")
    test.equal(abstract.callout_canonical_type, "abstract")
    test.equal(abstract.callout_known_type, true)
    test.equal(test.not_nil(callout_fragment(3)).callout_canonical_type, "tip")
    test.equal(test.not_nil(callout_fragment(5)).callout_canonical_type, "quote")
    local unknown = test.not_nil(callout_fragment(7))
    test.equal(unknown.callout_type, "custom-kind")
    test.equal(unknown.callout_canonical_type, "note")
    test.equal(unknown.callout_known_type, false)
    test.not_nil(unknown.callout_icon)
  end)

  test.it("uses inset callout card descriptors and aligns wrapped body text with titles", function()
    local header_source = "> [!warning] Long custom title that wraps across several visual rows"
    local body_source = "> Body text that wraps across several visual rows as well"
    local view, buffer = make_view(header_source .. "\n" .. body_source .. "\nplain", "callout-card.md")
    view.size.x = 220
    view:set_wrapping_enabled(true)
    buffer:set_selection(3, 1)
    refresh(view)

    local header = test.not_nil(view:get_line_render(1))
    local body = test.not_nil(view:get_line_render(2))
    local title_col = test.not_nil(header_source:find("Long", 1, true))
    local body_col = test.not_nil(body_source:find("Body", 1, true))
    test.equal(header.continuation_indent_col, title_col)
    test.equal(body.continuation_indent_col, body_col)
    test.equal(view:get_col_x_offset(1, title_col), view:get_col_x_offset(2, body_col))

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    markdown_decoration = test.not_nil(markdown_decoration)
    local header_card = test.not_nil(markdown_decoration:line_background_descriptor(view, 1))
    local body_card = test.not_nil(markdown_decoration:line_background_descriptor(view, 2))
    test.equal(header_card.kind, "markdown-callout-card")
    test.equal(header_card.semantic_id, body_card.semantic_id)
    test.ok(header_card.x_offset > 0)
    test.not_nil(header_card.rail_color)
    test.not_nil(header_card.color)
    test.equal(header_card.first, true)
    test.equal(body_card.last, true)
  end)

  test.it("pads a wrapped callout line once and keeps its text inside the card", function()
    local source = "> [!info] A long callout title that wraps across several visual rows inside its card"
    local view, buffer = make_view(source .. "\nplain", "callout-wrapped-padding.md")
    view.size.x = 260
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)
    refresh(view)

    local first_row, _, row_count = linewrapping.get_line_idx_col_count(view, 1)
    test.ok(row_count > 2)
    local row_height = test.not_nil(view:get_line_render(1).text_row_height)
    test.ok(view:get_visual_row_height(first_row) > row_height)
    for row = first_row + 1, first_row + row_count - 2 do
      test.equal(view:get_visual_row_height(row), row_height)
    end
    test.ok(view:get_visual_row_height(first_row + row_count - 1) > row_height)

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    local card = test.not_nil(test.not_nil(markdown_decoration):line_background_descriptor(view, 1))
    local card_right = card.x_offset + card.width
    local drawn_right = 0
    local old_draw_text = renderer.draw_text
    renderer.draw_text = function(font, text, x, ...)
      drawn_right = math.max(drawn_right, x + font:get_width(text))
      return x + font:get_width(text)
    end
    local ok, err = pcall(function() view:draw_line_text(1, 0, 0) end)
    renderer.draw_text = old_draw_text
    if not ok then error(err, 0) end
    test.ok(drawn_right <= card_right, string.format("text right=%.1f, card right=%.1f", drawn_right, card_right))
    test.ok(card_right <= view.wrapped_settings.width)
  end)

  test.it("keeps revealed callout source inside the card and styles its marker", function()
    local source = ">[!note] NOTE: A long title whose revealed source wraps across visual rows"
    local view, buffer = make_view(source .. "\nplain", "callout-source-reveal.md")
    view.size.x = 220
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)
    refresh(view)
    buffer:set_selection(1, 5)

    local render = test.not_nil(view:get_line_render(1))
    local marker
    for _, fragment in ipairs(render.fragments or {}) do
      if fragment.callout_source_marker then marker = fragment break end
    end
    marker = test.not_nil(marker)
    test.equal(marker.text, "[!note]")
    test.equal(
      marker.color,
      style.markdown_live_callout_palette.note.accent
    )

    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    local card = test.not_nil(
      test.not_nil(markdown_decoration):line_background_descriptor(view, 1)
    )
    test.ok(test.not_nil(render.x_offset) > card.x_offset + card.rail_width)
    test.equal(render.continuation_indent_col, source:find("NOTE", 1, true))
    test.equal(visible_render_text(view, 1), source)
  end)

  test.it("folds only callout bodies and updates defaults when fold signs change", function()
    local view, buffer = make_view(
      "> [!note]- Folded title\n> hidden body\n> second body line\n\nplain",
      "foldable-callout.md"
    )
    buffer:set_selection(5, 1)
    refresh(view)

    local fold
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then fold = candidate break end
    end
    fold = test.not_nil(fold)
    test.equal(fold.collapsed, true)
    test.equal(fold.show_widget, false)
    test.equal(fold.line1, 1)
    test.equal(fold.line2, 3)
    test.equal(view:is_line_hidden_by_fold(1), false)
    test.equal(view:is_line_hidden_by_fold(2), true)
    test.not_nil(view:get_line_render(1))
    test.equal(view:get_visual_row_entry(1).type, "line")

    local header = test.not_nil(view:get_line_render(1))
    local control
    for _, fragment in ipairs(header.fragments) do
      if fragment.callout_type then control = fragment break end
    end
    control = test.not_nil(control)
    local line_x, line_y = view:get_line_screen_position(1)
    local control_x = line_x
      + view:get_line_render_col_x_offset(header, control.source_col1) + 2
    test.equal(view:on_mouse_pressed("left", control_x, line_y + view:get_line_height() / 2, 1), true)
    test.equal(fold.collapsed, false)

    test.equal(view:on_mouse_pressed("left", control_x, line_y + view:get_line_height() / 2, 1), true)
    test.equal(fold.collapsed, true)
    buffer:apply_edits({
      { line1 = 1, col1 = 10, line2 = 1, col2 = 11, text = "+" },
    }, { type = "callout-fold-sign", merge_cursors = false })
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local updated
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then updated = candidate break end
    end
    test.equal(test.not_nil(updated).collapsed, false)

    buffer:apply_edits({
      { line1 = 1, col1 = 10, line2 = 1, col2 = 11, text = "" },
    }, { type = "callout-fold-sign", merge_cursors = false })
    test.ok(wait_status(instance, "ready"), instance.reason)
    for _, candidate in ipairs(view.fold_regions) do
      test.ok(candidate.kind ~= "markdown-callout")
    end

    buffer:apply_edits({
      { line1 = 1, col1 = 10, line2 = 1, col2 = 10, text = "-" },
    }, { type = "callout-fold-sign", merge_cursors = false })
    test.ok(wait_status(instance, "ready"), instance.reason)
    local restored
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then restored = candidate break end
    end
    test.equal(test.not_nil(restored).collapsed, true)
  end)

  test.it("retains independent nested callout fold state", function()
    local view, buffer = make_view(
      "> [!question]+ Outer\n> > [!note]- Inner\n> > hidden inner body\n> outer body\n\nplain",
      "nested-callout-folds.md"
    )
    buffer:set_selection(6, 1)
    refresh(view)

    local outer, inner
    for _, fold in ipairs(view.fold_regions) do
      if fold.kind == "markdown-callout" then
        local depth = fold.metadata and fold.metadata.nesting_depth
        if depth == 1 then outer = fold elseif depth == 2 then inner = fold end
      end
    end
    outer, inner = test.not_nil(outer), test.not_nil(inner)
    test.equal(outer.collapsed, false)
    test.equal(inner.collapsed, true)
    test.equal(view:is_line_hidden_by_fold(2), false)
    test.equal(view:is_line_hidden_by_fold(3), true)

    test.equal(view:collapse_fold_region(outer, "test-outer"), true)
    test.equal(inner.collapsed, true)
    test.equal(view:is_line_hidden_by_fold(2), true)
    test.equal(view:expand_fold_region(outer, "test-outer"), true)
    test.equal(inner.collapsed, true)
    test.equal(view:is_line_hidden_by_fold(3), true)
  end)

  test.it("preserves callout fold state across body edits and expands for hidden carets", function()
    local view, buffer = make_view(
      "> [!tip]+ Stable\n> body text\n> more body\n\nplain",
      "callout-fold-state.md"
    )
    buffer:set_selection(5, 1)
    refresh(view)
    local fold
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then fold = candidate break end
    end
    fold = test.not_nil(fold)
    test.equal(view:collapse_fold_region(fold, "test-state"), true)

    buffer:insert(2, #buffer.lines[2], " updated")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.ok(wait_status(instance, "ready"), instance.reason)
    local reconciled
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then reconciled = candidate break end
    end
    reconciled = test.not_nil(reconciled)
    test.equal(reconciled.collapsed, true)

    buffer:set_selection(2, 3)
    test.equal(reconciled.collapsed, false)
    test.equal(view:is_line_hidden_by_fold(2), nil)
  end)

  test.it("keeps callout fold state while Source Mode exposes all source", function()
    local view, buffer = make_view(
      "> [!warning]- Hidden\n> body\n\nplain",
      "callout-source-mode.md"
    )
    buffer:set_selection(4, 1)
    refresh(view)
    local fold
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then fold = candidate break end
    end
    test.equal(test.not_nil(fold).collapsed, true)

    markdown.live_render.set_source_mode(view, true, "test-callout-source")
    for _, candidate in ipairs(view.fold_regions) do
      test.ok(candidate.kind ~= "markdown-callout")
    end
    test.equal(view:get_line_render(1), nil)
    markdown.live_render.set_source_mode(view, false, "test-callout-live")

    local restored
    for _, candidate in ipairs(view.fold_regions) do
      if candidate.kind == "markdown-callout" then restored = candidate break end
    end
    test.equal(test.not_nil(restored).collapsed, true)
  end)

  test.it("composes links, tasks, and fenced code inside callout cards", function()
    local view, buffer = make_view(
      "> [!success] Content\n> - [ ] Task [[Target]]\n> ```lua\n> print('ok')\n> ```\n\nplain",
      "callout-content.md"
    )
    buffer:set_selection(7, 1)
    refresh(view)

    local task = test.not_nil(view:get_line_render(2))
    local has_checkbox, has_link, has_callout_prefix = false, false, false
    for _, fragment in ipairs(task.fragments or {}) do
      has_checkbox = has_checkbox or fragment.markdown_task_checkbox == true
      has_link = has_link or fragment.link ~= nil
      has_callout_prefix = has_callout_prefix or fragment.callout_semantic_id ~= nil
    end
    test.equal(has_checkbox, true)
    test.equal(has_link, true)
    test.equal(has_callout_prefix, true)

    local code = test.not_nil(view:get_line_render(4))
    test.ok(code.x_offset > 0)
    local markdown_decoration
    for _, entry in ipairs(view:decoration_provider_entries()) do
      if entry.id == "markdown-live" then markdown_decoration = entry.provider break end
    end
    local code_card = test.not_nil(
      test.not_nil(markdown_decoration):line_background_descriptor(view, 4)
    )
    test.equal(code_card.kind, "markdown-callout-card")
    test.equal(code_card.color, style.markdown_live_code_background)
  end)

  test.it("presents semantic thematic breaks and reveals their source when active", function()
    local view, buffer = make_view("before\n\n---\n\nafter", "rule.md")
    view:set_wrapping_enabled(true)
    buffer:set_selection(5, 1)
    refresh(view)
    local rule = test.not_nil(view:get_line_render(3))
    local fragment = test.not_nil(rule.fragments[1])
    test.equal(fragment.text, "")
    test.not_nil(fragment.widget)
    test.ok(fragment.width > view.size.x / 2)
    local old_draw_rect = renderer.draw_rect
    local drawn_width
    renderer.draw_rect = function(x, y, width)
      drawn_width = width
    end
    local ok, err = pcall(view.draw_line_text, view, 3, 0, 0)
    renderer.draw_rect = old_draw_rect
    if not ok then error(err) end
    test.equal(drawn_width, fragment.width)
    buffer:set_selection(3, 2)
    test.equal(visible_render_text(view, 3), "---")
  end)

  test.it("keeps inactive fence padding and reveals the whole fence while editing it", function()
    local view, buffer = make_view("```lua\nprint('ok')\n```\nplain", "fence.md")
    buffer:set_selection(4, 1)
    refresh(view)
    view:invalidate_line_render("fence-ready")
    local opening = test.not_nil(view:get_line_render(1))
    test.equal(opening.fragments[1].hidden, true)
    test.ok(test.not_nil(view:get_line_render(2)).x_offset > 0)
    local closing = test.not_nil(view:get_line_render(3))
    test.equal(closing.fragments[1].hidden, true)

    buffer:set_selection(2, 4)
    test.equal(visible_render_text(view, 1), "```lua")
    test.equal(visible_render_text(view, 3), "```")
  end)

  test.it("copies a fenced code block from its hover button", function(context)
    context.clipboard = system.get_clipboard()
    context.old_set_clipboard = system.set_clipboard
    local copied
    system.set_clipboard = function(text) copied = text end
    local ok, err = pcall(function()
      local view, buffer = make_view(
        "before\n```lua\nprint('one')\nprint('two')\n```\nafter",
        "fence-copy-button.md"
      )
      view:set_wrapping_enabled(true)
      buffer:set_selection(3, 1)
      refresh(view)

      local opening = test.not_nil(view:get_line_render(2))
      local button
      for _, fragment in ipairs(opening.fragments or {}) do
        if fragment.markdown_code_copy_button then button = fragment break end
      end
      button = test.not_nil(button)
      test.not_nil(button.widget)
      test.equal(view.__markdown_live_owner.markdown_code_copy_hover_id, nil)

      local body_x, body_y = view:get_line_screen_position(3)
      view:on_mouse_moved(body_x + 2, body_y + 2, 0, 0)
      test.equal(
        view.__markdown_live_owner.markdown_code_copy_hover_id,
        button.markdown_code_block_id
      )

      local button_x, button_y = view:get_line_screen_position(2)
      button_x = button_x + button.layout_x + button.widget.width / 2
      button_y = button_y + view:get_line_height() / 2
      test.ok(view:on_mouse_pressed("left", button_x, button_y, 1))
      test.equal(copied, "print('one')\nprint('two')")
      test.equal(
        view.__markdown_live_owner.markdown_code_copy_feedback_block_id,
        button.markdown_code_block_id
      )
      test.not_nil(view.__markdown_live_owner.markdown_code_copy_feedback_until)
    end)
    system.set_clipboard = context.old_set_clipboard
    system.set_clipboard(context.clipboard or "")
    if not ok then error(err, 0) end
  end)

  test.it("updates the code copy hover while scrolling", function()
    local root = core.root_panel
    local old_mouse_x, old_mouse_y = root.mouse.x, root.mouse.y
    local old_overlapping_view = root.overlapping_view
    local view
    local ok, err = pcall(function()
      local lines = { "before", "```lua" }
      for index = 1, 10 do lines[#lines + 1] = "print(" .. index .. ")" end
      lines[#lines + 1] = "```"
      for _ = 1, 20 do lines[#lines + 1] = "after" end
      view = make_view(table.concat(lines, "\n"), "fence-copy-scroll.md")
      view.size.y = 160
      view:set_wrapping_enabled(true)
      view.buffer:set_selection(#lines, 1)
      refresh(view)

      local x, y = view:get_line_screen_position(3)
      x, y = x + 2, y + 2
      root.mouse.x, root.mouse.y = x, y
      root.overlapping_view = view
      view:on_mouse_moved(x, y, 0, 0)
      test.not_nil(view.__markdown_live_owner.markdown_code_copy_hover_id)

      local old_transitions = config.transitions
      config.transitions = false
      view.scroll.y, view.scroll.to.y = 0, 500
      view:update()
      config.transitions = old_transitions
      test.equal(view.__markdown_live_owner.markdown_code_copy_hover_id, nil)
    end)
    root.mouse.x, root.mouse.y = old_mouse_x, old_mouse_y
    root.overlapping_view = old_overlapping_view
    if view then markdown.live_render.detach(view) end
    if not ok then error(err, 0) end
  end)

  test.it("insets fenced code content without moving revealed fence delimiters", function()
    local view, buffer = make_view("```lua\nprint('ok')\n```\nplain", "fence-padding.md")
    buffer:set_selection(4, 1)
    refresh(view)

    local content_inset = view:get_col_x_offset(2, 1)
    test.ok(content_inset > 0, "expected fenced code content to have a left inset")
    test.equal(
      view:get_col_x_offset(2, #"print('ok')" + 1),
      content_inset + view:get_font():get_width("print('ok')")
    )
    test.equal(view:get_x_offset_col(2, content_inset / 2), 1)

    local old_draw_text = renderer.draw_text
    local first_text_x
    renderer.draw_text = function(font, text, x, y, color, opts)
      if text ~= "" and not first_text_x then first_text_x = x end
      return x + font:get_width(text, opts)
    end
    local ok, err = pcall(view.draw_line_text, view, 2, 100, 0)
    renderer.draw_text = old_draw_text
    if not ok then error(err) end
    test.equal(first_text_x, 100 + content_inset)

    buffer:set_selection(2, 4)
    test.equal(view:get_col_x_offset(1, 1), 0)
    test.equal(view:get_col_x_offset(2, 1), content_inset)
    test.equal(view:get_col_x_offset(3, 1), 0)
  end)

  test.it("reveals fence delimiters when a selection crosses the whole block", function()
    local view, buffer = make_view(
      "before\n```lua\nprint('ok')\n```\nafter\n", "fence-crossing-selection.md"
    )
    buffer:set_selection(1, 1)
    refresh(view)
    test.equal(test.not_nil(view:get_line_render(2)).fragments[1].hidden, true)
    test.equal(test.not_nil(view:get_line_render(4)).fragments[1].hidden, true)

    buffer:set_selection(1, 1, 5, 1)

    test.equal(visible_render_text(view, 2), "```lua")
    test.equal(visible_render_text(view, 4), "```")
  end)

  test.it("presents Setext headings through the semantic heading path", function()
    local view, buffer = make_view("Setext title\n============\nplain", "setext.md")
    buffer:set_selection(3, 1)
    refresh(view)

    local rendered = test.not_nil(view:get_line_render(1))
    test.not_nil(rendered.fragments[1].text)
    local marker = test.not_nil(view:get_line_render(2))
    test.equal(marker.fragments[1].hidden, true)
    buffer:set_selection(2, 3)
    test.equal(visible_render_text(view, 2), "============")
  end)

  test.it("keeps source visible for a tab-indented fence-like block", function()
    local view, buffer = make_view(
      "- item\n\t```\n\tselect first_row\nfrom second_row\n\t```\nplain",
      "tab-indented-fence.md"
    )
    buffer:set_selection(6, 1)
    refresh(view)
    test.ok(visible_render_text(view, 3):find("select first_row", 1, true),
      "the first code source line disappeared outside the caret")
  end)

  test.it("presents inactive GFM tables as an aligned compact grid", function()
    config.markdown_live_interactive_tables = true
    local view, buffer = make_view("| Name | Value |\n| :--- | ---: |\n| one | two |\n\nplain", "table.md")
    buffer:set_selection(5, 1)
    refresh(view)
    local header = test.not_nil(view:get_line_render(1))
    local header_cells = 0
    for _, fragment in ipairs(header.fragments) do
      if fragment.table_cell then
        header_cells = header_cells + 1
        test.equal(fragment.table_alignment, header_cells == 2 and "right" or "left")
      elseif fragment.table_border then
        test.not_nil(fragment.widget)
        test.equal(fragment.text or "", "")
      end
    end
    test.equal(header_cells, 2)
    local row = test.not_nil(view:get_line_render(3))
    local row_cells = 0
    for _, fragment in ipairs(row.fragments) do
      if fragment.table_cell then
        row_cells = row_cells + 1
      end
    end
    test.equal(row_cells, 2)
    local delimiter = test.not_nil(view:get_line_render(2))
    test.not_nil(delimiter.fragments[1].widget)
    buffer:insert(3, 3, "a much longer value ")
    local instance = test.not_nil(markdown_model.peek(buffer))
    test.equal(instance.status, "pending")
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(visible_render_text(view, 3):find("a much longer value", 1, true))

    buffer:set_selection(3, 4)
    local active_row = test.not_nil(view:get_line_render(3))
    local active_cells = 0
    for _, fragment in ipairs(active_row.fragments or {}) do
      if fragment.table_cell then active_cells = active_cells + 1 end
    end
    test.equal(active_cells, 2)
  end)

  test.it("wraps long table cells inside aligned variable-height rows", function()
    config.markdown_live_interactive_tables = true
    local view, buffer = make_view(
      "| Command | Action |\n| --- | --- |\n"
        .. "| `/rp_campaign_status` | Show scene, turn, configuration, and Git state |\n"
        .. "| `/rp_recap` | Recap the story without advancing it |\n\nplain",
      "wrapped-table.md"
    )
    view.size.x = 380
    view:set_wrapping_enabled(true)
    buffer:set_selection(6, 1)
    refresh(view)

    local row = test.not_nil(view:get_line_render(3))
    test.equal(row.disable_wrapping, true)
    local _, _, wrapped_rows = linewrapping.get_line_idx_col_count(view, 3)
    test.equal(wrapped_rows, 1)
    local wrapped_cell
    local code_cell
    for _, fragment in ipairs(row.fragments or {}) do
      if fragment.table_cell and fragment.table_column == 1 then code_cell = fragment end
      if fragment.table_cell and #(fragment.text_lines or {}) > 1 then
        wrapped_cell = fragment
      end
    end
    wrapped_cell = test.not_nil(wrapped_cell)
    test.not_nil(code_cell)
    test.ok(not (code_cell.text_lines[1].text or ""):find("`", 1, true))
    test.ok(view:get_visual_row_height(3) > view:get_line_height())

    local wrapped_x = 0
    for _, fragment in ipairs(row.fragments or {}) do
      if fragment == wrapped_cell then break end
      wrapped_x = wrapped_x + (fragment.width or 0)
    end
    local continuation = test.not_nil(wrapped_cell.text_lines[2])
    local line_x, line_y = view:get_line_screen_position(3)
    local hit_line, hit_col = view:resolve_screen_position(
      line_x + wrapped_x + continuation.x_offset + 1,
      line_y + wrapped_cell.text_y_padding + wrapped_cell.text_line_height + 1
    )
    test.equal(hit_line, 3)
    test.ok(hit_col >= continuation.source_col1)
    test.ok(hit_col <= continuation.source_col2)
  end)

  test.it("keeps empty table-cell source mappings valid", function()
    config.markdown_live_interactive_tables = true
    local view, buffer = make_view(
      "| A | B |\n| --- | --- |\n|   | value |\n\nplain",
      "empty-table-cell.md"
    )
    buffer:set_selection(5, 1)
    refresh(view)
    local row = test.not_nil(view:get_line_render(3))
    local empty
    for _, fragment in ipairs(row.fragments or {}) do
      if fragment.table_cell and fragment.table_column == 1 then empty = fragment break end
    end
    empty = test.not_nil(empty)
    test.equal(empty.text, "")
    test.equal(empty.text_source_col1, empty.text_source_col2)
    test.ok(empty.text_source_col1 >= empty.source_col1)
    test.ok(empty.text_source_col2 <= empty.source_col2)
  end)

  test.it("edits canonical GFM table rows and columns through commands", function()
    local view, buffer = make_view("| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n\nplain", "table-commands.md")
    local old_active = core.active_view
    core.active_view = view
    local function reparse()
      markdown_model.get(buffer):submit("table-command-test")
      refresh(view)
    end
    local function cells(line)
      local values = {}
      for value in (buffer.lines[line] or ""):gmatch("|([^|\n]*)") do
        values[#values + 1] = value:match("^%s*(.-)%s*$")
      end
      values[#values] = nil
      return values
    end
    local ok, err = pcall(function()
      buffer:set_selection(3, 3)
      refresh(view)
      test.equal(command.perform("markdown:table_insert_row_below"), true)
      test.same(cells(4), { "", "" })
      buffer:undo(); reparse()

      buffer:set_selection(3, 3)
      test.equal(command.perform("markdown:table_delete_row"), true)
      test.same(cells(3), { "3", "4" })
      buffer:undo(); reparse()

      buffer:set_selection(3, 3)
      test.equal(command.perform("markdown:table_move_row_down"), true)
      test.same(cells(3), { "3", "4" })
      test.same(cells(4), { "1", "2" })
      buffer:undo(); reparse()

      buffer:set_selection(3, 3)
      test.equal(command.perform("markdown:table_insert_column_right"), true)
      test.same(cells(1), { "A", "", "B" })
      test.same(cells(3), { "1", "", "2" })
      buffer:undo(); reparse()

      buffer:set_selection(3, 3)
      test.equal(command.perform("markdown:table_delete_column"), true)
      test.same(cells(1), { "B" })
      test.same(cells(3), { "2" })
      buffer:undo(); reparse()

      buffer:set_selection(3, 3)
      test.equal(command.perform("markdown:table_move_column_right"), true)
      test.same(cells(1), { "B", "A" })
      test.same(cells(3), { "2", "1" })
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("shows resolved note, heading, and block embeds as links without content", function(context)
    local root = USERDIR .. PATHSEP .. "markdown-live-note-embeds-" .. system.get_process_id()
    local old_projects = core.projects
    context.cleanup = function()
      core.projects = old_projects
      test.ok(test.remove_tree(root))
    end
    test.ok(common.mkdirp(root))
    local function write(path, text)
      local fp = test.not_nil(io.open(path, "wb")); fp:write(text); fp:close()
    end
    local target = root .. PATHSEP .. "Target.md"
    write(target, "# Target\nfirst\nsecond\n\n## Child\nchild text\n\nblock content ^block-id\n")
    local source = root .. PATHSEP .. "Source.md"
    write(source, "![[Target]]\n![[Target#Child]]\n![[Target#^block-id]]\nplain\n")
    core.projects = { Project(root) }
    local index = markdown.vault_index.get_index(root):rebuild("embed-ui-test")
    local view, buffer = make_view("![[Target]]\n![[Target#Child]]\n![[Target#^block-id]]\nplain", source)
    buffer:set_selection(4, 1)
    refresh(view)
    local render_provider
    for _, entry in ipairs(view:line_render_provider_entries()) do
      if entry.id == "markdown-live" then render_provider = entry.provider break end
    end
    render_provider = test.not_nil(render_provider)
    local ok, err = pcall(function()
      test.equal(index.status, "ready")
      for line = 1, 3 do
        local rendered = test.not_nil(render_provider:render_line(view, line))
        local link
        for _, fragment in ipairs(rendered.fragments or {}) do
          test.equal(fragment.widget, nil, "line " .. line .. " draws embedded content")
          if fragment.link and fragment.link_resolution
            and fragment.link_resolution.status == "resolved" then
            link = fragment
          end
        end
        test.not_nil(link, "line " .. line .. " has no resolved link")
      end
      test.equal(visible_render_text(view, 1), "Target")
    end)
    if not ok then error(err, 0) end
  end)

  test.it("presents inline and display math as styled editable source", function()
    local view, buffer = make_view("Inline $x^2 + y^2$ text\n\n$$\na + b\n$$\nplain", "math.md")
    buffer:set_selection(6, 1)
    refresh(view)
    local inline = test.not_nil(view:get_line_render(1))
    local inline_math
    for _, fragment in ipairs(inline.fragments) do
      if fragment.math_source then inline_math = fragment break end
    end
    inline_math = test.not_nil(inline_math)
    test.equal(inline_math.text, "$x^2 + y^2$")
    for line = 3, 5 do
      local rendered = test.not_nil(view:get_line_render(line))
      local found = false
      for _, fragment in ipairs(rendered.fragments) do
        if fragment.math_source then found = true end
      end
      test.equal(found, true)
    end
    buffer:set_selection(1, 10)
    test.equal(visible_render_text(view, 1), "Inline $x^2 + y^2$ text")
  end)

  test.it("presents non-image attachment links and embeds as source-preserving chips", function()
    local view, buffer = make_view("![[manual.pdf]] [[song.mp3|Audio]] [clip](movie.mp4)\nplain", "attachments.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local rendered = test.not_nil(view:get_line_render(1))
    local chips = {}
    for _, fragment in ipairs(rendered.fragments) do
      if fragment.attachment_chip then chips[#chips + 1] = fragment end
    end
    test.equal(#chips, 3)
    test.equal(chips[1].text, "▣ manual.pdf")
    test.equal(chips[1].attachment_kind, "pdf")
    test.equal(chips[2].text, "♪ Audio")
    test.equal(chips[2].attachment_kind, "audio")
    test.equal(chips[3].text, "▶ clip")
    test.equal(chips[3].attachment_kind, "video")
    for _, chip in ipairs(chips) do
      test.equal(chip.cursor, "hand")
    end

    buffer:set_selection(1, 4)
    local active = view:get_line_render(1)
    local remaining_chips = 0
    for _, fragment in ipairs(active and active.fragments or {}) do
      if fragment.attachment_chip then
        remaining_chips = remaining_chips + 1
        test.ok(fragment.source_col1 > 1)
      end
    end
    test.equal(remaining_chips, 2)
  end)

  test.it("imports clipboard image data through generic paste routing", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-clipboard-project-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local old_projects, old_active = core.projects, core.active_view
    local old_get_clipboard = system.get_clipboard
    local old_get_clipboard_data = system.get_clipboard_data
    core.projects = { Project(root) }
    local view, buffer = make_view("start ", root .. PATHSEP .. "Source.md")
    buffer:set_selection(1, 7)
    refresh(view)
    core.active_view = view
    system.get_clipboard = function() return "" end
    system.get_clipboard_data = function(mime)
      if mime == "image/png" then return "png clipboard bytes" end
    end
    local ok, err = pcall(function()
      test.equal(command.perform("core:paste"), true)
      test.ok(buffer.lines[1]:match("^start !%[%[attachments/pasted%-image[^]]*%.png%]%]\n$"))
      local relative = buffer.lines[1]:match("!%[%[(.-)%]%]")
      test.equal(system.get_file_info(root .. PATHSEP .. relative).type, "file")
    end)
    system.get_clipboard = old_get_clipboard
    system.get_clipboard_data = old_get_clipboard_data
    core.projects, core.active_view = old_projects, old_active
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("copies dropped attachments and inserts configured source-preserving links", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-attachment-project-" .. system.get_process_id()
    local outside = USERDIR .. PATHSEP .. "markdown-live-attachment-source-" .. system.get_process_id()
    test.ok(common.mkdirp(root .. PATHSEP .. "notes"))
    test.ok(common.mkdirp(outside))
    local image_source = outside .. PATHSEP .. "photo.png"
    local pdf_path = root .. PATHSEP .. "file.pdf"
    local function write(path, text)
      local fp = test.not_nil(io.open(path, "wb")); fp:write(text); fp:close()
    end
    write(image_source, "png")
    write(pdf_path, "pdf")
    local old_projects = core.projects
    local old_folder = config.markdown_live_attachment_folder
    local old_format = config.markdown_live_attachment_link_format
    core.projects = { Project(root) }
    config.markdown_live_attachment_folder = "media"
    config.markdown_live_attachment_link_format = "wikilink"
    local view, buffer = make_view("start ", root .. PATHSEP .. "notes" .. PATHSEP .. "Source.md")
    buffer:set_selection(1, 7)
    refresh(view)
    local ok, err = pcall(function()
      local inserted, result = markdown.attachments.import_file(view, image_source)
      test.equal(inserted, true)
      test.equal(result.copied, true)
      test.equal(buffer.lines[1], "start ![[media/photo.png]]\n")
      test.equal(system.get_file_info(root .. PATHSEP .. "media" .. PATHSEP .. "photo.png").type, "file")

      buffer:set_selection(1, #buffer.lines[1])
      inserted, result = markdown.attachments.import_file(view, image_source)
      test.equal(inserted, true)
      test.ok(result.path:match("photo%-1%.png$"))

      local x, y = view:get_line_screen_position(1)
      test.equal(view:on_drop({ files = { image_source }, text = "", x = x + 2, y = y + 2 }), true)
      test.ok(buffer.lines[1]:find("![[media/photo-2.png]]", 1, true) ~= nil)

      config.markdown_live_attachment_link_format = "markdown"
      buffer:set_selection(1, #buffer.lines[1])
      inserted, result = markdown.attachments.import_file(view, pdf_path)
      test.equal(inserted, true)
      test.equal(result.copied, false)
      test.equal(result.text, "[file](../file.pdf)")
      test.ok(buffer.lines[1]:find(result.text, 1, true) ~= nil)
      buffer:undo()
      test.equal(buffer.lines[1]:find("[file](../file.pdf)", 1, true), nil)
      buffer:redo()
      test.ok(buffer.lines[1]:find("[file](../file.pdf)", 1, true) ~= nil)
    end)
    config.markdown_live_attachment_folder = old_folder
    config.markdown_live_attachment_link_format = old_format
    core.projects = old_projects
    common.rm(root, true)
    common.rm(outside, true)
    if not ok then error(err, 0) end
  end)

  test.it("inserts each file of one drop in order at the drop point", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-multi-drop-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local first, second = root .. PATHSEP .. "first.png", root .. PATHSEP .. "second.png"
    for _, path in ipairs({ first, second }) do
      local fp = test.not_nil(io.open(path, "wb")); fp:write("png"); fp:close()
    end
    local old_projects = core.projects
    local old_format = config.markdown_live_attachment_link_format
    core.projects = { Project(root) }
    config.markdown_live_attachment_link_format = "wikilink"
    local view, buffer = make_view("", root .. PATHSEP .. "Source.md")
    refresh(view)
    local ok, err = pcall(function()
      local x, y = view:get_line_screen_position(1, 1)
      test.equal(view:on_drop({ files = { first, second }, text = "", x = x + 1, y = y + 1 }), true)
      test.equal(buffer:get_text(1, 1, math.huge, math.huge), "![[first.png]]\n![[second.png]]")
    end)
    config.markdown_live_attachment_link_format = old_format
    core.projects = old_projects
    test.ok(test.remove_tree(root))
    if not ok then error(err, 0) end
  end)

  test.it("links a dropped folder by absolute path", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-folder-drop-" .. system.get_process_id()
    -- A destination with a space needs angle brackets in Markdown.
    local folder = root .. PATHSEP .. "my assets"
    test.ok(common.mkdirp(folder))
    local old_projects = core.projects
    core.projects = { Project(root) }
    local view, buffer = make_view("", root .. PATHSEP .. "Source.md")
    refresh(view)
    local ok, err = pcall(function()
      local x, y = view:get_line_screen_position(1, 1)
      test.equal(view:on_drop({ files = { folder }, text = "", x = x + 1, y = y + 1 }), true)
      test.equal(buffer:get_text(1, 1, math.huge, math.huge),
        "[my assets](<file:///" .. folder:gsub("\\", "/") .. ">)")
    end)
    core.projects = old_projects
    test.ok(test.remove_tree(root))
    if not ok then error(err, 0) end
  end)

  test.it("keeps one-shot remote image permission view-local and Project trust shared", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-remote-policy-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local source_path = root .. PATHSEP .. "Source.md"
    local old_projects = core.projects
    local old_trust = config.markdown_live_trusted_remote_image_projects
    core.projects = { Project(root) }
    config.markdown_live_trusted_remote_image_projects = {}
    local view, buffer = make_view("![Remote](https://example.com/image.png)\nplain", source_path)
    local split = Editor(buffer)
    markdown.live_render.refresh_view(split)
    buffer:set_selection(2, 1)
    refresh(view)
    local blocked
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.image_status then blocked = fragment break end
    end
    blocked = test.not_nil(blocked)
    test.equal(blocked.text, "[remote image blocked: Remote]")
    buffer:set_selection(1, 15)
    local old_active = core.active_view
    core.active_view = view
    local ok, err = pcall(function()
      test.equal(markdown.live_render.remote_image_allowed(view, "https://example.com/image.png"), false)
      test.equal(command.perform("markdown:load_remote_image"), true)
      test.equal(markdown.live_render.remote_image_allowed(view, "https://example.com/image.png"), true)
      test.equal(markdown.live_render.remote_image_allowed(split, "https://example.com/image.png"), false)

      test.equal(command.perform("markdown:trust_project_remote_images"), true)
      test.equal(markdown.live_render.remote_image_allowed(split, "https://example.com/image.png"), true)
      test.equal(command.perform("markdown:untrust_project_remote_images"), true)
      test.equal(markdown.live_render.remote_image_allowed(split, "https://example.com/image.png"), false)
    end)
    markdown.live_render.release(split, "test-cleanup")
    core.active_view = old_active
    config.markdown_live_trusted_remote_image_projects = old_trust
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("shows an image attachment link above the preview until its source is edited", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-image-link-" .. system.get_process_id() .. ".png"
    local fp = test.not_nil(io.open(image_path, "wb"))
    fp:write("png")
    fp:close()
    local filename = common.basename(image_path)
    local old_load_image = canvas.load_image
    canvas.load_image = function()
      return {
        get_size = function() return 64, 32 end,
        scaled = function(self) return self end,
      }
    end
    local ok, err = pcall(function()
      for _, source in ipairs({ "![Alt](" .. filename .. ")", "![[" .. filename .. "]]" }) do
        for _, prefix in ipairs({ "", "before " }) do
          local view, buffer = make_view(prefix .. source .. "\nother", USERDIR .. PATHSEP .. "note.md")
          buffer:set_selection(2, 1)
          refresh(view)
          local render_line = test.not_nil(view:get_line_render(1))
          local rows = test.not_nil(render_line.position_rows)
          test.equal(rows[1].source_col1, 1)
          test.equal(rows[1].source_col2, #prefix + #source + 1)
          test.ok(render_line.layout_height > rows[1].height)
          test.equal(visible_render_text(view, 1), prefix .. filename)
          local link
          for _, fragment in ipairs(render_line.fragments) do
            if fragment.image_attachment_link then link = fragment break end
          end
          test.ok(test.not_nil(link).underline)
          test.equal(link.source_col1, #prefix + 1)
          test.equal(link.source_col2, #prefix + #source + 1)

          buffer:set_selection(1, #prefix + 3)
          test.equal(visible_render_text(view, 1), prefix .. source)
        end
      end
    end)
    canvas.load_image = old_load_image
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("renders project-local image fragments", function(context)
    local image_path = USERDIR .. PATHSEP .. "markdown-live-image-" .. system.get_process_id() .. ".png"
    local fp = io.open(image_path, "wb")
    test.not_nil(fp)
    fp:write("png")
    fp:close()

    local image_url = common.basename and common.basename(image_path) or image_path:match("[^" .. PATHSEP .. "]+$")
    local view, buffer = make_view("![Alt](" .. image_url .. ")\nother", USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(2, 1)
    local old_load_image = canvas.load_image
    local old_draw_canvas = renderer.draw_canvas
    local old_draw_text = renderer.draw_text
    local drawn = 0
    local drawn_text = {}
    local old_draw_rect = renderer.draw_rect
    canvas.load_image = function(path)
      test.equal(path, image_path)
      return {
        get_size = function() return 64, 32 end,
        scaled = function(self) return self end,
      }
    end
    renderer.draw_canvas = function() drawn = drawn + 1 end
    renderer.draw_rect = function() end
    renderer.draw_text = function(font, text, x, y, color, opts)
      drawn_text[#drawn_text + 1] = text
      return x + font:get_width(text, opts)
    end

    refresh(view)
    drawn, drawn_text = 0, {}
    local image_fragment_result
    for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
      if fragment.widget then image_fragment_result = fragment break end
    end
    test.not_nil(test.not_nil(image_fragment_result).semantic_id)
    local inactive_height = view:get_visual_row_height(1)
    test.ok(inactive_height > 32)
    buffer:set_selection(1, 1)
    test.ok(view:get_visual_row_height(1) > inactive_height)
    local active_render_line = test.not_nil(view:get_line_render(1))
    local rendered_line, source_row = view:get_position_line_render_row(1, 1)
    test.equal(rendered_line, active_render_line)
    test.not_nil(source_row)
    test.equal(source_row.source_col1, 1)
    test.equal(source_row.source_col2, #buffer.lines[1])
    test.ok(
      active_render_line.layout_height > source_row.height,
      "the revealed image source must occupy its own row above the image"
    )
    view:draw_line_text(1, 0, 0)
    test.equal(table.concat(drawn_text), "![Alt](" .. image_url .. ")")
    buffer:set_selection(2, 1)
    test.equal(view:get_visual_row_height(1), inactive_height)
    test.equal(view:get_x_offset_col(1, 1), 1)
    view:draw_line_text(1, 0, 0)

    canvas.load_image = old_load_image
    renderer.draw_canvas = old_draw_canvas
    renderer.draw_text = old_draw_text
    renderer.draw_rect = old_draw_rect
    os.remove(image_path)
    test.equal(drawn, 2)
  end)

  test.it("renders embedded Base64 image fragments", function()
    local source = "![Logo](data:image/png;base64,/9j/4AAQ)"
    local view, buffer = make_view(source .. "\nother", USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(2, 1)
    local old_load_image_data = canvas.load_image_data
    local overlay = require "core.image_overlay"
    local loaded
    canvas.load_image_data = function(data)
      loaded = data
      return {
        get_size = function() return 307, 60 end,
        scaled = function(self) return self end,
      }
    end

    local ok, err = pcall(function()
      refresh(view)
      local function rendered_image()
        for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
          if fragment.widget and fragment.widget.type == "image" then
            return fragment
          end
        end
      end
      local image_fragment = rendered_image()
      test.not_nil(image_fragment)
      test.equal(loaded, string.char(0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10))
      test.equal(image_fragment.image_path, nil)

      buffer:set_selection(1, #source - 3)
      image_fragment = test.not_nil(rendered_image())
      test.ok(not visible_render_text(view, 1):find("base64", 1, true))

      test.ok(image_fragment.widget:on_mouse_pressed(
        view, { line = 1, fragment = image_fragment }, "left"
      ))
      test.equal(overlay.get_view().image:get_size(), 307)
      test.equal(overlay.get_view():get_name(), "Logo")
    end)
    overlay.close()
    canvas.load_image_data = old_load_image_data
    if not ok then error(err, 0) end
  end)

  test.it("opens a project image in the Image Overlay when its drawn thumbnail is clicked", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-overlay-" .. system.get_process_id() .. ".png"
    test.ok(canvas.new(64, 32, { 20, 120, 220, 255 }, true):save_image(image_path))
    local view, buffer = make_view("![Alt](" .. common.basename(image_path) .. ")\nother",
      USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(2, 1)
    local overlay = require "core.image_overlay"
    local old_open_in_system = common.open_in_system
    local old_draw_canvas, old_draw_scaled = renderer.draw_canvas, renderer.draw_canvas_scaled
    local old_draw_text, old_draw_rect = renderer.draw_text, renderer.draw_rect
    local opened_in_system, drawn
    renderer.draw_rect = function() end
    renderer.draw_text = function(font, text, x, _, _, opts) return x + font:get_width(text, opts) end
    common.open_in_system = function(path) opened_in_system = path; return true end
    renderer.draw_canvas = function(image, x, y)
      local w, h = image:get_size()
      drawn = { x, y, w, h }
    end
    renderer.draw_canvas_scaled = function(_, x, y, w, h) drawn = { x, y, w, h } end
    local ok, err = pcall(function()
      refresh(view)
      view:draw_line_text(1, 0, 0)
      local thumbnail = test.not_nil(drawn)
      local image_fragment
      for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
        if fragment.widget and fragment.widget.type == "image" then image_fragment = fragment end
      end
      test.not_nil(image_fragment)
      test.ok(image_fragment.widget:on_mouse_pressed(
        view, { line = 1, fragment = image_fragment }, "left",
        thumbnail[1] + thumbnail[3] / 2, thumbnail[2] + thumbnail[4] / 2, 1
      ))
      test.equal(opened_in_system, nil)
      test.ok(overlay.is_open())
      local overlay_view = overlay.get_view()
      test.equal(overlay_view.path, image_path)
    end)
    overlay.close()
    common.open_in_system = old_open_in_system
    renderer.draw_canvas, renderer.draw_canvas_scaled = old_draw_canvas, old_draw_scaled
    renderer.draw_text, renderer.draw_rect = old_draw_text, old_draw_rect
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("reveals raw source when the caret enters an unavailable image embed", function()
    local source = "![[missing-image-" .. system.get_process_id() .. ".png]]"
    local view, buffer = make_view(source .. "\nother", USERDIR .. PATHSEP .. "missing-image-note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    test.match(visible_render_text(view, 1), "[image unavailable:", nil, true)

    buffer:set_selection(1, 5)
    test.equal(visible_render_text(view, 1), source)
  end)

  test.it("reveals image source at its right edge for both link syntaxes", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-source-caret-" .. system.get_process_id() .. ".png"
    local fp = io.open(image_path, "wb")
    test.not_nil(fp)
    fp:write("png")
    fp:close()
    local image_url = common.basename and common.basename(image_path) or image_path:match("[^" .. PATHSEP .. "]+$")
    local source = "![Alt](" .. image_url .. ")"
    local view, buffer = make_view(source .. "\nother", USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(1, #source + 1)
    local old_load_image = canvas.load_image
    canvas.load_image = function()
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end

    refresh(view)
    local render_line = test.not_nil(view:get_line_render(1))
    local visible = {}
    for _, fragment in ipairs(view:iter_line_render_fragments(render_line)) do
      if not fragment.hidden then visible[#visible + 1] = fragment.text or "" end
    end
    local wiki_source = "![[" .. image_url .. "]]"
    local wiki_view, wiki_buffer = make_view(
      wiki_source .. "\nother", USERDIR .. PATHSEP .. "wiki-note.md"
    )
    wiki_buffer:set_selection(1, #wiki_source + 1)
    refresh(wiki_view)
    local wiki_visible = {}
    for _, fragment in ipairs(wiki_view:iter_line_render_fragments(
      test.not_nil(wiki_view:get_line_render(1))
    )) do
      if not fragment.hidden then wiki_visible[#wiki_visible + 1] = fragment.text or "" end
    end

    canvas.load_image = old_load_image
    os.remove(image_path)
    test.equal(table.concat(visible), source)
    test.equal(table.concat(wiki_visible), wiki_source)
  end)

  for _, wrapped in ipairs({ true, false }) do
    for _, prefix in ipairs({ "  - [ ] ", "  - " }) do
      test.it("pastes after " .. prefix .. " above an image / wrapping " .. tostring(wrapped), function()
        with_inline_image_text_fixture(function(view, buffer)
          buffer:insert(1, 1, "above text long enough\n")
          buffer:clear_undo_redo()
          view:set_wrapping_enabled(wrapped)
          buffer:set_selection(1, 1)
          refresh(view)
          local original = buffer.lines[2]
          local content_col = #prefix + 1
          local x = view:get_col_x_offset(2, content_col)
          local above_col = view:get_x_offset_col(1, x)
          local old_active = core.active_view
          local old_clipboard = system.get_clipboard
          local ok, err = pcall(function()
            core.active_view = view
            system.get_clipboard = function() return "pruebas " end
            for _, route in ipairs({ "down", "up", "pointer" }) do
              buffer:set_selection(1, above_col)
              refresh(view)
              if route == "pointer" then
                local screen_x, screen_y = view:get_line_screen_position(2, content_col)
                local line, col = view:resolve_screen_position(screen_x, screen_y + 1)
                test.equal(command.perform("core:set_cursor", screen_x, screen_y + 1), true)
                test.same({ line, col }, { 2, content_col })
              else
                test.equal(command.perform("core:move_to_next_line"), true)
                if route == "up" then
                  test.equal(command.perform("core:move_to_next_line"), true)
                  test.equal(command.perform("core:move_to_previous_line"), true)
                end
              end
              local line, col = buffer:get_selection()
              test.same({ line, col }, { 2, content_col }, route)
              test.equal(command.perform("core:paste"), true)
              test.equal(buffer.lines[2], prefix .. "pruebas " .. original:sub(content_col))
              test.equal(command.perform("core:undo"), true)
              test.equal(buffer.lines[2], original)
            end
          end)
          system.get_clipboard = old_clipboard
          core.active_view = old_active
          if not ok then error(err, 0) end
        end, prefix .. "body ")
      end)
    end
  end

  test.it("moves up from the following Buffer line into text below an inline image", function()
    with_inline_image_text_fixture(function(view, buffer, fixture)
      local old_active = core.active_view
      core.active_view = view
      buffer:set_selection(2, 1)
      command.perform("core:move_to_previous_line")
      local line, col = buffer:get_selection()
      test.equal(line, 1)
      test.equal(col, fixture.image_end)

      command.perform("core:move_to_previous_line")
      line, col = buffer:get_selection()
      test.equal(line, 1)
      test.equal(col, 1)

      command.perform("core:move_to_next_line")
      line, col = buffer:get_selection()
      test.equal(line, 1)
      test.equal(col, fixture.image_end)

      command.perform("core:move_to_next_line")
      core.active_view = old_active
      line, col = buffer:get_selection()
      test.equal(line, 2)
      test.equal(col, 1)
    end)
  end)

  test.it("anchors autocomplete to the caret row above an inline image", function()
    with_inline_image_text_fixture(function(view, buffer)
      view.size.y = 600
      local old_active = core.active_view
      local ok, err = pcall(function()
        core.active_view = view
        buffer:set_selection(1, 5)
        refresh(view)
        autocomplete.add_provider("test-image-row-layout", function(active_view)
          if active_view ~= view then return nil end
          return { query = "aaaa", line = 1, query_col = 1, items = {
            { text = "aaaaa" }, { text = "aaaab" },
          } }
        end)
        autocomplete.trigger()
        test.ok(autocomplete.is_open())
        local _, caret_y = view:get_caret_screen_position(1, 5)
        local caret_height = view:get_position_caret_height(1, 5)
        local _, popup_y, _, popup_height = autocomplete._test.get_suggestions_rect(view)
        test.ok(popup_height > 0)
        test.equal(popup_y, caret_y + caret_height,
          "the popup must start at the caret row, not below its image")
      end)
      autocomplete.close()
      autocomplete.remove_provider("test-image-row-layout")
      core.active_view = old_active
      if not ok then error(err, 0) end
    end)
  end)

  test.it("keeps scrolling stable while moving through wrapped text below a tall image", function()
    local image_path = USERDIR .. PATHSEP
      .. "markdown-live-tall-caret-scroll-" .. system.get_process_id() .. ".png"
    local fp = test.not_nil(io.open(image_path, "wb"))
    fp:write("png")
    fp:close()
    local image_url = common.basename and common.basename(image_path)
      or image_path:match("[^" .. PATHSEP .. "]+$")
    local prefix = "before "
    local image_source = "![[" .. image_url .. "]]"
    local suffix = " " .. string.rep("wrapped suffix words ", 45)
    local trailing = {}
    for i = 1, 80 do trailing[i] = "following line " .. i end
    local source = prefix .. image_source .. suffix
    local view, buffer = make_view(
      source .. "\n" .. table.concat(trailing, "\n"),
      USERDIR .. PATHSEP .. "tall-caret-scroll-note.md"
    )
    view.size.x, view.size.y = 420, 220
    view:set_wrapping_enabled(true)
    buffer:set_selection(2, 1)

    local old_load_image = canvas.load_image
    local old_active = core.active_view
    canvas.load_image = function()
      return {
        get_size = function() return 1295, 1600 end,
        scaled = function(self) return self end,
      }
    end
    local ok, err = pcall(function()
      refresh(view)
      local render_line = test.not_nil(view:get_line_render(1))
      local rows = test.not_nil(render_line.position_rows)
      test.ok(#rows >= 5, "expected several navigable suffix rows")
      local target_index = #rows - 1
      local target = rows[target_index]
      test.ok(
        (target.y_offset or 0) > view:get_line_height(),
        "expected the target row below the tall image"
      )
      local target_col = math.floor(
        ((target.source_col1 or 1) + (target.source_col2 or target.source_col1 or 1)) / 2
      )
      buffer:set_selection(1, target_col)
      render_line = test.not_nil(view:get_line_render(1))
      target = test.not_nil(test.not_nil(render_line.position_rows)[target_index])
      view:get_visual_row_metric_cache()

      local context_rows = view:get_visible_scroll_context_lines()
      local initial_scroll = math.max(
        view:get_line_height() * 2,
        (target.y_offset or 0) - view:get_line_height() * (context_rows + 2)
      )
      view.scroll.y, view.scroll.to.y = initial_scroll, initial_scroll
      core.active_view = view

      test.equal(command.perform("core:move_to_previous_line"), true)
      local line, col = buffer:get_selection()
      test.equal(line, 1)
      view:get_line_screen_position(line, col)

      test.equal(view.scroll.y, initial_scroll)
      test.equal(view.scroll.to.y, initial_scroll)
      view:update()
      test.ok(
        math.abs(view.scroll.y - initial_scroll) < view.size.y,
        "one caret-row move must not teleport the current viewport"
      )
      test.ok(
        math.abs(view.scroll.to.y - initial_scroll) < view.size.y,
        "one caret-row move must not target an image-sized scroll correction"
      )
    end)
    core.active_view = old_active
    canvas.load_image = old_load_image
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("scrolls to the raw image source row instead of the image bottom", function()
    local image_path = USERDIR .. PATHSEP
      .. "markdown-live-raw-source-scroll-" .. system.get_process_id() .. ".png"
    local fp = test.not_nil(io.open(image_path, "wb"))
    fp:write("png")
    fp:close()
    local image_url = common.basename and common.basename(image_path)
      or image_path:match("[^" .. PATHSEP .. "]+$")
    local source = "![[" .. image_url .. "]]"
    local view, buffer = make_view(
      source .. "\nfollowing line", USERDIR .. PATHSEP .. "raw-source-scroll-note.md"
    )
    view.size.x, view.size.y = 420, 220
    view:set_wrapping_enabled(true)
    buffer:set_selection(1, 5)

    local old_load_image = canvas.load_image
    local old_active = core.active_view
    canvas.load_image = function()
      return {
        get_size = function() return 1295, 1600 end,
        scaled = function(self) return self end,
      }
    end
    local ok, err = pcall(function()
      refresh(view)
      core.active_view = view
      view:scroll_to_make_visible(1, 5, true)
      test.ok(
        view.scroll.to.y < view:get_line_height() * 2,
        "raw image source scrolling must not target the image bottom"
      )
    end)
    core.active_view = old_active
    canvas.load_image = old_load_image
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("selects only the suffix caret row with Shift+Home below an inline image", function()
    with_inline_image_text_fixture(function(view, buffer, fixture)
      local old_active = core.active_view
      core.active_view = view
      buffer:set_selection(1, #fixture.source + 1)
      command.perform("core:select_to_start_of_indentation")
      core.active_view = old_active

      local line1, col1, line2, col2 = buffer:get_selection()
      test.same({ line1, col1, line2, col2 }, {
        1, fixture.image_end, 1, #fixture.source + 1,
      })
    end)
  end)

  test.it("keeps inline-image caret-row navigation when soft wrapping is disabled", function()
    with_inline_image_text_fixture(function(view, buffer, fixture)
      local old_active = core.active_view
      core.active_view = view
      view:set_wrapping_enabled(false)

      buffer:set_selection(2, 1)
      command.perform("core:move_to_previous_line")
      local line, col = buffer:get_selection()
      test.equal(line, 1)
      test.equal(col, fixture.image_end)

      buffer:set_selection(1, #fixture.source + 1)
      command.perform("core:select_to_start_of_indentation")
      core.active_view = old_active
      local line1, col1, line2, col2 = buffer:get_selection()
      test.same({ line1, col1, line2, col2 }, {
        1, fixture.image_end, 1, #fixture.source + 1,
      })
    end)
  end)

  test.it("soft-wraps suffix text as it is typed below an inline image", function()
    with_inline_image_text_fixture(function(view, buffer, fixture)
      local old_active = core.active_view
      core.active_view = view
      view.size.x = 180
      view:update_wrap_cache()
      buffer:set_selection(1, #fixture.source + 1)
      view:on_text_input(" with enough additional words to wrap onto several rows")

      test.equal(test.not_nil(markdown_model.peek(buffer)).status, "pending")
      local pending = test.not_nil(view:get_line_render(1))
      local has_image = false
      for _, fragment in ipairs(pending.fragments or {}) do
        test.equal(fragment.on_mouse_pressed, nil)
        if fragment.widget then
          test.equal(fragment.widget.on_mouse_pressed, nil)
          has_image = has_image or fragment.widget.type == "image"
        end
      end
      test.ok(has_image, "the image must stay visible during the pending edit")

      command.perform("core:move_to_previous_line")
      core.active_view = old_active
      local line, col = buffer:get_selection()
      test.equal(line, 1)
      test.ok(col > fixture.image_end, "expected Up to remain within wrapped suffix text")
    end)
  end)

  test.it("shows unresolved image embeds as loading while the vault indexes", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-image-indexing-" .. system.get_process_id()
    test.ok(common.mkdirp(root))
    local old_projects = core.projects
    core.projects = { Project(root) }
    local wait_for_snapshot, release_snapshot, restore_snapshot = hold_vault_snapshot_delivery(root)
    local view, buffer = make_view("![[not-yet-indexed.png]]\nnext", root .. PATHSEP .. "Source.md")
    buffer:set_selection(2, 1)
    local ok, err = pcall(function()
      refresh(view)
      test.ok(wait_for_snapshot(15), "the vault snapshot did not reach the worker boundary")
      local loading
      for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
        if fragment.image_status then loading = fragment break end
      end
      test.equal(test.not_nil(loading).text, "[loading image: not-yet-indexed.png]")

      release_snapshot()
      test.ok(wait_until(function()
        for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
          if fragment.image_status
              and fragment.text == "[image unavailable: not-yet-indexed.png]" then
            return true
          end
        end
        return false
      end, 15), "the missing image did not resolve after vault publication")
    end)
    markdown.live_render.detach(view)
    restore_snapshot()
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("publishes a pending preview from an attachment-only vault", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-attachment-only-" .. system.get_process_id()
    local media = root .. PATHSEP .. "attachments"
    test.ok(common.mkdirp(media))
    local image_path = media .. PATHSEP .. "Pasted image.png"
    local image = test.not_nil(io.open(image_path, "wb"))
    image:write("png")
    image:close()

    local old_projects = core.projects
    local old_load_image = canvas.load_image
    local view
    core.projects = { Project(root) }
    local wait_for_snapshot, release_snapshot, restore_snapshot = hold_vault_snapshot_delivery(root)
    canvas.load_image = function(path)
      if common.path_equals(path, image_path) then
        return {
          get_size = function() return 80, 40 end,
          scaled = function(self) return self end,
        }
      end
      return old_load_image(path)
    end

    local function rendered_image()
      for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
        if fragment.widget and fragment.widget.type == "image" then return fragment end
      end
    end

    local ok, err = pcall(function()
      local buffer
      view, buffer = make_view(
        "![[Pasted image.png]]\nnext", root .. PATHSEP .. "Source.md"
      )
      buffer:set_selection(2, 1)
      refresh(view)
      test.ok(wait_for_snapshot(15), "the vault snapshot did not reach the worker boundary")
      test.match(visible_render_text(view, 1), "[loading image:", nil, true)

      release_snapshot()
      test.ok(wait_until(rendered_image, 15),
        "the attachment image did not replace its pending preview")
    end)
    if view then markdown.live_render.detach(view) end
    restore_snapshot()
    canvas.load_image = old_load_image
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("renders wikilink image embeds from Obsidian attachmentFolderPath", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-attachments-" .. system.get_process_id()
    local obsidian = root .. PATHSEP .. ".obsidian"
    local media = root .. PATHSEP .. "configured-media"
    local ok, err = common.mkdirp(obsidian)
    test.ok(ok, err)
    ok, err = common.mkdirp(media)
    test.ok(ok, err)
    local app = io.open(obsidian .. PATHSEP .. "app.json", "wb")
    test.not_nil(app)
    app:write([[{"attachmentFolderPath":"./configured-media"}]])
    app:close()
    local image_path = media .. PATHSEP .. "diagram.png"
    local fp = io.open(image_path, "wb")
    test.not_nil(fp)
    fp:write("png")
    fp:close()

    local view, buffer = make_view("![[diagram.png]]\nother", root .. PATHSEP .. "Planificación Fabricación.md")
    buffer:set_selection(2, 1)
    local old_load_image = canvas.load_image
    local loaded_path
    canvas.load_image = function(path)
      loaded_path = path
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end

    local rendered_ok, rendered_err = pcall(function()
      refresh(view)
      local image_fragment
      for _, fragment in ipairs(test.not_nil(view:get_line_render(1)).fragments or {}) do
        if fragment.widget and fragment.widget.type == "image" then image_fragment = fragment break end
      end
      test.not_nil(image_fragment)
      test.ok(common.path_equals(test.not_nil(loaded_path), image_path))
    end)
    canvas.load_image = old_load_image
    os.remove(image_path)
    common.rm(root, true)
    if not rendered_ok then error(rendered_err, 0) end
  end)

  test.it("renders wikilink images found by unique filename anywhere in an Obsidian vault", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-vault-images-" .. system.get_process_id()
    local obsidian = root .. PATHSEP .. ".obsidian"
    local notes = root .. PATHSEP .. "SISTEMAS"
    local media = notes .. PATHSEP .. "attachments"
    test.ok(common.mkdirp(obsidian))
    test.ok(common.mkdirp(media))
    local app = test.not_nil(io.open(obsidian .. PATHSEP .. "app.json", "wb"))
    app:write("{}")
    app:close()
    local image_path = media .. PATHSEP .. "Pasted image.png"
    local image = test.not_nil(io.open(image_path, "wb"))
    image:write("png")
    image:close()

    local source = notes .. PATHSEP .. "AP 4g.md"
    local old_projects = core.projects
    local old_load_image = canvas.load_image
    local view
    core.projects = { Project(root) }
    markdown.vault_index.get_index(root):rebuild("vault-image-ui-test")
    local loaded_path
    canvas.load_image = function(path)
      loaded_path = path
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end

    local ok, err = pcall(function()
      local buffer
      view, buffer = make_view("![[Pasted image.png]]\nother", source)
      buffer:set_selection(2, 1)
      refresh(view)
      local rendered = test.not_nil(view:get_line_render(1))
      local image_fragment
      for _, fragment in ipairs(rendered.fragments or {}) do
        if fragment.widget and fragment.widget.type == "image" then
          image_fragment = fragment
          break
        end
      end
      test.not_nil(image_fragment)
      test.ok(common.path_equals(test.not_nil(loaded_path), image_path))
    end)
    if view then markdown.live_render.detach(view) end
    canvas.load_image = old_load_image
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("keeps a published image preview while the vault refreshes", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-image-refresh-" .. system.get_process_id()
    local notes = root .. PATHSEP .. "SISTEMAS"
    local media = notes .. PATHSEP .. "attachments"
    test.ok(common.mkdirp(media))
    local image_path = media .. PATHSEP .. "Pasted image.png"
    local image = test.not_nil(io.open(image_path, "wb"))
    image:write("png")
    image:close()
    local source_path = notes .. PATHSEP .. "Source.md"
    local source_file = test.not_nil(io.open(source_path, "wb"))
    source_file:write("![[Pasted image.png]]\n")
    source_file:close()

    local old_projects = core.projects
    local old_load_image = canvas.load_image
    local view
    core.projects = { Project(root) }
    local index = markdown.vault_index.get_index(root):rebuild("image-refresh-fixture")
    canvas.load_image = function()
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end

    local function rendered_image()
      for _, fragment in ipairs(view:get_line_render(1).fragments or {}) do
        if fragment.widget and fragment.widget.type == "image" then return fragment end
      end
    end

    local ok, err = pcall(function()
      local buffer
      view, buffer = make_view("![[Pasted image.png]]\nnext", source_path)
      buffer:set_selection(2, 1)
      refresh(view)
      test.not_nil(rendered_image())
      canvas.load_image = old_load_image

      index:rebuild("image-refresh-settle")
      index:rebuild_async("image-refresh-regression")
      test.equal(index.status, "indexing")
      view:invalidate_line_render("image-refresh-regression", 1, 1)

      test.not_nil(
        rendered_image(),
        "a refresh must keep using the last published attachment snapshot"
      )
      test.ok(wait_status(index, "ready"))
    end)
    if view then markdown.live_render.detach(view) end
    canvas.load_image = old_load_image
    core.projects = old_projects
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)

  test.it("uses a hand cursor over clickable rendered images", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-hover-image-" .. system.get_process_id() .. ".png"
    local fp = io.open(image_path, "wb")
    test.not_nil(fp)
    fp:write("png")
    fp:close()
    local image_url = common.basename and common.basename(image_path) or image_path:match("[^" .. PATHSEP .. "]+$")
    local view, buffer = make_view("![[" .. image_url .. "]]\nother", USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(2, 1)
    local old_load_image = canvas.load_image
    canvas.load_image = function()
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end

    refresh(view)
    local x, y = view:get_line_screen_position(1)
    view:on_mouse_moved(x + 10, y + 10, 0, 0)
    local cursor = view.cursor

    canvas.load_image = old_load_image
    os.remove(image_path)
    test.equal(cursor, "hand")
  end)

  test.it("updates image hover under a stationary pointer while scrolling", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-scroll-hover-image-"
      .. system.get_process_id() .. ".png"
    local fp = test.not_nil(io.open(image_path, "wb"))
    fp:write("png")
    fp:close()
    local image_url = common.basename and common.basename(image_path)
      or image_path:match("[^" .. PATHSEP .. "]+$")
    local view
    local old_load_image = canvas.load_image
    local old_transitions = config.transitions
    local root = core.root_panel
    local old_mouse_x, old_mouse_y = root.mouse.x, root.mouse.y
    local old_overlapping_view = root.overlapping_view
    local ok, err = pcall(function()
      canvas.load_image = function()
        return {
          get_size = function() return 80, 40 end,
          scaled = function(self) return self end,
        }
      end
      local buffer
      view, buffer = make_view(
        "![[" .. image_url .. "]]\n" .. string.rep("other\n", 20),
        USERDIR .. PATHSEP .. "scroll-hover-note.md"
      )
      buffer:set_selection(2, 1)
      refresh(view)
      view:update()

      local x, y = view:get_line_screen_position(1)
      x, y = x + 10, y + view:get_line_render(1).position_rows[1].height + 10
      root.mouse.x, root.mouse.y = x, y
      root.overlapping_view = view
      view:on_mouse_moved(x, y, 0, 0)
      local hovered = test.not_nil(view.hovered_render_fragment)
      test.equal(hovered.widget.type, "image")

      config.transitions = false
      view.scroll.y, view.scroll.to.y = 0, 80
      view:update()
      test.equal(view.hovered_render_fragment, nil)
      test.equal(view.cursor, "ibeam")
      test.not_ok(hovered.hovered)
    end)
    canvas.load_image = old_load_image
    config.transitions = old_transitions
    root.mouse.x, root.mouse.y = old_mouse_x, old_mouse_y
    root.overlapping_view = old_overlapping_view
    if view then markdown.live_render.detach(view) end
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("opens a clicked rendered image in the Image Overlay", function()
    local image_path = USERDIR .. PATHSEP .. "markdown-live-click-image-" .. system.get_process_id() .. ".png"
    test.ok(canvas.new(80, 40, { 20, 120, 220, 255 }, true):save_image(image_path))
    local image_url = common.basename and common.basename(image_path) or image_path:match("[^" .. PATHSEP .. "]+$")
    local view, buffer = make_view("![[" .. image_url .. "]]\nother", USERDIR .. PATHSEP .. "note.md")
    buffer:set_selection(2, 1)
    local overlay = require "core.image_overlay"
    local old_open = common.open_in_system
    local opened_path
    common.open_in_system = function(path)
      opened_path = path
      return true
    end

    local ok, err = pcall(function()
      refresh(view)
      local x, y = view:get_line_screen_position(1)
      local link_row = view:get_line_render(1).position_rows[1]
      test.ok(view:on_mouse_pressed("left", x + 10, y + link_row.height + 10, 1))
      test.equal(opened_path, nil)
      test.ok(overlay.is_open())
      test.equal(overlay.get_view().path, image_path)
      local line = buffer:get_selection()
      test.equal(line, 1)
    end)
    overlay.close()
    common.open_in_system = old_open
    os.remove(image_path)
    if not ok then error(err, 0) end
  end)

  test.it("honors disabled live image rendering", function(context)
    local old = config.markdown_live_render_images
    context.cleanup = function() config.markdown_live_render_images = old end
    config.markdown_live_render_images = false
    local view, buffer = make_view("![Alt](image.png)\nother", "note.md")
    buffer:set_selection(2, 1)
    refresh(view)
    local link_width = live_body_font(view):get_width("Alt")
    test.equal(view:get_col_x_offset(1, #"![Alt](image.png)" + 1), link_width)
  end)

  test.it("keeps Markdown rendering active in a split after the first View closes", function()
    local first, buffer = make_view("# Title\nplain", "note.md")
    local second = Editor(buffer)
    second.position.x, second.position.y = 0, 0
    second.size.x, second.size.y = 500, 200
    first:with_selection_state(function() buffer:set_selection(2, 1) end)
    local old_active = core.active_view
    local ok, err = pcall(function()
      refresh(first)
      core.active_view = second
      second:with_selection_state(function() buffer:set_selection(2, 1) end)
      refresh(second)
      test.equal(visible_render_text(second, 1), "Title")

      local closed = false
      first:try_close(function() closed = true end)
      test.equal(closed, true)
      test.equal(visible_render_text(second, 1), "Title")

      buffer:set_filename("note.txt", "note.txt")
      test.equal(visible_render_text(second, 1), "# Title")
      buffer:set_filename("note.md", "note.md")
      refresh(second)
      second:with_selection_state(function() buffer:set_selection(2, 1) end)
      test.equal(visible_render_text(second, 1), "Title")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("shows source Markdown after its Buffer closes", function()
    local view, buffer = make_view("# Title\nplain", "note.md")
    view:with_selection_state(function() buffer:set_selection(2, 1) end)
    local old_active = core.active_view
    local ok, err = pcall(function()
      core.active_view = view
      refresh(view)
      test.equal(visible_render_text(view, 1), "Title")
      buffer:on_close()
      test.equal(visible_render_text(view, 1), "# Title")
    end)
    core.active_view = old_active
    if not ok then error(err, 0) end
  end)

  test.it("resolves links from the Project that owns a renamed Buffer", function()
    local root1 = USERDIR .. PATHSEP .. "markdown-live-index-one-" .. system.get_process_id()
    local root2 = USERDIR .. PATHSEP .. "markdown-live-index-two-" .. system.get_process_id()
    test.ok(common.mkdirp(root1))
    test.ok(common.mkdirp(root2))
    local function write(path, text)
      local file = test.not_nil(io.open(path, "wb"))
      file:write(text)
      file:close()
    end
    write(root1 .. PATHSEP .. "Target.md", "# First project\n")
    write(root2 .. PATHSEP .. "Target.md", "# Second project\n")
    local old_projects = core.projects
    core.projects = { Project(root1), Project(root2) }
    local first_index = markdown.vault_index.get_index(root1)
    local second_index = markdown.vault_index.get_index(root2)
    first_index:rebuild("move-buffer-link-test")
    second_index:rebuild("move-buffer-link-test")
    local old_active = core.active_view
    local old_open_file = core.open_file
    local opened
    core.open_file = function(path)
      opened = common.normalize_path(path)
      return {}
    end
    local ok, err = pcall(function()
      test.ok(wait_status(first_index, "ready", 15), "the first Project index did not finish")
      test.ok(wait_status(second_index, "ready", 15), "the second Project index did not finish")
      local path1 = root1 .. PATHSEP .. "Source.md"
      local path2 = root2 .. PATHSEP .. "Source.md"
      local view, buffer = make_view("[[Target]]\nplain", path1)
      buffer:set_selection(1, 5)
      refresh(view)
      core.active_view = view
      test.ok(command.perform("markdown:open_link"))
      test.equal(opened, common.normalize_path(root1 .. PATHSEP .. "Target.md"))

      opened = nil
      buffer:set_filename(path2, path2)
      refresh(view)
      core.active_view = view
      buffer:set_selection(1, 5)
      test.ok(command.perform("markdown:open_link"))
      test.equal(opened, common.normalize_path(root2 .. PATHSEP .. "Target.md"))
    end)
    core.open_file = old_open_file
    core.active_view = old_active
    core.projects = old_projects
    common.rm(root1, true)
    common.rm(root2, true)
    if not ok then error(err, 0) end
  end)

  test.it("updates Markdown and relative images when a Buffer filename changes", function()
    local root = USERDIR .. PATHSEP .. "markdown-live-filename-" .. system.get_process_id()
    local moved = root .. PATHSEP .. "moved"
    test.ok(common.mkdirp(moved))
    for _, path in ipairs({ root .. PATHSEP .. "image.png", moved .. PATHSEP .. "image.png" }) do
      local file = test.not_nil(io.open(path, "wb"))
      file:write("png")
      file:close()
    end
    local view, buffer = make_view(
      "# Title\n![Alt](image.png)", root .. PATHSEP .. "note.md"
    )
    local suffix = tostring(test_buffer_id)
    view:with_selection_state(function() buffer:set_selection(2, 1) end)
    local old_load_image = canvas.load_image
    local loaded_path
    local old_active = core.active_view
    canvas.load_image = function(path)
      loaded_path = path
      return {
        get_size = function() return 80, 40 end,
        scaled = function(self) return self end,
      }
    end
    local ok, err = pcall(function()
      core.active_view = view
      refresh(view)
      test.equal(visible_render_text(view, 1), "Title")
      view:get_line_render(2)
      test.ok(common.path_equals(test.not_nil(loaded_path), root .. PATHSEP .. "image.png"))

      buffer:set_filename("note.txt", "note-" .. suffix .. ".txt")
      test.equal(visible_render_text(view, 1), "# Title")

      buffer:set_filename("note.md", "note-" .. suffix .. ".md")
      refresh(view)
      view:with_selection_state(function() buffer:set_selection(2, 1) end)
      test.equal(visible_render_text(view, 1), "Title")

      loaded_path = nil
      buffer:set_filename(moved .. PATHSEP .. "note.md",
        moved .. PATHSEP .. "note-" .. suffix .. ".md")
      refresh(view)
      view:with_selection_state(function() buffer:set_selection(2, 1) end)
      test.equal(visible_render_text(view, 1), "Title")
      view:get_line_render(2)
      test.ok(common.path_equals(test.not_nil(loaded_path), moved .. PATHSEP .. "image.png"),
        "the renamed note kept its old relative image")
    end)
    canvas.load_image = old_load_image
    core.active_view = old_active
    markdown.live_render.detach(view)
    common.rm(root, true)
    if not ok then error(err, 0) end
  end)
end)
