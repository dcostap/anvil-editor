-- The selection of a Conversation. A drag selects across its messages, as in a Terminal, and scrolls at the edges.
-- Each message is an Editor of its own, so the part in one message is that Editor's own selection.
local core = require "core"
local common = require "core.common"
local Object = require "core.object"

local Selection = Object:extend()

function Selection:new(view)
  self.view = view
  -- The messages with a part of the selection.
  self.texts = {}
end

---Takes the selection away, and Copy goes back to the message box.
function Selection:clear()
  for text in pairs(self.texts) do text:clear_selection() end
  self.texts, self.focus, self.drag = {}, nil, nil
  core.redraw = true
end

---Leaves out a message that no longer shows.
function Selection:forget(text)
  self.texts[text] = nil
  if self.focus == text then self.focus = nil end
  if self.drag and self.drag.text == text then self.drag = nil end
end

function Selection:selected_text()
  local parts = {}
  for _, item in ipairs(self.view.items) do
    local part = item.text and self.texts[item.text] and item.text:get_selected_text()
    if part then parts[#parts + 1] = part end
  end
  return #parts > 0 and table.concat(parts, "\n\n") or nil
end

---What Copy takes: the selection, or all of the message that the user clicked.
function Selection:copy_text() return self:selected_text() or self.focus and self.focus:get_text() or nil end

function Selection:select_message()
  local text = self.focus
  self:clear()
  self.focus, self.texts[text] = text, true
  text.buffer:set_selection(1, 1, math.huge, math.huge)
end

-- The message at a point, and the place in it. The space between two messages belongs to the end of the upper one.
function Selection:point(x, y)
  local view = self.view
  y = common.clamp(y, view.position.y, math.max(view.position.y, view:messages_bottom() - 1))
  local offset, item, top = y - view.position.y + view.scroll.y, nil, nil
  for _, candidate in ipairs(view.items) do
    if candidate.text then
      local text_top = candidate.y + candidate.pad + (candidate.head or 0)
      if item and offset < text_top then break end
      item, top = candidate, text_top
    end
  end
  if not item then return end
  local text = view:place_text(item)
  if offset < top then return text, 1, 1, false end
  if offset >= top + text.text_h then return text, #text.buffer.lines, #text.buffer.lines[#text.buffer.lines], false end
  local line, col = text:resolve_screen_position(x, y)
  return text, line, col, true
end

function Selection:press(button, x, y, clicks)
  self:clear()
  local view = self.view
  local over = view:text_at(x, y)
  local drag = {x = x, y = y, text = over, follow = view:at_end()}
  if over then
    over:press(button, x, y, clicks)
    local start = over.mouse_selecting
    if start then drag.line, drag.col, drag.snap = start[1], start[2], start[3] end
    self.focus = over
  else
    drag.text, drag.line, drag.col = self:point(x, y)
    if not drag.text then return end
    drag.text:start_selection(drag.line, drag.col)
  end
  self.texts[drag.text], self.drag = true, drag
end

local function select(text, snap, line1, col1, line2, col2)
  text.buffer:set_selection(text:mouse_selection(text.buffer, snap, line1, col1, line2, col2))
end

local function extend(self, dx, dy)
  local drag = self.drag
  local anchor = drag.text
  -- A press on a link or another control does not select.
  if not drag.line then return anchor:on_mouse_moved(drag.x, drag.y, dx, dy) end
  local head, line, col, inside = self:point(drag.x, drag.y)
  if not head then return end
  local first, last
  for i, item in ipairs(self.view.items) do
    if item.text == anchor then first = i end
    if item.text == head then last = i end
  end
  if not first then return self:clear() end
  local down = last > first
  local from, to = math.min(first, last), math.max(first, last)
  local selected = {}
  for i = from, to do
    local text = self.view.items[i].text
    if text then
      selected[text] = true
      if anchor == head then
        if inside then text:on_mouse_moved(drag.x, drag.y, dx, dy) else select(text, drag.snap, line, col, drag.line, drag.col) end
      elseif text == anchor then select(text, drag.snap, down and math.huge or 1, down and math.huge or 1, drag.line, drag.col)
      elseif text == head then select(text, drag.snap, line, col, down and 1 or math.huge, down and 1 or math.huge)
      else text.buffer:set_selection(1, 1, math.huge, math.huge) end
    end
  end
  for text in pairs(self.texts) do if not selected[text] then text:clear_selection() end end
  self.texts = selected
  core.redraw = true
end

function Selection:move(x, y, dx, dy)
  self.drag.x, self.drag.y = x, y
  extend(self, dx, dy)
end

---Scrolls while the pointer is above or below the messages. The farther it is, the faster they scroll.
function Selection:scroll()
  local drag, view = self.drag, self.view
  if not drag or not drag.line then return end
  local now, top, bottom = system.get_time(), view.position.y, view:messages_bottom()
  local over = drag.y < top and drag.y - top or drag.y > bottom and drag.y - bottom or 0
  if over ~= 0 then
    local step = (over * 20 + (over > 0 and 100 or -100) * SCALE) * math.min(0.05, now - (drag.time or now))
    local y = common.clamp(view.scroll.y + step, 0, view:max_scroll())
    view.scroll.y, view.scroll.to.y = y, y
    drag.scrolled = true
    core.redraw = true
  end
  drag.time = now
end

---Selects up to the pointer again after the messages moved below it.
function Selection:follow()
  local drag, view = self.drag, self.view
  if not drag or drag.seen_y == view.scroll.y and drag.seen_h == view.content_h then return end
  drag.seen_y, drag.seen_h = view.scroll.y, view.content_h
  extend(self, 0, 0)
end

---Ends the drag. Returns true when the View showed its end before and must follow it again.
function Selection:release(button, x, y)
  local drag = self.drag
  self.drag = nil
  drag.text:on_mouse_released(button, x, y)
  if not self.focus and not self:selected_text() then self:clear() end
  return drag.follow and not drag.scrolled
end

return Selection
