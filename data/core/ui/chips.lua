local common = require "core.common"
local core = require "core"
local style = require "core.style"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local Control = require "core.ui.control"

-- A row of small round choices, such as the days of a week or a set of colors. Each option has an `id` and a `label`,
-- or a `color` that fills its circle. A click or Enter flips one option. Left and Right move between them.
-- `on_change(id, on)` returns false to refuse the change. The owner sets the state with `is_on(id)`, so a set of colors
-- can keep one choice and a set of days can keep many.
local Chips = Control:extend()

Chips.focusable = true
Chips.cursor = "hand"

---@param options { options: { id: any, label: string?, color: table?, tooltip: string? }[], is_on: fun(id: any): boolean, on_change: fun(id: any, on: boolean): boolean? }
function Chips:new(options)
  Chips.super.new(self, options)
  self.options, self.is_on, self.on_change = options.options, options.is_on, options.on_change
  self.current = 1
end

local function size() return math.floor(28 * SCALE + 0.5) end
local function gap() return math.floor(6 * SCALE + 0.5) end

function Chips:measure()
  return #self.options * (size() + gap()) - gap(), size()
end

function Chips:index_at(x, y)
  local index = math.floor((x - self.x) / (size() + gap())) + 1
  return self:contains(x, y) and self.options[index] and index or nil
end

function Chips:toggle(index)
  local option = self.enabled and self.options[index]
  if not option then return false end
  self.current = index
  core.redraw = true
  return self.on_change(option.id, not self.is_on(option.id)) ~= false
end

function Chips:activate() self:toggle(self.current); return true end

function Chips:perform(name)
  local step = name == "move_to_previous_char" and -1 or name == "move_to_next_char" and 1
  if not step then return false end
  self.current = common.clamp(self.current + step, 1, #self.options)
  core.redraw = true
  return true
end

function Chips:on_mouse_moved(x, y)
  local index = self:index_at(x, y)
  if index ~= self.over then self.over, core.redraw = index, true end
  return true
end

function Chips:on_mouse_released(x, y)
  local index = self.pressed and self:index_at(x, y)
  if index then self:toggle(index) end
  return true
end

function Chips:get_tooltip()
  local option = self.options[self.over]
  return option and option.tooltip or self.tooltip
end

function Chips:draw(focused)
  local d, step = size(), size() + gap()
  local font = ui.role_font("description")
  local pushed = ui.push_look(self.x, self.y, self.w, self.h, 1, self.enabled and 1 or ui.DISABLED_OPACITY)
  for index, option in ipairs(self.options) do
    local x, y, on = self.x + (index - 1) * step, self.y, self.is_on(option.id)
    local hovered = self.hovered and self.over == index
    if focused and index == self.current then ui.draw_ring(x, y, d, d, d / 2) end
    if option.color then
      local inset = math.floor((on and 4 or hovered and 5 or 6) * SCALE + 0.5)
      if on then
        surface.draw("well", x, y, d, d, d / 2, option.color)
      end
      renderer.draw_rounded_rect(x + inset, y + inset, d - 2 * inset, d - 2 * inset, d / 2 - inset, option.color)
    else
      surface.draw_faded(on and "lit" or "well", on and "lit_hover" or "well_hover", hovered and 1 or 0, x, y, d, d, d / 2)
      common.draw_text(font, on and surface.get("lit").text or style.dialog_text_muted, option.label, "center", x, y, d, d)
    end
  end
  ui.pop_look(pushed)
end

return Chips
