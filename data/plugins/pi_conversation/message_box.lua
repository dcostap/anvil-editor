-- The editable form of a message: the same Live Preview of Markdown as `MessageText`, with all of Anvil's text editing.
-- The box below the conversation is one, and so is a message that the user edits in its place. So a text keeps its
-- look when it goes from the box into the conversation.
local core = require "core"
local config = require "core.config"
local file_context = require "core.file_context"
local MessageText = require "core.markdown.message_text"
local style = require "core.style"
local TextView = require "core.textview"

local MessageBox = MessageText:extend()

function MessageBox:__tostring() return "MessageBox" end

-- A message starts no completion popup, because Enter sends it.
MessageBox.completion_disabled = true

---`options` has:
---  conversation  the Conversation that owns the box
---  on_change()   follows each change of the text
---  on_height()   follows a change of the measured rows
function MessageBox:new(text, options)
  MessageBox.super.new(self, text, options.on_height)
  self.in_conversation = options.conversation
  self.buffer.read_only = false
  self.scrollable = true
  -- The text belongs to no file. Find, the file commands and the vault's own paste do not apply.
  file_context.exclude_content_view(self)
  self.local_find_disabled = true
  self:remove_clipboard_paste_provider("markdown-live")
  self:remove_file_drop_provider("markdown-live")
  self:add_clipboard_paste_provider("conversation", {on_clipboard_paste = function()
    local clipboard = system.get_clipboard()
    return (not clipboard or clipboard == "") and self.in_conversation:paste_image(self)
  end})
  local buffer, changed = self.buffer, self.buffer.on_text_change
  function buffer.on_text_change(...)
    changed(...)
    options.on_change()
  end
end

---Replaces the text, with the caret at its end. Undo brings the old text back.
function MessageBox:set_text(text)
  -- An answer of Pi or a dropped file can change a box without the focus.
  self:with_selection_state(function()
    if text ~= self:get_text() then
      self.buffer:set_selection(1, 1, math.huge, math.huge)
      self.buffer:text_input(text)
    end
    self.buffer:set_selection(math.huge, math.huge)
  end)
  core.redraw = true
end

---Types `text` at each caret. `back` bytes before a single caret go first.
function MessageBox:insert(text, back)
  self:with_selection_state(function()
    if back and back > 0 then
      local line, col = self.buffer:get_selection()
      self.buffer:set_selection(line, col - back, line, col)
    end
    self.buffer:text_input(text)
  end)
end

-- Saving has no meaning here.
function MessageBox:can_edit(reason, ...)
  if reason == "save" or reason == "save as" then return false end
  return MessageBox.super.can_edit(self, reason, ...)
end

function MessageBox:is_blank()
  for _, line in ipairs(self.buffer.lines) do if line:find("%S") then return false end end
  return true
end

function MessageBox:on_close()
  self.closed = true
  MessageBox.super.on_close(self)
end

-- The caret of this box, also without the focus.
function MessageBox:caret()
  local line, col = table.unpack(self:get_selection_state().selections)
  return line, col
end
function MessageBox:set_caret(line, col)
  self:with_selection_state(function() self.buffer:set_selection(line, col) end)
end

---True with several carets or a selection, which Escape reduces to one caret.
function MessageBox:has_selection()
  local list = self:get_selection_state().selections
  return #list > 4 or list[1] ~= list[3] or list[2] ~= list[4]
end

function MessageBox:caret_at_end()
  local line, col = self:caret()
  return not self:has_selection() and line == #self.buffer.lines and col == #self.buffer.lines[line]
end

-- The top of the row of the caret, or of the place (`line`, `col`), on the screen.
function MessageBox:row_top(line, col)
  if not line then line, col = self:caret() end
  local x, y = self:get_line_screen_position(line, col)
  return y, x
end

function MessageBox:caret_on_first_row() return self:row_top() <= self:row_top(1, 1) + 1 end
function MessageBox:caret_on_last_row()
  local line = #self.buffer.lines
  return self:row_top() >= self:row_top(line, #self.buffer.lines[line]) - 1
end

-- The Conversation takes the moves that leave the text, and those that choose from its list.
function MessageBox:handle_selection_command(name)
  return self.in_conversation:on_move(self, name)
end

MessageBox.get_line_render_selection_state = TextView.get_line_render_selection_state

---Places the text as `MessageText` does. Text that is taller than `max_h` scrolls.
function MessageBox:place(x, top, width, max_h)
  local height = self:measure(width)
  self.position.x, self.position.y = x, top - style.padding.y
  self.text_h = math.min(height, max_h or height)
  self.size.y = self.text_h + 2 * style.padding.y
  return self.text_h
end

function MessageBox:get_scrollable_size() return self:measure(self.size.x) + 2 * style.padding.y end

-- A text that fits its box does not scroll. The Conversation scrolls a message that the user edits, and gives its `height`.
function MessageBox:get_visible_scroll_context_lines(height)
  if not height and self:get_scrollable_size() <= self.size.y + 1 then return 0 end
  return MessageBox.super.get_visible_scroll_context_lines(self, height)
end

---Scrolls the text. Returns false when all of it shows.
function MessageBox:scroll_lines(lines)
  if self:get_scrollable_size() <= self.size.y + 1 then return false end
  self.scroll.to.y = self.scroll.to.y - lines * config.mouse_wheel_scroll
  core.redraw = true
  return true
end

function MessageBox:draw_overlay()
  if core.active_view == self then MessageBox.super.draw_overlay(self) end
end
function MessageBox:draw() TextView.draw(self) end

return MessageBox
