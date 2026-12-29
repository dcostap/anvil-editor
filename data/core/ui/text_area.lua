local core = require "core"
local keymap = require "core.keymap"
local style = require "core.style"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local Control = require "core.ui.control"
local LineInput = require "core.line_input"

local function continuation(text, pos)
  local byte = text:byte(pos + 1)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

-- The end of the line that starts at `first` and must end by `stop`: after the last space that fits, or inside a
-- word that is wider than the line. A line has at least one character, and a cut never splits a UTF-8 sequence.
local function fit(font, text, first, stop, width)
  if font:get_width(text:sub(first + 1, stop)) <= width then return stop end
  local low, high = first + 1, stop
  while continuation(text, low) and low < stop do low = low + 1 end
  while low < high do
    local mid = math.floor((low + high + 1) / 2)
    while mid > low and continuation(text, mid) do mid = mid - 1 end
    if mid == low then
      -- The middle was inside the next character, so try the end of that one.
      mid = low + 1
      while continuation(text, mid) do mid = mid + 1 end
      if mid > high then break end
    end
    if font:get_width(text:sub(first + 1, mid)) <= width then low = mid else high = mid - 1 end
  end
  -- Spaces after the last word that fits stay on its line.
  if text:byte(low + 1) == 32 then
    while low < stop and text:byte(low + 1) == 32 do low = low + 1 end
    return low
  end
  for pos = low, first + 1, -1 do
    if text:byte(pos) == 32 then return pos end
  end
  return low
end

