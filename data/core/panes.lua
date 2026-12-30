local core = require "core"
local common = require "core.common"
local layout = require "core.pane_layout"

local M = {
  groups = {},
  panes_by_id = {},
  groups_by_id = {},
  focus_owners = setmetatable({}, { __mode = "k" }),
  suspended_services = setmetatable({}, { __mode = "k" }),
  active_pane = nil,
  visible_group_value = nil,
  next_pane_id = 0,
  next_group_id = 0,
  -- Saved Terminals that did not restore. The Workspace keeps them.
  unrestored = {},
  -- The Tab Groups of this Project, in Sidebar order. See `core.tab_groups`.
  tab_groups = {},
  -- The checkouts that the Project's Tabs can work in, each with its `path` and its `branch`, which the Project's own
  -- checkout does not have. Nil while the Project's repository is not known.
  trees = nil,
}

core.panes = M

local closed_panes = {}

local function copy_saved_data(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, item in pairs(value) do result[key] = copy_saved_data(item) end
  return result
end

---An owner identifies the activity accepted by a constrained Pane.
---Views share an opaque pane_constraint value, or provide get_pane_constraint for dynamic ownership.
---A duplicate activity needs a new owner. An unrelated ordinary View returns nil.
function M.view_constraint(view)
  if not view then return nil end
  if view.get_pane_constraint then return view:get_pane_constraint() end
  return view.pane_constraint
end

function M.constraint(target)
  local pane = M.find(target)
  return pane and M.view_constraint(pane.current_view)
end

function M.accepts(target, view)
  local pane = M.find(target)
  if not pane then return false end
  return M.is_disposable(pane)
    or M.constraint(pane) == M.view_constraint(view)
end

function M.pane_for_constraint(owner)
  if not owner then return nil end
  for _, pane in ipairs(M.ordered()) do
    if M.constraint(pane) == owner then return pane end
  end
end

local function quiet(message, ...)
  if core.log_quiet then core.log_quiet(message, ...) end
end

local function request_refresh()
  core.redraw = true
  local root = core.root_panel
  if root and root.request_layout then root:request_layout() end
end

local function next_id(kind)
  if kind == "pane" then
    M.next_pane_id = M.next_pane_id + 1
    return "pane-" .. M.next_pane_id
  end
  M.next_group_id = M.next_group_id + 1
  return "group-" .. M.next_group_id
end

function M.new_untitled_editor()
  local Editor = require "core.editor"
  local untitled = require "plugins.untitled_tabs"
  return Editor(untitled.tag_buffer(core.open_buffer()))
end

local function make_view(opts)
  opts = opts or {}
  local factory = opts.factory or opts.view_factory or M.new_untitled_editor
  local ok, view = pcall(factory)
  if not ok then return nil, view end
  if not view then return nil, "Pane View factory returned nil" end
  return view
end

local function group_index(group)
  for i, candidate in ipairs(M.groups) do
    if candidate == group then return i end
  end
end

local function claim_view(pane, view)
  local existing = M.pane_for_view and M.pane_for_view(view)
  assert(not existing or existing == pane, "View is already owned by another Pane")
  view.__pane_owner = pane
  if view.on_pane_claimed then view:on_pane_claimed() end
  if view.update_suspended then M.suspended_services[view] = true end
end

local function release_view(pane, view)
  if view and view.__pane_owner == pane then view.__pane_owner = nil end
  if view then M.suspended_services[view] = nil end
  for child, owner in pairs(M.focus_owners) do
    if child == view or owner == view then M.focus_owners[child] = nil end
  end
end

local function capture_navigation_state(view)
  if view and view.get_navigation_state then return view:get_navigation_state() end
end

local function restore_navigation_state(view, state, opts)
  if view and state and view.set_navigation_state then
    view.__navigation_history_restoring = true
    local ok, err = pcall(view.set_navigation_state, view, state, opts)
    view.__navigation_history_restoring = nil
    if not ok then error(err) end
  end
end

local function navigation_state_key(view, state)
  if state == nil then return tostring(view) .. ":nil" end
  -- Text locations use selections as identity; scrolling is only a restore hint.
  if state.selection_state then state = state.selection_state end
  return tostring(view) .. ":" .. common.serialize(state, { sort = true })
end

local function navigation_position(state)
  local selection = state and state.selection_state
  local selections = selection and selection.selections
  if type(selections) ~= "table" or #selections < 2 then return nil end
  local selected = math.max(1, math.floor(tonumber(selection.last_selection) or 1))
  local offset = (selected - 1) * 4 + 1
  return tonumber(selections[offset]) or tonumber(selections[1]),
    tonumber(selections[offset + 1]) or tonumber(selections[2])
end

local function create_identity(view, opts)
  local pane = {
    id = next_id("pane"),
    group = nil,
    current_view = nil,
    position = { x = 0, y = 0 },
    size = { x = 0, y = 0 },
    history = {
      entries = {},
      index = 0,
      limit = math.max(1, tonumber(opts and opts.history_limit) or 100),
    },
    retained_views = {},
  }
  claim_view(pane, view)
  pane.history.entries[1] = { view = view, state = capture_navigation_state(view) }
  pane.history.index = 1
  pane.current_view = view
  M.panes_by_id[pane.id] = pane
  return pane
end

local function create_restored_identity(view, id)
  local pane = {
    id = id,
    group = nil,
    current_view = view,
    position = { x = 0, y = 0 },
    size = { x = 0, y = 0 },
    history = { entries = {}, index = 1, limit = 100 },
    retained_views = {},
  }
  claim_view(pane, view)
  pane.history.entries[1] = { view = view, state = capture_navigation_state(view) }
  M.panes_by_id[id] = pane
  return pane
end

local function create_group(pane, index, tab_group)
  local group = {
    id = next_id("group"),
    root = { kind = "pane", pane = pane },
    tab_group = tab_group,
  }
  pane.group = group
  M.groups_by_id[group.id] = group
  table.insert(M.groups, index or (#M.groups + 1), group)
  return group
end

local function focus_view(pane, feedback)
  local view = pane and pane.current_view
  if not view then return end
  local target = view.get_focus_view and view:get_focus_view() or view
  if target and target ~= view then M.register_focus_target(view, target) end
  local root = core.root_panel
  if target and core.set_active_view and root and root.contains_view and root:contains_view(target) then
    core.set_active_view(target, {feedback = feedback})
  end
end

-- The Pane Group IDs of the last arrangement, so an empty Tab Group finds its place after a neighbour closes.
local arranged = {}

-- The Project's Tabs as blocks, in order: a Tab Group with its Pane Groups, or one Pane Group outside Tab Groups.
-- The first member gives a Tab Group its place. An empty one stays before the Pane Group that followed it.
local function tab_blocks()
  local blocks, by_id, known = {}, {}, {}
  for _, tab_group in ipairs(M.tab_groups) do known[tab_group.id] = tab_group end
  for _, group in ipairs(M.groups) do
    local tab_group = known[group.tab_group]
    if not tab_group then group.tab_group = nil end
    local block = tab_group and by_id[tab_group.id]
    if not block then
      block = {tab_group = tab_group, groups = {}}
      blocks[#blocks + 1] = block
      if tab_group then by_id[tab_group.id] = block end
    end
    block.groups[#block.groups + 1] = group
  end
  for _, tab_group in ipairs(M.tab_groups) do
    if not by_id[tab_group.id] then
      local before = tab_group.before
      if before and not M.groups_by_id[before] then
        local passed
        for _, id in ipairs(arranged) do
          passed = passed or id == before
          if passed and M.groups_by_id[id] then before = id; break end
        end
      end
      local place = #blocks + 1
      for index, block in ipairs(blocks) do
        for _, group in ipairs(block.groups) do if group.id == before then place = index end end
      end
      table.insert(blocks, place, {tab_group = tab_group, groups = {}})
    end
  end
  return blocks
end

-- The file or folder that a View shows or works in.
local function view_path(view)
  if view.reported_local_directory then return view:reported_local_directory() end
  local path = view.root_dir or view.buffer and view.buffer.abs_filename or view.path
    or type(view.project) == "table" and view.project.path
  return type(path) == "string" and path or nil
end

---The checkout that contains what a Pane shows, from `trees`, or nil.
function M.tree(pane)
  if not M.trees then return nil end
  local path = pane.current_view and view_path(pane.current_view)
  if pane.tree_path ~= path or pane.trees ~= M.trees then
    local best
    for _, tree in ipairs(path and M.trees or {}) do
      -- A worktree can be inside another checkout.
      if (not best or #tree.path > #best.path)
          and (common.path_equals(path, tree.path) or common.path_belongs_to(path, tree.path)) then best = tree end
    end
    pane.tree_path, pane.trees, pane.tree = path, M.trees, best
  end
  return pane.tree
end

---The branch of a Pane, or nil for the Project's own checkout and for a View without a known folder.
function M.branch(pane)
  local tree = M.tree(pane)
  return tree and tree.branch
end

-- The Pane that places a block outside Tab Groups. A split goes with its first Pane.
local function first_pane(group) return layout.leaves(group.root)[1] end

local function block_branch(block)
  return not block.tab_group and M.branch(first_pane(block.groups[1])) or nil
end

-- With a known repository, the blocks of the Project's own checkout come first, then those of each other branch, then
-- the Tab Groups. The first block that already was in a branch gives it its place. New ones go before that block, and
-- a new branch goes before the others.
local function sort_by_branch(blocks)
  if not M.trees then return blocks end
  local main, tab_groups, order, settled, new = {}, {}, {}, {}, {}
  local added = 0
  for _, block in ipairs(blocks) do
    if block.tab_group then tab_groups[#tab_groups + 1] = block
    else
      local pane, branch = first_pane(block.groups[1]), block_branch(block)
      local moved = pane.sorted_branch ~= branch
      pane.sorted_branch = branch
      if not branch then main[#main + 1] = block
      else
        settled[branch], new[branch] = settled[branch] or {}, new[branch] or {}
        local list = moved and new[branch] or settled[branch]
        list[#list + 1] = block
        if not moved and #list == 1 then order[#order + 1] = branch end
      end
    end
  end
  for _, block in ipairs(blocks) do
    local branch = block_branch(block)
    if branch and #settled[branch] == 0 and not new[branch].placed then
      added = added + 1
      new[branch].placed = true
      table.insert(order, added, branch)
    end
  end
  for _, branch in ipairs(order) do
    for _, list in ipairs {new[branch], settled[branch]} do
      for _, block in ipairs(list) do main[#main + 1] = block end
    end
  end
  for _, block in ipairs(tab_groups) do main[#main + 1] = block end
  return main
end

local function arrange_tabs(blocks)
  local groups, tab_groups, before = {}, {}, nil
  for _, block in ipairs(blocks) do
    for _, group in ipairs(block.groups) do groups[#groups + 1] = group end
    if block.tab_group then tab_groups[#tab_groups + 1] = block.tab_group end
  end
  for index = #blocks, 1, -1 do
    local block = blocks[index]
    if block.tab_group then block.tab_group.before = before end
    before = block.groups[1] and block.groups[1].id or before
  end
  M.groups, M.tab_groups, arranged = groups, tab_groups, {}
  for index, group in ipairs(groups) do arranged[index] = group.id end
end

local function after_mutation(reason)
  arrange_tabs(sort_by_branch(tab_blocks()))
  M.validate()
  request_refresh()
  quiet("Pane manager: %s count=%d active=%s", reason, M.count(), M.active_pane and M.active_pane.id or "none")
  -- A Pane can change without input or focus, such as when an agent opens one.
  if core.request_workspace_save then core.request_workspace_save("Pane layout") end
end

function M.count()
  local count = 0
  for _, group in ipairs(M.groups) do count = count + #layout.leaves(group.root) end
  return count
end

function M.ordered()
  local result = {}
  for _, group in ipairs(M.groups) do
    for _, pane in ipairs(layout.leaves(group.root)) do result[#result + 1] = pane end
  end
  return result
end

function M.number(pane)
  for i, candidate in ipairs(M.ordered()) do
    if candidate == pane then return i end
  end
end

function M.find(id)
  if type(id) == "table" then return M.contains(id) and id or nil end
  return M.panes_by_id[id]
end

function M.active()
  return M.active_pane
end

function M.current_editor()
  local pane = M.active_pane
  local view = pane and pane.current_view
  local Editor = require "core.editor"
  return view and view.extends and view:extends(Editor) and view or nil
end

function M.visible_group()
  return M.visible_group_value
end

function M.contains(pane)
  return type(pane) == "table" and pane.id and M.panes_by_id[pane.id] == pane
end

function M.is_visible(pane)
  return M.contains(pane) and pane.group == M.visible_group_value
end

---The Pane that a Peek from the Project Sidebar shows, or nil. The Project draws its group in place of the visible
---group. A Peek changes no state: the visible group, the active Pane and focus stay.
function M.peek_pane()
  local number = system.get_peek_pane()
  return number and M.panes_by_id["pane-" .. number] or nil
end

---The Pane Group that the Project draws.
function M.shown_group()
  local pane = M.peek_pane()
  return pane and pane.group or M.visible_group_value
end

function M.is_shown(pane)
  return M.contains(pane) and pane.group == M.shown_group()
end

function M.owner_for_view(view)
  if not view then return nil end
  return M.focus_owners[view] or view.__pane_owner and view or nil
end

function M.pane_for_view(view)
  local owner = M.owner_for_view(view)
  return owner and owner.__pane_owner or nil
end

function M.register_focus_target(owner_view, child_view)
  assert(owner_view and child_view, "focus owner and target are required")
  owner_view = M.owner_for_view(owner_view) or owner_view
  assert(owner_view ~= child_view, "focus target cannot own itself")
  M.focus_owners[child_view] = owner_view
  return child_view
end

function M.unregister_focus_target(child_view)
  local owner = M.focus_owners[child_view]
  M.focus_owners[child_view] = nil
  return owner
end

---Opens a Pane in a new Pane Group: after `after_group`, or else first in `tab_group` or in the Project.
function M.create(opts)
  opts = opts or {}
  local view, err = make_view(opts)
  if not view then
    quiet("Pane create failed: %s", tostring(err))
    return nil, err
  end
  if M.pane_for_constraint(M.view_constraint(view)) then
    return nil, "Activity already belongs to a Pane"
  end
  local pane = create_identity(view, opts)
  local after = opts.after_group and group_index(opts.after_group)
  local group = create_group(pane, after and after + 1 or 1, after and opts.after_group.tab_group)
  M.active_pane = pane
  M.visible_group_value = group
  if opts.focus ~= false then focus_view(pane) end
  after_mutation("created " .. pane.id)
  if opts.tab_group then M.set_tab_group({pane}, opts.tab_group, true) end
  return pane
end

function M.split(target, direction, opts)
  opts = opts or {}
  local pane = M.find(target)
  if not pane then return nil, "invalid target Pane" end
  if direction ~= "left" and direction ~= "right"
      and direction ~= "up" and direction ~= "down" then
    return nil, "invalid split direction"
  end
  local view, err = make_view(opts)
  if not view then
    quiet("Pane split failed target=%s: %s", pane.id, tostring(err))
    return nil, err
  end
  if M.pane_for_constraint(M.view_constraint(view)) then
    return nil, "Activity already belongs to a Pane"
  end
  local new_pane = create_identity(view, opts)
  new_pane.group = pane.group
  pane.group.root = layout.split(pane.group.root, pane, direction, new_pane, opts)
  if opts.focus ~= false then
    M.visible_group_value = pane.group
    M.active_pane = new_pane
    focus_view(new_pane)
  end
  after_mutation(string.format("split %s %s -> %s", pane.id, direction, new_pane.id))
  return new_pane
end

function M.focus(target, feedback)
  local pane = M.find(target)
  if not pane then return nil, "invalid Pane" end
  if pane.current_view.resume_deferred_session then pane.current_view:resume_deferred_session() end
  M.active_pane = pane
  M.visible_group_value = pane.group
  focus_view(pane, feedback)
  request_refresh()
  quiet("Pane focus: id=%s number=%s", pane.id, tostring(M.number(pane)))
  return pane
end

---Shows the Project Launcher in place of the visible Pane Group. The Panes stay; a Pane focus shows its group again.
function M.show_launcher()
  if not M.active_pane and not M.visible_group_value then return end
  M.active_pane, M.visible_group_value = nil, nil
  if core.clear_active_view then core.clear_active_view() end
  request_refresh()
  quiet("Pane manager: Project Launcher shows")
end

function M.neighbor(target, direction)
  local source = M.find(target)
  if not source then return nil end
  local ax = source.position.x + source.size.x / 2
  local ay = source.position.y + source.size.y / 2
  local best, best_score
  for _, candidate in ipairs(layout.leaves(source.group.root)) do
    if candidate ~= source then
      local cx = candidate.position.x + candidate.size.x / 2
      local cy = candidate.position.y + candidate.size.y / 2
      local primary, secondary
      if direction == "left" then primary, secondary = ax - cx, math.abs(ay - cy)
      elseif direction == "right" then primary, secondary = cx - ax, math.abs(ay - cy)
      elseif direction == "up" then primary, secondary = ay - cy, math.abs(ax - cx)
      elseif direction == "down" then primary, secondary = cy - ay, math.abs(ax - cx)
      else return nil end
      if primary > 0 then
        local overlap
        if direction == "left" or direction == "right" then
          overlap = candidate.position.y < source.position.y + source.size.y
            and source.position.y < candidate.position.y + candidate.size.y
        else
          overlap = candidate.position.x < source.position.x + source.size.x
            and source.position.x < candidate.position.x + candidate.size.x
        end
        local score = (overlap and 0 or 1e12) + primary * primary + secondary * secondary
        if not best_score or score < best_score then best, best_score = candidate, score end
      end
    end
  end
  return best
end

function M.focus_direction(direction)
  local neighbor = M.neighbor(M.active_pane, direction)
  return neighbor and M.focus(neighbor) or nil
end

function M.rotate_group_clockwise(target)
  local pane = M.find(target or M.active_pane)
  local group = pane and pane.group
  if not group then return false end

  local ordered = layout.leaves(group.root)
  if #ordered < 2 then return false end

  local slots = {}
  local min_x, min_y, max_x, max_y
  local min_cx, min_cy, max_cx, max_cy
  for index, member in ipairs(ordered) do
    local x, y = member.position.x, member.position.y
    local w, h = member.size.x, member.size.y
    if type(x) ~= "number" or type(y) ~= "number"
    or type(w) ~= "number" or type(h) ~= "number" then
      return false
    end
    local cx, cy = x + w / 2, y + h / 2
    slots[#slots + 1] = { pane = member, cx = cx, cy = cy, index = index }
    min_x, min_y = math.min(min_x or x, x), math.min(min_y or y, y)
    max_x, max_y = math.max(max_x or x + w, x + w), math.max(max_y or y + h, y + h)
    min_cx, min_cy = math.min(min_cx or cx, cx), math.min(min_cy or cy, cy)
    max_cx, max_cy = math.max(max_cx or cx, cx), math.max(max_cy or cy, cy)
  end

  local center_x, center_y = (min_x + max_x) / 2, (min_y + max_y) / 2
  local epsilon = 0.001
  if max_cy - min_cy <= epsilon then
    table.sort(slots, function(a, b)
      return a.cx == b.cx and a.index < b.index or a.cx < b.cx
    end)
  elseif max_cx - min_cx <= epsilon then
    table.sort(slots, function(a, b)
      return a.cy == b.cy and a.index < b.index or a.cy < b.cy
    end)
  else
    local function vector(slot)
      return center_y - slot.cy, slot.cx - center_x
    end
    local function second_half(x, y)
      return y < 0 or (y == 0 and x < 0)
    end
    table.sort(slots, function(a, b)
      local ax, ay = vector(a)
      local bx, by = vector(b)
      local a_second, b_second = second_half(ax, ay), second_half(bx, by)
      if a_second ~= b_second then return not a_second end
      local cross = ax * by - ay * bx
      if math.abs(cross) > epsilon then return cross > 0 end
      local ad, bd = ax * ax + ay * ay, bx * bx + by * by
      if ad ~= bd then return ad < bd end
      return a.index < b.index
    end)
  end

  local source_for_slot = {}
  for index, slot in ipairs(slots) do
    local destination = slots[index % #slots + 1]
    source_for_slot[destination.pane] = slot.pane
  end
  local rotated = {}
  for index, slot_pane in ipairs(ordered) do
    rotated[index] = source_for_slot[slot_pane]
  end
  layout.reorder(group.root, rotated)
  if group.root.rect then layout.update_rects(group.root, group.root.rect) end
  M.visible_group_value = group
  after_mutation("rotated Pane Group clockwise " .. group.id)
  return true
end

local function remove_group(group)
  local index = group_index(group)
  if index then table.remove(M.groups, index) end
  M.groups_by_id[group.id] = nil
end

local function remove_from_group(pane)
  local group = pane.group
  group.root = layout.remove(group.root, pane)
  pane.group = nil
  if not group.root then remove_group(group) end
  return group
end

local function check_move(source_target, destination_target, direction)
  local source = M.find(source_target)
  local destination = M.find(destination_target)
  if not source or not destination then return nil, "invalid source or target Pane" end
  if source == destination then return nil, "source and target Pane are the same" end
  if direction ~= "left" and direction ~= "right"
    and direction ~= "up" and direction ~= "down" then
    return nil, "invalid Pane move direction"
  end
  return source, destination
end

---Split the destination Pane in `direction` and put the source Pane there.
function M.move(source_target, destination_target, direction)
  local source, destination = check_move(source_target, destination_target, direction)
  if not source then return nil, destination end
  local destination_group = destination.group
  remove_from_group(source)
  source.group = destination_group
  destination_group.root = layout.split(destination_group.root, destination, direction, source)
  M.active_pane = source
  M.visible_group_value = destination_group
  focus_view(source)
  after_mutation(string.format("moved %s %s of %s", source.id, direction, destination.id))
  return source
end

---Put the source Pane before ("left", "up") or after ("right", "down") the destination in Pane order.
---In one Pane Group the layout keeps its shape. Across Pane Groups this is a move.
function M.reorder(source_target, destination_target, direction)
  local source, destination = check_move(source_target, destination_target, direction)
  if not source then return nil, destination end
  local destination_group = destination.group
  if source.group == destination_group then
    local ordered = layout.leaves(destination_group.root)
    local source_index, destination_index
    for i, pane in ipairs(ordered) do
      if pane == source then source_index = i end
      if pane == destination then destination_index = i end
    end
    table.remove(ordered, source_index)
    if source_index < destination_index then destination_index = destination_index - 1 end
    local insertion = (direction == "left" or direction == "up")
      and destination_index or destination_index + 1
    table.insert(ordered, insertion, source)
    layout.reorder(destination_group.root, ordered)
    layout.rebalance(destination_group.root,
      (direction == "left" or direction == "right") and "x" or "y")
    M.active_pane = source
    M.visible_group_value = destination_group
    focus_view(source)
    after_mutation(string.format("reordered %s %s of %s", source.id, direction, destination.id))
    return source
  end
  return M.move(source, destination, direction)
end

function M.swap(source_target, destination_target)
  local source = M.find(source_target)
  local destination = M.find(destination_target)
  if not source or not destination then return nil, "invalid source or target Pane" end
  if source == destination then return source end

  local source_group = source.group
  local destination_group = destination.group
  local source_order = layout.leaves(source_group.root)
  local destination_order = source_group == destination_group
    and source_order or layout.leaves(destination_group.root)
  local source_index, destination_index
  for index, pane in ipairs(source_order) do
    if pane == source then source_index = index end
    if pane == destination then destination_index = index end
  end
  if source_group ~= destination_group then
    for index, pane in ipairs(destination_order) do
      if pane == destination then destination_index = index break end
    end
  end
  assert(source_index and destination_index, "Pane swap target is missing from its layout")

  source_order[source_index] = destination
  destination_order[destination_index] = source
  layout.reorder(source_group.root, source_order)
  if source_group ~= destination_group then
    layout.reorder(destination_group.root, destination_order)
    source.group = destination_group
    destination.group = source_group
  end
  if source_group.root.rect then layout.update_rects(source_group.root, source_group.root.rect) end
  if destination_group ~= source_group and destination_group.root.rect then
    layout.update_rects(destination_group.root, destination_group.root.rect)
  end

  M.active_pane = source
  M.visible_group_value = source.group
  focus_view(source)
  after_mutation(string.format("swapped %s with %s", source.id, destination.id))
  return source
end

function M.detach(target)
  local pane = M.find(target)
  if not pane then return nil, "invalid Pane" end
  if #layout.leaves(pane.group.root) == 1 then return pane end
  local old_group = remove_from_group(pane)
  local group = create_group(pane, 1)
  group.snoozed = old_group.snoozed
  M.active_pane = pane
  M.visible_group_value = group
  focus_view(pane)
  after_mutation("detached " .. pane.id)
  if old_group.tab_group then M.set_tab_group({pane}, old_group.tab_group, true) end
  return pane
end

-- The Pane joins the destination's Tab Group, unless `tab_group` names another one or is false for none.
function M.move_to_group_boundary(source_target, destination_target, placement, tab_group)
  local source = M.find(source_target)
  local destination = M.find(destination_target)
  if not source or not destination then return nil, "invalid source or target Pane" end
  if placement ~= "before" and placement ~= "after" then
    return nil, "invalid Pane Group boundary"
  end
  local source_group = source.group
  local destination_group = destination.group
  if tab_group == nil then tab_group = destination_group.tab_group end
  tab_group = tab_group or nil
  if source_group == destination_group and #layout.leaves(source_group.root) == 1
      and source_group.tab_group == tab_group then
    return source
  end

  local singleton = #layout.leaves(source_group.root) == 1
  if source_group == destination_group and singleton then
    -- Only the Tab Group changes.
    source_group.tab_group = tab_group
    after_mutation("moved " .. source.id .. " between Tab Groups")
    return source
  end
  if singleton then
    local index = assert(group_index(source_group), "source Pane Group is not registered")
    table.remove(M.groups, index)
  else
    remove_from_group(source)
  end

  local destination_index = assert(
    group_index(destination_group), "destination Pane Group is not registered"
  )
  local insertion = destination_index + (placement == "after" and 1 or 0)
  if singleton then
    source_group.tab_group = tab_group
    table.insert(M.groups, insertion, source_group)
  else
    create_group(source, insertion, tab_group).snoozed = source_group.snoozed
  end
  M.active_pane = source
  M.visible_group_value = source.group
  focus_view(source)
  after_mutation(string.format(
    "moved %s %s group %s", source.id, placement, destination_group.id
  ))
  return source
end

function M.tab_groups_changed(reason) after_mutation(reason) end

-- Moves Pane Groups to the end of the Tab Group `id`, or to its start with `first`, or for nil out of theirs, to the
-- place after it. The splits stay. Focus does not change.
function M.set_tab_group(targets, id, first)
  local blocks, moving = tab_blocks(), {}
  local destination
  for _, block in ipairs(blocks) do if id and block.tab_group and block.tab_group.id == id then destination = block end end
  if id and not destination then return nil, "Tab Group not found" end
  for _, target in ipairs(targets) do
    local pane = M.find(target)
    if not pane then return nil, "invalid Pane" end
    moving[pane.group] = pane.group.tab_group ~= id or nil
  end
  for index = #blocks, 1, -1 do
    local block, kept, moved = blocks[index], {}, {}
    for _, group in ipairs(block.groups) do
      if moving[group] then moved[#moved + 1] = group else kept[#kept + 1] = group end
    end
    if #moved > 0 and id then
      block.groups = kept
      if #kept == 0 and not block.tab_group then table.remove(blocks, index) end
    elseif #moved > 0 then
      block.groups = kept
      for offset, group in ipairs(moved) do
        group.tab_group = nil
        table.insert(blocks, index + offset, {groups = {group}})
      end
    end
  end
  if id then
    -- In Tab order, whatever block each one came from.
    local place = first and 1 or #destination.groups + 1
    for _, group in ipairs(M.groups) do
      if moving[group] then
        group.tab_group = id
        table.insert(destination.groups, place, group)
        place = place + 1
      end
    end
  end
  arrange_tabs(blocks)
  after_mutation("changed Tab Group " .. tostring(id))
  return true
end

-- Takes `target` out of its split and puts it at the end of the Tab Group `id`, as a drop on the group's row does.
function M.move_to_tab_group(target, id)
  local pane = M.find(target)
  if not pane then return nil, "invalid Pane" end
  if #layout.leaves(pane.group.root) > 1 then
    local index = group_index(pane.group)
    local old_group = remove_from_group(pane)
    create_group(pane, index + 1, old_group.tab_group).snoozed = old_group.snoozed
  end
  local moved, err = M.set_tab_group({pane}, id)
  if not moved then return nil, err end
  M.focus(pane)
  return pane
end

-- Moves the complete Tab Group `id` before or after the block of `anchor`, a Pane ID or a Tab Group ID. Without an
-- anchor, it goes to the end.
function M.move_tab_group(id, anchor, side)
  local blocks, source = tab_blocks(), nil
  for index, block in ipairs(blocks) do
    if block.tab_group and block.tab_group.id == id then source = table.remove(blocks, index); break end
  end
  if not source then return nil, "Tab Group not found" end
  local pane, place = M.find(anchor), not anchor and #blocks + 1 or nil
  for index, block in ipairs(blocks) do
    local found = block.tab_group and block.tab_group.id == anchor
    for _, group in ipairs(block.groups) do found = found or pane ~= nil and pane.group == group end
    if found then place = index + (side == "after" and 1 or 0) end
  end
  if not place then return nil, "anchor not found" end
  table.insert(blocks, place, source)
  arrange_tabs(blocks)
  after_mutation("moved Tab Group " .. id)
  return true
end

---Sorts the Tabs again when one works in another branch than before.
function M.sort_branches()
  if not M.trees then return end
  for _, group in ipairs(M.groups) do
    if not group.tab_group then
      local pane = first_pane(group)
      if pane.sorted_branch ~= M.branch(pane) then return after_mutation("changed branches") end
    end
  end
end

---Sets the checkouts of the Project, or nil without a known repository.
function M.set_trees(trees)
  local first = trees and not M.trees
  M.trees = trees
  -- A Tab Group moves after the branches also when no Tab has one.
  if first then after_mutation("found branches") else M.sort_branches() end
end

---Moves all Tabs of the branch of `target` before or after those of the branch of `anchor`. The main branch stays first.
function M.move_branch(target, anchor, side)
  target, anchor = M.find(target), M.find(anchor)
  local branch = target and M.branch(target)
  if not branch or not anchor or M.branch(anchor) == branch then return nil, "invalid branch" end
  local blocks, source, place = {}, {}, nil
  for _, block in ipairs(tab_blocks()) do
    local list = block_branch(block) == branch and source or blocks
    list[#list + 1] = block
  end
  for index, block in ipairs(blocks) do
    if not block.tab_group and block_branch(block) == M.branch(anchor) then
      place = side == "after" and index + 1 or place or index
    end
  end
  if not place then return nil, "anchor not found" end
  for offset, block in ipairs(source) do table.insert(blocks, place + offset - 1, block) end
  arrange_tabs(blocks)
  after_mutation("moved branch " .. branch)
  return true
end

function M.drop_target_at(x, y)
  local group = M.visible_group_value
  local pane = group and layout.pane_at(group.root, x, y)
  if not pane then return nil end
  local left = (x - pane.position.x) / math.max(1, pane.size.x)
  local top = (y - pane.position.y) / math.max(1, pane.size.y)
  local distances = {
    { "left", left }, { "right", 1 - left },
    { "up", top }, { "down", 1 - top },
  }
  table.sort(distances, function(a, b) return a[2] < b[2] end)
  if distances[1][2] > 0.25 then return pane, "center" end
  return pane, distances[1][1]
end

function M.drop(source, x, y)
  local destination, direction = M.drop_target_at(x, y)
  if not destination then return nil, "no Pane drop target" end
  if direction == "center" then
    return M.swap(source, destination)
  end
  return M.move(source, destination, direction)
end

local function call_lifecycle(view, method, ...)
  if view and view[method] then view[method](view, ...) end
end

local function navigation_history_module()
  return package.loaded["core.navigation_history"]
end

local function flush_pending_edit(view)
  local navigation_history = navigation_history_module()
  if navigation_history and navigation_history.flush_edit then
    navigation_history.flush_edit(view, nil, true)
  end
end

local function has_pending_edit(view)
  local navigation_history = navigation_history_module()
  return navigation_history and navigation_history.has_pending_edit
    and navigation_history.has_pending_edit(view) or false
end

local function log_navigation_history(pane, action)
  quiet(
    "Navigation History: pane=%s action=%s index=%d length=%d view=%s",
    pane.id, action, pane.history.index, #pane.history.entries,
    tostring(pane.current_view)
  )
end

local function set_history_index(pane, index, opts)
  local history = pane.history
  if index < 1 or index > #history.entries then return nil end
  if index == history.index and not (opts and opts.restore_current) then return pane.current_view end
  local old = pane.current_view
  local next_view = history.entries[index].view
  if old ~= next_view and old.can_suspend and old:can_suspend() == false
      and not M.constraint(pane) then
    local entry = history.entries[index]
    local result
    local function approved()
      if not M.contains(pane) or pane.current_view ~= old then return end
      local found = false
      for _, candidate in ipairs(history.entries) do
        if candidate == entry then found = true; break end
      end
      if not found then return end
      quiet("Navigation History: closing non-suspendable View in %s before traversal", pane.id)
      if not M.close_view(pane, { view = old, keep_pane = true, force = true, focus = false }) then return end
      for target, candidate in ipairs(history.entries) do
        if candidate == entry then
          result = set_history_index(pane, target, { restore_current = true, focus = not opts or opts.focus })
          return
        end
      end
    end
    if old.can_close then old:can_close(approved) else approved() end
    return result
  end
  if old ~= next_view then
    history.entries[history.index].state = capture_navigation_state(old)
  end
  if old ~= next_view then call_lifecycle(old, "on_suspend") end
  history.index = index
  pane.current_view = next_view
  restore_navigation_state(next_view, history.entries[index].state, {
    animate_scroll = old == next_view,
  })
  log_navigation_history(pane, "traverse")
  if old ~= next_view then call_lifecycle(next_view, "on_resume") end
  if not opts or opts.focus ~= false then M.focus(pane) end
  after_mutation("navigated " .. pane.id)
  return pane.current_view
end

-- Resolve by entry identity so an old picker cannot activate a replacement entry.
local function resolve_history_entry(target, entry)
  local pane = M.find(target)
  if not pane then return nil, "The source Pane is no longer available" end
  for index, candidate in ipairs(pane.history.entries) do
    if candidate == entry then
      return pane, index
    end
  end
  return nil, "The Navigation Place is no longer available"
end

function M.go_to_history_entry(target, entry)
  local pane, index = resolve_history_entry(target, entry)
  if not pane then return nil, index end
  return set_history_index(pane, index, { restore_current = true })
end

---Copy a saved Navigation Place into a new Pane Group without changing its source.
function M.copy_history_entry(target, entry)
  local source, err = resolve_history_entry(target, entry)
  if not source then return nil, err end
  if not entry.view.duplicate then return nil, "This View does not support copying" end
  return M.create { factory = function()
    local copy = entry.view:duplicate()
    if not copy or copy == entry.view then error("This View does not support copying", 0) end
    restore_navigation_state(copy, entry.state)
    return copy
  end }
end

local function history_has_view(pane, view)
  for _, entry in ipairs(pane.history.entries) do
    if entry.view == view then return true end
  end
  return false
end

local function history_view_index(pane, view)
  local current = pane.history.index
  for index = current, 1, -1 do
    if pane.history.entries[index].view == view then return index end
  end
  for index = current + 1, #pane.history.entries do
    if pane.history.entries[index].view == view then return index end
  end
end

local function retained_view_index(pane, view)
  for index, candidate in ipairs(pane.retained_views or {}) do
    if candidate == view then return index end
  end
end

local function retain_view(pane, view)
  if not retained_view_index(pane, view) then
    pane.retained_views[#pane.retained_views + 1] = view
  end
end

local function unretain_view(pane, view)
  local index = retained_view_index(pane, view)
  if index then table.remove(pane.retained_views, index) end
  return index ~= nil
end

local function discard_retained_view(pane, index)
  local view = table.remove(pane.retained_views, index)
  if not view or history_has_view(pane, view) then return view end
  release_view(pane, view)
  if view.on_history_discarded then
    view:on_history_discarded()
  else
    call_lifecycle(view, "on_close")
  end
  return view
end

local function discard_entry(pane, index, retain_if_unreferenced)
  local entry = table.remove(pane.history.entries, index)
  if not entry then return end
  if index <= pane.history.index then pane.history.index = pane.history.index - 1 end
  local referenced = history_has_view(pane, entry.view)
  if not referenced and retain_if_unreferenced then retain_view(pane, entry.view) end
  if not referenced and not retained_view_index(pane, entry.view) then
    release_view(pane, entry.view)
    if entry.view.on_history_discarded then
      entry.view:on_history_discarded()
    else
      call_lifecycle(entry.view, "on_close")
    end
  end
end

local function can_trim_history_view(view)
  if view.can_discard_from_history then return view:can_discard_from_history() end
  if view.buffer and view.buffer.is_dirty and view.buffer:is_dirty() then return false end
  return not view.history_protected
end

function M.prune_history(target)
  local pane = M.find(target)
  if not pane then return 0 end
  local removed = 0
  for index = #(pane.retained_views or {}), 1, -1 do
    local view = pane.retained_views[index]
    if (view.is_stale and view:is_stale()) or can_trim_history_view(view) then
      discard_retained_view(pane, index)
      removed = removed + 1
    end
  end
  for i = #pane.history.entries, 1, -1 do
    local view = pane.history.entries[i].view
    if i ~= pane.history.index and view.is_stale and view:is_stale() then
      discard_entry(pane, i)
      removed = removed + 1
    end
  end
  local counts = {}
  for _, entry in ipairs(pane.history.entries) do
    counts[entry.view] = (counts[entry.view] or 0) + 1
  end
  local index = 1
  while index <= #pane.history.entries do
    local view = pane.history.entries[index].view
    if index ~= pane.history.index and counts[view] > pane.history.limit then
      discard_entry(pane, index)
      counts[view] = counts[view] - 1
      removed = removed + 1
    else
      index = index + 1
    end
  end
  pane.current_view = pane.history.entries[pane.history.index].view
  if removed > 0 then log_navigation_history(pane, "prune") end
  return removed
end

local function collect_owned_views(pane)
  local result = {}
  local seen = {}
  for _, entry in ipairs(pane.history.entries) do
    if not seen[entry.view] then
      seen[entry.view] = true
      result[#result + 1] = entry.view
    end
  end
  for _, view in ipairs(pane.retained_views or {}) do
    if not seen[view] then
      seen[view] = true
      result[#result + 1] = view
    end
  end
  return result
end

function M.is_disposable(target, next_view)
  local pane = M.find(target)
  if not pane or #pane.history.entries ~= 1 or #(pane.retained_views or {}) ~= 0 then
    return false
  end
  local view = pane.current_view
  return view and view.is_disposable and view:is_disposable(next_view) or false
end

function M.move_and_merge(source_target, destination_target)
  local source = M.find(source_target)
  local destination = M.find(destination_target)
  if not source or not destination then return false, "invalid source or destination Pane" end
  if source == destination then return false, "source and destination Pane are the same" end
  if not M.accepts(destination, source.current_view) then
    return nil, "Pane owners are incompatible"
  end
  local disposable = M.is_disposable(destination)
  local current = destination.current_view
  if not disposable and current.can_suspend and current:can_suspend() == false then
    quiet("Pane merge: %s cannot suspend its Current View", destination.id)
    return nil, "Destination View cannot be suspended"
  end

  source.history.entries[source.history.index].state = capture_navigation_state(source.current_view)
  destination.history.entries[destination.history.index].state =
    capture_navigation_state(destination.current_view)

  local destination_entries = destination.history.entries
  if disposable then
    local placeholder = destination.current_view
    call_lifecycle(placeholder, "on_suspend")
    release_view(destination, placeholder)
    call_lifecycle(placeholder, "on_close")
    destination_entries = {}
  else
    call_lifecycle(destination.current_view, "on_suspend")
  end

  local destination_count = #destination_entries
  for _, view in ipairs(collect_owned_views(source)) do
    release_view(source, view)
    claim_view(destination, view)
  end
  for _, entry in ipairs(source.history.entries) do
    destination_entries[#destination_entries + 1] = entry
  end
  for _, view in ipairs(source.retained_views or {}) do
    if not retained_view_index(destination, view) then
      destination.retained_views[#destination.retained_views + 1] = view
    end
  end

  destination.history.entries = destination_entries
  destination.history.index = destination_count + source.history.index
  destination.history.limit = math.max(
    destination.history.limit, source.history.limit
  )
  destination.current_view = source.current_view

  remove_from_group(source)
  M.panes_by_id[source.id] = nil
  source.history = { entries = {}, index = 0, limit = source.history.limit }
  source.retained_views = {}
  source.current_view = nil

  M.active_pane = destination
  M.visible_group_value = destination.group
  focus_view(destination)
  log_navigation_history(destination, "move-and-merge")
  after_mutation(string.format("moved and merged %s into %s", source.id, destination.id))
  return destination
end

---Return each live View owned by a Pane once.
---This includes protected Views retained outside the current Navigation History branch.
function M.views(target)
  local pane = M.find(target)
  if not pane then return {} end
  M.prune_history(pane)
  return collect_owned_views(pane)
end

function M.history_length(target)
  local pane = M.find(target)
  return pane and #pane.history.entries or 0
end

local function find_repeated_places(keys)
  for length = 1, math.floor(#keys / 2) do
    for start = 1, #keys - 2 * length + 1 do
      local matches = true
      for offset = 0, length - 1 do
        if keys[start + offset] ~= keys[start + length + offset] then
          matches = false
          break
        end
      end
      if matches then return start, length end
    end
  end
end

local function compress_navigation_repetitions(pane)
  local history = pane.history
  local view = pane.current_view
  local first, last = history.index, history.index
  while first > 1 and history.entries[first - 1].view == view do first = first - 1 end
  while last < #history.entries and history.entries[last + 1].view == view do last = last + 1 end
  local keys = {}
  for index = first, last do
    local entry = history.entries[index]
    local state = entry.state
    local line, col = navigation_position(state)
    -- Compare exact caret positions for now. We may use nearby-position matching later.
    -- Views without carets compare their complete navigation state.
    keys[#keys + 1] = entry.no_merge and entry or line and col and (line .. ":" .. col)
      or navigation_state_key(view, state)
  end
  local removed = 0
  while true do
    local start, length = find_repeated_places(keys)
    if not start then break end
    local index = first + start - 1
    -- Keep the later copy and map the current place to it before removing entries.
    if history.index >= index and history.index < index + length then
      history.index = history.index + length
    end
    for _ = 1, length do
      discard_entry(pane, index)
      table.remove(keys, start)
    end
    removed = removed + length
  end
  if removed > 0 then
    quiet("Navigation History: pane=%s compressed repeated places removed=%d", pane.id, removed)
  end
end

local function matches_navigation_place(entry, view, state, opts)
  if not entry or entry.no_merge or entry.view ~= view then return false end
  if navigation_state_key(view, entry.state) == navigation_state_key(view, state) then
    return true
  end
  if not opts.nearby_lines or not opts.nearby_columns then return false end
  local old_line, old_col = navigation_position(entry.state)
  local line, col = navigation_position(state)
  if not old_line or not line then return false end
  if opts.kind == "edit" and entry.kind == "edit" then
    return math.abs(old_line - line) <= math.max(
      0, math.floor(tonumber(opts.edit_near_lines) or 1)
    )
  end
  return math.abs(old_line - line) <= opts.nearby_lines
    and (old_line ~= line or math.abs(old_col - col) <= opts.nearby_columns)
end

function M.record_location(target, opts)
  opts = opts or {}
  local pane = M.find(target or M.active_pane)
  if not pane then return false end
  local history = pane.history
  local view = opts.view or pane.current_view
  if view ~= pane.current_view then return false end
  local state = opts.state or capture_navigation_state(view)
  local current = history.entries[history.index]
  -- An exact departure is already saved. Do not add a second copy of it.
  if opts.no_merge and current and current.view == view
      and navigation_state_key(view, current.state) == navigation_state_key(view, state) then
    return false
  end
  if not opts.no_merge and matches_navigation_place(current, view, state, opts) then
    if opts.kind == "edit" or opts.prefer_incoming_state then
      if opts.kind then current.kind = opts.kind end
      current.state = state
      compress_navigation_repetitions(pane)
      log_navigation_history(pane, "update-nearby-place")
      after_mutation("updated nearby location in " .. pane.id)
    end
    return false
  end
  local next_entry = history.entries[history.index + 1]
  if not opts.no_merge and matches_navigation_place(next_entry, view, state, opts) then
    if opts.kind == "edit" or opts.prefer_incoming_state or next_entry.kind ~= "edit" then
      next_entry.state = state
      next_entry.kind = opts.kind or next_entry.kind
    end
    history.index = history.index + 1
    compress_navigation_repetitions(pane)
    log_navigation_history(pane, "merge-forward-place")
    after_mutation("merged forward location in " .. pane.id)
    return false
  end
  local index = history.index + 1
  table.insert(history.entries, index, { view = view, state = state, kind = opts.kind, no_merge = opts.no_merge })
  history.index = index
  compress_navigation_repetitions(pane)
  M.prune_history(pane)
  log_navigation_history(pane, "record-place")
  after_mutation("recorded location in " .. pane.id)
  return true
end

local commit_replacement

function M.present(view, opts)
  opts = opts or {}
  local pane = M.find(opts.pane or M.active_pane)
  if not pane then
    return M.create {
      factory = function() return view end,
      focus = opts.focus,
      history_limit = opts.history_limit,
    }
  end
  local activity_pane = M.pane_for_constraint(M.view_constraint(view))
  if activity_pane then
    if activity_pane ~= pane then quiet("Pane admission: reusing activity Pane %s", activity_pane.id) end
    pane = activity_pane
  end
  flush_pending_edit(pane.current_view)
  local existing = M.pane_for_view(view)
  if existing and existing ~= pane then
    return nil, "View is owned by another Pane"
  end
  if existing == pane and opts.reuse then
    local index = history_view_index(pane, view)
    if index then
      if index ~= pane.history.index then
        set_history_index(pane, index, opts)
        return pane
      end
      if opts.focus ~= false then M.focus(pane) end
      return pane
    end
  end
  local current = pane.current_view
  local suspendable = not current.can_suspend or current:can_suspend() ~= false
  local blocked = current.can_open_view and not current:can_open_view(view)
  if current ~= view and (blocked or not M.accepts(pane, view)) then
    if existing then return nil, "View is owned by an incompatible Pane" end
    quiet("Pane admission: opening a new group instead of using %s (opening blocked=%s)", pane.id, tostring(blocked))
    return M.create {
      factory = function() return view end, tab_group = pane.group.tab_group,
      focus = opts.focus, history_limit = opts.history_limit,
    }
  end
  local disposable = not opts.keep_history and M.is_disposable(pane, view)
  local disposable_replacement = disposable
    and (not M.constraint(pane) or M.constraint(pane) ~= M.view_constraint(view))
  if current ~= view and (disposable_replacement or not suspendable) then
    if not existing then
      local committed = false
      local function approved()
        if not M.contains(pane) or pane.current_view ~= current then return end
        commit_replacement(pane, current, view, opts)
        committed = true
      end
      if opts.force or not current.can_close then approved() else current:can_close(approved) end
      if committed then return pane end
      return nil, "View replacement is pending or was canceled"
    end
    return nil, "Current View cannot suspend"
  end
  if existing == pane and current == view then
    M.record_location(pane)
    if opts.focus ~= false then M.focus(pane) end
    return pane
  end

  local history = pane.history
  history.entries[history.index].state = capture_navigation_state(pane.current_view)
  call_lifecycle(pane.current_view, "on_suspend")
  unretain_view(pane, view)
  claim_view(pane, view)
  local index = history.index + 1
  table.insert(history.entries, index, {
    view = view,
    state = capture_navigation_state(view),
  })
  history.index = index
  pane.current_view = view
  call_lifecycle(view, "on_resume")
  M.prune_history(pane)
  log_navigation_history(pane, "present")
  if opts.focus ~= false then M.focus(pane) end
  after_mutation("presented View in " .. pane.id)
  return pane
end

local function construct_view(factory)
  local ok, view = pcall(factory)
  if not ok then return nil, view end
  if not view then return nil, "View factory returned nil" end
  return view
end

local function insert_history_transfer(history, insertion, transfer)
  for offset, entry in ipairs(transfer.entries) do
    table.insert(history.entries, insertion + offset - 1, entry)
  end
  history.index = insertion + transfer.index - 1
end

commit_replacement = function(pane, old, view, opts, transfer)
  local history = pane.history
  local insertion = history.index
  local kept = {}
  for _, entry in ipairs(history.entries) do
    if entry.view ~= old then kept[#kept + 1] = entry end
  end
  insertion = math.max(1, math.min(insertion, #kept + 1))
  history.entries = kept
  claim_view(pane, view)
  if transfer then
    insert_history_transfer(history, insertion, transfer)
  else
    table.insert(kept, insertion, { view = view, state = capture_navigation_state(view) })
    history.index = insertion
  end
  pane.current_view = view
  restore_navigation_state(view, history.entries[history.index].state)
  release_view(pane, old)
  call_lifecycle(old, "on_close")
  call_lifecycle(view, "on_resume")
  if not opts or opts.focus ~= false then M.focus(pane) end
  after_mutation("replaced View in " .. pane.id)
  return pane
end

local function detach_current_view_for_move(source)
  local view = source.current_view
  local history = source.history
  history.entries[history.index].state = capture_navigation_state(view)
  local first, last = history.index, history.index
  while first > 1 and history.entries[first - 1].view == view do first = first - 1 end
  while last < #history.entries and history.entries[last + 1].view == view do last = last + 1 end
  local transfer = { view = view, entries = {}, index = history.index - first + 1 }
  for index = first, last do transfer.entries[#transfer.entries + 1] = history.entries[index] end

  call_lifecycle(view, "on_suspend")
  unretain_view(source, view)

  local has_separate_region = false
  for index, entry in ipairs(history.entries) do
    if (index < first or index > last) and entry.view == view then
      has_separate_region = true
      break
    end
  end
  local duplicate
  if has_separate_region and view.duplicate then
    local ok, candidate = pcall(view.duplicate, view)
    if ok and candidate and candidate ~= view then
      duplicate = candidate
      claim_view(source, duplicate)
    elseif not ok then
      quiet("View duplication failed while moving history: %s", tostring(candidate))
    end
  end

  local kept = {}
  local before = 0
  for index, entry in ipairs(history.entries) do
    if index < first or index > last then
      if entry.view == view then
        if duplicate then
          entry = { view = duplicate, state = entry.state, kind = entry.kind }
        else
          entry = nil
        end
      end
      if entry then
        kept[#kept + 1] = entry
        if index < first then before = before + 1 end
      end
    end
  end
  history.entries = kept
  history.index = math.min(#kept, math.max(1, before))

  if #kept == 0 and #source.retained_views > 0 then
    local fallback = table.remove(source.retained_views)
    kept[1] = { view = fallback, state = capture_navigation_state(fallback) }
    history.index = 1
  end

  release_view(source, view)
  if #kept > 0 then
    source.current_view = kept[history.index].view
    restore_navigation_state(
      source.current_view, kept[history.index].state
    )
    call_lifecycle(source.current_view, "on_resume")
  else
    remove_from_group(source)
    M.panes_by_id[source.id] = nil
    source.current_view = nil
    history.index = 0
  end
  return transfer
end

local function present_history_transfer(pane, transfer, opts)
  local history = pane.history
  history.entries[history.index].state = capture_navigation_state(pane.current_view)
  call_lifecycle(pane.current_view, "on_suspend")
  claim_view(pane, transfer.view)
  local insertion = history.index + 1
  insert_history_transfer(history, insertion, transfer)
  pane.current_view = transfer.view
  restore_navigation_state(transfer.view, history.entries[history.index].state)
  call_lifecycle(transfer.view, "on_resume")
  M.prune_history(pane)
  log_navigation_history(pane, "move-view")
  if not opts or opts.focus ~= false then M.focus(pane) end
  after_mutation("moved View history into " .. pane.id)
  return pane
end

local function create_identity_from_transfer(transfer, opts)
  local pane = create_identity(transfer.view, opts)
  pane.history.entries = transfer.entries
  pane.history.index = transfer.index
  pane.current_view = transfer.view
  restore_navigation_state(transfer.view, transfer.entries[transfer.index].state)
  return pane
end

---Move a Pane's Current View into an existing Pane.
---The source Pane closes when it owns no other View.
function M.move_current_view(source_target, destination_target, opts)
  opts = opts or {}
  local source = M.find(source_target or M.active_pane)
  local destination = M.find(destination_target)
  if not source or not destination then return nil, "invalid source or destination Pane" end
  if source == destination then return nil, "source and destination Pane are the same" end
  if not M.accepts(destination, source.current_view) then return nil, "Pane owners are incompatible" end
  if M.constraint(source) and #collect_owned_views(source) > 1 then
    return nil, "Move the complete constrained Pane instead"
  end
  flush_pending_edit(source.current_view)

  local old = destination.current_view
  local suspendable = not old.can_suspend or old:can_suspend() ~= false
  local result
  local function approved()
    if not M.contains(source) or not M.contains(destination) then return end
    local transfer = detach_current_view_for_move(source)
    local moved = transfer.view
    if suspendable then
      present_history_transfer(destination, transfer, opts)
      result = moved
    else
      commit_replacement(destination, old, moved, opts, transfer)
      result = moved
    end
  end
  if suspendable or opts.force or not old.can_close then
    approved()
  else
    old:can_close(approved)
  end
  return result, result and nil or "View move is pending or was canceled"
end

---Move a Pane's Current View into a new split next to that Pane.
---The source Pane reveals another owned View or receives a replacement View.
function M.move_current_view_to_split(source_target, direction, opts)
  opts = opts or {}
  local source = M.find(source_target or M.active_pane)
  if not source then return nil, "invalid source Pane" end
  if M.constraint(source) and #collect_owned_views(source) > 1 then
    return nil, "Move the complete constrained Pane instead"
  end
  if direction ~= "left" and direction ~= "right"
      and direction ~= "up" and direction ~= "down" then
    return nil, "invalid split direction"
  end
  flush_pending_edit(source.current_view)

  if #collect_owned_views(source) == 1 then
    local replacement, err = make_view { factory = opts.replacement_factory }
    if not replacement then return nil, err end
    claim_view(source, replacement)
    source.retained_views[#source.retained_views + 1] = replacement
  end

  local transfer = detach_current_view_for_move(source)
  local moved = transfer.view
  local destination = create_identity_from_transfer(transfer, opts)
  destination.group = source.group
  source.group.root = layout.split(source.group.root, source, direction, destination)
  M.active_pane = destination
  M.visible_group_value = source.group
  call_lifecycle(moved, "on_resume")
  if opts.focus ~= false then focus_view(destination) end
  after_mutation(string.format(
    "moved Current View from %s into split %s %s", source.id, direction, destination.id
  ))
  return destination
end

---Move a Pane's Current View into a new singleton Pane Group.
function M.move_current_view_to_new_group(source_target, opts)
  opts = opts or {}
  local source = M.find(source_target or M.active_pane)
  if not source then return nil, "invalid source Pane" end
  if M.constraint(source) and #collect_owned_views(source) > 1 then
    return nil, "Move the complete constrained Pane instead"
  end
  flush_pending_edit(source.current_view)
  local tab_group = source.group.tab_group
  local transfer = detach_current_view_for_move(source)
  local moved = transfer.view
  local destination = create_identity_from_transfer(transfer, opts)
  local group = create_group(destination, 1)
  M.active_pane = destination
  M.visible_group_value = group
  call_lifecycle(moved, "on_resume")
  if opts.focus ~= false then focus_view(destination) end
  after_mutation(string.format("moved Current View from %s into %s", source.id, destination.id))
  if tab_group then M.set_tab_group({destination}, tab_group, true) end
  return destination
end

function M.replace_view(target, factory, opts)
  opts = opts or {}
  local pane = M.find(target or opts.pane or M.active_pane)
  if not pane then return nil, "invalid target Pane" end
  assert(type(factory) == "function", "View replacement requires a factory")
  local view, err = construct_view(factory)
  if not view then return nil, err end
  local placed, present_err = M.present(view, {
    pane = pane, focus = opts.focus, force = opts.force,
    history_limit = opts.history_limit,
  })
  return placed and view or nil, present_err
end

function M.place(factory, opts)
  opts = opts or {}
  local placement = opts.placement or "current"
  local starting = M.active_pane
  local explicit = opts.pane ~= nil
  local target = M.find(opts.pane or M.active_pane)
  if explicit and not target then return nil, "invalid target Pane" end
  local view, pane, err
  if placement == "current" then
    if target then
      view, err = M.replace_view(target, factory, opts)
      pane = view and M.pane_for_view(view) or nil
    else
      pane, err = M.create { factory = factory, focus = opts.focus }
      view = pane and pane.current_view or nil
    end
  elseif placement == "new" or placement == "split" then
    if placement == "split" and not target then return nil, "split placement requires a target Pane" end
    view, err = construct_view(factory)
    if view then
      local activity_pane = M.pane_for_constraint(M.view_constraint(view))
      if activity_pane then
        pane, err = M.present(view, { pane = activity_pane, focus = opts.focus })
      elseif placement == "split" then
        pane, err = M.split(target, opts.direction or "right", {
          factory = function() return view end, focus = opts.focus, ratio = opts.ratio,
        })
      else
        pane, err = M.create { factory = function() return view end, focus = opts.focus }
      end
      if not pane then view = nil end
    end
  else
    return nil, "invalid View placement"
  end
  if view and opts.preserve_focus and starting and M.contains(starting) then M.focus(starting) end
  return view, pane or err
end

local function record_departure(view)
  flush_pending_edit(view)
  local navigation_history = navigation_history_module()
  if navigation_history then navigation_history.record_departure(view) end
end

local function navigation_file(view)
  return view.buffer and view.buffer.abs_filename or view
end

local function navigate_history(target, direction, by_file)
  local pane = M.find(target or M.active_pane)
  if not pane then return nil end
  record_departure(pane.current_view)
  M.prune_history(pane)
  local history = pane.history
  local index = history.index + direction
  if by_file then
    index = history.index
    local file = navigation_file(pane.current_view)
    while index + direction >= 1 and index + direction <= #history.entries do
      index = index + direction
      if navigation_file(history.entries[index].view) ~= file then break end
    end
  end
  local current = history.entries[history.index]
  if direction == -1 and (not by_file or index == history.index)
      and current and (current.kind == "edit" or current.kind == "dwell" or history.index == 1)
      and current.view == pane.current_view then
    local live = capture_navigation_state(pane.current_view)
    if navigation_state_key(current.view, current.state)
        ~= navigation_state_key(pane.current_view, live) then
      restore_navigation_state(pane.current_view, current.state, {
        animate_scroll = true,
      })
      log_navigation_history(pane, "return-to-place")
      M.focus(pane)
      after_mutation("returned to recorded location in " .. pane.id)
      return pane.current_view
    end
  end
  if index == history.index then return nil end
  return set_history_index(pane, index)
end

function M.back(target)
  return navigate_history(target, -1)
end

function M.forward(target)
  return navigate_history(target, 1)
end

function M.back_file(target)
  return navigate_history(target, -1, true)
end

function M.forward_file(target)
  return navigate_history(target, 1, true)
end

function M.is_back_available(target)
  local pane = M.find(target or M.active_pane)
  if not pane then return false end
  if has_pending_edit(pane.current_view) then return true end
  if pane.history.index > 1 then return true end
  local current = pane.history.entries[pane.history.index]
  if not (current and (current.kind == "edit" or current.kind == "dwell" or pane.history.index == 1)
      and current.view == pane.current_view) then
    return false
  end
  return navigation_state_key(current.view, current.state)
    ~= navigation_state_key(pane.current_view, capture_navigation_state(pane.current_view))
end

function M.is_forward_available(target)
  local pane = M.find(target or M.active_pane)
  return pane ~= nil and pane.history.index < #pane.history.entries
end

local function nearest_after_removal(old_order, old_index, excluded)
  local start = math.min(old_index, #old_order)
  for index = start, #old_order do
    local pane = old_order[index]
    if pane and not excluded[pane.id] then return pane end
  end
  for index = start - 1, 1, -1 do
    local pane = old_order[index]
    if not excluded[pane.id] then return pane end
  end
end

-- The position that `pane` has, or would have, among the Panes that navigation reaches.
local function navigable_index(pane)
  local index = 1
  for _, member in ipairs(M.ordered()) do
    if member == pane then return index end
    if not member.group.snoozed then index = index + 1 end
  end
  return index
end

-- Automatic focus replacement uses the nearest remaining Pane of the old Pane Group. Without one, it uses the most
-- recent eligible Pane in this Project, then the nearest one. It skips Snoozed Panes and attention marks outside
-- the old Pane Group. `skip` is a Pane of that group that must not take focus. Explicit navigation and View moves
-- use their target.
local function focus_after_removal(group, member_index, old_index, previous_view, attention, skip)
  attention = attention or require("core.pending_panes").local_attention()
  local survivors = group and group.root and not group.snoozed and layout.leaves(group.root) or {}
  local navigable = M.navigable()
  local next_pane = nearest_after_removal(survivors, member_index, skip and { [skip.id] = true } or {})
  if not next_pane then
    local recent, latest = require "core.recent_panes", nil
    for _, pane in ipairs(navigable) do
      if pane ~= skip and not attention[pane.id] then
        local focused = recent.focused_at(pane)
        if focused and (not latest or focused > latest) then
          next_pane, latest = pane, focused
        end
      end
    end
  end
  next_pane = next_pane or nearest_after_removal(navigable, old_index, attention)
  M.active_pane, M.visible_group_value = next_pane, next_pane and next_pane.group
  if next_pane then
    focus_view(next_pane)
  elseif previous_view and core.clear_active_view then
    core.clear_active_view(previous_view)
  end
  quiet("Automatic Pane selection: %s", next_pane and next_pane.id or "Project Launcher")
end

---With keep_pane, close only this View and use a blank Editor if no View remains.
function M.close_view(target, opts)
  opts = opts or {}
  local pane = M.find(target or M.active_pane)
  if not pane then return false end
  local view = opts.view or pane.current_view
  if not opts.keep_pane and M.pane_for_view(view) == pane
      and (view.owns_pane_constraint or M.view_constraint(view) == view)
      and #collect_owned_views(pane) > 1 then
    return M.close(pane, opts)
  end
  local found, other_view = false, false
  for _, candidate in ipairs(collect_owned_views(pane)) do
    if candidate == view then found = true else other_view = true end
  end
  if not found then return false end
  if not other_view and not opts.keep_pane then return M.close(pane, opts) end

  local committed, failure = false, nil
  local function approved()
    if not other_view then
      local replacement, err = make_view()
      if not replacement then failure = err; return end
      unretain_view(pane, view)
      commit_replacement(pane, view, replacement, opts)
      committed = true
      return
    end
    local was_current = pane.current_view == view
    local previous_view = M.pane_for_view(core.active_view) == pane and core.active_view
    if was_current then call_lifecycle(view, "on_suspend") end
    unretain_view(pane, view)
    for index = #pane.history.entries, 1, -1 do
      if pane.history.entries[index].view == view then discard_entry(pane, index) end
    end
    if view.__pane_owner == pane then
      release_view(pane, view)
      call_lifecycle(view, "on_close")
    end
    if #pane.history.entries == 0 then
      local retained = table.remove(pane.retained_views)
      pane.history.entries[1] = { view = retained, state = capture_navigation_state(retained) }
    end
    pane.history.index = common.clamp(pane.history.index, 1, #pane.history.entries)
    pane.current_view = pane.history.entries[pane.history.index].view
    if was_current then call_lifecycle(pane.current_view, "on_resume") end
    if opts.focus ~= false then
      local attention = was_current and pane.current_view.terminal_view
        and require("core.pending_panes").local_attention()
      if attention and attention[pane.id] then
        local member_index
        for index, member in ipairs(layout.leaves(pane.group.root)) do
          if member == pane then member_index = index; break end
        end
        focus_after_removal(pane.group, member_index, navigable_index(pane), previous_view, attention, pane)
      else
        M.focus(pane)
      end
    end
    after_mutation("closed View in " .. pane.id)
    committed = true
  end
  if opts.force or not view.can_close then approved() else view:can_close(approved, opts.close_caller) end
  return committed, failure
end

-- A Pane Group with `snoozed` set holds Snoozed Panes. Pane navigation and Pane numbers skip it.
function M.navigable()
  local result = {}
  for _, group in ipairs(M.groups) do
    if not group.snoozed then
      for _, pane in ipairs(layout.leaves(group.root)) do result[#result + 1] = pane end
    end
  end
  return result
end

function M.is_snoozed(target)
  local pane = M.find(target)
  return pane ~= nil and pane.group.snoozed == true
end

-- Snoozes `target`: it leaves its Pane Group for a new Snoozed one. If it had focus, the shared automatic
-- selection rule chooses another Pane. Without one, the Project Launcher shows.
function M.snooze(target, keep_focus)
  local pane = M.find(target)
  if not pane then return nil, "invalid Pane" end
  if pane.group.snoozed then return pane end
  local old_group, old_index = pane.group, navigable_index(pane)
  local old_members, member_index = layout.leaves(old_group.root), nil
  for index, member in ipairs(old_members) do
    if member == pane then member_index = index end
  end
  if #old_members > 1 then
    remove_from_group(pane)
    create_group(pane, group_index(old_group) + 1, old_group.tab_group)
  end
  pane.group.snoozed = true
  if keep_focus and M.active_pane == pane then
    M.visible_group_value = pane.group
  elseif not keep_focus and (M.active_pane == pane or M.visible_group_value == pane.group) then
    local previous_view = M.pane_for_view(core.active_view) == pane and core.active_view
    focus_after_removal(old_group, member_index, old_index, previous_view)
  end
  after_mutation("snoozed " .. pane.id)
  return pane
end

local function move_group_to_end(group)
  table.remove(M.groups, group_index(group))
  M.groups[#M.groups + 1] = group
end

-- Ends the Snooze of each Pane in `list`, which comes oldest Snooze first. A Pane leaves a Pane Group that keeps a
-- Snoozed Pane, and stays in its Tab Group. A shown group, or one in a Tab Group, stays where it is. Another hidden
-- group with several Panes keeps its layout and goes to the end. The other Panes go to new Pane Groups at the end, at
-- most three side by side in each. Focus does not change.
function M.wake(list)
  local waking, hidden, woken = {}, {}, {}
  for _, target in ipairs(list) do
    local pane = M.find(target)
    if pane and pane.group.snoozed and not waking[pane] then
      waking[pane] = true
      woken[#woken + 1] = pane.id
    end
  end
  for _, id in ipairs(woken) do
    local pane = M.panes_by_id[id]
    local group, stays = pane.group, false
    local members = layout.leaves(group.root)
    for _, member in ipairs(members) do stays = stays or not waking[member] end
    if stays then
      remove_from_group(pane)
      members = {pane}
      create_group(pane, nil, group.tab_group)
      if M.active_pane == pane and M.visible_group_value == group then M.visible_group_value = pane.group end
      group = pane.group
    end
    if group == M.visible_group_value or group.tab_group then group.snoozed = nil
    elseif #members == 1 then hidden[#hidden + 1] = pane
    elseif group.snoozed then
      group.snoozed = nil
      move_group_to_end(group)
    end
  end
  for first = 1, #hidden, 3 do
    local group = hidden[first].group
    group.snoozed = nil
    move_group_to_end(group)
    for index = first + 1, math.min(first + 2, #hidden) do
      local pane = hidden[index]
      remove_from_group(pane)
      pane.group = group
      group.root = layout.split(group.root, hidden[index - 1], "right", pane)
    end
  end
  if #woken > 0 then after_mutation("woke " .. table.concat(woken, ",")) end
  return #woken
end

local function save_closed_pane(pane)
  local snapshot = { views = {}, history = {}, index = pane.history.index, shared_id = pane.shared_id,
    constrained = M.constraint(pane) ~= nil, limit = pane.history.limit, tab_group = pane.group.tab_group }
  local indices = {}
  for _, view in ipairs(collect_owned_views(pane)) do
    local state, module = view:get_state(), view:get_module()
    if not state or not module then error("Cannot restore " .. view:get_name()) end
    snapshot.views[#snapshot.views + 1] = { module = module, state = copy_saved_data(state) }
    indices[view] = #snapshot.views
  end
  for index, entry in ipairs(pane.history.entries) do
    snapshot.history[index] = { view_index = indices[entry.view], kind = entry.kind,
      state = copy_saved_data(index == pane.history.index
        and capture_navigation_state(pane.current_view) or entry.state) }
  end
  return snapshot
end

function M.snapshot(target)
  local pane = M.find(target)
  if not pane then return nil, "Pane is no longer available" end
  local ok, snapshot = pcall(save_closed_pane, pane)
  if not ok then return nil, tostring(snapshot) end
  return snapshot
end

function M.restore(snapshot, opts)
  opts = opts or {}
  if snapshot.error then return nil, snapshot.error end
  local views = {}
  local ok, result = pcall(function()
    local owner
    for index, saved in ipairs(snapshot.views) do
      local view = assert(require(saved.module).from_state(saved.state, opts, nil, snapshot.shared_id),
        "Cannot restore " .. saved.module)
      if M.pane_for_view(view) then error("Restored View already belongs to a Pane") end
      views[index] = view
      if view.get_pane_constraint or view.owns_pane_constraint then
        owner = M.view_constraint(view) or owner
      end
    end
    if snapshot.constrained then
      owner = owner or {}
      for _, view in ipairs(views) do view.pane_constraint = owner end
    end
    local current = views[snapshot.history[snapshot.index].view_index]
    restore_navigation_state(current, snapshot.history[snapshot.index].state)
    local pane, err = M.create { factory = function() return current end,
      history_limit = snapshot.limit, focus = false, tab_group = snapshot.tab_group }
    assert(pane, err)
    pane.shared_id = snapshot.shared_id
    pane.history.entries = {}
    pane.history.index = snapshot.index
    local referenced = {}
    for index, entry in ipairs(snapshot.history) do
      local view = views[entry.view_index]
      claim_view(pane, view)
      referenced[view] = true
      pane.history.entries[index] = { view = view, state = entry.state, kind = entry.kind }
    end
    for _, view in ipairs(views) do
      if not referenced[view] then
        claim_view(pane, view)
        pane.retained_views[#pane.retained_views + 1] = view
      end
    end
    if opts.focus ~= false then M.focus(pane) end
    after_mutation("reopened " .. pane.id)
    return pane
  end)
  if not ok then
    -- A transfer must release borrowed resources before closing partially restored Views.
    if opts.on_restore_failure then opts.on_restore_failure(views) end
    for _, view in ipairs(views) do
      if not M.pane_for_view(view) then call_lifecycle(view, "on_close") end
    end
    quiet("Pane reopen failed: %s", tostring(result))
    return nil, tostring(result)
  end
  quiet("Pane reopened with %d Views", #views)
  return result
end

function M.reopen_last_closed()
  local snapshot = table.remove(closed_panes)
  if not snapshot then return nil, "No closed Pane is available" end
  if snapshot.shared_id then
    for _, pane in pairs(M.panes_by_id) do
      if pane.shared_id == snapshot.shared_id then M.focus(pane); return pane end
    end
  end
  return M.restore(snapshot)
end

local function commit_close(pane)
  local ok, snapshot = pcall(save_closed_pane, pane)
  closed_panes[#closed_panes + 1] = ok and snapshot or { error = tostring(snapshot) }
  if #closed_panes > 20 then table.remove(closed_panes, 1) end
  quiet("Pane close snapshot: %s (%s)", pane.id, ok and "saved" or tostring(snapshot))
  local old_index = navigable_index(pane)
  local closed_active_view = M.pane_for_view(core.active_view) == pane and core.active_view
  local group = pane.group
  local old_group_order = layout.leaves(group.root)
  local old_group_index
  for index, member in ipairs(old_group_order) do
    if member == pane then old_group_index = index break end
  end
  assert(old_group_index, "closed Pane is not in its Pane Group")
  group.root = layout.remove(group.root, pane)
  M.panes_by_id[pane.id] = nil
  for _, view in ipairs(collect_owned_views(pane)) do
    release_view(pane, view)
    call_lifecycle(view, "on_close", ok)
  end
  pane.group = nil
  if not group.root then
    local index = group_index(group)
    if index then table.remove(M.groups, index) end
    M.groups_by_id[group.id] = nil
  end
  -- Use the same automatic replacement rule for Close, Terminal exit and cross-Project transfer.
  if M.active_pane == pane then
    focus_after_removal(group, old_group_index, old_index, closed_active_view)
  end
  after_mutation("closed " .. pane.id)
end

local function close_candidates(pane)
  local result = { pane.current_view }
  for _, view in ipairs(collect_owned_views(pane)) do
    if view ~= pane.current_view then result[#result + 1] = view end
  end
  return result
end

local function authorize_close(pane, force, done, caller)
  local views = close_candidates(pane)
  local index = 1
  local function next_view()
    local view = views[index]
    if not view then done(); return end
    index = index + 1
    if force or not view.can_close then next_view() else view:can_close(next_view, caller) end
  end
  next_view()
end

function M.close(target, opts)
  opts = opts or {}
  local pane = M.find(target)
  if not pane then return false end
  local committed = false
  local function close()
    if committed or not M.contains(pane) then return end
    committed = true
    if opts.discard then
      for _, view in ipairs(collect_owned_views(pane)) do
        view.discard_buffer_on_close = true
      end
      core.log_quiet("Pane close: discard requested for %s", pane.id)
    end
    commit_close(pane)
  end
  authorize_close(pane, opts.force or opts.discard, close, opts.close_caller)
  return committed
end

function M.close_all(opts)
  local ordered = M.ordered()
  local index = 1
  local function close_next()
    local pane = ordered[index]
    if not pane then return end
    index = index + 1
    if M.contains(pane) then
      authorize_close(pane, opts and opts.force, function()
        commit_close(pane)
        close_next()
      end)
    else
      close_next()
    end
  end
  close_next()
  return M.count() == 0
end

local function serialize_pruned_layout(node, valid)
  if not node then return nil end
  if node.kind == "pane" then
    if valid[node.pane] then return { kind = "pane", pane_id = node.pane.id } end
    return nil
  end
  if node.kind ~= "split" then return nil end
  local a = serialize_pruned_layout(node.a, valid)
  local b = serialize_pruned_layout(node.b, valid)
  if not a then return b end
  if not b then return a end
  return { kind = "split", axis = node.axis, ratio = node.ratio, a = a, b = b }
end

-- A Git comparison saves the full text of both sides, and each opened file adds one to the Pane.
local SAVED_RELATED_VIEWS = 10

-- Returns the Views of a constrained Pane to save: the nearest ones in its history, the owner, and each View that
-- the history must not discard.
local function related_views_to_save(pane)
  local entries, current = pane.history.entries, pane.history.index
  local near, count = {}, 0
  for distance = 0, #entries do
    for _, index in ipairs { current - distance, current + distance } do
      local entry = entries[index]
      if entry and not near[entry.view] and count < SAVED_RELATED_VIEWS then
        near[entry.view], count = true, count + 1
      end
    end
  end
  local result = {}
  for _, view in ipairs(collect_owned_views(pane)) do
    if near[view] or view.owns_pane_constraint or view.get_pane_constraint or not can_trim_history_view(view) then
      result[#result + 1] = view
    end
  end
  return result
end

function M.save_workspace_state(save_view)
  assert(type(save_view) == "function", "Workspace View saver is required")
  local state = { version = 1, groups = {}, panes = {} }
  local valid = {}
  for _, pane in ipairs(M.ordered()) do
    local current, current_index = pane.current_view, pane.history.index
    local ok, saved = pcall(save_view, current)
    if ok and not saved and not M.constraint(pane) then
      -- The Pane can hold a Terminal behind a View without saved state. Save the nearest View: Back, then Forward.
      local entries = pane.history.entries
      for step = 1, #entries do
        local index = step < pane.history.index and pane.history.index - step or step
        local entry = index ~= pane.history.index and entries[index]
        local entry_ok, entry_saved
        if entry then entry_ok, entry_saved = pcall(save_view, entry.view) end
        if entry_ok and entry_saved then
          current, current_index, saved = entry.view, index, entry_saved
          break
        end
      end
    end
    if ok and saved then
      valid[pane] = true
      local record = { id = pane.id, shared_id = pane.shared_id, view = saved, history_limit = pane.history.limit }
      local current_state = capture_navigation_state(pane.current_view)
      if M.constraint(pane) then
        -- Keep the owner when a related capture is current at shutdown.
        record.related_views = {}
        local indices = {}
        for _, view in ipairs(related_views_to_save(pane)) do
          local saved_ok, related = pcall(save_view, view)
          if saved_ok and related then
            record.related_views[#record.related_views + 1] = related
            indices[view] = #record.related_views
          end
        end
        record.history = {}
        for index, entry in ipairs(pane.history.entries) do
          if indices[entry.view] then
            record.history[#record.history + 1] = {
              view_index = indices[entry.view],
              state = copy_saved_data(index == pane.history.index and current_state or entry.state),
              kind = entry.kind,
            }
            if index == pane.history.index then record.history_index = #record.history end
          end
        end
      else
        record.history_views = { saved }
        record.history = {}
        local indices = { [current] = 1 }
        for _, entry in ipairs(pane.history.entries) do
          if not indices[entry.view] then
            local saved_ok, history_view = pcall(save_view, entry.view)
            if saved_ok and history_view then
              record.history_views[#record.history_views + 1] = history_view
              indices[entry.view] = #record.history_views
            elseif not saved_ok then
              quiet("Workspace: skipped history View for Pane %s after save failed: %s",
                pane.id, tostring(history_view))
            end
          end
        end
        for index, entry in ipairs(pane.history.entries) do
          local view_index = indices[entry.view]
          if view_index then
            record.history[#record.history + 1] = {
              view_index = view_index,
              state = copy_saved_data(index == pane.history.index and current_state or entry.state),
              kind = entry.kind,
            }
            if index == current_index then record.history_index = #record.history end
          end
        end
      end
      state.panes[#state.panes + 1] = record
      pane.saved_record = record
    elseif not ok then
      quiet("Workspace: View save failed for Pane %s, last saved state %s: %s", pane.id,
        pane.saved_record and "kept" or "missing", tostring(saved))
      if pane.saved_record then
        valid[pane] = true
        state.panes[#state.panes + 1] = pane.saved_record
      end
    end
  end
  local saved_groups = {}
  for _, group in ipairs(M.groups) do
    local saved_layout = serialize_pruned_layout(group.root, valid)
    if saved_layout then
      state.groups[#state.groups + 1] = { id = group.id, layout = saved_layout, snoozed = group.snoozed,
        tab_group = group.tab_group }
      saved_groups[group] = true
    end
  end
  -- Terminals that could not restore wait for the next start, unless a Pane shows their session now.
  if #M.unrestored > 0 then
    local shown = {}
    for _, pane in ipairs(M.ordered()) do
      for _, view in ipairs(M.views(pane)) do if view.session_id then shown[view.session_id] = true end end
    end
    for _, item in ipairs(M.unrestored) do
      if not shown[item.record.view.state.session_id] then
        state.panes[#state.panes + 1] = item.record
        state.groups[#state.groups + 1] = { id = item.group, layout = { kind = "pane", pane_id = item.record.id },
          snoozed = item.snoozed, tab_group = item.tab_group }
      end
    end
  end
  if #M.tab_groups > 0 then state.tab_groups = copy_saved_data(M.tab_groups) end
  if M.visible_group_value and saved_groups[M.visible_group_value] then
    state.visible_group_id = M.visible_group_value.id
  end
  if M.active_pane and valid[M.active_pane] and saved_groups[M.active_pane.group] then
    state.focused_pane_id = M.active_pane.id
  end
  return state
end

local function prune_restored_layout(node, panes_by_id, attached)
  if type(node) ~= "table" then return nil end
  if node.kind == "pane" then
    local pane = panes_by_id[node.pane_id]
    if not pane or attached[pane] then return nil end
    attached[pane] = true
    return { kind = "pane", pane_id = pane.id }
  end
  if node.kind ~= "split" or (node.axis ~= "x" and node.axis ~= "y") then return nil end
  local a = prune_restored_layout(node.a, panes_by_id, attached)
  local b = prune_restored_layout(node.b, panes_by_id, attached)
  if not a then return b end
  if not b then return a end
  return {
    kind = "split", axis = node.axis,
    ratio = common.clamp(tonumber(node.ratio) or 0.5, 0.05, 0.95),
    a = a, b = b,
  }
end

local function numeric_id(id, prefix)
  return tonumber(type(id) == "string" and id:match("^" .. prefix .. "%-(%d+)$") or nil) or 0
end

-- Closes a View that the restore made but no Pane shows. A Terminal View without a live shell removes its session
-- record on close, so it first gives the session up.
local function discard_restored(view)
  if view.release_session then
    call_lifecycle(view, "detach_session")
    view:release_session()
  end
  call_lifecycle(view, "on_close")
end

function M.restore_workspace_state(state, load_view, omit_current)
  M.close_all { force = true }
  M.reset_for_tests()
  if type(state) ~= "table" or state.version ~= 1
      or type(state.groups) ~= "table" or type(state.panes) ~= "table" then
    quiet("Workspace: ignored obsolete or invalid Pane layout state")
    return false
  end
  assert(type(load_view) == "function", "Workspace View loader is required")

  local restored = {}
  for _, record in ipairs(state.panes) do
    if type(record) == "table" and type(record.id) == "string" and not restored[record.id] then
      local related, owner = {}, nil
      for index, saved in ipairs(record.related_views or {}) do
        local ok, view = pcall(load_view, saved, record.shared_id)
        if ok and view then
          if view.get_pane_constraint or view.owns_pane_constraint then
            owner = M.view_constraint(view) or owner
          else
            owner = owner or M.view_constraint(view)
          end
          related[index] = view
        end
      end
      -- Reconnect captures after loading their owner, even when the owner is outside history.
      -- An older Terminal history has no constrained owner now.
      for _, view in pairs(related) do view.pane_constraint = owner end
      local history_views = related
      local selected_index = record.history_index or 1
      local selected = record.history and record.history[selected_index]
      local omit = omit_current and omit_current(record)
      if type(record.history_views) == "table" then
        history_views = {}
        for index, saved in ipairs(record.history_views) do
          if not (omit and selected and selected.view_index == index) then
            local ok, view = pcall(load_view, saved, record.shared_id)
            if ok and view then history_views[index] = view end
          end
        end
      end
      -- Selects another View that restored. Prefer Back, then Forward.
      local function select_nearest()
        local fallback
        for index, entry in ipairs(record.history) do
          if history_views[entry.view_index] and (not fallback or index < selected_index) then fallback = index end
        end
        selected_index = fallback
        selected = record.history[fallback]
      end
      -- A remote layout can omit the saved Current View.
      if omit and selected then select_nearest() end
      local selected_view = selected and history_views[selected.view_index]
      local view = selected_view
      local ok = view ~= nil
      if not view and not omit then ok, view = pcall(load_view, record.view, record.shared_id) end
      if not (ok and view) and not omit and selected and (record.view or {}).module ~= "plugins.terminal" then
        -- A Terminal can be behind a file that is gone.
        quiet("Workspace: Current View of Pane %s did not restore: %s", record.id, tostring(view))
        select_nearest()
        selected_view = selected and history_views[selected.view_index]
        ok, view = selected_view ~= nil, selected_view
      end
      if ok and view then
        local pane = create_restored_identity(view, record.id)
        if not omit then pane.shared_id = record.shared_id end
        if selected and selected_view then
          pane.history.entries = {}
          local referenced = {}
          for index, entry in ipairs(record.history) do
            local candidate = history_views[entry.view_index]
            if candidate then
              claim_view(pane, candidate)
              referenced[candidate] = true
              pane.history.entries[#pane.history.entries + 1] = {
                view = candidate, state = entry.state, kind = entry.kind,
              }
              if index == selected_index then pane.history.index = #pane.history.entries end
            end
          end
          if record.related_views then
            for _, candidate in pairs(related) do
              if not referenced[candidate] then
                claim_view(pane, candidate)
                pane.retained_views[#pane.retained_views + 1] = candidate
              end
            end
          end
          if record.history_limit then
            pane.history.limit = math.max(1, math.floor(tonumber(record.history_limit) or 100))
          end
          -- A bad location in one View must not stop the restore of the other Panes.
          local located, why = pcall(restore_navigation_state, view, pane.history.entries[pane.history.index].state)
          if not located then quiet("Workspace: location of Pane %s did not restore: %s", record.id, tostring(why)) end
        end
        restored[pane.id] = pane
        M.next_pane_id = math.max(M.next_pane_id, numeric_id(pane.id, "pane"))
      elseif not omit then
        local saved = record.view
        local session = saved and saved.module == "plugins.terminal" and type(saved.state) == "table"
          and saved.state.session_id
        if session then
          -- The Terminal is the user's open work. A failure now must not remove it from the next save.
          M.unrestored[#M.unrestored + 1] = { record = record }
          M.next_pane_id = math.max(M.next_pane_id, numeric_id(record.id, "pane"))
          core.error("Could not restore Terminal Session %s. Anvil will try again at the next start: %s",
            tostring(session), tostring(view))
        else
          quiet("Workspace: pruned invalid View for Pane %s: %s", record.id, tostring(view))
        end
      end
      local loaded_views = {}
      for _, candidate in pairs(related) do loaded_views[candidate] = true end
      for _, candidate in pairs(history_views) do loaded_views[candidate] = true end
      for candidate in pairs(loaded_views) do
        if not M.pane_for_view(candidate) then discard_restored(candidate) end
      end
    end
  end

  local attached = {}
  local group_ids = {}
  for _, record in ipairs(type(state.tab_groups) == "table" and state.tab_groups or {}) do
    local tab_group, reason = require("core.tab_groups").valid(record)
    if tab_group then M.tab_groups[#M.tab_groups + 1] = tab_group
    else quiet("Workspace: Tab Group did not restore: %s", tostring(reason)) end
  end
  for _, record in ipairs(state.groups) do
    if type(record) == "table" and type(record.id) == "string" and not group_ids[record.id] then
      local pruned = prune_restored_layout(record.layout, restored, attached)
      if pruned then
        local root = layout.deserialize(pruned, restored)
        local group = { id = record.id, root = root, snoozed = record.snoozed == true or nil,
          tab_group = record.tab_group }
        group_ids[group.id] = true
        M.groups[#M.groups + 1] = group
        M.groups_by_id[group.id] = group
        M.next_group_id = math.max(M.next_group_id, numeric_id(group.id, "group"))
        for _, pane in ipairs(layout.leaves(root)) do pane.group = group end
      end
      local saved = layout.saved_pane_ids(record.layout)
      for _, item in ipairs(M.unrestored) do
        if saved[item.record.id] then
          item.snoozed, item.tab_group = record.snoozed == true or nil, record.tab_group
        end
      end
    end
  end
  for _, item in ipairs(M.unrestored) do item.group = next_id("group") end

  for _, pane in pairs(restored) do
    if not attached[pane] then
      local views = M.views(pane)
      M.panes_by_id[pane.id] = nil
      for _, view in ipairs(views) do
        release_view(pane, view)
        discard_restored(view)
      end
    end
  end

  local visible = M.groups_by_id[state.visible_group_id]
  local focused = M.panes_by_id[state.focused_pane_id]
  if focused and visible and focused.group == visible then
    M.visible_group_value, M.active_pane = visible, focused
    focus_view(focused)
  else
    focus_after_removal(visible, 1, 1)
  end
  after_mutation("restored Workspace")
  return true
end

-- Adopt shared split trees without replacing the Views, their history, or their cursor positions.
function M.arrange_shared(trees, focused, members)
  local groups, tab_groups = {}, {}
  for _, group in ipairs(M.groups) do
    for _, pane in ipairs(layout.leaves(group.root)) do tab_groups[pane] = group.tab_group end
    local keep = {}
    for _, pane in ipairs(layout.leaves(group.root)) do if not members[pane] then keep[pane] = true end end
    local saved = serialize_pruned_layout(group.root, keep)
    if saved then group.root = layout.deserialize(saved, M.panes_by_id); groups[#groups+1] = group
    else M.groups_by_id[group.id] = nil end
  end
  for _, tree in ipairs(trees) do
    local group = {id=next_id("group"), root=layout.deserialize(tree, M.panes_by_id)}
    groups[#groups+1], M.groups_by_id[group.id] = group, group
    for _, pane in ipairs(layout.leaves(group.root)) do
      pane.group, group.tab_group = group, group.tab_group or tab_groups[pane]
    end
  end
  M.groups = groups
  focused = focused or M.active_pane
  if focused then M.focus(focused) end
  after_mutation("applied shared layout")
end

function M.reset_for_tests()
  closed_panes = {}
  -- Close Views like a real close does, so File Trees, Terminals and other
  -- Views stop their watchers and threads instead of outliving the test.
  local seen = {}
  for _, pane in ipairs(M.ordered()) do
    for _, view in ipairs(collect_owned_views(pane)) do
      release_view(pane, view)
      if not seen[view] then
        seen[view] = true
        local ok, err = pcall(call_lifecycle, view, "on_close")
        if not ok then core.log_quiet("Panes reset: closing a View failed: %s", tostring(err)) end
      end
    end
  end
  -- A closed View keeps no focus, so the next focus change does not save its Buffer.
  if seen[core.active_view] then core.clear_active_view() end
  M.groups = {}
  M.panes_by_id = {}
  M.groups_by_id = {}
  M.focus_owners = setmetatable({}, { __mode = "k" })
  M.suspended_services = setmetatable({}, { __mode = "k" })
  M.active_pane = nil
  M.visible_group_value = nil
  M.next_pane_id = 0
  M.next_group_id = 0
  M.unrestored = {}
  M.tab_groups, arranged, M.trees = {}, {}, nil
end

function M.validate()
  local seen_panes = {}
  local activity_panes = {}
  local seen_current_views = {}
  local seen_owned_views = {}
  for _, group in ipairs(M.groups) do
    assert(group and group.id and M.groups_by_id[group.id] == group, "invalid Pane Group registry")
    assert(group.root, "Pane Group has no layout")
    layout.validate(group.root)
    local members = layout.leaves(group.root)
    assert(#members > 0, "Pane Group is empty")
    for _, pane in ipairs(members) do
      assert(not seen_panes[pane], "Pane appears in more than one Pane Group")
      seen_panes[pane] = true
      assert(pane.group == group, "Pane points to the wrong Pane Group")
      assert(pane.id and M.panes_by_id[pane.id] == pane, "invalid Pane registry")
      assert(pane.current_view, "Pane has no Current View")
      local activity = M.constraint(pane)
      if activity then
        assert(not activity_panes[activity], "Activity belongs to more than one Pane")
        activity_panes[activity] = pane
      end
      assert(pane.history and #pane.history.entries > 0, "Pane has no View history")
      assert(pane.history.index >= 1 and pane.history.index <= #pane.history.entries,
        "Pane View history index is invalid")
      assert(pane.history.entries[pane.history.index].view == pane.current_view,
        "Current View does not match Pane View history")
      assert(not seen_current_views[pane.current_view], "View is Current in more than one Pane")
      seen_current_views[pane.current_view] = true
      assert(pane.current_view.__pane_owner == pane, "Current View points to the wrong Pane")
      for _, entry in ipairs(pane.history.entries) do
        assert(entry.view, "Pane View history entry has no View")
        assert(M.view_constraint(entry.view) == activity, "Pane contains an unrelated View")
        assert(not seen_owned_views[entry.view] or seen_owned_views[entry.view] == pane,
          "View is retained by more than one Pane")
        seen_owned_views[entry.view] = pane
        assert(entry.view.__pane_owner == pane, "retained View points to the wrong Pane")
      end
      for _, view in ipairs(pane.retained_views or {}) do
        assert(view and not history_has_view(pane, view),
          "retained View must not duplicate a Navigation Place")
        assert(M.view_constraint(view) == activity, "Pane retains an unrelated View")
        assert(not seen_owned_views[view] or seen_owned_views[view] == pane,
          "View is retained by more than one Pane")
        seen_owned_views[view] = pane
        assert(view.__pane_owner == pane, "retained View points to the wrong Pane")
      end
    end
  end
  for _, pane in pairs(M.panes_by_id) do assert(seen_panes[pane], "registered Pane is missing from layout") end
  local stale_focus_targets = {}
  for child, owner in pairs(M.focus_owners) do
    if child ~= owner and (not seen_owned_views[owner]
        or owner.__pane_owner ~= seen_owned_views[owner]) then
      stale_focus_targets[#stale_focus_targets + 1] = child
    end
  end
  for _, child in ipairs(stale_focus_targets) do M.focus_owners[child] = nil end
  if #stale_focus_targets > 0 then
    quiet("Pane manager: removed %d stale focus target(s)", #stale_focus_targets)
  end
  for child, owner in pairs(M.focus_owners) do
    assert(child ~= owner, "focus target cannot own itself")
    assert(seen_owned_views[owner], "focus target owner is not retained by a Pane")
    assert(owner.__pane_owner == seen_owned_views[owner], "focus target owner points to the wrong Pane")
  end
  if not M.active_pane then
    assert(M.visible_group_value == nil, "the Project Launcher requires no visible Pane Group")
  else
    assert(seen_panes[M.active_pane], "active Pane is invalid")
    assert(M.visible_group_value and M.groups_by_id[M.visible_group_value.id] == M.visible_group_value, "visible Pane Group is invalid")
    assert(M.active_pane.group == M.visible_group_value, "active Pane must belong to visible Pane Group")
  end
  for i, pane in ipairs(M.ordered()) do assert(M.number(pane) == i, "Pane numbering is invalid") end
  return true
end

return M
