-- Port forwards to a Machine. In a Project on a Machine, `localhost` in a link names the Machine, not this PC. So
-- the link opens through a forward: a listener on this PC's loopback that carries each connection to the same port
-- on the Machine (`core.serve_ports`). A forward keeps the port number when that port is free here. It lasts until
-- the Project stops using the Machine.
local core = require "core"
local net = require "net"

local machine_ports = {}

-- Above HIGH unsent bytes to the browser, the forward stops reading from the Machine. A connection that the Machine
-- ended waits at most DRAIN_SECONDS for its unsent bytes. A failure warns at most each WARN_SECONDS for each port.
local CHUNK, HIGH, DRAIN_SECONDS, WARN_SECONDS = 1024 * 1024, 1024 * 1024, 10, 10

-- Each loopback host of a link, and the host of the local link.
local LOOPBACK = {localhost = "localhost", ["127.0.0.1"] = "127.0.0.1", ["[::1]"] = "[::1]", ["0.0.0.0"] = "localhost",
  ["[::]"] = "localhost"}

-- The forwards of each Machine Client, by the Machine's port.
local forwards = setmetatable({}, {__mode = "k"})
local addresses = {}

local function address(host)
  if addresses[host] == nil then
    local found = net.resolve_address(host)
    addresses[host] = found and found:wait_until_resolved(5000) == "success" and found or false
  end
  return addresses[host] or nil
end

-- Returns `{scheme, host, port, rest}` for an http or https link to a loopback host, or nil.
function machine_ports.parse(uri)
  if type(uri) ~= "string" then return end
  local scheme, authority, rest = uri:match("^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]*)(.*)$")
  if not scheme or authority:find("@", 1, true) then return end
  local host, port = authority:match("^(%[[^%]]*%])(.*)$")
  if not host then host, port = authority:match("^([^:]*)(.*)$") end
  host = host:lower()
  if not LOOPBACK[host] then return end
  scheme = scheme:lower()
  if port == "" then
    port = scheme == "https" and 443 or 80
  else
    port = tonumber(port:match("^:(%d+)$"))
  end
  if not port or port < 1 or port > 65535 then return end
  return {scheme = scheme, host = host, port = port, rest = rest}
end

-- Listens on `port` of this PC's loopback. Returns the listeners, or nil when the port is in use here.
-- A browser can try ::1 before 127.0.0.1 for `localhost`, so the forward also takes ::1 when this PC has IPv6.
local function listen(port)
  if net.port_listening(port) then return end
  local v4 = address("127.0.0.1")
  local listener = v4 and net.create_server(v4, port)
  if not listener then return end
  local v6 = address("::1")
  return {listener, v6 and net.create_server(v6, port) or nil}
end

-- A failure shows once for each port in WARN_SECONDS. The browser shows only a closed connection.
local function warn(forward, err)
  local now = system.get_time()
  core.log_quiet("Port forward %d: %s", forward.remote, tostring(err.message or err.code))
  if forward.warned and now - forward.warned < WARN_SECONDS then return end
  forward.warned = now
  if err.code == "connect_failed" then
    core.warn("Nothing listens on port %d on the Machine", forward.remote)
  elseif err.code == "offline" or err.code == "disconnected" then
    core.warn("Port %d: the Machine is not connected", forward.remote)
  else
    core.warn("Port %d on the Machine: %s", forward.remote, tostring(err.message or err.code))
  end
end

