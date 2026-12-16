-- A Terminal Session on another Machine. Its native session (`terminal_native.new {remote = true}`) reads and writes
-- a local pipe as if a host were there. This module carries the pipe's records through the Machine's Terminal
-- service (`core.serve_terminal`). After a disconnect, it attaches again, and the session gets a new snapshot.
-- Its threads are background threads: an unfocused window runs only those, and a visible Terminal must still show
-- its output.
local core = require "core"
local common = require "core.common"

local machine_terminal = {}
local listed, watched
local closing, revision = {}, 0
-- The IDs of sessions that a Machine said it does not have.
local gone = {}

-- True when a Machine said that it has no Terminal Session `id`.
function machine_terminal.gone(id)
  return gone[id] == true
end

-- Stop offering the last View's session while its CLOSE travels to the host.
function machine_terminal.closing(remote)
  if not remote.carrying or remote.client ~= watched or remote.client.level ~= "full" then return end
  closing[remote.id] = remote
  if listed then
    local items = {}
    for _, item in ipairs(listed) do
      if item.id ~= remote.id then items[#items + 1] = item end
    end
    listed = items
  end
  core.redraw = true
end

-- Waits in this scheduler thread for the reply of one request. Returns its error, result and bytes.
local function call(client, method, params, bytes)
  local done, err, result, reply_bytes
  local running, key = coroutine.running(), nil
  for k, thread in pairs(core.threads) do
    if thread.cr == running then key = k break end
  end
  client:request(method, params, bytes, function(...)
    done, err, result, reply_bytes = true, ...
    if key then core.wake_thread(key) end
  end)
  -- The reply wakes this thread, so a long poll on the Machine does not wake it every few milliseconds.
  while not done do coroutine.yield(key and 1 or 0.005) end
  return err, result, reply_bytes
end

-- Carries the records of one attach until the link, the session or the Machine connection ends.
local function carry(remote, link, link_id)
  -- `ended`: the Machine's link ended. `closed`: the session closed its pipe.
  local client, ended, closed = remote.client, false, false
  core.add_background_thread(function()
    while not ended and not closed do
      local err, result, bytes = call(client, "terminal.read", {link = link_id})
      if ended or closed then return end
      if err or result.done then
        core.log_quiet("Remote Terminal Session %s link ended: %s", remote.id, err and err.code or "done")
        ended = true
        return
      end
      -- The session's reader empties the pipe quickly. A full link waits for it.
      while not ended do
        local ok, why = link:write(bytes)
        if ok then break end
        -- The session closed. Its last records still wait in the link for the loop below.
        if why ~= "full" then closed = true; return end
        coroutine.yield(0.01)
      end
    end
  end)
  while not ended do
    local bytes = link:read()
    -- The session closed its pipe after its last record, such as CLOSE. The Machine's link then ends, also when
    -- no read waits on it.
    if bytes == nil then
      closed = true
      call(client, "terminal.detach", {link = link_id})
      break
    end
    if bytes == "" then
      coroutine.yield(0.004)
    else
      local err = call(client, "terminal.write", {link = link_id}, bytes)
      while err and err.code == "busy" and not ended do
        coroutine.yield(0.05)
        err = call(client, "terminal.write", {link = link_id}, bytes)
      end
      -- A View device cannot type. Its Viewer keeps showing the screen.
      if err and err.code ~= "forbidden" then
        core.log_quiet("Remote Terminal Session %s write failed: %s", remote.id, tostring(err.code))
        break
      end
    end
  end
  ended = true
  -- The session then attaches again, unless it closed.
  link:close()
end

-- Errors of the Machine connection. The session attaches again after the reconnect.
local TRANSPORT = {offline = true, disconnected = true}

-- Connects `session` to the Terminal Session `id` of the Machine that `client` (`core.machine_client`) reaches.
-- With `start` ({project, cwd, shell, scrollback_lines}), a nil `id`, or an `id` that the Machine no longer has
-- at the first attach, starts a new shell. `start.method` names the start request, `terminal.start` by default.
-- Returns an object whose `id` names the session once the Machine answers, and whose `error` names why the session
-- ended or did not start. Its optional `on_finish()` runs when the connection ends.
function machine_terminal.connect(client, session, id, start, workspace_restore, pane)
  local remote = {client = client, session = session, id = id, pane = pane}
  local function run()
    local attached = false
    while session:wanted_size() and client.state ~= "closed" do
      if client.state ~= "ready" then
        coroutine.yield(0.1)
      else
        local cols, rows, cell_width, cell_height, preserve_grid = session:wanted_size()
        local starting = remote.id == nil
        local params = {id = remote.id, cols = cols, rows = rows, cell_width = cell_width, cell_height = cell_height}
        if not starting then params.pane = remote.pane end
        if not starting and preserve_grid then params.preserve_grid = true end
        if starting then
          for key, value in pairs(start) do if key ~= "method" then params[key] = value end end
        end
        local method = starting and (start.method or "terminal.start") or "terminal.attach"
        local supported = not starting
        for _, name in ipairs(client.features or {}) do supported = supported or name == method end
        local err, result
        if supported then
          err, result = call(client, method, params)
        else
          err = {code = "not_supported", message = "Update Anvil on the Machine to use " .. method}
        end
        if workspace_restore and err and err.code == "not_found" then
          -- A closed shared Pane in this PC's old Workspace must not start a replacement shell.
          for _, method in ipairs(client.features or {}) do if method == "layout.get" then start = nil; break end end
        end
        -- Session IDs are random, so a session that the Machine does not have never comes back.
        if err and err.code == "not_found" and not starting then gone[remote.id] = true end
        if err and err.code == "not_found" and not starting and not attached and start then
          core.log_quiet("Remote Terminal Session %s is gone; start a new shell", remote.id)
          remote.id = nil
        elseif err and (err.code == "not_found" or (starting and not TRANSPORT[err.code])) then
          core.log_quiet("Remote Terminal Session %s ended on its Machine: %s %s", tostring(remote.id),
            tostring(err.code), tostring(err.message))
          remote.error, remote.gone = err.message or "The Terminal Session has ended", not starting
          return
        else
          local link = not err and session:wanted_size() and session:attach_remote(result)
          if link then
            remote.pane_identity = result.pane_identity
            remote.id, attached = result.session_id, true
            core.log_quiet("Remote Terminal Session %s attached: link=%s", remote.id, tostring(result.link))
            remote.carrying = true
            carry(remote, link, result.link)
            remote.carrying = false
            if closing[remote.id] == remote then
              closing[remote.id], revision = nil, revision + 1
            end
          elseif not err then
            -- The session closed during the attach. Its host must not keep this Client.
            call(client, "terminal.detach", {link = result.link})
          end
          coroutine.yield(0.25)
        end
      end
    end
  end
  core.add_background_thread(function()
    local ok, err = pcall(run)
    if remote.on_finish then remote.on_finish() end
    if not ok then error(err, 0) end
  end)
  return remote
end

-- Text fields of a listed session, with their byte limits.
local TEXT = {title = 256, cwd = 1024, agent_state = 32, agent_kind = 32, agent_app = 64, agent_model = 128,
  agent_message = 256, agent_step = 256}
local TIMES = {"activity", "command_started", "command_finished", "agent_since", "agent_step_since"}
local LIST_INTERVAL = 2

-- Shortens text at a UTF-8 boundary.
local function cut(text, limit)
  if #text <= limit then return text end
  local size = limit
  while size > 0 and (text:byte(size + 1) or 0) >= 0x80 and (text:byte(size + 1) or 0) < 0xC0 do size = size - 1 end
  return text:sub(1, size)
end

-- A session of `terminal.list` as a Project Sidebar Terminal item, as the shell's scan makes from a record.
local function sidebar_item(session)
  if type(session) ~= "table" or type(session.id) ~= "string" or #session.id ~= 32 or session.id:find("[^0-9a-f]") then
    return nil
  end
  local item = {id = session.id, state = "running", attached = session.attached == true,
    busy = session.busy == true and 1 or session.busy == false and 0 or -1,
    command_exit = (tonumber(session.command_exit) or 0) ~= 0 and 1 or 0}
  for field, limit in pairs(TEXT) do
    local value = session[field]
    if type(value) == "string" and not value:find("%c") then item[field] = cut(value, limit) end
  end
  item.title, item.cwd = item.title or "", item.cwd or ""
  for _, field in ipairs(TIMES) do
    local value = tonumber(session[field])
    item[field] = value and value > 0 and value < 1e12 and math.floor(value) or 0
  end
  return item
end

-- The Terminal Sessions that the Machine of `client` lists for `project`, newest first, as Project Sidebar items.
-- The first call starts listing while the Machine is connected. Returns nil before the first list. A Machine without
-- a Terminal service lists nothing. Each list waits on the Machine until its sessions change, at most one list each
-- LIST_INTERVAL. An older Machine answers at once, so it gets a list each LIST_INTERVAL.
function machine_terminal.sessions(client, project)
  if watched == client then return listed end
  watched, listed, closing = client, nil, {}
  core.add_background_thread(function()
    -- The Machine's revision of the last list, for this connection only.
    local known, connection
    while watched == client and client.state ~= "closed" do
      if client.state == "ready" then
        if connection ~= client.connections then known, connection = nil, client.connections end
        local waits = false
        for _, method in ipairs(client.features or {}) do waits = waits or method == "terminal.list.wait" end
        local before = revision
        local err, result = call(client, "terminal.list",
          {project = project, known = waits and known or nil, wait = waits and known ~= nil or nil})
        -- A list from before a close finished is old. The next list does not wait.
        known = not err and before == revision and tonumber(result.revision) or nil
        if watched ~= client then return end
        if err and not TRANSPORT[err.code] then
          core.log_quiet("Machine Terminal Sessions are not listed: %s %s", tostring(err.code), tostring(err.message))
          return
        end
        if not err and before == revision then
          local items = {}
          for _, session in ipairs(type(result.sessions) == "table" and result.sessions or {}) do
            local item = sidebar_item(session)
            if item and not closing[item.id] then items[#items + 1] = item end
          end
          if common.serialize(items, {sort = true}) ~= common.serialize(listed or {}, {sort = true}) or not listed then
            core.log_quiet("Machine Terminal Sessions listed: %d", #items)
            listed = items
            core.redraw = true
          end
        end
      end
      coroutine.yield(LIST_INTERVAL)
    end
    if watched == client then watched, listed = nil, nil end
  end)
  return listed
end

-- True when the Machine listed the session in its last list.
function machine_terminal.listed(id)
  for _, item in ipairs(listed or {}) do
    if item.id == id then return true end
  end
  return false
end

return machine_terminal
