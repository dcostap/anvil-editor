-- The Dialog that names a Tab Group and sets its color, Wakeup and prompt. Each change applies at once.
local core = require "core"
local style = require "core.style"
local tab_groups = require "core.tab_groups"
local wakeup = require "core.wakeup"
local Dialog = require("core.ui.dialog").Dialog
local layout = require "core.ui.layout"
local Button = require "core.ui.button"
local Chips = require "core.ui.chips"
local TextArea = require "core.ui.text_area"
local TextField = require "core.ui.text_field"

local DAY_NAMES = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
local Column, Row, Field = layout.Column, layout.Row, layout.Field
local TabGroupDialog = Dialog:extend()

function TabGroupDialog:new(group)
  TabGroupDialog.super.new(self, {title = "Tab Group", width = 460})
  self.id = group.id
  self.name = TextField {text = group.name, on_submit = function(text) return self:update {name = text} end}
  local colors = {}
  for index, color in ipairs(tab_groups.COLORS) do
    colors[index] = {id = color, color = style.tab_group_colors[color],
      tooltip = color:gsub("^%l", string.upper)}
  end
  self.colors = Chips {options = colors,
    is_on = function(color) return (tab_groups.find(self.id) or {}).color == color end,
    on_change = function(color, on) return self:update {color = on and color} end}
  self.time = TextField {text = group.wake and wakeup.time_text(group.wake.minute), placeholder = "Never", width = 96,
    on_submit = function(text) return self:set_time(text) end}
  local days = {}
  for index, day in ipairs(wakeup.WEEK) do
    days[index] = {id = day, label = DAY_NAMES[day]:sub(1, 1), tooltip = DAY_NAMES[day]}
  end
  self.days = Chips {options = days, enabled = group.wake ~= nil,
    is_on = function(day) return self:has_day(day) end,
    on_change = function(day, on) return self:set_day(day, on) end}
  -- Each Pi of the group gets the prompt at the Wakeup.
  self.prompt = tab_groups.can_prompt() and TextArea {text = group.prompt, min_lines = 3, max_lines = 10,
    on_submit = function(text) return self:update {prompt = text:match("%S") and text or false} end} or nil
  self:set_body(Column {
    Field {title = "Name", stacked = true, control = self.name},
    Field {title = "Color", stacked = true, control = self.colors},
    Field {title = "Wakes at", stacked = true, control = self.time},
    Field {title = "On", stacked = true, control = self.days},
    self.prompt and Field {title = "Prompt", stacked = true, control = self.prompt} or nil,
  })
  self.footer = Row {justify = "end",
    Button {label = "Done", kind = "primary", on_click = function() self:close() end}}
end

function TabGroupDialog:update(fields)
  local group, err = tab_groups.update(self.id, fields)
  if not group then return false, err end
  return true
end

function TabGroupDialog:wake() return (tab_groups.find(self.id) or {}).wake end

function TabGroupDialog:has_day(day)
  local wake = self:wake()
  return wake ~= nil and wakeup.has_day(wake, day)
end

-- No time removes the Wakeup.
function TabGroupDialog:set_time(text)
  if not text:match("%S") then return self:update {wake = false} end
  local minute = wakeup.parse_time(text)
  if not minute then return false, "Enter a time such as 09:00" end
  return self:update {wake = {minute = minute, days = (self:wake() or {}).days}}
end

-- The last day cannot go off: a Wakeup needs a day.
function TabGroupDialog:set_day(day, on)
  local days = {}
  for _, other in ipairs(wakeup.WEEK) do
    if other == day and on or other ~= day and self:has_day(other) then days[#days + 1] = other end
  end
  return #days > 0 and self:update {wake = {minute = self:wake().minute, days = days}}
end

-- An agent can remove the group while its Dialog is open.
function TabGroupDialog:on_update()
  if not tab_groups.find(self.id) then return self:close() end
  local wake = self:wake()
  self.days.enabled = wake ~= nil
  -- "9" becomes "09:00" once the field is left.
  local text = wake and wakeup.time_text(wake.minute) or ""
  if self.focused ~= self.time and self.time:get_text() ~= text then self.time:set_text(text) end
end

-- Enter after the name finishes the Dialog.
function TabGroupDialog:confirm()
  if self.focused == self.name or self.focused == self.time then return self.focused:submit() and self:close() end
  return TabGroupDialog.super.confirm(self)
end

local M = {}

function M.open(id)
  local group = tab_groups.find(id)
  if not group then return nil, "Tab Group not found" end
  system.focus_project_sidebar(false)
  local dialog = TabGroupDialog(group)
  dialog:open(dialog.name)
  return dialog
end

-- Creates a Tab Group with the Pane `target` in it, if any, and asks for its name.
function M.create(target)
  local group, err = tab_groups.create({name = "New Group"}, {target})
  if not group then core.warn("%s", err); return nil, err end
  return M.open(group.id)
end

return M
