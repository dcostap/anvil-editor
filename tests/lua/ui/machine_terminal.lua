local common = require "core.common"
local config = require "core.config"
local core = require "core"
local fs = require "core.fs"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local panes = require "core.panes"
local Project = require "core.project"
local terminal = require "plugins.terminal"
local test = require "core.test"

test.describe("Pi Machine picker", function()
  test.it("asks before launch and uses the selected Machine", function()
    local projects, command = require "core.machine_project", require "core.command"
    local work, open = projects.work_machines, terminal.open
    local hosts = {{name = "Office", machine = "aaaa"}, {name = "Home", machine = "bbbb"}}
    local launched
    projects.work_machines = function() return hosts end
    terminal.open = function(options) launched = options; return true end
    local ok, err = pcall(function()
      test.ok(command.perform("terminal:open_pi_on_machine"))
      test.equal(core.active_view, core.global_prompt_bar)
      core.global_prompt_bar:exit(false)
      test.is_nil(launched)
      table.remove(hosts, 1)
      test.ok(command.perform_with_context("terminal:open_pi_on_machine", {placement = "new"}))
      test.equal(core.active_view, core.global_prompt_bar)
      test.is_nil(launched)
      core.global_prompt_bar:set_text("Home")
      core.global_prompt_bar:submit()
      test.equal(launched.host, "bbbb")
      test.equal(launched.placement, "new")
    end)
    if core.active_view == core.global_prompt_bar then core.global_prompt_bar:exit(false) end
    projects.work_machines, terminal.open = work, open
    assert(ok, err)
  end)
end)

test.describe("New Pi", function()
  test.it("runs here for a guest's PC, and on the Machine for the user's own PC", function()
    local projects, command, json = require "core.machine_project", require "core.command", require "core.json"
    local machine, own = string.rep("ab", 16), string.rep("cd", 16)
    local directory = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "reverse"
    local path = directory .. PATHSEP .. machine .. ".json"
    test.ok(common.mkdirp(directory))
    local function dialed(guest)
      local file = assert(io.open(path, "wb"))
      file:write(json.encode {version = 1, machine = machine, name = "Other", guest = guest})
      file:close()
    end
    local open, current, own_id, client = terminal.open, projects.current, projects.own_id, fs.machine
    local launched
    terminal.open = function(options) launched = options; return true end
    projects.own_id = function() return own end
    projects.current, fs.machine = projects.key(machine, "C:\\notes"), {}
    local ok, err = pcall(function()
      dialed(true)
      test.ok(command.perform("terminal:open_pi"))
      test.equal(launched.host, own)
      test.ok(launched.pi)
      test.is_nil(launched.cwd)
      dialed(nil)
      test.ok(command.perform("terminal:open_pi"))
      test.is_nil(launched.host)
      os.remove(path)
      test.ok(command.perform("terminal:open_pi"))
      test.is_nil(launched.host)
    end)
    terminal.open, projects.current, projects.own_id, fs.machine = open, current, own_id, client
    os.remove(path)
    assert(ok, err)
  end)
end)

