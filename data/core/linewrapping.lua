local core = require "core"
local perf = require "core.perf"
local common = require "core.common"
local config = require "core.config"
local file_context = require "core.file_context"
local style = require "core.style"

local LineWrapping = {}

-- Larger rewraps on the UI path run in slices after the viewport is wrapped.
LineWrapping.MAX_SYNC_WRAP_LINES = 128

local views_by_buffer = setmetatable({}, { __mode = "k" })
local width_providers = {}
local perf_frame_add = perf.frame_add

function LineWrapping.register_width_provider(id, fn)
  assert(type(id) == "string" and id ~= "", "line wrapping width provider id must be a non-empty string")
  assert(fn == nil or type(fn) == "function", "line wrapping width provider must be a function or nil")
  width_providers[id] = fn
end

function LineWrapping.unregister_width_provider(id)
  width_providers[id] = nil
end

local function configured_width_override(textview)
  local override = config.plugins.linewrapping.width_override
  if type(override) == "function" then return override(textview) end
  return override
end

local function provided_wrap_width(textview)
  for id, provider in pairs(width_providers) do
    local ok, width = pcall(provider, textview)
    if ok and width ~= nil then return width end
    if not ok and core and core.log_quiet then
      core.log_quiet("Line wrapping width provider %s failed for %s: %s", tostring(id), tostring(textview), tostring(width))
    end
  end
end

