local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local panes = require "core.panes"
local layout = require "core.pane_layout"

-- The Pane that a command acts on: `target`, such as the Pane of a right-clicked Tab, or else the active Pane.
-- A target that closed in the meantime is not valid, and does not fall back to the active Pane.
-- A shortcut passes its key event, which has no `id`, so it acts on the active Pane.
local function command_pane(target)
  local pane
  if type(target) == "table" and target.id then pane = panes.find(target) else pane = panes.active() end
  return pane ~= nil, pane
end

local function duplicate_view(view)
  if not (view and view.duplicate) then return nil, "Current View does not support copying" end
  local ok, duplicate = pcall(view.duplicate, view)
  if ok and duplicate and duplicate ~= view then return duplicate end
  return nil, ok and "Current View does not support copying" or tostring(duplicate)
end

local function existing_pane_target(text, item, source)
  if item and item.pane and item.pane ~= source and panes.contains(item.pane) then
    return item.pane
  end
  local number = tonumber(tostring(text or ""):match("^%s*(%d+)%s*$"))
  local target = number and panes.navigable()[number] or nil
  return target ~= source and target or nil
end

-- The Panes that navigation reaches, and the position of `pane` among them. A Snoozed Pane has none.
local function navigable_position(pane)
  local ordered = panes.navigable()
  for index, member in ipairs(ordered) do
    if member == pane then return ordered, index end
  end
  return ordered, nil
end

local function view_copy_factory(view)
  return function()
    local duplicate, err = duplicate_view(view)
    if not duplicate then error(err, 0) end
    return duplicate
  end
end

local function copy_view_to_split(source, direction)
  local view = source and source.current_view
  if not view then return nil, "There is no Current View" end
  return panes.split(source, direction, { factory = view_copy_factory(view) })
end

local function report_failure(action, result, err)
  if result or err == "View replacement is pending or was canceled" then return end
  core.error("Cannot %s: %s", action, tostring(err or "operation failed"))
end