-- Seam: Terminal Views in a Project process that uses a Machine. The Machine has its own user folder, so its
-- Terminal hosts write their records there, not in this process's user folder.
test.describe("Terminal on a Machine", function()
  local TIMEOUT = 30
  local ECHO_SHELL = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::WriteLine('ANVIL_ECHO_READY:' + ]]
    .. [[(Split-Path -Leaf (Get-Location).Path)); while ($true) { $l = [Console]::ReadLine(); if ($l -eq $null) { break }; ]]
    .. [[[Console]::WriteLine('ECHO:' + $l) }"]]

  local function wait_until(view, predicate, message)
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline do
      if view.session then view:service_session(true) end
      if predicate() then return end
      coroutine.yield(0.01)
    end
    test.fail(message)
  end

  local function text_of(view)
    return view.session and view.session:text_capture().text or ""
  end

  local function wait_text(view, expected)
    wait_until(view, function() return text_of(view):find(expected, 1, true) end,
      "Missing " .. expected .. ":\n" .. text_of(view))
  end

  -- The record that the Machine's host wrote, or nil.
  local function machine_record(context, id)
    local file = io.open(context.user .. PATHSEP .. "terminal-sessions" .. PATHSEP .. id .. ".lua", "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    local ok, record = pcall(load(text, "=record", "t", {}))
    return ok and record or nil
  end

  test.before_each(function(context)
    test.skip_if(PLATFORM ~= "Windows", "Terminal hosts use ConPTY")
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "mterm" .. math.floor(system.get_time() * 1000) % 1000000
    context.user = context.root .. PATHSEP .. "user"
    context.project = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.user))
    test.ok(common.mkdirp(context.project))
    context.projects, context.shell = core.projects, config.plugins.terminal.shell
    config.plugins.terminal.shell = ECHO_SHELL
    core.projects = { Project(context.project) }
    context.server, context.discovery = machine_server.start(context.user, { context.project })
    fs.use_machine(machine_server.discovery_path(context.user), { context.project })
    context.views = {}
  end)

  -- Waits until the Machine ended the shells of the closed Views. Closing sends the end to the Machine later.
  local function close_views(context)
    local alive, records = require("terminal_link").host_alive, {}
    for _, view in ipairs(context.views or {}) do
      records[#records + 1] = view.session_id and machine_record(context, view.session_id)
      view:on_close()
    end
    local deadline = system.get_time() + TIMEOUT
    for _, record in pairs(records) do
      while alive(record.host_pid, record.host_creation_time) and system.get_time() < deadline do
        coroutine.yield(0.01)
      end
      test.not_ok(alive(record.host_pid, record.host_creation_time), "The Machine kept a closed View's shell")
    end
  end

  test.after_each(function(context)
    close_views(context)
    -- The work folder of a shell on this PC is outside the test folder.
    if context.work then common.rm(context.work, true) end
    panes.reset_for_tests()
    fs.use_local()
    if context.projects then core.projects = context.projects end
    if context.shell then config.plugins.terminal.shell = context.shell end
    machine_server.stop(context.server)
    if context.root then test.ok(test.remove_tree(context.root)) end
  end)

  local function open(context, options)
    local view = terminal.TerminalView(options)
    context.views[#context.views + 1] = view
    return view
  end

  local function layout_request(context, method, params)
    params.project = context.project
    local err, result = fs.wait(fs.machine.request, fs.machine, method, params, nil)
    return result or err
  end

  test.it("follows the host layout, publishes a split and keeps edits across a remote close", function(context)
    local sync = require "core.shared_layout"
    local function request(method, params)
      return layout_request(context,method,params)
    end
    wait_until({},function() return fs.machine.state == "ready" end,"Machine not ready")
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "layout.txt", "on the host\n", nil, nil))
    test.equal(request("layout.set", {base=0, layout={groups={{file="layout.txt"}}, active=1}}).revision,1)
    local restored = core.workspace_restored
    core.workspace_restored = true
    local ok, err = pcall(function()
      sync.start(context.project)
      wait_until({},function() return sync.capture(context.project).active == 1 end,"Missing host file")
      local original = panes.active().current_view
      local buffer = original.buffer
      wait_until({},function() return buffer.lines[1] == "on the host\n" end,"File did not load")
      panes.split(panes.active(), "right", {factory=function() return require("core.editor")(buffer) end})
      local published
      wait_until({},function()
        published = request("layout.get", {})
        return published.revision == 2
      end,"Client did not publish the split")
      test.equal(published.layout.groups[1].axis,"x")
      test.equal(published.layout.active,2)
      local split = published.layout.groups[1]
      local second = panes.active().current_view
      split.a, split.b = split.b, split.a
      test.equal(request("layout.set", {base=2,layout=published.layout}).revision,3)
      wait_until({},function() return panes.active().current_view == original end,
        "Swapping two Panes of the same file lost their View identities")
      test.ok(panes.pane_for_view(second))
      buffer:insert(1,1,"unsaved")
      test.equal(request("layout.set",{base=3,layout={groups={},active=0}}).revision,4)
      test.not_ok(sync.apply(context.project,{groups={},active=0}))
      test.ok(panes.pane_for_view(original))
      test.ok(buffer.lines[1]:find("unsaved",1,true))
      buffer:undo()
      wait_until({},function() return #sync.capture(context.project).groups == 0 end,"Close did not reach this PC")
      -- Another PC reopened both Panes before this PC ran Reopen Closed Pane.
      test.ok(sync.apply(context.project,published.layout))
      local count = panes.count()
      test.ok(panes.reopen_last_closed())
      test.equal(panes.count(),count,"Reopen duplicated a shared Pane")
      test.ok(sync.apply(context.project,{groups={},active=0}))
      -- Open a live Terminal from the host layout, then close its Pane without replacing the shell.
      local host = open(context,{})
      wait_text(host,"ANVIL_ECHO_READY:project")
      local session = host.session_id
      local sessions = require "core.machine_terminal"
      wait_until(host,function()
        sessions.sessions(fs.machine,context.project)
        return sessions.listed(session)
      end,"The host did not list its Terminal")
      test.equal(request("layout.set",{base=4, layout={groups={{terminal=session}},active=1}}).revision,5)
      wait_until(host,function() return panes.active() and panes.active().current_view.session_id == session end,
        "Shared Terminal was not opened")
      local mirror = panes.active().current_view
      context.views[#context.views+1] = mirror
      wait_text(mirror,"ANVIL_ECHO_READY:project")
      test.equal(request("layout.set",{base=5,layout={groups={},active=0}}).revision,6)
      wait_until(host,function() return not panes.pane_for_view(mirror) end,"Remote Terminal close did not remove its Pane")
      test.ok(host:write_input("still-running\r"))
      wait_text(host,"ECHO:still-running")
    end)
    core.workspace_restored = restored
    assert(ok,err)
  end)

  test.it("publishes its layout when the Machine has none, so a later host restore follows it", function(context)
    local sync = require "core.shared_layout"
    local reply
    local function layout()
      reply = nil
      fs.machine:request("layout.get", {project=context.project}, nil, function(err, r) reply = r or err end)
      wait_until({}, function() return reply end, "Layout request timed out")
      return reply
    end
    wait_until({},function() return fs.machine.state == "ready" end,"Machine not ready")
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "live.txt", "live\n", nil, nil))
    test.equal(layout().revision, 0)
    panes.create {factory=function() return require("core.editor")(core.open_buffer(context.project .. PATHSEP .. "live.txt")) end}
    local restored = core.workspace_restored
    core.workspace_restored = true
    local ok, err = pcall(function()
      sync.start(context.project)
      wait_until({},function() return layout().revision == 1 end,"This PC did not publish the first layout")
      test.equal(reply.layout.groups[1].file,"live.txt")
    end)
    core.workspace_restored = restored
    assert(ok,err)
  end)

  -- A phone's New Pi loads the Project and opens a Pane before the first layout arrives. The live layout closes only
  -- restored Panes.
  test.it("keeps a Pane that opens before the first layout arrives", function(context)
    local sync = require "core.shared_layout"
    local reply
    local function layout()
      reply = nil
      fs.machine:request("layout.get", {project=context.project}, nil, function(err, r) reply = r or err end)
      wait_until({}, function() return reply end, "Layout request timed out")
      return reply
    end
    local function editor(name)
      test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. name, name .. "\n", nil, nil))
      return require("core.editor")(core.open_buffer(context.project .. PATHSEP .. name))
    end
    wait_until({},function() return fs.machine.state == "ready" end,"Machine not ready")
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "host.txt", "host\n", nil, nil))
    fs.machine:request("layout.set", {project=context.project, base=0, layout={groups={{file="host.txt"}}, active=1}},
      nil, function(err, r) reply = r or err end)
    wait_until({}, function() return reply end, "Layout request timed out")
    test.equal(reply.revision, 1)
    local stale = panes.create {factory=function() return editor("stale.txt") end}
    local restored = core.workspace_restored
    core.workspace_restored = true
    local ok, err = pcall(function()
      sync.start(context.project)
      local fresh = panes.create {factory=function() return editor("fresh.txt") end}
      wait_until({},function() return layout().revision == 2 end,"This PC did not publish its new Pane")
      test.ok(panes.contains(fresh), "The first layout closed a new Pane")
      test.not_ok(panes.contains(stale), "A restored Pane outside the live layout stayed")
      local files = {}
      for _, group in ipairs(reply.layout.groups) do
        local function walk(node) if node.axis then walk(node.a); walk(node.b) else files[node.file] = true end end
        walk(group)
      end
      test.ok(files["host.txt"] and files["fresh.txt"], "The published layout lost a Pane")
    end)
    core.workspace_restored = restored
    assert(ok,err)
  end)

  -- Returns a function that sends one request as another PC with its own device token.
  local function pair_device(context, code)
    local net, machine, json = require "net", require "machine", require "core.json"
    local address = assert(net.resolve_address("127.0.0.1"))
    test.equal(address:wait_until_resolved(5000), "success")
    local socket = assert(net.open_tcp(address, context.discovery.port))
    test.equal(socket:wait_until_connected(5000), "success")
    local decoder, id = machine.decoder(), 0
    local function call(method, params)
      id = id + 1
      test.ok(socket:write(machine.frame("request", id, json.encode {method = method, params = params})))
      local deadline = system.get_time() + TIMEOUT
      while system.get_time() < deadline do
        local kind, _, body = decoder:next()
        if kind then
          local reply = json.decode(body)
          return assert(reply.result, body)
        end
        decoder:feed(assert(socket:read(65536), "The Machine closed the connection"))
        coroutine.yield(0.01)
      end
      error("No reply to " .. method)
    end
    test.equal(call("hello", {protocol = 1, pair = code, name = "Laptop"}).level, "full")
    return call
  end

  test.it("keeps the host's saved Panes when only the host changed the shared layout", function(context)
    local sync = require "core.shared_layout"
    wait_until({}, function() return fs.machine.state == "ready" end, "Machine not ready")
    local function path(name) return context.project .. PATHSEP .. name end
    for _, name in ipairs {"a.txt", "b.txt", "c.txt"} do
      test.is_nil(fs.wait(fs.write, path(name), name .. "\n", nil, nil))
    end
    -- The host's last write is older than its Workspace, for example because the Machine refused a later one.
    test.equal(layout_request(context, "layout.set", {base = 0, layout = {groups = {{file = "a.txt"}}, active = 1}}).revision, 1)
    local err, pairing = fs.wait(fs.machine.request, fs.machine, "pairing.start", {level = "full"}, nil)
    test.is_nil(err)
    fs.use_local()
    local laptop = pair_device(context, pairing.code)
    local function layout() return laptop("layout.get", {project = context.project}) end
    local function editor(name) return function() return require("core.editor")(core.open_buffer(path(name))) end end
    local a = panes.create {factory = editor("a.txt")}
    local b = panes.split(a, "right", {factory = editor("b.txt")})
    local c = panes.create {factory = editor("c.txt")}
    local restored, userdir = core.workspace_restored, USERDIR
    core.workspace_restored = true
    USERDIR = context.user
    local ok, failure = pcall(sync.start, context.project)
    USERDIR = userdir
    ok, failure = pcall(function()
      assert(ok, failure)
      wait_until({}, function() return layout().revision >= 2 end, "The host did not publish its Panes")
      test.ok(panes.contains(a) and panes.contains(b) and panes.contains(c), "The old layout closed a saved Pane")
      test.equal(a.group, b.group, "The old layout broke a Pane Group")
      local state = layout()
      test.equal(#state.layout.groups, 2)
      -- The laptop closes c.txt. Only this Pane closes on the host, also when the host has a Pane that it could not
      -- publish.
      local d = panes.create {focus = false, factory = editor("b.txt")}
      wait_until({}, function() return #layout().layout.groups == 3 end, "The host did not publish its new Pane")
      state = layout()
      local groups = {}
      for _, group in ipairs(state.layout.groups) do if group.file ~= "c.txt" then groups[#groups + 1] = group end end
      laptop("layout.set", {project = context.project, base = state.revision, layout = {groups = groups, active = 1}})
      wait_until({}, function() return not panes.contains(c) end, "A close on another PC did not reach the host")
      test.ok(panes.contains(a) and panes.contains(b) and panes.contains(d))
    end)
    core.workspace_restored = restored
    assert(ok, failure)
  end)

  test.it("shows the rest of a layout and follows a session that returns under the same ID", function(context)
    local sync = require "core.shared_layout"
    wait_until({},function() return fs.machine.state == "ready" end,"Machine not ready")
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "kept.txt", "kept\n", nil, nil))
    -- A closed marker makes the Machine refuse the attach and omit the session from its list.
    local host = open(context, {})
    wait_text(host, "ANVIL_ECHO_READY:project")
    local gone = host.session_id
    test.equal(layout_request(context,"layout.set", {base=0, layout={groups={{axis="x", ratio=0.5, a={file="kept.txt"},
      b={terminal=gone}}}, active=2}}).revision, 1)
    local marker = context.user .. PATHSEP .. "terminal-sessions" .. PATHSEP .. gone .. ".closed"
    assert(io.open(marker, "wb")):close()
    local stale = terminal.from_state({cwd=context.project, shell=ECHO_SHELL, session_id=gone}, nil, "workspace")
    context.views[#context.views+1] = stale
    local pane = assert(panes.create { focus = false, factory = function() return stale end })
    wait_until(stale, function() return stale.state ~= "reconnecting" end, "The restored View did not end")
    test.not_ok(panes.contains(pane), "A restored View of a gone session kept its Pane")
    local restored = core.workspace_restored
    core.workspace_restored = true
    local ok, err = pcall(function()
      sync.start(context.project)
      wait_until({}, function() return panes.count() == 1 end, "A missing Terminal blocked the file")
      local editor = panes.active().current_view
      test.equal(sync.capture(context.project).groups[1].file, "kept.txt")
      assert(os.remove(marker))
      wait_until(host, function()
        test.equal(layout_request(context,"layout.get", {}).revision, 1, "A failed attach rewrote the Machine's layout")
        return panes.count() == 2
      end, "The session returned but its Pane did not")
      local mirror = panes.active().current_view
      context.views[#context.views+1] = mirror
      test.equal(mirror.session_id, gone)
      wait_text(mirror, "ANVIL_ECHO_READY:project")
      test.ok(panes.pane_for_view(editor))
      test.same(sync.capture(context.project), layout_request(context,"layout.get",{}).layout)
      mirror:detach_session()
      wait_until(host,function() return host:close_status().clients == 1 end,"The mirror did not detach")
    end)
    core.workspace_restored = restored
    assert(ok, err)
  end)

  test.it("restores the Machine layout before opening cached Terminal Panes", function(context)
    local sync = require "core.shared_layout"
    local host = open(context, {})
    wait_text(host, "ANVIL_ECHO_READY:project")
    local session = host.session_id
    local saved = {module="plugins.terminal", state={session_id=session, cwd=context.project}}
    local state = {version=1, panes={{id="pane-1",view=saved}},
      groups={{id="group-1",layout={kind="pane",pane_id="pane-1"}}}}
    local function load(t, id)
      local view = terminal.from_state(t.state,nil,"workspace",id)
      if view.terminal_view then context.views[#context.views+1] = view end
      return view
    end
    -- Without a shared revision the Workspace is still the fallback.
    sync.restore(context.project, state, load)
    local fallback = panes.active().current_view
    test.equal(fallback.session_id, session)
    wait_text(fallback, "ANVIL_ECHO_READY:project")
    fallback:detach_session()
    wait_until(host,function() return host:close_status().clients == 1 end,"The fallback did not detach")
    panes.reset_for_tests()
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "new.txt", "new\n", nil, nil))
    local shared = require("net").random_token():sub(1,32)
    state.panes[1].shared_id = shared
    local result = layout_request(context,"layout.set",{base=0, layout={groups={{pane=shared,file="new.txt"}},active=1}})
    test.equal(result.revision,1)
    local first = sync.restore(context.project, state, load)
    test.equal(panes.count(), 1)
    test.equal(sync.capture(context.project).groups[1].file,"new.txt")
    test.equal(first.revision,1)
    test.equal(host:close_status().clients, 1)
    -- If the saved Terminal was current, its local history must survive the change.
    local capture = {module="plugins.terminal", state={kind="text_capture",capture={text="local history"}}}
    local record = state.panes[1]
    record.history_views = {saved, capture}
    record.history = {{view_index=2}, {view_index=1}}
    record.history_index = 2
    sync.restore(context.project, state, load)
    test.equal(panes.count(),2,"A stale Terminal discarded its local history")
    test.equal(panes.ordered()[1].current_view.terminal_capture.text,"local history")
    test.ok(panes.validate())
    -- The shared layout leaves Snoozed Panes out. Each Terminal of a Snoozed Pane Group must still restore.
    state.panes = {{id="pane-1",shared_id=shared,view=saved}, {id="pane-2",view=capture}}
    state.groups = {{id="group-1",snoozed=true,layout={kind="split",axis="x",ratio=0.5,
      a={kind="pane",pane_id="pane-1"},b={kind="pane",pane_id="pane-2"}}}}
    sync.restore(context.project, state, load)
    local asleep = test.not_nil(panes.find("pane-1"), "A Terminal in a Snoozed Pane Group was lost")
    test.equal(asleep.current_view.session_id, session)
    test.ok(panes.is_snoozed(asleep))
    asleep.current_view:detach_session()
  end)

  test.it("does not publish an attach failure after a successful Terminal list", function(context)
    local sync, sessions = require "core.shared_layout", require "core.machine_terminal"
    local host = open(context, {})
    wait_text(host, "ANVIL_ECHO_READY:project")
    local id = host.session_id
    local path = context.project .. PATHSEP .. "new.txt"
    test.is_nil(fs.wait(fs.write,path,"open\n",nil,nil))
    local result = layout_request(context,"layout.set",{base=0,layout={groups={{terminal=id}},active=1}})
    test.equal(result.revision,1)
    wait_until(host,function()
      sessions.sessions(fs.machine,context.project)
      return sessions.listed(id)
    end,"Missing initial listing")
    local first = sync.restore(context.project,nil)
    local mirror = panes.active().current_view
    -- The attach thread cannot run until this coroutine yields.
    local marker = context.user .. PATHSEP .. "terminal-sessions" .. PATHSEP .. id .. ".closed"
    assert(io.open(marker,"wb")):close()
    local restored = core.workspace_restored
    core.workspace_restored = true
    local ok, failure = pcall(function()
      wait_until(mirror,function() return not panes.pane_for_view(mirror) end,"Failed mirror stayed open")
      local fresh = panes.create {factory=function() return require("core.editor")(core.open_buffer(path)) end}
      sync.start(context.project,first)
      wait_until(host,function()
        test.ok(panes.contains(fresh),"Retry closed a new local Pane")
        local current = layout_request(context,"layout.get",{})
        if current.revision == 1 then return false end
        test.equal(current.layout.groups[1].file,"new.txt")
        test.equal(current.layout.groups[2].terminal,id,"The attach failure deleted the shared Pane")
        return true
      end,"The new Pane did not reach the Machine")
      assert(os.remove(marker))
      wait_until(host,function() return panes.count() == 2 end,"The same layout did not recover")
      test.equal(panes.active(),fresh)
      local recovered = panes.ordered()[2].current_view
      test.equal(recovered.session_id,id)
      wait_text(recovered,"ANVIL_ECHO_READY:project")
      recovered:detach_session()
      wait_until(host,function() return host:close_status().clients == 1 end,"The mirror did not detach")
    end)
    core.workspace_restored = restored
    assert(ok,failure)
  end)

  test.it("runs its shell on the Machine, and closing the View ends that shell", function(context)
    local view = open(context, {})
    wait_text(view, "ANVIL_ECHO_READY:project")
    test.equal(view.state, "running")
    local id = view.session_id
    local record = machine_record(context, id)
    test.ok(record, "The Machine has no record of the session")
    test.ok(common.path_equals(record.project_path, context.project))
    test.is_nil(require("terminal_native").read_session_record(id), "This PC wrote a record of the Machine's session")

    test.ok(view:write_input("hello\r"))
    wait_text(view, "ECHO:hello")
    test.is_nil(view:move_refusal())

    local report = require "core.pane_report"
    local function listed()
      for _, item in ipairs(report.build().terminals or {}) do
        if item.id == id then return true end
      end
    end
    wait_until(view, listed, "The Machine did not list the session")
    view:on_close(true)
    test.not_ok(listed(), "Closing the last View left a stale session in the Sidebar report")
    wait_until(view, function()
      return not require("terminal_link").host_alive(record.host_pid, record.host_creation_time)
    end, "The Machine kept the closed shell")
  end)

  test.it("lets a Pi without a host Window open a Machine Project and move its live Pane there", function(context)
    local projects, json = require "core.machine_project", require "core.lsp.json"
    local runtime = require "core.control_runtime"
    local target = context.root .. PATHSEP .. "target"
    test.ok(common.mkdirp(target))
    fs.use_local()
    machine_server.stop(context.server)
    local state_file = assert(io.open(context.user .. "/appstate.lua", "wb"))
    state_file:write("return " .. common.serialize({recents = {context.project}}, {escape = true}))
    state_file:close()
    context.server = machine_server.start(context.user, {})
    fs.use_machine(machine_server.discovery_path(context.user), {context.project})
    wait_until({}, function() return fs.machine.state == "ready" end, "Machine not ready")
    local machine = fs.machine.machine
    local before, after = projects.key(machine, context.project), projects.key(machine, target)
    local saved, hosted, load_project, send = projects.current, system.is_hosted_surface, system.load_project, system.pane_request
    local loaded, sent = nil, {}
    system.is_hosted_surface = function() return true end
    system.load_project = function(path) loaded = path; return true end
    system.pane_request = function(route, path, text)
      sent[#sent + 1] = {path = path, request = assert(load("return " .. text, "request", "t", {}))()}
      return true
    end
    projects.current = before
    runtime.start()
    local discovery = USERDIR .. "/control/000000000.json"
    local ok, err = pcall(function()
      local view = open(context, {})
      local pane = panes.create {factory = function() return view end}
      wait_text(view, "ANVIL_ECHO_READY:project")
      local id = view.session_id
      local pid = machine_record(context, id).host_pid
      local file = assert(io.open(context.user .. "/machine/agents/" .. id .. ".json", "rb"))
      local ep = json.decode(file:read("*a")); file:close()
      local function tool(name, args, fails)
        local response
        require("core.http").post(ep.url .. "/mcp", "application/json", nil, {
          body = json.encode {jsonrpc="2.0", id=1, method="tools/call", params={name=name, arguments=args}},
          decode_json = false, headers = {Authorization = "Bearer " .. ep.token, ["Content-Type"] = "application/json"},
          on_done = function(success, _, body) response = success and json.decode(body).result or {} end,
        })
        wait_until({}, function() return response end, "No reply to " .. name)
        test.equal(response.isError, fails or false, response.content and response.content[1].text)
        return response.structuredContent
      end
      local state = tool("workspace_state", {})
      test.equal(state.caller_pane, pane.id)
      test.equal(state.project, context.project)
      test.is_nil(state.projects[target])
      tool("project", {action="open", path=target .. PATHSEP .. "missing", request_id="missing"}, true)
      test.is_nil(loaded)
      tool("project", {action="open", path=target, request_id="open"})
      test.equal(loaded, after)
      local listed = layout_request(context, "projects.list", {})
      local registered
      for _, entry in ipairs(listed.projects) do registered = registered or common.path_equals(entry.path, target) end
      test.ok(registered, "The Machine didn't register the new Project")
      test.ok(common.path_equals(machine_record(context, id).project_path, context.project))
      -- Stand in for the second Project process and the shell's delivery of the two Pane messages.
      file = assert(io.open(discovery, "wb"))
      file:write(json.encode {version=1, pid=system.get_process_id(), created=system.get_process_creation_time(),
        executable=EXEFILE, url="http://127.0.0.1:12345", token=string.rep("a",64), project=after}); file:close()
      test.ok(tool("workspace_state", {}).projects[target])
      tool("pane", {action="move", pane="other", target_project=target, request_id="wrong"}, true)
      tool("pane", {action="move", pane=pane.id, target_project=context.root, request_id="unloaded"}, true)
      test.equal(#sent, 0)
      tool("pane", {action="move", pane=pane.id, target_project=target, request_id="move"})
      test.equal(sent[1].path, after)
      projects.current, core.projects = after, {Project(target)}
      local perform = require("core.pane_transfer").perform
      test.ok(perform(sent[1].request))
      local moved = panes.active().current_view
      context.views[#context.views+1] = moved
      wait_until(moved, function() return sent[2] end, "No move confirmation")
      test.equal(sent[2].path, before)
      test.ok(perform(sent[2].request))
      test.not_ok(panes.find(pane.id))
      wait_until(moved, function() return moved.state == "running" end, "The moved Terminal did not attach")
      test.equal(moved.session_id, id)
      test.equal(machine_record(context, id).host_pid, pid)
      test.ok(common.path_equals(machine_record(context, id).project_path, target))
      file = assert(io.open(context.user .. "/machine/agents/" .. id .. ".json", "rb"))
      ep = json.decode(file:read("*a")); file:close()
      test.equal(tool("workspace_state", {}).caller_pane, panes.pane_for_view(moved).id)
      test.ok(moved:write_input("still here\r"))
      wait_text(moved, "ECHO:still here")
    end)
    runtime.stop()
    os.remove(discovery)
    projects.current, system.is_hosted_surface, system.load_project, system.pane_request = saved, hosted, load_project, send
    test.ok(ok, err)
  end)

  test.it("adopts host IDs without replacing a dirty editor from an older Workspace", function(context)
    local sync = require "core.shared_layout"
    local path = context.project .. PATHSEP .. "old.txt"
    test.is_nil(fs.wait(fs.write,path,"old\n",nil,nil))
    local view = require("core.editor")(core.open_buffer(path))
    local pane = panes.create {factory=function() return view end}
    wait_until({},function() return view.buffer.lines[1] == "old\n" end,"File did not load")
    test.ok(sync.apply(context.project,{groups={{file="old.txt"}},active=1}))
    test.is_nil(sync.capture(context.project).groups[1].pane,"The client minted an ID for a legacy server layout")
    view.buffer:insert(1,1,"edit")
    local id = require("net").random_token():sub(1,32)
    test.ok(sync.apply(context.project,{groups={{pane=id,file="old.txt"}},active=1}))
    test.equal(panes.active(),pane)
    test.equal(pane.current_view,view)
    test.equal(sync.capture(context.project).groups[1].pane,id)
    test.is_nil(fs.wait(fs.write,context.project .. PATHSEP .. "next.txt","next\n",nil,nil))
    test.ok(sync.apply(context.project,{groups={{pane=id,file="next.txt"}},active=1}))
    test.equal(panes.active(),pane)
    test.equal(panes.back(pane),view)
    test.ok(view.buffer:is_dirty())
    view.buffer:undo()
  end)

  test.it("reuses a Snoozed Pane when its mirror reopens", function(context)
    local sync = require "core.shared_layout"
    local id = require("net").random_token():sub(1,32)
    local state = {groups={{pane=id,file="wake.txt"}},active=1}
    test.is_nil(fs.wait(fs.write,context.project .. PATHSEP .. "wake.txt","ok\n",nil,nil))
    test.ok(sync.apply(context.project,state))
    local pane = panes.active()
    panes.snooze(pane)
    test.is_nil(fs.wait(fs.write,context.project .. PATHSEP .. "awake.txt","changed\n",nil,nil))
    state.groups[1].file = "awake.txt"
    test.ok(sync.apply(context.project,state))
    test.equal(panes.active(),pane,"Reopen created another copy of the Snoozed Pane")
    test.not_ok(panes.is_snoozed(pane))
  end)

  test.it("ends a Terminal shown by two copies of one shared Pane", function(context)
    local first = open(context,{})
    wait_text(first,"ANVIL_ECHO_READY:project")
    local pane = require("net").random_token():sub(1,32)
    first:bind_shared_pane(pane)
    local sessions = require "core.machine_terminal"
    wait_until(first,function()
      sessions.sessions(fs.machine,context.project)
      return sessions.listed(first.session_id)
    end,"Missing session in host layout")
    test.ok(require("core.shared_layout").apply(context.project,{groups={{pane=pane,terminal=first.session_id}},active=1}))
    local mirror = panes.active().current_view
    context.views[#context.views+1] = mirror
    wait_text(mirror,"ANVIL_ECHO_READY:project")
    wait_until(first,function() return first:close_status().clients == 2 end,"Missing mirror")
    test.equal(first:close_status().views,1,"Attach counted a known mirror as a separate View")
    local independent = open(context,{session_id=first.session_id})
    wait_text(independent,"ANVIL_ECHO_READY:project")
    wait_until(first,function()
      local status = first:close_status()
      return status.clients == 3 and status.views == 2
    end,"The host lost the separate View")
    independent:detach_session()
    wait_until(first,function()
      local status = first:close_status()
      return status.clients == 2 and status.views == 1
    end,"The host counted a mirror as another View")
    local record = machine_record(context,first.session_id)
    first:on_close(true)
    wait_until(mirror,function()
      return not require("terminal_link").host_alive(record.host_pid,record.host_creation_time)
    end,"Closing the shared Pane kept the shell running")
  end)

  test.it("waits for the Sidebar to clear the saved Snooze on shared reopen", function(context)
    local storage, snoozed = require "core.storage", require "core.snoozed_panes"
    local sync = require "core.shared_layout"
    local view = open(context,{})
    wait_text(view,"ANVIL_ECHO_READY:project")
    local pane = panes.create {factory=function() return view end}
    local state = sync.capture(context.project)
    test.ok(storage.save("sidebar","snoozes",{[view.session_id]=os.time()+600}))
    panes.snooze(pane)
    local old, requested = system.pane_request
    system.pane_request = function(route,path,text)
      local r = require("core.json").decode(text)
      requested = route == "sidebar" and path == require("core.machine_project").root_key(context.project) and
        r.path == path and r.action == "snooze" and r.until_time == nil and r.session == view.session_id
      return true
    end
    local ok, applied = pcall(sync.apply,context.project,state)
    system.pane_request = old
    storage.clear("sidebar","snoozes")
    test.ok(ok,applied)
    test.ok(requested,"Reopen left a saved Snooze behind")
    test.not_ok(applied,"Reopen did not wait for the saved Snooze removal")
    test.ok(sync.apply(context.project,state))
    snoozed.check()
    test.not_ok(panes.is_snoozed(pane))
  end)

  test.it("keeps the live grid when a remote View attaches before layout", function(context)
    local first = open(context,{})
    wait_text(first,"ANVIL_ECHO_READY:project")
    test.ok(first.session:resize(117,31,8,16))
    test.ok(first:write_input("sized\r"))
    wait_text(first,"ECHO:sized")
    local id = first.session_id
    first:detach_session()
    wait_until({},function()
      local record = machine_record(context,id)
      return record and record.attached == false
    end,"The original View did not detach")
    local restored = open(context,{session_id=id})
    wait_text(restored,"ECHO:sized")
    local grid = restored.session:snapshot(nil,false)
    test.equal(grid.cols,117,"Attach replaced the live grid with the placeholder width")
    test.equal(grid.row_count,31)
    local controller = open(context,{session_id=id})
    wait_text(controller,"ECHO:sized")
    test.ok(controller.session:take_control())
    wait_until(restored,function() return restored:close_status().viewer end,"Controller did not take control")
    wait_until(controller,function() return not controller:close_status().viewer end,"Controller did not receive control")
    test.ok(controller.session:resize(103,29,8,16))
    wait_until(restored,function() return restored.session:snapshot(nil,false).cols == 103 end,"Missing host resize")
    controller:detach_session()
    wait_until(restored,function() return restored:close_status().clients == 1 end,"Controller did not detach")
    require("terminal_native")._break_transport_for_tests(restored.session)
    wait_until(restored,function() local s=restored:close_status(); return s.attach_count == 2 and not s.replaying end,"Reconnect failed")
    test.equal(restored.session:snapshot(nil,false).cols,103,"Reconnect before layout replaced the host grid")
    -- The first real layout happens to match the View's original placeholder.
    restored.size.x, restored.size.y = restored.cols * restored.cell_width, restored.rows * restored.cell_height
    while select(1,restored:cell_geometry()) < restored.cols do restored.size.x = restored.size.x + 1 end
    while select(2,restored:cell_geometry()) < restored.rows do restored.size.y = restored.size.y + 1 end
    restored:sync_geometry()
    wait_until(restored,function()
      grid = restored.session:snapshot(nil,false)
      return grid.cols == restored.cols and grid.row_count == restored.rows
    end,"The first real layout did not resize the restored screen")
  end)

  test.it("says that it reconnects while its Machine is away, in the View and its Tab", function(context)
    local tab = require "core.tab"
    local view = open(context, {})
    wait_text(view, "ANVIL_ECHO_READY:project")
    local pane = panes.create {factory = function() return view end}
    test.is_nil(view:connection_notice())
    test.is_nil(tab.describe(pane).terminal.notice)

    machine_server.stop(context.server)
    wait_until(view, function() return view:connection_notice() end, "The View does not say that it reconnects")
    test.ok(view:connection_notice():find("Reconnecting", 1, true))
    test.equal(tab.describe(pane).terminal.notice, view:connection_notice())
    -- The test has no window. Record the text that the View draws.
    local drawn, saved = {}, {}
    for _, name in ipairs {"draw_text", "draw_text_known_bounds", "draw_text_cells", "draw_rect", "draw_rounded_rect"} do
      saved[name], renderer[name] = renderer[name], function() end
    end
    renderer.draw_text = function(_, text) drawn[text] = true end
    local ok, err = pcall(view.draw, view)
    for name, fn in pairs(saved) do renderer[name] = fn end
    assert(ok, err)
    test.ok(drawn[view:connection_notice()], "The View does not show the notice")

    context.server = machine_server.start(context.user, { context.project })
    wait_until(view, function() return view.state == "running" end, "The View did not attach again")
    test.is_nil(view:connection_notice())
    test.is_nil(tab.describe(pane).terminal.notice)
    test.ok(view:write_input("back\r"))
    wait_text(view, "ECHO:back")
  end)

  test.it("types the path of a copy on the Machine for a dropped file", function(context)
    local view = open(context, {})
    wait_text(view, "ANVIL_ECHO_READY:project")
    local source = context.root .. PATHSEP .. "here" .. PATHSEP .. "shot.png"
    test.ok(common.mkdirp(common.dirname(source)))
    local file = assert(io.open(source, "wb"))
    file:write("picture bytes\0\255")
    file:close()

    test.ok(view:on_drop({ files = { source }, text = "" }))
    -- The shell shows the typed path before Enter. Its lines can wrap.
    local function flat() return (text_of(view):gsub("[\r\n]", "")) end
    wait_until(view, function() return flat():find("shot.png", 1, true) end, "No path was typed:\n" .. text_of(view))
    test.ok(view:write_input("\r"))
    local path
    wait_until(view, function()
      path = flat():match('ECHO:"?(.-shot%.png)')
      return path
    end, "The shell did not read the path:\n" .. text_of(view))
    test.ok(path:find("anvil-pastes", 1, true), "The path must name the Machine's copy, not this PC's file: " .. path)
    local copy = io.open(path, "rb")
    test.ok(copy, "The Machine has no file at " .. path)
    test.equal(copy:read("*a"), "picture bytes\0\255")
    copy:close()
    common.rm(common.dirname(path), true)
  end)

  local function open_links(context)
    local path = context.root .. PATHSEP .. "sample.jpg"
    test.ok(canvas.new(8, 6, { 40, 100, 180, 255 }, true):save_image(path, "jpg"))
    local file = assert(io.open(path, "rb"))
    local bytes = file:read("*a")
    file:close()
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "fire.jpg", bytes, nil, nil))
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "natives.rs", "a\nb\nc\nd\n", nil, nil))
    local view = open(context, { shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; ]]
      .. [[$root=([uri]((Get-Location).Path+'\')).AbsoluteUri; $link=$e+']8;;'; $end=$link+[char]7+' '; ]]
      .. [[[Console]::Write($link+'https://example.test'+[char]7+'web'+$end+]]
      .. [[$link+$root+'fire.jpg'+[char]7+'image'+$end+]]
      .. [[$link+$root+'natives.rs#L2-L3'+[char]7+'source'+$end+'done'); [Console]::ReadLine()"]] })
    wait_text(view, "web image source done")
    return view
  end

  test.it("shows an OSC 8 file link when the Machine answers under a still pointer", function(context)
    local image = context.project .. PATHSEP .. "fire.jpg"
    local source = context.project .. PATHSEP .. "natives.rs"
    local view = open_links(context)
    view:hover_point_at(1, 0)
    test.equal(view.hover_point and view.hover_point.uri, "https://example.test")
    view:hover_point_at(5, 0)
    test.is_nil(view.hover_point)
    wait_until({}, function() return view.hover_point end, "The file link still needs another mouse move")
    test.ok(common.path_equals(view.hover_point.path, image))
    test.equal(view.cursor, "hand")
    view:hover_point_at(11, 0)
    test.ok(view.hover_point and common.path_equals(view.hover_point.path, source), "The line range hid the source link")
    test.ok(view:activate_point_of_interest(view.hover_point, { placement = "new" }))
    local editor = core.active_view
    test.ok(common.path_equals(editor.buffer.abs_filename, source))
    wait_until({}, function() return not editor.buffer:is_loading() end, "The Machine did not load the source")
    test.is_nil(editor.buffer.load_error)
    test.same(editor:get_selection_state().selections, {2, 1, 3, 2})
    core.buffer_registry:remove(editor.buffer, true)
  end)

  test.it("opens an image on the first click before the Machine answers", function(context)
    local view = open_links(context)
    test.ok(panes.place(function() return view end, { placement = "current" }))
    local x, y = view.position.x + 7 + view.cell_width * 5, view.position.y + 7
    view:on_mouse_moved(x, y, 0, 0)
    view:on_mouse_pressed("left", x, y, 1)
    view:on_mouse_released("left", x, y)
    wait_until({}, function() return core.active_view.image end, "The first click did not open the image")
    test.ok(common.path_equals(core.active_view.path, context.project .. PATHSEP .. "fire.jpg"))
    test.same({core.active_view.image:get_size()}, {8, 6})
  end)

  test.it("offers to open or download a Machine's file from its link's right-click menu", function(context)
    local menu = require "core.context_menu"
    local view = open_links(context)
    test.ok(panes.place(function() return view end, { placement = "current" }))
    -- Output of the shell clears the hover, so each wait hovers again.
    wait_until({}, function()
      view:hover_point_at(11, 0)
      return view.hover_point
    end, "The Machine did not confirm the link")
    local x, y = view.position.x + 7 + view.cell_width * 11, view.position.y + 7
    view:on_mouse_pressed("right", x, y, 1)
    test.ok(menu.is_open(), "The link has no menu")
    test.same(menu.labels(), { "natives.rs", "-", "Open at line 2 in Anvil", "Download and Show in Explorer" })
    test.ok(menu.choose("Open at line 2 in Anvil"))
    local editor = core.active_view
    test.ok(common.path_equals(editor.buffer.abs_filename, context.project .. PATHSEP .. "natives.rs"))
    wait_until({}, function() return not editor.buffer:is_loading() end, "The Machine did not load the source")
    core.buffer_registry:remove(editor.buffer, true)
  end)

  test.it("opens a saved Terminal Text link on the first attempt and keeps the latest line", function(context)
    local path = context.project .. PATHSEP .. "play.log"
    test.is_nil(fs.wait(fs.write, path, "a\nb\nc\n", nil, nil))
    local capture = terminal.TerminalTextCaptureView(nil, {
      root = context.project, text = "report", links = { { { col1 = 1, col2 = 7, uri = "play.log#L2" } } },
    })
    test.ok(panes.place(function() return capture end, { placement = "current" }))
    test.ok(capture:activate_point_of_interest(capture:line_links(1)[1]), "The first activation failed")
    wait_until({}, function() return core.active_view ~= capture end, "The link did not open the log")
    local editor = core.active_view
    test.ok(editor ~= capture and common.path_equals(editor.buffer.abs_filename, path))
    test.equal(core.open_file(path, { line = 3 }), editor)
    wait_until({}, function() return not editor.buffer:is_loading() end, "The log did not load")
    test.same(editor:get_selection_state().selections, {3, 1, 3, 1})
    core.buffer_registry:remove(editor.buffer, true)
  end)

  test.it("does not take focus back when the Machine confirms an old link", function(context)
    local path = context.project .. PATHSEP .. "report.txt"
    test.is_nil(fs.wait(fs.write, path, "report\n", nil, nil))
    local capture = terminal.TerminalTextCaptureView(nil, {root = context.project, text = "report"})
    test.ok(panes.place(function() return capture end, {placement = "current"}))
    test.ok(capture:activate_point_of_interest({uri = "report.txt"}))
    local other = open(context, {})
    test.ok(panes.place(function() return other end, {placement = "new"}))
    require("core.machine_folders").wait(context.project)
    test.equal(core.active_view, other)
    test.is_nil(core.buffer_registry:find(path))
  end)

  test.it("opens Terminal Text with links to the Machine's files", function(context)
    test.is_nil(fs.wait(fs.write, context.project .. PATHSEP .. "main.odin", "a\nb\nc\n", nil, nil))
    local view = open(context, {})
    test.ok(panes.place(function() return view end, { placement = "current" }), "The Terminal has no Pane")
    wait_text(view, "ANVIL_ECHO_READY:project")
    test.ok(view:write_input(" main.odin:3\r"))
    wait_text(view, "ECHO: main.odin:3")
    local errors, error_log = {}, core.error
    core.error = function(fmt, ...) errors[#errors + 1] = string.format(fmt, ...) end
    local ok, opened = pcall(view.open_text_capture, view)
    core.error = error_log
    test.ok(ok, opened)
    test.ok(opened, "Terminal Text did not open: " .. tostring(errors[1]))
    local capture = panes.active().current_view
    test.equal(tostring(capture), "TerminalTextCaptureView")
    local ready
    capture:prepare_points_of_interest(function(found) ready = found end)
    wait_until({}, function() return ready ~= nil end, "Terminal Text did not find its file locations")
    test.ok(ready)
    local location_list = require "core.file_location_list"
    local target
    for _, point in ipairs(location_list.points(capture.text_capture_data.file_locations)) do
      if common.path_equals(point.path, context.project .. PATHSEP .. "main.odin") then target = point end
    end
    test.ok(target, "The Machine's file is not a link")
    test.equal(target.target_line, 3)
    capture:on_close()
  end)

  test.it("opens a localhost link of the Machine through a port forward", function(context)
    local net = require "net"
    local view = open(context, {})
    wait_until({}, function() return fs.machine.state == "ready" end, "The Machine did not connect")
    -- The program on the Machine. The Machine is this PC in the test, so the forward takes another local port.
    local address = assert(net.resolve_address("127.0.0.1"))
    test.equal(address:wait_until_resolved(5000), "success")
    local listener, port
    for i = 1, 128 do
      port = 49152 + (math.floor(system.get_time() * 1000) + i * 131) % 16384
      listener = not net.port_listening(port) and net.create_server(address, port)
      if listener then break end
    end
    test.ok(listener, "No free port")
    local opened, open_in_system = nil, common.open_in_system
    common.open_in_system = function(target) opened = target; return true end
    local ok, result = pcall(view.activate_uri, view, "http://localhost:" .. port .. "/app")
    common.open_in_system = open_in_system
    require("core.machine_ports").stop(fs.machine)
    listener:close()
    test.ok(ok, result)
    test.ok(result)
    local local_port = tonumber(tostring(opened):match("^http://localhost:(%d+)/app$"))
    test.ok(local_port and local_port ~= port, "The browser got " .. tostring(opened))
  end)

  test.it("says that a dropped folder cannot go to the Machine", function(context)
    local view = open(context, {})
    local folder = context.root .. PATHSEP .. "here" .. PATHSEP .. "folder"
    test.ok(common.mkdirp(folder))
    local warnings, warn = {}, core.warn
    core.warn = function(fmt, ...) warnings[#warnings + 1] = string.format(fmt, ...) end
    local ok, dropped = pcall(view.on_drop, view, { files = { folder }, text = "" })
    core.warn = warn
    test.ok(ok, dropped)
    test.equal(#warnings, 1)
    test.ok(warnings[1]:find("folder", 1, true) and not warnings[1]:find("MiB", 1, true), warnings[1])
  end)

  test.it("gives the Machine this PC's clipboard text before a right-click reaches the program", function(context)
    -- The Machine runs on this PC in the test, so both share one clipboard. This PC's text comes from a stub; only the
    -- Machine can put it on the real clipboard. Another program reads it, because SDL keeps its own copy while this
    -- process owns the clipboard.
    local get_clipboard, previous = system.get_clipboard, system.get_clipboard()
    local function clipboard_of_other_program()
      local pipe = io.popen([[powershell.exe -NoProfile -Command "[Console]::OutputEncoding = ]]
        .. [[[Text.Encoding]::UTF8; [Console]::Write((Get-Clipboard -Raw))"]])
      local text = pipe:read("*a")
      pipe:close()
      return (text:gsub("\r\n", "\n"))
    end
    local ok, err = pcall(function()
      local view = open(context, {})
      wait_text(view, "ANVIL_ECHO_READY:project")
      system.set_clipboard("before")
      system.get_clipboard = function() return "this PC's text\nsecond line ñ" end
      local events, clipboard_at_press = {}, nil
      view.send_mouse = function(_, action, button)
        if action == "press" then clipboard_at_press = clipboard_of_other_program() end
        events[#events + 1] = action .. " " .. button
      end
      view.position.x, view.position.y = 0, 0
      view.snapshot.mouse_tracking = true
      test.ok(view:on_mouse_pressed("right", 20, 30))
      test.ok(view:on_mouse_released("right", 20, 30))
      wait_until(view, function() return #events == 2 end, "The program did not get the right-click")
      test.same(events, {"press right", "release right"})
      test.equal(clipboard_at_press, "this PC's text\nsecond line ñ", "The program got the click before the clipboard")
    end)
    system.get_clipboard = get_clipboard
    system.set_clipboard(previous or "")
    assert(ok, err)
  end)

  test.it("closes a busy session without a question while another device shows it, and keeps its shell", function(context)
    -- The shell's child process keeps the session busy.
    config.plugins.terminal.shell = [[cmd.exe /d /c ping -n 600 127.0.0.1]]
    local first = open(context, {})
    -- ping prints its target when it runs.
    wait_text(first, "127.0.0.1")
    wait_until(first, function() return first:close_status().busy == true end,
      "The session does not report busy")
    local second = open(context, { session_id = first.session_id })
    local function clients(view) return view.session and view:close_status().clients end
    wait_until(second, function() return clients(first) == 2 and clients(second) == 2 end,
      "The Views do not count two devices")

    local approved = false
    first:can_close(function() approved = true end)
    test.ok(approved, "The close asked a question")
    -- Layout sync identifies the second connection while another View's close decision is pending.
    local pane = require("net").random_token():sub(1,32)
    first:bind_shared_pane(pane)
    second:bind_shared_pane(pane)
    wait_until(second,function() return first:close_status().views == 1 end,"The mirror did not bind")
    first:on_close()
    table.remove(context.views, 1)
    wait_until(second, function() return clients(second) == 1 end, "The other device lost the shell")
    test.equal(second.state, "running")
  end)

  test.it("traces the hostname shell through selection of an unattached session", function(context)
    local other = open(context, {})
    wait_text(other, "ANVIL_ECHO_READY:project")
    local id = other.session_id
    other:detach_session()
    config.plugins.terminal.shell = "cmd.exe /d /q"
    local shell = assert(terminal.open { placement = "new", focus = true })
    context.views[#context.views + 1] = shell
    wait_until(shell, function() return shell.state == "running" end, "cmd did not attach")
    test.ok(shell:write_input("hostname\r"))
    wait_text(shell, assert(os.getenv("COMPUTERNAME")))
    local hostname = shell.session_id
    local sidebar = require("core.sidebar_view")(function(action, _, target)
      test.equal(action, "select_terminal")
      test.ok(require("core.pane_requests").perform(common.serialize({action="terminal_focus", session=target})))
    end)
    local function refresh()
      local report = require("core.pane_report").build()
      sidebar:set_model({{row_id=1,id=1,path=context.project,state="ready",window_id=1,
        terminals=report.terminals or {},panes=report},windows={{id=1,selected_project=1}}}, 1)
      return report
    end
    local function row(target)
      for _, item in ipairs(sidebar.rows) do
        if item.terminal and item.terminal.id == target or item.tab and item.tab.terminal
            and item.tab.terminal.session == target then return item end
      end
    end
    wait_until(shell, function()
      refresh()
      return require("core.machine_terminal").listed(hostname) and row(id) and row(hostname)
    end, "Missing rows before selection")
    sidebar:activate_row(row(id), false)
    local selected = panes.active().current_view
    context.views[#context.views + 1] = selected
    wait_text(selected, "ANVIL_ECHO_READY:project")
    test.equal(selected.session_id, id)
    local report = refresh()
    test.ok(require("core.machine_terminal").listed(hostname), "Session missing from Machine list")
    test.contains(report.held or {}, hostname)
    test.is_nil(row(hostname), "The Sidebar listed an idle session in Pane history")
    local reply
    fs.machine:request("terminal.list", { project = context.project }, nil, function(err, result)
      reply = err and {} or result.sessions
    end)
    wait_until(selected, function() return reply end, "Machine did not reply")
    local ids = {}
    for _, session in ipairs(reply) do ids[#ids + 1] = session.id end
    test.contains(ids, hostname)
    test.ok(panes.back())
    test.equal(panes.active().current_view.session_id, hostname)
    wait_text(panes.active().current_view, assert(os.getenv("COMPUTERNAME")))
  end)

  test.it("lists the Machine's sessions that no Pane shows, and opens them", function(context)
    local view = open(context, {})
    wait_text(view, "ANVIL_ECHO_READY:project")
    test.ok(view:write_input("before\r"))
    wait_text(view, "ECHO:before")
    local id = view.session_id
    -- The shell keeps running on the Machine.
    view:detach_session()

    local listed
    wait_until(view, function()
      for _, item in ipairs(require("core.pane_report").build().terminals or {}) do
        if item.id == id then listed = item end
      end
      return listed
    end, "The Pane report does not list the Machine's session")
    test.equal(listed.state, "running")

    local opened = assert(terminal.open_session(id))
    context.views[#context.views + 1] = opened
    wait_text(opened, "ECHO:before")
    test.is_nil(terminal.open_session(string.rep("0", 32)), "A session that the Machine does not list opened")
    local record = assert(machine_record(context, id))
    opened:on_close(true)
    test.not_ok(require("core.machine_terminal").listed(id), "The closed session can still be selected")
    wait_until(opened, function()
      return not require("terminal_link").host_alive(record.host_pid, record.host_creation_time)
    end, "Closing the reattached View kept its shell running")
  end)

  test.it("keeps an opened session's Pane until its host reports that no command runs", function(context)
    local ids = {}
    for i = 1, 2 do
      local view = open(context, {})
      wait_text(view, "ANVIL_ECHO_READY:project")
      ids[i] = view.session_id
      view:detach_session()
    end
    wait_until(context.views[1], function()
      local listed = 0
      for _, item in ipairs(require("core.pane_report").build().terminals or {}) do
        if item.id == ids[1] or item.id == ids[2] then listed = listed + 1 end
      end
      return listed == 2
    end, "The Pane report does not list both sessions")

    -- The Sidebar opens each session in the current Pane. The first one can run Pi, so it must keep its Pane.
    local first = assert(terminal.open_session(ids[1]))
    context.views[#context.views + 1] = first
    test.is_nil(first.busy, "The host reported its state too early for this check")
    local second = assert(terminal.open_session(ids[2]))
    context.views[#context.views + 1] = second
    test.equal(panes.pane_for_view(first).current_view, first, "The second session replaced the first")
    test.ok(panes.pane_for_view(second) ~= panes.pane_for_view(first))
    -- A View ends its shell on the Machine only after it attached.
    wait_text(first, "ANVIL_ECHO_READY")
    wait_text(second, "ANVIL_ECHO_READY")
    first:on_close(true)
    second:on_close(true)
  end)

  test.it("starts a new shell on the Machine when the restored session is gone", function(context)
    local gone = string.rep("0", 32)
    local stale = terminal.from_state({cwd=context.project, shell=ECHO_SHELL, session_id=gone}, nil, "workspace")
    context.views[#context.views+1] = stale
    local pane = assert(panes.create { focus = false, factory = function() return stale end })
    wait_until(stale,function() return stale.state ~= "reconnecting" end,"The restored View did not end")
    test.not_equal(stale.state, "failed", "A restored View of a gone session stayed as a failed placeholder")
    test.is_nil(stale.session, "A cached Workspace revived a closed shared Terminal")
    test.not_ok(panes.contains(pane), "A restored View of a gone session kept its Pane")
    local view = terminal.from_state { cwd = context.project, shell = ECHO_SHELL, session_id = gone }
    context.views[#context.views + 1] = view
    wait_text(view, "ANVIL_ECHO_READY:project")
    test.ok(view.session_id and view.session_id ~= gone)
    test.equal(view:get_state().session_id, view.session_id)
  end)

  -- New Pi for a guest: the Project is on another PC, and the shell runs here in a work folder.
  test.it("does not replace an unavailable saved host with the Project Machine", function(context)
    local host = string.rep("c", 32)
    local view = terminal.from_state({host = host, cwd = context.project}, nil, "workspace")
    context.views[#context.views + 1] = view
    test.equal(view.state, "failed")
    test.equal(view:get_state().host, host)
    test.is_nil(view.session)
    test.not_ok(view:restart())
  end)

  test.it("opens a saved capture's first localhost link after its host connects", function(context)
    local client, projects = require "core.machine_client", require "core.machine_project"
    local pair, done, record
    fs.machine:request("pairing.start", {level = "full"}, nil, function(_, reply) pair = reply end)
    wait_until({}, function() return pair end, "No pairing code")
    local host = fs.machine.machine
    client.pair("127.0.0.1", context.discovery.port, pair.code, "Laptop", function(err, path)
      done, record = true, not err and path
    end)
    wait_until({}, function() return done end, "Pairing did not finish")
    test.not_nil(record)
    fs.use_local()
    local own, browser, opened = projects.own_id, common.open_in_system
    projects.own_id = function() return "feedbeef" end
    common.open_in_system = function(url) opened = url; return true end
    local capture = terminal.TerminalTextCaptureView(nil, {text = "link", host = host})
    local ok, err = pcall(function()
      capture:activate_point_of_interest({uri = "http://localhost:7532/notes"})
      wait_until({}, function() return opened and opened:match("/notes$") end, "First link never opened")
    end)
    capture:on_close()
    projects.own_id, common.open_in_system = own, browser
    os.remove(record)
    assert(ok, err)
  end)
  test.it("runs a shell on this PC for the Project on another Machine, with the Project key", function(context)
    local machine_project = require "core.machine_project"
    local id_file = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "id"
    local made_id = not machine_project.own_id()
    if made_id then
      common.mkdirp(USERDIR .. PATHSEP .. "machine")
      local file = assert(io.open(id_file, "wb"))
      file:write(string.rep("b", 32))
      file:close()
    end
    local own, key = machine_project.own_id(), machine_project.key(string.rep("a", 32), context.project)
    local previous = machine_project.current
    machine_project.current = key
    local function local_project(id)
      local text = require("terminal_native").read_session_record(id)
      local loaded, record = pcall(load(text or "", "=record", "t", {}))
      return loaded and type(record) == "table" and record.project_path or nil
    end
    local ok, err = pcall(function()
      local view = open(context, { host = own, shell = ECHO_SHELL })
      context.work = view.launch_options.cwd
      wait_text(view, "ANVIL_ECHO_READY:")
      -- The View runs Pi in its new shell.
      wait_text(view, "ECHO:pi")
      test.equal(view.host, own)
      local id = view.session_id
      test.equal(local_project(id), key, "This PC's record must name the Project key")
      test.is_nil(machine_record(context, id), "The Machine has a record of this PC's session")
      test.not_ok(text_of(view):find("ANVIL_ECHO_READY:project", 1, true), "The shell started in the Project's folder")
      test.ok(view:get_name():find("My PC \u{2192} ", 1, true), view:get_name())
      test.ok(view:move_refusal(), "The View can move to another Project")

      -- A localhost link belongs to this PC's shell, not the Project's Machine.
      local browser, urls = common.open_in_system, {}
      common.open_in_system = function(url) urls[#urls + 1] = url; return true end
      local linked, link_err = pcall(function()
        local url = "http://localhost:7532/notes"
        view:activate_uri(url)
        local capture = terminal.TerminalTextCaptureView(view, {text = url})
        capture:activate_point_of_interest({uri = url})
        capture:on_close()
        test.same(urls, {url, url})
      end)
      common.open_in_system = browser
      assert(linked, link_err)

      -- The View stays out of the Machine's layout, and a drop types this PC's path.
      local pane = assert(panes.create { focus = false, factory = function() return view end })
      for _, group in ipairs(require("core.shared_layout").capture(context.project).groups) do
        test.not_ok(common.serialize(group):find(id, 1, true), "The layout lists this PC's Terminal")
      end
      test.is_nil(pane.shared_id)
      local source = context.root .. PATHSEP .. "here.txt"
      local file = assert(io.open(source, "wb"))
      file:write("x")
      file:close()
      test.ok(view:on_drop({ files = { source }, text = "" }))
      test.ok(view:write_input("\r"))
      wait_until(view, function()
        local flat = text_of(view):gsub("[\r\n]", "")
        return flat:find("ECHO:" .. source, 1, true) or flat:find("ECHO:\"" .. source, 1, true)
      end, "The shell did not read this PC's path:\n" .. text_of(view))
      test.not_ok(text_of(view):find("anvil-pastes", 1, true), "The drop went to the Machine")

      -- The Workspace and the Sidebar keep the host.
      test.equal(view:get_state().host, own)
      view:detach_session()
      local opened = assert(terminal.open_session(id))
      context.views[#context.views + 1] = opened
      test.equal(opened.host, own)
      wait_text(opened, "ECHO:")
      test.equal(local_project(id), key, "A claim wrote another Project over the key")
    end)
    machine_project.current = previous
    if made_id then os.remove(id_file) end
    if not ok then error(err, 0) end
  end)

  test.it("shows why the Machine did not start the shell", function(context)
    local view = open(context, { cwd = context.project .. PATHSEP .. "missing" })
    wait_until(view, function() return view.state == "failed" end, "The start did not fail: " .. tostring(view.state))
    test.ok(view.launch_error and view.launch_error ~= "")
    test.is_nil(view.session)
  end)
end)
