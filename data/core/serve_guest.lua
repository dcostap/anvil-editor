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
-- A new public name takes some seconds to reach every name server.
local RESOLVE_SECONDS, RESOLVE_INTERVAL = 45, 3
-- The guest door can be public. It holds few connections, so strangers leave room for the owner's own devices.
local MAX_DOOR_CLIENTS, MAX_DOOR_STRANGERS = 12, 4
-- All that a guest can call.
local GUEST_METHODS = {ping = true, ["reverse.offer"] = true}

local function guest_directory()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "guest"
end

-- A Linux service has no HOSTNAME variable.
local function pc_name()
  local name = os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME")
  local file = not name and io.open("/etc/hostname", "rb")
  if file then
    name = (file:read("*l") or ""):match("%S+")
    file:close()
  end
  return name or "Guest"
end

local function remove_records()
  for _, name in ipairs(system.list_dir(guest_directory()) or {}) do
    os.remove(guest_directory() .. PATHSEP .. name)
  end
end

-- The loopback port of the guest door, while Tailscale may forward to it. The next server ends a forward that a
-- forced stop left behind.
local function funnel_file()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "funnel"
end

-- `ctx` holds the server's parts: `server`, `reply`, `fail`, `log`, `find_device`, `listen` (a new loopback listener
-- and its port), `grant` (a Work Permission from a record), `max_name`, `write_file`, and `gone_seconds` and `address`
-- for tests. `address` replaces Tailscale.
function M.new(ctx)
  local server, reply, fail, log = ctx.server, ctx.reply, ctx.fail, ctx.log
  local gone_seconds = ctx.gone_seconds or GONE_SECONDS
  local G = {}
  -- `route` is the public address of the door, and `opening` is true while Tailscale makes it.
  local door, door_port, invite, route, opening
  local access = require "core.machine_access"

  local function end_funnel(target)
    access.close_funnel(target, function(err)
      if err then return log("Machine server cannot end Funnel: %s", tostring(err)) end
      -- A newer door can have its own record.
      local file = io.open(funnel_file(), "rb")
      local saved = file and file:read("*a")
      if file then file:close() end
      if saved == tostring(target) then os.remove(funnel_file()) end
    end)
  end

  local function close_door()
    if not door then return end
    door:close()
    if not ctx.address then end_funnel(door_port) end
    door, door_port, route = nil, nil, nil
    log("Machine server closed the guest door")
  end

  local function owner_only(client, id)
    if not client.device then return true end
    fail(client, id, "forbidden", "Only this PC's owner can do this")
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The helper

  -- `guest.invite {}` makes an invite that works one time and opens the guest door. A new invite replaces an unused
  -- one. Tailscale Funnel gives the door a public address while an invite or a guest uses it.
  local function start_invite(client, id)
    if not owner_only(client, id) then return end
    if opening then return fail(client, id, "busy", "Another invite is on its way") end
    if not door then
      local listener, port = ctx.listen()
      if not listener then return fail(client, id, "listen_failed", "Cannot open the guest door: " .. tostring(port)) end
      door, door_port = listener, port
    end
    local function answer()
      -- 96 random bits keep the invite short. It works one time and for one hour.
      local secret = net.random_token():sub(1, 24)
      invite = {hash = machine.content_version(secret), expires = system.get_time() + INVITE_SECONDS}
      log("Machine server made an invite")
      reply(client, id, {result = {host = route.host, port = route.port, pin = server.tls:fingerprint(),
        secret = secret, expires_in = INVITE_SECONDS}})
    end
    if ctx.address then route = {host = ctx.address, port = door_port} end
    if route then return answer() end
    opening = true
    ctx.write_file(funnel_file(), tostring(door_port))
    access.open_funnel(door_port, function(err, found)
      opening = false
      if err then
        log("Machine server cannot open Funnel: %s", tostring(err.message))
        close_door()
        return fail(client, id, err.code, err.message, {url = err.url})
      end
      route = found
      answer()
    end)
  end

  -- `guest.cancel {}` ends an unused invite.
  local function cancel_invite(client, id)
    if not owner_only(client, id) then return end
    invite = nil
    reply(client, id, {result = {}})
  end

  -- The seconds that an unused invite still works, or nil.
  function G.invite_left()
    return invite and math.max(0, invite.expires - system.get_time()) or nil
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

  -- `guest.accept {host, port, pin, secret}` accepts an invite. `pin` is the start of the
  -- certificate's fingerprint, at least 96 bits. It gives the helper Full control of this PC until
  -- the grant ends. The connection takes only the invite's certificate, so the secret reaches only the helper.
  local function accept_invite(client, id, params)
    if not owner_only(client, id) then return end
    if type(params.host) ~= "string" or params.host == "" or type(params.port) ~= "number"
        or type(params.secret) ~= "string" or type(params.pin) ~= "string"
        or #params.pin < 24 or #params.pin > 64 or not params.pin:match("^%x+$") then
      return fail(client, id, "invalid_request", "The invite is not complete")
    end
    local name = pc_name()
    local resolve_until = system.get_time() + RESOLVE_SECONDS
    local try
    local function answered(err, path)
      if err and err.code == "unresolved" and not client.dead and system.get_time() < resolve_until then
        return require("core").add_background_thread(function() coroutine.yield(RESOLVE_INTERVAL); try() end)
      end
      if err then
        return fail(client, id, err.code or "failed", err.code == "unauthorized"
          and "This invite was used or has ended. Ask for a new one." or err.message or "The invite failed")
      end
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
    end
    function try()
      require("core.machine_client").pair(params.host, params.port, params.secret, name, answered,
        {invite = true, pin = params.pin:lower(), directory = guest_directory()})
    end
    try()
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
    if door and not guests and not invite and not opening then close_door() end
  end

  function G.stop()
    if door then door:close() end
    -- When this fails, the record stays and the next server ends the forward.
    if route and not ctx.address and access.close_funnel_now(route.port, door_port) then os.remove(funnel_file()) end
    door = nil
    remove_records()
  end

  remove_records()
  local left = io.open(funnel_file(), "rb")
  local target = left and tonumber(left:read("*a"))
  if left then left:close() end
  if target and not ctx.address then end_funnel(target) end
  G.methods = {["guest.invite"] = start_invite, ["guest.cancel"] = cancel_invite, ["guest.accept"] = accept_invite}
  return G
end

return M
