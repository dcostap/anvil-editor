local core = require "core"
local common = require "core.common"
local command = require "core.command"
local keymap = require "core.keymap"
local linewrapping = require "core.linewrapping"
local style = require "core.style"
local tokenizer = require "core.tokenizer"
local TextView = require "core.textview"

local M = {}
local previews = setmetatable({}, { __mode = "k" })
local provider_id = "core.poi-preview"

local function card_width(view, preview, width)
  if preview.code and view.wrapped_settings then
    -- Markdown tables can draw beyond the reading lane. Source text cannot.
    return math.max(0, view:get_presentation_viewport_width() - view:get_gutter_width())
  end
  return width
end

local function draw_frame(x, y, width, height)
  local bottom = y + height
  local size = math.max(1, math.ceil(style.poi_preview_shadow_size))
  local source = style.poi_preview_shadow
  local color = { source[1], source[2], source[3], 0 }
  for offset = 1, size do
    local fade = 1 - (offset - 1) / size
    color[4] = math.floor(source[4] * fade * fade + 0.5)
    renderer.draw_rect(x - offset, y - offset, width + offset * 2, 1, color)
    renderer.draw_rect(x - offset, bottom + offset - 1, width + offset * 2, 1, color)
    renderer.draw_rect(x - offset, y - offset + 1, 1, bottom - y + offset * 2 - 2, color)
    renderer.draw_rect(x + width + offset - 1, y - offset + 1, 1, bottom - y + offset * 2 - 2, color)
  end
  local border = math.max(1, SCALE)
  renderer.draw_rect(x, y, width, border, style.divider)
  renderer.draw_rect(x, bottom - border, width, border, style.divider)
  renderer.draw_rect(x, y, border, height, style.divider)
  renderer.draw_rect(x + width - border, y, border, height, style.divider)
end

local draw_overlay = TextView.draw_overlay
function TextView:draw_overlay(...)
  local result = draw_overlay(self, ...)
  local preview = previews[self]
  if not preview or preview.table_rows then return result end
  -- Draw after all text rows so adjacent line backgrounds cannot erase the shadow.
  for entry in self:iter_visible_visual_rows() do
    local row = entry.provider_row
    if row and row.preview == preview then
      local x = self:get_content_offset() + self:get_gutter_width()
      local first = entry.visual_row - row.index + 1
      local top = self:get_visual_row_y_offset(first)
      local y = entry.y - (self:get_visual_row_y_offset(entry.visual_row) - top)
      local width = card_width(self, preview, math.max(0, self.size.x - self:get_gutter_width()))
      local bottom = y + self:get_visual_row_y_offset(first + preview.row_count) - top
      draw_frame(x, y, width, bottom - y)
      break
    end
  end
  return result
end

function M.for_view(view)
  return previews[view]
end

function M.dismiss(view)
  local preview = previews[view]
  if not preview then return false end
  previews[view] = nil
  view:remove_visual_row_provider(provider_id)
  view:remove_visual_metric_provider(provider_id)
  view:remove_decoration_provider(provider_id)
  view:remove_selection_listener(provider_id)
  view:remove_owned_feature(provider_id)
  if preview.content then preview.content:on_close() end
  core.redraw = true
  return true
end

