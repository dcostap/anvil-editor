-- Message text: a read-only Editor with the Live Preview of Markdown. A message shows, selects and copies as a note
-- does, with its lists, tables, links and highlighted code. Its owner places it, sends it input and draws it.
local core = require "core"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local linewrapping = require "core.linewrapping"
local live = require "core.markdown.live_render"
local model = require "core.markdown.model"
local style = require "core.style"
local syntax = require "core.syntax"
local TextView = require "core.textview"

local MessageText = Editor:extend()

function MessageText:__tostring() return "MessageText" end

---`on_change` marks the owner for layout when the measured rows change.
function MessageText:new(text, on_change)
  -- The text has no file, so it has no path for links to resolve against.
  local buffer = Buffer()
  buffer:set_syntax(syntax.get("message.md"), "message-text")
  buffer:insert(1, 1, text)
  self.message_source = text
  buffer:clear_undo_redo()
  buffer:clean()
  buffer.read_only = true
  -- The text belongs to no tab, so it skips the Editor's Buffer registry.
  TextView.new(self, buffer)
  self:become_selection_mirror_owner()
  self.scrollable = false
  self.hide_scrollbars = true
  self.show_current_line_highlight = false
  self.wrap_continuation_flush = true
  self:set_wrapping_enabled(true)
  live.attach(self)
  self.on_height_change = on_change
end

---Changes the text. Text that only grew, such as a live answer, keeps the parse and the wrap of what it had.
function MessageText:set_text(text)
  local buffer, old = self.buffer, self.message_source
  if text == old then return end
  self.message_source = text
  buffer.read_only = false
  if text:sub(1, #old) == old then
    local line = #buffer.lines
    buffer:insert(line, #buffer.lines[line], text:sub(#old + 1))
  else
    buffer:remove(1, 1, math.huge, math.huge)
    buffer:insert(1, 1, text)
  end
  buffer:clear_undo_redo()
  buffer:clean()
  buffer.read_only = true
  self:invalidate_height()
end

function MessageText:invalidate_height()
  if self.measured then
    self.measured = nil
    self.on_height_change()
  end
end

-- Markdown can publish the wrapped rows after the parse, or after a resize.
function MessageText:clear_composed_visual_row_cache()
  TextView.clear_composed_visual_row_cache(self)
  self:invalidate_height()
end

function MessageText:invalidate_visual_metrics(...)
  TextView.invalidate_visual_metrics(self, ...)
  self:invalidate_height()
end

-- The text is read-only, so a selection shows no Markdown syntax.
function MessageText:get_line_render_selection_state() return { selections = {}, last_selection = 1 } end
function MessageText:get_gutter_width() return 0, 0 end
function MessageText:draw_line_gutter() return self:get_line_height() end
function MessageText:draw_line_highlight() end
function MessageText:draw_scrollbar() end
function MessageText:draw_background() end
function MessageText:draw_content_left_edge() end
function MessageText:draw_soft_wrap_continuation_indicators() end
function MessageText:compute_wrap_width() return math.max(1, self.size.x) end
-- An Editor also records Navigation History. This text is not in a Pane.
function MessageText:update() TextView.update(self) end

---Wraps the text to `width` and returns its height. The height stays until the width, the font or the parse
---changes.
function MessageText:measure(width)
  local key = self.measured
  local font = self:get_font()
  if key and key.width == width and key.font == font and key.size == font:get_size() then return key.height end
  self.size.x = width
  self:update_wrap_cache()
  local bottom = self:get_visual_row_y_offset(self:get_scrollable_line_count() + 1)
  local height = math.max(self:get_line_height(), bottom - self:get_visual_row_y_offset(1))
  self.measured = { width = width, font = font, size = font:get_size(), height = height }
  return height
end

---True when no parse or wrap of the text still runs in the background.
function MessageText:is_settled()
  local semantic = model.peek(self.buffer)
  return not (semantic and semantic.status == "pending") and not self.__async_wrap_reconstruction
end

---Goes on with a wrap that runs in the background, up to `deadline`.
function MessageText:settle_wrap(deadline)
  self:update_wrap_cache()
  linewrapping.complete_async_reconstruction(self, deadline)
end

---Finishes the parse and the wrap that otherwise run in the background, up to `deadline`, so that a text about to show
---does not first show its Markdown source. A new height goes to `on_change`.
function MessageText:settle(deadline)
  local semantic = model.peek(self.buffer)
  if semantic and semantic.status == "pending" then
    semantic:settle(math.max(1, (deadline - system.get_time()) * 1000), true)
  end
  self:settle_wrap(deadline)
end

---Places the text with its first row at (`x`, `top`), wrapped to `width`. Returns its height.
function MessageText:place(x, top, width)
  local height = self:measure(width)
  -- A Text View draws its first row one padding below its top.
  self.position.x, self.position.y = x, top - style.padding.y
  self.size.y = height + 2 * style.padding.y
  self.scroll.x, self.scroll.y, self.scroll.to.x, self.scroll.to.y = 0, 0, 0, 0
  self.text_h = height
  return height
end

-- Draws only the text of the rows that show. The full frame of a Text View, with its caret, overlays and line
-- packets, costs more than a thread can spend on each message.
function MessageText:draw()
  core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
  local x = self:get_content_offset() + self:get_gutter_width()
  local drawn = {}
  for entry in self:iter_visible_visual_rows() do
    if not drawn[entry.line] then
      drawn[entry.line] = true
      local _, y = self:get_line_screen_position(entry.line)
      self:draw_line_body_in_region(entry.line, x, y)
    end
  end
  core.pop_clip_rect()
end

function MessageText:contains(x, y)
  local top = self.position.y + style.padding.y
  return x >= self.position.x and x < self.position.x + self.size.x and y >= top and y < top + (self.text_h or 0)
end

function MessageText:get_text()
  return self.buffer:get_text(1, 1, math.huge, math.huge)
end

---The selected text, or nil when nothing is selected.
function MessageText:get_selected_text()
  local line1, col1, line2, col2 = self.buffer:get_selection(true)
  if line1 == line2 and col1 == col2 then return nil end
  return self.buffer:get_text(line1, col1, line2, col2)
end

---Starts a selection at (line, col). The next moves of the pointer extend it.
function MessageText:start_selection(line, col, snap)
  self.buffer:set_selection(self:mouse_selection(self.buffer, snap, line, col, line, col))
  self:begin_line_render_interaction("mouse-selection")
  self.mouse_selecting = { line, col, snap }
end

---Starts a selection from a press at (x, y).
function MessageText:press(button, x, y, clicks)
  if self:on_mouse_pressed(button, x, y, clicks) then return end
  -- Normal Editors start selection through the keymap. This embedded Editor has no keymap focus.
  local line, col = self:resolve_screen_position(x, y)
  self:start_selection(line, col, clicks == 2 and "word" or clicks == 3 and "lines" or nil)
end

function MessageText:clear_selection()
  local line, col = self.buffer:get_selection()
  self.buffer:set_selection(line, col)
end

function MessageText:on_close()
  live.detach(self)
  TextView.on_close(self)
  self.buffer:on_close()
end

return MessageText
