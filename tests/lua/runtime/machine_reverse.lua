local common = require "core.common"
local json = require "core.json"
local machine = require "machine"
local MachineClient = require "core.machine_client"
local net = require "net"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local test = require "core.test"

-- Seam: two real `anvil serve` processes with their own user folders. The laptop gives the main PC a Work
-- Permission. The laptop's server dials the main PC, and a Client on the main PC reaches the laptop through it.
-- The laptop maps its files into a private folder (`--test-root`), so a read proves which server answered.
test.describe("Reverse Dial", function()
  local function write_file(path, text)
    common.mkdirp(common.dirname(path))
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function call(client, method, params, bytes)
    local done, reply
    client:request(method, params, bytes, function(...) done, reply = true, table.pack(...) end)
    local deadline = system.get_time() + 10
    while not done and system.get_time() < deadline do coroutine.yield(0.01) end
    test.ok(done, "The Machine did not answer " .. method)
    return table.unpack(reply, 1, reply.n)
  end

  local function wait_until(condition, message)
    local deadline = system.get_time() + 30
    while not condition() and system.get_time() < deadline do coroutine.yield(0.05) end
    test.ok(condition(), message)
  end

  local function wait_ready(client)
    wait_until(function() return client.state == "ready" end, "The Client did not connect: " .. tostring(client.error))
  end

  test.before_each(function(context)
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "rd" .. math.floor(system.get_time() * 1000) % 1000000
    context.main_user = context.root .. PATHSEP .. "main"
    context.laptop_user = context.root .. PATHSEP .. "laptop"
    context.store = context.root .. PATHSEP .. "store"
    context.project = context.root .. PATHSEP .. "notes"
    context.notes = context.project .. PATHSEP .. "notes.md"
    test.ok(common.mkdirp(context.main_user))
    test.ok(common.mkdirp(context.laptop_user))
    write_file(context.notes, "Main PC copy\n")
    write_file(context.store .. PATHSEP .. context.notes:gsub("^(%a):", "%1"), "Laptop copy\n")
    context.clients = {}
    local function client(path)
      local found = MachineClient.new(path)
      context.clients[#context.clients + 1] = found
      return found
    end
    context.client = client

    context.main, context.main_discovery = machine_server.start(context.main_user, {})
    context.laptop, context.laptop_discovery = machine_server.start(context.laptop_user,
      {"--test-root", context.store, context.project})
    context.main_owner = client(machine_server.discovery_path(context.main_user))
    context.laptop_owner = client(machine_server.discovery_path(context.laptop_user))

    -- The laptop pairs with the main PC. The pairing writes the record into this process's user folder, so the
    -- test moves it to the laptop's user folder.
    local _, pairing = call(context.main_owner, "pairing.start", {level = "full"})
    local done, err, path
    MachineClient.pair("127.0.0.1", context.main_discovery.port, pairing.code, "Laptop", function(...)
      done, err, path = true, ...
    end)
    wait_until(function() return done end, "The pairing did not end")
    test.is_nil(err)
    local record = context.laptop_user .. PATHSEP .. "machines" .. PATHSEP .. context.main_discovery.machine .. ".json"
    test.ok(common.mkdirp(common.dirname(record)))
    test.ok(os.rename(path, record))
    context.relay_file = context.main_user .. PATHSEP .. "machine" .. PATHSEP .. "reverse" .. PATHSEP
      .. context.laptop_discovery.machine .. ".json"
  end)

  test.after_each(function(context)
    if context.editor then context.editor:close(); context.editor = nil end
    for _, client in ipairs(context.clients) do client:close() end
    if context.phone_record then os.remove(context.phone_record) end
    if context.fake then context.fake.listener:close() end
    machine_server.stop(context.laptop)
    machine_server.stop(context.main)
    test.ok(test.remove_tree(context.root))
  end)

  test.it("lets the main PC reach the laptop's server as a paired device", function(context)
    local err, given = call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    test.is_nil(err)
    test.equal(given.name, "127.0.0.1")
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")

    local laptop = context.client(context.relay_file)
    wait_ready(laptop)
    test.equal(laptop.machine, context.laptop_discovery.machine)
    test.equal(laptop.level, "full")
    local read_err, _, bytes = call(laptop, "files.read", {path = context.notes})
    test.is_nil(read_err)
    test.equal(bytes, "Laptop copy\n")

    local params = {project = context.project, caller = string.rep("a", 32), tool = "pane",
      arguments = {action = "split", target_project = context.root}}
    test.equal((call(context.laptop_owner, "editor.call", params)).code, "forbidden")
    test.equal((call(laptop, "editor.call", params)).code, "invalid_request")
    params.tool, params.arguments = "open_file", {path = context.root .. PATHSEP .. "outside.txt"}
    test.equal((call(laptop, "editor.call", params)).code, "outside_project")
    params.tool, params.arguments = "terminal_start", {}
    test.equal((call(laptop, "editor.call", params)).code, "not_supported")

    -- Publish only a laptop endpoint. Stand in for its GUI and record which file the request opens.
    local control = require("core.control").new(context.project)
    function control:call(name, args)
      assert(name == "open_file")
      return {opened = args.path}
    end
    context.editor = require("core.control_server").open(control)
    write_file(context.laptop_user .. PATHSEP .. "control" .. PATHSEP .. "1.json", json.encode {version = 1, project = context.project,
      executable = EXEFILE, url = context.editor.url, token = context.editor.token,
      pid = system.get_process_id(), created = system.get_process_creation_time()})
    require("core").add_thread(function()
      while context.editor do context.editor:poll(); coroutine.yield(.01) end
    end)
    params.tool, params.arguments = "open_file", {path = "notes.md", request_id = "remote-open"}
    local open_err, _, opened = call(laptop, "editor.call", params)
    test.is_nil(open_err, open_err and open_err.message)
    test.ok(common.path_equals(json.decode(opened).opened,
      context.store .. PATHSEP .. context.notes:gsub("^(%a):", "%1")))

    -- The laptop serves the main PC as a device, never as its owner. A device cannot start a Project's layout.
    local layout_err = call(laptop, "layout.set", {project = context.project, base = 0, layout = {}})
    test.equal(layout_err and layout_err.code, "not_ready")
  end)

  -- New Pi on Main PC: the laptop starts Pi's shell on the main PC for its own Project.
  test.it("lets the laptop start Pi's shell on the main PC for its Project, and reach only its own sessions", function(context)
    test.skip_if(PLATFORM ~= "Windows", "Terminal hosts use ConPTY")
    local machine_project = require "core.machine_project"
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    -- The laptop's Client for the main PC uses its paired record.
    local as_laptop = context.client(context.laptop_user .. PATHSEP .. "machines" .. PATHSEP
      .. context.main_discovery.machine .. ".json")
    wait_ready(as_laptop)
    local key = machine_project.key(context.laptop_discovery.machine, context.project)
    local size = {shell = "", scrollback_lines = 1000, cols = 80, rows = 24, cell_width = 8, cell_height = 16}
    local function start(client, project)
      local params = {project = project}
      for name, value in pairs(size) do params[name] = value end
      return call(client, "pi.start", params)
    end

    local err, started = start(as_laptop, key)
    test.is_nil(err, err and err.message)
    local id = started.session_id
    local text = assert(io.open(context.main_user .. PATHSEP .. "terminal-sessions" .. PATHSEP .. id .. ".lua", "rb"))
    local record = load(text:read("*a"), "=record", "t", {})()
    text:close()
    test.equal(record.project_path, key)
    local work = context.main_user .. PATHSEP .. "machine" .. PATHSEP .. "work"
    test.ok(common.path_belongs_to(record.cwd, work), "The shell did not start in the work folder: " .. record.cwd)

    -- The laptop lists and attaches the sessions of its Project on the main PC.
    local list_err, listed = call(as_laptop, "terminal.list", {project = key})
    test.is_nil(list_err)
    test.equal(listed.sessions[1] and listed.sessions[1].id, id)
    local attach = {id = id}
    for name, value in pairs(size) do attach[name] = value end
    local attach_err, attached = call(as_laptop, "terminal.attach", attach)
    test.is_nil(attach_err, attach_err and attach_err.message)
    call(as_laptop, "terminal.detach", {link = attached.link})

    -- Another Full device of the main PC has no binding to the laptop. It reaches neither the session nor the key.
    local _, pairing = call(context.main_owner, "pairing.start", {level = "full"})
    local paired, pair_err, other_path
    MachineClient.pair("127.0.0.1", context.main_discovery.port, pairing.code, "Phone", function(...)
      paired, pair_err, other_path = true, ...
    end)
    wait_until(function() return paired end, "The second pairing did not end")
    test.is_nil(pair_err)
    context.phone_record = other_path
    local phone = context.client(other_path)
    wait_ready(phone)
    test.equal((call(phone, "terminal.attach", attach)).code, "not_found")
    test.equal((call(phone, "terminal.list", {project = key})).code, "outside_project")
    test.equal((start(phone, key)).code, "outside_project")

    -- The laptop reaches no other Machine's Project, also with a key that normalizes to another key. The main PC
    -- starts Pi only for a Machine that dialed it.
    local other = machine_project.key(string.rep("c", 32), context.project)
    test.equal((start(as_laptop, other)).code, "outside_project")
    test.equal((call(as_laptop, "terminal.list", {project = other})).code, "outside_project")
    local dotted = machine_project.key(context.laptop_discovery.machine, context.project .. "\\..\\notes")
    test.equal((call(as_laptop, "terminal.list", {project = dotted})).code, "outside_project")
    test.equal((start(context.main_owner, other)).code, "not_dialed")

    -- A shell that its Client never read ends with its link, as after a lost reply.
    local unread_err, unread = start(as_laptop, key)
    test.is_nil(unread_err, unread_err and unread_err.message)
    local unread_file = assert(io.open(context.main_user .. PATHSEP .. "terminal-sessions" .. PATHSEP
      .. unread.session_id .. ".lua", "rb"))
    local unread_record = load(unread_file:read("*a"), "=record", "t", {})()
    unread_file:close()
    call(as_laptop, "terminal.detach", {link = unread.link})
    wait_until(function()
      return not require("terminal_link").host_alive(unread_record.host_pid, unread_record.host_creation_time)
    end, "The unread shell kept running")
  end)

  test.it("runs a command on the laptop in a Project folder", function(context)
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    local laptop = context.client(context.relay_file)
    wait_ready(laptop)
    local err, started = call(laptop, "exec.start", {cwd = context.project,
      command = "echo to-error >&2; cat notes.md; echo made > made.txt; exit 3"})
    test.is_nil(err)
    local output, result = ""
    repeat
      local read_err, bytes
      read_err, result, bytes = call(laptop, "exec.read", {id = started.id})
      test.is_nil(read_err)
      output = output .. (bytes or "")
    until result.done
    test.equal(result.code, 3)
    test.ok(output:find("to-error", 1, true), output)
    test.ok(output:find("Laptop copy", 1, true), output)
    local store = context.store .. PATHSEP .. context.project:gsub("^(%a):", "%1")
    test.not_nil(system.get_file_info(store .. PATHSEP .. "made.txt"), "The command did not run in the laptop's folder")

    local missing = call(laptop, "exec.start", {cwd = context.project .. PATHSEP .. "missing", command = "echo no"})
    test.equal(missing and missing.code, "not_a_folder")
  end)

  test.it("runs commands with PowerShell on a laptop without Git Bash", function(context)
    test.skip_if(PLATFORM ~= "Windows", "Only Windows needs Git Bash")
    machine_server.stop(context.laptop)
    local none = context.root .. PATHSEP .. "no-programs"
    context.laptop, context.laptop_discovery = machine_server.start(context.laptop_user,
      {"--test-root", context.store, context.project},
      {ProgramFiles = none, ["ProgramFiles(x86)"] = none, ProgramW6432 = none})
    context.laptop_owner:close()
    context.laptop_owner = context.client(machine_server.discovery_path(context.laptop_user))
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    local laptop = context.client(context.relay_file)
    wait_ready(laptop)
    test.equal(laptop.shell, "powershell")
    local function run(command)
      local err, started = call(laptop, "exec.start", {cwd = context.project, command = command})
      test.is_nil(err, err and err.message)
      local output, result = ""
      repeat
        local read_err, bytes
        read_err, result, bytes = call(laptop, "exec.read", {id = started.id})
        test.is_nil(read_err)
        output = output .. (bytes or "")
      until result.done
      return output, result.code
    end
    -- Several lines, quotes and text that is not ASCII stay whole. Standard error is in the output.
    local output, code = run("$name = 'caf\u{e9} \u{20ac}'\nif ($true) {\n  \"<$name>\"\n}\ncmd.exe /c 'echo to-error 1>&2'\nGet-Content notes.md")
    test.ok(output:find("<caf\u{e9} \u{20ac}>", 1, true), output)
    test.ok(output:find("to-error", 1, true), output)
    test.ok(output:find("Laptop copy", 1, true), output)
    test.equal(code, 0)
    -- As in bash, the last command decides the exit code, and `exit` wins.
    test.equal(select(2, run("cmd.exe /c 'exit 4'")), 4)
    test.equal(select(2, run("cmd.exe /c 'exit 4'; 'fine'")), 0)
    test.equal(select(2, run("exit 3")), 3)
    local missing, missing_code = run("Get-Item C:\\no-such-file-here")
    test.not_equal(missing_code, 0)
    test.ok(missing:find("no-such-file-here", 1, true), missing)
    test.not_equal(select(2, run("if (")), 0)
    -- A script is long, and no copy of it stays on the laptop.
    local long = run("'" .. string.rep("x", 40000) .. "'.Length")
    test.ok(long:find("40000", 1, true), long)
    local scripts = context.laptop_user .. PATHSEP .. "machine" .. PATHSEP .. "commands"
    wait_until(function() return #(system.list_dir(scripts) or {}) == 0 end, "A command's script stayed on the laptop")
  end)

  test.it("ends the link when the laptop removes the Work Permission", function(context)
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    local laptop = context.client(context.relay_file)
    wait_ready(laptop)

    local _, devices = call(context.laptop_owner, "devices.list", {})
    test.equal(#devices.devices, 1)
    test.equal(devices.devices[1].work, context.main_discovery.machine)

    test.is_nil(call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = false}))
    wait_until(function() return system.get_file_info(context.relay_file) == nil end, "The link did not end")
    -- The first failure names the closed connection. The next attempt finds no Reverse Dial file.
    wait_until(function() return laptop.error == "The Machine has not dialed this PC" end,
      "The Client stayed connected: " .. tostring(laptop.state) .. " " .. tostring(laptop.error))
    _, devices = call(context.laptop_owner, "devices.list", {})
    test.equal(#devices.devices, 0)
  end)

  test.it("does not transfer a grant to a changed certificate", function(context)
    local host = context.main_discovery.machine
    test.is_nil(call(context.laptop_owner, "work.set", {machine = host, on = true}))
    local path = context.laptop_user .. PATHSEP .. "machines" .. PATHSEP .. host .. ".json"
    local file = assert(io.open(path, "rb"))
    local record = json.decode(file:read("*a")); file:close()
    record.pin = string.rep("0", 64)
    write_file(path, json.encode(record))
    test.equal((call(context.laptop_owner, "work.set", {machine = host, on = true})).code, "pin_changed")
    test.is_nil(call(context.laptop_owner, "work.set", {machine = host, on = false}))
    test.is_nil(call(context.laptop_owner, "work.set", {machine = host, on = true}))
  end)

  test.it("does not start with an unreadable device registry", function(context)
    machine_server.stop(context.main)
    local path = context.main_user .. PATHSEP .. "machine" .. PATHSEP .. "devices.json"
    test.ok(os.remove(path))
    test.ok(common.mkdirp(path))
    local discovery = machine_server.discovery_path(context.main_user)
    os.remove(discovery)
    context.main = machine_server.spawn(context.main_user, {})
    wait_until(function() return not context.main:running() or system.get_file_info(discovery) end, "Server did not settle")
    test.not_ok(context.main:running(), "Server accepted an unreadable registry")
    test.is_nil(system.get_file_info(discovery))
  end)

  test.it("gives each Client on the main PC its own connection to the laptop", function(context)
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    local first, second = context.client(context.relay_file), context.client(context.relay_file)
    wait_ready(first)
    wait_ready(second)

    -- The laptop keeps one layout wait for each Client. Two waits on one shared connection would be refused.
    local waits = {}
    for name, client in pairs({first = first, second = second}) do
      client:request("layout.get", {project = context.project, wait = true, known = 0}, nil, function(err, result)
        waits[name] = {err = err, result = result}
      end)
    end
    coroutine.yield(0.5)
    test.is_nil(waits.first, "The first wait was answered early")
    test.is_nil(waits.second, "The second wait was answered early")

    -- A Client that closes ends only its own connection.
    first:close()
    local read_err, _, bytes = call(second, "files.read", {path = context.notes})
    test.is_nil(read_err)
    test.equal(bytes, "Laptop copy\n")

    local set_err = call(context.laptop_owner, "layout.set", {project = context.project, base = 0,
      layout = {groups = {{file = "notes.md"}}, active = 1}})
    test.is_nil(set_err)
    wait_until(function() return waits.second ~= nil end, "The second wait did not end")
    test.is_nil(waits.second.err)
    test.equal(waits.second.result.revision, 1)
  end)

  test.it("reserves a revoked Machine for an owner-approved replacement", function(context)
    local host, laptop = context.main_discovery.machine, context.laptop_discovery.machine
    local record = context.laptop_user .. PATHSEP .. "machines" .. PATHSEP .. host .. ".json"
    local function work(on)
      test.is_nil(call(context.laptop_owner, "work.set", {machine = host, on = on}))
    end
    work(true)
    wait_until(function() return system.get_file_info(context.relay_file) end, "The laptop did not dial")
    local _, listed = call(context.main_owner, "devices.list", {})
    local blocked = context.main_user .. PATHSEP .. "machine" .. PATHSEP .. "devices.json.tmp" .. context.main:pid()
    test.ok(common.mkdirp(blocked))
    local denied = call(context.main_owner, "devices.revoke", {device = listed.devices[1].id})
    test.equal(denied and denied.code, "save_failed")
    test.ok(test.remove_tree(blocked))
    test.is_nil(call(context.main_owner, "devices.revoke", {device = listed.devices[1].id}))
    wait_until(function() return not system.get_file_info(context.relay_file) end, "Revocation left a route")
    work(false)
    context.main_owner:close()
    machine_server.stop(context.main)
    context.main, context.main_discovery = machine_server.start(context.main_user, {})
    context.main_owner = context.client(machine_server.discovery_path(context.main_user))
    local function pair(replace)
      local err, code = call(context.main_owner, "pairing.start", {level = "full", replace = replace})
      test.is_nil(err)
      local done, path, failure
      MachineClient.pair("127.0.0.1", context.main_discovery.port, code.code, "Laptop", function(e, p)
        done, path, failure = true, p, e
      end)
      wait_until(function() return done end, "Replacement did not pair")
      test.is_nil(failure)
      test.ok(os.remove(record))
      test.ok(os.rename(path, record))
    end
    pair(nil)
    local other = context.client(record)
    wait_ready(other)
    test.equal((call(other, "pairing.start", {level = "full", replace = laptop})).code, "forbidden")
    work(true)
    coroutine.yield(1)
    test.is_nil(system.get_file_info(context.relay_file), "A new pairing inherited the old route")
    work(false)
    pair(laptop)
    work(true)
    wait_until(function() return system.get_file_info(context.relay_file) end, "Approved replacement did not dial")
  end)

  test.it("refuses a Client that uses the link without the owner token", function(context)
    call(context.laptop_owner, "work.set", {machine = context.main_discovery.machine, on = true})
    wait_until(function() return system.get_file_info(context.relay_file) ~= nil end, "The laptop did not dial")
    local file = assert(io.open(context.relay_file, "rb"))
    local relay = json.decode(file:read("*a"))
    file:close()
    relay.token = "wrong"
    local path = context.root .. PATHSEP .. "wrong.json"
    write_file(path, json.encode(relay))
    local client = context.client(path)
    wait_until(function() return client.error == "The credentials are not valid" end,
      "The main PC accepted a wrong token: " .. tostring(client.error))
  end)

  -- A fake main PC with its own certificate. It takes the laptop's dial and tries to log in on the reversed
  -- connection.
  local function fake_main(context)
    local key, cert = assert(net.create_tls_identity())
    local fake = {identity = assert(net.tls_identity(key, cert)), id = "fa" .. string.rep("0", 30)}
    local address = assert(net.resolve_address("127.0.0.1"))
    test.equal(address:wait_until_resolved(5000), "success")
    for i = 1, 64 do
      fake.port = 49152 + (math.floor(system.get_time() * 1000) + i * 127) % 16384
      fake.listener = net.create_server(address, fake.port)
      if fake.listener then break end
    end
    test.not_nil(fake.listener, "No free port")
    context.fake = fake
    local protected = assert(machine.protect("fake device token"))
    write_file(context.laptop_user .. PATHSEP .. "machines" .. PATHSEP .. fake.id .. ".json", json.encode({
      version = 1, machine = fake.id, host = "127.0.0.1", port = fake.port, device = "fakedevice", level = "full",
      protected_token = (protected:gsub(".", function(c) return string.format("%02x", c:byte()) end)),
      pin = machine.content_version(cert)}))
    return fake
  end

  -- Takes the laptop's next dial: TLS, the laptop's `hello` and its offer. Returns the connection and the offer.
  local function take_dial(fake)
    local conn
    local deadline = system.get_time() + 30
    while not conn and system.get_time() < deadline do
      local socket = fake.listener:accept()
      if socket then conn = {socket = socket, decoder = machine.decoder()} else coroutine.yield(0.05) end
    end
    test.not_nil(conn, "The laptop did not dial")
    local first = ""
    while first == "" and system.get_time() < deadline do
      first = conn.socket:read(65536)
      if first == "" then coroutine.yield(0.01) end
    end
    test.ok(first and first:byte(1) == 0x16, "The laptop did not start TLS")
    conn.socket:start_tls(fake.identity, first)
    function conn.next()
      while system.get_time() < deadline do
        local kind, id, body = conn.decoder:next()
        if kind then return kind, id, json.decode(body) end
        local chunk = conn.socket:read(65536)
        if not chunk then return end
        if chunk == "" then coroutine.yield(0.01) else conn.decoder:feed(chunk) end
      end
    end
    function conn.send(kind, id, value) conn.socket:write(machine.frame(kind, id, json.encode(value))) end
    local kind, id, hello = conn.next()
    test.equal(kind, "request")
    test.equal(hello.method, "hello")
    test.equal(hello.params.device, "fakedevice")
    conn.send("reply", id, {result = {protocol = 1, machine = fake.id, epoch = "e", os = PLATFORM,
      features = {"reverse.offer"}, level = "full"}})
    local offer_kind, offer_id, offer = conn.next()
    test.equal(offer_kind, "request")
    test.equal(offer.method, "reverse.offer")
    conn.send("reply", offer_id, {result = {}})
    return conn, offer.params
  end

  test.it("accepts only the Work Permission on the laptop's reversed connection", function(context)
    local fake = fake_main(context)
    test.is_nil(call(context.laptop_owner, "work.set", {machine = fake.id, on = true}))

    -- Even the laptop's own owner token does not log in on a reversed connection.
    local conn = take_dial(fake)
    conn.send("request", 1, {method = "hello", params = {protocol = 1, token = context.laptop_discovery.token}})
    local _, _, refused = conn.next()
    test.equal(refused and refused.error and refused.error.code, "unauthorized")
    conn.socket:close()

    -- The laptop dials again. The offered device and token log in as a device with Full control.
    local offered
    conn, offered = take_dial(fake)
    conn.send("request", 1, {method = "hello", params = {protocol = 1, device = offered.device, token = offered.token}})
    local _, _, accepted = conn.next()
    test.equal(accepted and accepted.result and accepted.result.level, "full")
    test.equal(accepted.result.machine, context.laptop_discovery.machine)
    conn.socket:close()
  end)

  test.it("refuses a Work Permission for a Machine that this PC has not paired with", function(context)
    local err = call(context.laptop_owner, "work.set", {machine = "0123456789abcdef", on = true})
    test.equal(err and err.code, "unknown_machine")
  end)
end)
