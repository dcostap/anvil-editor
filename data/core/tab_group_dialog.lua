-- The Dialog that names a Tab Group and sets its color. Each change applies at once.
local core = require "core"
local style = require "core.style"
local tab_groups = require "core.tab_groups"
local Dialog = require("core.ui.dialog").Dialog
local layout = require "core.ui.layout"
local Button = require "core.ui.button"
local Chips = require "core.ui.chips"
local TextField = require "core.ui.text_field"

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
  self:set_body(Column {
    Field {title = "Name", stacked = true, control = self.name},
    Field {title = "Color", stacked = true, control = self.colors},
  })
  self.footer = Row {justify = "end",
    Button {label = "Done", kind = "primary", on_click = function() self:close() end}}
end

function TabGroupDialog:update(fields)
  local group, err = tab_groups.update(self.id, fields)
  if not group then return false, err end
  return true
end

-- An agent can remove the group while its Dialog is open.
function TabGroupDialog:on_update()
  if not tab_groups.find(self.id) then self:close() end
end

-- Enter after the name finishes the Dialog.
function TabGroupDialog:confirm()
  if self.focused == self.name then return self.name:submit() and self:close() end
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
