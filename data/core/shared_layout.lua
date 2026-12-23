-- Only named editors in the Project and existing Terminal Sessions cross the Machine boundary.
local common = require "core.common"
local core = require "core"
local Editor = require "core.editor"
local panes = require "core.panes"
local fs = require "core.fs"
local sessions = require "core.machine_terminal"
local M = {}
local function fingerprint(state) return common.serialize(state, {sort = true}) end

-- A Terminal whose host is not the Project's Machine stays local to each PC.
local function contents(v, root)
  local item
  if v.terminal_view and v.session_id and not v.host then item = {terminal=v.session_id}
  elseif v:is(Editor) and v.buffer.abs_filename and common.path_belongs_to(v.buffer.abs_filename, root) then
    item = {file=common.relative_path(root,v.buffer.abs_filename)}
  end
  return item
end

local function describe(pane, root, assign)
  local v = pane.current_view
  local item = contents(v,root)
  if item then
    if assign and not pane.shared_id and not pane.legacy_layout then pane.shared_id = require("net").random_token():sub(1,32) end
    item.pane = pane.shared_id
    if assign and item.pane and v.terminal_view then v:bind_shared_pane(item.pane) end
    return item
  end
end

local function capture(root, assign)
  local result, index, identified, mirrors = {groups={}, active=0}, 0, true, {}
  local function tree(node)
    if node.pane then
      local leaf = describe(node.pane, root, assign)
      if leaf then
        if leaf.terminal and assign then mirrors[#mirrors+1] = node.pane.current_view.remote end
        if not leaf.pane then identified = false end
        index = index+1
        if node.pane == panes.active() then result.active = index end
      end
      return leaf
    end
    local a, b = tree(node.a), tree(node.b)
    if not a or not b then return a or b end
    return {axis=node.axis, ratio=node.ratio, a=a, b=b}
  end
  for _, g in ipairs(panes.groups) do
    if not g.snoozed then result.groups[#result.groups+1] = tree(g.root) end
  end
  return result, identified, mirrors
end

function M.capture(root) return (capture(root,true)) end

local function key(item)
  return item.file and "file:" .. common.path_compare_key(item.file) or "terminal:" .. item.terminal
end

-- When supplied, `replaceable` limits which Panes this layout can close.
-- A remote Client can show part of a layout while it waits for the Machine to list a Terminal again.
function M.apply(root, state, replaceable)
  -- Changing the active Pane does not replace groups or change any View's local navigation state.
  local current, identified = capture(root,false)
  if identified and fingerprint(current.groups) == fingerprint(state.groups) then
    if state.active ~= 0 and current.active ~= state.active then
      local index = 0
      for _, p in ipairs(panes.ordered()) do
        if not p.group.snoozed and describe(p, root) then
          index = index + 1
          if index == state.active then panes.focus(p); break end
        end
      end
    end
    return true
  end
  local available, used, leaves, obsolete = {}, {}, {}, {}
  local by_id, missing = {}, {}
  for _, p in ipairs(panes.ordered()) do
    local item = describe(p,root)
    if p.shared_id then by_id[p.shared_id] = p end
    if item and not p.group.snoozed then
      local k = key(item)
      available[k] = available[k] or {}
      table.insert(available[k],p)
    end
  end
  local terminal = require "plugins.terminal"
  local function collect(n)
    if n.axis then
      local ok,why = collect(n.a)
      if not ok then return false,why end
      return collect(n.b)
    end
    if n.file and (type(n.file) ~= "string" or n.file:find("[%c:]") or common.is_absolute_path(n.file)
        or not common.path_belongs_to(common.normalize_path(root .. PATHSEP .. n.file),root)) then return false,"invalid file" end
    local q = available[key(n)]
    local p = by_id[n.pane]
    if not p and q then
      for _, candidate in ipairs(q) do
        if not used[candidate] and (not n.pane or not candidate.shared_id) then
          p = candidate; break
        end
      end
    end
    local view
    if p then
      if used[p] then return false,"duplicate Pane" end
      used[p] = true
      local current_item = describe(p,root)
      if current_item and key(current_item) == key(n) then view = p.current_view
      else
        if not current_item or panes.constraint(p) then return false,"local View owns the Pane" end
        for _,v in ipairs(panes.views(p)) do
          local item = contents(v,root)
          if item and key(item) == key(n) then view = v; break end
        end
        if p.current_view.can_open_view and not p.current_view:can_open_view(view or {}) then
          return false,"local View owns the Pane"
        end
      end
    end
    if not view and n.terminal and not terminal.session_available(n.terminal,root) then
      if not fs.machine then return false,"Terminal unavailable" end
      if p then used[p] = nil end
      missing[#missing+1] = n
      leaves[#leaves+1] = false
      return true
    end
    leaves[#leaves+1] = {item=n, pane=p, view=view}
    return true
  end
  for _, tree in ipairs(state.groups) do
    local ok,why = collect(tree)
    if not ok then return false,why end
  end
  local kept = false
  for _, q in pairs(available) do
    for _, p in ipairs(q) do
      if not used[p] and replaceable and not replaceable[p] then
        kept = true
      elseif not used[p] then
        for _, v in ipairs(panes.views(p)) do
          if v.buffer and v.buffer.is_dirty and v.buffer:is_dirty() then return false,"unsaved edits" end
          if not v:is(Editor) and not v.terminal_view and v.can_close then return false,"local View in Pane history" end
          if v.terminal_view and v.host then return false,"local View in Pane history" end
        end
        obsolete[#obsolete+1] = p
      end
    end
  end
  -- Keep surviving Views intact. Removing a mirrored Terminal releases this View, not another user's shell.
  for _,leaf in ipairs(leaves) do
    if leaf and leaf.pane and leaf.pane.group.snoozed and not require("core.snoozed_panes").allow_shared_wake(leaf.pane,root) then
      return false,"waiting for Sidebar Snooze removal"
    end
  end
  local function show(leaf)
    local item, view = leaf.item, leaf.view
    if not view then
      view = item.terminal and terminal.TerminalView {session_id=item.terminal,shared_id=item.pane}
        or Editor(core.open_buffer(root .. PATHSEP .. item.file))
    end
    if not leaf.pane then leaf.pane = assert(panes.create {focus=false,factory=function() return view end})
    elseif leaf.pane.current_view ~= view then
      assert(panes.present(view,{pane=leaf.pane,focus=false,reuse=true,keep_history=true}) == leaf.pane)
    end
    leaf.pane.legacy_layout = not item.pane
    leaf.pane.shared_id = item.pane
    used[leaf.pane] = true
  end
  for _, leaf in ipairs(leaves) do if leaf then show(leaf) end end
  for _, p in ipairs(obsolete) do
    for _, v in ipairs(panes.views(p)) do
      if v.terminal_view then
        v:detach_session()
      end
    end
    panes.close(p,{force=true})
  end
  local index = 0
  local function tree(n)
    if n.axis then
      local a,b = tree(n.a),tree(n.b)
      if not a or not b then return a or b end
      return {kind="split",axis=n.axis,ratio=n.ratio,a=a,b=b}
    end
    index=index+1
    if leaves[index] then return {kind="pane",pane_id=leaves[index].pane.id} end
  end
  local trees = {}
  for _,n in ipairs(state.groups) do trees[#trees+1]=tree(n) end
  local active = leaves[state.active]
  panes.arrange_shared(trees,active and active.pane,used)
  return true, nil, next(missing) and missing, kept
end

local function supported(client)
  for _, name in ipairs(client.features or {}) do if name == "layout.get" then return true end end
  return false
end

-- Ask in parallel with the Sidebar list. A slow or offline Machine must not hold up local Views.
local function initial_layout(root)
  local client = fs.machine
  local deadline = system.get_time() + 2
  while client.state ~= "ready" do
    if client.state == "waiting" or client.state == "closed" or system.get_time() >= deadline then return end
    coroutine.yield(.01)
  end
  if not supported(client) then return end
  local done, first
  local connection = client.connections
  client:request("layout.get", {project=root}, nil, function(err, result) done,first = true,not err and result end)
  sessions.sessions(client,root)
  while not done or first and first.layout and not sessions.sessions(client,root) do
    if client.state ~= "ready" or system.get_time() >= deadline then return end
    coroutine.yield(.01)
  end
  if first and first.layout and client.connections == connection then return first end
end

-- Keep local Views, Snooze and navigation history. Do not start a cached Terminal just to close it again.
local function omit_current(state, layout)
  local terminals, snoozed = {}, {}
  local function visit(n)
    if n.axis then visit(n.a); visit(n.b)
    elseif n.terminal then terminals[n.terminal] = true end
  end
  for _, group in ipairs(layout.groups) do visit(group) end
  for _, group in ipairs(state.groups or {}) do
    if group.snoozed and group.layout and group.layout.pane_id then snoozed[group.layout.pane_id] = true end
  end
  return function(record)
    local saved = record.view
    local t = saved and saved.module == "plugins.terminal" and saved.state
    return t and t.session_id and not t.host and not snoozed[record.id]
      and (not terminals[t.session_id] or not sessions.listed(t.session_id))
  end
end

-- When a split is incomplete, changing focus alone must not replace the split on the Machine.
local function baseline(state, missing)
  return fingerprint(missing and state.groups or state)
end

local function follow(root, update, replaceable)
  local ok, why, missing, kept = M.apply(root,update.layout,replaceable)
  if not ok then return nil,why end
  local state, _, mirrors = capture(root,true)
  return {revision=update.revision, layout=update.layout, mirrors=mirrors, missing=missing,
    baseline=kept and "" or baseline(state,missing)}
end

-- Run in the Workspace restore coroutine before the Project reports readiness.
function M.restore(root, state, load_view)
  local first = initial_layout(root)
  if state then
    panes.restore_workspace_state(state, load_view, first and omit_current(state,first.layout))
  end
  if first then return follow(root,first) end
end

local function retry(applied)
  -- The list and the attach are separate requests. An attach can fail after we applied the layout.
  for _, remote in ipairs(applied.mirrors) do if remote.gone then return true end end
  if applied.missing then
    for _, item in ipairs(applied.missing) do if sessions.listed(item.terminal) then return true end end
  end
  return false
end

local function publish(client, root, applied)
  local state, _, mirrors = capture(root,true)
  local missing = applied and applied.missing
  local now = baseline(state,missing)
  if applied and applied.baseline == now or not applied and #state.groups == 0 then return applied end
  -- Keep unavailable Terminals as separate groups when the user rearranges the visible Panes.
  if missing then
    for _, item in ipairs(missing) do state.groups[#state.groups+1] = item end
  end
  local params = {project=root,base=applied and applied.revision or 0,layout=state}
  if #require("core.json").encode(params) > 60000 then
    return applied, {code="too_large", message="Layout exceeds the Machine request limit"}
  end
  local err, reply = fs.wait(client.request, client, "layout.set", params, nil)
  if err then return applied, err end
  return {revision=reply.revision,layout=state,baseline=now,mirrors=mirrors,missing=missing}
end

function M.start(root, first)
  local client = fs.machine
  local owner = not client
  if owner then
    local path = USERDIR .. "/machine/server.json"
    client = require("core.machine_client").new(path)
  end
  local applied, connections, observed = first, first and client.connections, first and first.revision
  -- A Pane that opens after the Workspace restore and before the first layout arrives is new on this PC, for
  -- example a Pi that a phone starts in a Project that it loads. The first layout keeps it, and this PC publishes it.
  local restored
  if not first then
    restored = {}
    for _, p in ipairs(panes.ordered()) do restored[p] = true end
  end
  core.add_thread(function()
    local blocked, pending, incoming
    while core.workspace_restored and core.root_project() and core.root_project().path == root and (owner or client == fs.machine) do
      if client.state == "ready" then
        if not supported(client) then break end
        if not owner then sessions.sessions(client,root) end
        if connections ~= client.connections then
          applied,pending,incoming,observed=nil,nil,nil,nil
          connections=client.connections
        end
        if not pending then
          local generation = connections
          pending=true
          client:request("layout.get", {project=root,known=observed,wait=observed ~= nil}, nil, function(err,r)
            if generation ~= connections then return end
            pending=false
            if err then
              if err.code == "outside_project" then observed=false end
            else observed,incoming=r.revision,r end
          end)
        end
        if observed == false then break end
        if observed ~= nil then
          local update
          if incoming and incoming.layout and (not applied or incoming.revision > applied.revision) then update = incoming
          elseif applied and retry(applied) then update = applied end
          if update then
            -- Retrying the same revision is not a remote close. Keep all new local Panes.
            local replaceable = update == applied and {} or restored
            if owner and update ~= applied then
              -- The host's saved Workspace holds the user's open work, and the Machine can have an older layout, for
              -- example after it refused a write. So a Pane closes here only when another PC removed it.
              replaceable = {}
              for _, p in ipairs(panes.ordered()) do
                if update.removed and update.removed[p.shared_id or ""] then replaceable[p] = true end
              end
            end
            local result,why
            if owner and update ~= applied and not update.removed then
              core.log_quiet("Shared layout: no other PC changed revision %d; keep the host's Panes", update.revision)
              result = {revision=update.revision, layout=update.layout, mirrors={}, baseline=""}
            else result,why = follow(root,update,replaceable) end
            if result then
              applied,blocked,restored=result,nil,nil
            elseif why ~= blocked then
              blocked=why
              if why == "unsaved edits" then core.log("Layout sync paused. Save your edits before applying a remote close.") end
            end
          elseif applied or observed == 0 then
            restored = nil
            if client.level == "full" then
              local e
              applied,e = publish(client,root,applied)
              if e and e.code ~= "conflict" and blocked ~= e.code then
                blocked=e.code
                core.log_quiet("Layout update refused: %s", tostring(e.message or e.code))
              end
            end
          end
        end
      end
      coroutine.yield(.25)
    end
    if owner then client:close() end
  end)
end
return M
