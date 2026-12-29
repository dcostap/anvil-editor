local common = require "core.common"
local json = require "core.json"
local machine = require "machine"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local net = require "net"
local test = require "core.test"

-- Seam: `anvil serve` as a separate process, reached only through its discovery file and the Machine protocol.
test.describe("Machine server", function()
  local function write_file(path, text)
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function start_server(context)
    local discovery
    context.server, discovery = machine_server.start(context.user, { context.project })
    return discovery
  end

  local function stop_server(context)
    machine_server.stop(context.server)
    context.server = nil
  end

  -- With `pin`, the connection uses TLS and accepts only the certificate with that fingerprint, or any with "".
  local function connect(server, host, pin)
    local address = assert(net.resolve_address(host or "127.0.0.1"))
    test.equal(address:wait_until_resolved(5000), "success")
    local socket = assert(net.open_tcp(address, server.port, pin ~= nil, pin))
    test.equal(socket:wait_until_connected(5000), "success")
    return {socket = socket, decoder = machine.decoder(), next_id = 1}
  end

  -- Returns the reply's JSON and bytes, or nil when the server closes the connection.
  local function call(client, method, params, payload)
    local id = client.next_id
    client.next_id = id + 1
    test.ok(client.socket:write(machine.frame("request", id, json.encode({method = method, params = params}), payload)))
    local deadline = system.get_time() + 10
    while system.get_time() < deadline do
      local kind, reply_id, body, bytes = client.decoder:next()
      if kind then
        test.equal(kind, "reply")
        test.equal(reply_id, id)
        return json.decode(body), bytes
      end
      local chunk = client.socket:read(65536)
      if not chunk then return nil end
      if chunk == "" then coroutine.yield(0.01) else client.decoder:feed(chunk) end
    end
    error("The Machine server did not reply to " .. method)
  end

  -- Sends requests without a wait for replies, and gives their IDs.
  local function send(client, requests)
    local frames, ids = {}, {}
    for i, request in ipairs(requests) do
      ids[i] = client.next_id
      frames[i] = machine.frame("request", client.next_id, json.encode({method = request[1], params = request[2]}))
      client.next_id = client.next_id + 1
    end
    test.ok(client.socket:write(table.concat(frames)))
    return ids
  end

  -- Reads replies until each ID has one, or the time ends. Gives the replies by ID.
  local function replies(client, ids, seconds)
    local got, missing, order = {}, #ids, {}
    local deadline = system.get_time() + seconds
    while missing > 0 and system.get_time() < deadline do
      local kind, reply_id, body = client.decoder:next()
      if kind then
        if not got[reply_id] then missing = missing - 1 end
        got[reply_id] = json.decode(body)
        order[#order + 1] = reply_id
      else
        local chunk = client.socket:read(1024 * 1024)
        if not chunk then break end
        if chunk == "" then coroutine.yield(0.01) else client.decoder:feed(chunk) end
      end
    end
    return got, missing, order
  end

  test.before_each(function(context)
    context.root = USERDIR .. PATHSEP .. "machine-serve-" .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000)
    context.user = context.root .. PATHSEP .. "user"
    context.project = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.user))
    test.ok(common.mkdirp(context.project))
    write_file(context.project .. PATHSEP .. "notes.md", "# Notes\n")
    write_file(context.root .. PATHSEP .. "secret.txt", "secret\n")
    context.discovery = start_server(context)
  end)

  test.after_each(function(context)
    stop_server(context)
    machine_server.stop(context.restore_anvil)
    machine_server.stop(context.waiting)
    if context.project_link then test.ok(system.rmdir(context.project_link)) end
    test.ok(test.remove_tree(context.root))
  end)

  test.it("serves the extra search root from the Machine's saved Workspace", function(context)
    local extra = context.root .. PATHSEP .. "library"
    test.ok(common.mkdirp(extra))
    write_file(extra .. PATHSEP .. "core.odin", "package core")
    local slots = context.user .. PATHSEP .. "storage" .. PATHSEP .. "ws"
    test.ok(common.mkdirp(slots))
    write_file(slots .. PATHSEP .. "project-1", "return " .. common.serialize({path = context.project,
      project_paths = {entries = {{path = "../library", role = "external", label = "odin"}}}}))
    local client = connect(context.discovery)
    call(client, "hello", {protocol = 1, token = context.discovery.token})
    local reply = call(client, "projects.paths", {project = context.project})
    test.ok(reply.result)
    test.ok(common.path_equals(reply.result.entries[1].path, extra))
    test.equal(reply.result.entries[1].label, "odin")
    local list, names = call(client, "files.list", {root = extra})
    test.equal(list.result.files, 1)
    test.equal(names, "core.odin")
    local _, text = call(client, "files.read", {path = extra .. PATHSEP .. "core.odin"})
    test.equal(text, "package core")
    test.equal(call(client, "files.read", {path = context.root .. PATHSEP .. "secret.txt"}).error.code, "outside_project")
    test.ok(os.remove(slots .. PATHSEP .. "project-1"))
    test.equal(call(client, "files.read", {path = extra .. PATHSEP .. "core.odin"}).error.code, "outside_project")
    client.socket:close()
  end)

  test.it("offers only installed audio methods and refuses an empty recording", function(context)
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, token = context.discovery.token})
    local features = {}
    for _, name in ipairs(hello.result.features) do features[name] = true end
    for _, name in ipairs({"audio.attach", "audio.transcribe"}) do
      test.equal(call(client, name, {}).error.code, features[name] and "invalid_request" or "unknown_method")
    end
    test.equal(features["audio.cancel"], features["audio.transcribe"])
    test.ok(not features["audio.speak"])
    client.socket:close()
  end)

  test.it("converts Opus and older AAC recordings to MP3 without losing their names", function(context)
    local ffmpeg = os.getenv("ANVIL_TEST_FFMPEG")
    test.skip_if(not ffmpeg, "Set ANVIL_TEST_FFMPEG to the FFmpeg executable")
    local extension = context.root .. PATHSEP .. "extensions" .. PATHSEP .. "audio-input"
    test.ok(common.mkdirp(extension))
    write_file(extension .. "/index.ts", "")
    stop_server(context)
    context.server, context.discovery = machine_server.start(context.user, {context.project},
      {PI_CODING_AGENT_DIR = context.root, TEMP = context.root, PATH = common.dirname(ffmpeg)})
    local client = connect(context.discovery)
    call(client, "hello", {protocol = 1, token = context.discovery.token})
    for _, format in ipairs({{"ogg", "libopus"}, {"m4a", "aac"}}) do
      local name = "voice-123." .. format[1]
      local path = context.root .. PATHSEP .. name
      local proc = assert(process.start({ffmpeg, "-v", "error", "-f", "lavfi", "-i", "sine=duration=0.25", "-c:a", format[2], path}))
      test.equal(proc:wait(30000, 0.01), 0)
      local file = assert(io.open(path, "rb"))
      local bytes = file:read("*a")
      file:close()
      local reply = call(client, "audio.attach", {name = name}, bytes)
      test.ok(reply.result, reply.error and reply.error.code)
      test.equal(common.basename(reply.result.path), "voice-123.mp3")
      test.ok(system.get_file_info(reply.result.path).size > 0)
    end
    client.socket:close()
  end)

  test.it("offers speech with a private key even without Pi and refuses empty or oversized text", function(context)
    test.skip_if(PLATFORM ~= "Windows", "The speech credential uses Windows DPAPI")
    stop_server(context)
    local key = machine.protect(("test-key"):gsub(".", function(c) return c .. "\0" end))
    write_file(context.user .. "/machine/gemini-tts.key", (key:gsub(".", function(c) return string.format("%02x", c:byte()) end)))
    -- Stand-ins for optional programs. Invalid requests must never launch either one.
    write_file(context.root .. "/node.exe", "")
    write_file(context.root .. "/ffmpeg.exe", "")
    context.server, context.discovery = machine_server.start(context.user, {context.project}, {PI_CODING_AGENT_DIR = context.root, PATH = context.root})
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, token = context.discovery.token})
    local features = {}
    for _, name in ipairs(hello.result.features) do features[name] = true end
    test.ok(features["audio.speak"] and features["audio.cancel"] and not features["audio.input"])
    for _, text in ipairs({"", "  ", string.rep("a", 65537)}) do
      test.equal(call(client, "audio.speak", {}, text).error.code, "invalid_request")
    end
    client.socket:close()
  end)

  test.it("offers Pi audio input independently of the Machine's encoder", function(context)
    local agent = context.root .. PATHSEP .. "agent"
    local extension = agent .. PATHSEP .. "extensions" .. PATHSEP .. "audio-input"
    test.ok(common.mkdirp(extension))
    local function features()
      stop_server(context)
      context.server, context.discovery = machine_server.start(context.user, {context.project}, {PI_CODING_AGENT_DIR = agent, PATH = agent})
      local client = connect(context.discovery)
      local hello = call(client, "hello", {protocol = 1, token = context.discovery.token})
      local listed = {}
      for _, name in ipairs(hello.result.features) do listed[name] = true end
      client.socket:close()
      return listed
    end
    test.ok(not features()["audio.input"])
    write_file(extension .. PATHSEP .. "index.ts", "")
    local listed = features()
    test.ok(listed["audio.input"])
    test.ok(not listed["audio.attach"] and not listed["audio.transcribe"])
  end)

  test.it("reads a Project file after hello with the server's token", function(context)
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, token = context.discovery.token})
    test.equal(hello.result.protocol, 1)
    local listed = false
    for _, feature in ipairs(hello.result.features) do listed = listed or feature == "files.read" end
    test.ok(listed)

    local path = context.project .. PATHSEP .. "notes.md"
    local reply, bytes = call(client, "files.read", {path = path})
    test.equal(bytes, "# Notes\n")
    test.equal(reply.result.size, #"# Notes\n")
    local first = reply.result.version
    reply, bytes = call(client, "files.read", {path = path, known_version = first})
    test.equal(reply.result.version, first)
    test.equal(bytes, "")

    write_file(path, "# Notes\nChanged on the Machine.\n")
    reply, bytes = call(client, "files.read", {path = path, known_version = first})
    test.equal(bytes, "# Notes\nChanged on the Machine.\n")
    test.not_equal(reply.result.version, first)
    client.socket:close()
  end)

  test.it("shares the host layout without accepting stale writes", function(context)
    local host, laptop = connect(context.discovery), connect(context.discovery)
    for _, client in ipairs {host, laptop} do
      test.ok(call(client, "hello", {protocol = 1, token = context.discovery.token}).result)
    end
    local request = {project = context.project, base = 0, layout = {groups = {{file = "notes.md"}}, active = 1}}
    test.ok(call(host, "layout.set", request).result, "Host could not publish layout")
    local reply = call(laptop, "layout.get", {project = context.project}).result
    test.equal(reply.layout.groups[1].file, "notes.md")
    test.ok(reply.layout.groups[1].pane,"The Machine did not give the legacy layout an authoritative Pane ID")
    test.equal(call(laptop,"layout.set",{base=reply.revision,project=context.project,
      layout={groups={{file=".." .. PATHSEP .. "secret.txt"}},active=1}}).error.code,"invalid_layout")
    test.equal(call(laptop, "layout.set", request).error.code, "conflict")
    request.base, request.layout = reply.revision, {groups = {}, active = 0}
    test.ok(call(laptop, "layout.set", request).result)
    test.equal(#call(host, "layout.get", {project = context.project}).result.layout.groups, 0)
    laptop.socket:close()
    laptop = connect(context.discovery)
    test.ok(call(laptop, "hello", {protocol = 1, token = context.discovery.token}).result)
    test.equal(call(laptop,"layout.get",{project=context.project}).result.revision, 2)
    test.equal(call(laptop,"layout.set",request).error.code,"conflict")
    local legacy = {project=context.project,base=2,layout={groups={{file="notes.md"}},active=1}}
    test.ok(call(host,"layout.set",legacy).result)
    local assigned = call(laptop,"layout.get",{project=context.project}).result.layout.groups[1].pane
    legacy.base = 3
    test.ok(call(host,"layout.set",legacy).result)
    test.equal(call(laptop,"layout.get",{project=context.project}).result.layout.groups[1].pane,assigned)
    -- A split that the user resized has a ratio with many digits.
    local split = {axis="x", ratio=1/3, a={file="notes.md"}, b={file="notes.md"}}
    test.ok(call(host,"layout.set",{project=context.project,base=4,layout={groups={split},active=1}}).result,
      "The Machine refused a resized split")
    local ratio = call(laptop,"layout.get",{project=context.project}).result.layout.groups[1].ratio
    test.ok(type(ratio) == "number" and math.abs(ratio - 1/3) < 1e-9, "The split ratio changed")
    host.socket:close(); laptop.socket:close()
  end)

  test.it("refuses a client without the server's token", function(context)
    local client = connect(context.discovery)
    local reply = call(client, "files.read", {path = context.project .. PATHSEP .. "notes.md"})
    test.equal(reply.error.code, "unauthorized")
    test.is_nil(call(client, "hello", {protocol = 1, token = context.discovery.token}))
    client.socket:close()

    client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, token = string.rep("0", 64)}).error.code, "unauthorized")
    test.is_nil(call(client, "hello", {protocol = 1, token = context.discovery.token}))
    client.socket:close()

    -- Incomplete JSON gets no reply, and the server goes on with other clients.
    client = connect(context.discovery)
    test.ok(client.socket:write(machine.frame("request", 1, "[")))
    coroutine.yield(1)
    local other = connect(context.discovery)
    test.equal(call(other, "hello", {protocol = 1, token = context.discovery.token}).result.protocol, 1)
    other.socket:close()
    client.socket:close()
  end)

  test.it("refuses a client with another protocol version", function(context)
    local client = connect(context.discovery)
    local reply = call(client, "hello", {protocol = 999, token = context.discovery.token})
    test.equal(reply.error.code, "protocol")
    test.equal(reply.error.protocol, 1)
    client.socket:close()
  end)

  test.it("reads no file outside its Projects", function(context)
    local client = connect(context.discovery)
    call(client, "hello", {protocol = 1, token = context.discovery.token})
    for _, path in ipairs {
      context.root .. PATHSEP .. "secret.txt",
      context.project .. PATHSEP .. ".." .. PATHSEP .. "secret.txt",
      context.project .. "-other" .. PATHSEP .. "notes.md",
    } do
      local reply, bytes = call(client, "files.read", {path = path})
      test.equal(reply.error.code, "outside_project", path)
      test.equal(bytes, "")
    end
    test.equal(call(client, "files.read", {path = "notes.md"}).error.code, "invalid_path")
    test.equal(call(client, "files.read", {path = context.project .. PATHSEP .. "missing.md"}).error.code, "not_found")
    test.equal(call(client, "files.read", {path = context.project}).error.code, "not_a_file")
    client.socket:close()
  end)

  test.it("keeps its Machine ID across restarts and starts a new epoch", function(context)
    local client = connect(context.discovery)
    local first = call(client, "hello", {protocol = 1, token = context.discovery.token}).result
    client.socket:close()
    stop_server(context)

    context.discovery = start_server(context)
    client = connect(context.discovery)
    local second = call(client, "hello", {protocol = 1, token = context.discovery.token}).result
    client.socket:close()
    test.ok(type(first.machine) == "string" and #first.machine > 0)
    test.equal(second.machine, first.machine)
    test.not_equal(second.epoch, first.epoch)
  end)

  local function owner(context)
    local client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, token = context.discovery.token}).result.level, "full")
    return client
  end

  -- Returns the new device's credentials, from a connection that stays open.
  local function pair(context, level, name)
    local code = call(owner(context), "pairing.start", {level = level}).result.code
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, pair = code, name = name or "Laptop"}).result
    test.equal(hello.level, level)
    return hello.device, client, code
  end

  test.it("transfers binary chunks without replacing a destination", function(context)
    local c = owner(context)
    local dest = context.project .. PATHSEP .. "copy.bin"
    local function step(op, offset, bytes)
      return call(c, "files.transfer", {op = op, path = dest, offset = offset}, bytes)
    end
    local bytes = "\000\255\128test"
    test.not_nil(step("send").result)
    test.equal(step("chunk", 0, bytes).result.hash, machine.content_version(bytes))
    test.is_nil(system.get_file_info(dest))
    test.not_nil(step("finish", #bytes).result)
    test.not_nil(step("send").error)
    test.equal(step("receive").result.size, #bytes)
    local reply, got = step("chunk", 0)
    test.equal(reply.result.hash, machine.content_version(bytes))
    test.equal(got, bytes)
    test.not_nil(step("finish", #bytes).result)
    c.socket:close()
  end)

  test.it("pairs a device with a one-time code, and the device logs in with its own token", function(context)
    local device, client, code = pair(context, "full")
    local path = context.project .. PATHSEP .. "notes.md"
    local _, bytes = call(client, "files.read", {path = path})
    test.equal(bytes, "# Notes\n")
    client.socket:close()

    client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, pair = code, name = "Again"}).error.code, "pairing_ended")
    client.socket:close()
    client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, device = device.id, token = string.rep("0", 64)}).error.code,
      "unauthorized")
    client.socket:close()

    -- A device name is text, also when it looks like the JSON encoder's raw-number marker.
    pair(context, "view", json.number_flag .. "]")
    stop_server(context)
    context.discovery = start_server(context)
    local names = {}
    for _, listed in ipairs(call(owner(context), "devices.list", {}).result.devices) do names[#names + 1] = listed.name end
    test.same(names, {"Laptop", json.number_flag .. "]"})
    client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, device = device.id, token = device.token}).result.level, "full")
    _, bytes = call(client, "files.read", {path = path})
    test.equal(bytes, "# Notes\n")
    client.socket:close()
  end)

  -- A phone's image arrives in many socket reads. The paste folder gets each byte of it.
  test.it("keeps every byte of a large file that a Client puts in the paste folder", function(context)
    local client = owner(context)
    local parts = {}
    for i = 1, 600 * 1024 do parts[i] = string.char((i * 131 + math.floor(i / 977)) % 256) end
    local data = table.concat(parts)
    local id = client.next_id
    client.next_id = id + 1
    test.ok(client.socket:write(machine.frame("request", id, json.encode({method = "files.put_temp", params = {name = "shot.png"}}), data)))
    local reply
    local deadline = system.get_time() + 10
    while not reply and system.get_time() < deadline do
      local kind, _, body = client.decoder:next()
      if kind then reply = json.decode(body) else
        local chunk = client.socket:read(65536)
        if chunk and chunk ~= "" then client.decoder:feed(chunk) else coroutine.yield(0.01) end
      end
    end
    test.ok(reply and reply.result, "The Machine server must answer the upload")
    local file = assert(io.open(reply.result.path, "rb"))
    local written = file:read("*a")
    file:close()
    test.equal(#written, #data)
    test.ok(written == data, "The paste folder must keep the file unchanged")
    os.remove(reply.result.path)
  end)

  test.it("lets a View device read but not write or pair", function(context)
    local _, client = pair(context, "view")
    local path = context.project .. PATHSEP .. "notes.md"
    local reply = call(client, "files.read", {path = path})
    test.equal(call(client, "files.write", {path = path, base = reply.result.version}).error.code, "forbidden")
    test.equal(call(client, "files.delete", {paths = {path}}).error.code, "forbidden")
    test.equal(call(client, "audio.transcribe", {}, "audio").error.code, "forbidden")
    test.equal(call(client, "audio.speak", {}, "hello").error.code, "forbidden")
    test.equal(call(client, "audio.cancel", {}).error.code, "forbidden")
    test.equal(call(client, "audio.attach", {}, "audio").error.code, "forbidden")
    test.equal(call(client,"layout.set",{project=context.project,base=0,layout={groups={},active=0}}).error.code,"forbidden")
    test.equal(call(client, "pairing.start", {level = "view"}).error.code, "forbidden")
    client.socket:close()
    local file = io.open(path, "rb")
    test.equal(file:read("*a"), "# Notes\n")
    file:close()
  end)

  -- Links and waiting lists belong to the identity of their connection, so it never changes.
  test.it("ends a connection that logs in a second time", function(context)
    local _, client = pair(context, "view")
    test.not_nil(call(client, "hello", {protocol = 1, token = context.discovery.token}).error)
    test.is_nil(call(client, "ping", {}), "The connection stayed open")
    client.socket:close()
  end)

  test.it("changes a paired phone's grant without adding a device", function(context)
    local device, first = pair(context, "full", "Phone")
    local local_owner = owner(context)
    local code = call(local_owner, "pairing.start", {level = "view"}).result.code
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, pair = code, device = device.id, token = device.token, name = "Phone"}).result
    test.equal(hello.level, "view")
    test.equal(hello.device.id, device.id)
    test.equal(hello.device.token, device.token)
    test.equal(#call(local_owner, "devices.list", {}).result.devices, 1)
    test.is_nil(call(first, "devices.list", {}))
    test.equal(call(client, "devices.list", {}).error.code, "forbidden")
    local other = pair(context, "full", "Phone")
    test.not_equal(other.id, device.id)
    test.equal(#call(local_owner, "devices.list", {}).result.devices, 2)
    first.socket:close(); client.socket:close(); local_owner.socket:close()
  end)

  test.it("ends a pairing code after five wrong attempts", function(context)
    local code = call(owner(context), "pairing.start", {level = "full"}).result.code
    local wrong = code == "000000" and "111111" or "000000"
    for _ = 1, 5 do
      local client = connect(context.discovery)
      test.equal(call(client, "hello", {protocol = 1, pair = wrong, name = "Guess"}).error.code, "unauthorized")
      client.socket:close()
    end
    local client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, pair = code, name = "Laptop"}).error.code, "pairing_ended")
    client.socket:close()
  end)

  test.it("closes the connections of a revoked device at once", function(context)
    local device, client = pair(context, "full")
    local admin = owner(context)
    local listed = call(admin, "devices.list", {}).result.devices
    test.equal(#listed, 1)
    test.equal(listed[1].name, "Laptop")
    test.is_nil(listed[1].token)
    test.ok(call(admin, "devices.revoke", {device = device.id}).result)
    test.is_nil(call(client, "files.read", {path = context.project .. PATHSEP .. "notes.md"}))
    test.equal(#call(admin, "devices.list", {}).result.devices, 0)

    client = connect(context.discovery)
    test.equal(call(client, "hello", {protocol = 1, device = device.id, token = device.token}).error.code,
      "unauthorized")
    client.socket:close()
  end)

  -- Runs `anvil machine ...` for this test's user folder. Returns its exit code and output.
  local function machine_command(context, ...)
    local proc = assert(process.start({ EXEFILE, "machine", ... }, {
      stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_PIPE,
      env = { ANVIL_USERDIR = context.user },
    }))
    local code = proc:wait(30000, 0.01)
    return code, (proc:read_stdout(65536) or "") .. (proc:read_stderr(65536) or "")
  end

  test.it("makes pairing codes and revokes devices from the command line", function(context)
    local code, output = machine_command(context, "code", "view")
    test.equal(code, 0, output)
    local pairing = output:match("Pairing code: (%d+)")
    test.ok(pairing, output)
    local client = connect(context.discovery)
    local hello = call(client, "hello", {protocol = 1, pair = pairing, name = "Phone"}).result
    test.equal(hello.level, "view")

    code, output = machine_command(context, "devices")
    test.equal(code, 0, output)
    test.ok(output:find(hello.device.id, 1, true) and output:find("Phone", 1, true), output)
    test.equal(machine_command(context, "revoke", hello.device.id), 0)
    test.is_nil(call(client, "files.read", {path = context.project .. PATHSEP .. "notes.md"}))
    test.equal(machine_command(context, "revoke", hello.device.id), 1)
  end)

  test.it("listens on the port that --port names", function(context)
    stop_server(context)
    -- Windows reserves whole port ranges, so the test uses a port that it can open.
    local address = assert(net.resolve_address("127.0.0.1"))
    test.equal(address:wait_until_resolved(5000), "success")
    local start, port = tonumber(net.random_token():sub(1, 4), 16)
    for i = 1, 128 do
      local candidate = 49152 + (start + i * 127) % 16384
      local probe = net.create_server(address, candidate)
      if probe then
        probe:close()
        port = candidate
        break
      end
    end
    test.ok(port, "No free port")
    context.server, context.discovery = machine_server.start(context.user, { "--port", tostring(port), context.project })
    test.equal(context.discovery.port, port)
    owner(context).socket:close()
  end)

  test.it("shares on the local network only through TLS, and keeps the choice across restarts", function(context)
    stop_server(context)
    -- The test listens on another loopback address, so it opens no port to the network.
    local args = {"--test-lan-address", "127.0.0.2", context.project}
    context.server, context.discovery = machine_server.start(context.user, args)
    local admin = owner(context)
    test.equal(call(admin, "sharing.get", {}).result.lan, false)
    test.equal(call(admin, "sharing.set", {lan = true}).result.lan, true)
    admin.socket:close()

    local plain = connect(context.discovery, "127.0.0.2")
    test.is_nil(call(plain, "hello", {protocol = 1, token = context.discovery.token}))
    plain.socket:close()
    local secure = connect(context.discovery, "127.0.0.2", "")
    test.equal(call(secure, "hello", {protocol = 1, token = context.discovery.token}).result.level, "full")
    local pin = secure.socket:get_peer_fingerprint()
    test.ok(type(pin) == "string" and #pin == 64 and pin:match("^%x+$"), tostring(pin))
    -- A TLS record holds 16 KiB, so a larger reply spans many records.
    local large = string.rep("0123456789abcdef", 64 * 1024)
    write_file(context.project .. PATHSEP .. "large.txt", large)
    local _, bytes = call(secure, "files.read", {path = context.project .. PATHSEP .. "large.txt"})
    test.ok(bytes == large, "The large file changed on the way")
    secure.socket:close()

    -- The server keeps its certificate, so a pinned Client connects after a restart.
    stop_server(context)
    context.server, context.discovery = machine_server.start(context.user, args)
    secure = connect(context.discovery, "127.0.0.2", pin)
    test.equal(call(secure, "hello", {protocol = 1, token = context.discovery.token}).result.level, "full")
    secure.socket:close()
    local address = assert(net.resolve_address("127.0.0.2"))
    test.equal(address:wait_until_resolved(5000), "success")
    local wrong = assert(net.open_tcp(address, context.discovery.port, true, string.rep("0", 64)))
    local status, err = wrong:wait_until_connected(5000)
    test.equal(status, "failure")
    test.ok(tostring(err):find("certificate", 1, true), tostring(err))
    wrong:close()

    local code, output = machine_command(context, "lan", "off")
    test.equal(code, 0, output)
    test.equal(call(owner(context), "sharing.get", {}).result.lan, false)
    local closed = net.open_tcp(address, context.discovery.port)
    test.not_equal(closed and closed:wait_until_connected(5000), "success")
    if closed then closed:close() end
  end)

  local function sorted(list)
    table.sort(list)
    return list
  end

  test.it("lists a Project's files and folders with its ignore rules, and reports changes", function(context)
    local function path(...) return table.concat({context.project, ...}, PATHSEP) end
    test.ok(common.mkdirp(path("sub")))
    test.ok(common.mkdirp(path("empty")))
    test.ok(common.mkdirp(path("build")))
    write_file(path("sub", "a.txt"), "a\n")
    write_file(path("build", "out.txt"), "out\n")
    write_file(path(".ignore"), "build/\n")
    local client = owner(context)

    local reply, bytes = call(client, "files.list", {root = context.project})
    local names = {}
    for name in (bytes .. "\0"):gmatch("(.-)%z") do names[#names + 1] = name end
    local found_files = {table.unpack(names, 1, reply.result.files)}
    local found_folders = {table.unpack(names, reply.result.files + 1)}
    test.same(sorted(found_files), {"notes.md", "sub" .. PATHSEP .. "a.txt"})
    -- As in a local Project, an ignored folder shows, but its files do not.
    test.same(sorted(found_folders), {"build", "empty", "sub"})
    test.equal(call(client, "files.list", {root = path("sub")}).error.code, "not_a_project")

    write_file(path("sub", "new.md"), "new\n")
    -- The watcher can report the folder in one batch and the file in the next.
    local since, listed, seen = reply.result.changes, false, {}
    local deadline = system.get_time() + 20
    while not listed and system.get_time() < deadline do
      local changed = call(client, "files.changes", {root = context.project, since = since}).result
      test.ok(changed.sequence > since)
      since = changed.sequence
      for _, name in ipairs(changed.paths) do
        seen[#seen + 1] = name
        listed = listed or name == "sub" .. PATHSEP .. "new.md"
      end
    end
    test.ok(listed, table.concat(seen, ", "))
  end)

  test.it("answers other requests while moving files to the Recycle Bin", function(context)
    test.skip_if(PLATFORM ~= "Windows", "The Recycle Bin is Windows-only")
    local folder = context.project .. PATHSEP .. "trash"
    test.ok(common.mkdirp(folder))
    write_file(folder .. PATHSEP .. "résumé.txt", "private test file")
    local client = owner(context)
    local ids = send(client, {
      { "files.delete", { paths = { folder }, trash = true } },
      { "projects.list", {} },
    })
    local got, missing, order = replies(client, ids, 30)
    test.equal(missing, 0, "Both requests must finish")
    test.equal(order[1], ids[2], "Project listing must not wait for Recycle Bin work")
    test.is_nil(got[ids[1]].error)
    test.is_nil(got[ids[2]].error)
    test.is_nil(system.get_file_info(folder))
    test.not_nil(system.get_file_info(context.project))
  end)

  test.it("makes, moves, copies and deletes files in its Projects only", function(context)
    local function path(...) return table.concat({context.project, ...}, PATHSEP) end
    local client = owner(context)
    test.same(call(client, "files.mkdir", {path = path("a", "b")}).result, {})
    test.same(call(client, "files.move", {from = path("notes.md"), to = path("a", "b", "moved.md")}).result, {})
    test.same(call(client, "files.copy", {from = path("a"), to = path("copy")}).result, {})
    local file = assert(io.open(path("copy", "b", "moved.md"), "rb"))
    test.equal(file:read("*a"), "# Notes\n")
    file:close()
    test.equal(call(client, "files.copy", {from = path("a"), to = path("copy")}).error.code, "change_failed")
    test.equal(call(client, "files.copy", {from = path("a"), to = path("a", "b", "c")}).error.code, "change_failed")
    test.same(call(client, "files.delete", {paths = {path("a"), path("missing.md")}}).result, {})
    test.is_nil(system.get_file_info(path("a")))
    test.equal(call(client, "files.delete", {paths = {context.project}}).error.code, "project_root")
    test.equal(call(client, "files.move", {from = path("copy"), to = context.root .. PATHSEP .. "out"}).error.code,
      "outside_project")
    test.ok(system.get_file_info(path("copy", "b", "moved.md")))

    -- A change cannot take another Project with its parent folder.
    test.ok(common.mkdirp(path("group", "inner")))
    stop_server(context)
    context.server, context.discovery = machine_server.start(context.user, { context.project, path("group", "inner") })
    client = owner(context)
    test.equal(call(client, "files.delete", {paths = {path("group")}}).error.code, "project_root")
    test.equal(call(client, "files.move", {from = path("group"), to = path("moved")}).error.code, "project_root")
    test.ok(system.get_file_info(path("group", "inner")))
  end)

  test.it("stats many paths and lists a folder in one request each", function(context)
    test.ok(common.mkdirp(context.project .. PATHSEP .. "sub"))
    local client = owner(context)
    local notes = context.project .. PATHSEP .. "notes.md"
    local reply, bytes = call(client, "files.stat",
      {paths = {notes, context.project .. PATHSEP .. "missing.md", context.project .. PATHSEP .. "sub"}})
    test.equal(reply.result.count, 3)
    local stats = json.decode(bytes)
    test.equal(stats[1].type, "file")
    test.equal(stats[1].size, #"# Notes\n")
    test.equal(stats[2], false)
    test.equal(stats[3].type, "dir")
    test.equal(call(client, "files.stat", {paths = {notes, context.root .. PATHSEP .. "secret.txt"}}).error.code,
      "outside_project")

    local entries
    reply, bytes = call(client, "files.list_dir", {path = context.project})
    entries = json.decode(bytes)
    local kinds = {}
    for _, entry in ipairs(entries) do kinds[entry.name] = entry.type end
    test.same(kinds, {["notes.md"] = "file", sub = "dir"})
    -- An empty folder is an empty list, not an empty object.
    local empty = context.project .. PATHSEP .. "empty"
    test.ok(system.mkdir(empty))
    reply, bytes = call(client, "files.list_dir", {path = empty})
    test.equal(bytes, "[]")
    test.ok(system.rmdir(empty))
    test.equal(call(client, "files.list_dir", {path = context.root}).error.code, "outside_project")
  end)

  test.it("reads a part of a file, so a Client can stream a large file", function(context)
    local video = context.project .. PATHSEP .. "clip.mp4"
    write_file(video, "0123456789")
    local client = owner(context)
    local reply, bytes = call(client, "files.read", {path = video, offset = 3, length = 4})
    test.equal(bytes, "3456")
    test.equal(reply.result.size, 10)
    reply, bytes = call(client, "files.read", {path = video, offset = 8, length = 4})
    test.equal(bytes, "89")
    reply, bytes = call(client, "files.read", {path = video, offset = 12, length = 4})
    test.equal(bytes, "")
    test.equal(reply.result.size, 10)
    test.equal(call(client, "files.read", {path = video, offset = 0, length = 0}).error.code, "invalid_request")
    test.equal(call(client, "files.read", {path = video, offset = -1, length = 4}).error.code, "invalid_request")
    test.equal(call(client, "files.read", {path = context.root .. PATHSEP .. "secret.txt", offset = 0, length = 4}).error.code,
      "outside_project")
  end)

  test.it("finds the Project paths that a text names, as the desktop finds them in Terminal text", function(context)
    test.ok(common.mkdirp(context.project .. PATHSEP .. "sub"))
    write_file(context.project .. PATHSEP .. "sub" .. PATHSEP .. "clip.mp4", "video")
    local client = owner(context)
    local notes = context.project .. PATHSEP .. "notes.md"
    local secret = context.root .. PATHSEP .. "secret.txt"
    local text = "I made `" .. notes .. "` and sub/clip.mp4.\n"
      .. "See notes.md:3, the sub folder, missing.txt, " .. secret .. " and https://example.com/notes.md"
    local reply, bytes = call(client, "files.locate", {root = context.project, text = text})
    local found = {}
    for _, link in ipairs(json.decode(bytes)) do found[link.text] = link end
    test.equal(reply.result.count, 4)
    test.equal(found[notes].path, common.normalize_path(notes))
    test.equal(found[notes].type, "file")
    test.equal(found["sub/clip.mp4"].path, common.normalize_path(context.project .. PATHSEP .. "sub" .. PATHSEP .. "clip.mp4"))
    test.equal(found["sub/clip.mp4"].size, #"video")
    test.equal(found["notes.md:3"].path, common.normalize_path(notes))
    test.equal(found["notes.md:3"].line, 3)
    test.equal(found.sub.type, "dir")
    -- The Companion sends the target of a Markdown link as a quoted line, because its name can hold spaces.
    local spaced = context.project .. PATHSEP .. "day rain.jpg"
    write_file(spaced, "image")
    reply, bytes = call(client, "files.locate", {root = context.project, text = '"' .. spaced .. '"\n[Rain](day%20rain.jpg)'})
    local linked = json.decode(bytes)
    test.equal(#linked, 1)
    test.equal(linked[1].text, spaced)
    test.equal(linked[1].path, common.normalize_path(spaced))
    test.equal(call(client, "files.locate", {root = context.root, text = text}).error.code, "not_a_project")
    reply, bytes = call(client, "files.locate", {root = context.project, text = "nothing here"})
    test.equal(bytes, "[]")
  end)

  test.it("links and reads a file outside the Projects for Full control only", function(context)
    local secret = context.root .. PATHSEP .. "secret.txt"
    local private = context.user .. PATHSEP .. "machine" .. PATHSEP .. "server.json"
    local folder = context.root .. PATHSEP .. "worktree"
    test.ok(common.mkdirp(folder))
    local text = "`" .. secret .. "`\n" .. private .. "\n" .. folder .. "\nnotes.md"
    local function links(client, outside)
      local _, bytes = call(client, "files.locate", {root = context.project, text = text, outside = outside})
      local found = {}
      for _, link in ipairs(json.decode(bytes)) do found[link.text] = link end
      return found
    end
    local client = owner(context)
    local found = links(client, true)
    test.equal(found[secret].path, common.normalize_path(secret))
    test.equal(found[secret].outside, true)
    test.equal(found["notes.md"].outside, nil)
    test.equal(found[private], nil)
    test.equal(found[folder], nil)
    local _, bytes = call(client, "files.read", {path = secret, outside = true})
    test.equal(bytes, "secret\n")
    _, bytes = call(client, "files.read", {path = secret, outside = true, offset = 2, length = 3})
    test.equal(bytes, "cre")
    test.equal(call(client, "files.read", {path = private, outside = true}).error.code, "private")
    test.equal(call(client, "files.write", {path = context.root .. PATHSEP .. "new.txt", outside = true}, "x").error.code,
      "outside_project")
    -- A Client that does not ask, such as the desktop, keeps to the Projects.
    test.equal(links(client)[secret], nil)
    local _, viewer = pair(context, "view")
    found = links(viewer, true)
    test.equal(found[secret], nil)
    test.ok(found["notes.md"])
    test.equal(call(viewer, "files.read", {path = secret, outside = true}).error.code, "outside_project")
  end)

  test.it("searches a Project's text with ripgrep, and refuses other options and paths outside its Projects", function(context)
    test.ok(common.mkdirp(context.project .. PATHSEP .. "sub"))
    write_file(context.project .. PATHSEP .. "sub" .. PATHSEP .. "plan.md", "one\nfind the needle\n")
    local client = owner(context)
    local function search(args)
      local reply = call(client, "search.start", {args = args, cwd = context.project})
      if reply.error then return nil, reply.error.code end
      local output = {}
      repeat
        local read, bytes = call(client, "search.read", {id = reply.result.id})
        output[#output + 1] = bytes
      until read.result.done
      return table.concat(output)
    end

    local found = search({"any program", "--line-number", "--column", "--no-heading", "--with-filename", "--color",
      "never", "-F", "-e", "needle", "."})
    test.ok(found:find("plan.md:2:10:find the needle", 1, true), found)
    local _, code = search({"rg", "--pre", "cmd", "-e", "needle", "."})
    test.equal(code, "invalid_request")
    _, code = search({"rg", "-e", "needle", "--", context.root .. PATHSEP .. "user"})
    test.equal(code, "outside_project")
    _, code = search({"rg", "-e", "needle", ".."})
    test.equal(code, "outside_project")
    -- Windows reads a path that starts with a separator from the drive's root, not from the folder.
    _, code = search({"rg", "-e", "secret", "--", ((context.root .. PATHSEP .. "secret.txt"):gsub("^%a:", ""))})
    test.equal(code, "invalid_path")
    _, code = search({"rg", "-e", "secret", string.rep(".." .. PATHSEP, 64)})
    test.ok(code, "A path above the drive's root was accepted")
    test.ok(search({"rg", "-F", "-e", "needle", "."}):find("needle", 1, true), "The server stopped after a bad path")

    -- A reply holds a bounded part of one long line, whatever --max-columns the Client gives.
    write_file(context.project .. PATHSEP .. "long.txt", "needle" .. string.rep("x", 3 * 1024 * 1024) .. "\n")
    for _, columns in ipairs {{}, {"--max-columns", "0"}, {"--max-columns", "99999999"}} do
      local args = {"rg", "-F", "-e", "needle"}
      for _, arg in ipairs(columns) do args[#args + 1] = arg end
      args[#args + 1] = "long.txt"
      found = search(args)
      test.ok(#found < 1024 * 1024, "A reply held " .. #found .. " bytes")
    end

    -- A search that a newer search pushes out answers its waiting read.
    local first = call(client, "search.start", {args = {"rg", "-e", "needle", "."}, cwd = context.project})
    call(client, "search.cancel", {id = first.result.id})
    local requests = {{"search.start", {args = {"rg", "-e", "needle", "."}, cwd = context.project}},
      {"search.read", {id = tostring(tonumber(first.result.id) + 1)}}}
    for _ = 1, 16 do requests[#requests + 1] = requests[1] end
    local _, missing = replies(client, send(client, requests), 10)
    test.equal(missing, 0, "A read of a removed search got no reply")
  end)

  test.it("answers each request that arrived while a Client did not read its replies", function(context)
    write_file(context.project .. PATHSEP .. "large.bin", string.rep("x", 2 * 1024 * 1024))
    local client = owner(context)
    local requests = {}
    for i = 1, 48 do requests[i] = {"files.read", {path = context.project .. PATHSEP .. "large.bin"}} end
    local ids = send(client, requests)
    coroutine.yield(1)
    local _, missing = replies(client, ids, 20)
    test.equal(missing, 0, "Requests after the stall got no reply")
  end)

  test.it("keeps its credentials out of a Project that holds its user folder", function(context)
    stop_server(context)
    -- A ripgrep glob reads [ ] { } as patterns. The user folder's name must still match only itself.
    local user = context.root .. PATHSEP .. "user[1]{a}"
    test.ok(common.mkdirp(user))
    context.server, context.discovery = machine_server.start(user, { context.root })
    local client = owner(context)
    local discovery = machine_server.discovery_path(user)
    test.equal(call(client, "files.read", {path = discovery}).error.code, "private")
    local slots = user .. PATHSEP .. "storage" .. PATHSEP .. "ws"
    test.ok(common.mkdirp(slots))
    test.equal(call(client, "files.read", {path = slots .. PATHSEP .. "project-1"}).error.code, "private")
    test.equal(call(client, "files.move", {from = common.dirname(slots), to = context.root .. PATHSEP .. "moved"}).error.code, "private")
    test.equal(call(client, "files.copy", {from = user, to = context.root .. PATHSEP .. "copy"}).error.code, "private")
    if PLATFORM == "Windows" then
      -- Ask this volume for the actual short name. Some volumes do not assign one.
      local process = require "core.process"
      local proc = assert(process.start({"cmd.exe", "/d", "/c", "for", "%I", "in", "(user[1]{a})", "do",
        "@echo", "%~snxI"}, {cwd = context.root}))
      while proc:running() do coroutine.yield(0.01) end
      test.equal(proc:wait(process.WAIT_DEADLINE), 0)
      local name = assert(proc:read_stdout(1024)):match("^([^\r\n]+)")
      local alias = context.root .. PATHSEP .. name
      test.ok(system.get_file_info(alias))
      local folder = alias .. PATHSEP .. "machine"
      test.equal(call(client, "files.list_dir", {path = folder}).error.code, "private")
      test.equal(call(client, "files.read", {path = folder .. PATHSEP .. "missing.txt"}).error.code, "private")
      test.equal(call(client, "search.start", {args = {"rg", "-e", "example", folder}, cwd = context.root}).error.code,
        "private")
    end
    test.equal(call(client, "files.copy", {from = discovery, to = context.root .. PATHSEP .. "copy.json"}).error.code,
      "private")
    local reply = call(client, "search.start", {args = {"rg", "-F", "-e", context.discovery.token, "."}, cwd = context.root})
    local output = {}
    repeat
      local read, bytes = call(client, "search.read", {id = reply.result.id})
      output[#output + 1] = bytes
    until read.result.done
    test.equal(table.concat(output), "")

    -- A search from a subfolder cannot name the folder above it, where the credentials are.
    local sub = context.root .. PATHSEP .. "sub"
    test.ok(common.mkdirp(sub))
    reply = call(client, "search.start", {args = {"rg", "-F", "-e", context.discovery.token, context.root}, cwd = sub})
    output = {}
    while reply.result do
      local read, bytes = call(client, "search.read", {id = reply.result.id})
      output[#output + 1] = bytes
      if read.result.done then break end
    end
    test.equal(table.concat(output), "")
    client.socket:close()
  end)

  test.it("returns search paths in the Project's junction spelling without changing matched text", function(context)
    test.skip_if(PLATFORM ~= "Windows", "This fixture uses a Windows junction")
    stop_server(context)
    local disk_file = context.project .. PATHSEP .. "notes.md"
    local text = disk_file .. " needle\n"
    write_file(disk_file, text)
    context.project_link = context.root .. PATHSEP .. "alias"
    local process = require "core.process"
    local proc = assert(process.start({"cmd.exe", "/d", "/c", "mklink", "/J",
      common.normalize_path(context.project_link), common.normalize_path(context.project)}))
    while proc:running() do coroutine.yield(0.01) end
    test.equal(proc:wait(process.WAIT_DEADLINE), 0)
    context.project = context.project_link
    context.discovery = start_server(context)
    local client = owner(context)
    local file = context.project .. PATHSEP .. "notes.md"
    local function search(path, filenames)
      local args = {"rg", "-F", "-e", "needle"}
      if filenames then args[#args + 1], args[#args + 2] = "--null", "--with-filename" end
      args[#args + 1], args[#args + 2] = "--", path
      local started = call(client, "search.start", {args = args, cwd = context.project})
      test.not_nil(started.result, started.error and started.error.message)
      local output = {}
      repeat
        local reply, bytes = call(client, "search.read", {id = started.result.id})
        output[#output + 1] = bytes
        if reply.result.done then test.equal(reply.result.code, 0) break end
      until false
      return table.concat(output):gsub("\r\n", "\n")
    end
    for _, path in ipairs {context.project, file, ".", "notes.md"} do
      local found, matched = search(path, true):match("^(.-)%z(.*)$")
      test.not_nil(found)
      if not common.is_absolute_path(found) then found = context.project .. PATHSEP .. found end
      test.equal(common.normalize_path(found), common.normalize_path(file))
      test.equal(matched, text)
    end
    local found = search(context.project, false)
    test.equal(found:sub(-#text), text)
    test.equal(common.normalize_path(found:sub(1, #found - #text - 1)), common.normalize_path(file))
    test.equal(search(file, false), text)
    client.socket:close()
  end)

  test.it("checks the destination of a Project folder junction, including for new files", function(context)
    test.skip_if(PLATFORM ~= "Windows", "This fixture uses a Windows junction")
    local process = require "core.process"
    local link = context.project .. PATHSEP .. "linked"
    local proc = assert(process.start({"cmd.exe", "/d", "/c", "mklink", "/J",
      common.normalize_path(link), common.normalize_path(context.user)}))
    while proc:running() do coroutine.yield(0.01) end
    test.equal(proc:wait(process.WAIT_DEADLINE), 0)
    local client = owner(context)
    local reply = call(client, "files.stat", {paths = {link .. PATHSEP .. "new.txt"}})
    test.ok(system.rmdir(link))
    test.equal(reply.error and reply.error.code, "outside_project")
  end)

  local function write_sidebar(context, ...)
    local recents = {}
    for i, path in ipairs({...}) do recents[i] = string.format("%q", path) end
    write_file(context.user .. PATHSEP .. "appstate.lua", "return { recents = { " .. table.concat(recents, ", ") .. " } }\n")
  end

  test.it("serves the Projects of its user folder's Sidebar without a Project list", function(context)
    stop_server(context)
    local scratch, other = context.user .. PATHSEP .. "scratch", context.root .. PATHSEP .. "other"
    test.ok(common.mkdirp(scratch))
    test.ok(common.mkdirp(other))
    write_file(other .. PATHSEP .. "todo.md", "- [ ] Todo\n")
    write_sidebar(context, context.project, context.root .. PATHSEP .. "missing")
    context.server, context.discovery = machine_server.start(context.user, {})
    local client = owner(context)

    test.same(call(client, "projects.list", {}).result.projects,
      {{path = scratch, scratch = true}, {path = context.project}})
    local _, bytes = call(client, "files.read", {path = context.project .. PATHSEP .. "notes.md"})
    test.equal(bytes, "# Notes\n")
    test.equal(call(client, "files.read", {path = other .. PATHSEP .. "todo.md"}).error.code, "outside_project")

    write_sidebar(context, other, context.project)
    test.same(call(client, "projects.list", {}).result.projects,
      {{path = scratch, scratch = true}, {path = other}, {path = context.project}})
    _, bytes = call(client, "files.read", {path = other .. PATHSEP .. "todo.md"})
    test.equal(bytes, "- [ ] Todo\n")
  end)

  -- A Full Client opens a folder outside the Projects: the Machine adds it to the Sidebar's recent Projects and serves
  -- it. The App State keeps its other values.
  test.it("adds a folder to its Sidebar's Projects for a Full Client only", function(context)
    stop_server(context)
    local other = common.normalize_path(context.root .. PATHSEP .. "other")
    test.ok(common.mkdirp(other))
    write_file(other .. PATHSEP .. "photo.png", "png")
    write_file(context.user .. PATHSEP .. "appstate.lua",
      string.format("return { recents = { %q }, window_mode = \"maximized\" }\n", context.project))
    context.server, context.discovery = machine_server.start(context.user, {})
    local _, viewer = pair(context, "view")
    test.equal(call(viewer, "projects.add", {path = other}).error.code, "forbidden")
    local client = owner(context)
    test.equal(call(client, "files.read", {path = other .. PATHSEP .. "photo.png"}).error.code, "outside_project")
    test.equal(call(client, "projects.add", {path = other .. PATHSEP .. "photo.png"}).error.code, "not_a_folder")
    test.equal(call(client, "projects.add", {path = context.root .. PATHSEP .. "missing"}).error.code, "not_a_folder")
    test.equal(call(client, "projects.add", {path = "other"}).error.code, "invalid_path")
    test.equal(call(client, "projects.add", {path = context.user .. PATHSEP .. "machine"}).error.code, "private")

    test.same(call(client, "projects.add", {path = other .. PATHSEP}).result, {path = other})
    test.same(call(client, "projects.add", {path = context.project}).result, {path = context.project})
    local paths = {}
    for i, project in ipairs(call(client, "projects.list", {}).result.projects) do paths[i] = project.path end
    test.same(paths, {other, context.project})
    local _, bytes = call(client, "files.read", {path = other .. PATHSEP .. "photo.png"})
    test.equal(bytes, "png")
    local state = dofile(context.user .. PATHSEP .. "appstate.lua")
    test.same(state, {recents = {other, context.project}, window_mode = "maximized"})
    local fresh = common.normalize_path(context.root .. PATHSEP .. "new" .. PATHSEP .. "app")
    test.equal(call(viewer, "projects.add", {path = fresh, create = true}).error.code, "forbidden")
    test.is_nil(system.get_file_info(fresh))
    local private = context.user .. PATHSEP .. "machine" .. PATHSEP .. "hidden"
    test.equal(call(client, "projects.add", {path = private, create = true}).error.code, "private")
    test.is_nil(system.get_file_info(private))
    test.same(call(client, "projects.add", {path = fresh, create = true}).result, {path = fresh})
    test.equal(system.get_file_info(fresh).type, "dir")
    test.equal(call(client, "projects.list", {}).result.projects[1].path, fresh)
  end)

  test.it("adds no folder to a fixed list of Projects", function(context)
    local other = context.root .. PATHSEP .. "other"
    test.ok(common.mkdirp(other))
    test.equal(call(owner(context), "projects.add", {path = other}).error.code, "fixed_projects")
  end)

  -- The phone lists the Projects that desktop Windows show first, and folds the others by their last activity. A
  -- Project that the Sidebar folds starts folded on the phone.
  test.it("marks the Projects that desktop Windows show, with each Project's last activity and fold", function(context)
    stop_server(context)
    local other = context.root .. PATHSEP .. "other"
    test.ok(common.mkdirp(other))
    test.ok(common.mkdirp(context.user .. PATHSEP .. "scratch"))
    write_sidebar(context, context.project, other)
    local function line(kind, fields, path) return string.format("%s %s %d %s\n", kind, fields, #path, path) end
    write_file(context.user .. PATHSEP .. "shell-windows.state", "anvil-shell-windows 9\nsequence 3\n"
      .. line("window", "2 0 0 800 600 0 0", context.project)
      .. line("closed", "3 0 0 800 600 0 0", other) .. line("loaded", "3", other)
      .. line("project", "1700000000", other) .. line("project", "0", context.project))
    test.ok(common.mkdirp(context.user .. PATHSEP .. "storage" .. PATHSEP .. "sidebar"))
    write_file(context.user .. PATHSEP .. "storage" .. PATHSEP .. "sidebar" .. PATHSEP .. "folding",
      string.format("return {[2] = {[%q] = true, [\"projects:week\"] = false}}\n", "project:" .. context.project))
    context.server, context.discovery = machine_server.start(context.user, {})
    local projects = call(owner(context), "projects.list", {}).result.projects
    test.same(projects[2], {path = context.project, loaded = true, collapsed = true})
    test.same(projects[3], {path = other, activity = 1700000000})
    test.equal(call(owner(context), "ping", {}).error, nil)
  end)

  test.it("runs one server for each user folder, and an Anvil's server ends with its Anvil", function(context)
    local second = machine_server.spawn(context.user, {})
    test.equal(second:wait(10000, 0.01), 1)

    -- A server of another user folder stands for the Anvil that owns the next server.
    local anvil = machine_server.start(context.root .. PATHSEP .. "anvil-user", {})
    context.restore_anvil = anvil
    local waiting = machine_server.spawn(context.user, {"--owner", tostring(anvil:pid()), context.project})
    context.waiting = waiting
    local deadline = system.get_time() + 1.5
    while system.get_time() < deadline do coroutine.yield(0.05) end
    test.ok(waiting:running())

    stop_server(context)
    context.discovery = machine_server.wait_discovery(context.user, waiting)
    owner(context).socket:close()

    machine_server.stop(anvil)
    test.equal(waiting:wait(10000, 0.01), 0)
  end)
end)
