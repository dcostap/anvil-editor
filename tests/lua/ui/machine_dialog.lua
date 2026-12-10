local command = require "core.command"
local common = require "core.common"
local dialog = require "core.ui.dialog"
local MachineClient = require "core.machine_client"
local access = require "core.machine_access"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local test = require "core.test"

-- Seam: the Machines Dialog against a real `anvil serve` for this user folder. The Dialog pairs this PC with its
-- own server, so one server plays both this PC and the other Machine. A fake Tailscale CLI stands in for
-- Tailscale, so the tests never change the PC's tailnet.
test.describe("Machines Dialog", function()
  local function wait_until(predicate, message)
    local deadline = system.get_time() + 20
    while system.get_time() < deadline do
      dialog.update()
      if predicate() then return end
      coroutine.yield(0.02)
    end
    test.fail(message)
  end

  local function call(client, method, params)
    local done, reply
    client:request(method, params, nil, function(...) done, reply = true, table.pack(...) end)
    wait_until(function() return done end, "No reply to " .. method)
    return table.unpack(reply, 1, reply.n)
  end

  local function type_into(open, field, text)
    open:focus(field)
    field:on_text(text)
  end

  local function open_dialog(name)
    test.ok(command.perform(name))
    local open = test.not_nil(dialog.current())
    wait_until(function() return open.owner and open.owner.state == "ready" end, "The Dialog did not connect")
    return open
  end

  test.before_each(function(context)
    context.run = access.run
    context.set_clipboard = system.set_clipboard
    context.hosted, context.select = system.is_hosted_surface, system.select_project
    system.set_clipboard = function(text) context.clipboard = text end
    context.project = USERDIR .. PATHSEP .. "machine-dialog-" .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(context.project))
    local second = context.project .. PATHSEP .. "second"
    test.ok(common.mkdirp(second))
    -- The server shares on another loopback address, so the tests open no port to the network.
    context.server, context.discovery = machine_server.start(USERDIR,
      { "--test-lan-address", "127.0.0.2", context.project, second })
    context.owner = MachineClient.new(machine_server.discovery_path(USERDIR))
  end)

  test.after_each(function(context)
    access.run = context.run
    system.set_clipboard = context.set_clipboard
    system.is_hosted_surface, system.select_project = context.hosted, context.select
    local open = dialog.current()
    if open then open:close() end
    context.owner:close()
    machine_server.stop(context.server)
    machine_server.stop(context.other)
    for _, path in ipairs({ context.project, USERDIR .. PATHSEP .. "machine", USERDIR .. PATHSEP .. "machines" }) do
      if system.get_file_info(path) then test.ok(test.remove_tree(path)) end
    end
  end)

  test.it("makes a pairing code that pairs a device, then revokes the device", function(context)
    access.run = function(_, on_done) on_done(nil, "missing") end
    local open = open_dialog("machine:manage")
    open.page_control:choose("this")
    test.ok(not test.not_nil(open.copy_code_button).visible)
    open.level_control:set_value("view")
    open.code_button:activate()
    wait_until(function() return open:active_code() ~= nil end, "No pairing code")
    local code = open:active_code().code
    test.ok(open.copy_code_button.visible)
    test.ok(open.copy_code_button:activate())
    test.equal(context.clipboard, code)

    local paired
    MachineClient.pair("127.0.0.1", context.discovery.port, context.clipboard, "Phone", function(err) paired = err or true end)
    wait_until(function() return paired ~= nil end, "The pairing did not end")
    test.equal(paired, true)
    wait_until(function() return #open.device_list.rows == 1 end, "The paired device does not show")
    test.equal(open.device_list.rows[1].name, "Phone")
    test.equal(open.device_list.rows[1].level, "view")
    -- The code works one time, so it no longer shows.
    test.is_nil(open:active_code())
    test.ok(not open.copy_code_button.visible)

    open.device_list:select(1)
    open.revoke_button:activate()
    wait_until(function() return #open.device_list.rows == 0 end, "The revoked device still shows")
    local _, listed = call(context.owner, "devices.list", {})
    test.equal(#listed.devices, 0)
  end)

  test.it("shares this PC on the tailnet through Tailscale Serve, and stops", function(context)
    local port = context.discovery.port
    local forwarded, commands = false, {}
    access.run = function(args, on_done)
      local line = table.concat(args, " ")
      commands[#commands + 1] = line
      if line == "status --json" then
        on_done('{"BackendState": "Running", "Self": {"DNSName": "desk.tail1234.ts.net."}}')
      elseif line == "serve status --json" then
        on_done(forwarded and string.format('{"TCP": {"%d": {"TCPForward": "localhost:%d"}}}', port, port) or "{}")
      elseif line == string.format("serve --bg --tcp %d tcp://localhost:%d", port, port) then
        forwarded = true
        on_done("")
      elseif line == string.format("serve --tcp %d off", port) then
        forwarded = false
        on_done("")
      else
        on_done(nil, "unexpected command: " .. line)
      end
    end
    local open = open_dialog("machine:manage")
    open.page_control:choose("this")
    wait_until(function() return open:access_text() == "Only this PC" end, "The Dialog does not show the access")
    test.ok(not test.not_nil(open.copy_address_button).visible)

    open.access_switch:activate()
    -- Other devices use this address to pair.
    local address = "desk.tail1234.ts.net:" .. port
    wait_until(function() return open:access_text() == address end, "Sharing did not turn on")
    test.ok(forwarded)
    test.ok(open.access_switch.value)
    test.ok(open.copy_address_button.visible)
    open.code_button:activate()
    wait_until(function() return open:active_code() ~= nil end, "No pairing code")
    local invite = open:pairing_invite()
    test.equal(invite.host, "desk.tail1234.ts.net")
    test.equal(invite.port, port)
    test.equal(invite.code, open:active_code().code)
    test.equal(#invite.pin, 64)
    test.ok(open.copy_address_button:activate())
    test.equal(context.clipboard, address)
    open.access_switch:activate()
    wait_until(function() return open:access_text() == "Only this PC" end, "Sharing did not stop")
    test.ok(not forwarded)
    test.ok(not open.access_switch.value)
    test.ok(not open.copy_address_button.visible)
    for _, line in ipairs(commands) do test.is_nil(line:find("unexpected", 1, true), line) end
  end)

  test.it("selects a tailnet peer without typing its address", function()
    access.run = function(_, done)
      done('{"BackendState":"Running","Peer":{"key":{"Online":true,"HostName":"desk","TailscaleIPs":["100.64.1.2"]}}}')
    end
    local open = open_dialog("machine:pair")
    test.ok(open.peer_list.visible)
    open.peer_list:activate()
    test.equal(open.address_field:get_text(), "100.64.1.2")
  end)

  test.it("shares this PC on the local network, and stops", function(context)
    access.run = function(_, on_done) on_done(nil, "missing") end
    local open = open_dialog("machine:manage")
    open.page_control:choose("this")
    wait_until(function() return open:lan_text() == "Off" end, "The Dialog does not show the local network")
    test.ok(not test.not_nil(open.copy_lan_button).visible)

    open.lan_switch:activate()
    -- Other devices on the network use this address to pair.
    local host = (os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME") or ""):lower()
    local address = host .. ":" .. context.discovery.port
    wait_until(function() return open:lan_text() == address end, "Sharing did not turn on")
    wait_until(function() return context.owner.state == "ready" end, "The owner did not connect")
    test.equal(select(2, call(context.owner, "sharing.get", {})).lan, true)
    test.ok(open.lan_switch.value)
    test.ok(open.copy_lan_button:activate())
    test.equal(context.clipboard, address)

    open.lan_switch:activate()
    wait_until(function() return open:lan_text() == "Off" end, "Sharing did not stop")
    test.equal(select(2, call(context.owner, "sharing.get", {})).lan, false)
    test.ok(not open.copy_lan_button.visible)
  end)

  test.it("pairs with a Machine from its address and code, then forgets it", function(context)
    access.run = function(_, on_done) on_done(nil, "missing") end
    wait_until(function() return context.owner.state == "ready" end, "The owner did not connect")
    local _, pairing = call(context.owner, "pairing.start", { level = "full" })

    local open = open_dialog("machine:pair")
    test.equal(open.focused, open.address_field)
    type_into(open, open.address_field, "127.0.0.1:99999")
    test.not_ok(open:confirm())
    test.equal(open.focused, open.address_field)
    open.address_field:select_all()
    type_into(open, open.address_field, "127.0.0.1:" .. context.discovery.port)
    test.ok(open:confirm())
    test.equal(open.focused, open.code_field)
    type_into(open, open.code_field, "12")
    test.not_ok(open:confirm())
    open.code_field:select_all()
    type_into(open, open.code_field, pairing.code)
    test.ok(open:confirm())
    wait_until(function() return #open.machine_list.rows == 1 end, "The paired Machine does not show")
    local record = open.machine_list.rows[1]
    test.equal(record.host, "127.0.0.1")
    test.equal(record.port, context.discovery.port)
    wait_until(function() return open.clients[record.machine].state == "ready" end, "The Machine is not online")

    test.ok(open.open_button:activate())
    test.equal(dialog.current(), open)
    wait_until(function() return open.project_list and open.project_list:selected_row() end, "No Machine Projects")
    test.ok(common.path_equals(open.project_list:selected_row().path, context.project))
    test.ok(open:cancel())
    test.equal(dialog.current(), open)

    test.ok(open.machine_list:activate())
    wait_until(function() return open.project_list:selected_row() end, "Projects did not reopen")
    type_into(open, open.project_filter, "second")
    test.equal(#open.project_list.rows, 1)
    local opened
    system.is_hosted_surface = function() return true end
    system.select_project = function(key) opened = key; return true end
    test.ok(open:confirm())
    test.is_nil(dialog.current())
    local machine, path = require("core.machine_project").parse(opened)
    test.equal(machine, record.machine)
    test.ok(common.path_equals(path, context.project .. PATHSEP .. "second"))
    system.is_hosted_surface, system.select_project = context.hosted, context.select
    open = open_dialog("machine:manage")
    wait_until(function() return open.clients[record.machine].state == "ready" end, "Machine did not reconnect")

    -- With Full control, Forget also removes this PC from the Machine's devices.
    open.machine_list:select(1)
    open.forget_button:activate()
    wait_until(function() return #open.machine_list.rows == 0 end, "The Machine still shows")
    test.equal(#MachineClient.records(), 0)
    local _, listed = call(context.owner, "devices.list", {})
    test.equal(#listed.devices, 0)
  end)

  test.it("grants and removes Work Permission without forgetting the paired Machine", function(context)
    local user = context.project .. PATHSEP .. "host"
    test.ok(common.mkdirp(user))
    local discovery
    context.other, discovery = machine_server.start(user, {})
    local owner = MachineClient.new(machine_server.discovery_path(user))
    local _, pairing = call(owner, "pairing.start", {level = "view"})
    owner:close()
    local paired, failure
    MachineClient.pair("127.0.0.1", discovery.port, pairing.code, "Laptop", function(err) paired, failure = true, err end)
    wait_until(function() return paired end, "The laptop did not pair")
    test.is_nil(failure)
    local open = open_dialog("machine:manage")
    open.machine_list:select(1)
    wait_until(function() return open.work_button and open.work_button.enabled end, "No Work Permission action")
    open.work_button:activate()
    wait_until(function() return open.device_list.rows[1] and open.device_list.rows[1].work == discovery.machine end,
      "The permission was not granted")
    open.work_button:activate()
    wait_until(function() return #open.device_list.rows == 0 end, "The permission was not removed")
    test.equal(open.machine_list:selected_row().machine, discovery.machine)
    open.work_button:activate()
    local relay = user .. PATHSEP .. "machine" .. PATHSEP .. "reverse" .. PATHSEP .. context.discovery.machine .. ".json"
    wait_until(function() return system.get_file_info(relay) end, "The Reverse Dial did not connect")
    open.forget_button:activate()
    wait_until(function() return #open.machine_list.rows == 0 end, "The Machine was not forgotten")
    wait_until(function() return not system.get_file_info(relay) end, "Forget left the Work Permission active")
  end)
end)
