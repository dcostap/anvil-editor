-- Access to this PC's Machine server through Tailscale. The server listens on loopback, so tailnet
-- devices reach it through Tailscale Serve: Tailscale takes connections on the PC's tailnet address and forwards
-- them to the server's loopback port. Only devices in the user's tailnet reach that address.
local core = require "core"
local json = require "core.json"
local worker_pool = require "core.worker_pool"

local access = {}

-- `tailscale serve` waits while the tailnet has Serve turned off. A stop after this time shows its message.
local TIMEOUT = 20

-- The Tailscale CLI, or nil when Tailscale is not installed.
function access.executable()
  local name = PLATFORM == "Windows" and "tailscale.exe" or "tailscale"
  local folders = {}
  if PLATFORM == "Windows" then
    folders[1] = (os.getenv("ProgramFiles") or "C:\\Program Files") .. "\\Tailscale"
  elseif PLATFORM == "Mac OS X" then
    folders[1] = "/Applications/Tailscale.app/Contents/MacOS"
  end
  for folder in (os.getenv("PATH") or ""):gmatch(PLATFORM == "Windows" and "[^;]+" or "[^:]+") do
    folders[#folders + 1] = folder
  end
  for _, folder in ipairs(folders) do
    local path = folder .. PATHSEP .. name
    local info = system.get_file_info(path)
    if info and info.type == "file" then return path end
  end
end

-- Runs the Tailscale CLI with `args` in a worker. `on_done(output, err)` gets its standard output, or an error
-- message. Tests replace this function.
function access.run(args, on_done)
  local executable = access.executable()
  if not executable then return on_done(nil, "missing") end
  local command = {executable}
  for _, arg in ipairs(args) do command[#command + 1] = arg end
  local done = false
  local function finish(output, err)
    if done then return end
    done = true
    core.try(on_done, output, err)
  end
  local pool = worker_pool.named("tailscale", {worker_count = 1})
  local handle, err = pool:submit {
    kind = "process_capture",
    payload = {command = command, max_output = 1024 * 1024, max_stderr = 64 * 1024},
    on_result = function(message)
      local result = message.payload or {}
      if result.error then return finish(nil, result.error.message or result.error.kind) end
      if result.code ~= 0 then
        local text = (result.stderr ~= "" and result.stderr or result.stdout or ""):gsub("%s+", " ")
        return finish(nil, text ~= " " and text ~= "" and text or "Tailscale failed")
      end
      finish(result.stdout or "")
    end,
    on_error = function(message) finish(nil, tostring(message.error or "The Tailscale worker failed")) end,
    on_cancelled = function() finish(nil, "Tailscale did not answer") end,
  }
  if not handle then return finish(nil, tostring(err)) end
  core.add_thread(function()
    local deadline = system.get_time() + TIMEOUT
    while not done and system.get_time() < deadline do coroutine.yield(0.25) end
    if not done then
      pool:cancel(handle)
      finish(nil, "Tailscale did not answer in " .. TIMEOUT .. " seconds")
    end
  end)
end

local function decode(output)
  local ok, value = pcall(json.decode, output or "")
  return ok and type(value) == "table" and value or nil
end

function access.peers(done)
  access.run({"status", "--json"}, function(output)
    local status, peers = decode(output), {}
    if status and status.BackendState == "Running" and type(status.Peer) == "table" then
      for _, peer in pairs(status.Peer) do
        local ip = type(peer) == "table" and peer.Online and type(peer.TailscaleIPs) == "table" and peer.TailscaleIPs[1]
        if type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") then
          peers[#peers + 1] = {host = ip, name = peer.HostName or ip}
        end
      end
      table.sort(peers, function(a, b) return a.name < b.name end)
    end
    done(peers)
  end)
end

-- Calls `on_done(status)` with the access of the server on `port`. `status.state` is one of:
--   "missing"       Tailscale is not installed
--   "disconnected"  Tailscale does not run, or is not signed in
--   "off"           Tailscale runs, but does not forward the port
--   "on"            tailnet devices reach the server at `status.address`
--   "error"         Tailscale failed, with `status.message`
function access.status(port, on_done)
  access.run({"status", "--json"}, function(output, err)
    if err == "missing" then return on_done({state = "missing"}) end
    local status = decode(output)
    if not status then return on_done({state = "disconnected", message = err}) end
    if status.BackendState ~= "Running" then return on_done({state = "disconnected"}) end
    local host = type(status.Self) == "table" and type(status.Self.DNSName) == "string"
      and status.Self.DNSName:gsub("%.$", "") or nil
    access.run({"serve", "status", "--json"}, function(serve_output, serve_err)
      if serve_err then return on_done({state = "error", message = serve_err}) end
      local serve = decode(serve_output) or {}
      local handler = type(serve.TCP) == "table" and serve.TCP[tostring(port)]
      local target = type(handler) == "table" and handler.TCPForward
      local forwarded = type(target) == "string" and target:match(":(%d+)$") == tostring(port)
      core.log_quiet("Machine access: Tailscale %s, port %d forwarded=%s", tostring(host), port, tostring(forwarded))
      on_done({state = forwarded and "on" or "off", address = host and (host .. ":" .. port)})
    end)
  end)
end

-- Turns the forwarding of `port` on or off, then calls `on_done(status)` with the new status.
function access.set(port, on, on_done)
  local args = on and {"serve", "--bg", "--tcp", tostring(port), "tcp://localhost:" .. port}
    or {"serve", "--tcp", tostring(port), "off"}
  core.log_quiet("Machine access: turn Tailscale forwarding %s for port %d", on and "on" or "off", port)
  access.run(args, function(_, err)
    if err then return on_done({state = "error", message = err}) end
    access.status(port, on_done)
  end)
end

------------------------------------------------------------------------------------------------------------------
-- Tailscale Funnel gives one loopback port a public address, for the guest door (`core.serve_guest`). Other people
-- reach it without Tailscale.

-- Tailscale allows Funnel only on these public ports.
local FUNNEL_PORTS = {443, 8443, 10000}

-- Decodes `status --json`. The capability map gives null for each capability, which Lua would drop.
local function decode_status(output)
  return decode((output or ""):gsub('":%s*null', '": true'))
end

local function forwards_to(handler, target)
  return type(handler) == "table" and type(handler.TCPForward) == "string"
    and handler.TCPForward:match(":(%d+)$") == tostring(target)
end

-- Makes the loopback port `target` public. Calls `on_done(err, {host, port})`. `err.url` is the page that turns
-- Funnel on for the tailnet.
function access.open_funnel(target, on_done)
  access.run({"status", "--json"}, function(output, err)
    if err == "missing" then
      return on_done({code = "no_tailscale", message = "Install Tailscale on this PC to make an invite."})
    end
    local status = decode_status(output)
    local self = status and status.BackendState == "Running" and status.Self
    if type(self) ~= "table" or type(self.DNSName) ~= "string" then
      return on_done({code = "no_tailscale", message = "Tailscale is not connected on this PC."})
    end
    -- Without the capability, the command would wait for the user to open the page.
    if type(self.CapMap) ~= "table" or not self.CapMap.funnel then
      return on_done({code = "no_funnel", message = "Allow Funnel in your Tailscale account, then try again.",
        url = "https://login.tailscale.com/f/funnel?node=" .. tostring(self.ID)})
    end
    access.run({"serve", "status", "--json"}, function(serve_output, serve_err)
      if serve_err then return on_done({code = "funnel_failed", message = serve_err}) end
      local used = (decode(serve_output) or {}).TCP or {}
      local port
      for _, candidate in ipairs(FUNNEL_PORTS) do
        if not used[tostring(candidate)] then port = candidate; break end
      end
      if not port then
        return on_done({code = "funnel_failed", message = "Tailscale already uses ports 443, 8443 and 10000 on this PC."})
      end
      core.log_quiet("Machine access: open Funnel port %d for port %d", port, target)
      access.run({"funnel", "--bg", "--tcp", tostring(port), "tcp://localhost:" .. target}, function(_, funnel_err)
        if funnel_err then return on_done({code = "funnel_failed", message = funnel_err}) end
        on_done(nil, {host = (self.DNSName:gsub("%.$", "")), port = port})
      end)
    end)
  end)
end

-- The two commands that end a public port. `off` alone keeps the port's Funnel permission in Tailscale's settings, so
-- the port first becomes private to the tailnet.
local function close_commands(port, target)
  return {"serve", "--bg", "--tcp", tostring(port), "tcp://localhost:" .. target}, {"serve", "--tcp", tostring(port), "off"}
end

-- Ends each public port that leads to `target`. Calls `on_done(err)`.
function access.close_funnel(target, on_done)
  access.run({"serve", "status", "--json"}, function(output, err)
    if err then return on_done(err) end
    local port
    for name, handler in pairs((decode(output) or {}).TCP or {}) do
      if forwards_to(handler, target) then port = name end
    end
    if not port then return on_done() end
    core.log_quiet("Machine access: close Funnel port %s for port %d", port, target)
    local private, off = close_commands(port, target)
    access.run(private, function(_, private_err)
      access.run(off, function(_, off_err) on_done(off_err or private_err) end)
    end)
  end)
end

-- Ends a public port before this process ends. It blocks for up to 6 seconds. Returns true when both commands ended.
function access.close_funnel_now(port, target)
  local executable = access.executable()
  if not executable then return false end
  for _, args in ipairs({close_commands(port, target)}) do
    local proc = process.start({executable, table.unpack(args)}, {stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD})
    if not proc or proc:wait(3000) ~= 0 then return false end
  end
  return true
end

return access
