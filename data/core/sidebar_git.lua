-- The Git lines of a Project in the Project Sidebar: the branch of the Project's folder, and the branches with work
-- that the main branch does not have. A collapsed Project shows the first line at the right of its name. In an open
-- Project each branch is a group with the Tabs that work on it. The old branches are groups in one more group.
local style = require "core.style"
local tab = require "core.tab"

local sidebar_git = {}

local ICON = "\u{F062C}"
-- The space between the parts of a line, before scaling.
local GAP = 8
-- The space between a branch icon and its name, before scaling.
local ICON_GAP = 7
-- A branch or Project name counts at most this wide when the whole list chooses its layout, so one long name does not
-- change every Project.
local NAME_LIMIT = 190

local function icon_font() return style.get_scaled_font(style.menu_icon_font, math.floor(13 * SCALE + 0.5)) end

-- The width of a branch icon with the space after it.
local function icon_step() return math.ceil(icon_font():get_width(ICON) + ICON_GAP * SCALE) end

-- A branch name shortened to `width`: first without its prefix, such as "fix/", then with an ellipsis.
local function fit_branch(name, width)
  if style.font:get_width(name) > width + 0.5 then name = name:match("([^/]+)$") or name end
  return tab.fit(style.font, name, width)
end

---The name of a Pi's `place`: its branch, or the repository when that is not the Project's.
function sidebar_git.place_name(place)
  return place.repo and place.branch and place.repo .. "/" .. place.branch or place.repo or place.branch
end

---Whether a branch's Git `item` has commits or changes to show.
function sidebar_git.has_work(item)
  return item ~= nil and ((item.ahead or 0) > 0 or item.added ~= nil or item.files ~= nil or item.unknown ~= nil)
end