local function compact_views(buffer, views)
  local compacted = setmetatable({}, { __mode = "v" })
  for _, view in pairs(views) do
    if view and view.buffer == buffer then
      compacted[#compacted + 1] = view
    end
  end
  if #compacted > 0 then
    views_by_buffer[buffer] = compacted
    return compacted
  end
  views_by_buffer[buffer] = nil
end

function LineWrapping.register_textview(textview)
  local buffer = textview and textview.buffer
  if not buffer then return end
  local views = views_by_buffer[buffer]
  if views then
    views = compact_views(buffer, views)
  end
  if not views then
    views = setmetatable({}, { __mode = "v" })
    views_by_buffer[buffer] = views
  end
  for _, view in pairs(views) do
    if view == textview then return end
  end
  views[#views + 1] = textview
end

function LineWrapping.unregister_textview(textview)
  -- A closed View has no consumer for unfinished layout.
  if textview then textview.__async_wrap_reconstruction = nil end
  local buffer = textview and textview.buffer
  local views = buffer and views_by_buffer[buffer]
  if not views then return end
  local compacted = setmetatable({}, { __mode = "v" })
  for _, view in pairs(views) do
    if view and view ~= textview and view.buffer == buffer then
      compacted[#compacted + 1] = view
    end
  end
  views_by_buffer[buffer] = #compacted > 0 and compacted or nil
end

local function each_wrapped_textview(buffer, fn)
  local views = views_by_buffer[buffer]
  if not views then return end
  views = compact_views(buffer, views)
  if not views then return end
  for _, textview in ipairs(views) do
    if textview.wrapped_settings then
      fn(textview)
    end
  end
end

function LineWrapping.notify_buffer_text_input(buffer, result)
  if not result or not result.changed then return end
  each_wrapped_textview(buffer, function(textview)
    LineWrapping.set_wrapped_line_end_affinity(textview, LineWrapping.collect_soft_wrap_row_start_affinity(textview))
  end)
end

function LineWrapping.notify_textview_text_transaction(textview, transaction)
  local ranges = transaction and transaction.changed_ranges
  if not ranges or not textview.wrapped_settings then return end
  local buffer = textview.buffer
  if transaction and transaction.type == "load" then
    -- Prepare replacement rows in slices. Keep committed rows readable until
    -- the replacement is complete and the provider releases its frozen layout.
    textview.__wrap_reload_reconstruction_serial =
      (textview.__wrap_reload_reconstruction_serial or 0) + 1
    local serial = textview.__wrap_reload_reconstruction_serial
    core.add_thread(function()
      coroutine.yield(0)
      if textview.buffer ~= buffer
        or textview.__wrap_reload_reconstruction_serial ~= serial
        or not textview.wrapped_settings
        or textview.__presentation_reload_frozen
      then
        return
      end
      local pending = textview.__async_wrap_reconstruction
      if pending and pending.buffer == buffer
        and pending.revision == (buffer.text_revision or 0)
      then
        core.log_quiet(
          "Reused pending wrapped layout after loaded snapshot for %s revision=%d",
          buffer:get_name(), buffer.text_revision or 0
        )
        return
      end
      local settings = textview.wrapped_settings
      core.log_quiet(
        "Preparing wrapped layout after loaded snapshot for %s revision=%d",
        buffer:get_name(), buffer.text_revision or 0
      )
      LineWrapping.reconstruct_breaks_async(textview, settings.font, settings.width)
    end)
    return
  end
  LineWrapping.rebase_async_transaction(textview, ranges)
  if #ranges == 1 then
    local range = ranges[1]
    if not LineWrapping.update_same_line_suffix_breaks(textview, range, transaction) then
      LineWrapping.update_breaks(textview, range.old_line1, range.old_line2, range.line_delta or 0)
    end
  elseif not LineWrapping.update_multiple_nonstructural_breaks(
    textview, ranges
  ) then
    LineWrapping.reconstruct_breaks(textview, textview.wrapped_settings.font, textview.wrapped_settings.width)
  end
end

---Keep the forward pass after an edit. Repair affected prepared lines later.
function LineWrapping.rebase_async_transaction(textview, ranges)
  local token = textview.__async_wrap_reconstruction
  if not token or token.buffer ~= textview.buffer or #ranges ~= 1
    or token.line_render_invalidation_generation ~= (textview.__line_render_invalidation_generation or 0)
  then return false end
  local range = ranges[1]
  local first, last = range.old_line1, range.old_line2
  local delta = range.line_delta or 0
  if token.line_count + delta ~= #textview.buffer.lines then return false end
  local old_next = token.next_line
  local old_prepared = old_next - 1
  if old_next > last then
    token.next_line = old_next + delta
  elseif old_next >= first then
    token.next_line = first
  end
  local prepared = token.next_line - 1
  local function shift(cache)
    if not cache or first > old_prepared then return end
    if last < old_prepared and delta ~= 0 then
      table.move(cache, last + 1, old_prepared, last + 1 + delta)
    end
    for line = first, math.min(last + delta, prepared) do cache[line] = nil end
    for line = prepared + 1, old_prepared do cache[line] = nil end
  end
  shift(token.line_breaks)
  shift(token.wrapped_line_offsets)
  shift(token.measurement.presentations)
  local dirty = {}
  for line in pairs(token.dirty_lines) do
    if line < first then dirty[line] = true
    elseif line > last then dirty[line + delta] = true end
  end
  local repair_last = math.min(last + delta, prepared)
  -- Render providers can depend on absolute line positions. Repair shifted
  -- prepared plans instead of publishing their former positions or heights.
  if delta ~= 0 and token.has_line_render_providers then repair_last = prepared end
  for line = first, repair_last do dirty[line] = true end
  token.dirty_lines = dirty
  token.line_count = #textview.buffer.lines
  token.revision = textview.buffer.text_revision or 0
  perf_frame_add("linewrapping_async_reconstruct_rebases", 1)
  return true
end

function LineWrapping.notify_buffer_close(buffer)
  views_by_buffer[buffer] = nil
end

---@class config.plugins.linewrapping
---@field mode "letter" | "word"
---@field width_override? number | function():number
---@field guide boolean
---@field guide_color? renderer.color
---@field indent boolean
---@field wrapping_indent integer | "none" | "indent" | "deepIndent"
---@field continuation_indicator string
---@field enable_by_default boolean
---@field max_default_file_size number
---@field require_tokenization boolean
config.plugins.linewrapping.config_spec = {
  name = "Line Wrapping",
  {
    label = "Mode",
    description = "The type of wrapping to perform.",
    path = "mode",
    type = "selection",
    default = "letter",
    values = {
      {"Letters", "letter"},
      {"Words", "word"}
    }
  },
  {
    label = "Guide",
    description = "Whether or not to draw a guide.",
    path = "guide",
    type = "toggle",
    default = true
  },
  {
    label = "Indent",
    description = "Whether or not to follow the indentation of wrapped line.",
    path = "indent",
    type = "toggle",
    default = true
  },
  {
    label = "Wrapping Indent",
    description = "Extra visual spaces added before wrapped continuation lines. Runtime also accepts 'none', 'indent', and 'deepIndent'.",
    path = "wrapping_indent",
    type = "number",
    default = 0
  },
  {
    label = "Continuation Indicator",
    description = "Prefix drawn in the visual indent before each soft-wrapped continuation row.",
    path = "continuation_indicator",
    type = "string",
    default = "↪"
  },
  {
    label = "Enable by Default",
    description = "Whether or not to enable wrapping by default when opening files.",
    path = "enable_by_default",
    type = "toggle",
    default = false
  },
  {
    label = "Maximum Default File Size",
    description = "Maximum file size in bytes for default wrapping.",
    path = "max_default_file_size",
    type = "number",
    default = 2 * 1024 * 1024
  },
  {
    label = "Require Tokenization",
    description = "Use tokenization when applying wrapping.",
    path = "require_tokenization",
    type = "toggle",
    default = false
  }
}

local perf_detail = perf.add_detail
local perf_recording = perf.is_recording
local function perf_diagnostics_active()
  return perf.active() ~= nil
end

local perf_elapsed = perf.frame_elapsed

-- Optimization iterator. The render tokenizer is relatively slow, so if
-- wrapping does not need syntax fonts, expose the whole line as one normal
-- token.
local function spew_tokens(state, emitted)
  if emitted then return end
  local text = state.text or state.buffer:get_utf8_line(state.line)
  if state.scol and state.scol > 1 then text = text:sub(state.scol) end
  return math.huge, "normal", text
end

local function get_tokens(buffer, line, scol, line_text, measurement)
  local require_tokenization = measurement and measurement.require_tokenization
  if require_tokenization == nil then
    require_tokenization = config.plugins.linewrapping.require_tokenization
  end
  if require_tokenization then
    return buffer.highlighter:each_render_token(line, scol)
  end
  return spew_tokens, { buffer = buffer, line = line, scol = scol, text = line_text }, nil
end

local function append_plain_ascii_letter_splits(splits, start_col, byte_len, xoffset, cell_width, width, begin_width)
  local token_end = start_col + byte_len - 1
  local first_capacity = math.floor((width - xoffset) / cell_width)
  local split_col = start_col + math.max(0, first_capacity)
  if split_col > token_end then
    return xoffset + byte_len * cell_width
  end

  local continuation_capacity = math.max(1, math.floor((width - begin_width) / cell_width))
  local last_row_start = split_col
  repeat
    splits[#splits + 1] = split_col
    last_row_start = split_col
    split_col = split_col + continuation_capacity
  until split_col > token_end

  return begin_width + (token_end - last_row_start + 1) * cell_width
end

local function fast_ascii_width(text, cell_width, tab_width)
  local width = 0
  local pos = 1
  while true do
    local tab = text:find("\t", pos, true)
    if not tab then return width + (#text - pos + 1) * cell_width end
    width = width + (tab - pos) * cell_width + tab_width
    pos = tab + 1
  end
end

local function append_ascii_letter_splits_with_tabs(splits, text, start_col, xoffset, cell_width, tab_width, width, begin_width)
  local pos = 1
  local col = start_col
  while pos <= #text do
    local tab = text:find("\t", pos, true)
    local segment_len = (tab and tab or (#text + 1)) - pos
    if segment_len > 0 then
      xoffset = append_plain_ascii_letter_splits(splits, col, segment_len, xoffset, cell_width, width, begin_width)
      col = col + segment_len
      pos = pos + segment_len
    end
    if tab and pos == tab then
      xoffset = xoffset + tab_width
      if xoffset > width then
        splits[#splits + 1] = col
        xoffset = begin_width + tab_width
      end
      col = col + 1
      pos = pos + 1
    end
  end
  return xoffset
end

local function ascii_letter(byte)
  return byte and ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
end

local function ascii_digit(byte)
  return byte and byte >= 48 and byte <= 57
end

local function is_word_wrap_opportunity(text, position, byte)
  if not byte or byte > 127 then return false end
  if byte == 32 or byte == 44 or byte == 59
    or byte == 40 or byte == 91 or byte == 123
    or byte == 47 or byte == 92 or byte == 58
  then
    return true
  end
  if byte == 46 then
    if text:byte(position + 1) == 46 then return false end
    return not (ascii_digit(text:byte(position - 1)) and ascii_digit(text:byte(position + 1)))
  end
  if byte == 45 then
    return ascii_letter(text:byte(position - 1)) and ascii_letter(text:byte(position + 1))
  end
  return false
end

local function find_last_word_wrap_opportunity(text, first, last)
  for i = last, first, -1 do
    if is_word_wrap_opportunity(text, i, text:byte(i)) then return i end
  end
end

local WORD_WRAP_OPPORTUNITY_PATTERN = [=[[ ,;%(%[%{%/\%.:%-]]=]

local function has_word_wrap_opportunity(token_text, line_text, line_start)
  local position = token_text:find(WORD_WRAP_OPPORTUNITY_PATTERN)
  while position do
    local line_position = line_start + position - 1
    if is_word_wrap_opportunity(
      line_text, line_position, token_text:byte(position)
    ) then
      return true
    end
    position = token_text:find(WORD_WRAP_OPPORTUNITY_PATTERN, position + 1)
  end
  return false
end

local function append_plain_ascii_word_splits(splits, line_text, start_col, byte_len, xoffset, cell_width, width, begin_width)
  local pos = start_col
  local token_end = start_col + byte_len - 1
  while pos <= token_end do
    local remaining = token_end - pos + 1
    local capacity = math.max(1, math.floor((width - xoffset) / cell_width))
    if remaining <= capacity then
      return xoffset + remaining * cell_width, nil, nil
    else
      local segment_end = pos + capacity - 1
      local opportunity = find_last_word_wrap_opportunity(line_text, pos, segment_end)
      if opportunity and opportunity >= pos then
        splits[#splits + 1] = opportunity + 1
        pos = opportunity + 1
        xoffset = begin_width
      else
        splits[#splits + 1] = segment_end + 1
        pos = segment_end + 1
        xoffset = begin_width
      end
    end
  end
  return xoffset, nil, nil
end

function LineWrapping.get_tokens(buffer, line)
  return get_tokens(buffer, line)
end

local function continuation_indicator_lane_width()
  local indicator = config.plugins.linewrapping.continuation_indicator
  local font = style.soft_wrap_indicator_font
  if type(indicator) ~= "string" or indicator == "" or not font then return 0 end
  return font:get_width(indicator .. " ")
end

local function new_measurement_context(buffer, default_font, textview)
  local _, indent_size = buffer:get_indent_info()
  local default_cell_width = default_font:get_width(" ")
  local syntax_fonts = setmetatable({}, getmetatable(style.syntax_fonts))
  for name, font in pairs(style.syntax_fonts) do syntax_fonts[name] = font end
  local has_line_render_providers = false
  if textview and textview.get_line_render then
    has_line_render_providers = not textview.has_line_render_providers
      or textview:has_line_render_providers()
  end
  return {
    indent_size = indent_size or config.indent_size or 2,
    mode = config.plugins.linewrapping.mode,
    indent = config.plugins.linewrapping.indent,
    wrapping_indent = config.plugins.linewrapping.wrapping_indent,
    continuation_indent_size = config.indent_size or 4,
    continuation_indicator_width = continuation_indicator_lane_width(),
    require_tokenization = config.plugins.linewrapping.require_tokenization,
    syntax_fonts = syntax_fonts,
    cell_widths = { [default_font] = default_cell_width },
    char_widths = {},
    extra_indent_widths = {},
    has_line_render_providers = has_line_render_providers,
    can_precompute_metrics = textview and textview.can_precompute_wrapped_line_metrics
      and textview:can_precompute_wrapped_line_metrics() or false,
    -- A Text View with this flag starts its continuation rows at its left edge.
    flush_continuation = textview and textview.wrap_continuation_flush or nil,
    presentations = has_line_render_providers and {} or nil,
    perf_active = perf_diagnostics_active(),
  }
end

-- The ASCII fast paths measure each byte as one cell. They hold only for a
-- monospace font; a proportional font, such as Markdown Prose, measures glyphs.
local monospace_fonts = setmetatable({}, { __mode = "k" })

local function font_is_monospace(font)
  local size = font:get_size()
  local cached = monospace_fonts[font]
  if cached and cached.size == size then return cached.value end
  local w = font:get_width(" ")
  local value = font:get_width("i") == w and font:get_width("W") == w
    and font:get_width("m") == w and font:get_width(".") == w
  monospace_fonts[font] = { size = size, value = value }
  return value
end

local function measurement_cell_width(context, font)
  if not context then return font:get_width(" ") end
  local width = context.cell_widths[font]
  if width == nil then
    width = font:get_width(" ")
    context.cell_widths[font] = width
  end
  return width
end

local function measurement_syntax_font(context, token_type, default_font)
  if context then return context.syntax_fonts[token_type] or default_font end
  return style.syntax_fonts[token_type] or default_font
end

local function measurement_char_widths(context, font)
  if not context then return {} end
  local widths = context.char_widths[font]
  if not widths then
    widths = {}
    context.char_widths[font] = widths
  end
  return widths
end

local function continuation_indent_width(font, text, measurement)
  if measurement and measurement.flush_continuation then return 0 end
  local mode = measurement and measurement.wrapping_indent
    or config.plugins.linewrapping.wrapping_indent
  local indent = measurement and measurement.indent
  if indent == nil then indent = config.plugins.linewrapping.indent end
  if mode == "none" or indent == false then
    return 0
  end

  local width = 0
  local _, indent_end = text:find("^%s+")
  if indent_end then
    width = font:get_width(text:sub(1, indent_end))
  end

  local numeric_spaces = tonumber(mode)
  if numeric_spaces and numeric_spaces > 0 then
    local extra = measurement and measurement.extra_indent_widths[font]
    if extra == nil then
      extra = font:get_width(string.rep(" ", numeric_spaces))
      if measurement then measurement.extra_indent_widths[font] = extra end
    end
    width = width + extra
  elseif mode == "indent" or mode == "deepIndent" then
    local levels = mode == "deepIndent" and 2 or 1
    local spaces = (
      measurement and measurement.continuation_indent_size
      or config.indent_size or 4
    ) * levels
    local extra = measurement and measurement.extra_indent_widths[font]
    if extra == nil then
      extra = font:get_width(string.rep(" ", spaces))
      if measurement then measurement.extra_indent_widths[font] = extra end
    end
    width = width + extra
  end

  local indicator_width = measurement and measurement.continuation_indicator_width
    or continuation_indicator_lane_width()
  return math.max(width, indicator_width)
end

function LineWrapping.continuation_indent_width(font, text)
  return continuation_indent_width(font, text)
end

-- Computes the breaks for a given line, width and mode. Returns a list of byte
-- columns where visual rows start, plus the continuation indent width.
local function line_continuation_indent_width(buffer, default_font, line, measurement)
  for _, type, text in get_tokens(buffer, line, nil, nil, measurement) do
    local font = measurement_syntax_font(measurement, type, default_font)
    return continuation_indent_width(font, text, measurement)
  end
  return 0
end

local function clamp_continuation_indent_width(indent_width, wrap_width)
  if wrap_width == math.huge or wrap_width <= 0 then return indent_width end
  return math.min(indent_width or 0, wrap_width * 0.5)
end

-- Prepares a rendered line for `renderer.wrap_fragment_lines`.
-- Returns the line record and the continuation indent width.
local function prepare_rendered_line(
  textview, render_line, default_font, line, width, start_col,
  initial_begin_width, measurement
)
  local text = textview.buffer:get_utf8_line(line)
  local begin_width = initial_begin_width
  local continuation_font = render_line.continuation_indent_font or default_font
  if begin_width == nil then
    begin_width = continuation_indent_width(
      continuation_font, text, measurement
    )
  end
  begin_width = clamp_continuation_indent_width(begin_width or 0, width)
  local line_x_offset = render_line.x_offset or 0
  if render_line.continuation_indent_col then
    begin_width = textview:get_line_render_col_x_offset(
      render_line, render_line.continuation_indent_col
    ) - line_x_offset
      + continuation_indent_width(continuation_font, "", measurement)
    begin_width = clamp_continuation_indent_width(begin_width, width)
  end
  local fragments, layouts = textview:get_line_render_wrap_fragments(render_line)
  return {
    text = text, start_col = start_col, x_offset = line_x_offset,
    begin_width = begin_width, fragments = fragments, layouts = layouts,
    right_inset = render_line.wrap_right_inset,
  }, begin_width
end

-- Computes the breaks for a line suffix. `start_col` must be a valid byte
-- column, normally an existing cached visual-row start. Returns row starts for
-- the suffix, including `start_col`, plus the line continuation indent width.
-- A rendered line returns no row starts, but a record for the native batch.
local function compute_line(
  buffer, default_font, line, width, mode, start_col, initial_begin_width,
  textview, measurement
)
  local perf_active = measurement and measurement.perf_active
  if perf_active == nil then
    perf_active = perf_diagnostics_active()
  end
  local perf_start = perf_active and system.get_time()
  local perf_bytes = 0
  local perf_branch
  local perf_ascii = true
  local perf_has_space = false
  local perf_has_tab = false
  local perf_has_non_ascii = false
  local require_tokenization = measurement and measurement.require_tokenization
  if require_tokenization == nil then
    require_tokenization = config.plugins.linewrapping.require_tokenization
  end
  start_col = math.max(1, start_col or 1)
  local begin_width = initial_begin_width
  if start_col > 1 and begin_width == nil then
    begin_width = line_continuation_indent_width(buffer, default_font, line, measurement)
  end
  local xoffset, i, last_opportunity, last_width = start_col > 1 and begin_width or 0, start_col, nil, 0
  local splits = { start_col }
  local line_text = buffer:get_utf8_line(line)
  local visible_end_col = #line_text
  if line_text:sub(-1) == "\n" then visible_end_col = visible_end_col - 1 end
  local function finish(result_splits, result_begin_width, branch, rendered_line)
    if not perf_active then return result_splits, result_begin_width, rendered_line end
    local perf_elapsed_ms = perf_start and ((system.get_time() - perf_start) * 1000) or 0
    local branch_key = tostring(branch or perf_branch or "empty"):gsub("[^%w_]", "_")
    perf_frame_add("linewrapping_compute_line_breaks_calls", 1)
    perf_frame_add("linewrapping_compute_line_breaks_bytes", perf_bytes)
    if result_splits then
      perf_frame_add("linewrapping_compute_line_breaks_splits", #result_splits)
    end
    perf_frame_add("linewrapping_compute_branch_" .. branch_key .. "_calls", 1)
    perf_frame_add("linewrapping_compute_branch_" .. branch_key .. "_bytes", perf_bytes)
    perf_frame_add("linewrapping_compute_branch_" .. branch_key .. "_ms", perf_elapsed_ms)
    local perf = package.loaded["core.perf"]
    if perf and perf.record_linewrap_compute and (perf_elapsed_ms > 2 or perf_bytes > 50000) then
      perf.record_linewrap_compute({
        elapsed_ms = perf_elapsed_ms,
        line = line,
        bytes = #line_text,
        visible_bytes = perf_bytes,
        splits = result_splits and #result_splits or 0,
        width = width,
        mode = mode,
        tokenized = require_tokenization,
        ascii = perf_ascii,
        has_space = perf_has_space,
        has_tab = perf_has_tab,
        has_non_ascii = perf_has_non_ascii,
        branch = branch or perf_branch or "empty",
      })
    end
    perf_frame_add("linewrapping_compute_line_breaks_ms", perf_elapsed_ms)
    return result_splits, result_begin_width, rendered_line
  end
  local may_have_render_line = textview and textview.get_line_render
    and (not measurement or measurement.has_line_render_providers)
  if may_have_render_line then
    local render_line, signature = textview:resolve_line_render(line)
    if measurement and measurement.presentations then
      measurement.presentations[line] = {
        source_line = buffer.lines[line],
        render_line = render_line or false,
        signature = signature,
      }
    end
    if render_line and render_line.disable_wrapping then
      return finish({ start_col }, 0, "rendered_disabled")
    end
    if render_line and visible_end_col < start_col then
      local frags = render_line.fragments
      local empty = not frags or #frags == 0
        or (#frags == 1 and not frags[1].widget and (frags[1].text or "") == "" and (frags[1].width or 0) == 0)
      if empty then
        local continuation_font = render_line.continuation_indent_font or default_font
        local bw = clamp_continuation_indent_width(
          continuation_indent_width(continuation_font, line_text, measurement) or 0,
          width
        )
        return finish({ start_col }, bw, "rendered_disabled")
      end
    end
    local has_non_inline_widget = false
    for _, fragment in ipairs(render_line and render_line.fragments or {}) do
      if fragment.widget and fragment.widget.wrapping ~= "inline" then
        has_non_inline_widget = true
        break
      end
    end
    if render_line and not has_non_inline_widget then
      if start_col == 1 and not render_line.continuation_indent_col
        and not render_line.__native_text_layout_cache
        and width < math.huge
      then
        local effective_width = width - (render_line.wrap_right_inset or 0)
        if effective_width > 0 then
          local frags = render_line.fragments
          local total_x = render_line.x_offset or 0
          local cursor = 1
          local fits = frags ~= nil
          if fits then
            for fi = 1, #frags do
              local fragment = frags[fi]
              local col1 = fragment.source_col1 or 1
              local col2 = fragment.source_col2 or col1
              if col1 ~= cursor or col2 < col1
                or fragment.layout_x ~= nil
                or (fragment.text_x_offset or 0) ~= 0
              then
                fits = false
                break
              end
              cursor = col2
              if not fragment.hidden then
                local fw = fragment.width
                if not fw then
                  if fragment.widget then
                    fw = fragment.widget.width or 0
                  else
                    local ftext = fragment.text or ""
                    if #ftext > 0 then
                      if ftext:find("\t", 1, true) then
                        fits = false
                        break
                      end
                      fw = (fragment.font or default_font):get_width(ftext)
                    else
                      fw = 0
                    end
                  end
                end
                total_x = total_x + fw
                if total_x > effective_width then
                  fits = false
                  break
                end
              end
            end
          end
          if fits and cursor == visible_end_col + 1 then
            local continuation_font = render_line.continuation_indent_font or default_font
            local bw = clamp_continuation_indent_width(
              continuation_indent_width(continuation_font, line_text, measurement) or 0,
              width
            )
            return finish({ 1 }, bw, "rendered_single_row")
          end
        end
      end
      if perf_active then
        perf_bytes = math.max(0, visible_end_col - start_col + 1)
        local visible_text = line_text:sub(start_col, visible_end_col)
        perf_has_space = visible_text:find(" ", 1, true) ~= nil
        perf_has_tab = visible_text:find("\t", 1, true) ~= nil
        perf_has_non_ascii = visible_text:find("[\128-\255]") ~= nil
        perf_ascii = not perf_has_non_ascii
      end
      local rendered_line, rendered_begin_width = prepare_rendered_line(
        textview, render_line, default_font, line, width,
        start_col, begin_width, measurement
      )
      return finish(nil, rendered_begin_width, "rendered", rendered_line)
    end
  end
  begin_width = clamp_continuation_indent_width(begin_width or 0, width)
  local default_ascii_cell_width = measurement_cell_width(measurement, default_font)
  local note_branch
  if perf_active then
    note_branch = function(branch)
      if not perf_branch then
        perf_branch = branch
      elseif perf_branch ~= branch then
        perf_branch = "mixed"
      end
    end
  end
  for idx, type, text in get_tokens(
    buffer, line, start_col, line_text, measurement
  ) do
    if i > visible_end_col then break end
    if i + #text - 1 > visible_end_col then
      text = text:sub(1, visible_end_col - i + 1)
    end
    if perf_active then perf_bytes = perf_bytes + #text end
    local font = measurement_syntax_font(measurement, type, default_font)
    if start_col == 1 and (idx == 1 or idx == math.huge) then
      begin_width = clamp_continuation_indent_width(
        continuation_indent_width(font, text, measurement), width
      )
    end
    local has_tab = text:find("\t", 1, true) ~= nil
    local has_non_ascii = text:find("[\128-\255]") ~= nil
    local ascii_font = not has_non_ascii and font_is_monospace(font)
    local cell_width = font == default_font and default_ascii_cell_width
      or measurement_cell_width(measurement, font)
    local tab_width = cell_width * (
      measurement and measurement.indent_size
      or select(2, buffer:get_indent_info()) or config.indent_size or 2
    )
    local ascii_cell_width = ascii_font and cell_width or nil
    local ascii_tab_width = ascii_font and tab_width or nil
    local has_space = perf_active and ascii_font
      and text:find(" ", 1, true) ~= nil
    if perf_active then
      perf_ascii = perf_ascii and ascii_font
      perf_has_space = perf_has_space or has_space
      perf_has_tab = perf_has_tab or has_tab
      perf_has_non_ascii = perf_has_non_ascii or has_non_ascii
    end
    -- Avoid measuring enormous UTF-8 tokens as a whole only to discover they
    -- overflow and then measure them again character-by-character below.
    -- Long generated/minified lines can be hundreds of KB; whole-token shaping
    -- dominates interactive typing latency in that case.
    local force_incremental_width = (not ascii_font) and #text > 4096
    local w = force_incremental_width and (width + 1)
      or (ascii_font and (has_tab and fast_ascii_width(text, ascii_cell_width, ascii_tab_width) or (#text * ascii_cell_width)) or font:get_width(text))
    local token_has_word_wrap_opportunity = mode == "word"
      and (idx ~= math.huge or xoffset + w > width)
      and has_word_wrap_opportunity(text, line_text, i)
    if xoffset + w > width then
      if ascii_font and mode ~= "word" then
        if note_branch then
          note_branch(font == default_font and (has_tab and "ascii_tabs_letter" or "plain_ascii_letter") or (has_tab and "ascii_tabs_syntax_letter" or "plain_ascii_syntax_letter"))
        end
        xoffset = has_tab
          and append_ascii_letter_splits_with_tabs(splits, text, i, xoffset, ascii_cell_width, ascii_tab_width, width, begin_width)
          or append_plain_ascii_letter_splits(splits, i, #text, xoffset, ascii_cell_width, width, begin_width)
        i = i + #text
        last_opportunity = nil
      elseif ascii_font and idx == math.huge then
        if token_has_word_wrap_opportunity and not has_tab then
          if note_branch then
            note_branch(font == default_font and "plain_ascii_word_row" or "plain_ascii_syntax_word_row")
          end
          xoffset, last_opportunity, last_width = append_plain_ascii_word_splits(
            splits, line_text, i, #text, xoffset, ascii_cell_width, width, begin_width
          )
          i = i + #text
        elseif not token_has_word_wrap_opportunity then
          if note_branch then
            note_branch(font == default_font and (has_tab and "ascii_tabs_word_longword_letter" or "plain_ascii_word_longword_letter") or (has_tab and "ascii_tabs_syntax_word_longword_letter" or "plain_ascii_syntax_word_longword_letter"))
          end
          xoffset = has_tab
            and append_ascii_letter_splits_with_tabs(splits, text, i, xoffset, ascii_cell_width, ascii_tab_width, width, begin_width)
            or append_plain_ascii_letter_splits(splits, i, #text, xoffset, ascii_cell_width, width, begin_width)
          last_opportunity = nil
          last_width = nil
          i = i + #text
        else
          if note_branch then note_branch("ascii_tabs_word_opportunities_slow") end
          for char in common.utf8_chars(text) do
            w = char == "\t" and ascii_tab_width or ascii_cell_width
            xoffset = xoffset + w
            if xoffset > width then
              if last_opportunity then
                table.insert(splits, last_opportunity + 1)
                xoffset = begin_width + (xoffset - last_width)
              else
                table.insert(splits, i)
                xoffset = w + begin_width
              end
              last_opportunity = nil
            elseif is_word_wrap_opportunity(line_text, i, char:byte()) then
              last_opportunity = i
              last_width = xoffset
            end
            i = i + #char
          end
        end
      elseif idx == math.huge and font.wrap_text then
        if note_branch then note_branch("plain_utf8_native") end
        local native_splits = font:wrap_text(
          line_text, width, mode, i - 1, visible_end_col,
          xoffset, begin_width,
          font_is_monospace(font) and cell_width or nil, tab_width
        )
        for index = 2, #native_splits do
          splits[#splits + 1] = native_splits[index] + 1
        end
        return finish(splits, begin_width, "plain_utf8_native")
      else
        if note_branch then
          note_branch(ascii_font and "plain_ascii_word_tokenized" or "slow_utf8")
        end
        local char_width_cache = not ascii_font
          and measurement_char_widths(measurement, font) or nil
        for char in common.utf8_chars(text) do
          if ascii_font then
            w = ascii_cell_width
          elseif char == "\t" then
            w = tab_width
          elseif #char == 1 then
            w = cell_width
          else
            w = char_width_cache[char]
            if not w then
              w = font:get_width(char)
              char_width_cache[char] = w
            end
          end
          xoffset = xoffset + w
          if xoffset > width then
            if mode == "word" and last_opportunity then
              table.insert(splits, last_opportunity + 1)
              xoffset = begin_width + (xoffset - last_width)
            else
              table.insert(splits, i)
              xoffset = w + begin_width
            end
            last_opportunity = nil
          elseif mode == "word"
            and is_word_wrap_opportunity(line_text, i, char:byte())
          then
            last_opportunity = i
            last_width = xoffset
          end
          i = i + #char
        end
      end
    else
      if note_branch then
        note_branch(ascii_font and (font == default_font and (has_tab and "fits_ascii_tabs" or "fits_plain_ascii") or (has_tab and "fits_ascii_tabs_syntax" or "fits_plain_ascii_syntax")) or "fits_utf8")
      end
      if mode == "word" and idx ~= math.huge
        and token_has_word_wrap_opportunity
      then
        local opportunity = find_last_word_wrap_opportunity(
          line_text, i, i + #text - 1
        )
        if opportunity then
          local opportunity_bytes = opportunity - i + 1
          last_opportunity = opportunity
          last_width = xoffset + (
            ascii_font
              and fast_ascii_width(
                text:sub(1, opportunity_bytes), ascii_cell_width, ascii_tab_width
              )
              or font:get_width(text:sub(1, opportunity_bytes))
          )
        end
      end
      xoffset = xoffset + w
      i = i + #text
    end
  end
  return finish(splits, begin_width)
end

---Compute the breaks of several lines. Rendered lines wrap in one native call.
---`opts.start_cols` and `opts.begin_widths` give the first column and the
---continuation indent width of a line suffix, by index. With `opts.deadline`,
---stop after the line at which `system.get_time()` reaches the deadline.
---Returns the row starts and the continuation indent widths by index, and
---the count of lines that it computed.
function LineWrapping.compute_lines_breaks(
  buffer, default_font, lines, width, mode, textview, measurement, opts
)
  opts = opts or {}
  local start_cols, begin_widths = opts.start_cols, opts.begin_widths
  local breaks, line_begin_widths = {}, {}
  local rendered, rendered_indexes = {}, {}
  local count = 0
  for index, line in ipairs(lines) do
    local splits, begin_width, rendered_line = compute_line(
      buffer, default_font, line, width, mode,
      start_cols and start_cols[index] or 1, begin_widths and begin_widths[index],
      textview, measurement
    )
    breaks[index], line_begin_widths[index] = splits, begin_width
    if rendered_line then
      rendered[#rendered + 1] = rendered_line
      rendered_indexes[#rendered] = index
    end
    count = index
    if opts.deadline and system.get_time() >= opts.deadline then break end
  end
  if #rendered > 0 then
    local perf_start = perf_diagnostics_active() and system.get_time()
    local results = renderer.wrap_fragment_lines(rendered, width, mode)
    for index, splits in ipairs(results) do breaks[rendered_indexes[index]] = splits end
    perf_frame_add("linewrapping_fragment_wrap_calls", 1)
    perf_frame_add("linewrapping_fragment_wrap_lines", #rendered)
    perf_elapsed("linewrapping_fragment_wrap_ms", perf_start)
  end
  if textview and measurement and measurement.presentations then
    local can_metrics = measurement.can_precompute_metrics
    local bg_compact = textview.__async_wrap_background_pass == true and #buffer.lines > 2500
    local presentations = measurement.presentations
    for index = 1, count do
      local line = lines[index]
      local p = presentations[line]
      if p then
        local rl = p.render_line
        local row_count = breaks[index] and #breaks[index] or 1
        if row_count < 1 then row_count = 1 end
        p.plan_id = textview:get_render_plan_id(rl)
        if can_metrics then
          p.first_h, p.mid_h, p.final_h = textview:compute_line_metrics_from_render_line(
            rl or nil, row_count
          )
        end
        if bg_compact and p.signature ~= nil and not (rl and rl.markdown_projected) then
          p.layout_width = rl and rl.markdown_layout_width or nil
          p.render_line = nil
        end
      end
    end
  end
  return breaks, line_begin_widths, count
end

function LineWrapping.compute_line_breaks_from_col(
  buffer, default_font, line, width, mode, start_col, initial_begin_width,
  textview, measurement
)
  local breaks, begin_widths = LineWrapping.compute_lines_breaks(
    buffer, default_font, { line }, width, mode, textview, measurement,
    { start_cols = { start_col }, begin_widths = { initial_begin_width } }
  )
  return breaks[1], begin_widths[1]
end

function LineWrapping.compute_line_breaks(
  buffer, default_font, line, width, mode, textview, measurement
)
  return LineWrapping.compute_line_breaks_from_col(
    buffer, default_font, line, width, mode, 1, nil, textview, measurement
  )
end

function LineWrapping.clear_wrap_cache(textview)
  textview.__async_wrap_reconstruction = nil
  textview.__wrap_layout_generation = (textview.__wrap_layout_generation or 0) + 1
  textview:clear_composed_visual_row_cache()
  textview.wrapped_lines = nil
  textview.wrapped_line_to_idx = nil
  textview.wrapped_line_offsets = nil
  textview.wrapped_presentations = nil
  textview.wrapped_metric_state_key = nil
  textview.wrapped_settings = nil
  textview.wrapped_buffer_line_count = nil
  textview.wrapped_text_revision = nil
end

local function font_native_value(font, method, fallback)
  if not (font and font[method]) then return tostring(fallback) end
  local value = font[method](font)
  if type(value) ~= "table" then return tostring(value) end
  local parts = {}
  for index, item in ipairs(value) do parts[index] = tostring(item) end
  return table.concat(parts, ":")
end

local function wrap_settings_signature(textview, default_font, width)
  local _, indent_size = textview.buffer:get_indent_info()
  local require_tokenization = config.plugins.linewrapping.require_tokenization
  local names = {}
  if require_tokenization then
    for name in pairs(style.syntax_fonts) do names[#names + 1] = name end
    table.sort(names)
  else
    names[1] = "normal"
  end
  local parts = {}
  for _, name in ipairs(names) do
    local font = style.syntax_fonts[name]
    parts[#parts + 1] = name
    parts[#parts + 1] = tostring(font)
    parts[#parts + 1] = tostring(font and font:get_size())
    parts[#parts + 1] = font_native_value(font, "get_generation", 0)
    parts[#parts + 1] = font_native_value(font, "get_surface_scale", 1)
  end
  local syntax_font_signature = table.concat(parts, "\0")
  return {
    width = width,
    font = default_font,
    font_size = default_font and default_font:get_size(),
    font_generation = font_native_value(default_font, "get_generation", 0),
    font_surface_scale = font_native_value(
      default_font, "get_surface_scale", 1
    ),
    mode = config.plugins.linewrapping.mode,
    indent = config.plugins.linewrapping.indent,
    wrapping_indent = config.plugins.linewrapping.wrapping_indent,
    continuation_indent_size = config.indent_size or 4,
    continuation_indicator_width = continuation_indicator_lane_width(),
    require_tokenization = require_tokenization,
    syntax_generation = require_tokenization
      and (textview.buffer.highlighter.render_generation or 0) or 0,
    syntax_font_signature = syntax_font_signature,
    indent_size = indent_size,
  }
end

local function same_wrap_settings(a, b)
  if not a or not b then return false end
  return a.width == b.width
    and a.font == b.font
    and a.font_size == b.font_size
    and a.font_generation == b.font_generation
    and a.font_surface_scale == b.font_surface_scale
    and a.mode == b.mode
    and a.indent == b.indent
    and a.wrapping_indent == b.wrapping_indent
    and a.continuation_indent_size == b.continuation_indent_size
    and a.continuation_indicator_width == b.continuation_indicator_width
    and a.require_tokenization == b.require_tokenization
    and a.syntax_generation == b.syntax_generation
    and a.syntax_font_signature == b.syntax_font_signature
    and a.indent_size == b.indent_size
end

---Start with one provisional row per line, without a render plan. The Text
---View measures each visible line before drawing it.
local function set_provisional_rows(textview, settings)
  local buffer = textview.buffer
  local wrapped_lines, wrapped_line_to_idx, wrapped_line_offsets = {}, {}, {}
  local presentations = {}
  for line = 1, #buffer.lines do
    wrapped_lines[line * 2 - 1] = line
    wrapped_lines[line * 2] = 1
    wrapped_line_to_idx[line] = line
    wrapped_line_offsets[line] = 0
    presentations[line] = { source_line = buffer.lines[line], render_line = false, provisional = true }
  end
  textview.__async_wrap_reconstruction = nil
  textview.wrapped_lines = wrapped_lines
  textview.wrapped_line_to_idx = wrapped_line_to_idx
  textview.wrapped_line_offsets = wrapped_line_offsets
  textview.wrapped_presentations = presentations
  textview.wrapped_metric_state_key = nil
  textview.wrapped_settings = settings
  textview.wrapped_buffer_line_count = #buffer.lines
  textview.wrapped_text_revision = buffer.text_revision or 0
  textview.__wrap_layout_generation = (textview.__wrap_layout_generation or 0) + 1
  textview:clear_composed_visual_row_cache()
end

function LineWrapping.reconstruct_breaks(textview, default_font, width)
  if textview.textview_closed then return end
  if textview.wrap_visible_only and width ~= math.huge then
    -- Keep unknown lines as provisional rows. TextView measures each visible
    -- line before drawing it, including after a jump or a scroll.
    local anchor = textview:capture_viewport_anchor()
    set_provisional_rows(textview, wrap_settings_signature(textview, default_font, width))
    textview:invalidate_visual_metrics("on-demand-wrap")
    textview:restore_viewport_anchor(anchor)
    return
  end
  textview.__async_wrap_reconstruction = nil
  textview.__wrap_layout_generation = (textview.__wrap_layout_generation or 0) + 1
  textview:clear_composed_visual_row_cache()
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local reconstructed_lines = 0
  if width ~= math.huge then
    local buffer = textview.buffer
    local measurement = new_measurement_context(buffer, default_font, textview)
    textview.wrapped_lines = {}
    textview.wrapped_line_to_idx = {}
    textview.wrapped_line_offsets = {}
    textview.wrapped_settings = wrap_settings_signature(textview, default_font, width)
    textview.wrapped_buffer_line_count = #buffer.lines
    textview.wrapped_text_revision = buffer.text_revision or 0
    local wrapped_row_count = 0
    local lines = {}
    for i = 1, #buffer.lines do lines[i] = i end
    local line_breaks, offsets = LineWrapping.compute_lines_breaks(
      buffer, default_font, lines, width, measurement.mode,
      textview, measurement
    )
    for i = 1, #buffer.lines do
      reconstructed_lines = reconstructed_lines + 1
      textview.wrapped_line_offsets[i] = offsets[i]
      textview.wrapped_line_to_idx[i] = wrapped_row_count + 1
      for _, col in ipairs(line_breaks[i]) do
        wrapped_row_count = wrapped_row_count + 1
        local row_offset = wrapped_row_count * 2
        textview.wrapped_lines[row_offset - 1] = i
        textview.wrapped_lines[row_offset] = col
      end
    end
    textview.wrapped_presentations = measurement.presentations
    textview.wrapped_metric_state_key = measurement.can_precompute_metrics
      and textview:get_wrap_metric_state_key() or nil
  else
    LineWrapping.clear_wrap_cache(textview)
  end
  perf_frame_add("linewrapping_reconstruct_breaks_calls", 1)
  perf_frame_add("linewrapping_reconstruct_breaks_lines", reconstructed_lines)
  perf_elapsed("linewrapping_reconstruct_breaks_ms", perf_start)
end

---Keep prepared lines outside a local invalidation range.
---Restart instead when the line count or invalidation sequence changed.
function LineWrapping.invalidate_async_range(textview, line1, line2, previous_generation)
  local token = textview.__async_wrap_reconstruction
  if not token or token.buffer ~= textview.buffer
    or token.line_count ~= #textview.buffer.lines
    or token.line_render_invalidation_generation ~= previous_generation
  then return false end
  for line = math.max(1, line1), math.min(line2 or line1, token.next_line - 1) do
    token.dirty_lines[line] = true
  end
  token.revision = textview.buffer.text_revision or 0
  token.line_render_invalidation_generation = textview.__line_render_invalidation_generation or 0
  perf_frame_add("linewrapping_async_reconstruct_rebases", 1)
  return true
end

---Rebuild in bounded slices. Publish rendered plans and wrapped rows together.
function LineWrapping.reconstruct_breaks_async(textview, default_font, width, opts)
  if textview.textview_closed then return false end
  opts = opts or {}
  if textview.wrap_visible_only then
    LineWrapping.reconstruct_breaks(textview, default_font, width)
    if opts.on_complete then opts.on_complete(true) end
    return true
  end
  if width == math.huge then
    LineWrapping.clear_wrap_cache(textview)
    if opts.on_complete then opts.on_complete(true) end
    return true
  end
  local settings = wrap_settings_signature(textview, default_font, width)
  local visible_line1, visible_line2
  if textview.wrapped_settings and (opts.update_visible
    or not same_wrap_settings(textview.wrapped_settings, settings)) then
    visible_line1, visible_line2 = textview:get_committed_visible_line_range()
    if not visible_line1 and opts.update_visible then
      -- No rows are shown yet, such as at the first wrap of a document.
      visible_line1, visible_line2 = textview:get_visible_line_range()
    end
  end
  if visible_line1 then
    -- Font and width changes must appear in the first redraw. Keep only the
    -- offscreen rebuild deferred; publish each visible plan with its wrap map.
    local anchor = textview:capture_viewport_anchor()
    textview.__async_wrap_reconstruction = nil
    LineWrapping.update_breaks(textview, visible_line1, visible_line2, 0, {
      font = default_font, width = width,
    })
    textview.wrapped_settings = settings
    textview:restore_viewport_anchor(anchor)
    core.log_quiet("Updated visible wrapped layout before background measurement: lines=%d-%d path=%s",
      visible_line1, visible_line2, textview.buffer:get_name())
  end
  local buffer = textview.buffer
  local measurement = new_measurement_context(buffer, default_font, textview)
  local token = {
    buffer = buffer,
    revision = buffer.text_revision or 0,
    line_count = #buffer.lines,
    next_line = 1,
    line_breaks = {},
    dirty_lines = {},
    wrapped_line_offsets = {},
    work_ms = 0,
    yields = 0,
    settings = settings,
    measurement = measurement,
    on_complete = opts.on_complete,
    line_render_invalidation_generation =
      textview.__line_render_invalidation_generation or 0,
    has_line_render_providers = measurement.has_line_render_providers,
  }
  textview.__async_wrap_reconstruction = token
  perf_frame_add("linewrapping_async_reconstruct_calls", 1)

  if visible_line1 then
    -- Zooming out can expose rows beyond the old viewport. Measure those
    -- rows too, until the displayed viewport contains only current geometry.
    textview:invalidate_visual_metrics("visible-wrap-measurement")
    while true do
      local first, last = textview:get_visible_line_range()
      if first >= visible_line1 and last <= visible_line2 then break end
      local anchor = textview:capture_viewport_anchor()
      if first < visible_line1 then
        LineWrapping.update_breaks(textview, first, visible_line1 - 1, 0, {
          font = default_font, width = width,
        })
      end
      if last > visible_line2 then
        LineWrapping.update_breaks(textview, visible_line2 + 1, last, 0, {
          font = default_font, width = width,
        })
      end
      visible_line1, visible_line2 = math.min(first, visible_line1), math.max(last, visible_line2)
      textview:restore_viewport_anchor(anchor)
      textview:invalidate_visual_metrics("visible-wrap-measurement")
    end
  end

  local function base_current()
    return textview.__async_wrap_reconstruction == token
      and textview.buffer == buffer
      and (buffer.text_revision or 0) == token.revision
      and #buffer.lines == token.line_count
      and same_wrap_settings(
        token.settings,
        wrap_settings_signature(textview, default_font, width)
      )
  end

  local function line_render_current()
    return (textview.__line_render_invalidation_generation or 0)
        == token.line_render_invalidation_generation
      and (
        not textview.has_line_render_providers
        or textview:has_line_render_providers()
      ) == token.has_line_render_providers
  end

  local function current()
    return base_current()
      and line_render_current()
  end

  local function finish()
    if not current() then return false end
    local wrapped_lines, wrapped_line_to_idx = {}, {}
    local wrapped_row_count = 0
    for line = 1, token.line_count do
      wrapped_line_to_idx[line] = wrapped_row_count + 1
      for _, col in ipairs(token.line_breaks[line]) do
        wrapped_row_count = wrapped_row_count + 1
        wrapped_lines[wrapped_row_count * 2 - 1] = line
        wrapped_lines[wrapped_row_count * 2] = col
      end
    end
    local viewport_anchor = textview:capture_viewport_anchor()
    textview:keep_wrapped_top(function()
      textview.wrapped_lines = wrapped_lines
      textview.wrapped_line_to_idx = wrapped_line_to_idx
      textview.wrapped_line_offsets = token.wrapped_line_offsets
      textview.wrapped_presentations = token.measurement.presentations
      textview.wrapped_metric_state_key = token.measurement.can_precompute_metrics
        and textview:get_wrap_metric_state_key() or nil
      textview.wrapped_settings = token.settings
      textview.wrapped_buffer_line_count = token.line_count
      textview.wrapped_text_revision = token.revision
      textview.__wrap_layout_generation = (textview.__wrap_layout_generation or 0) + 1
      textview:clear_composed_visual_row_cache()
    end)
    textview.__line_render_wrap_change = nil
    textview.__async_wrap_reconstruction = nil
    textview:restore_viewport_anchor(viewport_anchor)
    perf_frame_add("linewrapping_async_reconstruct_commits", 1)
    core.log_quiet(
      "Committed sliced wrapped layout for %s: lines=%d rows=%d work_ms=%.3f yields=%d",
      buffer:get_name(), token.line_count, wrapped_row_count,
      token.work_ms, token.yields
    )
    if opts.on_complete then
      local ok, err = pcall(opts.on_complete, true)
      if not ok then
        core.log_quiet("Async wrapped-layout completion failed for %s: %s", buffer:get_name(), tostring(err))
      end
    end
    core.redraw = true
    return true
  end

  local function advance()
    if not current() then
      if textview.__async_wrap_reconstruction == token
        and textview.buffer == buffer and textview.wrapped_settings
        and not textview.__presentation_reload_frozen
      then
        -- A local edit cannot cancel a whole-Buffer presentation update.
        -- Restart from current source; keep the last committed rows readable.
        textview.__async_wrap_reconstruction = nil
        perf_frame_add("linewrapping_async_reconstruct_restarts", 1)
        core.log_quiet(
          "Restarting sliced wrapped layout for %s at line %d/%d: revision=%d current=%d",
          buffer:get_name(), token.next_line, token.line_count,
          token.revision, buffer.text_revision or 0
        )
        LineWrapping.reconstruct_breaks_async(
          textview, default_font, width, opts
        )
        return "restarted"
      end
      if textview.__async_wrap_reconstruction == token then
        textview.__async_wrap_reconstruction = nil
        perf_frame_add("linewrapping_async_reconstruct_cancelled", 1)
        core.log_quiet(
          "Cancelled stale sliced wrapped layout for %s at line %d/%d",
          buffer:get_name(), token.next_line, token.line_count
        )
        if opts.on_complete then pcall(opts.on_complete, false) end
      end
      return "cancelled"
    end
    token.measurement.perf_active = perf_diagnostics_active()
    local started = system.get_time()
    -- Fit one slice in the scheduler's thread budget for a frame. When the UI
    -- is idle, the scheduler runs the next slice at once.
    local deadline = started + math.max(0.001, core.co_max_time or 0.004)
    local lines = 0
    while token.next_line <= token.line_count or next(token.dirty_lines) do
      -- Finish the forward pass before repairs. A changing early line must
      -- not consume every slice and prevent later lines from being prepared.
      local forward = token.next_line <= token.line_count
      local batch = {}
      if forward then
        for line = token.next_line, math.min(token.line_count, token.next_line + 255) do
          batch[#batch + 1] = line
        end
      else
        for line in pairs(token.dirty_lines) do
          batch[#batch + 1] = line
          if #batch >= 256 then break end
        end
      end
      textview.__async_wrap_background_pass = true
      textview.__async_wrap_slice_id = (textview.__async_wrap_slice_id or 0) + 1
      local line_breaks, offsets, done = LineWrapping.compute_lines_breaks(
        buffer, default_font, batch, width, token.measurement.mode,
        textview, token.measurement, { deadline = deadline }
      )
      textview.__async_wrap_background_pass = nil
      textview:clear_async_wrap_bg_cache()
      for index = 1, done do
        local line = batch[index]
        token.line_breaks[line] = line_breaks[index]
        token.wrapped_line_offsets[line] = offsets[index]
        if forward then
          token.next_line = line + 1
        else
          token.dirty_lines[line] = nil
        end
      end
      lines = lines + done
      if system.get_time() >= deadline then break end
    end
    local work_ms = (system.get_time() - started) * 1000
    token.work_ms = token.work_ms + work_ms
    perf_frame_add("linewrapping_async_reconstruct_lines", lines)
    perf_frame_add("linewrapping_async_reconstruct_ms", work_ms)
    if token.next_line > token.line_count and not next(token.dirty_lines) then
      finish()
      return "complete"
    end
    perf_frame_add("linewrapping_async_reconstruct_yields", 1)
    token.yields = token.yields + 1
    return "pending"
  end

  local function awaiting_first_markdown_parse()
    local owner = textview.__markdown_live_owner
    local model = owner and owner.semantic_model
    return model ~= nil and model.status == "pending" and model.result == nil
  end

  -- Each step of a live resize restarts this rebuild, so slices measured
  -- during the resize would be discarded. Measure once the resize stops.
  -- Likewise, while a Markdown document's first parse is still pending on its
  -- worker, visible rows are already wrapped; wait briefly so offscreen slices
  -- measure real semantics instead of raw source that will be discarded.
  local status = (core.live_resize_active() or awaiting_first_markdown_parse())
    and "pending" or advance()
  token.advance = advance
  if status == "pending" then
    core.log_quiet(
      "Continuing wrapped layout in slices for %s: lines=%d slice_ms=%.1f",
      buffer:get_name(), token.line_count, math.max(0.001, core.co_max_time or 0.004) * 1000
    )
    core.add_thread(function()
      while true do
        if core.live_resize_active() or awaiting_first_markdown_parse() then
          if textview.__async_wrap_reconstruction ~= token then return end
          coroutine.yield(0.01)
        elseif advance() == "pending" then
          coroutine.yield(0)
        else
          return
        end
      end
    end)
  end
  return status == "complete"
end

---Synchronously finish a pending sliced reconstruction when a caller requires
---immediate geometry, such as a message that is about to show. It stops at
---`deadline`, when given, and leaves the rest to the background slices.
function LineWrapping.complete_async_reconstruction(textview, deadline)
  if not textview then return nil end
  while textview.__async_wrap_reconstruction do
    if deadline and system.get_time() >= deadline then return false end
    local token = textview.__async_wrap_reconstruction
    if not token.advance then return false end
    local status = token.advance()
    if status == "complete" then return true end
    if status ~= "pending" and status ~= "restarted" then return false end
  end
  return true
end

local function rebuild_line_to_idx_from(textview, line, offset)
  -- Every logical line contributes an initial visual-row entry at column 1.
  -- Use that invariant to rebuild the logical-line -> first visual-row map
  -- after the flat wrapped_lines array has been spliced.
  while offset <= #textview.wrapped_lines do
    if textview.wrapped_lines[offset + 1] == 1 then
      textview.wrapped_line_to_idx[line] = ((offset - 1) / 2) + 1
      line = line + 1
    end
    offset = offset + 2
  end
  while line <= #textview.wrapped_line_to_idx do
    table.remove(textview.wrapped_line_to_idx)
  end
end

---Update the distinct Buffer lines touched by a batch of non-structural
---edits. Unaffected Wrapped Visual Rows are copied without remeasurement.
---Returns false when the transaction or view needs the conservative full
---reconstruction path.
function LineWrapping.update_multiple_nonstructural_breaks(textview, ranges)
  if not (textview and ranges and #ranges > 1) then return false end
  if not (
    textview.wrapped_settings
    and textview.wrapped_lines
    and textview.wrapped_line_to_idx
    and textview.wrapped_line_offsets
  ) then
    return false
  end

  local buffer = textview.buffer
  local line_count = #buffer.lines
  local revision = buffer.text_revision or 0
  if textview.wrapped_buffer_line_count ~= line_count
  or textview.wrapped_text_revision ~= revision - 1
  or not same_wrap_settings(
    textview.wrapped_settings,
    wrap_settings_signature(
      textview, textview.wrapped_settings.font,
      textview.wrapped_settings.width
    )
  ) then
    return false
  end

  local affected = {}
  local affected_lines = {}
  local affected_count = 0
  local first_line, last_line
  for _, range in ipairs(ranges) do
    local old_line1, old_line2 = range.old_line1, range.old_line2
    local new_line1, new_line2 = range.new_line1, range.new_line2
    if not (
      old_line1 and old_line2 and new_line1 and new_line2
      and (range.line_delta or 0) == 0
      and old_line1 == old_line2
      and new_line1 == new_line2
      and old_line1 == new_line1
      and new_line1 >= 1 and new_line1 <= line_count
    ) then
      return false
    end
    if not affected[new_line1] then
      affected[new_line1] = true
      affected_lines[#affected_lines + 1] = new_line1
      affected_count = affected_count + 1
      first_line = math.min(first_line or new_line1, new_line1)
      last_line = math.max(last_line or new_line1, new_line1)
    end
  end
  if affected_count == 0 then return false end
  table.sort(affected_lines)

  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local old_wrapped_lines = textview.wrapped_lines
  local old_line_to_idx = textview.wrapped_line_to_idx
  local old_row_count = #old_wrapped_lines / 2
  local old_wrap_generation = textview.__wrap_layout_generation or 0
  local measurement = new_measurement_context(
    buffer, textview.wrapped_settings.font, textview
  )
  local replacement_breaks = {}
  local replacement_offsets = {}

  local line_breaks, offsets = LineWrapping.compute_lines_breaks(
    buffer, textview.wrapped_settings.font, affected_lines,
    textview.wrapped_settings.width, measurement.mode,
    textview, measurement
  )
  for index, line in ipairs(affected_lines) do
    replacement_breaks[line] = line_breaks[index]
    replacement_offsets[line] = offsets[index]
  end
  -- Commit the measured render plans with their rows, as update_breaks does.
  if measurement.presentations then
    textview.wrapped_presentations = textview.wrapped_presentations or {}
    for _, line in ipairs(affected_lines) do
      textview.wrapped_presentations[line] = measurement.presentations[line]
    end
  else
    textview.wrapped_presentations = nil
  end

  -- Build one replacement row map instead of repeatedly splicing and
  -- renumbering the flat suffix for every cursor. This remains O(total rows),
  -- but text measurement is limited to the distinct affected lines.
  local new_wrapped_lines = {}
  local new_line_to_idx = {}
  local new_row_count = 0
  for line = 1, line_count do
    local first_idx = old_line_to_idx[line]
    local next_idx = old_line_to_idx[line + 1] or (old_row_count + 1)
    if not first_idx or next_idx <= first_idx then return false end
    new_line_to_idx[line] = new_row_count + 1
    local breaks = replacement_breaks[line]
    if breaks then
      for _, col in ipairs(breaks) do
        new_row_count = new_row_count + 1
        local offset = new_row_count * 2
        new_wrapped_lines[offset - 1] = line
        new_wrapped_lines[offset] = col
      end
    else
      for idx = first_idx, next_idx - 1 do
        local old_offset = idx * 2
        new_row_count = new_row_count + 1
        local new_offset = new_row_count * 2
        new_wrapped_lines[new_offset - 1] = old_wrapped_lines[old_offset - 1]
        new_wrapped_lines[new_offset] = old_wrapped_lines[old_offset]
      end
    end
  end

  local old_idx1 = old_line_to_idx[first_line]
  local old_idx2 = (old_line_to_idx[last_line + 1] or (old_row_count + 1)) - 1
  for _, line in ipairs(affected_lines) do
    textview.wrapped_line_offsets[line] = replacement_offsets[line]
  end
  textview.__async_wrap_reconstruction = nil
  textview.wrapped_lines = new_wrapped_lines
  textview.wrapped_line_to_idx = new_line_to_idx
  textview.wrapped_buffer_line_count = line_count
  textview.wrapped_text_revision = revision
  textview.__wrap_layout_generation = old_wrap_generation + 1
  for _, line in ipairs(affected_lines) do textview:invalidate_composed_rows(line, line) end
  textview.__line_render_wrap_change = {
    old_row_count = old_row_count,
    new_row_count = new_row_count,
    old_row1 = old_idx1,
    old_row2 = old_idx2,
    new_row1 = new_line_to_idx[first_line],
    new_row2 = (new_line_to_idx[last_line + 1] or (new_row_count + 1)) - 1,
    line1 = first_line,
    line2 = last_line,
    old_wrap_generation = old_wrap_generation,
  }

  perf_frame_add("linewrapping_update_breaks_calls", 1)
  perf_frame_add("linewrapping_update_breaks_lines", affected_count)
  perf_elapsed("linewrapping_update_breaks_ms", perf_start)
  return true
end

function LineWrapping.update_same_line_suffix_breaks(textview, range, transaction)
  if not (textview.wrapped_settings and textview.wrapped_lines and textview.wrapped_line_to_idx) then return false end
  -- Tokenized suffix iteration depends on tokenizer slicing by absolute byte
  -- column. Keep that more complex mode on the conservative full-line path.
  if config.plugins.linewrapping.require_tokenization then return false end
  local edits = transaction and transaction.edits
  local edit = edits and #edits == 1 and edits[1]
  if not edit then return false end
  if edit.line1 ~= edit.line2 or tostring(edit.text or ""):find("[\r\n]") then return false end
  if not range
  or (range.line_delta or 0) ~= 0
  or range.old_line1 ~= range.old_line2
  or range.new_line1 ~= range.new_line2
  or range.old_line1 ~= range.new_line1 then
    return false
  end

  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local line = range.new_line1
  local first_idx = textview.wrapped_line_to_idx[line]
  if not first_idx then return false end
  local total = LineWrapping.get_total_wrapped_lines(textview)
  local next_first_idx = textview.wrapped_line_to_idx[line + 1] or (total + 1)
  local old_wrap_generation = textview.__wrap_layout_generation or 0
  if next_first_idx <= first_idx then return false end

  local affected_col = math.max(1, tonumber(edit.col1) or 1)
  local wrapping_indent = config.plugins.linewrapping.wrapping_indent
  if config.plugins.linewrapping.indent ~= false and wrapping_indent ~= "none" then
    local _, indent_end = tostring(textview.buffer.lines[line] or ""):find("^[ \t]*")
    if affected_col <= (indent_end or 0) + 1 then return false end
  end
  local affected_idx = LineWrapping.get_line_idx_col_count(textview, line, affected_col, false)
  -- Recompute from the previous cached visual row.  For word wrapping, the row
  -- containing the edit can depend on scanning from the previous row start.
  local restart_idx = math.max(first_idx, affected_idx - 1)
  local restart_offset = (restart_idx - 1) * 2 + 1
  local restart_col = textview.wrapped_lines[restart_offset + 1]
  if not restart_col then return false end

  local begin_width = restart_col == 1 and nil or textview.wrapped_line_offsets[line]
  local measurement = new_measurement_context(
    textview.buffer, textview.wrapped_settings.font, textview
  )
  local splits, new_begin_width = LineWrapping.compute_line_breaks_from_col(
    textview.buffer,
    textview.wrapped_settings.font,
    line,
    textview.wrapped_settings.width,
    measurement.mode,
    restart_col,
    begin_width,
    textview,
    measurement
  )
  if measurement.presentations then
    textview.wrapped_presentations = textview.wrapped_presentations or {}
    textview.wrapped_presentations[line] = measurement.presentations[line]
  end
  if restart_col == 1 then
    textview.wrapped_line_offsets[line] = new_begin_width
  end

  local new_pairs = {}
  for _, col in ipairs(splits) do
    new_pairs[#new_pairs + 1] = line
    new_pairs[#new_pairs + 1] = col
  end
  local old_suffix_rows = next_first_idx - restart_idx
  local new_suffix_rows = #new_pairs / 2
  local remove_count = old_suffix_rows * 2
  common.splice(textview.wrapped_lines, restart_offset, remove_count, new_pairs)
  local row_delta = new_suffix_rows - old_suffix_rows
  if row_delta ~= 0 then
    for logical_line = line + 1, #textview.wrapped_line_to_idx do
      textview.wrapped_line_to_idx[logical_line] = textview.wrapped_line_to_idx[logical_line] + row_delta
    end
  end

  local new_total = LineWrapping.get_total_wrapped_lines(textview)
  textview.wrapped_buffer_line_count = #textview.buffer.lines
  textview.wrapped_text_revision = textview.buffer.text_revision or 0
  textview.__wrap_layout_generation = old_wrap_generation + 1
  textview:invalidate_composed_rows(line, line)
  textview.__line_render_wrap_change = {
    old_row_count = total,
    new_row_count = new_total,
    old_row1 = first_idx,
    old_row2 = next_first_idx - 1,
    new_row1 = textview.wrapped_line_to_idx[line] or first_idx,
    new_row2 = (textview.wrapped_line_to_idx[line + 1] or (new_total + 1)) - 1,
    line1 = line,
    line2 = line,
    old_wrap_generation = old_wrap_generation,
  }

  perf_frame_add("linewrapping_update_breaks_partial_calls", 1)
  perf_frame_add("linewrapping_update_breaks_partial_preserved_rows", restart_idx - first_idx)
  perf_frame_add("linewrapping_update_breaks_calls", 1)
  perf_frame_add("linewrapping_update_breaks_lines", 1)
  perf_elapsed("linewrapping_update_breaks_ms", perf_start)
  return true
end

function LineWrapping.update_breaks(textview, old_line1, old_line2, net_lines, opts)
  if textview.textview_closed then return end
  opts = opts or {}
  if perf_recording() then
    local caller = debug.getinfo(2, "Sl") or {}
    perf_detail(string.format(
      "linewrapping_update_breaks_range:range=%s-%s:net=%s:new_lines=%s:caller=%s:%s:revision=%s",
      tostring(old_line1), tostring(old_line2), tostring(net_lines or 0),
      tostring(math.max(0, (old_line2 or old_line1) - old_line1 + 1 + (net_lines or 0))),
      tostring(caller.short_src or caller.source or "unknown"),
      tostring(caller.currentline or 0),
      tostring(textview.buffer and textview.buffer.text_revision or "none")
    ), 1)
  end
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local perf_lines = 0
  local old_row_count = LineWrapping.get_total_wrapped_lines(textview)
  local old_wrap_generation = textview.__wrap_layout_generation or 0
  local old_idx1 = textview.wrapped_line_to_idx[old_line1] or 1
  local old_idx2 = (textview.wrapped_line_to_idx[old_line2 + 1] or ((#textview.wrapped_lines / 2) + 1)) - 1
  local offset = (old_idx1 - 1) * 2 + 1
  local remove_count = math.max(0, old_idx2 - old_idx1 + 1) * 2
  local new_line1 = old_line1
  local new_line2 = old_line2 + net_lines
  local new_pairs = {}
  local new_offsets = {}
  local measurement = new_measurement_context(
    textview.buffer, opts.font or textview.wrapped_settings.font, textview
  )

  local lines = {}
  for line = new_line1, new_line2 do lines[#lines + 1] = line end
  local line_breaks, offsets = LineWrapping.compute_lines_breaks(
    textview.buffer, opts.font or textview.wrapped_settings.font, lines,
    opts.width or textview.wrapped_settings.width, measurement.mode,
    textview, measurement
  )
  for index, line in ipairs(lines) do
    perf_lines = perf_lines + 1
    new_offsets[#new_offsets + 1] = offsets[index]
    for _, b in ipairs(line_breaks[index]) do
      new_pairs[#new_pairs + 1] = line
      new_pairs[#new_pairs + 1] = b
    end
  end

  -- Commit the measured presentation with its row map, including updates
  -- that leave all wrap positions unchanged.
  if measurement.presentations then
    textview.wrapped_presentations = textview.wrapped_presentations or {}
    if net_lines == 0 then
      for line = new_line1, new_line2 do
        textview.wrapped_presentations[line] = measurement.presentations[line]
      end
    else
      local replacements = {}
      for line = new_line1, new_line2 do
        replacements[#replacements + 1] = measurement.presentations[line]
      end
      common.splice(textview.wrapped_presentations, old_line1,
        old_line2 - old_line1 + 1, replacements)
    end
  else
    textview.wrapped_presentations = nil
  end

  -- When the recomputed wrapped layout is identical to the current one, skip
  -- the splice, row-map rebuild, and wrap-generation bump. Bumping
  -- unconditionally here made
  -- selection-only line-render invalidations (e.g. Markdown interactive
  -- table cell selection, hover changes) invalidate the whole visual metric
  -- cache on the next lookup, forcing an expensive full-buffer metric
  -- rebuild on every mouse press/release.
  if net_lines == 0 then
    local identical = #new_pairs == remove_count
    if identical then
      for i = 1, remove_count do
        if textview.wrapped_lines[offset + i - 1] ~= new_pairs[i] then
          identical = false
          break
        end
      end
    end
    if identical then
      for line = old_line1, old_line2 do
        if textview.wrapped_line_offsets[line] ~= new_offsets[line - old_line1 + 1] then
          identical = false
          break
        end
      end
    end
    if identical then
      textview.wrapped_buffer_line_count = #textview.buffer.lines
      textview.wrapped_text_revision = textview.buffer.text_revision or 0
      textview.__line_render_wrap_change = nil
      perf_frame_add("linewrapping_update_breaks_calls", 1)
      perf_frame_add("linewrapping_update_breaks_unchanged_calls", 1)
      perf_frame_add("linewrapping_update_breaks_lines", perf_lines)
      perf_elapsed("linewrapping_update_breaks_ms", perf_start)
      return nil
    end
  end

  common.splice(textview.wrapped_lines, offset, remove_count, new_pairs)
  common.splice(textview.wrapped_line_offsets, old_line1, old_line2 - old_line1 + 1, new_offsets)

  if net_lines ~= 0 then
    for i = offset + #new_pairs, #textview.wrapped_lines, 2 do
      textview.wrapped_lines[i] = textview.wrapped_lines[i] + net_lines
    end
  end

  rebuild_line_to_idx_from(textview, old_line1, (old_idx1 - 1) * 2 + 1)
  textview.wrapped_buffer_line_count = #textview.buffer.lines
  textview.wrapped_text_revision = textview.buffer.text_revision or 0
  textview.__wrap_layout_generation = (textview.__wrap_layout_generation or 0) + 1
  textview:invalidate_composed_rows(new_line1, new_line2)
  local new_row_count = LineWrapping.get_total_wrapped_lines(textview)
  textview.__line_render_wrap_change = {
    old_row_count = old_row_count,
    new_row_count = new_row_count,
    old_row1 = old_idx1,
    old_row2 = old_idx2,
    new_row1 = textview.wrapped_line_to_idx[new_line1] or 1,
    new_row2 = (textview.wrapped_line_to_idx[new_line2 + 1] or (new_row_count + 1)) - 1,
    line1 = new_line1,
    line2 = new_line2,
    old_wrap_generation = old_wrap_generation,
  }
  perf_frame_add("linewrapping_update_breaks_calls", 1)
  perf_frame_add("linewrapping_update_breaks_lines", perf_lines)
  perf_elapsed("linewrapping_update_breaks_ms", perf_start)
  return textview.__line_render_wrap_change
end

function LineWrapping.guide_color()
  return config.plugins.linewrapping.guide_color or style.line_wrapping_guide
end

function LineWrapping.draw_guide(textview)
  if config.plugins.linewrapping.guide
  and file_context.is_editor_view(textview)
  and textview.wrapped_settings.width ~= math.huge then
    local x = textview:get_content_offset()
    local gw = textview:get_gutter_width()
    local guide_width = math.max(1, math.floor(SCALE))
    local guide_x = x + gw + textview.wrapped_settings.width
    local scrollbar_width = textview.v_scrollbar.expanded_size or style.expanded_scrollbar_size
    local content_left = textview.position.x + gw
    local content_right = textview.position.x + textview:get_presentation_viewport_width()
      - scrollbar_width
    if guide_x <= content_left or guide_x + guide_width >= content_right then return end
    renderer.draw_rect(
      guide_x,
      textview.position.y,
      guide_width,
      textview.size.y,
      LineWrapping.guide_color()
    )
  end
end

function LineWrapping.compute_wrap_width(textview)
  local scrollbar_width = textview.v_scrollbar.expanded_size or style.expanded_scrollbar_size
  return configured_width_override(textview)
    or provided_wrap_width(textview)
    or (textview.size.x - textview:get_gutter_width() - scrollbar_width)
end

function LineWrapping.update_textview_breaks(textview, width)
  -- A reload retains one committed presentation, including its wrap map.
  -- Do not combine frozen row heights with breaks from the new source.
  if textview.__presentation_reload_frozen and textview.wrapped_settings then return end
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  width = width or LineWrapping.compute_wrap_width(textview)
  local settings = wrap_settings_signature(textview, textview:get_font(), width)
  local stale_line_count = textview.wrapped_buffer_line_count ~= #textview.buffer.lines
  local stale_text = textview.wrapped_text_revision ~= (textview.buffer.text_revision or 0)
  local settings_changed = not same_wrap_settings(textview.wrapped_settings, settings)
  local pending = textview.__async_wrap_reconstruction
  local pending_current = pending and pending.buffer == textview.buffer
    and pending.revision == (textview.buffer.text_revision or 0)
    and pending.line_count == #textview.buffer.lines
  if pending_current and not stale_line_count and not stale_text
    and same_wrap_settings(pending.settings, settings) then
    return
  end
  if stale_line_count or stale_text or settings_changed then
    if stale_line_count then
      perf_frame_add("linewrapping_update_textview_breaks_line_count_changed", 1)
    elseif stale_text then
      perf_frame_add("linewrapping_update_textview_breaks_text_changed", 1)
    else
      perf_frame_add("linewrapping_update_textview_breaks_width_changed", 1)
    end
    textview.scroll.to.x = 0
    if textview.wrap_visible_only then
      LineWrapping.reconstruct_breaks(textview, settings.font, width)
    elseif pending_current and not stale_line_count and not stale_text then
      -- A pending presentation has not replaced the committed rows yet.
      -- A resize must not turn that sliced work into a full UI-thread pass.
      LineWrapping.reconstruct_breaks_async(textview, settings.font, width, {
        on_complete = pending.on_complete,
      })
    elseif not textview.wrapped_settings and textview:has_line_render_providers()
      and textview:has_visual_metric_providers()
      and #textview.buffer.lines > LineWrapping.MAX_SYNC_WRAP_LINES
    then
      -- The first wrap of a long rendered document. Its render plans cost most
      -- of the time, so wrap the viewport in this frame and the rest in slices.
      -- Row metrics keep a restored viewport anchor on its line.
      perf_frame_add("linewrapping_update_textview_breaks_first_sliced", 1)
      set_provisional_rows(textview, settings)
      LineWrapping.reconstruct_breaks_async(textview, settings.font, width, { update_visible = true })
    elseif textview.wrapped_settings and not stale_line_count and not stale_text
      and #textview.buffer.lines > LineWrapping.MAX_SYNC_WRAP_LINES
    then
      -- A live resize changes the width on every step. Wrap the viewport in
      -- this frame and the rest of a long document in slices.
      perf_frame_add("linewrapping_update_textview_breaks_sliced", 1)
      LineWrapping.reconstruct_breaks_async(textview, settings.font, width)
    else
      LineWrapping.reconstruct_breaks(textview, settings.font, width)
    end
  end
  perf_frame_add("linewrapping_update_textview_breaks_calls", 1)
  perf_elapsed("linewrapping_update_textview_breaks_ms", perf_start)
end

function LineWrapping.get_idx_line_col(textview, idx)
  local buffer = textview.buffer
  if not textview.wrapped_settings then
    if idx > #buffer.lines then return #buffer.lines, #buffer.lines[#buffer.lines] + 1 end
    return idx, 1
  end
  if idx < 1 then return 1, 1 end
  local offset = (idx - 1) * 2 + 1
  if offset > #textview.wrapped_lines then return #buffer.lines, #buffer.lines[#buffer.lines] + 1 end
  return textview.wrapped_lines[offset], textview.wrapped_lines[offset + 1]
end

function LineWrapping.get_total_wrapped_lines(textview)
  if not textview.wrapped_settings then return textview.buffer and #textview.buffer.lines end
  return #textview.wrapped_lines / 2
end

local function selection_state_key(buffer)
  return table.concat(buffer.selections, "\31") .. "\30" .. tostring(buffer.last_selection)
    .. "\30" .. tostring(buffer.table_cell_selection or false)
end
LineWrapping.selection_state_key = selection_state_key

function LineWrapping.position_key(line, col)
  return tostring(line) .. ":" .. tostring(col)
end

function LineWrapping.clear_wrapped_line_end_affinity(textview)
  textview.wrapped_line_end_affinity = nil
end

function LineWrapping.set_wrapped_line_end_affinity(textview, positions)
  if positions and next(positions) then
    textview.wrapped_line_end_affinity = {
      selection_key = selection_state_key(textview.buffer),
      positions = positions,
    }
  else
    LineWrapping.clear_wrapped_line_end_affinity(textview)
  end
end

function LineWrapping.has_wrapped_line_end_affinity(textview, line, col)
  local state = textview and textview.wrapped_line_end_affinity
  if not state or not line or not col or not textview.buffer then return false end
  if state.selection_key ~= selection_state_key(textview.buffer) then
    LineWrapping.clear_wrapped_line_end_affinity(textview)
    return false
  end
  return state.positions[LineWrapping.position_key(line, col)] == true
end

function LineWrapping.apply_resolved_line_end_affinity(textview)
  if not (textview and textview.wrapped_settings) then return end
  local resolved = textview.wrapped_last_resolved_line_end
  textview.wrapped_last_resolved_line_end = nil
  if not resolved then
    LineWrapping.clear_wrapped_line_end_affinity(textview)
    return
  end
  local positions = {}
  for _, line1, col1 in textview.buffer:get_selections(false) do
    if line1 == resolved[1] and col1 == resolved[2] then
      positions[LineWrapping.position_key(line1, col1)] = true
    end
  end
  LineWrapping.set_wrapped_line_end_affinity(textview, positions)
end

function LineWrapping.get_idx_visual_end_col(textview, idx, line)
  local nline, ncol = LineWrapping.get_idx_line_col(textview, idx + 1)
  if nline == line then return ncol, true end
  return #textview.buffer.lines[line], false
end

function LineWrapping.get_line_idx_col_count(textview, line, col, line_end)
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local buffer = textview.buffer
  if not textview.wrapped_settings then
    perf_frame_add("linewrapping_get_line_idx_col_count_calls", 1)
    perf_elapsed("linewrapping_get_line_idx_col_count_ms", perf_start)
    return common.clamp(line, 1, #buffer.lines), col, 1, 1
  end
  if line > #buffer.lines then return LineWrapping.get_line_idx_col_count(textview, #buffer.lines, #buffer.lines[#buffer.lines] + 1) end
  line = math.max(line, 1)
  local first_idx = textview.wrapped_line_to_idx[line] or 1
  local total = LineWrapping.get_total_wrapped_lines(textview)
  local next_first_idx = textview.wrapped_line_to_idx[line + 1] or (total + 1)
  local last_idx = math.max(first_idx, next_first_idx - 1)
  local idx, ncol, scol = first_idx, 1, 1
  if col then
    local lo, hi = first_idx, last_idx
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      local start_col = textview.wrapped_lines[(mid - 1) * 2 + 2]
      if start_col < col or (start_col == col and not line_end) then
        idx = mid
        scol = start_col
        lo = mid + 1
      else
        hi = mid - 1
      end
    end
    ncol = (col - scol) + 1
  end
  local count = next_first_idx - first_idx
  perf_frame_add("linewrapping_get_line_idx_col_count_calls", 1)
  perf_elapsed("linewrapping_get_line_idx_col_count_ms", perf_start)
  return idx, ncol, count, scol
end

function LineWrapping.get_line_col_from_index_and_x(textview, idx, x)
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local buffer = textview.buffer
  local line, col = LineWrapping.get_idx_line_col(textview, idx)
  if idx < 1 then
    perf_frame_add("linewrapping_get_line_col_from_index_and_x_calls", 1)
    perf_elapsed("linewrapping_get_line_col_from_index_and_x_ms", perf_start)
    return 1, 1, false
  end
  local row_end_col, soft_end = LineWrapping.get_idx_visual_end_col(textview, idx, line)
  local render_line = textview.get_line_render and textview:get_line_render(line)
  local xoffset = (render_line and render_line.x_offset or 0)
    + (col ~= 1 and textview.wrapped_line_offsets[line] or 0)
  if x < xoffset then
    perf_frame_add("linewrapping_get_line_col_from_index_and_x_calls", 1)
    perf_elapsed("linewrapping_get_line_col_from_index_and_x_ms", perf_start)
    return line, col, false
  end
  if render_line then
    local row_render_x = textview:get_line_render_col_x_offset(render_line, col)
    local target_x = row_render_x + math.max(0, x - xoffset)
    local target_col = textview:get_line_render_x_offset_col(render_line, target_x)
    target_col = common.clamp(target_col, col, row_end_col)
    perf_frame_add("linewrapping_get_line_col_from_index_and_x_calls", 1)
    perf_elapsed("linewrapping_get_line_col_from_index_and_x_ms", perf_start)
    return line, target_col, soft_end and target_col == row_end_col
  end
  local target_col = textview:get_plain_text_layout(line, col):col_at(x)
  target_col = common.clamp(target_col, col, row_end_col)
  perf_frame_add("linewrapping_get_line_col_from_index_and_x_calls", 1)
  perf_elapsed("linewrapping_get_line_col_from_index_and_x_ms", perf_start)
  return line, target_col, soft_end and target_col == row_end_col
end

function LineWrapping.get_idx_line_length(textview, idx)
  local buffer = textview.buffer
  if not textview.wrapped_settings then
    if idx > #buffer.lines then return #buffer.lines[#buffer.lines] + 1 end
    return #buffer.lines[idx]
  end
  local offset = (idx - 1) * 2 + 1
  if textview.wrapped_lines[offset + 2] and textview.wrapped_lines[offset + 2] == textview.wrapped_lines[offset] then
    return textview.wrapped_lines[offset + 3] - textview.wrapped_lines[offset + 1]
  end
  return #buffer.lines[textview.wrapped_lines[offset]] - textview.wrapped_lines[offset + 1] + 1
end

function LineWrapping.get_wrapped_line_count(textview, line)
  if not textview.wrapped_settings then return 1 end
  local total = #textview.wrapped_lines / 2
  local first = textview.wrapped_line_to_idx[line] or total
  local next_first = textview.wrapped_line_to_idx[line + 1] or (total + 1)
  return math.max(1, next_first - first)
end

function LineWrapping.is_soft_wrap_row_start(textview, line, col)
  if not textview.wrapped_settings or not line or not col then return false end
  local first_idx = textview.wrapped_line_to_idx[line]
  if not first_idx then return false end
  local idx, _, _, row_start_col = LineWrapping.get_line_idx_col_count(textview, line, col, false)
  return idx > first_idx and row_start_col == col
end

function LineWrapping.collect_soft_wrap_row_start_affinity(textview)
  local positions = {}
  if not textview.wrapped_settings then return positions end
  for _, line1, col1, line2, col2 in textview.buffer:get_selections(false) do
    if line1 == line2 and col1 == col2 and LineWrapping.is_soft_wrap_row_start(textview, line1, col1) then
      positions[LineWrapping.position_key(line1, col1)] = true
    end
  end
  return positions
end

function LineWrapping.copy_selection_list(selections)
  local copy = {}
  for i = 1, #selections do copy[i] = selections[i] end
  return copy
end

function LineWrapping.position_before(line1, col1, line2, col2)
  return line1 < line2 or (line1 == line2 and col1 < col2)
end

function LineWrapping.sort_position_pair(line1, col1, line2, col2)
  if LineWrapping.position_before(line2, col2, line1, col1) then
    return line2, col2, line1, col1
  end
  return line1, col1, line2, col2
end

function LineWrapping.old_selection_advanced_to(old_selections, line, col)
  for i = 1, #old_selections, 4 do
    local line1, col1 = old_selections[i], old_selections[i + 1]
    local line2, col2 = old_selections[i + 2], old_selections[i + 3]
    if LineWrapping.position_before(line1, col1, line, col) then
      return true
    end
    local sline1, scol1, sline2, scol2 = LineWrapping.sort_position_pair(line1, col1, line2, col2)
    if sline2 == line and scol2 == col and LineWrapping.position_before(sline1, scol1, sline2, scol2) then
      return true
    end
  end
  return false
end

function LineWrapping.collect_forward_endpoint_affinity(textview, old_selections)
  local positions = {}
  if not textview.wrapped_settings then return positions end
  for _, line1, col1 in textview.buffer:get_selections(false) do
    if LineWrapping.is_soft_wrap_row_start(textview, line1, col1)
    and LineWrapping.old_selection_advanced_to(old_selections, line1, col1) then
      positions[LineWrapping.position_key(line1, col1)] = true
    end
  end
  return positions
end

function LineWrapping.wrapped_visual_line_position(textview, line, col, idx_delta)
  local perf_active = core.perf_frame_stats ~= nil
  local perf_start = perf_active and system.get_time()
  local line_end = LineWrapping.has_wrapped_line_end_affinity(textview, line, col)
  local idx = LineWrapping.get_line_idx_col_count(textview, line, col, line_end)
  local last_x_offset = textview.last_x_offset or {}
  textview.last_x_offset = last_x_offset
  local x
  if last_x_offset.line == line and last_x_offset.col == col and last_x_offset.line_end == line_end then
    x = last_x_offset.offset
  else
    x = textview:get_caret_x_offset(line, col, line_end)
  end
  local target_line, target_col, target_line_end = LineWrapping.get_line_col_from_index_and_x(textview, idx + idx_delta, x)
  last_x_offset.offset = x
  last_x_offset.line = target_line
  last_x_offset.col = target_col
  last_x_offset.line_end = target_line_end
  perf_frame_add("linewrapping_wrapped_visual_line_position_calls", 1)
  perf_elapsed("linewrapping_wrapped_visual_line_position_ms", perf_start)
  return target_line, target_col, target_line_end
end

function LineWrapping.wrapped_end_of_line_position(textview, buffer, line, col, logical_end_of_line)
  local line_end = LineWrapping.has_wrapped_line_end_affinity(textview, line, col)
  local idx = LineWrapping.get_line_idx_col_count(textview, line, col, line_end)
  local nline, ncol = LineWrapping.get_idx_line_col(textview, idx + 1)
  if nline ~= line then
    local end_line, end_col = logical_end_of_line(buffer, line, col)
    end_line, end_col = buffer:sanitize_position(end_line, end_col)
    return end_line, end_col, false
  end
  if line_end and col == ncol then
    local end_line, end_col = logical_end_of_line(buffer, line, col)
    end_line, end_col = buffer:sanitize_position(end_line, end_col)
    return end_line, end_col, false
  end
  return line, ncol, true
end

function LineWrapping.wrapped_start_of_line_position(textview, buffer, line, col, logical_start_of_line)
  local line_end = LineWrapping.has_wrapped_line_end_affinity(textview, line, col)
  local _, _, _, scol = LineWrapping.get_line_idx_col_count(textview, line, col, line_end)
  if col == scol then return logical_start_of_line(buffer, line, col) end
  return line, scol
end

function LineWrapping.wrapped_start_of_indentation_position(textview, buffer, line, col, logical_start_of_indentation)
  local line_end = LineWrapping.has_wrapped_line_end_affinity(textview, line, col)
  local _, _, _, scol = LineWrapping.get_line_idx_col_count(textview, line, col, line_end)
  if col == scol then return logical_start_of_indentation(buffer, line, col) end
  if scol ~= 1 then return line, scol end
  return logical_start_of_indentation(buffer, line, col)
end

return LineWrapping