local function draw_row(view, row, x, y, width, height)
  width = card_width(view, row.preview, width)
  if row.content then
    renderer.draw_rect(x, y, width, height, style.background2)
    row.content:draw(x + style.padding.x, y + style.padding.y,
      math.max(1, width - style.padding.x * 2), math.max(1, height - style.padding.y * 2))
  elseif row.tokens then
    renderer.draw_rect(x, y, width, height, row.background)
    local font = view:get_font()
    local _, indent_size = view.buffer:get_indent_info()
    font:set_tab_size(indent_size)
    local origin = x + (row.indent or 0)
    if row.marks then
      for i = 1, #row.marks, 2 do
        local left, right = row.marks[i], row.marks[i + 1]
        renderer.draw_rect(origin + left, y, right - left, height, style.diff_delete_inline)
      end
    elseif row.inline_ranges then
      for _, range in ipairs(row.inline_ranges) do
        local left = font:get_width(row.text:sub(1, range.col1 - 1))
        local right = font:get_width(row.text:sub(1, range.col2 - 1))
        renderer.draw_rect(origin + left, y, right - left, height, style.diff_delete_inline)
      end
    end
    -- Provider rows already receive the scrolled text origin. Keep code
    -- previews aligned with the source line instead of adding another offset.
    local tx = origin
    local ty = y + (height - font:get_height()) / 2
    for i = 1, #row.tokens, 2 do
      tx = renderer.draw_text(font, row.tokens[i + 1], tx, ty, style.syntax[row.tokens[i]] or style.text,
        { tab_offset = tx - origin })
    end
  else
    renderer.draw_rect(x, y, width, height, style.background2)
    local font = row.title and style.font or view:get_font()
    core.push_clip_rect(x, y, width, height)
    renderer.draw_text(font, row.text, x + style.padding.x,
      y + (height - font:get_height()) / 2, row.title and style.dim or style.text)
    core.pop_clip_rect()
  end
end