-- Reads what the socket has, up to CHUNK bytes. Returns the bytes and true when the connection ended.
local function read_available(socket)
  local parts, size = {}, 0
  while size < CHUNK do
    local chunk = socket:read(math.min(65536, CHUNK - size))
    if not chunk then return table.concat(parts), true end
    if chunk == "" then break end
    parts[#parts + 1], size = chunk, size + #chunk
  end
  return table.concat(parts), false
end

local function wake(forward)
  if forward.thread then core.wake_thread(forward.thread) end
end

local function finish(forward, connection)
  if connection.finished then return end
  connection.finished = true
  connection.socket:close()
  if connection.link and not connection.ended then
    forward.client:request("ports.close", {link = connection.link}, nil, function() end)
  end
end

local function accept(forward, socket)
  local connection = {socket = socket}
  forward.connections[#forward.connections + 1] = connection
  forward.client:request("ports.open", {port = forward.remote}, nil, function(err, result)
    if err then
      connection.failed = true
      warn(forward, err)
    elseif connection.finished then
      forward.client:request("ports.close", {link = result.link}, nil, function() end)
    else
      connection.link = result.link
    end
    wake(forward)
  end)
end

-- Moves the bytes of one connection. A request is in flight in each direction at most. Returns true after work.
local function step(forward, connection)
  if connection.failed then
    finish(forward, connection)
    return true
  end
  if not connection.link then return false end
  local client, socket, worked = forward.client, connection.socket, false
  if not connection.writing and not connection.ended then
    local bytes, closed = read_available(socket)
    if bytes ~= "" then
      connection.writing, worked = true, true
      -- Requests run in order on the Machine, so a close after this write sends these bytes first.
      client:request("ports.write", {link = connection.link}, bytes, function(err, result)
        connection.writing = false
        if err then connection.failed = true elseif result.done then connection.ended = true end
        wake(forward)
      end)
    end
    if closed then
      finish(forward, connection)
      return true
    end
  end
  local pending = socket:get_pending_writes() or 0
  if not connection.reading and not connection.ended and pending <= HIGH then
    connection.reading = true
    client:request("ports.read", {link = connection.link}, nil, function(err, result, bytes)
      connection.reading = false
      if connection.finished then return end
      if err then
        connection.failed = true
      elseif result.done then
        connection.ended = true
      elseif bytes and not socket:write(bytes) then
        connection.failed = true
      end
      wake(forward)
    end)
  end
  if connection.ended then
    -- The Machine ended the connection. The browser gets the bytes that wait first.
    connection.drain = connection.drain or system.get_time() + DRAIN_SECONDS
    if pending == 0 or system.get_time() > connection.drain then
      finish(forward, connection)
      worked = true
    end
  end
  return worked
end

local function close(forward)
  if forward.closed then return end
  forward.closed = true
  for _, connection in ipairs(forward.connections) do finish(forward, connection) end
  for _, listener in ipairs(forward.listeners) do listener:close() end
end

-- The forward runs in a background thread: while the browser has the focus, this window has none. It ends with its
-- Machine Client.
local function run(forward)
  local last_work = system.get_time()
  while not forward.closed do
    if forward.client.state == "closed" then return close(forward) end
    local worked = false
    for _, listener in ipairs(forward.listeners) do
      for _ = 1, 16 do
        local socket = listener:accept()
        if not socket then break end
        accept(forward, socket)
        worked = true
      end
    end
    for i = #forward.connections, 1, -1 do
      local connection = forward.connections[i]
      worked = step(forward, connection) or worked
      if connection.finished then table.remove(forward.connections, i) end
    end
    if worked then last_work = system.get_time() end
    -- Poll often while bytes move, and slowly while the connections wait.
    coroutine.yield(system.get_time() - last_work < 1 and 0.004 or 0.05)
  end
end

-- Returns the forward of the Machine's `port`, and starts it when needed. A forward has `port`, its port on this PC,
-- and `ipv6`. Returns nil and an error message when it cannot start.
function machine_ports.forward(client, port)
  local own = forwards[client] or {}
  forwards[client] = own
  if own[port] and not own[port].closed then return own[port] end
  if client.state ~= "ready" then return nil, "The Machine is not connected" end
  if client.level ~= "full" then return nil, "Opening the Machine's localhost links needs Full control" end
  local supported = false
  for _, name in ipairs(client.features or {}) do supported = supported or name == "ports.open" end
  if not supported then return nil, "Update Anvil on the Machine to open its localhost links" end
  local listeners, local_port = listen(port), port
  -- Spread attempts across the range: Windows can exclude many adjacent ports.
  local start = math.floor(system.get_time() * 1000)
  for i = 1, 128 do
    if listeners then break end
    local_port = 49152 + (start + i * 127) % 16384
    listeners = listen(local_port)
  end
  if not listeners then return nil, "No free port on this PC" end
  local forward = {client = client, remote = port, port = local_port, ipv6 = listeners[2] ~= nil,
    listeners = listeners, connections = {}}
  forward.thread = core.add_background_thread(function() run(forward) end)
  own[port] = forward
  core.log_quiet("Port forward: Machine port %d on local port %d, IPv6 %s", port, local_port, tostring(forward.ipv6))
  return forward
end

-- Returns the local link for a link to the Machine's loopback, or nil and an error message. Returns nothing for
-- other links, and on this PC's own Machine: there a forward would connect to itself.
function machine_ports.local_url(client, uri)
  local target = machine_ports.parse(uri)
  if not target or client.machine and client.machine == require("core.machine_project").own_id() then return end
  local forward, err = machine_ports.forward(client, target.port)
  if not forward then return nil, err end
  local host = LOOPBACK[target.host]
  if host == "[::1]" and not forward.ipv6 then host = "127.0.0.1" end
  return string.format("%s://%s:%d%s", target.scheme, host, forward.port, target.rest)
end

-- Ends the forwards of `client` now. They also end when the Client closes.
function machine_ports.stop(client)
  for _, forward in pairs(forwards[client] or {}) do close(forward) end
  forwards[client] = nil
end

return machine_ports