local function destination_items(source, include_splits)
  local items = {}
  if include_splits then
    for _, direction in ipairs { "right", "left", "down", "up" } do
      items[#items + 1] = {
        text = "New Split — " .. direction:gsub("^%l", string.upper),
        kind = "split",
        direction = direction,
      }
    end
  end
  items[#items + 1] = { text = "New Pane Group", kind = "new_group" }
  for number, pane in ipairs(panes.navigable()) do
    if pane ~= source then
      local view = pane.current_view
      local name = view and view.get_name and view:get_name() or "Pane"
      items[#items + 1] = {
        text = string.format("Pane %d — %s", number, name),
        kind = "pane",
        pane = pane,
      }
    end
  end
  return items
end

local function destination_prompt(label, source, include_splits, submit)
  local items = destination_items(source, include_splits)
  local by_text = {}
  for _, item in ipairs(items) do by_text[item.text] = item end
  core.global_prompt_bar:enter(label, {
    suggest = function(text)
      local result = {}
      local labels = {}
      for _, item in ipairs(items) do labels[#labels + 1] = item.text end
      for _, item_label in ipairs(common.fuzzy_match(labels, text)) do
        result[#result + 1] = by_text[item_label]
      end
      return result
    end,
    validate = function(text, item)
      return item ~= nil or existing_pane_target(text, nil, source) ~= nil
    end,
    submit = function(text, item)
      item = item or { kind = "pane", pane = existing_pane_target(text, nil, source) }
      if item.pane and not panes.contains(item.pane) then return end
      if panes.contains(source) then submit(item) end
    end,
  })
  return true
end

local function copy_view_to(source)
  local view = source.current_view
  return destination_prompt("Copy Current View To", source, true, function(item)
    local result, err
    if item.kind == "split" then
      result, err = copy_view_to_split(source, item.direction)
    elseif item.kind == "new_group" then
      result, err = panes.create { factory = view_copy_factory(view) }
    elseif item.kind == "pane" then
      result, err = panes.place(view_copy_factory(view), {
        pane = item.pane, placement = "current", focus = true,
      })
    end
    report_failure("copy Current View", result, err)
  end)
end

local function move_view_to(source)
  return destination_prompt("Move Current View To", source, false, function(item)
    local result, err
    if item.kind == "new_group" then
      result, err = panes.move_current_view_to_new_group(source)
    elseif item.kind == "pane" then
      result, err = panes.move_current_view(source, item.pane)
    end
    report_failure("move Current View", result, err)
  end)
end

local function move_pane_to(source)
  return destination_prompt("Move Current Pane To", source, false, function(item)
    local result, err
    if item.kind == "new_group" then
      result, err = panes.detach(source)
    elseif item.kind == "pane" then
      result, err = panes.move_and_merge(source, item.pane)
    end
    report_failure("move Current Pane", result, err)
  end)
end

local function focus_local(pane, step)
  local active = core.active_view
  local active_owner = panes.owner_for_view(active)
  local targets = {}
  local function collect(member, owner, parent)
    local surfaces = owner:get_surface_focus_targets()
    if not surfaces or #surfaces == 0 then
      targets[#targets + 1] = { pane = member, target = owner, path = parent }
      return
    end
    for _, target in ipairs(surfaces) do
      if target == owner then
        targets[#targets + 1] = { pane = member, target = owner, path = parent }
      else
        collect(member, target, { owner = owner, target = target, parent = parent })
      end
    end
  end
  for _, member in ipairs(panes.ordered()) do
    if member.group == pane.group then
      local owner = member.current_view
      if owner then collect(member, owner) end
    end
  end
  if #targets == 0 then return false end

  local current
  for index, entry in ipairs(targets) do
    if entry.target == core.active_view then current = index break end
  end
  if not current and active_owner and active_owner ~= active and active_owner == pane.current_view then
    core.set_active_view(active_owner)
    return true
  end
  local destination_index
  if current then
    destination_index = (current - 1 + step) % #targets + 1
  else
    destination_index = step > 0 and 1 or #targets
  end
  local destination = targets[destination_index]
  panes.focus(destination.pane)
  local function focus_path(path)
    if not path then return true end
    if not focus_path(path.parent) then return false end
    panes.register_focus_target(path.owner, path.target)
    return path.owner:focus_surface_target(path.target)
  end
  return focus_path(destination.path)
end

-- A running Terminal has one address: an agent's for Pi, else its own.
for name, pi in pairs {["pane:copy_agent_address"] = true, ["pane:copy_terminal_address"] = false} do
  command.add(function(target)
    local _, pane = command_pane(target)
    local view = pane and pane.current_view
    return view and view.terminal_view and view.state == "running" and (view.agent_app == "pi") == pi
      and view.session_id ~= nil, pane
  end, {
    [name] = command.palette(function(pane)
      local view = pane.current_view
      local project = require("core.machine_project").root_key(core.root_project().path)
      require("core.agent_address")(project, pane.id, view.session_id, view.host, not pi and view:get_name() or nil)
      core.log_quiet("Copied address: Pane=%s Terminal=%s", pane.id, view.session_id)
    end),
  })
end

local commands = {
  ["pane:close"] = command.palette(function(pane) return panes.close(pane) end),
  ["pane:close_view"] = function(pane) return panes.close_view(pane) end,
  ["pane:close_all"] = command.palette(function() return panes.close_all() end),
  ["pane:close_others"] = command.palette(function(pane)
    local result = true
    -- The Pane that stays takes the focus first, so no closing Pane passes it to the next one that closes.
    if pane ~= panes.active() then panes.focus(pane) end
    local others = panes.navigable()
    for index = #others, 1, -1 do
      local candidate = others[index]
      if candidate ~= pane and not panes.close(candidate) then result = false end
    end
    return result
  end),
  ["pane:move_before"] = command.palette(function(pane)
    local ordered, index = navigable_position(pane)
    if index and index > 1 then return panes.reorder(pane, ordered[index - 1], "left") end
  end),
  ["pane:move_after"] = command.palette(function(pane)
    local ordered, index = navigable_position(pane)
    if index and index < #ordered then return panes.reorder(pane, ordered[index + 1], "right") end
  end),
  ["pane:rotate_group_clockwise"] = command.palette(function(pane)
    return panes.rotate_group_clockwise(pane)
  end, { keywords = { "split", "group" } }),
  ["pane:copy_view_to"] = command.palette(function(pane)
    return copy_view_to(pane)
  end, { keywords = { "duplicate", "split", "pane", "group" } }),
  ["pane:copy_view_to_new_group"] = command.palette(function(pane)
    local result, err = panes.create { factory = view_copy_factory(pane.current_view) }
    report_failure("copy Current View", result, err)
    return result
  end, { keywords = { "duplicate", "current" } }),
  ["pane:move_view_to"] = command.palette(function(pane)
    return move_view_to(pane)
  end, { keywords = { "pane", "group" } }),
  ["pane:move_to"] = command.palette(function(pane)
    return move_pane_to(pane)
  end, { keywords = { "history", "navigation" } }),
  ["pane:focus_previous"] = function(pane)
    local ordered, index = navigable_position(pane)
    if #ordered > 0 then return panes.focus(ordered[((index or 1) - 2) % #ordered + 1]) end
  end,
  ["pane:focus_next"] = function(pane)
    local ordered, index = navigable_position(pane)
    if #ordered > 0 then return panes.focus(ordered[(index or 0) % #ordered + 1]) end
  end,
  ["pane:focus_local_next"] = command.palette(function(pane)
    return focus_local(pane, 1)
  end),
  ["pane:focus_local_previous"] = command.palette(function(pane)
    return focus_local(pane, -1)
  end),
}

for _, direction in ipairs { "left", "right", "up", "down" } do
  local axis = (direction == "left" or direction == "right") and "x" or "y"
  local step = (direction == "left" or direction == "up") and -0.05 or 0.05
  command.add(function()
    local pane = panes.active()
    local divider = pane and layout.resize_divider(pane.group.root, pane, axis)
    return divider ~= nil and divider.rect ~= nil, divider
  end, {
    ["pane:resize_" .. direction] = command.palette(function(divider)
      local rect = divider.rect
      local length = axis == "x" and rect.w or rect.h
      layout.resize(divider, rect[axis] + length * (divider.ratio + step))
      core.redraw = true
    end),
  })
  commands["pane:split_" .. direction] = command.palette(function(pane)
    return panes.split(pane, direction)
  end)
  commands["pane:copy_view_to_split_" .. direction] = command.palette(function(pane)
    local result, err = copy_view_to_split(pane, direction)
    report_failure("copy Current View", result, err)
    return result
  end, { keywords = { "duplicate", "current" } })
  commands["pane:move_view_to_split_" .. direction] = command.palette(function(pane)
    local result, err = panes.move_current_view_to_split(pane, direction)
    report_failure("move Current View", result, err)
    return result
  end, { keywords = { "current" } })
end

for _, direction in ipairs { "left", "right", "up", "down" } do
  commands["pane:focus_" .. direction] = function()
    return panes.focus_direction(direction)
  end
end

command.add(command_pane, commands)

-- Numbered Panes can be in other Projects, so these commands need no active Pane.
local number_commands = {}
for number = 1, require("core.numbered_panes").COUNT do
  number_commands["pane:focus_number_" .. number] = function()
    return require("core.numbered_panes").focus(number)
  end
end
command.add(nil, number_commands)

-- Pane History crosses Projects, so these commands need no active Pane.
local history_commands = {}
for _, direction in ipairs { "back", "forward", "oldest", "newest" } do
  history_commands["pane:history_" .. direction] = command.palette(function()
    return require("core.pane_history").move(direction)
  end, { keywords = { "previous", "next", "visited", "global", "recent" } })
end
command.add(nil, history_commands)

command.add(nil, {
  ["anvil:mcp_server"] = command.palette(function()
    return require("core.control_dialog")():open()
  end, { keywords = { "agent", "control", "setup" } }),
  ["editor:open"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    return panes.place(panes.new_untitled_editor, {
      pane = context.source_pane,
      placement = context.placement or "current",
      direction = context.direction,
      focus = true,
      reason = "editor-open",
    })
  end, {
    keywords = { "new", "untitled", "file" },
    supports_placement = true,
    opens_view = true,
  }),
  ["pane:new_group"] = command.palette(function()
    return panes.create()
  end),
  ["core:close_pane_or_window"] = function()
    local pane = panes.active()
    if pane then return panes.close(pane) end
    return core.quit()
  end,
  ["core:scroll"] = function(delta)
    local view = core.root_panel.overlapping_view or core.active_view
    if view and view.scrollable then
      view.scroll.to.y = view.scroll.to.y + delta * -config.mouse_wheel_scroll
      return true
    end
    return false
  end,
  ["core:horizontal_scroll"] = function(delta)
    local view = core.root_panel.overlapping_view or core.active_view
    if view and view.scrollable then
      view.scroll.to.x = view.scroll.to.x + delta * -config.mouse_wheel_scroll
      return true
    end
    return false
  end,
})
