local common = require "core.common"
local M = {}

-- Keep only layout fields. Never accept serialized Views, shell commands or Buffer contents.
local function checked(server, root, value, previous)
  if type(value) ~= "table" or type(value.groups) ~= "table" then return end
  local count = 0
  local ids = {}
  local function node(n, depth)
    if type(n) ~= "table" or depth > 32 or count >= 128 then return end
    if n.pane ~= nil then
      if type(n.pane) ~= "string" or #n.pane ~= 32 or not n.pane:match("^[a-f0-9]+$") or ids[n.pane] then return end
      ids[n.pane] = true
    end
    if n.file then
      if type(n.file) ~= "string" or common.is_absolute_path(n.file) then return end
      local path = server.check_path(root .. PATHSEP .. n.file)
      if not path or not common.path_belongs_to(path, root) then return end
      count = count + 1
      return {pane = n.pane, file = common.relative_path(root, path)}
    elseif n.terminal then
      if type(n.terminal) ~= "string" or #n.terminal ~= 32 or not n.terminal:match("^%x+$") then return end
      if not server.sessions_by_project or not require("core.serve_terminal").belongs_to(n.terminal, root) then return end
      count = count + 1
      return {pane = n.pane, terminal = n.terminal}
    elseif (n.axis == "x" or n.axis == "y") and type(n.ratio) == "number" and n.ratio > 0 and n.ratio < 1 then
      local a, b = node(n.a, depth+1), node(n.b, depth+1)
      if a and b then return {axis=n.axis, ratio=n.ratio, a=a, b=b} end
    end
  end
  local groups = {}
  for _, g in ipairs(value.groups) do
    local item = node(g, 0)
    if not item then return end
    groups[#groups+1] = item
  end
  local active = value.active
  if type(active) ~= "number" or active%1 ~= 0 or active < 0 or active > count then return end
  -- Only the Machine assigns missing IDs. Reuse the previous IDs for legacy leaves with the same contents.
  local known = {}
  local function visit(n, assign)
    if n.axis then visit(n.a,assign); visit(n.b,assign); return end
    local k = n.file and "file:" .. common.path_compare_key(n.file) or "terminal:" .. n.terminal
    if not assign and not ids[n.pane] then
      known[k] = known[k] or {}
      table.insert(known[k],n.pane)
    elseif assign and not n.pane then
      n.pane = known[k] and table.remove(known[k],1) or require("net").random_token():sub(1,32)
    end
  end
  for _,g in ipairs(previous and previous.groups or {}) do visit(g,false) end
  for _,g in ipairs(groups) do visit(g,true) end
  return {groups=groups, active=active}
end

function M.new(server)
  local states, waiting = {}, {}
  server.on_close(function(client) waiting[client] = nil end)
  local function exchange(client, id, p, write)
    local root = server.project_root(p.project)
    if not root then return server.fail(client,id,"outside_project","Unknown layout Project") end
    local state = states[root] or {revision=0}
    if write then
      if p.base ~= state.revision then return server.fail(client,id,"conflict","Layout has changed") end
      if state.revision == 0 and client.device then return server.fail(client,id,"not_ready","Open the Project on its host first") end
      local layout = checked(server,root,p.layout,state.layout)
      if not layout then return server.fail(client,id,"invalid_layout","Invalid Machine layout") end
      -- The IDs of the Panes that other PCs removed since the host's last write. Without other PCs, there is no
      -- `removed`, so the host knows that the layout has nothing new for it.
      local removed
      if client.device then
        removed = common.merge(state.removed or {})
        local function mark(n, value)
          if n.axis then mark(n.a,value); mark(n.b,value) else removed[n.pane] = value end
        end
        for _,g in ipairs(state.layout and state.layout.groups or {}) do mark(g,true) end
        for _,g in ipairs(layout.groups) do mark(g,nil) end
      end
      state = {revision=state.revision+1, layout=layout, removed=removed}
      states[root] = state
      for reader, pending in pairs(waiting) do
        if pending.root == root then
          waiting[reader] = nil
          server.reply(reader,pending.id,{result=state})
        end
      end
    elseif p.wait and p.known == state.revision then
      -- One Machine connection can have several Project consumers. Never replace an unanswered call silently.
      if waiting[client] then return server.fail(client,id,"busy","Another layout read is pending") end
      waiting[client] = {id=id,root=root}
      return
    end
    server.reply(client,id,{result=(write or p.known == state.revision) and {revision=state.revision} or state})
  end
  return {["layout.get"]=function(c,id,p) exchange(c,id,p,false) end, ["layout.set"]=function(c,id,p) exchange(c,id,p,true) end}
end
return M