---The sections of an open Project, in their order: the main branch, the other branches with Tabs, the branches with
---work but without Tabs, and `Older` with the old ones. Each section has an `id`, its Git `item`, the `tabs` in it by
---their index in `panes`, and its branch `name`, which the main branch does not have. A section inside another one has
---that `parent`. Tabs in Tab Groups and Snoozed Tabs have no section. `is_collapsed(id, default)` tells whether the user
---folded a section. A folded section has the `count` of what it hides, and its inner sections are not in the list.
function sidebar_git.sections(panes, is_collapsed)
  local main = {id = "/main", main = true, item = panes.git.root, tabs = {}}
  local sections, by_name, by_group = {main}, {}, {}
  for index, item in ipairs(panes) do
    if not item.tab_group and not item.snoozed then
      -- A split goes with its first Tab.
      local section = item.group and by_group[item.group] or item.branch and by_name[item.branch]
      if not section and item.branch then
        section = {id = item.branch, name = item.branch, tabs = {}}
        by_name[item.branch], sections[#sections + 1] = section, section
      end
      section = section or main
      if item.group then by_group[item.group] = section end
      section.tabs[#section.tabs + 1] = index
    end
  end
  local old = {}
  for _, item in ipairs(panes.git.branches) do
    if by_name[item.branch] then by_name[item.branch].item = item
    elseif sidebar_git.has_work(item) then
      local list = item.old and old or sections
      list[#list + 1] = {id = item.branch, name = item.branch, item = item, tabs = {}}
    end
  end
  if #old > 0 then sections[#sections + 1] = {id = "/older", label = "Older", tabs = {}, sections = old} end
  local list = {}
  local function add(section, parent)
    list[#list + 1] = section
    section.parent, section.depth = parent, parent and parent.depth + 1 or 1
    local count = #section.tabs + #(section.sections or {})
    if count == 0 then return end
    section.collapsed = is_collapsed(section.id, section.sections ~= nil)
    if section.collapsed then section.count = count; return end
    for _, inner in ipairs(section.sections or {}) do add(inner, section) end
  end
  for _, section in ipairs(sections) do add(section) end
  return list
end

local function count_font() return style.get_scaled_font(style.font, math.floor(style.font:get_size() * 0.85 + 0.5)) end

-- One line: the branch, its numbers from left to right and the age of its last commit.
local function new_line(section, now)
  local font, item = style.font, section.item or {}
  local line = {branch = section.name or item.branch, label = section.label, parts = {}, numbers_w = 0}
  local function part(text, color)
    local w = font:get_width(text)
    line.parts[#line.parts + 1] = {text = text, color = color, w = w}
    line.numbers_w = line.numbers_w + GAP * SCALE + w
  end
  if (item.ahead or 0) > 0 then part("↑" .. item.ahead, "accent") end
  if (item.added or 0) > 0 then part("+" .. item.added, "good") end
  if (item.removed or 0) > 0 then part("−" .. item.removed, "error") end
  if item.files then part(item.files .. (item.files == 1 and " file" or " files"), "warn") end
  if item.unknown then part("?", "warn") end
  line.count = section.count and tostring(section.count)
  line.count_w = line.count and GAP * SCALE + count_font():get_width(line.count) or 0
  line.age = tab.age_text(item.time, now)
  line.age_w = line.age and font:get_width(line.age) or 0
  return line
end

---The line of a group without a branch, such as Snoozed, at `x`. A folded one has the `count` of what it hides.
function sidebar_git.group_line(label, count, x)
  return {label = label, parts = {}, x = x, text_x = x + icon_step(), count = count and tostring(count)}
end

-- The space that the ages of a Project take. They share one column.
local function age_space(entry, ages)
  return ages and entry.age_w > 0 and GAP * SCALE + entry.age_w or 0
end

-- The width of a line. A longer branch name counts only `NAME_LIMIT` wide.
local function line_width(entry, line, ages)
  local name_w = math.min(style.font:get_width(line.branch or line.label), NAME_LIMIT * SCALE)
  return math.ceil(icon_step() + name_w + line.count_w + line.numbers_w + age_space(entry, ages))
end

local function place(entry, line, x, right, ages)
  line.right, line.numbers_right = right, right - age_space(entry, ages)
  if not ages then line.age = nil end
  line.x, line.text_x = x, x + icon_step()
  if line.branch then
    line.label = fit_branch(line.branch,
      math.max(0, line.numbers_right - line.numbers_w - line.count_w - line.text_x))
  end
end

---Lays out the Git lines of the Projects in the list `entries`. An open Project's entry has its `sections`; each gets
---its `line`, from `x` to `right`, moved right by `indent` for each group around it. A collapsed Project's entry has its `git` status and `name_w`, and gets one `line`
---after its name, or none when it does not fit. The ages of all Projects give way together.
function sidebar_git.layout(entries, name_x, x, indent, right, now)
  local ages = true
  for _, entry in ipairs(entries) do
    entry.age_w = 0
    for _, section in ipairs(entry.sections or {{item = entry.git.root}}) do
      section.line = new_line(section, now)
      entry.line, entry.age_w = section.line, math.max(entry.age_w, section.line.age_w)
    end
    for _, section in ipairs(entry.sections or {}) do
      if x + (section.depth - 1) * indent + line_width(entry, section.line, true) > right then ages = false end
    end
  end
  for _, entry in ipairs(entries) do
    if entry.sections then
      for _, section in ipairs(entry.sections) do
        place(entry, section.line, x + (section.depth - 1) * indent, right, ages)
      end
    else
      local after_name = name_x + math.min(entry.name_w, NAME_LIMIT * SCALE) + 14 * SCALE
      local with_age = ages and after_name + line_width(entry, entry.line, true) <= right
      if with_age or after_name + line_width(entry, entry.line, false) <= right then
        place(entry, entry.line, right - line_width(entry, entry.line, with_age), right, with_age)
      else entry.line = nil end
    end
  end
end

local function draw_text(font, text, x, cy, color)
  renderer.draw_text(font, text, x, math.floor(cy - font:get_height() / 2), color)
end

---Draws a line centred at `cy`, moved right by `dx`. With `no_icon`, the caller draws something in the icon's place.
function sidebar_git.draw(line, cy, dx, no_icon)
  local font = style.font
  if not no_icon then draw_text(icon_font(), ICON, line.x + dx, cy, style.dim) end
  draw_text(font, line.label, line.text_x + dx, cy, style.dim)
  if line.count then
    draw_text(count_font(), line.count, line.text_x + dx + font:get_width(line.label) + GAP * SCALE, cy, style.dim)
  end
  local x = (line.numbers_right or 0) + dx
  for index = #line.parts, 1, -1 do
    local part = line.parts[index]
    x = x - part.w
    draw_text(font, part.text, x, cy, style[part.color])
    x = x - GAP * SCALE
  end
  if line.age then draw_text(font, line.age, line.right - line.age_w + dx, cy, style.dim) end
end

---The label of a Pi's `place`, shortened to `width`, and the width that it takes with its icon. In another repository
---the branch goes first, because it would look like a branch of the Project.
function sidebar_git.tag(place, width)
  width = width - icon_step()
  local label
  if place.repo then
    label = sidebar_git.place_name(place)
    if style.font:get_width(label) > width + 0.5 then label = tab.fit(style.font, place.repo, width) end
  else
    label = fit_branch(place.branch, width)
  end
  return label, icon_step() + style.font:get_width(label)
end

---The middle of a branch icon at `x`, where the line down to the branch's Tabs starts.
function sidebar_git.icon_center(x) return x + icon_font():get_width(ICON) / 2 end

---The height of a branch icon.
function sidebar_git.icon_height() return icon_font():get_height() end

function sidebar_git.draw_tag(label, x, cy)
  draw_text(icon_font(), ICON, x, cy, style.dim)
  draw_text(style.font, label, x + icon_step(), cy, style.dim)
end

return sidebar_git
