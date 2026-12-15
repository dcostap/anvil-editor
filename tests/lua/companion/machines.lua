local common = require "core.common"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local MachineClient = require "core.machine_client"
local test = require "core.test"

-- Seam: the Companion app on the emulator, against a real `anvil serve`. The app pairs through its form and lists
-- a Project's Terminal Session with its Agent Status. Install the app and its test APK first:
-- `./gradlew installDebug installDebugAndroidTest` in `android/`.
test.describe("Companion Machines", function()
  local TIMEOUT = 30
  local PACKAGE = "io.github.dcostap.anvil"
  -- "Approve the edit" in base64. The shell is cmd, so PowerShell is its child and the session stays busy:
  -- the host drops the Agent Status of a session whose shell is idle.
  local BLOCKED_SHELL = [[cmd.exe /d /c powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; ]]
    .. [[[Console]::Write(\"$e]7501;state=blocked:app=pi:msg=QXBwcm92ZSB0aGUgZWRpdA==$e\\\"); Start-Sleep 600"]]

  local function adb_path()
    local sdk = os.getenv("ANDROID_HOME") or (os.getenv("LOCALAPPDATA") or "") .. "\\Android\\Sdk"
    local path = sdk .. PATHSEP .. "platform-tools" .. PATHSEP .. "adb" .. (PLATFORM == "Windows" and ".exe" or "")
    return system.get_file_info(path) and path
  end

  local function run(args)
    local proc = process.start(args, {stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE,
      stderr = process.REDIRECT_STDOUT})
    if not proc then return nil, "" end
    local parts = {}
    while proc:running() do
      parts[#parts + 1] = proc:read_stdout(64 * 1024) or ""
      coroutine.yield(0.05)
    end
    parts[#parts + 1] = proc:read_stdout(1024 * 1024) or ""
    return proc:returncode(), table.concat(parts)
  end

  -- The serial of a running emulator that has the app and its test APK, or nil. Tests never run on a phone.
  local function emulator(adb)
    local _, devices = run {adb, "devices"}
    for serial in (devices or ""):gmatch("(emulator%-%d+)%s+device") do
      local _, packages = run {adb, "-s", serial, "shell", "pm", "list", "packages", PACKAGE}
      if packages:find("package:" .. PACKAGE .. ".test", 1, true) then return serial end
    end
  end

  local function wait_until(predicate, message)
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.05)
    end
    test.fail(message)
  end

  local function call(client, method, params)
    local done, err, result
    client:request(method, params, nil, function(e, r) done, err, result = true, e, r end)
    wait_until(function() return done end, "No reply to " .. method)
    return err, result
  end

  test.before_each(function(context)
    test.skip_if(PLATFORM ~= "Windows", "Terminal hosts use ConPTY")
    context.adb = adb_path()
    test.skip_if(not context.adb, "The Android SDK has no adb")
    context.serial = emulator(context.adb)
    test.skip_if(not context.serial, "No emulator has the Companion and its test APK")
    context.project = USERDIR .. PATHSEP .. "companion-" .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(context.project))
  end)

  test.after_each(function(context)
    context.finished = true
    if context.reverse then run {context.adb, "-s", context.serial, "reverse", "--remove", context.reverse} end
    if context.owner then context.owner:close() end
    machine_server.stop(context.server)
    if context.session then context.session:close() end
    if context.shell then context.shell:close() end
    if context.project then test.ok(test.remove_tree(context.project)) end
  end)

  -- The fingerprint of the server's TLS certificate, which a paired phone pins.
  local function fingerprint(port)
    local address = require("net").resolve_address("127.0.0.1")
    wait_until(function() return address:get_status() ~= "waiting" end, "Cannot resolve the loopback address")
    local socket = assert(require("net").open_tcp(address, port, true, ""))
    wait_until(function() return socket:get_status() ~= "waiting" end, "The TLS handshake did not finish")
    local pin = socket:get_peer_fingerprint()
    socket:close()
    return assert(pin, "The server sent no certificate")
  end

  -- Starts the server for the test's Project, makes a pairing code with `level` and runs the instrumented test
  -- class on the emulator. Returns the runner's output.
  local function instrument(context, level, class, tests, ready)
    local found
    local user = context.server_user or USERDIR
    context.server, found = machine_server.start(user, {context.project})
    context.owner = MachineClient.new(machine_server.discovery_path(user))
    wait_until(function() return context.owner.state == "ready" end, "The owner did not connect")
    local err, pairing = call(context.owner, "pairing.start", {level = level})
    test.equal(err, nil)
    if ready then ready(found.port) end
    -- The emulator reaches this PC's loopback address through 10.0.2.2.
    local args = {context.adb, "-s", context.serial, "shell", "am", "instrument", "-w",
      "-e", "host", "10.0.2.2", "-e", "port", tostring(found.port), "-e", "code", pairing.code, "-e", "pin", fingerprint(found.port),
      "-e", "project", common.basename(context.project), "-e", "class", PACKAGE .. "." .. class}
    if class == "MachineRoutesTest" then
      local text = require("core.json").encode {anvil = 1, host = "10.0.2.2", port = found.port, code = pairing.code, pin = pairing.pin}
      args[#args + 1] = "-e"; args[#args + 1] = "qr"
      args[#args + 1] = table.concat(require("machine").qr_rows(text), ",")
    end
    args[#args + 1] = PACKAGE .. ".test/androidx.test.runner.AndroidJUnitRunner"
    local code, output = run(args)
    test.equal(code, 0, output)
    test.ok(output:find("OK (" .. tests .. " test", 1, true), output)
  end

  local function write(path, text)
    common.mkdirp(common.dirname(path))
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function read(path)
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a")
    file:close()
    return text
  end

  local function start_terminal(context)
    context.session = assert(require("terminal_native").new {cols = 80, rows = 10, cell_width = 8, cell_height = 16,
      cwd = context.project, project_path = context.project, shell = BLOCKED_SHELL})
    wait_until(function()
      local _, status = context.session:update()
      return status.agent_state == "blocked" and status.busy == true
    end, "The session did not report its agent")
  end

  test.it("pairs and shows a waiting agent in its Project", function(context)
    start_terminal(context)
    instrument(context, "view", "MachinesTest#pairsAndShowsTheAgentStatusOfEachProject", 1)
  end)

  test.it("adds a second pinned route without another device grant", function(context)
    context.server_user = context.project .. PATHSEP .. "server-user"
    test.ok(common.mkdirp(context.server_user))
    instrument(context, "full", "MachineRoutesTest", 1, function(port)
      local endpoint = "tcp:" .. port
      local code, output = run {context.adb, "-s", context.serial, "reverse", "--no-rebind", endpoint, endpoint}
      test.equal(code, 0, output)
      context.reverse = endpoint
    end)
    local err, result = call(context.owner, "devices.list", {})
    test.equal(err, nil)
    test.equal(#result.devices, 1)
  end)

  test.it("opens a Pi transcript and sends a human reply", function(context)
    start_terminal(context)
    local json = require "core.lsp.json"
    instrument(context, "full", "MachinesTest#opensPiAndReplies", 1, function()
      local endpoint = USERDIR .. "/machine/agents/" .. context.session:stats().session_id .. ".json"
      wait_until(function() return system.get_file_info(endpoint) end, "The Terminal has no endpoint")
      local ep = json.decode(read(endpoint))
      require("core").add_thread(function()
        local report = {instance = "companion-test", capabilities = {transcript = true}, tasks = json.array()}
        while not context.finished do
          local done, reply
          require("core.http").post(ep.url .. "/agent", "application/json", nil, {body = json.encode(report), decode_json = false,
            headers = {Authorization = "Bearer " .. ep.token, ["Content-Type"] = "application/json"}, on_done = function(ok, _, body)
              done, reply = true, ok and json.decode(body)
            end})
          while not done and not context.finished do coroutine.yield(.05) end
          report.transcripts, report.receipts = json.array(), json.array()
          for _, query in ipairs(reply and reply.transcript_requests or {}) do
            local rows = json.array()
            if not query.options.after and query.options.include_tools then
              rows[1] = {id = "call", role = "assistant", text = "→ read {\"path\":\"note.md\"}", tool_call_ids = {"c1"}}
              rows[2] = {id = "output", role = "toolResult", tool_name = "read", tool_call_id = "c1", text = "note contents"}
            elseif context.answer and query.options.after == "output" then
              rows[1] = {id = "answer", role = "assistant", text = "Received: " .. context.answer}
            end
            table.insert(report.transcripts, {id = query.id, result = {messages = rows}})
          end
          for _, command in ipairs(reply and reply.commands or {}) do
            if command.action == "human" and command.instance == report.instance then
              context.answer = command.text
              table.insert(report.receipts, {id = command.id, status = "accepted"})
            end
          end
          coroutine.yield(.1)
        end
      end)
    end)
    test.equal(context.answer, "Continue")
  end)

  test.it("opens a Terminal Session, takes control and types", function(context)
    start_terminal(context)
    -- This PC's own Client controls the shell, so the phone opens it as a Viewer.
    context.shell = assert(require("terminal_native").new {cols = 80, rows = 10, cell_width = 8, cell_height = 16,
      cwd = context.project, project_path = context.project, shell = "cmd.exe /d /k title phone-shell"})
    wait_until(function()
      context.shell:update()
      return (context.shell:plain_text() or ""):find(">", 1, true)
    end, "The shell did not start")
    instrument(context, "full", "MachinesTest#opensATerminalAndTypes", 1)
    -- The phone's keys reach the host, so this PC's Client shows their output too. A narrower phone can break the
    -- command line over two rows, and the break stays after the handoff, so the check ignores rows.
    local shown
    local ok = pcall(wait_until, function()
      context.shell:update()
      shown = context.shell:plain_text() or ""
      local _, count = shown:gsub("\r?\n", ""):gsub("phone%-ok", "")
      return count >= 2
    end, "")
    test.ok(ok, "The desktop did not show the phone's command. It shows:\n" .. tostring(shown))
  end)

  test.it("edits the notes of a Project and saves them on the Machine", function(context)
    local note = context.project .. PATHSEP .. "Notas" .. PATHSEP .. "Dia.md"
    write(note, "# Día\r\n\r\nUn **niño** y [[Año]].\r\n")
    write(context.project .. PATHSEP .. "conflict.md", "suyo\n")
    write(context.project .. PATHSEP .. "recovered.md", "antes\n")
    write(context.project .. PATHSEP .. "undo.md", "antes\n")
    instrument(context, "full", "NotesTest", 4)
    -- The phone edits text with `\n`, and the file keeps its `\r\n`.
    test.equal(read(note), "# Día\r\n\r\nUn **niño** y [[Año]]. Más\r\n")
  end)
end)

