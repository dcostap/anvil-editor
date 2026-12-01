local common = require "core.common"
local core = require "core"
local MachineClient = require "core.machine_client"
local machine_ports = require "core.machine_ports"
local net = require "net"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local test = require "core.test"

-- Seam: port forwards from this process to a real `anvil serve`. The server runs on this PC, so a program that
-- stands for the Machine's dev server listens here too.
test.describe("Machine port forwards", function()
  local TIMEOUT = 20

  local function wait_until(predicate, message)
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.005)
    end
    test.fail(message)
  end

  local function call(client, method, params)
    local done, reply
    client:request(method, params, nil, function(...) done, reply = true, table.pack(...) end)
    wait_until(function() return done end, "The Machine did not answer " .. method)
    return table.unpack(reply, 1, reply.n)
  end

  local function resolve(host)
    local address = assert(net.resolve_address(host))
    test.equal(address:wait_until_resolved(5000), "success")
    return address
  end

  -- Returns a listener on a free port of `host`, and the port.
  local function listen(host)
    local address = resolve(host)
    for i = 1, 128 do
      local port = 49152 + (math.floor(system.get_time() * 1000) + i * 131) % 16384
      local listener = not net.port_listening(port) and net.create_server(address, port)
      if listener then return listener, port end
    end
    error("No free port")
  end

  -- A free port that nothing listens on.
  local function free_port()
    local listener, port = listen("127.0.0.1")
    listener:close()
    return port
  end

  -- The program on the Machine. `serve(socket)` runs in a thread for each connection.
  local function program(context, host, serve)
    local listener, port = listen(host)
    context.listeners[#context.listeners + 1] = listener
    core.add_background_thread(function()
      while not context.done do
        local socket = listener:accept()
        if socket then
          context.sockets[#context.sockets + 1] = socket
          core.add_background_thread(function() serve(socket) end)
        end
        coroutine.yield(0.005)
      end
    end)
    return port
  end

  local function echo(socket)
    while true do
      local chunk = socket:read(65536)
      if not chunk then return socket:close() end
      if chunk ~= "" then socket:write(chunk) end
      coroutine.yield(0.002)
    end
  end

  local function connect(port)
    local socket = assert(net.open_tcp(resolve("127.0.0.1"), port))
    wait_until(function() return socket:get_status() ~= "waiting" end, "The connection did not open")
    test.equal(socket:get_status(), "success")
    return socket
  end

  -- Reads until `size` bytes arrived. Returns the bytes and true when the connection ended.
  local function receive(socket, size)
    local parts, total, ended = {}, 0, false
    wait_until(function()
      local chunk = socket:read(65536)
      if not chunk then ended = true return true end
      parts[#parts + 1], total = chunk, total + #chunk
      return size and total >= size
    end, "Missing bytes: " .. total .. " of " .. tostring(size))
    return table.concat(parts), ended
  end

  local function wait_ready(client)
    wait_until(function() return client.state == "ready" end, "The Machine did not connect")
  end

  test.before_each(function(context)
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "mp" .. math.floor(system.get_time() * 1000) % 1000000
    context.user = context.root .. PATHSEP .. "user"
    context.project = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.user))
    test.ok(common.mkdirp(context.project))
    context.server, context.discovery = machine_server.start(context.user, { context.project })
    context.client = MachineClient.new(machine_server.discovery_path(context.user))
    context.listeners, context.sockets = {}, {}
    wait_ready(context.client)
  end)

  test.after_each(function(context)
    context.done = true
    machine_ports.stop(context.client)
    context.client:close()
    if context.device then
      machine_ports.stop(context.device)
      context.device:close()
      MachineClient.forget(context.client.machine)
    end
    for _, listener in ipairs(context.listeners) do listener:close() end
    for _, socket in ipairs(context.sockets) do socket:close() end
    machine_server.stop(context.server)
    test.ok(test.remove_tree(context.root))
  end)

  test.it("finds localhost links and their ports", function()
    local function port_of(uri) local target = machine_ports.parse(uri) return target and target.port end
    test.equal(port_of("http://localhost:5173/src/main.ts?x=1#top"), 5173)
    test.equal(port_of("HTTP://LOCALHOST:3000"), 3000)
    test.equal(port_of("http://127.0.0.1:8080/"), 8080)
    test.equal(port_of("http://[::1]:4000/"), 4000)
    test.equal(port_of("http://0.0.0.0:4200"), 4200)
    test.equal(port_of("http://localhost/"), 80)
    test.equal(port_of("https://localhost"), 443)
    test.is_nil(port_of("http://example.com:5173/"))
    test.is_nil(port_of("http://user@localhost:5173/"))
    test.is_nil(port_of("http://localhost:0/"))
    test.is_nil(port_of("http://localhost:99999/"))
    test.is_nil(port_of("http://localhost:12ab/"))
    test.is_nil(port_of("mailto:me@localhost"))
  end)

  test.it("carries a connection to the Machine's port, on another local port when this PC holds the port",
      function(context)
    local port = program(context, "127.0.0.1", echo)
    local url, err = machine_ports.local_url(context.client, "http://localhost:" .. port .. "/app?a=1#b")
    test.is_nil(err)
    local forward = machine_ports.forward(context.client, port)
    test.not_equal(forward.port, port, "The forward took a port that a program of this PC holds")
    test.equal(url, "http://localhost:" .. forward.port .. "/app?a=1#b")
    test.equal(machine_ports.forward(context.client, port), forward)

    local socket = connect(forward.port)
    socket:write("hello")
    test.equal(receive(socket, 5), "hello")
    -- More bytes than one request carries, so both directions wait for the other side.
    local big = string.rep("0123456789abcdef", 3 * 65536)
    socket:write(big)
    test.ok(receive(socket, #big) == big, "The bytes changed on the way")
    socket:close()
  end)

  test.it("reaches a program that listens only on ::1", function(context)
    test.skip_if(not net.resolve_address("::1") or not pcall(listen, "::1"), "This PC has no IPv6 loopback")
    local port = program(context, "::1", echo)
    local forward = assert(machine_ports.forward(context.client, port))
    -- A bind on 127.0.0.1 succeeds, but a browser would reach this PC's program through ::1.
    test.not_equal(forward.port, port, "The forward took a port that a program of this PC holds")
    local socket = connect(forward.port)
    socket:write("six")
    test.equal(receive(socket, 3), "six")
    socket:close()
  end)

  test.it("sends the program's last bytes, then ends the browser's connection", function(context)
    local last = string.rep("x", 2 * 1024 * 1024) .. "end"
    local port = program(context, "127.0.0.1", function(socket)
      socket:write(last)
      socket:close()
    end)
    local forward = assert(machine_ports.forward(context.client, port))
    local socket = connect(forward.port)
    local bytes, ended = receive(socket)
    test.ok(ended)
    test.equal(#bytes, #last)
    test.ok(bytes == last, "The bytes changed on the way")
    socket:close()
  end)

  test.it("ends the program's connection when the browser ends it", function(context)
    local ended = false
    local port = program(context, "127.0.0.1", function(socket)
      while socket:read(65536) do coroutine.yield(0.005) end
      ended = true
      socket:close()
    end)
    local forward = assert(machine_ports.forward(context.client, port))
    local socket = connect(forward.port)
    socket:write("bye")
    wait_until(function() return #context.sockets == 1 end, "The program got no connection")
    socket:close()
    wait_until(function() return ended end, "The program's connection stayed open")
  end)

  test.it("keeps the port number when the port is free on this PC", function(context)
    local port = free_port()
    local url = machine_ports.local_url(context.client, "http://0.0.0.0:" .. port .. "/")
    test.equal(url, "http://localhost:" .. port .. "/")
    test.equal(machine_ports.forward(context.client, port).port, port)
  end)

  test.it("warns when nothing listens on the Machine's port", function(context)
    local port = program(context, "127.0.0.1", echo)
    local forward = assert(machine_ports.forward(context.client, port))
    -- The program stops before the browser connects.
    context.listeners[1]:close()
    table.remove(context.listeners, 1)
    local warnings, warn = {}, core.warn
    core.warn = function(fmt, ...) warnings[#warnings + 1] = string.format(fmt, ...) end
    local ok, err = pcall(function()
      local socket = connect(forward.port)
      local _, ended = receive(socket)
      test.ok(ended)
      socket:close()
    end)
    core.warn = warn
    test.ok(ok, err)
    test.equal(warnings[1], "Nothing listens on port " .. port .. " on the Machine")
  end)

  test.it("opens links unchanged on this PC's own Machine", function(context)
    -- This process's Machine ID becomes the server's ID.
    local path = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "id"
    local file = io.open(path, "rb")
    local old = file and file:read("*a")
    if file then file:close() end
    test.ok(common.mkdirp(common.dirname(path)))
    file = assert(io.open(path, "wb"))
    file:write(context.client.machine)
    file:close()
    local ok, url = pcall(machine_ports.local_url, context.client, "http://localhost:5173/")
    if old then
      file = assert(io.open(path, "wb"))
      file:write(old)
      file:close()
    else
      os.remove(path)
    end
    test.ok(ok, url)
    test.is_nil(url)
  end)

  test.it("refuses a device with View access", function(context)
    local _, pairing = call(context.client, "pairing.start", {level = "view"})
    local done, err, path
    MachineClient.pair("127.0.0.1", context.discovery.port, pairing.code, "Viewer", function(...)
      done, err, path = true, ...
    end)
    wait_until(function() return done end, "The pairing did not end")
    test.is_nil(err)
    context.device = MachineClient.new(path)
    wait_ready(context.device)
    local forward, message = machine_ports.forward(context.device, free_port())
    test.is_nil(forward)
    test.equal(message, "Opening the Machine's localhost links needs Full control")
    test.equal(call(context.device, "ports.open", {port = 80}).code, "forbidden")
  end)
end)
