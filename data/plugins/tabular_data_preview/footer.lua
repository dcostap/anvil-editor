local core = require "core"
local common = require "core.common"
local style = require "core.style"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local aggregate = require "plugins.tabular_data_preview.aggregate"

local footer = {}

-- Reuse each button and its measured label while the View moves or resizes.
function footer.add(buttons, id, label, warn)
  local i = buttons.count + 1
  local b = buttons[i] or {}
  buttons[i], buttons.count = b, i
  local font = style.font
  if b.label ~= label or b.font ~= font or b.size ~= font:get_size() or b.scale ~= SCALE then
    b.label, b.font, b.size, b.scale = label, font, font:get_size(), SCALE
    b.w = font:get_width(label) + common.round(10 * SCALE) * 2
  end
  b.id, b.warn = id, warn
end

function footer.buttons(view)
  local buttons = view.footer_items or {}
  view.footer_items, buttons.count = buttons, 0
  view:add_footer_buttons(buttons)
  for i = #buttons, buttons.count + 1, -1 do buttons[i] = nil end
  local height = view:footer_height()
  local x = view.position.x + view.size.x - common.round(4 * SCALE) - style.scrollbar_size
  local y = view.position.y + view.size.y - height
  for i = #buttons, 1, -1 do
    local b = buttons[i]
    x = x - b.w
    b.x, b.y, b.h = x, y, height
  end
  return buttons
end

function footer.button_at(view, x, y)
  for _, b in ipairs(footer.buttons(view)) do
    if x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h then return b end
  end
end

-- During a drag, only count cells. Recompute totals when the selection, rows or edits change.
local function selection_summary(view)
  local r1, c1, r2, c2 = view:selection_bounds()
  if not r1 then return end
  local count = (r2 - r1 + 1) * (c2 - c1 + 1)
  if count < 2 then return end
  if view.selection_drag then return string.format("%d cells", count) end
  local cache = view.aggregate_cache
  if cache and cache.rows == view.display_rows and cache.revision == view.edit_revision
      and cache.r1 == r1 and cache.c1 == c1 and cache.r2 == r2 and cache.c2 == c2 then return cache.text end
  local cells = {}
  for row = r1, r2 do
    for column = c1, c2 do cells[#cells + 1] = view:cell_value(row, column) or false end
  end
  local text = aggregate.summary(cells, view.model.missing_label)
  view.aggregate_cache = { rows = view.display_rows, revision = view.edit_revision,
    r1 = r1, c1 = c1, r2 = r2, c2 = c2, text = text }
  return text
end

function footer.summary(view, seconds)
  if not view.model or view.model.column_count == 0 then return end
  local selection = selection_summary(view)
  if selection then return selection, style.text end
  local rows, cache = view:row_count(), view.summary_cache
  if cache and cache.model == view.model and cache.seconds == seconds and cache.rows == rows then
    return cache.text, style.dim
  end
  local total, columns = #view.model.rows, view.model.column_count
  local text = string.format("%s%d %s · %d %s", rows ~= total and string.format("%d of ", rows) or "", total,
    total == 1 and "row" or "rows", columns, columns == 1 and "column" or "columns")
  if seconds then
    text = text .. " · " .. (seconds < 1 and string.format("%d ms", math.floor(seconds * 1000 + 0.5))
      or seconds < 60 and string.format("%.1f s", seconds)
      or string.format("%d min %d s", math.floor(seconds / 60), math.floor(seconds % 60)))
  end
  view.summary_cache = { model = view.model, seconds = seconds, rows = rows, text = text }
  return text, style.dim
end

function footer.draw(view)
  local height = view:footer_height()
  local y = view.position.y + view.size.y - height
  renderer.draw_rect(view.position.x, y, view.size.x, height, style.background2)
  renderer.draw_rect(view.position.x, y, view.size.x, style.divider_size, style.divider)
  local buttons = footer.buttons(view)
  local left = buttons[1] and buttons[1].x or view.position.x + view.size.x
  local text, color = view:footer_summary()
  local pad = common.round(10 * SCALE)
  if text and left > view.position.x + pad * 2 then
    core.push_clip_rect(view.position.x + pad, y, left - view.position.x - pad * 2, height)
    common.draw_text(style.font, color, text:gsub("\n.*", ""), "left", view.position.x + pad, y, 0, height)
    core.pop_clip_rect()
  end
  local hover = surface.get("raised_hover")
  local inset = common.round(3 * SCALE)
  for _, b in ipairs(buttons) do
    local hovered = view.footer_hover == b.id
    if hovered then
      surface.draw(hover, b.x + 1, b.y + inset, b.w - 2, b.h - inset * 2, ui.metrics().small_radius)
    end
    common.draw_text(style.font, b.warn and style.warn or hovered and hover.text or style.text, b.label, "center",
      b.x, b.y, b.w, b.h)
  end
end

return footer
