-- Reverse Dial and Work Permission. See docs/pi-from-another-machine.md.
--
-- On the Project's Machine, a Work Permission is a device with Full control that is bound to one paired Machine.
-- The server keeps one spare connection open at that Machine: it dials through the pinned record, offers the
-- connection with `reverse.offer`, and then serves it as a normal device connection. The other Machine logs in with
-- the Work Permission's token, never with the owner token. When a spare starts to carry requests, the server dials
-- the next spare.
--
-- On the Pi Machine, each offered connection becomes a link. While links exist, the server publishes
-- `USERDIR/machine/reverse/<id>.json`. A local process connects through that file with the owner token and `relay`,
-- as through the record of a paired Machine. The server gives it one idle link of its own and passes the frames
-- through unchanged. So the Project's Machine sees one connection for each local Client, with its own close.
local json = require "core.json"
local machine = require "machine"
local net = require "net"

local M = {}

local REDIAL_SECONDS, REFUSED_SECONDS, HANDSHAKE_SECONDS = 2, 60, 10
-- The request ID of the server's own `ping` on a link.
local PING_ID = 0
-- Connections for one Work Permission, and links from all devices. The server keeps room for other Clients,
-- such as the owner.
local MAX_LINKS, MAX_ALL_LINKS = 8, 16

local function to_hex(bytes)
  return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function from_hex(text)
  return (text:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end))
end

-- A Machine ID names files on a file system that ignores case, so it must be a short lowercase ID.
local valid_id = require("core.machine_project").valid_id

local function valid_pin(pin)
  return type(pin) == "string" and #pin == 64 and pin:match("^%x+$") ~= nil
end

local function records_directory()
  return USERDIR .. PATHSEP .. "machines"
end

local function relay_directory()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "reverse"
end

local function relay_path(id)
  return relay_directory() .. PATHSEP .. id .. ".json"
end

local function read_record(path)
  local handle = io.open(path, "rb")
  local ok, record = pcall(json.decode, handle and handle:read("*a") or "")
  if handle then handle:close() end
  if ok and type(record) == "table" and valid_id(record.machine) and type(record.host) == "string" then
    record.path = path
    return record
  end
end

-- The record of a paired Machine, by Machine ID or host. Returns nil when this PC has not paired with it.
local function find_record(name)
  local wanted = name:lower()
  for _, file in ipairs(system.list_dir(records_directory()) or {}) do
    local record = file:match("^%x+%.json$") and read_record(records_directory() .. PATHSEP .. file)
    if record and (record.machine == name or record.host:lower() == wanted) then return record end
  end
end

