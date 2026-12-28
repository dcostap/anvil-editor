local core = require "core"
local common = require "core.common"
local style = require "core.style"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local Control = require "core.ui.control"
local Segmented = require "core.ui.segmented"

-- A time of day, as the `value` in minutes after midnight. The dial sets the hour, with a click or a drag: its outer
-- ring has 1 to 12, and its inner ring has 13 to 00. The buttons set the quarter. Typed digits go into the large time,
-- which takes each minute: "930" and "9:30" both give 09:30. Up and Down step its marked part.
-- `on_change(value)` gets a time from the pointer at once, and a typed one on Enter or a focus change, as in a Text
-- Field. It returns false to refuse the time. Escape puts back the last accepted time.
local TimePicker = Control:extend()

TimePicker.focusable = true
TimePicker.takes_text = true
TimePicker.cursor = "hand"

local STEP = 15
local TURN = 2 * math.pi
-- Lua 5.4 gives `math.atan` both arguments and has no `atan2`.
local atan2 = math.atan2 or math.atan

---@param options { value: integer, on_change: (fun(value: integer): boolean?)?, enabled: boolean? }
function TimePicker:new(options)
  TimePicker.super.new(self, options)
  self.on_change = options.on_change
  self.value = options.value or 0
  self.accepted = self.value
  self.part, self.typed = "hour", ""
  local quarters = {}
  for minute = 0, 59, STEP do quarters[#quarters + 1] = {value = minute, label = string.format(":%02d", minute)} end
  self.quarters = Segmented {options = quarters, value = self.value % 60,
    on_change = function(minute) self:set_part("minute", minute); return self:submit() end}
end

---Replace the time without `on_change`. The same accepted time keeps an edit that is not finished.
function TimePicker:set_value(value)
  if value == self.accepted then return end
  self.value, self.accepted, self.typed = value, value, ""
  self.quarters:set_value(value % 60)
  core.redraw = true
end

function TimePicker:set_part(part, number)
  if part == "hour" then self.value = number * 60 + self.value % 60
  else self.value = self.value - self.value % 60 + number end
  self.quarters:set_value(self.value % 60)
  core.redraw = true
end

---Offer the time to `on_change`. Returns true when it was accepted.
function TimePicker:submit()
  -- The next typed digits are a new time.
  self.part, self.typed = "hour", ""
  if self.value == self.accepted then return true end
  if self.on_change and self.on_change(self.value) == false then
    self.value = self.accepted
    self.quarters:set_value(self.value % 60)
    return false
  end
  self.accepted = self.value
  return true
end

------------------------------------------------------------------------------------------------------------------
-- Keys

function TimePicker:type_digit(digit)
  local typed = tonumber(self.typed .. digit)
  if self.part == "hour" then
    if typed > 23 then
      -- "2" and then "5" is 02:5x.
      self.part, self.typed = "minute", ""
      return self:type_digit(digit)
    end
    self:set_part("hour", typed)
    if self.typed ~= "" or typed > 2 then self.part, self.typed = "minute", "" else self.typed = digit end
  else
    self:set_part("minute", typed)
    self.typed = self.typed == "" and typed <= 5 and digit or ""
  end
end

function TimePicker:on_text(text)
  if not self.enabled then return false end
  for char in text:gmatch(".") do
    if char:match("%d") then self:type_digit(char)
    -- A separator ends the hour. After "09" the hour already ended.
    elseif char:match("[:%.]") and self.part == "hour" then self.part, self.typed = "minute", "" end
  end
  core.redraw = true
  return true
end

function TimePicker:step(delta)
  self.typed = ""
  if self.part == "hour" then return self:set_part("hour", (math.floor(self.value / 60) + delta) % 24) end
  local minute = self.value % 60
  local quarter = delta > 0 and math.floor(minute / STEP) or math.ceil(minute / STEP)
  self:set_part("minute", (quarter + delta) * STEP % 60)
end

function TimePicker:perform(name)
  if not self.enabled then return false end
  if name == "move_to_previous_line" then self:step(1)
  elseif name == "move_to_next_line" then self:step(-1)
  elseif name == "move_to_previous_char" then self.part, self.typed = "hour", ""
  elseif name == "move_to_next_char" then self.part, self.typed = "minute", ""
  elseif name == "backspace" or name == "delete" then
    self:set_part(self.part, 0)
    self.typed = ""
    if name == "backspace" then self.part = "hour" end
  else return false end
  core.redraw = true
  return true
end

function TimePicker:activate() self:submit(); return true end

function TimePicker:cancel()
  if self.value == self.accepted then return false end
  self.value, self.part, self.typed = self.accepted, "hour", ""
  self.quarters:set_value(self.value % 60)
  core.redraw = true
  return true
end

function TimePicker:on_focus() self.part, self.typed = "hour", "" end
function TimePicker:on_blur() self:submit() end

------------------------------------------------------------------------------------------------------------------
-- Layout and pointer

local function px(value) return math.floor(value * SCALE + 0.5) end
local function dial_size() return px(168) end
local function digits_font()
  local font = ui.font()
  return style.get_scaled_font(font, math.floor(font:get_size() * 2.4 + 0.5))
end

function TimePicker:measure() return dial_size() + px(24) + px(200), dial_size() end

function TimePicker:set_rect(x, y, w, h)
  TimePicker.super.set_rect(self, x, y, w, h)
  local d = dial_size()
  self.dial_r, self.dial_x, self.dial_y = d / 2, x + w - d / 2, y + h / 2
  local left = w - d - px(24)
  local colon = px(18)
  local quarters_h = ui.metrics().control_h
  local digits_h = digits_font():get_height() + px(12)
  local top = math.floor(y + (h - digits_h - px(12) - quarters_h) / 2)
  self.digits_y, self.digits_w, self.digits_h = top, math.floor((left - colon) / 2), digits_h
  self.minute_x = x + self.digits_w + colon
  self.quarters:set_rect(x, top + digits_h + px(12), left, quarters_h)
end

-- The distance of a ring's numbers from the center of the dial.
local function ring_radius(self, inner) return self.dial_r - px(inner and 43 or 17) end

local function hour_position(self, hour)
  local inner = hour == 0 or hour > 12
  return hour % 12 / 12 * TURN, ring_radius(self, inner), inner
end

---The center of an hour's number on the dial.
function TimePicker:hour_point(hour)
  local angle, radius = hour_position(self, hour)
  return self.dial_x + math.sin(angle) * radius, self.dial_y - math.cos(angle) * radius
end

---The hour of the dial under a point. A drag can leave the dial, so only the direction counts outside it.
function TimePicker:hour_at(x, y)
  local dx, dy = x - self.dial_x, y - self.dial_y
  local distance = math.sqrt(dx * dx + dy * dy)
  if distance < px(10) then return nil end
  local index = math.floor(atan2(dx, -dy) / TURN * 12 + 0.5) % 12
  if distance < (ring_radius(self, false) + ring_radius(self, true)) / 2 then return index == 0 and 0 or index + 12 end
  return index == 0 and 12 or index
end

local function on_dial(self, x, y)
  local dx, dy = x - self.dial_x, y - self.dial_y
  return dx * dx + dy * dy <= self.dial_r * self.dial_r
end

function TimePicker:on_mouse_pressed(x, y)
  if not self.enabled then return false end
  self.typed = ""
  if on_dial(self, x, y) then
    self.dragging, self.part = true, "hour"
    self:on_mouse_moved(x, y)
  elseif self.quarters:contains(x, y) then
    self.quarters:on_mouse_pressed(x, y)
  elseif y >= self.digits_y and y < self.digits_y + self.digits_h and x < self.minute_x + self.digits_w then
    self.part = x < self.minute_x and "hour" or "minute"
  end
  core.redraw = true
  return true
end

function TimePicker:on_mouse_moved(x, y)
  self.quarters:on_mouse_moved(x, y)
  self.quarters.hovered = not self.dragging and self.quarters:contains(x, y)
  local over = (self.dragging or on_dial(self, x, y)) and self:hour_at(x, y) or nil
  if over ~= self.over_hour then self.over_hour, core.redraw = over, true end
  if self.dragging and over then self:set_part("hour", over) end
  return true
end

function TimePicker:on_mouse_released()
  if self.dragging then
    self.dragging = false
    self:submit()
  end
  return true
end

------------------------------------------------------------------------------------------------------------------
-- Drawing

local function draw_digits(self, focused)
  local font, r = digits_font(), ui.metrics().control_radius
  local y, w, h = self.digits_y, self.digits_w, self.digits_h
  for _, part in ipairs {"hour", "minute"} do
    local x = part == "hour" and self.x or self.minute_x
    local number = part == "hour" and math.floor(self.value / 60) or self.value % 60
    -- The rim shows where typed digits go, as in a Text Field.
    surface.draw("well", x, y, w, h, r, focused and self.part == part and style.dialog_focus_ring or nil)
    common.draw_text(font, style.dialog_text_strong, string.format("%02d", number), "center", x, y, w, h)
  end
  local colon_x = self.x + w
  common.draw_text(font, style.dialog_text_muted, ":", "center", colon_x, y, self.minute_x - colon_x, h)
end

local function draw_dial(self)
  local cx, cy, r, d = self.dial_x, self.dial_y, self.dial_r, 2 * self.dial_r
  surface.draw("well", cx - r, cy - r, d, d, r)
  local hour, lit = math.floor(self.value / 60), surface.get("lit")
  local angle, radius = hour_position(self, hour)
  -- The hand takes the short way round.
  if self.hand_angle then angle = angle + TURN * math.floor((self.hand_angle - angle) / TURN + 0.5) end
  angle = ui.approach(self, "hand_angle", angle, 28)
  radius = ui.approach(self, "hand_radius", radius, 28)
  local sin, cos, half = math.sin(angle), math.cos(angle), math.max(0.75, SCALE)
  local kx, ky, knob = cx + sin * radius, cy - cos * radius, px(13)
  local function hand(from, to)
    local ax, ay, bx, by = cx + sin * from, cy - cos * from, cx + sin * to, cy - cos * to
    renderer.draw_poly({{ax - cos * half, ay - sin * half}, {bx - cos * half, by - sin * half},
      {bx + cos * half, by + sin * half}, {ax + cos * half, ay + sin * half}}, lit.fill)
  end
  -- A hand to the outer ring leaves a gap for the inner number that it passes.
  local inner_radius, gap = ring_radius(self, true), px(10)
  if radius > inner_radius + gap then
    hand(0, inner_radius - gap)
    hand(inner_radius + gap, radius)
  else
    hand(0, radius)
  end
  local hub = px(3)
  renderer.draw_rounded_rect(cx - hub, cy - hub, 2 * hub, 2 * hub, hub, lit.fill)
  local over = self.hovered and not self.dragging and self.over_hour
  if over and over ~= hour then
    local ox, oy = self:hour_point(over)
    surface.draw("ghost_hover", ox - knob, oy - knob, 2 * knob, 2 * knob, knob)
  end
  renderer.draw_rounded_rect(kx - knob, ky - knob, 2 * knob, 2 * knob, knob, lit.fill)
  for number = 0, 23 do
    local _, _, inner = hour_position(self, number)
    local x, y = self:hour_point(number)
    local color = number == hour and lit.text or number == over and style.dialog_text_strong
      or inner and style.dialog_text_muted or style.dialog_text
    common.draw_text(ui.role_font(inner and "meta" or "description"), color, inner and string.format("%02d", number)
      or tostring(number), "center", x - knob, y - knob, 2 * knob, 2 * knob)
  end
end

function TimePicker:draw(focused)
  local pushed = ui.push_look(self.x, self.y, self.w, self.h, 1, self.enabled and 1 or ui.DISABLED_OPACITY)
  self.quarters.hovered = self.quarters.hovered and self.hovered
  draw_digits(self, focused)
  self.quarters:draw(false)
  draw_dial(self)
  ui.pop_look(pushed)
end

return TimePicker
