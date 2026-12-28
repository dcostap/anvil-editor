local core = require "core"
local scale = require "plugins.scale"
local config = require "core.config"
local style = require "core.style"
local test = require "core.test"

-- Display changes enter through the platform event queue, not core.on_event.
local function display_changed(value)
  local poll_event, pending = system.poll_event, true
  system.poll_event = function()
    if pending then pending = false; return "scalechanged", value end
  end
  local ok, err = pcall(core.step, system.get_time(), { immediate = true })
  system.poll_event = poll_event
  if not ok then error(err) end
end

test.describe("font scaling", function()
  test.after_each(function(context)
    if context.original_status_message then
      core.status_bar.show_message = context.original_status_message
    end
    if context.default_scale then DEFAULT_SCALE = context.default_scale end
    if context.interface_scale then scale.set(context.interface_scale) end
    if context.code_scale then scale.set_code(context.code_scale) end
    if context.use_mousewheel ~= nil then config.plugins.scale.use_mousewheel = context.use_mousewheel end
    if context.autodetect ~= nil then config.plugins.scale.autodetect = context.autodetect end
  end)

  test.it("applies a Zoom that another Project reports", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    scale.increase()
    scale.increase_code()
    local interface, code = scale.get(), scale.get_code()

    -- Another process starts at the display scale, then the shell reports the saved Zoom.
    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    core.on_event("zoomchanged", interface / DEFAULT_SCALE, code / DEFAULT_SCALE)

    test.near(scale.get(), interface, 0.000001)
    test.near(scale.get_code(), code, 0.000001)
  end)

  test.it("zooms from a Sidebar wheel request without changing focus", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    local active = core.active_view

    core.on_event("zoomwheel", 1)

    test.ok(scale.get() > DEFAULT_SCALE, "Sidebar wheel did not increase interface Zoom")
    test.ok(scale.get_code() > DEFAULT_SCALE, "Sidebar wheel did not increase text Zoom")
    test.equal(core.active_view, active)
    core.on_event("zoomwheel", -1)
    test.near(scale.get(), DEFAULT_SCALE, 0.000001)
    test.near(scale.get_code(), DEFAULT_SCALE, 0.000001)
  end)

  test.it("ignores Sidebar Zoom wheel requests when wheel Zoom is disabled", function(context)
    context.use_mousewheel = config.plugins.scale.use_mousewheel
    config.plugins.scale.use_mousewheel = false
    local interface, code = scale.get(), scale.get_code()

    core.on_event("zoomwheel", 1)
    core.on_event("zoomwheel", -1)

    test.equal(scale.get(), interface)
    test.equal(scale.get_code(), code)
  end)

  test.it("keeps a saved Zoom relative to the display scale", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    context.default_scale = DEFAULT_SCALE
    DEFAULT_SCALE = 1
    scale.set(1)
    scale.set_code(1)
    scale.increase()
    local ratio = scale.get()

    -- A process on a display at twice the scale.
    DEFAULT_SCALE = 2
    scale.set(2)
    scale.set_code(2)
    core.on_event("zoomchanged", ratio, ratio)

    test.near(scale.get(), 2 * ratio, 0.000001)
    test.near(scale.get_code(), 2 * ratio, 0.000001)
  end)

  test.it("keeps Zoom through invalid sleep and wake display reports", function(context)
    context.interface_scale, context.code_scale = scale.get(), scale.get_code()
    context.default_scale, context.autodetect = DEFAULT_SCALE, config.plugins.scale.autodetect
    config.plugins.scale.autodetect = true
    DEFAULT_SCALE = 1
    core.on_event("zoomchanged", 15 / 14, 1.5)
    local ui_size, code_size = style.font:get_size(), style.code_font:get_size()

    -- The sleep report from the incident, then invalid numeric reports.
    for _, value in ipairs { 1 / 16, 0, -1, math.huge, 0 / 0 } do
      display_changed(value)
      test.equal(DEFAULT_SCALE, 1)
      test.near(style.font:get_size(), ui_size, 0.001)
      test.near(style.code_font:get_size(), code_size, 0.001)
    end
    display_changed(1)
    test.near(style.font:get_size(), ui_size, 0.001)
    test.near(style.code_font:get_size(), code_size, 0.001)
  end)

  test.it("restores independent Zoom ratios after display changes reach size limits", function(context)
    context.interface_scale, context.code_scale = scale.get(), scale.get_code()
    context.default_scale, context.autodetect = DEFAULT_SCALE, config.plugins.scale.autodetect
    config.plugins.scale.autodetect = true
    DEFAULT_SCALE = 1
    core.on_event("zoomchanged", 0.5, 2)
    local ui_size, code_size = style.font:get_size(), style.code_font:get_size()

    display_changed(2)
    test.near(scale.get(), 1, 0.000001)
    test.near(scale.get_code(), 4, 0.000001)

    -- Reach the lower and upper size limits, repeat reports, then return.
    for _, value in ipairs { 0.25, 0.25, 4, 4, 1, 2, 1 } do
      display_changed(value)
      test.equal(DEFAULT_SCALE, value)
    end
    test.near(scale.get(), 0.5, 0.000001)
    test.near(scale.get_code(), 2, 0.000001)
    test.near(style.font:get_size(), ui_size, 0.001)
    test.near(style.code_font:get_size(), code_size, 0.001)

    -- A shared Zoom received at a size limit must also survive the return.
    display_changed(4)
    core.on_event("zoomchanged", 0.75, 3)
    display_changed(1)
    test.near(scale.get(), 0.75, 0.000001)
    test.near(scale.get_code(), 3, 0.000001)

    -- Changing only text Zoom must not save the limited interface size as its Zoom.
    display_changed(0.25)
    scale.increase_code()
    local saved_interface = require("core.zoom").load()
    test.near(saved_interface, 0.75, 0.000001)
    display_changed(1)
    test.near(scale.get(), 0.75, 0.000001)
  end)

  test.it("scales sizes that a theme or the Title Bar set at startup", function(context)
    local tab = require "core.tab"
    context.interface_scale, context.code_scale = scale.get(), scale.get_code()
    context.default_scale, context.autodetect = DEFAULT_SCALE, config.plugins.scale.autodetect
    config.plugins.scale.autodetect = true
    local function sizes()
      return {
        sticky_shadow = style.sticky_scroll_shadow_height, preview_shadow = style.poi_preview_shadow_size,
        tab_min = config.integrated_titlebar_tab_min_width, tab_max = config.integrated_titlebar_tab_max_width,
        tab_top = tab.top_inset(), tab_side = tab.side_inset(),
      }
    end
    display_changed(1)
    local before = sizes()
    display_changed(2)
    for name, size in pairs(sizes()) do test.near(size, before[name] * 2, 1, name .. " kept its old scale") end
    display_changed(1)
    for name, size in pairs(sizes()) do test.near(size, before[name], 0.001, name .. " did not return") end
  end)

  for _, wrapped in ipairs { false, true } do
    test.it("keeps the top line of each Editor after a display change, wrapped=" .. tostring(wrapped), function(context)
      local panes, Buffer, Editor = require "core.panes", require "core.buffer", require "core.editor"
      local wrapping = require "core.linewrapping"
      context.interface_scale, context.code_scale = scale.get(), scale.get_code()
      context.default_scale, context.autodetect = DEFAULT_SCALE, config.plugins.scale.autodetect
      config.plugins.scale.autodetect = true
      local old_active, old_width, old_height = core.active_view, core.root_panel.size.x, core.root_panel.size.y
      panes.reset_for_tests()
      core.root_panel.size.x, core.root_panel.size.y = 1000, 600
      display_changed(1)
      local lines = {}
      for i = 1, 2000 do lines[i] = "line " .. i .. (i % 5 == 0 and string.rep(" words to wrap", 30) or "") end
      local views = {}
      local function open(name, opts)
        local buffer = Buffer(nil, nil, true)
        buffer:insert(1, 1, table.concat(lines, "\n"))
        local view = Editor(buffer)
        view:set_wrapping_enabled(wrapped)
        views[name] = view
        return panes.place(function() return view end, opts)
      end
      local function settle()
        for _ = 1, 5 do core.root_panel:update(); coroutine.yield(0.02) end
        for _, view in pairs(views) do wrapping.complete_async_reconstruction(view) end
        core.root_panel:update()
      end
      local function top_line(view)
        local row = view:get_visual_row_at_y(math.max(0, view.scroll.y - style.padding.y))
        return (view:get_visual_row_line_col(row))
      end
      local function scroll(view)
        settle()
        view.scroll.y = style.padding.y + view:get_visual_row_y_offset(view:get_visual_row(1001, 1))
        view.scroll.to.y = view.scroll.y
        settle()
        test.equal(top_line(view), 1001)
      end
      local ok, err = pcall(function()
        open("hidden", { placement = "new", focus = true })
        local hidden = panes.pane_for_view(views.hidden)
        scroll(views.hidden)
        open("split", { placement = "new", focus = true })
        scroll(views.split)
        open("active", { placement = "split", direction = "right", focus = true })
        settle()
        test.equal(top_line(views.split), 1001, "The split moved when its width changed")
        for _, value in ipairs { 2.25, 1 } do
          display_changed(value)
          settle()
          test.near(top_line(views.split), 1001, 1, "The other split moved at scale " .. value)
        end
        display_changed(2.25)
        settle()
        panes.focus(hidden)
        settle()
        test.near(top_line(views.hidden), 1001, 1, "The hidden Pane moved")
      end)
      core.active_view = old_active
      panes.reset_for_tests()
      for _, view in pairs(views) do view:on_close() end
      core.root_panel.size.x, core.root_panel.size.y = old_width, old_height
      if not ok then error(err, 0) end
    end)
  end

  test.it("scales shared interface fallbacks once", function(context)
    context.interface_scale = scale.get()
    local factor = 1.1
    local fallback = style.font[2]
    local fallback_size = fallback:get_size()
    local view_text_size = style.view_text_font:get_size()
    local markdown_body_size = style.markdown_body_font:get_size()

    scale.set(context.interface_scale * factor)

    test.near(fallback:get_size(), fallback_size * factor, 0.001)
    test.near(style.view_text_font:get_size(), view_text_size * factor, 0.001)
    test.near(style.markdown_body_font:get_size(), markdown_body_size * factor, 0.001)
  end)

  test.it("scales terminal fonts with code fonts", function(context)
    context.code_scale = scale.get_code()
    local factor = 1.1
    local code_size = style.code_font:get_size()
    local terminal_size = style.terminal_font:get_size()
    local fallback = style.code_font[2]
    local fallback_size = fallback:get_size()

    scale.set_code(context.code_scale * factor)

    test.near(style.code_font:get_size(), code_size * factor, 0.001)
    test.near(style.terminal_font:get_size(), terminal_size * factor, 0.001)
    test.near(fallback:get_size(), fallback_size * factor, 0.001)
  end)

  test.it("moves global zoom by one logical font point", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()

    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    local ui_size = style.font:get_size()
    local code_size = style.code_font:get_size()

    scale.increase()

    test.near(style.font:get_size(), ui_size + DEFAULT_SCALE, 0.001)
    test.near(style.code_font:get_size(), code_size + DEFAULT_SCALE, 0.001)
  end)

  test.it("takes larger Zoom steps at large font sizes", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    scale.set(DEFAULT_SCALE * 3)
    scale.set_code(DEFAULT_SCALE * 3)
    local size = style.code_font:get_size()

    scale.increase()
    test.ok(style.code_font:get_size() - size >= 2 * DEFAULT_SCALE - 0.001,
      "a step at three times the default size added only one point")
    scale.decrease()

    test.near(style.code_font:get_size(), size, 0.001)
  end)

  test.it("returns to the default size after the same number of Zoom steps out", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    local size = style.code_font:get_size()

    for _ = 1, 15 do scale.increase() end
    for _ = 1, 15 do scale.decrease() end

    test.near(style.code_font:get_size(), size, 0.001)
  end)

  test.it("reports the new font size after global zoom", function(context)
    context.interface_scale = scale.get()
    context.code_scale = scale.get_code()
    context.original_status_message = core.status_bar.show_message
    local message
    core.status_bar.show_message = function(_, _, _, text)
      message = text
    end

    scale.set(DEFAULT_SCALE)
    scale.set_code(DEFAULT_SCALE)
    scale.increase()

    test.equal(message, "Font size: 15")
  end)

  test.it("restores Fuzzy Search row spacing after a theme change while zoomed", function(context)
    context.interface_scale = scale.get()
    local row_padding = style.fuzzy_searcher_result_row_padding

    scale.set(context.interface_scale * 1.1)
    core.reload_module "colors.default"
    scale.set(context.interface_scale)

    test.near(style.fuzzy_searcher_result_row_padding, row_padding, 0.001)
  end)

  test.it("resizes fonts derived from interface fonts after Zoom", function(context)
    local ui = require "core.ui"
    context.interface_scale, context.code_scale = scale.get(), scale.get_code()
    test.near(ui.bold_font():get_size(), ui.font():get_size(), 0.001)

    scale.increase()

    test.near(ui.bold_font():get_size(), ui.font():get_size(), 0.001)
  end)
end)
