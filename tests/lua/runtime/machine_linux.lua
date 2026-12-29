-- Opt in with the Linux binary and the folder containing Linux's pi and node.
local exe, tools = os.getenv("ANVIL_TEST_WSL_MACHINE"), os.getenv("ANVIL_TEST_WSL_TOOLS")
if not exe or not tools then return end
local test = require "core.test"
local json = require "core.json"
local MachineClient = require "core.machine_client"
local core = require "core"
local fs = require "core.fs"
local machine_project = require "core.machine_project"
local Project = require "core.project"
local servers = dofile("tests/fixtures/machine_server.lua")

test.describe("Windows to WSL Machine", function()
  test.after_each(function(ctx)
    servers.stop(ctx.local_server)
    if ctx.shell then ctx.shell:close() end
    for _, buffer in ipairs(ctx.buffers or {}) do
      core.buffer_registry:release(buffer, ctx)
      core.buffer_registry:remove(buffer, true)
    end
    if ctx.projects then
      if ctx.tree then
        require("core.panes").reset_for_tests()
        core.active_view = ctx.active
        require("core.machine_folders").clear()
        require("core.project_files").invalidate(core.root_project().path)
      end
      core.projects = ctx.projects
      machine_project.current = nil
      fs.use_local()
    end
    if ctx.client then ctx.client:close() end
    if ctx.record then os.remove(ctx.record) end
    if ctx.host and ctx.host:running() then
      ctx.host:write("stop\n")
      ctx.host:wait(10000, .01)
    end
  end)

  test.it("pairs, reads a Linux Project and controls a Pi without a Window", function(ctx)
    ctx.host = assert(process.start({"wsl.exe", "-d", "Ubuntu", "--exec", "env", "PATH=" .. tools .. ":/usr/bin:/bin",
      "python3", "tests/fixtures/linux_machine.py", exe, "--windows", os.getenv("ANVIL_TEST_WSL_ADDRESS") or "127.0.0.1"}))
    local line, deadline = "", system.get_time() + 30
    repeat
      line = line .. (ctx.host:read_stdout(4096) or "")
      coroutine.yield(.05)
    until line:find("\n") or not ctx.host:running() or system.get_time() >= deadline
    test.ok(line:find("\n"), "No WSL fixture: " .. (ctx.host:read_stderr(1024) or ""))
    local host = json.decode(line)
    local function await(start)
      local reply
      start(function(...) reply = table.pack(...) end)
      local limit = system.get_time() + 20
      while not reply and system.get_time() < limit do coroutine.yield(.01) end
      test.ok(reply, "No reply from Linux")
      return table.unpack(reply, 1, reply.n)
    end
    -- WSL may not have forwarded the newly opened loopback port yet.
    local err, path
    deadline = system.get_time() + 20
    repeat
      err, path = await(function(done) MachineClient.pair(host.address, host.port, host.code, "Windows", done) end)
      if not err or err.code ~= "offline" then break end
      coroutine.yield(.1)
    until not ctx.host:running() or system.get_time() >= deadline
    test.is_nil(err)
    ctx.record = path
    ctx.client = MachineClient.new(path)
    local function call(method, params)
      return await(function(done) ctx.client:request(method, params, nil, done) end)
    end
    local list_error, list = call("projects.list", {})
    test.is_nil(list_error)
    local root = list.projects[1].path
    test.equal(root:sub(1, 1), "/")
    local _, _, text = call("files.read", {path = root .. "/A.txt"})
    test.equal(text, "Hello Linux")
    ctx.projects, ctx.buffers = core.projects, {}
    local key = machine_project.key(ctx.client.machine, root)
    local own
    ctx.local_server, own = servers.start(USERDIR, {})
    test.equal(machine_project.pi_host(key), own.machine)
    -- Load the real Pi extension on Windows. Only Linux has A.txt and the Bash working folder.
    local runner = assert(process.start({os.getenv("ANVIL_TEST_NODE") or "node", "tests/fixtures/paired_pi.cjs",
      DATADIR .. "\\tools\\agent-sessions\\pi-device.cjs"}, {env = {
      ANVIL_TERMINAL_PROJECT = key, ANVIL_TERMINAL_AGENT_REPORT = USERDIR .. "\\terminal-sessions\\test.agent"}}))
    local limit = system.get_time() + 30
    while runner:running() and system.get_time() < limit do coroutine.yield(.05) end
    if runner:running() then runner:kill(); test.fail("Paired Remote Tools did not finish") end
    test.equal(runner:returncode(), 0, runner:read_stderr(4096))
    core.projects = {Project(machine_project.use(key))}
    test.equal(core.root_project().path, root)
    test.equal(core.root_project().name, "Test Project")
    test.ok(fs.on_machine(root .. "/A.txt"))
    test.not_ok(require("core.file_ops").trashes(true))
    test.not_ok(pcall(io.open, root .. "/A.txt", "rb"))
    local function open(file)
      local buffer = core.buffer_registry:retain(core.open_buffer(file), ctx)
      table.insert(ctx.buffers, buffer)
      local limit = system.get_time() + 15
      while buffer:is_loading() and system.get_time() < limit do coroutine.yield(.01) end
      test.not_ok(buffer:is_loading())
      return table.concat(buffer.lines)
    end
    test.equal(open(root .. "/A.txt"), "Hello Linux\n")
    test.equal(open("a.txt"), "lowercase\n")
    local list_err, files = fs.wait(fs.list, root, false)
    test.is_nil(list_err)
    for _, file in ipairs(files) do test.not_ok(file:find("\\", 1, true), file) end
    local dir_err, entries = fs.wait(fs.list_dir, root)
    test.is_nil(dir_err)
    for _, item in ipairs(entries) do test.not_ok(item.name:find("\\", 1, true), item.name) end
    local tree = assert(require("plugins.filetree").new(root))
    ctx.tree, ctx.active = tree, core.active_view
    require("core.panes").create {factory = function() return tree end}
    core.active_view = tree
    local function entry(name)
      local limit = system.get_time() + 15
      repeat
        tree:update()
        for _, row in ipairs(tree:build_entries(false)) do if row.text == name then return row end end
        coroutine.yield(.02)
      until system.get_time() > limit
      test.fail("Missing File Tree entry: " .. name .. " under " .. tree.current_dir .. ": " .. table.concat(tree.buffer.lines))
    end
    tree.buffer:set_selection(entry("sub").line, 1)
    test.ok(tree:open_item())
    test.equal(entry("plan.md").abs, root .. "/sub/plan.md")
    test.equal(require("core.common").relative_path(root, root .. "/sub/plan.md"), "sub/plan.md")
    local last = #tree.buffer.lines
    tree.buffer:insert(last, #tree.buffer.lines[last], "\nmade/new.md")
    tree:sync_meta()
    local plan, why = tree:plan_changes()
    test.not_nil(plan, why)
    test.ok(await(function(done) tree:apply_plan(plan, done) end))
    local stat_err, info = fs.wait(fs.stat, {root .. "\\made\\new.md"})
    test.is_nil(stat_err)
    test.equal(info[1].type, "file")
    local ops = require "core.file_ops"
    test.ok(ops.move(root .. "\\made\\new.md", root .. "\\made\\NEW.md"))
    test.ok(ops.delete({root .. "\\made\\NEW.md"}, false))
    test.is_nil(ops.info(root .. "/made/NEW.md"))
    ctx.shell = assert(require("terminal_native").new {remote = true, cols = 80, rows = 24, cell_width = 8, cell_height = 16})
    local remote = require("core.machine_terminal").connect(ctx.client, ctx.shell, nil,
      {project = root, cwd = root, shell = "", scrollback_lines = 1000})
    local function wait_for(check, reason)
      local limit = system.get_time() + 30
      repeat
        ctx.shell:update()
        if check() then return end
        coroutine.yield(.02)
      until remote.error or system.get_time() > limit
      test.fail(remote.error or reason)
    end
    local function screen_has(marker)
      local text = {}
      for _, row in ipairs(ctx.shell:snapshot().rows or {}) do
        for _, run in ipairs(row.text_runs or {}) do text[#text + 1] = run.text end
      end
      return table.concat(text):find(marker, 1, true)
    end
    wait_for(function() return remote.carrying and screen_has("$") end, "Linux shell did not attach")
    ctx.shell:write("v=kept; printf 'before:%s\\n' $v\r")
    wait_for(function() return screen_has("before:kept") end, "Linux shell did not run the command")
    local epoch = ctx.client.epoch
    ctx.host:write("restart\n")
    wait_for(function() return ctx.client.epoch ~= epoch and remote.carrying and screen_has("before:kept") end,
      "Windows did not recover the screen after restart")
    ctx.shell:write("printf 'after:%s\\n' $v\r")
    wait_for(function() return screen_has("after:kept") end, "Windows did not reattach to the same shell")
    ctx.shell:close()
    ctx.shell = nil
    local failure, pi = call("pi.new", {project = root})
    test.is_nil(failure)
    local target = {project = root, terminal = pi.terminal}
    local connected
    deadline = system.get_time() + 40
    repeat
      local read_error, _, bytes = call("agent_read", target)
      connected = not read_error and json.decode(bytes).connected
      if not connected then coroutine.yield(.1) end
    until connected or system.get_time() > deadline
    test.ok(connected, "Pi did not report to the Linux server")
    local close_error, result = call("terminal.close", target)
    test.is_nil(close_error)
    test.equal(result.status, "closed")
  end)
end)
