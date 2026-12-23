-- Guests: help on another person's PC. See docs/pi-from-another-machine.md.
--
-- The helper's server makes an invite and opens the guest door, a second loopback listener that a public forwarder
-- can reach. The other PC accepts the invite, then dials the helper as for a Work Permission (`core.serve_reverse`).
-- So the helper gets Full control of that PC, and that PC can only offer its connections.
--
-- Both sides keep the grant in `server.temporary`, in memory only. It ends when either side revokes it, when either
-- server ends, or when the PCs had no connection for GONE_SECONDS.
local machine = require "machine"
local net = require "net"

local M = {}

local INVITE_SECONDS, GONE_SECONDS = 3600, 600
-- The guest door can be public. It holds few connections, so strangers leave room for the owner's own devices.
local MAX_DOOR_CLIENTS, MAX_DOOR_STRANGERS = 12, 4
-- All that a guest can call.
local GUEST_METHODS = {ping = true, ["reverse.offer"] = true}

local function guest_directory()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "guest"
end

local function remove_records()
  for _, name in ipairs(system.list_dir(guest_directory()) or {}) do
    os.remove(guest_directory() .. PATHSEP .. name)
  end
end

-- `ctx` holds the server's parts: `server`, `reply`, `fail`, `log`, `find_device`, `listen` (a new loopback listener
-- and its port), `grant` (a Work Permission from a record), `max_name`, and `gone_seconds` for tests.
function M.new(ctx)
  local server, reply, fail, log = ctx.server, ctx.reply, ctx.fail, ctx.log
  local gone_seconds = ctx.gone_seconds or GONE_SECONDS
  local G = {}
  local door, door_port, invite

  local function owner_only(client, id)
    if not client.device then return true end
    fail(client, id, "forbidden", "Only this PC's owner can do this")
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The helper

  -- `guest.invite {}` makes an invite that works one time and opens the guest door. A new invite replaces an unused
  -- one. The caller adds the address, because the server does not know its forwarder.
  local function start_invite(client, id)
    if not owner_only(client, id) then return end
    if not door then
      local listener, port = ctx.listen()
      if not listener then return fail(client, id, "listen_failed", "Cannot open the guest door: " .. tostring(port)) end
      door, door_port = listener, port
    end
    local secret = net.random_token()
    invite = {hash = machine.content_version(secret), expires = system.get_time() + INVITE_SECONDS}
    log("Machine server made an invite")
    reply(client, id, {result = {port = door_port, pin = server.tls:fingerprint(), secret = secret,
      expires_in = INVITE_SECONDS}})
  end

  -- `guest.cancel {}` ends an unused invite.
  local function cancel_invite(client, id)
    if not owner_only(client, id) then return end
    invite = nil
    reply(client, id, {result = {}})
  end

  -- Returns the level and the device of a connection at the guest door, and a new device's token.
  function G.log_in(params)
    if type(params.invite) == "string" then
      if not invite or system.get_time() > invite.expires
          or machine.content_version(params.invite) ~= invite.hash then
        return nil
      end
      invite = nil
      local token = net.random_token()
      local device = {id = net.random_token():sub(1, 16), level = "guest", paired = os.time(),
        name = type(params.name) == "string" and params.name ~= "" and params.name:sub(1, ctx.max_name) or "Guest",
        token = machine.content_version(token), seen = system.get_time()}
      server.temporary[#server.temporary + 1] = device
      log("Machine server took guest %s", device.id)
      return device.level, device, token
    end
    local device = ctx.find_device(params.device)
    if device and device.level == "guest" and type(params.token) == "string"
        and machine.content_version(params.token) == device.token then
      return device.level, device
    end
  end

  function G.allows(client, method)
    return client.level ~= "guest" or GUEST_METHODS[method] == true
  end

  -- The guest door while it can take one more connection, or nil.
  function G.door()
    if not door then return nil end
    local all, strangers = 0, 0
    for _, client in ipairs(server.clients) do
      if client.guest and not client.dead then
        all = all + 1
        if not client.authorized then strangers = strangers + 1 end
      end
    end
    return all < MAX_DOOR_CLIENTS and strangers < MAX_DOOR_STRANGERS and door or nil
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The other PC

  -- `guest.accept {host, port, pin, secret}` accepts an invite. It gives the helper Full control of this PC until
  -- the grant ends. The connection takes only the invite's certificate, so the secret reaches only the helper.
  local function accept_invite(client, id, params)
    if not owner_only(client, id) then return end
    if type(params.host) ~= "string" or params.host == "" or type(params.port) ~= "number"
        or type(params.secret) ~= "string" or type(params.pin) ~= "string"
        or #params.pin ~= 64 or not params.pin:match("^%x+$") then
      return fail(client, id, "invalid_request", "The invite is not complete")
    end
    local name = os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME") or "Guest"
    require("core.machine_client").pair(params.host, params.port, params.secret, name, function(err, path)
      if err then return fail(client, id, err.code or "failed", err.message or "The invite failed") end
      -- A new invite of the same helper replaces the old grant. Its record is already in place.
      for i = #server.temporary, 1, -1 do
        local old = server.temporary[i]
        if old.work and old.work.path == path then G.remove(old, true) end
      end
      local device, code, message = ctx.grant(path)
      if not device then
        os.remove(path)
        return fail(client, id, code, message)
      end
      device.seen = system.get_time()
      log("Machine server accepted the invite of Machine %s", device.work.machine)
      reply(client, id, {result = {machine = device.work.machine, device = device.id}})
    end, {invite = true, pin = params.pin:lower(), directory = guest_directory()})
  end

  ----------------------------------------------------------------------------------------------------------------
  -- Both

  -- Ends a grant and closes its connections at once. Returns false for a device that is not temporary.
  function G.remove(device, keep_record)
    for i, other in ipairs(server.temporary) do
      if other == device then
        table.remove(server.temporary, i)
        for _, client in ipairs(server.clients) do
          if client.device == device.id or client.reverse == device.id then client.dead = true end
        end
        if device.work and not keep_record then os.remove(device.work.path) end
        log("Machine server ended guest access %s", device.id)
        return true
      end
    end
    return false
  end

  local next_check = 0
  -- Ends the grants whose PCs are gone, and closes the guest door when nobody can use it.
  function G.poll()
    local now = system.get_time()
    if now < next_check then return end
    next_check = now + 1
    if invite and now > invite.expires then invite = nil end
    for _, client in ipairs(server.clients) do
      local device = not client.dead and client.authorized and ctx.find_device(client.reverse or client.device)
      if device and device.seen then device.seen = now end
    end
    local guests = false
    for i = #server.temporary, 1, -1 do
      local device = server.temporary[i]
      if now - device.seen > gone_seconds then
        G.remove(device)
      elseif device.level == "guest" then
        guests = true
      end
    end
    if door and not guests and not invite then
      door:close()
      door, door_port = nil, nil
      log("Machine server closed the guest door")
    end
  end

  function G.stop()
    if door then door:close() end
    door = nil
    remove_records()
  end

  remove_records()
  G.methods = {["guest.invite"] = start_invite, ["guest.cancel"] = cancel_invite, ["guest.accept"] = accept_invite}
  return G
end

return M
