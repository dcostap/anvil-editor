-- Linux host discovery and the two operations that must work without an editor Window.
local core = require "core"
local common = require "core.common"
local json = require "core.json"
local native = require "linux_terminal"
local net = require "net"
local directory = USERDIR .. "/terminal-sessions"
net.private_directory(directory)
local M = {}

function M.host_alive(pid, created)
  return created ~= nil and native.identity(pid) == created
end

function M.read_record(id)
  local file = io.open(directory .. "/" .. id .. ".json", "rb")
  if not file then return end
  local bytes = file:read(65536)
  file:close()
  local ok, r = pcall(json.decode, bytes)
  if not ok or type(r) ~= "table" or r.session_id ~= id or type(r.host_pid) ~= "number"
      or type(r.project_path) ~= "string" or type(r.host_creation_time) ~= "string" then return end
  local current = native.identity(r.host_pid)
  if current == r.host_creation_time then return r end
  -- No disk revival on Linux. Keep records when the OS cannot verify the host.
  if current ~= nil then
    os.remove(directory .. "/" .. id .. ".json")
    os.remove(directory .. "/" .. id .. ".agent")
  end
end

function M.connect(o)
  if not M.host_alive(o.host_pid, o.host_creation_time) then return nil, "The Terminal host ended" end
  return native.connect(o.session_id, o.cols, o.rows, o.cell_width, o.cell_height, o.name, o.full,
    o.host_pid, o.close_only, o.preserve_grid)
end

-- Unlike a Windows host, the Linux host leaves its record to the server.
function M.move(record, project)
  local path = directory .. "/" .. record.session_id
  record.project_path = project
  local file = record.host_creation_time and io.open(path .. ".tmp", "wb")
  local ok = file and file:write(json.encode(record))
  if file then ok = file:close() and ok end
  if ok and os.rename(path .. ".tmp", path .. ".json") then return true end
  os.remove(path .. ".tmp")
  return false
end

function M.launch(o)
  local id = net.random_token():sub(1, 32)
  local shell = o.pi and "pi" or o.shell ~= "" and o.shell or os.getenv("SHELL") or "/bin/bash"
  assert(not shell:find("%z") and #shell <= 4096, "Invalid shell")
  local path = directory .. "/" .. id
  local link, err = native.launch(id, o.cols, o.rows, o.cell_width, o.cell_height, o.name, true,
    o.project, o.cwd, shell, path .. ".agent")
  if not link then error(err) end
  local started, deadline = false, system.get_time() + 15
  local function status()
    local state, info = link:status()
    if state == "connecting" and system.get_time() > deadline then link:close(true); return "closed", {} end
    if state == "open" and not started then
      local r = {session_id = id, host_pid = info.host_pid,
        host_creation_time = native.identity(info.host_pid), shell = shell, cwd = o.cwd, status = "running",
        agent_app = o.pi and "pi" or nil, title = o.pi and "Pi" or common.basename(shell), activity = os.time()}
      if not M.move(r, o.project) then link:close(true); return "closed", {} end
      started = true
    end
    return state, info
  end
  return {status = status, read = function(_, n) return link:read(n) end,
    write = function(_, bytes) return link:write(bytes) end, close = function(_, ...) return link:close(...) end}
end

function M.close(link, stop)
  if link:close(stop, true) then return end
  core.add_thread(function()
    local deadline = system.get_time() + 5
    while not link:close(stop, system.get_time() < deadline) do coroutine.yield(.004) end
  end)
end

function M.install(methods, server, observe, live_record)
  methods["terminal.revive"], methods["terminal.snooze"], methods["projects.fold"], methods["editor.call"] = nil, nil, nil, nil
  methods["pi.new"] = function(client, id, params)
    local root = server.project_root(params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    local ok, link = pcall(M.launch, {project = root, cwd = root, pi = true, cols = 100, rows = 30,
      cell_width = 8, cell_height = 16, name = client.name})
    if not ok then return server.fail(client, id, "failed", tostring(link)) end
    core.add_thread(function()
      while not client.dead do
        local state, info = link:status()
        if state == "closed" then return server.fail(client, id, "failed", "Cannot start Pi. Check the server's PATH.") end
        if state == "open" then
          local record = live_record(info.session_id)
          link:close(false)
          local item = record and observe(record)
          -- exec can succeed for a launcher whose runtime is missing. Prefer a live control report,
          -- but a Pi without the optional integration is still a usable interactive Terminal.
          local deadline = system.get_time() + 1
          while record and not client.dead and not (item and item.control.peers[info.session_id])
              and system.get_time() < deadline do coroutine.yield(.05) end
          if client.dead then return end
          if not live_record(info.session_id) then return server.fail(client, id, "failed", "Pi exited during startup") end
          return server.reply(client, id, {result = {terminal = info.session_id}})
        end
        coroutine.yield(.01)
      end
      link:close(true)
    end)
  end
  methods["terminal.close"] = function(client, id, params)
    local root = server.project_root(params.project)
    local record = root and live_record(params.terminal)
    if not record or record.project_path ~= root then return server.fail(client, id, "not_found", "No such Terminal Session") end
    local link = M.connect {session_id = params.terminal, host_pid = record.host_pid,
      host_creation_time = record.host_creation_time, full = true, close_only = true, cols = 0, rows = 0, cell_width = 0, cell_height = 0}
    if not link then return server.fail(client, id, "failed", "The Terminal host is unavailable") end
    link:close(false)
    core.add_thread(function()
      local deadline = system.get_time() + 3
      while M.host_alive(record.host_pid, record.host_creation_time) do
        if system.get_time() >= deadline then return server.fail(client, id, "busy", "The Terminal is still open") end
        coroutine.yield(.05)
      end
      server.reply(client, id, {result = {status = "closed"}})
    end)
  end
end

return M