-- Breaks `text` into lines that fit `width`. Each line is {first, last}: byte offsets, without the line break.
local function break_lines(font, text, width)
  local lines, pos = {}, 0
  while true do
    local stop = (text:find("\n", pos + 1, true) or #text + 1) - 1
    local first = pos
    repeat
      local last = fit(font, text, first, stop, width)
      lines[#lines + 1] = {first, last}
      first = last
    until first >= stop
    if stop >= #text then return lines end
    pos = stop + 1
  end
end

-- A text field with lines that wrap. It grows with its text, then scrolls. Its owner decides what Enter does.
local TextArea = Control:extend()

TextArea.focusable = true
TextArea.takes_text = true
TextArea.cursor = "ibeam"
TextArea.break_lines = break_lines

---@param options { text: string?, placeholder: string?, min_lines: integer?, max_lines: integer?, on_submit: (fun(text: string): boolean?, string?)?, enabled: boolean? }
function TextArea:new(options)
  TextArea.super.new(self, options)
  self.input = LineInput(options.text or "", true)
  self.accepted = self.input.text
  self.placeholder, self.on_submit = options.placeholder, options.on_submit
  self.min_lines, self.max_lines = options.min_lines or 1, options.max_lines or 8
  self.scroll = 0
  -- Room on the right for a button.
  self.trail = 0
end

function TextArea:get_text() return self.input.text end

function TextArea:set_text(text)
  self.input:set_text(text or "")
  self.accepted = self.input.text
  self.error, self.goal_x = nil, nil
  core.redraw = true
end

function TextArea:set_error(message)
  self.error = message
  core.redraw = true
end

function TextArea:changed()
  self.error, self.goal_x = nil, nil
  core.redraw = true
end

function TextArea:on_text(text)
  self.scrolled = false
  self.input:insert(text)
  self:changed()
  return true
end

local function pad_x() return ui.metrics().pad_x end
local function pad_y() return math.floor((ui.metrics().field_h - ui.font():get_height()) / 2) end

-- The box's lines for its width. The text, the width and the font size key the cache.
function TextArea:lines()
  local font, width = ui.font(), math.max(1, self.w - pad_x() - math.max(pad_x(), self.trail))
  local cache = self.cache
  if not cache or cache.text ~= self.input.text or cache.width ~= width or cache.size ~= font:get_size() then
    cache = {text = self.input.text, width = width, size = font:get_size(),
      lines = break_lines(font, self.input.text, width)}
    self.cache = cache
  end
  return cache.lines
end

-- The height for `width`: as many lines as the text needs, from `min_lines` to `max_lines`.
function TextArea:height_for(width)
  self.w = width
  local count = math.max(self.min_lines, math.min(self.max_lines, #self:lines()))
  return count * ui.font():get_height() + 2 * pad_y()
end

function TextArea:measure(w)
  return math.floor(240 * SCALE + 0.5), w and self:height_for(w) or ui.metrics().field_h
end

-- The line of the offset `pos`. At a wrap, the offset belongs to the next line.
function TextArea:line_of(pos)
  local lines = self:lines()
  for i = #lines, 1, -1 do
    if lines[i][1] <= pos then return i, lines[i] end
  end
  return 1, lines[1]
end

function TextArea:offset_at(x, y)
  local lines, font = self:lines(), ui.font()
  local row = math.floor((y - self.y - pad_y() + self.scroll) / font:get_height()) + 1
  local line = lines[math.max(1, math.min(#lines, row))]
  return self.input:offset_at(font, x - self.x - pad_x(), line[1], line[2])
end

-- Moves the caret one line up or down at the same x, as an Editor does.
function TextArea:move_line(delta, select)
  local font, text = ui.font(), self.input.text
  local i, line = self:line_of(self.input.caret)
  local goal = self.goal_x or font:get_width(text:sub(line[1] + 1, self.input.caret))
  local lines = self:lines()
  local target = lines[i + delta]
  local pos = not target and (delta < 0 and 0 or #text) or self.input:offset_at(font, goal, target[1], target[2])
  self.input:set_caret(pos, select)
  self.goal_x = goal
  core.redraw = true
end

---Performs an editor line command, without its "core:" prefix. Returns false for a command that the box does
---not have.
function TextArea:perform(name)
  self.scrolled = false
  local kind, direction = name:match("^(%a+)_to_(%a+)_line$")
  if (kind == "move" or kind == "select") and (direction == "previous" or direction == "next") then
    self:move_line(direction == "previous" and -1 or 1, kind == "select")
    return true
  end
  local before = self.input.text
  if not self.input:perform(name) then return false end
  if self.input.text ~= before then self:changed() else self.goal_x = nil end
  core.redraw = true
  return true
end

function TextArea:on_mouse_pressed(x, y, clicks)
  local pos = self:offset_at(x, y)
  self.goal_x, self.scrolled, clicks = nil, false, clicks or 1
  if clicks >= 3 then
    self.input:perform("select_all")
  elseif clicks == 2 then
    self.input:set_caret(pos)
    self.input:perform("move_to_next_word_end")
    local last = self.input.caret
    self.input:perform("move_to_previous_word_start")
    self.input.anchor, self.input.caret = self.input.caret, last
  else
    self.input:set_caret(pos, keymap.modkeys.shift)
    self.selecting = true
  end
  core.redraw = true
  return true
end

function TextArea:on_mouse_moved(x, y)
  if not self.selecting then return false end
  self.input:set_caret(self:offset_at(x, y), true)
  core.redraw = true
  return true
end

function TextArea:on_mouse_released() self.selecting = false end

-- Scrolls the box's text by `lines`. Returns false when the text fits.
function TextArea:scroll_lines(lines)
  local font_h = ui.font():get_height()
  local max = math.max(0, #self:lines() * font_h - (self.h - 2 * pad_y()))
  if max == 0 then return false end
  self.scroll = math.max(0, math.min(max, self.scroll - lines * font_h))
  self.scrolled = true
  core.redraw = true
  return true
end

function TextArea:draw(focused)
  local m, font = ui.metrics(), ui.font()
  local x, y, w, h = self.x, self.y, self.w, self.h
  local font_h = font:get_height()
  surface.draw("well", x, y, w, h, m.control_radius, self.error and style.dialog_danger or focused and style.dialog_focus_ring or nil)
  local input, lines, text = self.input, self:lines(), self.input.text
  local caret_line = self:line_of(input.caret)
  local view_h = h - 2 * pad_y()
  -- The text scrolls as little as it can to keep the caret in view, unless the wheel moved it.
  local max = math.max(0, #lines * font_h - view_h)
  if focused and not self.selecting and not self.scrolled then
    local caret_y = (caret_line - 1) * font_h
    self.scroll = math.max(caret_y + font_h - view_h, math.min(self.scroll, caret_y))
  end
  self.scroll = math.max(0, math.min(max, self.scroll))
  local tx, ty = x + pad_x(), y + pad_y() - self.scroll
  core.push_clip_rect(x + m.border, y + pad_y(), w - 2 * m.border, view_h)
  if text == "" and self.placeholder then
    renderer.draw_text(font, self.placeholder, tx, ty, style.dialog_placeholder)
  end
  local first, last = input:selection()
  for i, line in ipairs(lines) do
    local ly = ty + (i - 1) * font_h
    if ly + font_h > y and ly < y + h then
      if focused and first ~= last and first <= line[2] and last >= line[1] then
        local from, to = math.max(first, line[1]), math.min(last, line[2])
        local left = font:get_width(text:sub(line[1] + 1, from))
        local width = font:get_width(text:sub(from + 1, to))
        -- A selected line break shows as a space at the line's end.
        if last > line[2] and text:byte(line[2] + 1) == 10 then width = width + font:get_width(" ") end
        renderer.draw_rect(tx + left, ly, width, font_h, style.selection)
      end
      renderer.draw_text(font, text:sub(line[1] + 1, line[2]), tx, ly, style.dialog_text)
    end
  end
  if focused then
    local line = lines[caret_line]
    local caret_x = font:get_width(text:sub(line[1] + 1, input.caret))
    renderer.draw_rect(tx + caret_x, ty + (caret_line - 1) * font_h, math.max(1, math.floor(1.5 * SCALE)), font_h,
      style.dialog_text_strong)
  end
  core.pop_clip_rect()
end

---Offers the text to `on_submit`, as a Text Field does. Returns true when it was accepted.
function TextArea:submit()
  local text = self.input.text
  if text == self.accepted then self.error = nil; return true end
  local ok, message = true, nil
  if self.on_submit then ok, message = self.on_submit(text) end
  core.redraw = true
  if ok == false then self.error = message; return false end
  self.accepted, self.error = text, nil
  return true
end

-- Enter starts a new line in a Dialog. The text goes in when the focus leaves, also with Escape, because a long text
-- is hard to write again.
function TextArea:activate() return self:on_text("\n") end
function TextArea:on_blur()
  if not self:submit() then self.input:set_text(self.accepted) end
  self.input:set_caret(#self.input.text)
end
function TextArea:on_mouse_wheel(dy) return self:scroll_lines(dy) end

return TextArea
