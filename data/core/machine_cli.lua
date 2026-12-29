-- `anvil machine <command>`: manages the paired devices of the Machine server that runs on this PC.
-- It runs without a window, connects as the local owner through the discovery file, and exits.
local json = require "core.json"
local machine = require "machine"
local net = require "net"

local core = {}
package.loaded.core = core
local PROTOCOL, TIMEOUT = 1, 10
-- A new invite's address can take most of a minute to reach every name server.
local ACCEPT_TIMEOUT = 90

local USAGE = [[
Usage: anvil machine <command>

  code full|view   Make a pairing code for a new device, with Full control or View access
  code full <id>   Pair a replacement for a revoked Machine ID, including its existing sessions
  devices          List the paired devices
  status           Show this server's address, devices and active pairing code as JSON
  revoke <device>  Remove a device and close its connections
  lan on|off       Share this PC on the local network, or stop
  work <machine> on|off
                   Let a paired Machine work on this PC through a Reverse Dial, or stop
  accept <invite>  Let the PC that made the invite control this PC
]]

local function fail(message)
  io.stderr:write(message, "\n")
  os.exit(1)
end

local function read_discovery()
  local path = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "server.json"
  local file = io.open(path, "rb")
  if not file then fail("The Machine server is not running. Start it with: anvil serve <project>...") end
  local ok, found = pcall(json.decode, file:read("*a") or "")
  file:close()
  if not ok or type(found) ~= "table" or type(found.port) ~= "number" or type(found.token) ~= "string" then
    fail("The Machine server's discovery file is not valid: " .. path)
  end
  return found
end

local function connect(port)
  local address = net.resolve_address("127.0.0.1")
  if not address or address:wait_until_resolved(TIMEOUT * 1000) ~= "success" then
    fail("Cannot resolve the loopback address")
  end
  local socket = net.open_tcp(address, port)
  if not socket or socket:wait_until_connected(TIMEOUT * 1000) ~= "success" then
    fail("Cannot connect to the Machine server on port " .. port)
  end
  return {socket = socket, decoder = machine.decoder(), next_id = 1}
end

-- Sends one request and waits for its reply. Exits with the Machine's message on an error.
local function call(client, method, params, timeout)
  local id = client.next_id
  client.next_id = id + 1
  client.socket:write(machine.frame("request", id, json.encode({method = method, params = params})))
  local deadline = system.get_time() + (timeout or TIMEOUT)
  while system.get_time() < deadline do
    local kind, reply_id, body = client.decoder:next()
    if kind == "reply" and reply_id == id then
      local value = json.decode(body)
      if value.error then fail(value.error.message or value.error.code) end
      return value.result
    end
    local chunk = client.socket:read(65536)
    if not chunk then fail("The Machine server closed the connection") end
    if chunk == "" then system.sleep(0.01) else client.decoder:feed(chunk) end
  end
  fail("The Machine server did not answer " .. method)
end

function core.init()
  local name, argument = ARGS[3], ARGS[4]
  if name == "code" and (argument == "full" or argument == "view") then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local result = call(client, "pairing.start", {level = argument, replace = ARGS[5]})
    io.stdout:write(string.format("Pairing code: %s\nAccess: %s\nPort: %d\nThe code works one time, for %d minutes.\n",
      result.code, argument == "full" and "Full control" or "View", found.port, math.floor(result.expires_in / 60)))
  elseif name == "status" then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local result = call(client, "devices.list", {})
    result.pid, result.port = found.pid, found.port
    io.stdout:write(json.encode(result), "\n")
  elseif name == "devices" then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local devices = call(client, "devices.list", {}).devices
    if #devices == 0 then io.stdout:write("No paired devices.\n") end
    for _, device in ipairs(devices) do
      io.stdout:write(string.format("%s  %-4s  %s  %s\n", device.id, device.level,
        os.date("%Y-%m-%d", device.paired), device.name .. (device.temporary and "  Invite" or device.machine and "  Machine " .. device.machine or "")))
    end
  elseif name == "revoke" and argument then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    call(client, "devices.revoke", {device = argument})
    io.stdout:write("Revoked device " .. argument .. ".\n")
  elseif name == "lan" and (argument == "on" or argument == "off") then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local result = call(client, "sharing.set", {lan = argument == "on"})
    if result.lan then
      local host = (os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME") or "this PC's name"):lower()
      io.stdout:write(string.format("Sharing on the local network. Pair with %s:%d\n", host, result.port))
    else
      io.stdout:write("Stopped sharing on the local network.\n")
    end
  elseif name == "work" and argument and (ARGS[5] == "on" or ARGS[5] == "off") then
    local found = read_discovery()
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local result = call(client, "work.set", {machine = argument, on = ARGS[5] == "on"})
    if result.on then
      io.stdout:write(string.format("%s can work on this PC. This PC dials it while Anvil runs.\n", result.name))
    else
      io.stdout:write("Removed the Work Permission for " .. argument .. ".\n")
    end
  elseif name == "accept" and argument then
    local invites = require "core.machine_invite"
    local invite = invites.parse(argument) or fail("This is not an invite. It starts with anvil:")
    local found = read_discovery()
    io.stdout:write(invites.question(invite), " [y/N] ")
    io.stdout:flush()
    local answer = (io.read("*l") or ""):lower()
    if not answer:match("^%s*y%s*$") and not answer:match("^%s*yes%s*$") then fail("Not accepted.") end
    local client = connect(found.port)
    call(client, "hello", {protocol = PROTOCOL, token = found.token})
    local result = call(client, "guest.accept", invite, ACCEPT_TIMEOUT)
    io.stdout:write(string.format("%s can control this PC now. To end it: anvil machine revoke %s\n",
      invites.helper_name(invite.host), result.device))
  else
    io.stdout:write(USAGE)
    os.exit(name and 1 or 0)
  end
  io.stdout:flush()
  os.exit(0)
end

function core.run() end

return core
