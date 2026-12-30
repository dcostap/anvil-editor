-- The Git table of a Project in the Project Sidebar. Its first line is the branch of the Project's folder, at the right
-- of the Project's name. The branches with work that the main branch does not have hang below that line's icon.
local style = require "core.style"
local tab = require "core.tab"

local sidebar_git = {}

local ICON = "\u{F062C}"
-- The space between the parts of a line, before scaling.
local GAP = 8
-- The space between a branch icon and its name, before scaling. A connector line ends in it.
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

-- One line: the branch, its numbers from left to right and the age of its last commit.
local function new_line(item, now)
  local font = style.font
  local line = {branch = item.branch, parts = {}, numbers_w = 0}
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
  line.age = tab.age_text(item.time, now)
  line.age_w = line.age and font:get_width(line.age) or 0
  return line
end

-- The width of a Project's table. With `limit`, a longer branch name counts only that wide.
local function table_width(entry, icons, ages, limit)
  local step, width = icon_step(), 0
  for index, line in ipairs(entry.lines) do
    local name_w = math.min(style.font:get_width(line.branch or line.label), limit or math.huge)
    local offset = index == 1 and step or line.branch and icons and 2 * step or step
    width = math.max(width, offset + name_w + line.numbers_w)
  end
  return math.ceil(width + (ages and entry.age_w > 0 and GAP * SCALE + entry.age_w or 0))
end

local function place(entry, x, right, icons, ages)
  local step = icon_step()
  local age_w = ages and entry.age_w > 0 and GAP * SCALE + entry.age_w or 0
  for index, line in ipairs(entry.lines) do
    line.right, line.numbers_right = right, right - age_w
    if not ages then line.age = nil end
    line.trunk_x = #entry.lines > 1 and math.floor(x + (step - ICON_GAP * SCALE) / 2) or nil
    line.first, line.last = index == 1, index == #entry.lines
    line.icon_x = index == 1 and x or line.branch and icons and x + step or nil
    line.text_x = (line.icon_x or x) + step
    if line.branch then
      line.label = fit_branch(line.branch, math.max(0, line.numbers_right - line.numbers_w - line.text_x))
    end
  end
end

---Lays out the Git tables of the Projects in the list `entries`. Each entry has the Project's `git` status and its
---`name_w`, and `folded` when only the first line shows, or `show_old` when the old branches show. The call adds the
---`lines` of the table, and `below` when the first line has no room beside the name. All tables drop the icons of the
---lower branches first, then the ages, and then move below the names, so the Projects look alike.
function sidebar_git.layout(entries, name_x, right, now)
  local gap, limit = 14 * SCALE, NAME_LIMIT * SCALE
  local function fits(entry, icons, ages)
    return name_x + math.min(entry.name_w, limit) + gap + table_width(entry, icons, ages, limit) <= right
  end
  for _, entry in ipairs(entries) do
    local lines, old = {new_line(entry.git.root, now)}, {}
    for _, item in ipairs(not entry.folded and entry.git.branches or {}) do
      local line = new_line(item, now)
      if item.old then old[#old + 1] = line else lines[#lines + 1] = line end
    end
    if #old > 0 then
      lines[#lines + 1] = {label = #old .. " older", fold = true, parts = {}, numbers_w = 0, age_w = 0}
      for _, line in ipairs(entry.show_old and old or {}) do lines[#lines + 1] = line end
    end
    entry.lines, entry.age_w = lines, 0
    for _, line in ipairs(lines) do entry.age_w = math.max(entry.age_w, line.age_w) end
  end
  local icons, ages, below = true, true, false
  local function all_fit()
    for _, entry in ipairs(entries) do
      if not entry.folded and not fits(entry, icons, ages) then return false end
    end
    return true
  end
  if not all_fit() then icons = false end
  if not icons and not all_fit() then ages = false end
  if not ages and not all_fit() then below = true end
  for _, entry in ipairs(entries) do
    if entry.folded then
      -- A collapsed Project adds no line. Its branch shows when it fits beside the name.
      local with_age = ages and fits(entry, icons, true)
      if with_age or fits(entry, icons, false) then
        place(entry, math.max(right - table_width(entry, icons, with_age), name_x + math.min(entry.name_w, limit) + gap),
          right, icons, with_age)
      else entry.lines = {} end
    elseif below then
      entry.below = true
      place(entry, name_x, right, false, name_x + table_width(entry, false, true, limit) <= right)
    else
      -- The Project's name keeps its place, and the table takes the rest when its names are long.
      place(entry, math.max(right - table_width(entry, icons, ages), name_x + math.min(entry.name_w, limit) + gap),
        right, icons, ages)
    end
  end
end

local function draw_text(font, text, x, cy, color)
  renderer.draw_text(font, text, x, math.floor(cy - font:get_height() / 2), color)
end

---Draws a line centred at `cy`, in a row from `top` to `bottom`, moved right by `dx`.
function sidebar_git.draw(line, top, cy, bottom, dx, hovered)
  local font = style.font
  dx = dx or 0
  if line.trunk_x then
    local color, stroke = style.sidebar_branch_line, math.max(1, math.floor(SCALE + 0.5))
    local x, radius = math.floor(line.trunk_x + dx), 4 * SCALE
    if line.first then
      local start = math.floor(cy + icon_font():get_height() / 2 + SCALE)
      renderer.draw_rect(x, start, stroke, bottom - start, color)
    else
      local y, stop = math.floor(cy), math.floor((line.icon_x or line.text_x) + dx - 3 * SCALE)
      if not line.last then renderer.draw_rect(x, top, stroke, bottom - top, color)
      elseif y - radius > top then renderer.draw_rect(x, top, stroke, y - radius - top, color) end
      renderer.draw_poly({
        {x, y - radius, x, y + stroke, x + radius, y + stroke},
        {stop, y + stroke}, {stop, y},
        {x + radius, y, x + stroke, y, x + stroke, y - radius},
      }, color)
    end
  end
  if line.icon_x then draw_text(icon_font(), ICON, line.icon_x + dx, cy, style.dim) end
  draw_text(font, line.label, line.text_x + dx, cy, hovered and style.text or style.dim)
  local x = line.numbers_right + dx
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
    label = place.branch and place.repo .. "/" .. place.branch or place.repo
    if style.font:get_width(label) > width + 0.5 then label = tab.fit(style.font, place.repo, width) end
  else
    label = fit_branch(place.branch, width)
  end
  return label, icon_step() + style.font:get_width(label)
end

function sidebar_git.draw_tag(label, x, cy)
  draw_text(icon_font(), ICON, x, cy, style.dim)
  draw_text(style.font, label, x + icon_step(), cy, style.dim)
end

return sidebar_git
