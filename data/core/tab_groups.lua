-- Tab Groups: named groups of a Project's Tabs, as in a web browser. A Pane Group belongs to one Tab Group or to
-- none. `panes.groups` keeps the members of a Tab Group beside each other, and `panes.tab_groups` lists the Tab Groups
-- in the order that the Project Sidebar shows. A Tab Group stays when it has no Tab, until the user removes it.
local core = require "core"
local json = require "core.json"
local panes = require "core.panes"
local wakeup = require "core.wakeup"

local tab_groups = {}

tab_groups.LIMIT, tab_groups.NAME_LIMIT, tab_groups.PROMPT_LIMIT = 32, 80, 16 * 1024
-- The colours that a Tab Group can have. `style.tab_group_colors` gives each one.
tab_groups.COLORS = {"blue", "green", "yellow", "orange", "red", "pink", "purple", "cyan"}

local function known_color(value)
  for _, color in ipairs(tab_groups.COLORS) do if color == value then return color end end
end

---A Tab Group record with only valid fields, or nil and the reason.
function tab_groups.valid(value)
  if type(value) ~= "table" or type(value.id) ~= "string" or value.id == "" then return nil, "invalid Tab Group" end
  local name = type(value.name) == "string" and value.name:gsub("[%c]+", " "):match("^%s*(.-)%s*$") or ""
  if name == "" then return nil, "A Tab Group needs a name" end
  if #name > tab_groups.NAME_LIMIT then return nil, "The name is too long" end
  local prompt = type(value.prompt) == "string" and value.prompt:match("%S") and value.prompt or nil
  if prompt and #prompt > tab_groups.PROMPT_LIMIT then return nil, "The prompt is too long" end
  return {id = value.id, name = name, color = known_color(value.color), wake = wakeup.valid(value.wake),
    prompt = prompt, since = type(value.since) == "number" and value.since or nil, before = type(value.before) == "string" and value.before or nil}
end

local NO_PROMPT = "Only a Project on this PC can send a prompt"
---Whether this Project can send prompts. This PC's Machine server delivers them, and only to its own Terminals.
function tab_groups.can_prompt()
  return require("core.machine_project").parse(core.root_project().path) == nil and not require("core.fs").machine
end

function tab_groups.list() return panes.tab_groups end

function tab_groups.find(id)
  for _, group in ipairs(panes.tab_groups) do if group.id == id then return group end end
end

---The Tab Group of a Pane, or nil.
function tab_groups.of(pane)
  pane = panes.find(pane)
  return pane and pane.group.tab_group and tab_groups.find(pane.group.tab_group) or nil
end

---The Panes of a Tab Group in Tab order, also Snoozed ones.
function tab_groups.members(id)
  local result = {}
  for _, pane in ipairs(panes.ordered()) do
    if pane.group.tab_group == id then result[#result + 1] = pane end
  end
  return result
end

---Adds a Tab Group with the Panes in `members`, at the place of the first one, or else first in the Project.
function tab_groups.create(fields, members)
  if #panes.tab_groups >= tab_groups.LIMIT then return nil, "This Project has too many Tab Groups" end
  local value = {id = "tabs-" .. require("net").random_token():sub(1, 12)}
  for key, field in pairs(fields) do value[key] = field end
  value.since = value.wake and value.prompt and os.time() or nil
  if value.prompt and not tab_groups.can_prompt() then return nil, NO_PROMPT end
  local group, err = tab_groups.valid(value)
  if not group then return nil, err end
  group.before = panes.groups[1] and panes.groups[1].id
  table.insert(panes.tab_groups, 1, group)
  panes.tab_groups_changed("created Tab Group " .. group.id)
  if members and #members > 0 then
    local moved, reason = panes.move_tab_group(group.id, members[1], "before")
    if moved then moved, reason = panes.set_tab_group(members, group.id) end
    if not moved then tab_groups.remove(group.id); return nil, reason end
  end
  return group
end

-- A Snooze until the group wakes is saved as a time, so a new Wakeup moves it. The Sidebar owns the saved times.
local function move_snoozes(id, old, new)
  if not old or not new or wakeup.same(old, new) then return end
  local now, sessions = os.time(), {}
  for _, pane in ipairs(tab_groups.members(id)) do
    sessions[#sessions + 1] = pane.group.snoozed and require("core.snoozed_panes").session(pane) or nil
  end
  if #sessions == 0 then return end
  local path = require("core.machine_project").root_key(core.root_project().path)
  local sent = system.pane_request("sidebar", path, json.encode {action = "move_snoozes", path = path,
    sessions = sessions, from = wakeup.next(old, now), to = wakeup.next(new, now)})
  core.log_quiet("Tab Group %s: new Wakeup for %d Snoozed Tab(s) sent=%s", id, #sessions, tostring(sent))
end

---Changes the given fields. False removes an optional field.
function tab_groups.update(id, fields)
  local group = tab_groups.find(id)
  if not group then return nil, "Tab Group not found" end
  local value = {}
  for key, field in pairs(group) do value[key] = field end
  for key, field in pairs(fields) do value[key] = field or nil end
  if fields.wake and not wakeup.valid(fields.wake) then return nil, "The Wakeup is invalid" end
  if fields.prompt and not tab_groups.can_prompt() then return nil, NO_PROMPT end
  if fields.color and not known_color(fields.color) then return nil, "The color is unknown" end
  local changed, err = tab_groups.valid(value)
  if not changed then return nil, err end
  move_snoozes(id, group.wake, changed.wake)
  -- The prompt runs from the first Wakeup after this time. Without it, a new prompt would run for a time that passed.
  if not changed.wake or not changed.prompt then changed.since = nil
  elseif not group.prompt or not wakeup.same(group.wake, changed.wake) then changed.since = os.time() end
  for key in pairs(group) do group[key] = nil end
  for key, field in pairs(changed) do group[key] = field end
  panes.tab_groups_changed("changed Tab Group " .. id)
  return group
end

---Removes a Tab Group. Its Tabs stay where they are.
function tab_groups.remove(id)
  for index, group in ipairs(panes.tab_groups) do
    if group.id == id then
      table.remove(panes.tab_groups, index)
      panes.tab_groups_changed("removed Tab Group " .. id)
      return true
    end
  end
  return nil, "Tab Group not found"
end

return tab_groups
