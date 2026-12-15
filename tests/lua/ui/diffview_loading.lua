local core = require "core"
local config = require "core.config"
local command = require "core.command"
local test = require "core.test"
local diffview = require "plugins.diffview"

local function settle(view)
  local deadline = system.get_time() + 10
  while view.updater_idx do
    test.ok(system.get_time() < deadline, "diff computation did not finish")
    coroutine.yield(0.01)
  end
  view:update()
end

local function replace(buffer, text)
  buffer:apply_edits({ {
    line1 = 1, col1 = 1, line2 = #buffer.lines, col2 = math.huge, text = text,
  } }, { type = "paste", merge_undo = false })
end

local function shows_loading(view)
  local draw_text = renderer.draw_text
  local saved = {}
  for _, name in ipairs {
    "draw_rect", "draw_rect_grid", "draw_rounded_rect", "draw_poly",
    "set_clip_rect", "draw_text_known_bounds",
  } do
    saved[name] = renderer[name]
    renderer[name] = function() end
  end
  local shown = false
  renderer.draw_text = function(font, text, x, y, color, opts)
    if text == "Computing differences..." then shown = true end
    return x + font:get_width(text, opts)
  end
  local ok, err = pcall(function() view:draw() end)
  renderer.draw_text = draw_text
  for name, fn in pairs(saved) do renderer[name] = fn end
  if not ok then error(err, 0) end
  return shown
end

test.describe("Diff View pending comparisons", function()
  test.before_each(function(context)
    context.get_time = system.get_time
    context.active_view = core.active_view
    context.layout = config.plugins.diffview.layout
    context.whitespace = config.plugins.diffview.whitespace_mode
    context.get_clipboard = system.get_clipboard
  end)

  test.after_each(function(context)
    system.get_time = context.get_time
    system.get_clipboard = context.get_clipboard
    if context.view then context.view:on_close() end
    core.active_view = context.active_view
    config.plugins.diffview.layout = context.layout
    config.plugins.diffview.whitespace_mode = context.whitespace
  end)

  test.it("hides brief comparisons and shows comparisons that remain pending", function(context)
    local now = context.get_time()
    system.get_time = function() return now end
    local view = diffview.string_to_string("before\n", "after\n", "Before", "After", true)
    context.view = view
    view.size.x, view.size.y = 800, 600
    -- Do not yield: the comparison has not run yet.
    test.ok(not shows_loading(view), "a new comparison must not flash a loading message")
    now = now + 10
    view:update()
    test.ok(shows_loading(view), "a long comparison must show a loading message")

    system.get_time = context.get_time
    settle(view)
    test.ok(not shows_loading(view), "a finished comparison must hide the loading message")
  end)

  test.it("accepts another paste while comparing large wrapped records", function(context)
    config.plugins.diffview.layout = "side-by-side"
    local records = {}
    for i = 1, 448 do
      records[i] = i .. string.rep("\tCell(date=null, duration=null, delta=null)", 24)
    end
    local text = table.concat(records, "\n")
    local view = diffview.open({ contents = {
      diffview.content.text(text, { editable = true }), diffview.content.text(text),
    }, auto_reveal_first_change = false }, true)
    context.view = view
    view.size.x, view.size.y = 1100, 600
    settle(view)
    local left = view.buffer_view_a
    core.set_active_view(left)
    local function paste(value)
      system.get_clipboard = function() return value end
      test.ok(command.perform("core:select_all"))
      test.ok(command.perform("core:paste"))
      view:update()
    end
    paste(string.rep("summary\n", 17) .. "end")
    test.equal(#left.buffer.lines, 18)
    coroutine.yield(0)
    paste(records[1])
    settle(view)
    test.equal(view.diff_model:line_state("a", 1), "equal")
    test.equal(view:get_change_stats().deleted, 0)
    test.equal(view:get_change_stats().inserted, #records - 1)
    test.equal(view.diff_model:map_line("b", #records), 1)
  end)

  test.it("matches the current text after same-size edits and whitespace changes", function(context)
    local model = require "plugins.diff.model"
    local prefix = string.rep("  stable \n", 300)
    local view = diffview.string_to_string(prefix .. "old\nend\n", prefix .. "new\nend\n", "Left", "Right", true)
    context.view = view
    view.size.x, view.size.y = 900, 600
    local a, b = view.side_buffers[1], view.side_buffers[2]
    for _, mode in ipairs { "none", "trim", "ignore" } do
      config.plugins.diffview.whitespace_mode = mode
      replace(a, prefix .. "new\nend\n")
      coroutine.yield(0)
      replace(a, prefix .. " old \ne nd\n")
      settle(view)
      local expected = model.compute(a.lines, b.lines, { whitespace_mode = mode })
      test.same(view.diff_model.alignment, expected.alignment)
      test.same(view:get_change_stats(), expected.stats)
      test.same(view.diff_model:inline_ranges("a", 301), expected:inline_ranges("a", 301))
    end
    replace(a, prefix .. "closed\nend\n")
    coroutine.yield(0)
    view:on_close()
    context.view = nil
    test.is_nil(view.updater_idx)
  end)

  for _, layout in ipairs { "side-by-side", "unified" } do
    for _, side in ipairs { 1, 2 } do
      test.it("renders a shorter paste before recomputing " .. layout .. " side " .. side, function(context)
        config.plugins.diffview.layout = layout
        local head = string.rep("prefix\n", 24)
        local tail = "boundary\nnext\nfinish\nlast"
        local short = head .. tail
        local long = head .. string.rep("extra\n", 16) .. tail
        local view = diffview.string_to_string(side == 1 and short or long,
          side == 1 and long or short, "Left", "Right", true)
        context.view = view
        view.size.x, view.size.y = 900, 600
        settle(view)
        local buffer = view.side_buffers[side]
        replace(buffer, "pasted")
        -- The event loop lays out the new text before the comparison thread runs.
        view:update()
        shows_loading(view)
        test.equal(#view:diff_points_of_interest(side == 1), 0, "old change targets survived the paste")
        test.equal(view.unified_view:get_source_screen_position(1, 25), nil, "old removed row survived the paste")
        buffer:undo()
        view:update()
        shows_loading(view)
        replace(buffer, long)
        settle(view)
        test.equal(view:get_change_stats().total, 0, "a superseded comparison won")
      end)
    end
  end
end)
