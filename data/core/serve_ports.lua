-- The port service of the Machine server (`core.serve`). It carries the bytes of TCP connections to the Machine's
-- loopback ports, so a Client can forward a local port to a program on the Machine, such as a dev server. Only
-- Full control devices can use it: such a device can already run any program in a Terminal.
local core = require "core"
local net = require "net"

local ports = {}

-- A read gives at most CHUNK bytes. Above HIGH unsent bytes, a write waits for the program to read. A closed link
-- waits at most DRAIN_SECONDS for its unsent bytes. Each Client has at most MAX_LINKS links.
local CHUNK, HIGH, DRAIN_SECONDS, MAX_LINKS, CONNECT_SECONDS = 1024 * 1024, 1024 * 1024, 10, 64, 10

local function resolve(host)
  local address = net.resolve_address(host)
  return address and address:wait_until_resolved(5000) == "success" and address or nil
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

-- `server` gives: reply, fail, log and on_close.
function ports.new(server)
  local links, sequence, addresses = {}, 0, {}
  local function address(host)
    addresses[host] = addresses[host] or resolve(host)
    return addresses[host]
  end

  local function answer(state, field, value, bytes)
    local waiter = state[field]
    state[field] = nil
    if waiter then server.reply(state.client, waiter, {result = value}, bytes) end
  end

  local function remove(state)
    if links[state.id] ~= state then return end
    links[state.id] = nil
    state.client.port_links = state.client.port_links - 1
    state.socket:close()
    answer(state, "reader", {done = true})
    answer(state, "writer", {})
  end

  -- A program can listen on 127.0.0.1, on ::1 or on both, and Windows takes about two seconds to refuse a
  -- loopback connection. So both connections start at once, and the first that succeeds wins.
  local function connect(port)
    local attempts = {}
    for _, host in ipairs({"127.0.0.1", "::1"}) do
      local target = address(host)
      local socket = target and net.open_tcp(target, port)
      if socket then attempts[#attempts + 1] = socket end
    end
    local deadline = system.get_time() + CONNECT_SECONDS
    while #attempts > 0 and system.get_time() < deadline do
      for i = #attempts, 1, -1 do
        local status = attempts[i]:get_status()
        if status == "success" then
          local socket = table.remove(attempts, i)
          for _, other in ipairs(attempts) do other:close() end
          return socket
        elseif status ~= "waiting" then
          table.remove(attempts, i):close()
        end
      end
      if #attempts > 0 then coroutine.yield(0.005) end
    end
    for _, other in ipairs(attempts) do other:close() end
  end

  -- Answers each read when bytes wait, and each write when the program read enough. A closed link sends its
  -- unsent bytes first.
  local function pump(state)
    while links[state.id] == state do
      if state.client.dead then return remove(state) end
      local pending = state.socket:get_pending_writes() or 0
      if state.closing then
        if pending == 0 or system.get_time() > state.closing then return remove(state) end
      else
        if state.writer and pending <= HIGH then answer(state, "writer", {}) end
        if state.reader then
          local bytes, ended = read_available(state.socket)
          if ended and bytes == "" then return remove(state) end
          if bytes ~= "" then answer(state, "reader", {}, bytes) end
          -- The program ended the connection. The next read gets `done`.
          if ended then state.closing = system.get_time() end
        end
      end
      coroutine.yield(0.004)
    end
  end

  -- `ports.open {port}` connects to the port on the Machine's loopback and gives the `link`.
  local function open(client, id, params)
    local port = params.port
    if type(port) ~= "number" or port % 1 ~= 0 or port < 1 or port > 65535 then
      return server.fail(client, id, "invalid_request", "The port is not valid")
    end
    client.port_links = client.port_links or 0
    if client.port_links >= MAX_LINKS then
      return server.fail(client, id, "too_many", "This device has too many port connections")
    end
    client.port_links = client.port_links + 1
    core.add_thread(function()
      local socket = connect(port)
      if not socket or client.dead then
        client.port_links = client.port_links - 1
        if socket then socket:close() end
        server.log("Machine server port %d: nothing answered", port)
        return server.fail(client, id, "connect_failed", "Nothing listens on port " .. port .. " on the Machine")
      end
      sequence = sequence + 1
      local state = {id = tostring(sequence), client = client, socket = socket}
      links[state.id] = state
      server.reply(client, id, {result = {link = state.id}})
      pump(state)
    end)
  end

  -- Returns the open link, or answers `done`: the connection ended.
  local function find(client, id, params)
    local state = links[params.link]
    if state and state.client == client and not state.closing then return state end
    server.reply(client, id, {result = {done = true}})
  end

  -- `ports.read {link}` waits for bytes and gives them in the reply. `done = true` means that the connection ended.
  local function read(client, id, params)
    local state = find(client, id, params)
    if not state then return end
    if state.reader then return server.fail(client, id, "busy", "A read already waits") end
    state.reader = id
  end

  -- `ports.write {link}` sends the bytes to the program. The reply waits while the program reads slowly.
  -- `done = true` means that the connection ended.
  local function write(client, id, params, bytes)
    local state = find(client, id, params)
    if not state then return end
    if state.writer then return server.fail(client, id, "busy", "A write already waits") end
    if bytes and bytes ~= "" and not state.socket:write(bytes) then
      remove(state)
      return server.reply(client, id, {result = {done = true}})
    end
    state.writer = id
  end

  -- `ports.close {link}` ends the connection after the program gets the bytes that wait.
  local function close(client, id, params)
    local state = links[params.link]
    if state and state.client == client and not state.closing then
      state.closing = system.get_time() + DRAIN_SECONDS
      answer(state, "reader", {done = true})
      answer(state, "writer", {})
    end
    server.reply(client, id, {result = {}})
  end

  server.on_close(function(client)
    for _, state in pairs(links) do
      if state.client == client then remove(state) end
    end
  end)

  return {["ports.open"] = open, ["ports.read"] = read, ["ports.write"] = write, ["ports.close"] = close}
end

return ports
