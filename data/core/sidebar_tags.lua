-- Tags: names with a color that the user puts on Terminal Sessions. The Project Sidebar shows them as circles, and one
-- list serves all Projects. A state is `{list = {{id, name, color}, …}, sessions = {[session] = {[id] = true}}}`.
-- Each change returns a new state, so a change that was not saved leaves the old one as it was.
local tags = {}

-- The colors that a tag can have. `style.tag_colors` gives each one.
tags.COLORS = {"blue", "green", "yellow", "orange", "red", "pink", "purple", "cyan"}
local NAME_LENGTH = 40

local function known_color(value)
  for _, color in ipairs(tags.COLORS) do if color == value then return color end end
end

local function clean(name)
  name = type(name) == "string" and name:gsub("%c+", " "):match("^%s*(.-)%s*$") or ""
  return name:usub(1, NAME_LENGTH)
end

local function find(state, field, value)
  for index, tag in ipairs(state.list) do if tag[field] == value then return tag, index end end
end

local function copy(state)
  local result = {list = {}, sessions = {}}
  for index, tag in ipairs(state.list) do result.list[index] = {id = tag.id, name = tag.name, color = tag.color} end
  for session, set in pairs(state.sessions) do
    result.sessions[session] = {}
    for id in pairs(set) do result.sessions[session][id] = true end
  end
  return result
end

---A state with only the valid parts of the saved `value`.
function tags.valid(value)
  value = type(value) == "table" and value or {}
  local state = {list = {}, sessions = {}}
  for _, tag in ipairs(type(value.list) == "table" and value.list or {}) do
    local name = type(tag) == "table" and clean(tag.name) or ""
    if name ~= "" and type(tag.id) == "number" and not find(state, "id", tag.id) then
      state.list[#state.list + 1] = {id = tag.id, name = name, color = known_color(tag.color) or tags.COLORS[1]}
    end
  end
  for session, set in pairs(type(value.sessions) == "table" and value.sessions or {}) do
    for id in pairs(type(session) == "string" and type(set) == "table" and set or {}) do
      if find(state, "id", id) then
        state.sessions[session] = state.sessions[session] or {}
        state.sessions[session][id] = true
      end
    end
  end
  return state
end

---The tags of a Terminal Session in list order, or nil.
function tags.of(state, session)
  local set, result = state.sessions[session], nil
  if not set then return nil end
  for _, tag in ipairs(state.list) do
    if set[tag.id] then result = result or {}; result[#result + 1] = tag end
  end
  return result
end

---Puts the tag on `session`, or takes it off.
function tags.toggle(state, session, id)
  local result = copy(state)
  local set = result.sessions[session] or {}
  set[id] = not set[id] or nil
  result.sessions[session] = next(set) and set or nil
  return result
end

---Puts the tag `name` on `session`. A new name makes a tag, in the first color that no tag has. Nil without a name.
function tags.add(state, name, session)
  name = clean(name)
  if name == "" then return nil end
  local known = find(state, "name", name)
  if known then
    local set = state.sessions[session]
    return set and set[known.id] and state or tags.toggle(state, session, known.id)
  end
  local id, color = 1, nil
  for _, tag in ipairs(state.list) do id = math.max(id, tag.id + 1) end
  for _, candidate in ipairs(tags.COLORS) do
    if not find(state, "color", candidate) then color = candidate; break end
  end
  local result = copy(state)
  result.list[#result.list + 1] = {id = id, name = name, color = color or tags.COLORS[(id - 1) % #tags.COLORS + 1]}
  return tags.toggle(result, session, id)
end

---Nil when the name is empty or another tag has it.
function tags.rename(state, id, name)
  name = clean(name)
  local other = find(state, "name", name)
  if name == "" or other and other.id ~= id then return nil end
  local result = copy(state)
  local tag = find(result, "id", id)
  if tag then tag.name = name end
  return result
end

function tags.recolor(state, id, color)
  local result = copy(state)
  local tag = find(result, "id", id)
  if tag then tag.color = known_color(color) or tag.color end
  return result
end

---Deletes the tag, also from each Terminal Session.
function tags.remove(state, id)
  local result = copy(state)
  local _, index = find(result, "id", id)
  if index then table.remove(result.list, index) end
  return tags.valid(result)
end

return tags