local function wrap_code_rows(source_rows, settings, flush_continuation)
  local rows = {}
  local font, width = settings.font, math.max(1, settings.width)
  font:set_tab_size(settings.indent_size)
  for _, source in ipairs(source_rows) do
    local starts, indent
    if source.tokens then
      indent = flush_continuation and 0
        or math.min(width / 2, linewrapping.continuation_indent_width(font, source.text))
      starts = font:wrap_text(source.text, width, settings.mode, 0, #source.text, 0, indent)
    end
    if not starts or #starts == 1 then
      rows[#rows + 1] = source
    else
      local token_index, token_col, range_index = 2, 1, 1
      local ranges = source.inline_ranges or {}
      for i, start in ipairs(starts) do
        local first, last = start + 1, (starts[i + 1] or #source.text) + 1
        local tokens, marks = {}, {}
        local col = first
        while col < last and token_index <= #source.tokens do
          local text = source.tokens[token_index]
          local token_end = token_col + #text
          if col < token_end then
            tokens[#tokens + 1] = source.tokens[token_index - 1]
            tokens[#tokens + 1] = text:sub(col - token_col + 1, math.min(last, token_end) - token_col)
            col = math.min(last, token_end)
          end
          if col >= token_end then token_index, token_col = token_index + 2, token_end end
        end
        while ranges[range_index] and ranges[range_index].col2 <= first do
          range_index = range_index + 1
        end
        local index = range_index
        while ranges[index] and ranges[index].col1 < last do
          local range = ranges[index]
          local left, right = math.max(first, range.col1), math.min(last, range.col2)
          marks[#marks + 1] = font:get_width(source.text:sub(first, left - 1), { tab_offset = 0 })
          marks[#marks + 1] = font:get_width(source.text:sub(first, right - 1), { tab_offset = 0 })
          index = index + 1
        end
        rows[#rows + 1] = {
          id = source.id .. ":" .. i, draw = draw_row, tokens = tokens, marks = marks,
          background = source.background, indent = i == 1 and 0 or indent,
        }
      end
    end
  end
  return rows
end

local function draw_table_row(_, row, x, y, _, height)
  row.table_row.draw(x, y, height)
end

-- A code preview of Markdown table rows takes the table's presentation.
local function table_preview(view, preview, lines, options)
  local current_start = options.current_start or preview.line
  local tabular = require("core.markdown.live_render").table_baseline_preview(
    view, preview.line, lines, options.pairs or {},
    current_start, current_start + #(options.current_changes or {}) - 1
  )
  if not tabular then return nil end
  if tabular.rows then
    -- Removed rows come before the rows that replace them, but the header
    -- row stays first in the frame.
    if preview.line ~= tabular.line1 then
      preview.placement = "before"
    elseif preview.placement == "before" then
      return nil
    end
    preview.table_rows = tabular.rows
  elseif preview.placement == "after" and preview.line < tabular.line2
  or preview.placement == "before" and preview.line > tabular.line1 then
    -- A source card must not split the table's frame.
    preview.row_line, preview.placement = tabular.line2, "after"
  end
  return tabular
end

-- All content shares the card frame and lifetime. Custom content supplies
-- layout(width, max_height), draw(x, y, width, height), and on_close().
function M.show(view, point, title, lines, options)
  M.dismiss(view)
  options = options or {}
  local preview = { line = point.line, row_line = point.line, title = title, lines = lines, code = options.code,
    content = options.content, placement = options.placement or "after" }
  previews[view] = preview
  local tabular = options.code and table_preview(view, preview, lines, options)
  local current_cells = tabular and tabular.current_cells or {}
  local rows = options.code and {} or {
    { id = "title", title = true, text = title, draw = draw_row },
  }
  local token_state
  for index, table_row in ipairs(preview.table_rows or {}) do
    rows[index] = { id = "table:" .. index, table_row = table_row, draw = draw_table_row }
  end
  for index, text in ipairs(preview.table_rows and {} or lines) do
    if index > 24 then
      rows[#rows + 1] = { id = "more", text = "...", draw = draw_row }
      break
    end
    local row = { id = tostring(index), text = text:gsub("[\r\n]+$", ""), draw = draw_row }
    if options.code then
      row.tokens, token_state = tokenizer.tokenize(view.buffer.syntax, row.text .. "\n", token_state)
      -- Keep newline tokens out of the renderer without changing lexer state.
      for i = 2, #row.tokens, 2 do row.tokens[i] = row.tokens[i]:gsub("[\r\n]+$", "") end
      row.background = style.diff_delete_background
      local change = options.changes and options.changes[index]
      row.inline_ranges = change and change.inline_ranges
    else
      row.text = row.text:gsub("\t", "    ")
    end
    rows[#rows + 1] = row
  end
  if preview.content then
    rows[#rows + 1] = { id = "content", content = preview.content, draw = draw_row }
  end
  local source_rows = rows
  local function index_rows()
    preview.row_count = #rows
    for index, row in ipairs(rows) do
      row.preview, row.index = preview, index
    end
  end
  index_rows()
  local wrap_settings, wrap_generation = nil, 0
  local function layout()
    if tabular and preview.table_rows then return tabular.generation() end
    if options.code then
      local settings = view.wrapped_settings
      if settings ~= wrap_settings then
        wrap_settings = settings
        rows = settings and settings.width < math.huge
          and wrap_code_rows(source_rows, settings, view.wrap_continuation_flush) or source_rows
        index_rows()
        wrap_generation = wrap_generation + 1
      end
      return wrap_generation
    end
    if not preview.content then return 0 end
    -- Measurement and drawing must use the same centered content width.
    local width = math.max(1,
      view:get_presentation_viewport_width() - view:get_gutter_width() - style.padding.x * 2)
    local limit = math.max(view:get_line_height(), math.min(view.size.y / 2, view:get_line_height() * 12))
    local height = preview.content:layout(width, limit) + style.padding.y * 2
    rows[#rows].height = height
    return table.concat({ width, height, style.font:get_height() }, ":")
  end
  view:add_visual_row_provider(provider_id, {
    generation = layout,
    visual_rows = function(_, _, line, placement)
      if line == preview.row_line and placement == preview.placement then return rows end
    end,
  })
  if preview.content or preview.table_rows then
    view:add_visual_metric_provider(provider_id, {
      -- Card rows own their height, regardless of the source line's presentation.
      priority = 100,
      generation = layout,
      line_height = function(_, _, _, entry)
        local row = entry.provider_row
        if row and row.preview == preview then
          if row.table_row then return row.table_row.height() end
          return row.height or (style.font:get_height() + style.padding.y)
        end
      end,
    })
  end
  view:add_owned_feature(provider_id, { on_release = function() M.dismiss(view) end })
  if options.current_changes then
    view:add_decoration_provider(provider_id, {
      line_background = function(_, _, line)
        if current_cells[line] then return nil end
        local change = options.current_changes[line - options.current_start + 1]
        if change and change.tag ~= "equal" then return style.diff_insert_background end
      end,
      inline_ranges = function(_, _, line)
        local cells = current_cells[line]
        if cells then
          -- Table cells cover the line background. Mark each cell instead.
          local ranges = {}
          for column, changed in ipairs(cells) do
            ranges[#ranges + 1] = { table_cell = column, color = style.diff_insert_background }
            if changed then
              ranges[#ranges + 1] = { table_cell = column, color = style.diff_insert_inline }
            end
          end
          return ranges
        end
        local change = options.current_changes[line - options.current_start + 1]
        if not change or not change.inline_ranges then return nil end
        local ranges = {}
        for _, range in ipairs(change.inline_ranges) do
          ranges[#ranges + 1] = {
            col1 = range.col1, col2 = range.col2, color = style.diff_insert_inline,
          }
        end
        return ranges
      end,
    })
  end
  view:add_selection_listener(provider_id, function(_, state)
    if state.selections[1] ~= preview.line then M.dismiss(view) end
  end)
  core.log_quiet("POI preview shown: %s", title)
  core.redraw = true
  return true
end

function M.location(view, point)
  local target = point.target_buffer
  if not target and point.path then
    for _, buffer in ipairs(core.buffers) do
      if buffer.abs_filename and common.path_equals(buffer.abs_filename, point.path) then
        target = buffer
        break
      end
    end
  end
  local line = math.max(1, point.target_line or 1)
  local path = point.path or (target and (target.abs_filename or target.filename))
  local markdown = require "core.markdown.live_render"
  if markdown.is_markdown_buffer(target or { filename = path }) then
    local text
    if target then
      text = table.concat(target.lines)
    elseif path then
      local info = system.get_file_info(path)
      if info and info.type == "file" and info.size <= 1024 * 1024 then
        local file = io.open(path, "rb")
        if file then
          text = file:read("*a")
          file:close()
        end
      end
    end
    local title = common.basename(path or target:get_name())
    if not text or #text > 1024 * 1024 then
      return M.show(view, point, title, { "Preview unavailable" })
    end
    local content = require("core.markdown.preview")(path or title, text:gsub("\r\n", "\n"), line)
    return M.show(view, point, title, {}, { content = content })
  end
  local first, last = math.max(1, line - 3), line + 3
  local lines = {}
  if target then
    for index = first, math.min(last, #target.lines) do
      lines[#lines + 1] = string.format("%s %d  %s", index == line and ">" or " ", index, target.lines[index])
    end
  elseif point.path then
    local info = system.get_file_info(point.path)
    if not info or info.type ~= "file" or info.size > 1024 * 1024 then
      return M.show(view, point, point.path, { "Preview unavailable" })
    end
    local file = io.open(point.path, "rb")
    if not file then return M.show(view, point, point.path, { "Preview unavailable" }) end
    local index = 0
    for text in file:lines() do
      index = index + 1
      if index >= first then
        lines[#lines + 1] = string.format("%s %d  %s", index == line and ">" or " ", index, text)
      end
      if index >= last then break end
    end
    file:close()
  else
    return false
  end
  return M.show(view, point, point.path or target:get_name(), lines)
end

command.add(function()
  local view = core.active_view
  return previews[view] ~= nil, view
end, {
  ["core:dismiss_point_of_interest_preview"] = function(view) M.dismiss(view) end,
})
keymap.add { ["escape"] = "core:dismiss_point_of_interest_preview" }

return M
