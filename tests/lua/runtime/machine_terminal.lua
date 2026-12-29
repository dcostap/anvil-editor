local common = require "core.common"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local MachineClient = require "core.machine_client"
local machine_terminal = require "core.machine_terminal"
local test = require "core.test"

-- Seam: a Terminal Session on this PC, reached by remote sessions through `anvil serve` and the Machine protocol.
-- The server shares this test's user folder, as a Machine shares it with its own Anvil.
test.describe("Remote Terminal Session", function()
  local TIMEOUT = 30
  local ECHO_SHELL = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::WriteLine('ANVIL_ECHO_READY'); ]]
    .. [[while ($true) { $l = [Console]::ReadLine(); if ($l -eq $null) { break }; [Console]::WriteLine('ECHO:' + $l) }"]]

  local function text_of(session)
    session:update()
    local parts = {}
    for _, row in ipairs(session:snapshot().rows or {}) do
      for _, run in ipairs(row.text_runs or {}) do parts[#parts + 1] = run.text end
      parts[#parts + 1] = "\n"
    end
    return table.concat(parts)
  end

  local function wait_until(predicate, message)
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.01)
    end
    test.fail(message)
  end

  local function wait_text(session, expected)
    wait_until(function() return text_of(session):find(expected, 1, true) end,
      "Missing " .. expected .. ":\n" .. text_of(session))
  end

  local function call(client, method, params)
    local done, err, result, bytes
    client:request(method, params, nil, function(e, r, b) done, err, result, bytes = true, e, r, b end)
    wait_until(function() return done end, "No reply to " .. method)
    return err, result, bytes
  end

  local function connect(path)
    local client = MachineClient.new(path)
    wait_until(function() return client.state == "ready" end, "The Machine did not connect: " .. tostring(client.error))
    return client
  end

  local function remote_session()
    local session = assert(require("terminal_native").new {remote = true, cols = 60, rows = 10, cell_width = 8,
      cell_height = 16})
    return session
  end

  test.before_each(function(context)
    test.skip_if(PLATFORM ~= "Windows", "Terminal hosts use ConPTY")
    context.project = USERDIR .. PATHSEP .. "machine-terminal-" .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(context.project))
    context.local_session = assert(require("terminal_native").new {cols = 80, rows = 10, cell_width = 8,
      cell_height = 16, cwd = context.project, project_path = context.project, shell = ECHO_SHELL})
    wait_text(context.local_session, "ANVIL_ECHO_READY")
    context.id = context.local_session:stats().session_id
    context.server = machine_server.start(USERDIR, {context.project})
    context.owner = connect(machine_server.discovery_path(USERDIR))
  end)

  test.after_each(function(context)
    if context.restore then context.restore() end
    if context.source then context.source:close() end
    if context.pair_path then os.remove(context.pair_path) end
    for _, name in ipairs {"remote", "viewer"} do
      if context[name] then context[name]:close() end
    end
    for _, name in ipairs {"owner", "device"} do
      if context[name] then context[name]:close() end
    end
    machine_server.stop(context.server)
    if context.local_session then
      -- A close while the server's link still shows the session only detaches it. Close the shell last.
      wait_until(function() return (select(2, context.local_session:update()).clients or 0) <= 1 end,
        "The server's link stays attached")
      context.local_session:close()
    end
    if context.project then test.ok(test.remove_tree(context.project)) end
  end)

  -- New Pi opens a Pane on the desktop. A Project that no desktop Window shows opens there first, so Anvil must run
  -- on the desktop.
  test.it("asks for Anvil on the desktop before it starts Pi", function(context)
    local err = call(context.owner, "pi.new", {project = context.project})
    test.equal(err and err.code, "not_loaded")
    test.contains(err.message, "Open Anvil on the desktop")
    err = call(context.owner, "pi.new", {project = USERDIR .. PATHSEP .. "elsewhere"})
    test.equal(err and err.code, "outside_project")
    -- A fold reaches the Sidebar through the Project's process, so the Project must be open on the desktop.
    err = call(context.owner, "projects.fold", {project = context.project, collapsed = true})
    test.equal(err and err.code, "not_loaded")
    err = call(context.owner, "projects.fold", {project = context.project})
    test.equal(err and err.code, "invalid_request")
    err = call(context.owner, "terminal.snooze", {project = context.project, terminal = context.id, seconds = 60})
    test.equal(err and err.code, "failed")
    test.contains(err.message, "not loaded")
    err = call(context.owner, "terminal.close", {project = context.project, terminal = context.id})
    test.equal(err and err.code, "failed")
  end)

  -- The list carries the Sidebar's Snooze time while it is in the future.
  test.it("lists the Snooze time of a session", function(context)
    local storage = require "core.storage"
    local saved = storage.load("sidebar", "snoozes")
    context.restore = function() storage.save("sidebar", "snoozes", saved or {}) end
    local time = os.time() + 3600
    storage.save("sidebar", "snoozes", {[context.id] = time})
    local err, result = call(context.owner, "terminal.list", {project = context.project})
    test.is_nil(err)
    test.equal(result.sessions[1].snoozed_until, time)
    storage.save("sidebar", "snoozes", {[context.id] = os.time() - 60})
    err, result = call(context.owner, "terminal.list", {project = context.project})
    test.is_nil(result.sessions[1].snoozed_until)
  end)

  test.it("lists the current Snooze while another list waits", function(context)
    local storage = require "core.storage"
    local saved = storage.load("sidebar", "snoozes")
    context.restore = function() storage.save("sidebar", "snoozes", saved or {}) end
    local _, first = call(context.owner, "terminal.list", {project = context.project})
    local waited
    context.owner:request("terminal.list", {project = context.project, known = first.revision, wait = true}, nil,
      function(e, r) waited = e or r end)
    -- The Snooze ends without a change on disk.
    local time = os.time() + 2
    storage.save("sidebar", "snoozes", {[context.id] = time})
    wait_until(function() return waited end, "The waiting list did not answer the Snooze")
    test.equal(waited.sessions[1].snoozed_until, time)
    context.owner:request("terminal.list", {project = context.project, known = waited.revision, wait = true}, nil,
      function() end)
    local deadline = system.get_time() + 4
    while os.time() <= time and system.get_time() < deadline do coroutine.yield(0.05) end
    local err, result = call(context.owner, "terminal.list", {project = context.project})
    test.is_nil(err)
    test.is_nil(result.sessions[1].snoozed_until, "The list gave the old Snooze")
  end)

  test.it("lists every Project's sessions in one request", function(context)
    local _, listed = call(context.owner, "terminal.list", {project = context.project})
    local err, result = call(context.owner, "projects.list", {sessions = true})
    test.is_nil(err)
    local common = require "core.common"
    for _, project in ipairs(result.projects) do
      if common.path_equals(project.path, context.project) then
        test.same(project.sessions, listed.sessions)
      else
        test.equal(#project.sessions, 0)
      end
    end
    -- Without `sessions`, the list stays short.
    _, result = call(context.owner, "projects.list", {})
    test.is_nil(result.projects[1].sessions)
  end)

  test.it("offers ended sessions on request without waking them or exposing closed Panes", function(context)
    local host = context.local_session:stats().host_pid
    context.local_session:stop()
    context.local_session = nil
    require("terminal_native").finish_close_commands()
    wait_until(function() return system.process_state(host) == "ended" end, "The host did not end")
    local function sessions(deferred)
      local err, result = call(context.owner, "projects.list", {sessions = true, deferred = deferred})
      test.is_nil(err)
      for _, project in ipairs(result.projects) do
        if common.path_equals(project.path, context.project) then return project.sessions end
      end
    end
    local saved = sessions(true)
    test.equal(#saved, 1)
    test.equal(saved[1].id, context.id)
    test.ok(saved[1].deferred)
    test.is_nil(saved[1].busy)
    test.equal(#sessions(false), 0)
    local _, live = call(context.owner, "terminal.list", {project = context.project})
    test.equal(#live.sessions, 0)
    local args = {project = context.project, terminal = context.id}
    test.equal(call(context.owner, "terminal.revive", args).code, "not_loaded")
    local marker = USERDIR .. PATHSEP .. "terminal-sessions" .. PATHSEP .. context.id .. ".closed"
    assert(io.open(marker, "wb")):close()
    context.restore = function() os.remove(marker) end
    test.equal(#sessions(true), 0)
    test.equal(call(context.owner, "terminal.revive", args).code, "not_found")
  end)

  test.it("shows the Machine's screen, and typing takes control", function(context)
    local err, result = call(context.owner, "terminal.list", {project = context.project})
    test.is_nil(err)
    test.equal(#result.sessions, 1)
    test.equal(result.sessions[1].id, context.id)
    test.equal(result.sessions[1].agent_name, require("core.agent_name").for_terminal(context.id))

    context.remote = remote_session()
    machine_terminal.connect(context.owner, context.remote, context.id)
    wait_text(context.remote, "ANVIL_ECHO_READY")
    -- The local View keeps control. The remote session shows its screen.
    wait_until(function() return select(2, context.remote:update()).viewer end, "The remote session is not a Viewer")

    context.remote:write("from-remote\r")
    wait_text(context.local_session, "ECHO:from-remote")
    wait_text(context.remote, "ECHO:from-remote")
    wait_until(function() return select(2, context.local_session:update()).viewer end,
      "The local View did not become a Viewer")
    wait_until(function() return not select(2, context.remote:update()).viewer end,
      "The remote session did not take control")
  end)

  test.it("draws images with its own cell size, not the size of the Client that had control", function(context)
    context.source = assert(require("terminal_native").new {cols = 80, rows = 10, cell_width = 22, cell_height = 44,
      cwd = system.getcwd(), project_path = context.project,
      shell = [[powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_graphics.ps1]]})
    wait_text(context.source, "GRAPHICS_READY")
    context.remote = assert(require("terminal_native").new {remote = true, cols = 80, rows = 10, cell_width = 8,
      cell_height = 16})
    machine_terminal.connect(context.owner, context.remote, context.source:stats().session_id)

    -- The fixture draws a 4x2 cell image at column 2, row 1.
    local function wait_image(cell_width, cell_height)
      local found
      wait_until(function()
        context.source:update()
        context.remote:update()
        local image = (context.remote:snapshot().images or {})[1]
        found = image and table.concat({image.x, image.y, image.width, image.height}, ",")
        return found == table.concat({2 * cell_width, cell_height, 4 * cell_width, 2 * cell_height}, ",")
      end, "The image does not use " .. cell_width .. "x" .. cell_height .. " cells")
    end

    wait_text(context.remote, "GRAPHICS_READY")
    test.ok(select(2, context.remote:update()).viewer, "The remote session is not a Viewer")
    wait_image(8, 16)
    -- A Viewer can change its font size.
    test.ok(context.remote:resize(80, 10, 10, 20))
    wait_image(10, 20)
    context.remote:write("replace\r")
    wait_text(context.remote, "GRAPHICS_BLUE")
    wait_until(function() return not select(2, context.remote:update()).viewer end,
      "The remote session did not take control")
    wait_image(10, 20)
  end)

  test.it("answers a waiting list only when the Machine's sessions change", function(context)
    local err, first = call(context.owner, "terminal.list", {project = context.project})
    test.is_nil(err)
    local waited
    context.owner:request("terminal.list", {project = context.project, known = first.revision, wait = true}, nil,
      function(e, r) waited = e or r end)
    local deadline = system.get_time() + 1
    while system.get_time() < deadline do
      test.is_nil(waited, "An unchanged list answered")
      coroutine.yield(0.05)
    end

    local start_err, started = call(context.owner, "terminal.start", {project = context.project, cwd = context.project,
      shell = ECHO_SHELL, scrollback_lines = 1000, cols = 60, rows = 10, cell_width = 8, cell_height = 16})
    test.is_nil(start_err)
    wait_until(function() return waited end, "The waiting list did not answer the new shell")
    local ids = {}
    for _, session in ipairs(waited.sessions or {}) do ids[#ids + 1] = session.id end
    test.contains(ids, started.session_id)
    test.ok(waited.revision > first.revision)
    -- A closed Pane's session leaves the list.
    local marker = USERDIR .. PATHSEP .. "terminal-sessions" .. PATHSEP .. started.session_id .. ".closed"
    local file = assert(io.open(marker, "wb"))
    file:close()
    local after_close
    context.owner:request("terminal.list", {project = context.project, known = waited.revision, wait = true}, nil,
      function(e, r) after_close = e or r end)
    wait_until(function() return after_close end, "The waiting list did not answer the closed marker")
    for _, session in ipairs(after_close.sessions or {}) do test.not_equal(session.id, started.session_id) end
    os.remove(marker)
    -- The new shell ends: nothing read it.
    test.is_nil(call(context.owner, "terminal.detach", {link = started.link}))
  end)

  test.it("resolves an agent only in its own Machine Project", function(context)
    local args = {project = context.project, terminal = context.id}
    local err = call(context.owner, "agent_read", args)
    test.equal(err.code, "not_connected") -- The running shell is not Pi.
    args.project = context.project .. "-other"
    err = call(context.owner, "agent_read", args)
    test.equal(err.code, "not_found")
  end)

  test.it("restores local MCP access after a move to a Project the Machine does not serve", function(context)
    local json = require "core.lsp.json"
    local destination = context.project .. PATHSEP .. "destination"
    test.ok(common.mkdirp(destination))
    local path = USERDIR .. "/machine/agents/" .. context.id .. ".json"
    local function endpoint(previous)
      local result
      wait_until(function()
        local file = io.open(path, "rb")
        if not file then return false end
        result = json.decode(file:read("*a"))
        file:close()
        return result.token ~= previous
      end, "The Machine did not publish the Terminal's MCP credential")
      return result
    end
    local function post(ep, route, message)
      local done, status, result
      require("core.http").post(ep.url .. route, "application/json", nil, {
        body = json.encode(message), decode_json = false,
        headers = {Authorization = "Bearer " .. ep.token, ["Content-Type"] = "application/json"},
        on_done = function(ok, _, body, response)
          done, status = true, response and response.status
          if ok and status == 200 then result = json.decode(body) end
        end,
      })
      wait_until(function() return done end, "No reply to " .. route)
      return status, result
    end
    local report = {instance = "moved-conversation", receipts = json.array(), tasks = json.array()}
    local source = endpoint()
    test.equal(post(source, "/agent", report), 200)
    test.ok(context.local_session:set_project(destination))
    local target = endpoint(source.token)
    test.equal(post(source, "/agent", report), 401)
    test.equal(post(target, "/agent", report), 200)
    local status, reply = post(target, "/mcp", {jsonrpc = "2.0", id = 1, method = "tools/call",
      params = {name = "agent_read", arguments = {terminal = context.id}}})
    test.equal(status, 200)
    test.not_ok(reply.result.isError, reply.result.content[1].text)
    test.equal(reply.result.structuredContent.instance, report.instance)

    local err = call(context.owner, "agent_read", {project = destination, terminal = context.id})
    test.equal(err and err.code, "not_found")
  end)

  test.it("sends to a host Pi without a Pane and reads the task reply through its Machine address", function(context)
    local json = require "core.lsp.json"
    local ep
    wait_until(function()
      local f = io.open(USERDIR .. "/machine/agents/" .. context.id .. ".json", "rb")
      if f then ep = json.decode(f:read("*a")); f:close(); return true end
    end, "No host agent endpoint")
    local function post(path, message, endpoint)
      endpoint = endpoint or ep
      local done, value, failure
      require("core.http").post(endpoint.url .. path, "application/json", nil, {body = json.encode(message), decode_json = false,
        headers = {Authorization = "Bearer " .. endpoint.token, ["Content-Type"] = "application/json"}, on_done = function(ok, err, body)
          done, value, failure = true, ok and json.decode(body), err
        end})
      wait_until(function() return done end, "Host agent request timed out")
      test.ok(value, failure)
      return value
    end
    local report = {instance = "test-conversation", receipts = json.array(), tasks = json.array(), capabilities = {transcript = true}}
    post("/agent", report)
    local projects = require "core.machine_project"
    local key = projects.key(context.owner.machine, context.project)
    local _, pairing = call(context.owner, "pairing.start", {level = "full"})
    local discovery = machine_server.wait_discovery(USERDIR, context.server)
    MachineClient.pair("127.0.0.1", discovery.port, pairing.code, "Client", function(_, path) context.pair_path = path end)
    wait_until(function() return context.pair_path end, "The test Client did not pair")
    -- These processes share a test user folder. Only the simulated Client has a different Machine ID.
    local own = projects.own_id
    context.restore = function() projects.own_id = own end
    projects.own_id = function() return string.rep("0", 32) end
    -- Anvil's MCP server of the Client: it knows its own Pi and a local agent with the host Terminal's ID.
    local control = require("core.control").new(context.project)
    context.source = require("core.control_server").open(nil, {
      control = function(project) return require("core.common").path_equals(project, context.project) and control or nil end,
      project_of = function(caller) return caller ~= "local" and context.project or nil end,
      tick = function() control:tick() end,
    })
    local source = context.source:add_client("source-terminal")
    control:exchange("source-terminal", {instance = "source-pi", receipts = {}, tasks = {}})
    control:exchange(context.id, {instance = "wrong-local-agent", receipts = {}, tasks = {}})
    require("core").add_thread(function()
      while context.source.listener do context.source:poll(); coroutine.yield(.01) end
    end)
    local function tool(name, args)
      args.project, args.terminal = key, context.id
      local reply = post("/mcp", {jsonrpc = "2.0", id = 1, method = "tools/call", params = {name = name, arguments = args}}, source)
      test.not_ok(reply.result.isError, reply.result.content[1].text)
      return reply.result.structuredContent or reply.result.content[1].text
    end
    local state = tool("agent_read", {})
    test.equal(state.instance, report.instance)
    local task = tool("agent_send", {instance = state.instance, request_id = "ping", text = "ping"}).task
    test.equal(tool("agent_send", {instance = state.instance, request_id = "ping", text = "ping"}).task, task)
    local received = post("/agent", report).commands[1]
    test.equal(received.id, task)
    test.equal(received.text, "ping")
    -- The host derives the Agent Name from the sending Terminal.
    test.equal(received.sender.name, require("core.agent_name").for_terminal("source-terminal"))
    test.equal(received.sender.instance, "source-pi")
    test.equal(received.sender.machine, "Client")
    test.equal(received.sender.project, context.project)
    report.receipts = {{id = task, status = "accepted", task = task}}
    report.tasks = {{id = task, status = "completed", result = "pong"}}
    post("/agent", report)
    test.equal(tool("agent_wait", {instance = state.instance, task = task}).result, "pong")
    -- One lost status read must not lose the reply. Drop only that response on the Machine route.
    local agents = require "core.machine_agents"
    local route, restore = agents.route, context.restore
    context.restore = function() agents.route = route; restore() end
    local dropped
    agents.route = function(machine, path, method, args, caller, done, ...)
      if method == "agent_read" and args.task ~= task and not dropped then
        dropped = true
        return done(false, "Temporary connection failure")
      end
      return route(machine, path, method, args, caller, done, ...)
    end
    local steer = tool("agent_send", {instance = state.instance, request_id = "ask", text = "Check log"}).task
    local received_steer = post("/agent", report).commands[1]
    test.equal(received_steer.id, steer)
    wait_until(function() return dropped end, "The Machine read did not run")
    -- Both Pi processes miss several heartbeats, but neither conversation changes.
    coroutine.yield(13)
    report.receipts = {{id = steer, status = "completed", result = "One client remains"}}
    post("/agent", report)
    local delivered
    wait_until(function()
      delivered = post("/agent", {instance = "source-pi", receipts = {}, tasks = {}}, source).commands[1]
      return delivered ~= nil
    end, "The source Pi did not receive the reply")
    test.equal(delivered.action, "reply")
    test.equal(delivered.reply_to, steer)
    test.equal(delivered.text, "One client remains")
    test.equal(delivered.sender.terminal, context.id)
    test.equal(tool("agent_wait", {instance = state.instance, task = steer}).result, "One client remains")
    local interrupt = tool("agent_interrupt", {instance = state.instance, request_id = "interrupt"})
    test.equal(post("/agent", report).commands[1].id, interrupt.task)
    local transcript
    require("core").add_thread(function() transcript = tool("agent_transcript", {instance = state.instance}) end)
    local query
    wait_until(function()
      query = post("/agent", report).transcript_requests[1]
      return query
    end, "Pi did not receive the transcript request")
    report.transcripts = {{id = query.id, result = {text = "conversation on the host"}}}
    post("/agent", report)
    wait_until(function() return transcript end, "Missing conversation reply")
    test.equal(transcript, "conversation on the host")
    local list_error, recipients = call(context.owner, "chat.recipients", {project = context.project})
    test.is_nil(list_error)
    local recipient
    for _, agent in ipairs(recipients.agents) do if agent.terminal == context.id then recipient = agent end end
    test.equal(test.not_nil(recipient).instance, report.instance)
    report.chat_result = {id = "normal-turn", text = "Build passed"}
    test.equal(post("/agent", report).chat_ack, "normal-turn")
    post("/agent", report) -- A lost acknowledgement must not duplicate the answer.
    local err, feed = call(context.owner, "chat.read", {project = context.project})
    test.is_nil(err)
    test.equal(#feed.messages, 1)
    local args = {project = context.project, parent = feed.messages[1].request, text = "Which build?"}
    local failure, question
    require("core").add_thread(function() failure, question = call(context.owner, "chat.reply", args) end)
    local received_question
    wait_until(function()
      for _, c in ipairs(post("/agent", report).commands) do if c.action == "human" then received_question = c end end
      return received_question
    end, "The original conversation did not receive the question")
    test.equal(received_question.action, "human")
    test.equal(received_question.instance, report.instance)
    report.receipts = {{id = received_question.id, status = "accepted"}}
    report.chat_result = {id = "next-turn", text = "Android", reply_to = received_question.id}
    post("/agent", report)
    wait_until(function() return failure or question end, "No receipt for chat reply")
    test.is_nil(failure)
    local _, updated = call(context.owner, "chat.read", {project = context.project})
    test.equal(updated.messages[3].reply_to, updated.messages[2].request)
    local direct = {project = context.project, recipient = recipient, text = "Run the tests"}
    local direct_error, sent
    require("core").add_thread(function() direct_error, sent = call(context.owner, "chat.send", direct) end)
    local received_direct
    report.receipts, report.chat_result = {}, nil
    wait_until(function()
      for _, c in ipairs(post("/agent", report).commands) do if c.action == "human" then received_direct = c end end
      return received_direct
    end, "The chosen conversation did not receive the message")
    test.equal(received_direct.text, direct.text)
    test.is_nil(received_direct.answer_time)
    report.receipts = {{id = received_direct.id, status = "accepted"}}
    post("/agent", report)
    wait_until(function() return direct_error or sent end, "No receipt for direct chat message")
    test.is_nil(direct_error)
    local _, direct_feed = call(context.owner, "chat.read", {project = context.project, after = updated.cursor})
    test.equal(direct_feed.messages[1].to.terminal, context.id)
    test.is_nil(direct_feed.messages[1].reply_to)
    -- Pi posts each readable message of its conversation, with its kind. The Machine names this Pi in each one.
    report.receipts = {}
    report.chat = {
      {id = "typed", kind = "user", text = "Fix the build", request = "typed-request"},
      {id = "progress", kind = "output", text = "Checking the log", reply_to = "typed-request"},
      {id = "done", kind = "answer", text = "Fixed", reply_to = "typed-request"},
      {id = "task", kind = "agent", text = "Review this", request = "task-a",
        from = {terminal = "other", instance = "other-pi", name = "calm-heron"}},
      {id = "notice", kind = "agent", text = "Status?", request = "notice-a", from = {name = "agy", external = "agy"}},
      {id = "reply", kind = "agent", text = "Looks right", reply_to = "task-a", to = {name = "calm-heron", terminal = "other"}},
    }
    test.equal(post("/agent", report).chat_ack, "reply")
    post("/agent", report)
    report.chat = nil
    local posted, cursor = {}, direct_feed.cursor
    repeat
      local _, page = call(context.owner, "chat.read", {project = context.project, after = cursor})
      for _, message in ipairs(page.messages) do posted[#posted + 1] = message end
      cursor = page.cursor
    until #page.messages == 0
    test.equal(#posted, 6, "A lost acknowledgement must not copy the messages")
    local typed, progress, done, task, notice, reply = table.unpack(posted)
    test.same({typed.kind, typed.from.kind, typed.to.terminal, typed.request}, {"user", "user", context.id, "typed-request"})
    test.is_nil(typed.pi, "Reply goes to the author of a message, and the user wrote this one")
    test.same({progress.kind, progress.pi, progress.from.terminal, progress.reply_to}, {"output", true, context.id, "typed-request"})
    test.same({done.kind, done.from.instance}, {"answer", report.instance})
    test.same({task.kind, task.from.name, task.to.terminal, task.request, task.pi}, {"agent", "calm-heron", context.id, "task-a", true})
    test.same({notice.from.name, notice.external}, {"agy", "agy"})
    test.same({reply.kind, reply.from.terminal, reply.to.name, reply.reply_to}, {"agent", context.id, "calm-heron", "task-a"})
    report.instance, report.chat_result = "replacement", nil
    post("/agent", report)
    test.equal(call(context.owner, "chat.reply", args).code, "not_connected")
    test.equal(call(context.owner, "chat.send", direct).code, "not_connected")
  end)

  test.it("lets a device switch Pi's model, compact it and read the images of its conversation", function(context)
    local json = require "core.lsp.json"
    local ep
    wait_until(function()
      local f = io.open(USERDIR .. "/machine/agents/" .. context.id .. ".json", "rb")
      if f then ep = json.decode(f:read("*a")); f:close(); return true end
    end, "No host agent endpoint")
    local function send(message, finish)
      require("core.http").post(ep.url .. "/agent", "application/json", nil, {body = json.encode(message), decode_json = false,
        headers = {Authorization = "Bearer " .. ep.token, ["Content-Type"] = "application/json"}, on_done = function(ok, _, body)
          finish(ok and json.decode(body))
        end})
    end
    local function post(message)
      local done, value
      send(message, function(reply) done, value = true, reply end)
      wait_until(function() return done end, "Host agent request timed out")
      return test.not_nil(value)
    end
    local report = {instance = "phone-pi", receipts = json.array(), tasks = json.array(), capabilities = {transcript = true},
      model = {provider = "local", id = "fast"}, thinking = "off", models = {
        {provider = "local", id = "fast", name = "Fast", levels = {"off"}},
        {provider = "local", id = "deep", name = "Deep", levels = {"off", "high"}, level = "high"}},
      commands = {{name = "compact", description = "Compact the session context"}, {name = "hello"}}, compact_with_model = true}
    post(report)
    local target = {project = context.project, terminal = context.id}
    local err, listed = call(context.owner, "pi.models", target)
    test.is_nil(err)
    test.same({listed.instance, listed.model.id, listed.thinking, #listed.models}, {"phone-pi", "fast", "off", 2})
    test.same({#listed.commands, listed.commands[2].name, listed.compact_with_model}, {2, "hello", true})
    test.equal(listed.name, require("core.agent_name").for_terminal(context.id))
    -- Pi sends its lists only when they change. The Machine keeps the last ones.
    report.models, report.commands, report.compact_with_model = nil, nil, nil
    post(report)
    listed = select(2, call(context.owner, "pi.models", target))
    test.same({#listed.models, #listed.commands, listed.compact_with_model}, {2, 2, false})

    -- A Pi that asks to wait gets its reply when work arrives, or after half a second.
    report.wait = true
    local started = system.get_time()
    post(report)
    test.ok(system.get_time() - started >= 0.4, "An exchange without work waits")
    local held
    started = system.get_time()
    send(report, function(reply) held = reply end)
    require("core").add_thread(function()
      coroutine.yield(0.1)
      call(context.owner, "pi.configure", {project = context.project, terminal = context.id, instance = "phone-pi",
        thinking = "off"})
    end)
    wait_until(function() return held end, "The held exchange did not end")
    test.equal(held.commands[1] and held.commands[1].action, "configure")
    test.ok(system.get_time() - started < 0.45, "Work ends the wait at once")
    report.receipts = {{id = held.commands[1].id, status = "accepted"}}
    post(report)
    report.receipts = json.array()

    -- A held exchange belongs to its conversation. Work for a replacement conversation never reaches it.
    local old, configured
    local replacement = {instance = "phone-pi-2", receipts = json.array(), tasks = json.array(),
      capabilities = {transcript = true}, model = {provider = "local", id = "fast"}, thinking = "off",
      models = {{provider = "local", id = "fast", name = "Fast", levels = {"off"}}}}
    send(report, function(reply) old = reply end)
    require("core").add_thread(function()
      coroutine.yield(0.1)
      send(replacement, function() end)
      coroutine.yield(0.1)
      local err = call(context.owner, "pi.configure", {project = context.project, terminal = context.id,
        instance = "phone-pi-2", thinking = "off"})
      configured = err and tostring(err.message) or true
    end)
    wait_until(function() return old end, "The old held exchange did not end")
    test.equal(#old.commands, 0)
    local work = post(replacement)
    test.equal(work.commands[1] and work.commands[1].action, "configure")
    replacement.receipts = {{id = work.commands[1].id, status = "accepted"}}
    post(replacement)
    wait_until(function() return configured end, "The replacement's change did not finish")
    test.equal(configured, true)
    report.wait = nil
    post(report)

    local compact_error, compacted
    require("core").add_thread(function()
      compact_error, compacted = call(context.owner, "pi.compact", {project = context.project, terminal = context.id,
        instance = "phone-pi", provider = "local", model = "deep", instructions = "Keep the plan"})
    end)
    local compaction
    wait_until(function()
      for _, c in ipairs(post(report).commands) do if c.action == "compact" then compaction = c end end
      return compaction
    end, "Pi did not receive the compaction")
    test.same({compaction.instance, compaction.provider, compaction.model, compaction.instructions},
      {"phone-pi", "local", "deep", "Keep the plan"})
    report.receipts = {{id = compaction.id, status = "failed", error = "Pi compacts only while idle"}}
    post(report)
    wait_until(function() return compact_error or compacted end, "No receipt for the compaction")
    test.equal(compact_error and compact_error.message, "Pi compacts only while idle")
    test.equal(call(context.owner, "pi.compact", {project = context.project, terminal = context.id, instance = "phone-pi",
      model = "deep"}).code, "invalid_request", "A model needs its provider")
    report.receipts = json.array()

    local failure, switched
    require("core").add_thread(function()
      failure, switched = call(context.owner, "pi.configure", {project = context.project, terminal = context.id,
        instance = "phone-pi", provider = "local", model = "deep", thinking = "high"})
    end)
    local command
    wait_until(function()
      for _, c in ipairs(post(report).commands) do if c.action == "configure" then command = c end end
      return command
    end, "Pi did not receive the model change")
    test.same({command.instance, command.provider, command.model, command.thinking}, {"phone-pi", "local", "deep", "high"})
    report.receipts = {{id = command.id, status = "accepted"}}
    post(report)
    wait_until(function() return failure or switched end, "No receipt for the model change")
    test.is_nil(failure)
    test.equal(call(context.owner, "pi.configure", {project = context.project, terminal = context.id, instance = "phone-pi",
      thinking = "loud"}).code, "invalid_request")

    failure, switched = nil, nil
    report.receipts = json.array()
    require("core").add_thread(function()
      failure, switched = call(context.owner, "pi.rewind", {project = context.project, terminal = context.id,
        instance = "phone-pi", entry = "ask"})
    end)
    wait_until(function()
      command = nil
      for _, c in ipairs(post(report).commands) do if c.action == "rewind" then command = c end end
      return command
    end, "Pi did not receive the message to go back to")
    test.same({command.instance, command.entry}, {"phone-pi", "ask"})
    report.receipts = {{id = command.id, status = "failed", error = "This message is no longer in the conversation"}}
    post(report)
    wait_until(function() return failure or switched end, "No receipt for the way back")
    test.equal(failure and failure.message, "This message is no longer in the conversation")
    report.receipts = json.array()

    -- A transcript read for a device asks Pi for image names. The Machine serves the images that Pi saved.
    require("core").add_thread(function()
      call(context.owner, "agent_transcript", {project = context.project, terminal = context.id, format = "json", images = true,
        include_partial = true, background = "bg-1"})
    end)
    local query
    wait_until(function() query = post(report).transcript_requests[1]; return query end, "Pi did not receive the read")
    test.equal(query.options.images, true)
    test.equal(query.options.background, "bg-1")
    require("core.common").mkdirp(USERDIR .. "/machine/images")
    local file = assert(io.open(USERDIR .. "/machine/images/session-shot-0.png", "wb"))
    file:write("\137PNG"); file:close()
    local image_error, _, bytes = call(context.owner, "pi.image", {project = context.project, terminal = context.id,
      name = "session-shot-0.png"})
    test.is_nil(image_error)
    test.equal(bytes, "\137PNG")
    for _, name in ipairs({"../mcp.json", "missing.png", ".."}) do
      test.ok(call(context.owner, "pi.image", {project = context.project, terminal = context.id, name = name}), name)
    end
    os.remove(USERDIR .. "/machine/images/session-shot-0.png")

    -- A read for a conversation that Pi replaced says so, so that a device can show the new one.
    local replaced = call(context.owner, "agent_transcript", {project = context.project, terminal = context.id,
      instance = "older-pi", format = "json"})
    test.equal(replaced and replaced.code, "replaced")
  end)

  test.it("keeps the shell when a device closes it while another device shows it", function(context)
    context.remote = remote_session()
    machine_terminal.connect(context.owner, context.remote, context.id)
    wait_text(context.remote, "ANVIL_ECHO_READY")
    local function clients(session) return select(2, session:update()).clients end
    wait_until(function() return clients(context.local_session) == 2 and clients(context.remote) == 2 end,
      "The sessions do not count two Clients")
    local record = load(require("terminal_native").read_session_record(context.id), "=record", "t", {})()

    -- The close only detaches this device. The other device keeps the shell.
    context.remote:close()
    context.remote = nil
    wait_until(function() return clients(context.local_session) == 1 end, "The local session still counts the closed device")
    context.local_session:write("after-close\r")
    wait_text(context.local_session, "ECHO:after-close")

    -- The last close ends the shell.
    context.local_session:close()
    context.local_session = nil
    local alive = require("terminal_link").host_alive
    wait_until(function() return not alive(record.host_pid, record.host_creation_time) end,
      "The last close did not end the shell")
  end)

  test.it("attaches again with a new snapshot after the Machine restarts", function(context)
    context.remote = remote_session()
    machine_terminal.connect(context.owner, context.remote, context.id)
    wait_text(context.remote, "ANVIL_ECHO_READY")

    machine_server.stop(context.server)
    context.local_session:write("while-offline\r")
    wait_text(context.local_session, "ECHO:while-offline")
    context.server = machine_server.start(USERDIR, {context.project})
    wait_text(context.remote, "ECHO:while-offline")

    context.remote:write("after-restart\r")
    wait_text(context.local_session, "ECHO:after-restart")
  end)

  test.it("ends a new shell when its device detaches before it reads the shell", function(context)
    local err, result = call(context.owner, "terminal.start", {project = context.project, cwd = context.project,
      shell = ECHO_SHELL, scrollback_lines = 1000, cols = 60, rows = 10, cell_width = 8, cell_height = 16})
    test.is_nil(err)
    local text = require("terminal_native").read_session_record(result.session_id)
    local record = text and load(text, "=record", "t", {})()
    test.ok(record, "The new shell has no record")
    test.ok(common.path_equals(record.project_path, context.project))
    -- A lost reply looks the same to the Machine. Nothing else knows the new shell.
    test.is_nil(call(context.owner, "terminal.detach", {link = result.link}))
    local alive = require("terminal_link").host_alive
    wait_until(function() return not alive(record.host_pid, record.host_creation_time) end,
      "The Machine kept the unread shell")
  end)

  -- A shell can go anywhere, so its start folder can be outside the Project, such as a Git worktree of it.
  test.it("starts a Project's shell in a folder outside the Project", function(context)
    local outside = context.project .. "-worktree"
    test.ok(common.mkdirp(outside))
    local function start(cwd)
      return call(context.owner, "terminal.start", {project = context.project, cwd = cwd, shell = ECHO_SHELL,
        scrollback_lines = 1000, cols = 60, rows = 10, cell_width = 8, cell_height = 16})
    end
    local err, result = start(outside)
    test.is_nil(err)
    local text = require("terminal_native").read_session_record(result.session_id)
    local record = text and load(text, "=record", "t", {})()
    test.ok(record and common.path_equals(record.project_path, context.project), "The shell left its Project")
    test.equal(call(context.owner, "terminal.move", {link = result.link, project = outside}).code, "not_found")
    test.is_nil(call(context.owner, "terminal.detach", {link = result.link}))
    test.equal(start(outside .. PATHSEP .. "missing").code, "not_a_folder")
    test.equal(start("relative").code, "invalid_path")
    test.ok(test.remove_tree(outside))
  end)

  test.it("does not let a View device type", function(context)
    local err, result = call(context.owner, "pairing.start", {level = "view"})
    test.is_nil(err)
    local discovery = machine_server.wait_discovery(USERDIR, context.server)
    local paired, path
    MachineClient.pair("127.0.0.1", discovery.port, result.code, "Phone", function(pair_err, record)
      paired, path = pair_err or true, record
    end)
    wait_until(function() return paired end, "The device did not pair")
    test.ok(path, paired)
    context.device = connect(path)

    local denied = call(context.device, "agent_send", {project = context.project, terminal = context.id,
      instance = "old", text = "must not arrive", request_id = "view-only"})
    test.equal(denied.code, "forbidden")
    test.equal(call(context.device, "terminal.revive", {project = context.project, terminal = context.id}).code, "forbidden")

    context.viewer = remote_session()
    local viewer = machine_terminal.connect(context.device, context.viewer, context.id)
    wait_text(context.viewer, "ANVIL_ECHO_READY")
    test.not_ok(viewer.movable)
    test.equal(call(context.device, "terminal.move", {link = viewer.link, project = context.project}).code, "forbidden")
    context.viewer:write("from-viewer\r")
    context.local_session:write("from-local\r")
    wait_text(context.viewer, "ECHO:from-local")
    test.not_ok(text_of(context.local_session):find("from-viewer", 1, true))
    test.ok(select(2, context.viewer:update()).viewer)
  end)
end)