-- `ctx` holds the server's parts: `server`, `reply`, `fail`, `log`, `find_device`, `save_devices`, `add_client`,
-- `write_file`, `stalled`, `remove_guest` and `protocol`.
function M.new(ctx)
  local server, reply, fail, log = ctx.server, ctx.reply, ctx.fail, ctx.log
  local R, dialers = {}, {}
  -- The links of each Machine on the Pi Machine: `idle` waits for a local Client, `count` counts all live links.
  local machines = {}

  local function count_clients(test)
    local count = 0
    for _, client in ipairs(server.clients) do
      if not client.dead and test(client) then count = count + 1 end
    end
    return count
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The Project's Machine

  -- Opens one spare connection at the Machine of a Work Permission while `active()` returns the permission.
  -- Returns the served Client, or nil and an error.
  local function open_spare(device, active)
    -- A guest grant keeps its record apart from the paired Machines.
    local path = device.work.path or records_directory() .. PATHSEP .. device.work.machine .. ".json"
    local record = read_record(path)
    -- A record without a pin connects without TLS, and an empty pin accepts any certificate.
    if not record or record.machine ~= device.work.machine or not valid_pin(record.pin) then
      return nil, {code = "no_pin", message = "The Machine's record has no TLS certificate"}
    end
    if device.work.pin ~= record.pin then
      return nil, {code = "pin_changed", message = "Revoke the old Work Permission and grant a new one"}
    end
    local token = machine.unprotect(from_hex(device.work.token))
    if not token then return nil, {code = "protect_failed", message = "Cannot read the Work Permission's token"} end
    local MachineClient = require "core.machine_client"
    local outcome, client
    -- The connect and the `hello` reply take up to 10 seconds, and the offer up to 10 more.
    local deadline = system.get_time() + 2 * HANDSHAKE_SECONDS
    -- `pinned` refuses a record without a pin at each connect, also when the record changes later.
    client = MachineClient.new(path, function()
      local supported = false
      for _, method in ipairs(client.features or {}) do supported = supported or method == "reverse.offer" end
      if not active() then
        outcome = {code = "removed", message = "The Work Permission was removed"}
      elseif client.machine ~= device.work.machine then
        outcome = {code = "wrong_machine", message = "Another Machine answered at the record's address"}
      elseif not supported then
        outcome = {code = "unsupported", message = "The Machine cannot take a Reverse Dial"}
      else
        client:request("reverse.offer", {device = device.id, token = token}, nil, function(err)
          if err then outcome = err; return end
          local socket, decoder = client:detach()
          if not active() then
            socket:close()
            outcome = {code = "removed", message = "The Work Permission was removed"}
            return
          end
          local added = ctx.add_client(socket, decoder, device.id)
          outcome = added and {client = added} or {code = "too_many", message = "This server has too many Clients"}
        end)
      end
    end, {pinned = device.work.pin})
    while not outcome and active() and system.get_time() < deadline do coroutine.yield(0.1) end
    client:close()
    if outcome and outcome.client then return outcome.client end
    return nil, outcome or {code = "timeout", message = "The Machine did not take the offer"}
  end

  -- Keeps one spare connection at the Machine of a Work Permission while the permission exists.
  local function dial(device_id)
    if dialers[device_id] then return end
    local dialer = {}
    dialers[device_id] = dialer
    local function active()
      local device = dialers[device_id] == dialer and ctx.find_device(device_id)
      return device and device.work and device or nil
    end
    require("core").add_background_thread(function()
      while active() do
        local device = active()
        local links = count_clients(function(client) return client.reverse == device_id end)
        if links >= MAX_LINKS then
          coroutine.yield(REDIAL_SECONDS)
        else
          local spare, err = open_spare(device, active)
          if spare then
            while not spare.dead and not spare.used and active() do coroutine.yield(0.1) end
            if not active() then spare.dead = true end
            -- A used spare carries a Client of the other Machine. Dial the next spare at once.
            if spare.dead then coroutine.yield(REDIAL_SECONDS) end
          elseif active() then
            local transient = err.code == "offline" or err.code == "disconnected" or err.code == "timeout"
            if not transient then
              log("Reverse Dial to Machine %s refused: %s", device.work.machine, tostring(err.message or err.code))
            end
            coroutine.yield(transient and REDIAL_SECONDS or REFUSED_SECONDS)
          end
        end
      end
      if dialers[device_id] == dialer then dialers[device_id] = nil end
    end)
  end

  -- The device that a Machine logs in as through a Reverse Dial, or nil and an error.
  local function work_device(record)
    local token = net.random_token()
    local protected, err = machine.protect(token)
    if not protected then return nil, tostring(err) end
    return {id = net.random_token():sub(1, 16), level = "full", paired = os.time(), name = record.host,
      token = machine.content_version(token), work = {machine = record.machine, pin = record.pin, token = to_hex(protected)}}
  end

  -- Gives the helper of an accepted invite Full control through the record at `path`, in memory only, and dials it.
  -- Returns the device, or nil, an error code and a message.
  function R.grant_guest(path)
    local record = read_record(path)
    if not record or not valid_pin(record.pin) then return nil, "invalid_reply", "The invite gave no valid record" end
    if record.machine == server.machine then return nil, "same_machine", "This invite is from this PC" end
    local device, err = work_device(record)
    if not device then return nil, "protect_failed", err end
    device.work.path = path
    server.temporary[#server.temporary + 1] = device
    dial(device.id)
    return device
  end

  -- `work.set {machine, on}` gives or removes a Work Permission for a paired Machine, by Machine ID or host.
  -- Only the owner at this PC can change it.
  local function set_work(client, id, params)
    if client.device then return fail(client, id, "forbidden", "Only this PC's owner can give a Work Permission") end
    if type(params.machine) ~= "string" or params.machine == "" then
      return fail(client, id, "invalid_request", "Name a paired Machine")
    end
    if type(params.on) ~= "boolean" then return fail(client, id, "invalid_request", "on must be true or false") end
    local record = find_record(params.machine)
    if params.on == false then
      local devices, removed = {}, {}
      for _, device in ipairs(server.devices) do
        if device.work and (device.work.machine == params.machine or record and device.work.machine == record.machine) then
          removed[device.id] = true
        else
          devices[#devices + 1] = device
        end
      end
      if next(removed) then
        if not pcall(ctx.save_devices, devices) then return fail(client, id, "save_failed", "Cannot save Work Permission") end
        for key in pairs(removed) do dialers[key] = nil end
        for _, other in ipairs(server.clients) do
          if removed[other.device] or removed[other.reverse] then other.dead = true end
        end
      end
      log("Machine server removed the Work Permission for %s", params.machine)
      return reply(client, id, {result = {on = false}})
    end
    if not record then return fail(client, id, "unknown_machine", "This PC has not paired with that Machine") end
    if not valid_pin(record.pin) then
      return fail(client, id, "no_pin", "Pair with that Machine again: its record has no TLS certificate")
    end
    for _, device in ipairs(server.devices) do
      if device.work and device.work.machine == record.machine then
        if device.work.pin ~= record.pin then
          return fail(client, id, "pin_changed", "Revoke the old Work Permission and grant a new one")
        end
        dial(device.id)
        return reply(client, id, {result = {on = true, machine = record.machine, device = device.id, name = device.name}})
      end
    end
    local device, err = work_device(record)
    if not device then return fail(client, id, "protect_failed", err) end
    local devices = require("core.common").merge(server.devices)
    devices[#devices + 1] = device
    if not pcall(ctx.save_devices, devices) then return fail(client, id, "save_failed", "Cannot save Work Permission") end
    log("Machine server gave a Work Permission to Machine %s", record.machine)
    dial(device.id)
    reply(client, id, {result = {on = true, machine = record.machine, device = device.id, name = device.name}})
  end

  -- A reversed connection must log in as its own Work Permission.
  function R.check_hello(client, params)
    return not client.reverse or params.device == client.reverse and params.pair == nil and params.token ~= nil
  end

  -- Marks a spare that carries its first request, so the dialer opens the next spare.
  function R.request(client, method)
    if client.reverse and method ~= "hello" then client.used = true end
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The Pi Machine

  -- `guest` marks the PC of an accepted invite.
  local function publish(id)
    require("core.common").mkdirp(relay_directory())
    return pcall(ctx.write_file, relay_path(id), json.encode {version = 1, machine = id,
      name = machines[id].name, guest = machines[id].guest, port = server.port, token = server.token, relay = id})
  end

  -- `reverse.offer {device, token}` turns a paired device's connection into a link. The server logs in to the other
  -- Machine with the offered credentials.
  local function offer(client, id, params)
    if not client.device or ctx.find_device(client.device).work then
      return fail(client, id, "forbidden", "Only a paired Machine can offer a Reverse Dial")
    end
    if type(params.device) ~= "string" or type(params.token) ~= "string" then
      return fail(client, id, "invalid_request", "The offer needs a device and a token")
    end
    local device = client.device
    if count_clients(function(other) return other.link and other.device == device end) >= MAX_LINKS
        or count_clients(function(other) return other.link end) >= MAX_ALL_LINKS then
      return fail(client, id, "too_many", "This Machine has too many links")
    end
    reply(client, id, {result = {}})
    client.link = {deadline = system.get_time() + HANDSHAKE_SECONDS}
    -- Replies can carry files.
    client.decoder:limits()
    local written = client.socket:write(machine.frame("request", 1, json.encode({method = "hello",
      params = {protocol = ctx.protocol, device = params.device, token = params.token}})))
    if not written then client.dead = true end
  end

  local function link_ready(client, body)
    local ok, value = pcall(json.decode, body)
    local hello = ok and type(value) == "table" and value.result
    local function refuse(reason)
      log("Machine server refused a Reverse Dial: %s", reason)
      client.dead = true
    end
    if type(hello) ~= "table" or not valid_id(hello.machine) or hello.machine == server.machine then
      local message = ok and type(value) == "table" and type(value.error) == "table" and value.error.message
      return refuse(tostring(message or "invalid hello reply"))
    end
    -- A paired device offers one Machine, and one device offers each Machine. The first offer binds them.
    local device = ctx.find_device(client.device)
    if server.reserved[hello.machine] then return refuse("Machine identity reserved after revocation") end
    if not device or device.machine and device.machine ~= hello.machine then
      return refuse("device " .. tostring(client.device) .. " offered another Machine")
    end
    for _, other in ipairs(server.devices) do
      if other ~= device and other.machine == hello.machine then
        return refuse("another device already offers Machine " .. hello.machine)
      end
    end
    for _, other in ipairs(server.temporary) do
      if other ~= device and other.machine == hello.machine then
        -- A PC that lost its grant comes back with a new invite. It replaces only a guest without a connection.
        if device.level ~= "guest"
            or count_clients(function(old) return old.device == other.id end) > 0 then
          return refuse("another guest already offers Machine " .. hello.machine)
        end
        ctx.remove_guest(other)
        break
      end
    end
    if device.level == "guest" then
      -- A guest names its own Machine ID. It must not take the route of the owner's Machine.
      if find_record(hello.machine) then return refuse("a guest claims paired Machine " .. hello.machine) end
      device.machine = hello.machine
    elseif not device.machine then
      device.machine = hello.machine
      local saved, err = pcall(ctx.save_devices)
      if not saved then
        device.machine = nil
        return refuse("cannot save its binding: " .. tostring(err))
      end
    end
    local entry = machines[hello.machine] or {idle = {}, count = 0}
    entry.name = client.name or ("Machine " .. hello.machine:sub(1, 8))
    entry.guest = device.level == "guest" or nil
    if entry.count == 0 then
      machines[hello.machine] = entry
      local published, err = publish(hello.machine)
      if not published then
        machines[hello.machine] = nil
        return refuse("cannot write its file: " .. tostring(err))
      end
      log("Reverse Dial from Machine %s is ready", hello.machine)
    end
    entry.count = entry.count + 1
    entry.idle[#entry.idle + 1] = client
    client.link.deadline, client.link.machine, client.link.hello = nil, hello.machine, hello
  end

  -- Passes frames from `client` to its partner while the partner reads them. A link passes replies and a local
  -- Client passes requests.
  local function pass(client, kind_from)
    local partner = client.partner
    while not client.dead do
      if partner and (partner.dead or ctx.stalled(partner)) then
        if partner.dead then client.dead = true end
        return
      end
      local kind, id, body, bytes = client.decoder:next()
      if not kind then
        if id then client.dead = true; return end
        local chunk = client.socket:read(65536)
        if not chunk then client.dead = true; return end
        if chunk == "" then return end
        client.decoder:feed(chunk)
      elseif kind ~= kind_from then
        client.dead = true
        return
      elseif not partner then
        -- An idle link answers only its own `hello`.
        if id ~= 1 or client.link.hello then client.dead = true; return end
        link_ready(client, body)
      elseif kind == "reply" and id == PING_ID then
        -- The answer to the `ping` that marked the link as used.
      else
        if kind == "request" then
          local decoded, request = pcall(json.decode, body)
          -- A second `hello` would carry this PC's owner token to the other Machine. The server's `ping` uses ID 0.
          if id == PING_ID or not decoded or type(request) ~= "table" or request.method == "hello" then
            client.dead = true
            return
          end
        end
        if not partner.socket:write(machine.frame(kind, id, body, bytes)) then partner.dead = true end
      end
    end
  end

  -- Reads a link. An idle link waits for its `hello` reply; a used link passes replies to its local Client.
  function R.poll_link(client)
    if client.link.deadline and system.get_time() > client.link.deadline then
      log("Machine server closes a Reverse Dial that did not log in")
      client.dead = true
      return
    end
    pass(client, "reply")
  end

  -- Passes the requests of a local Client that uses a link.
  function R.poll_relay(client)
    pass(client, "request")
  end

  -- Local Pi uses its owner's existing TLS pairing for Linux. Only this process unwraps the device token.
  -- Give each tool connection a separate link, just like Reverse Dial, without publishing a reverse record.
  function R.connect_paired(client, id, target, level, device)
    if device or level ~= "full" or not valid_id(target) or target == server.machine then
      client.closing = true
      return fail(client, id, "forbidden", "Only the local owner can relay to a paired Machine")
    end
    local path = records_directory() .. PATHSEP .. target .. ".json"
    local record = read_record(path)
    if not record or record.machine ~= target or record.level ~= "full" or not valid_pin(record.pin) then
      client.closing = true
      return fail(client, id, "forbidden", "Pair this Machine with Full control first")
    end
    client.connecting = require("core.machine_client").new(path, nil, {machine = target, pinned = record.pin})
    client.connect_id = id
  end

  function R.poll_paired(client)
    local peer = client.connecting
    if peer.state == "connecting" then return end
    client.connecting = nil
    if peer.state ~= "ready" or peer.level ~= "full" or peer.os ~= "Linux" or #server.clients >= ctx.max_clients - 4 then
      peer:close()
      client.closing = true
      return fail(client, client.connect_id, "offline", peer.error or "Cannot relay to the paired Linux Machine")
    end
    local socket, decoder = peer:detach()
    local link = {socket = socket, decoder = decoder, link = {}, authorized = true, partner = client}
    server.clients[#server.clients + 1] = link
    client.authorized, client.partner = true, link
    reply(client, client.connect_id, {result = {protocol = ctx.protocol, machine = peer.machine, epoch = peer.epoch,
      os = peer.os, shell = peer.shell, features = peer.features, level = peer.level}})
  end

  -- The `hello` result for a local process that connects through a Reverse Dial file, or nil, an error code and a
  -- message. Only the owner can use a link. The process gets an idle link of its own.
  function R.relay(client, params, level, device)
    if level ~= "full" or device then return nil, "forbidden", "Only this PC's owner can use a Reverse Dial" end
    local entry = type(params.relay) == "string" and machines[params.relay]
    local link
    while entry and #entry.idle > 0 and not link do
      local candidate = table.remove(entry.idle, 1)
      if not candidate.dead then link = candidate end
    end
    if not link then return nil, "offline", "The Machine has not dialed this PC" end
    client.partner, link.partner = link, client
    -- A request tells the Project's Machine that this link is used, so it dials the next spare at once.
    if not link.socket:write(machine.frame("request", PING_ID, json.encode({method = "ping", params = {}}))) then
      link.dead = true
    end
    local hello = link.link.hello
    return {protocol = hello.protocol, machine = hello.machine, epoch = hello.epoch, os = hello.os, shell = hello.shell,
      features = hello.features, level = hello.level}
  end

  function R.closed(client)
    if client.connecting then client.connecting:close() end
    if client.partner then client.partner.dead = true end
    local link = client.link
    local entry = link and link.machine and machines[link.machine]
    if not entry then return end
    for i = #entry.idle, 1, -1 do
      if entry.idle[i] == client then table.remove(entry.idle, i) end
    end
    entry.count = entry.count - 1
    if entry.count == 0 then
      machines[link.machine] = nil
      os.remove(relay_path(link.machine))
      log("Reverse Dial from Machine %s ended", link.machine)
    end
  end

  -- Removes the files of links from an earlier server, and dials for each Work Permission.
  function R.start()
    R.stop()
    for _, device in ipairs(server.devices) do
      if device.work then dial(device.id) end
    end
  end

  -- Removes the files of all links.
  function R.stop()
    for _, file in ipairs(system.list_dir(relay_directory()) or {}) do
      if file:match("^%x+%.json$") then os.remove(relay_directory() .. PATHSEP .. file) end
    end
  end

  -- True while Machine `id` has a link to this PC.
  function R.dialed(id)
    local entry = machines[id]
    return entry ~= nil and entry.count > 0
  end

  -- The name that Machine `id` gave with its link, or nil without a link.
  function R.name(id) return machines[id] and machines[id].name end

  R.methods = {["work.set"] = set_work, ["reverse.offer"] = offer}
  return R
end

return M
