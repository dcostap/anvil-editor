local core = require "core"
local common = require "core.common"
local config = require "core.config"
local panes = require "core.panes"
local http = require "core.http"
local json = require "core.json"
local test = require "core.test"
local terminal = require "plugins.terminal"

-- Seam: real Pi TUI -> native MCP client -> Anvil's MCP server in a real Machine server -> real editor -> another
-- real Pi TUI.
-- Only the external model is scripted. The test never calls a provider.
test.describe("Pi controls Anvil", function()
  test.it("starts a visible child and reads its answer and conversation without moving user focus", function()
    test.skip_if(PLATFORM ~= "Windows", "Windows Terminal test")
    local pi, node = os.getenv("ANVIL_TEST_PI"), os.getenv("ANVIL_TEST_NODE")
    test.skip_if(not pi or not node, "Meson must find Pi and Node on PATH; configure again after installing them")
    test.ok(system.get_file_info(pi), "Pi moved since Meson configured the tests; configure again")
    test.ok(system.get_file_info(node), "Node moved since Meson configured the tests; configure again")
    local root = USERDIR .. "/control-pi"
    assert(common.mkdirp(root))
    assert(common.mkdirp(root .. "/agent"))
    assert(common.mkdirp(root .. "/sessions"))
    local saved = {agent = os.getenv("PI_CODING_AGENT_DIR"),
      sessions = os.getenv("PI_CODING_AGENT_SESSION_DIR"),
      shell = config.plugins.terminal.shell, prepare = config.plugins.terminal.prepare_session,
      prepare_pi = config.plugins.terminal.prepare_pi}
    -- Terminal hosts refresh PATH from the registry. Select the test Pi in the shell instead.
    config.plugins.terminal.shell = [[powershell.exe -NoLogo -NoProfile -NoExit -Command "$env:Path = (Split-Path -Parent $env:ANVIL_TEST_PI) + ';' + $env:Path"]]
    config.plugins.terminal.prepare_session, config.plugins.terminal.prepare_pi = false, false
    system.setenv("PI_CODING_AGENT_DIR", root .. "/agent")
    system.setenv("PI_CODING_AGENT_SESSION_DIR", root .. "/sessions")
    local stream = assert(require("core.process_stream").start({node, system.getcwd() .. "/tests/fixtures/control-model.cjs", root}, {stderr = true}))
    local runtime = require "core.control_runtime"
    local machine_server = dofile("tests/fixtures/machine_server.lua")
    local machine
    local ffi = require "ffi"
    ffi.cdef [[
      void * __stdcall OpenProcess(unsigned long access, int inherit, unsigned long pid);
      int __stdcall TerminateProcess(void *process, unsigned int code);
      unsigned long __stdcall WaitForSingleObject(void *handle, unsigned long milliseconds);
      int __stdcall CloseHandle(void *handle);
    ]]
    local kernel = ffi.load("kernel32")
    local launches, raw_names = {}, {}
    local function wait(check, seconds)
      local deadline = system.get_time() + (seconds or 90)
      repeat
        for _, view in ipairs(terminal.open_views()) do
          view:update()
          -- A Pi that Anvil starts or resumes never shows the shell or its command.
          if view.pi_launch then launches[view.pi_launch.fresh and "new" or "resumed"] = true end
          local name = view:get_name()
          if not name:find("\u{03C0}", 1, true) then raw_names[#raw_names + 1] = name end
        end
        if check() then return true end
        coroutine.yield(0.02)
      until system.get_time() > deadline
      return false
    end
    local endpoint
    -- The test calls Anvil's MCP server as an External Agent does, so each call names the Project.
    local function call(name, args)
      args.project = core.root_project().path
      local done, result, failure
      http.post(endpoint.url .. "/mcp", "application/json", {jsonrpc = "2.0", id = 1,
        method = "tools/call", params = {name = name, arguments = args}}, {
        headers = {Authorization = "Bearer " .. endpoint.token},
        on_done = function(ok, err, body)
          failure = not ok and tostring(err) or body.error and body.error.message
          result, done = body and body.result, true
        end})
      test.ok(wait(function() return done end, 40), "MCP call timed out: " .. name)
      test.ok(not failure, failure)
      test.ok(not result.isError, result.content and result.content[1].text)
      return result.structuredContent
    end
    local source = panes.create {factory = function() return require("core.view")() end}
    local initial = {}
    for _, pane in ipairs(panes.ordered()) do initial[pane.id] = true end
    local ok, err = pcall(function()
      local port
      test.ok(wait(function() port = stream:read_line(); return port end, 30), "Scripted model did not start")
      local models = {providers = {["anvil-test"] = {baseUrl = "http://127.0.0.1:" .. port .. "/v1",
        api = "openai-completions", apiKey = "local-test", models = {{id = "scripted", name = "Scripted",
          reasoning = false, input = {"text"}, contextWindow = 32768, maxTokens = 1024,
          cost = {input = 0, output = 0, cacheRead = 0, cacheWrite = 0}}}}}}
      local file = assert(io.open(root .. "/agent/models.json", "wb")); file:write(json.encode(models)); file:close()
      runtime.start()
      test.ok(wait(function() return system.get_file_info(USERDIR .. "/control/" .. system.get_process_id() .. ".json") end, 10),
        "Editor control did not start")
      -- Each Pi registers Anvil's MCP server, which the Machine server opens.
      machine = machine_server.start(USERDIR, {core.root_project().path})
      endpoint = machine_server.wait_mcp(USERDIR, machine)
      local launched = call("pi_start", {cwd = root, provider = "anvil-test", model = "scripted", thinking = "off",
        task = "ANVIL_PARENT_TASK", request_id = "test-parent"})
      local ready
      test.ok(wait(function()
        ready = call("operation_read", {operation = launched.operation})
        return ready.status ~= "starting"
      end), "Pi did not connect")
      test.equal(ready.status, "ready", ready.error)
      local result
      test.ok(wait(function()
        result = call("agent_read", {terminal = ready.terminal, instance = ready.instance, task = ready.task})
        return result.status == "completed" or result.status == "failed" or result.status == "interrupted"
      end, 120), "Pi task did not finish")
      local report = assert(io.open(USERDIR .. "/terminal-sessions/" .. ready.terminal .. ".agent", "rb"))
      local original = report:read("*a")
      local executable = original:match("\nexe=([^\r\n]+)")
      report:close()
      test.ok(executable and common.path_equals(executable, pi), "The terminal did not run the selected Pi")
      local diagnostic = io.open(root .. "/model-error.txt", "rb")
      local detail = diagnostic and diagnostic:read("*a")
      if diagnostic then diagnostic:close() end
      test.equal(result.status, "completed", detail or result.error)
      test.equal(result.result, "ANVIL_PARENT_RESULT", detail)
      -- The parent ended its turn after pi_start. Only the child's reply to its initial task lets it continue to
      -- agent_send, so the second reply also proves that the first one arrived.
      local first, explicit
      test.ok(wait(function()
        local transcript = call("agent_transcript", {terminal = ready.terminal, instance = ready.instance,
          format = "json", limit = 100})
        first, explicit = {}, nil
        for _, message in ipairs(transcript.messages) do
          if message.custom_type == "anvil-reply" then
            if message.text:find("ANVIL_INITIAL_ANSWER", 1, true) then first[#first + 1] = message end
            if message.text:find("ANVIL_EXPLICIT_ANSWER", 1, true) then explicit = message end
          end
        end
        return explicit
      end, 120), "The parent did not receive both replies in its transcript")
      test.equal(#first, 1, "The reply to the initial task must arrive once")
      test.ok(first[1].reply_to and explicit.reply_to, "A reply must name its original request")
      test.ok(first[1].reply_to ~= explicit.reply_to, "Each reply must name its own request")
      test.equal(panes.active(), source, "An agent took the user's focus")
      local count = 0
      for _, pane in ipairs(panes.ordered()) do if not initial[pane.id] then count = count + 1 end end
      test.equal(count, 2, "The parent and child each need one visible Pane")
      -- A real Pi must reopen the same transcript, not merely receive a --session argument.
      local parent = panes.find(launched.pane).current_view
      local state, host = parent:get_state(), parent.session:stats().host_pid
      local conversation = assert(original:match("\nsession=([^\r\n]+)"))
      parent:end_session()
      local native = require "terminal_native"
      native.finish_close_commands()
      test.ok(wait(function() return system.process_state(host) == "ended" end, 30))
      local restored = panes.place(function() return terminal.from_state(state) end, {placement = "new"})
      test.ok(wait(function()
        local text = native.read_session_record(state.session_id)
        local saved = text and assert(load(text, "session record", "t", {}))()
        return saved and saved.agent_created and saved.recovery_agent ~= original and
          saved.recovery_agent:find("\nsession=" .. conversation .. "\n", 1, true)
      end, 45), "Pi did not reopen its saved conversation: " .. tostring(restored.launch_error))
      test.ok(wait(function() return not restored.pi_launch end, 45), "The resumed Pi stayed at Starting")
      test.equal(restored.agent_app, "pi")
      test.ok(launches.new and launches.resumed)
      -- A Tab Group's prompt wakes the unloaded Pi. Its conversation file must get each prompt exactly once, also when
      -- the Pi's shell and the Machine server end on the way.
      local storage = require "core.storage"
      local tab_groups = require "core.tab_groups"
      local function wake(prompt)
        local clock = os.date("*t")
        local group = test.ok(tab_groups.create({name = "Daily", prompt = prompt,
          wake = {minute = clock.hour * 60 + clock.min}}, {panes.pane_for_view(restored)}))
        group.since = os.time() - 86400 -- As if the user made the group yesterday.
        test.ok(core.save_workspace())
        return group
      end
      local function delivered(prompt)
        local file = assert(io.open(conversation, "rb")); local text = file:read("*a"); file:close()
        local count = 0
        for line in text:gmatch("[^\n]+") do
          if line:find('"custom_message"', 1, true) and line:find("anvil-wakeup", 1, true) and line:find(prompt, 1, true) then
            count = count + 1
          end
        end
        return count
      end
      local function waiting() return #((storage.load("wakeups", "state") or {}).pending or {}) end
      -- The first View of this session ended above. A session has one View when it unloads.
      panes.close(panes.pane_for_view(parent), {force = true})
      panes.focus(source)
      test.ok(wait(function() return not restored:unload_blocker() end, 30), "Pi did not become idle")
      test.ok(restored:unload())
      local first_group = wake("ANVIL_WAKE_ONE")
      test.ok(wait(function() return delivered("ANVIL_WAKE_ONE") > 0 and waiting() == 0 end, 90), "The prompt did not arrive: "
        .. common.serialize(storage.load("wakeups", "state") or {}))
      test.equal(panes.active(), source, "A Wakeup took the user's focus")
      test.ok(wait(function() return not restored:unload_blocker() end, 60), "Pi did not finish the prompt")
      test.ok(restored:unload())
      tab_groups.remove(first_group.id)
      wake("ANVIL_WAKE_TWO")
      test.ok(wait(function() return waiting() == 1 end, 30), "The second Wakeup did not run")
      -- The shell ends while Pi starts, and the server ends with it.
      test.ok(wait(function() return restored.state == "running" end, 60))
      machine_server.stop(machine)
      local process = kernel.OpenProcess(0x100001, 0, restored.session:stats().host_pid)
      test.ok(kernel.TerminateProcess(process, 99) ~= 0)
      kernel.CloseHandle(process)
      machine = machine_server.start(USERDIR, {core.root_project().path})
      test.ok(wait(function() return delivered("ANVIL_WAKE_TWO") > 0 and waiting() == 0 end, 150),
        "The prompt did not survive: " .. common.serialize(storage.load("wakeups", "state") or {}))
      wait(function() return false end, 8)
      test.equal(delivered("ANVIL_WAKE_ONE"), 1); test.equal(delivered("ANVIL_WAKE_TWO"), 1)
      test.equal(table.concat(raw_names, " | "), "")
    end)
    runtime.stop()
    machine_server.stop(machine)
    require("core.storage").clear("wakeups")
    for _, group in ipairs({table.unpack(panes.tab_groups)}) do require("core.tab_groups").remove(group.id) end
    -- Retain exact process handles before closing the Views. Pane Close is asynchronous;
    -- these disposable hosts must not outlive the test or keep its working folder locked.
    local hosts = {}
    for _, pane in ipairs(panes.ordered()) do
      if not initial[pane.id] then
        for _, view in ipairs(panes.views(pane)) do
          if view.session then
            local pid = view.session:stats().host_pid
            local handle = pid and pid > 0 and kernel.OpenProcess(0x100001, 0, pid)
            if handle ~= nil and handle then hosts[#hosts + 1] = {pid = pid, handle = handle} end
          end
        end
      end
    end
    for _, pane in ipairs(panes.ordered()) do if not initial[pane.id] then panes.close(pane, {force = true}) end end
    panes.close(source, {force = true})
    stream:cancel()
    local function hosts_exited()
      for _, host in ipairs(hosts) do if kernel.WaitForSingleObject(host.handle, 0) ~= 0 then return false end end
      return true
    end
    if not wait(hosts_exited, 5) then
      for _, host in ipairs(hosts) do
        if kernel.WaitForSingleObject(host.handle, 0) == 258 then
          core.log_quiet("Control test cleanup: ending retained test Terminal host pid=%d", host.pid)
          kernel.TerminateProcess(host.handle, 0)
        end
      end
    end
    local ended = wait(hosts_exited, 30)
    for _, host in ipairs(hosts) do kernel.CloseHandle(host.handle) end
    system.setenv("PI_CODING_AGENT_DIR", saved.agent or "")
    system.setenv("PI_CODING_AGENT_SESSION_DIR", saved.sessions or "")
    config.plugins.terminal.shell, config.plugins.terminal.prepare_session = saved.shell, saved.prepare
    config.plugins.terminal.prepare_pi = saved.prepare_pi
    if not ok then
      -- Keep failure evidence in the test log before cleanup.
      for _, name in ipairs {"model-error.txt"} do
        local file = io.open(root .. "/" .. name, "rb")
        if file then core.log_quiet("Control test: %s", file:read("*a")); file:close() end
      end
    end
    local removed, removal_error = test.remove_tree(root)
    assert(ok, err)
    test.ok(ended, "A test Terminal host did not exit")
    test.ok(removed, removal_error)
  end)
end)
