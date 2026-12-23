local common = require "core.common"
local json = require "core.json"
local MachineClient = require "core.machine_client"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local test = require "core.test"

-- Seam: two real `anvil serve` processes with their own user folders. The helper makes an invite. The other PC accepts
-- it, dials the helper, and the helper works on that PC. The other PC maps its files into a private folder
-- (`--test-root`), so a read proves which server answered.
test.describe("Machine guest", function()
  local function write_file(path, text)
    common.mkdirp(common.dirname(path))
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function read_json(path)
    local file = assert(io.open(path, "rb"))
    local value = json.decode(file:read("*a"))
    file:close()
    return value
  end

  local function call(client, method, params)
    local done, reply
    client:request(method, params, nil, function(...) done, reply = true, table.pack(...) end)
    local deadline = system.get_time() + 20
    while not done and system.get_time() < deadline do coroutine.yield(0.01) end
    test.ok(done, "The Machine did not answer " .. method)
    return table.unpack(reply, 1, reply.n)
  end

  local function wait_until(condition, message)
    local deadline = system.get_time() + 30
    while not condition() and system.get_time() < deadline do coroutine.yield(0.05) end
    test.ok(condition(), message)
  end

  local function exists(path) return system.get_file_info(path) ~= nil end

  test.before_each(function(context)
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "mg" .. math.floor(system.get_time() * 1000) % 1000000
    context.helper_user = context.root .. PATHSEP .. "helper"
    context.guest_user = context.root .. PATHSEP .. "guest"
    context.store = context.root .. PATHSEP .. "store"
    context.project = context.root .. PATHSEP .. "notes"
    context.notes = context.project .. PATHSEP .. "notes.md"
    test.ok(common.mkdirp(context.helper_user))
    test.ok(common.mkdirp(context.guest_user))
    write_file(context.notes, "Helper copy\n")
    write_file(context.store .. PATHSEP .. context.notes:gsub("^(%a):", "%1"), "Guest copy\n")
    context.clients = {}
    function context.client(path)
      local found = MachineClient.new(path)
      context.clients[#context.clients + 1] = found
      return found
    end
    context.helper, context.helper_discovery = machine_server.start(context.helper_user,
      {"--test-guest-seconds", "6", "--test-guest-address", "127.0.0.1", context.project})
    context.guest, context.guest_discovery = machine_server.start(context.guest_user,
      {"--test-root", context.store, context.project})
    context.helper_owner = context.client(machine_server.discovery_path(context.helper_user))
    context.guest_owner = context.client(machine_server.discovery_path(context.guest_user))
    context.relay_file = context.helper_user .. PATHSEP .. "machine" .. PATHSEP .. "reverse" .. PATHSEP
      .. context.guest_discovery.machine .. ".json"
    context.record = context.guest_user .. PATHSEP .. "machine" .. PATHSEP .. "guest" .. PATHSEP
      .. context.helper_discovery.machine .. ".json"
  end)

  test.after_each(function(context)
    if context.restore then context.restore() end
    for _, client in ipairs(context.clients) do client:close() end
    machine_server.stop(context.guest)
    machine_server.stop(context.helper)
    test.ok(test.remove_tree(context.root))
  end)

  local function invite(context)
    local err, made = call(context.helper_owner, "guest.invite", {})
    test.is_nil(err, err and err.message)
    return {host = made.host, port = made.port, pin = made.pin, secret = made.secret}
  end

  local function join(context)
    local made = invite(context)
    local err = call(context.guest_owner, "guest.accept", made)
    test.is_nil(err, err and err.message)
    wait_until(function() return exists(context.relay_file) end, "The other PC did not dial")
    return made
  end

  test.it("lets the helper work on a PC that accepted an invite, and gives that PC nothing", function(context)
    local made = join(context)
    local pc = context.client(context.relay_file)
    local err, _, bytes = call(pc, "files.read", {path = context.notes})
    test.is_nil(err, err and err.message)
    test.equal(bytes, "Guest copy\n")
    test.equal(pc.level, "full")
    test.equal(read_json(context.relay_file).guest, true)

    -- The other PC's own credentials open no service of the helper.
    local guest = context.client(context.record)
    for _, method in ipairs({"projects.list", "files.read", "terminal.list", "sharing.get", "guest.invite", "work.set"}) do
      test.equal((call(guest, method, {path = context.notes})).code, "forbidden", method)
    end

    -- An invite works one time.
    test.equal((call(context.guest_owner, "guest.accept", made)).code, "unauthorized")
  end)

  -- Runs `anvil machine ...` on the other PC with `answer` as its typed text. Returns its exit code and output.
  local function guest_command(context, answer, ...)
    local proc = assert(process.start({EXEFILE, "machine", ...}, {
      stdin = process.REDIRECT_PIPE, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_PIPE,
      env = {ANVIL_USERDIR = context.guest_user},
    }))
    if answer then proc:write(answer) end
    proc:close_stream(process.STREAM_STDIN)
    local code = proc:wait(60000, 0.01)
    return code, (proc:read_stdout(65536) or "") .. (proc:read_stderr(65536) or "")
  end

  test.it("accepts an invite from the command line only after a yes", function(context)
    local text = require("core.machine_invite").format(invite(context))
    local code, output = guest_command(context, nil, "accept", "hello")
    test.equal(code, 1, output)
    for _, answer in ipairs({"n\n", "\n", ""}) do
      code, output = guest_command(context, answer, "accept", text)
      test.equal(code, 1, output)
      test.contains(output, "control this PC?")
      test.not_ok(exists(context.record), "It accepted without a yes")
    end
    code, output = guest_command(context, "y\n", "accept", text)
    test.equal(code, 0, output)
    local device = test.not_nil(output:match("anvil machine revoke (%x+)"), output)
    wait_until(function() return exists(context.relay_file) end, "The other PC did not dial")
    code, output = guest_command(context, nil, "devices")
    test.ok(output:find(device .. ".-Invite"), output)
    -- The invite works one time.
    code, output = guest_command(context, "y\n", "accept", text)
    test.equal(code, 1, output)
    test.contains(output, "Ask for a new one")
    test.equal(guest_command(context, nil, "revoke", device), 0)
    wait_until(function() return not exists(context.record) end, "The access did not end")
  end)

  test.it("keeps the public door and the normal door apart", function(context)
    join(context)
    -- A guest cannot log in at the normal port.
    local record = read_json(context.record)
    record.port = context.helper_discovery.port
    local path = context.root .. PATHSEP .. "normal-port.json"
    write_file(path, json.encode(record))
    local client = context.client(path)
    wait_until(function() return client.error == "The credentials are not valid" end, "The normal port took a guest")

    -- A pairing code does not work at the public port, and its try does not use up the code.
    local made = invite(context)
    local _, pairing = call(context.helper_owner, "pairing.start", {level = "full"})
    local done, err
    MachineClient.pair("127.0.0.1", made.port, pairing.code, "Stranger", function(e) done, err = true, e end)
    wait_until(function() return done end, "The pairing did not end")
    test.equal(err and err.code, "unauthorized")

    -- Neither does the owner token.
    local owner = read_json(machine_server.discovery_path(context.helper_user))
    owner.port = made.port
    path = context.root .. PATHSEP .. "public-owner.json"
    write_file(path, json.encode(owner))
    client = context.client(path)
    wait_until(function() return client.error ~= nil end, "The public port took the owner token")
    test.not_equal(client.state, "ready")
  end)

  test.it("ends for both PCs when either one ends it, and saves nothing", function(context)
    join(context)
    local _, listed = call(context.helper_owner, "devices.list", {})
    test.equal(#listed.devices, 1)
    test.equal(listed.devices[1].level, "guest")
    test.is_nil(call(context.helper_owner, "devices.revoke", {device = listed.devices[1].id}))
    wait_until(function() return not exists(context.relay_file) end, "The helper kept the link")

    join(context)
    _, listed = call(context.guest_owner, "devices.list", {})
    local mine
    for _, device in ipairs(listed.devices) do
      if device.work == context.helper_discovery.machine then mine = device end
    end
    test.not_nil(mine, "The other PC does not list its helper")
    test.is_nil(call(context.guest_owner, "devices.revoke", {device = mine.id}))
    wait_until(function() return not exists(context.relay_file) end, "The other PC kept the link")
    test.not_ok(exists(context.record))
    -- The helper forgets a PC that stays away.
    wait_until(function()
      local _, now = call(context.helper_owner, "devices.list", {})
      return #now.devices == 0
    end, "The helper still lists the PC")
    for _, user in ipairs({context.helper_user, context.guest_user}) do
      local path = user .. PATHSEP .. "machine" .. PATHSEP .. "devices.json"
      test.ok(not exists(path) or #read_json(path).devices == 0, "A guest was saved")
    end
  end)

  test.it("takes a new invite from a PC that the helper still remembers", function(context)
    join(context)
    -- The other PC restarts, so it loses its grant. The helper still lists it.
    context.guest_owner:close()
    machine_server.stop(context.guest)
    context.guest = machine_server.start(context.guest_user, {"--test-root", context.store, context.project})
    context.guest_owner = context.client(machine_server.discovery_path(context.guest_user))
    join(context)
    -- It can also accept one more invite while it is connected.
    join(context)
    wait_until(function()
      local _, listed = call(context.helper_owner, "devices.list", {})
      return #listed.devices == 1 and listed.devices[1].machine == context.guest_discovery.machine
    end, "The helper did not replace the old guest")
    local _, mine = call(context.guest_owner, "devices.list", {})
    test.equal(#mine.devices, 1)
    local pc = context.client(context.relay_file)
    local err, _, bytes = call(pc, "files.read", {path = context.notes})
    test.is_nil(err, err and err.message)
    test.equal(bytes, "Guest copy\n")
  end)

  test.it("refuses a PC that claims the identity of a paired Machine", function(context)
    write_file(context.helper_user .. PATHSEP .. "machines" .. PATHSEP .. context.guest_discovery.machine .. ".json",
      json.encode {version = 1, machine = context.guest_discovery.machine, host = "laptop", port = 7690})
    test.is_nil(call(context.guest_owner, "guest.accept", invite(context)))
    coroutine.yield(3)
    test.not_ok(exists(context.relay_file), "A guest took the route of a paired Machine")
  end)

  -- A fake Tailscale CLI with the settings of a real one: `off` keeps the port's Funnel permission.
  local function fake_tailscale(options)
    local fake = {tcp = {["7690"] = "localhost:7690", ["443"] = options.used}, funnel = {}, commands = {}}
    function fake.run(args, on_done)
      local line = table.concat(args, " ")
      fake.commands[#fake.commands + 1] = line
      if line == "status --json" then
        return on_done('{"BackendState":"Running","Self":{"ID":"node1","DNSName":"desk.tail1.ts.net.","CapMap":{'
          .. (options.allowed and '"funnel": null' or '"https": null') .. '}}}')
      elseif line == "serve status --json" then
        local tcp = {}
        for port, target in pairs(fake.tcp) do tcp[port] = {TCPForward = target} end
        return on_done(json.encode({TCP = tcp}))
      end
      local kind, port, target = line:match("^(%l+) %-%-bg %-%-tcp (%d+) tcp://(localhost:%d+)$")
      if kind then
        fake.tcp[port], fake.funnel[port] = target, kind == "funnel" or nil
        return on_done("")
      end
      port = line:match("^serve %-%-tcp (%d+) off$")
      if port then fake.tcp[port] = nil; return on_done("") end
      on_done(nil, "unexpected command: " .. line)
    end
    return fake
  end

  test.it("makes a port public through Funnel and leaves other Tailscale settings alone", function(context)
    local access = require "core.machine_access"
    local run = access.run
    context.restore = function() access.run = run end
    local fake = fake_tailscale({allowed = true, used = "localhost:3000"})
    access.run = fake.run
    local err, found
    access.open_funnel(50123, function(...) err, found = ... end)
    test.is_nil(err, err and err.message)
    test.same(found, {host = "desk.tail1.ts.net", port = 8443})
    test.ok(fake.funnel["8443"])
    access.close_funnel(50123, function(e) err = e end)
    test.is_nil(err)
    test.is_nil(next(fake.funnel), "A Funnel permission stayed")
    test.same(fake.tcp, {["7690"] = "localhost:7690", ["443"] = "localhost:3000"})
    -- Nothing leads to this port any more, so a second end changes nothing.
    local count = #fake.commands
    access.close_funnel(50123, function(e) err = e end)
    test.is_nil(err)
    test.equal(#fake.commands, count + 1)

    -- Without the permission, it names the page that gives it and runs no command that would wait.
    fake = fake_tailscale({allowed = false})
    access.run = fake.run
    access.open_funnel(50123, function(...) err, found = ... end)
    test.equal(err.code, "no_funnel")
    test.equal(err.url, "https://login.tailscale.com/f/funnel?node=node1")
    test.same(fake.commands, {"status --json"})
  end)

  test.it("refuses an invite whose certificate does not match", function(context)
    local made = invite(context)
    local good = made.pin
    made.pin = string.rep("0", 64)
    test.equal((call(context.guest_owner, "guest.accept", made)).code, "wrong_certificate")
    -- The secret did not leave the PC, so the invite still works.
    -- An invite carries only the start of the certificate's fingerprint, but never less than 96 bits.
    made.pin = good:sub(1, 22)
    test.equal((call(context.guest_owner, "guest.accept", made)).code, "invalid_request")
    made.pin = good:sub(1, 24)
    test.is_nil(call(context.guest_owner, "guest.accept", made))
    -- The saved record pins the whole certificate.
    test.equal(read_json(context.record).pin, good)
  end)
end)
