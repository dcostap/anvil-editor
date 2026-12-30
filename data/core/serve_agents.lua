-- Anvil's MCP server: one loopback endpoint of the Machine server for all its Projects. Each running Pi gets a
-- Terminal credential in `USERDIR/machine/agents`. Other local clients, such as the stdio bridge, use the owner
-- credential in `USERDIR/machine/mcp.json`. Never export a credential.
local core = require "core"
local agent_name = require "core.agent_name"
local common = require "core.common"
local json = require "core.lsp.json"
local net = require "net"
local agents = require "core.machine_agents"
local M = {}
-- An open Pi keeps its old extension until it reloads.
local RELOAD = "Reload Pi to use this here"

-- Writes a credential file, so a reader never sees half of it.
local function publish(path, value)
  local file = assert(io.open(path .. ".tmp", "wb")); file:write(json.encode(value)); file:close()
  assert(system.replace_file(path .. ".tmp", path))
end

-- `open_ids` lists the Terminal Session records without a closed marker.
function M.new(server, live_record, open_ids, saved_session, wakeup_terminal)
  -- One Control for each Project, keyed by its path. It holds the Project's Pi conversations.
  local controls, registered = {}, {}
  local pending = {}
  local directory = USERDIR .. "/machine/agents"
  net.private_directory(directory)
  local function control_of(project)
    local key = common.path_compare_key(project)
    if controls[key] then return controls[key] end
    local control = require("core.control").new(project)
    control.headless = true
    control.chat_receipt = function(terminal, instance, receipt)
      local item = pending[receipt.id]
      if item and item.terminal == terminal and item.instance == instance then
        pending[receipt.id] = nil
        item.finish(receipt.status == "accepted", receipt.error or "Pi refused the reply")
      end
    end
    control.chat_post = function(terminal, instance, message)
      local record = live_record(terminal)
      if record and common.path_equals(record.project_path, project) then server.chat_post(project, terminal, instance, message) end
    end
    controls[key] = control
    return control
  end
  -- The listener opens in the server's first thread step, because it waits for the loopback address.
  local hub
  local function open_hub()
    local ok, opened = pcall(require("core.control_server").open, nil, {
      terminal_editor = server.terminal_editor,
      -- A Project of a running Terminal, or a Project that this Machine serves.
      control = function(project)
        local root = controls[common.path_compare_key(project)] and project or server.project_root(project)
        return root and control_of(root)
      end,
      project_of = function(caller)
        local item = registered[caller]
        return item and item.control.project
      end,
      tick = function() for _, control in pairs(controls) do control:tick() end end,
    })
    if not ok then return server.log("Machine server cannot open Anvil's MCP server: %s", tostring(opened)) end
    hub = opened
    publish(USERDIR .. "/machine/mcp.json", {version = 1, url = hub.url, token = hub.token,
      pid = system.get_process_id(), created = system.get_process_creation_time()})
    server.log("Machine server opened Anvil's MCP server at %s", hub.url)
  end
  local function forget(id, item)
    hub:remove_client(item.endpoint.token)
    item.control.peers[id] = nil
    os.remove(directory .. "/" .. id .. ".json")
    registered[id] = nil
  end
  local function observe(record)
    if not hub then return end
    local id, project = record.session_id, record.project_path
    local item = registered[id]
    if item and common.path_equals(item.control.project, project) then return item end
    if item then forget(id, item) end
    local ep = hub:add_client(id)
    publish(directory .. "/" .. id .. ".json", ep)
    item = {control = control_of(project), endpoint = ep}
    registered[id] = item
    return item
  end
  server.chat_recipients = function(project, recipients)
    local now = system.get_time()
    for _, control in pairs(controls) do
      if common.path_equals(control.project, project) then
        for terminal, peer in pairs(control.peers) do
          if now - peer.seen < 10 then
            recipients[#recipients + 1] = {name = agent_name.for_terminal(terminal), terminal = terminal,
              instance = peer.instance}
          end
        end
      end
    end
  end
  server.chat_deliver = function(project, target, request, text, answer_time, options, finish)
    local record, item = live_record(target.terminal), registered[target.terminal]
    assert(record and item and common.path_equals(record.project_path, project)
      and common.path_equals(item.control.project, project), "The original Pi conversation is not connected")
    local control = item.control
    local peer = control.peers[target.terminal]
    assert(not options.queue or peer and peer.shares_draft, RELOAD)
    control:queue_agent_command(target, {action = "human", id = request, instance = target.instance,
      text = text, answer_time = answer_time, queue = options.queue, literal = options.literal})
    pending[request] = {terminal = target.terminal, instance = target.instance, finish = finish,
      control = control, deadline = system.get_time() + 10}
  end
  core.add_thread(function()
    if os.getenv("ANVIL_CONTROL") ~= "0" then open_hub() end
    local next_check = 0
    while true do
      if hub then hub:poll() end
      if system.get_time() >= next_check then
        for id, delivery in pairs(pending) do
          local peer = delivery.control.peers[delivery.terminal]
          if not peer or peer.instance ~= delivery.instance or system.get_time() >= delivery.deadline then
            if peer then peer.commands[id] = nil end
            pending[id] = nil
            delivery.finish(false, delivery.late or "Pi did not confirm this reply. Check the original conversation before retrying.")
          end
        end
        -- A locally opened Terminal need not attach through the Machine service.
        for _, id in ipairs(open_ids()) do
          if not registered[id] then
            local record = live_record(id)
            if record then observe(record) end
          end
        end
        for id, item in pairs(registered) do
          local record = live_record(id)
          if not record or not common.path_equals(record.project_path, item.control.project) then forget(id, item) end
        end
        next_check = system.get_time() + 2
      end
      -- Pi exchanges every half second and holds its request open between exchanges. A new connection waits at
      -- most one idle step. Poll fast only while a request is in progress.
      coroutine.yield(hub and hub:active() and .02 or .1)
    end
  end)
  -- The live record of `params.terminal` when it is in `params.project` and `client` may reach that Project: a served
  -- Project, or the key of a Project on another Machine with a Pi here (`session_key`). Local MCP can know more.
  local function reachable(client, params)
    local record = type(params.terminal) == "string" and live_record(params.terminal)
    if not record or type(params.project) ~= "string" or not common.path_equals(record.project_path, params.project)
        or not (server.project_root(params.project) or server.session_key(client, params.project)) then
      return nil
    end
    return record
  end
  -- The Project that `client` may fold on this desktop, and whose sessions here it may resume, or nil.
  local function desktop_project(client, project)
    return server.project_root(project) or server.session_key(client, project)
  end
  -- The Project of `params.terminal`, which `client` may snooze or close on this desktop. A loaded Project on another
  -- Machine also shows Terminals of that Machine, and access to its key covers only the sessions here. Returns nothing
  -- after it sends the error.
  local function terminal_project(client, id, params)
    local root = desktop_project(client, params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    if not server.project_root(root) and not (type(params.terminal) == "string" and saved_session(params.terminal, root)) then
      return server.fail(client, id, "not_found", "This Project has no such Terminal Session here")
    end
    return root
  end
  local function call(method, client, id, args)
    local record = reachable(client, args)
    if not record then
      return server.fail(client, id, "not_found", "This Project has no such running Terminal Session")
    end
    if os.getenv("ANVIL_CONTROL") == "0" then return server.fail(client, id, "disabled", "Agent control is disabled") end
    if (client.agent_pending or 0) >= 16 then return server.fail(client, id, "busy", "Too many agent requests") end
    client.agent_pending = (client.agent_pending or 0) + 1
    core.add_thread(function()
      local function finish(ok, value, code)
        client.agent_pending = client.agent_pending - 1
        if client.dead then return end
        if ok then server.reply(client, id, {result = {}}, json.encode(value))
        else server.fail(client, id, code or "not_connected", value or "Pi is not connected") end
      end
      local ok, err = pcall(function()
        local item = observe(record)
        if not item then return finish(false, "Anvil's MCP server is not open yet") end
        local deadline = system.get_time() + 2
        while not item.control.peers[args.terminal] and system.get_time() < deadline and not client.dead do coroutine.yield(.05) end
        if not item.control.peers[args.terminal] then return finish(false) end
        if client.dead then return finish(false) end
        local control = item.control
        -- Pi started another conversation in this Terminal. A device then shows the new one.
        local current = control.peers[args.terminal].instance
        if args.instance ~= nil and args.instance ~= current then
          return finish(false, string.format("Instance %s is not this Terminal's current Pi conversation (%s)",
            tostring(args.instance), current), "replaced")
        end
        local sender = "machine:" .. (client.device or "owner") .. "/" .. tostring(args.sender or "local"):sub(1, 128)
        -- A Pi of this Machine, for example the caller of `pi_start` with a task. Its Project can differ from the
        -- Project process that sends for it.
        local origin_id = not client.device and args.sender or nil
        local origin = origin_id and registered[origin_id]
        local info = args.sender_info
        if type(info) == "table" then
          info.terminal = args.sender
          if origin then info.project = origin.control.project_key end
          info.machine = client.device and (client.name or client.device) or nil
          info.other_project = info.machine ~= nil or info.project ~= control.project_key
        end
        args.sender, args.sender_info = nil, nil
        -- Device-only transcript options, not part of the MCP tool.
        local images = method == "agent_transcript" and args.images == true
        local background, draft = args.background, args.draft == true
        local subagent, subagents = args.subagent, args.subagents
        args.images, args.background, args.draft, args.subagent, args.subagents = nil, nil, nil, nil, nil
        -- An older Pi ignores this, so its reply has no `subagent`, and the View does not take it for that conversation.
        assert(subagent == nil or type(subagent) == "string" and #subagent <= 64 and subagent:match("^[%w_%-]+$"), "Invalid subagent")
        local value = control:call(method, args, sender, info)
        -- The sending Pi gets an explicit reply, as for its own `agent_send`.
        local peer = origin and origin.control.peers[origin_id]
        if method == "agent_send" and peer and hub and type(value) == "table" and value.task then
          hub:follow_reply({terminal = origin_id, instance = peer.instance, control = origin.control},
            {terminal = value.terminal, instance = value.instance, control = control, project = control.project_key,
              other_project = control ~= origin.control}, value.task)
        end
        if method == "agent_transcript" then
          local query = value
          query.options.images = images or nil
          query.options.draft = draft or nil
          query.options.subagent = subagent
          if type(subagents) == "number" and subagents >= 0 and subagents % 1 == 0 then query.options.subagents = subagents end
          if type(background) == "string" and #background <= 15 and (background == "" or background:match("^bg%-%d+$")) then
            query.options.background = background
          end
          repeat
            value = control:transcript_read(query)
            if not value then coroutine.yield(.05) end
          until value or client.dead
          control:cancel_transcript(query)
        elseif method == "agent_wait" then
          local until_time = system.get_time() + (args.timeout_ms or 30000) / 1000
          repeat
            value = control:wait_result(args, until_time)
            if not value then coroutine.yield(.1) end
          until value or client.dead
        end
        finish(true, value)
      end)
      if not ok then finish(false, tostring(err)) end
    end)
  end
  local methods = {}
  for method in pairs(agents.methods) do methods[method] = function(...) return call(method, ...) end end
  methods["editor.call"] = function(client, id, params)
    if not client.reverse or client.reverse ~= client.device then
      return server.fail(client, id, "forbidden", "Editor calls need a Work Permission through its Reverse Dial")
    end
    local root = server.project_root(params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    local name, args = params.tool, params.arguments
    if not agents.editor_methods[name] then return server.fail(client, id, "not_supported", "Unsupported editor tool") end
    if type(params.caller) ~= "string" or #params.caller ~= 32 or not params.caller:match("^[0-9a-f]+$") then
      return server.fail(client, id, "invalid_request", "Invalid caller Terminal ID")
    end
    if type(args) ~= "table" or args.project ~= nil or args.target_project ~= nil then
      return server.fail(client, id, "invalid_request", "The editor call must stay in this Project")
    end
    if name == "open_file" then
      if type(args.path) ~= "string" then return server.fail(client, id, "invalid_path", "Name a file") end
      local path, code, message, disk = server.check_path(common.is_absolute_path(args.path) and args.path or root .. PATHSEP .. args.path)
      if not path then return server.fail(client, id, code, message) end
      if not common.path_belongs_to(path, root) then return server.fail(client, id, "outside_project", "File outside this Project") end
      if not common.path_belongs_to(disk, require("machine").final_path(server.disk_path(root))) then
        return server.fail(client, id, "outside_project", "File outside this Project")
      end
      args.path = disk
    end
    if not hub then return server.fail(client, id, "disabled", "Agent control is disabled") end
    if client.editor_pending then return server.fail(client, id, "busy", "An editor request is pending") end
    client.editor_pending = true
    hub:editor_call(root, name, args, function(ok, value)
      client.editor_pending = nil
      if client.dead then return end
      if not ok then return server.fail(client, id, "failed", value) end
      if name == "workspace_state" then value.projects = nil end
      server.reply(client, id, {result = {}}, json.encode(value))
    end, function() return client.dead end, "work:" .. client.device .. ":" .. params.caller)
  end
  -- Starts Pi in the Project `root`, or revives its Terminal `revive`. A Project that is not loaded loads without focus
  -- first. `done(ok, result, code)` runs once, when the shell is ready, unless `dead()`. Without a loaded Project, no
  -- Window can load one, and the code is "no_window".
  local function start(root, revive, dead, done)
    if not hub then return done(false, "Agent control is disabled", "disabled") end
    core.add_thread(function()
      local function editor(project, name, args)
        local answered, ok, value
        hub:editor_call(project, name, args, function(a, b) answered, ok, value = true, a, b end, dead)
        while not answered and not dead() do coroutine.yield(.05) end
        return ok, value
      end
      -- One request ID for every try, so a try whose reply was lost does not open a second Pane.
      local request = net.random_token()
      local function open()
        if revive then return editor(root, "terminal", {action = "revive", terminal = revive, request_id = request}) end
        return editor(root, "terminal_start", {cwd = root, executable = "pi", request_id = request})
      end
      local ok, result = open()
      if dead() then return end
      -- Only a Project without a desktop Window loads. Another failure is the answer.
      if not ok and not tostring(result):find("not loaded", 1, true) then return done(false, tostring(result), "failed") end
      if not ok then
        local endpoints
        hub:discover({}, function(found) endpoints = found end)
        while not endpoints do coroutine.yield(.05) end
        if not endpoints[1] then return done(false, "Open Anvil on the desktop first", "no_window") end
        -- One that hangs, or an Anvil without the shell, cannot load a Project. Another one can.
        local loading, err
        for _, endpoint in ipairs(endpoints) do
          loading, err = editor(endpoint.project, "project", {action = "open", path = root, request_id = net.random_token()})
          if loading or dead() then break end
        end
        if dead() then return end
        if not loading then return done(false, tostring(err), "not_loaded") end
        local deadline = system.get_time() + 20
        repeat
          coroutine.yield(.5)
          ok, result = open()
        until ok or dead() or system.get_time() > deadline
        if dead() then return end
        if not ok then return done(false, "The Project did not open on the desktop", "not_loaded") end
      end
      local deadline = system.get_time() + 30
      while ok and result.status == "starting" and system.get_time() < deadline and not dead() do
        coroutine.yield(.2)
        ok, result = editor(root, "operation_read", {operation = result.operation})
      end
      if dead() then return end
      if not ok or result.status ~= "ready" then
        return done(false, (not ok and result or result.error) or "The Terminal did not start", "failed")
      end
      done(true, result)
    end)
  end
  local function start_terminal(client, id, params, revive)
    -- A new Terminal starts in a folder of this Machine. A saved one can be a Pi for another Machine's Project.
    local root = revive and desktop_project(client, params.project) or server.project_root(params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    if revive and not saved_session(params.terminal, root) then
      return server.fail(client, id, "not_found", "This Project has no such Terminal Session")
    end
    start(root, revive and params.terminal, function() return client.dead end, function(ok, result, code)
      if client.dead then return end
      if not ok then return server.fail(client, id, code == "no_window" and "not_loaded" or code, result) end
      if revive then
        return server.reply(client, id, {result = {terminal = result.terminal, pi = result.pi == true}})
      end
      server.log("Machine server started Pi in Terminal %s for %s", result.terminal, client.device or "owner")
      server.reply(client, id, {result = {terminal = result.terminal}})
    end)
  end
  methods["pi.new"] = function(client, id, params) return start_terminal(client, id, params, false) end
  methods["terminal.revive"] = function(client, id, params) return start_terminal(client, id, params, true) end
  local prompts = require("core.wakeup_prompts").new {
    log = server.log, terminal = wakeup_terminal,
    start = function(project, terminal, done)
      start(project, terminal, function() return false end, function(ok, result, code)
        done(ok, not ok and result or nil, code == "no_window")
      end)
    end,
    send = function(terminal, command)
      local record = live_record(terminal)
      local item = record and observe(record)
      local peer = item and item.control.peers[terminal]
      -- A receipt of a Pi that stopped reporting proves nothing.
      if not peer or system.get_time() - peer.seen >= 10 then return nil, "Pi is not connected to Anvil" end
      local receipt = peer.receipts[command.id]
      if receipt and receipt.status == "failed" and receipt.attempt ~= command.attempt then
        -- The user asked for another try.
        peer.receipts[command.id], receipt = nil, nil
      end
      if receipt then
        if receipt.error == "Unknown Pi control operation" then receipt.error = "Reload this Pi to get Anvil's new extension" end
        return receipt
      end
      local ok, err = pcall(item.control.queue_agent_command, item.control, {terminal = terminal}, command)
      return nil, not ok and tostring(err) or nil
    end,
  }
  core.add_thread(function()
    -- Anvil starts this server first. Its Projects need a moment to load.
    local next_check = system.get_time() + 5
    while true do
      local clock = system.get_time()
      if clock >= next_check then
        next_check = clock + 5
        core.try(prompts.check, prompts, os.time())
      end
      core.try(prompts.deliver, prompts, os.time(), clock)
      coroutine.yield(1)
    end
  end)
  -- `terminal.snooze {project, terminal, seconds}` snoozes the Terminal's Pane in the loaded Project, as the Sidebar
  -- does. Without `seconds`, it removes the Snooze.
  methods["terminal.snooze"] = function(client, id, params)
    local root = terminal_project(client, id, params)
    if not root then return end
    if not hub then return server.fail(client, id, "disabled", "Agent control is disabled") end
    local seconds = params.seconds
    if type(params.terminal) ~= "string" or seconds ~= nil and (type(seconds) ~= "number" or seconds < 1 or seconds % 1 ~= 0) then
      return server.fail(client, id, "invalid_request", "Name a Terminal, and a whole number of seconds or none")
    end
    hub:editor_call(root, "snooze", {action = params.seconds and "set" or "remove", terminal = params.terminal,
      seconds = params.seconds, request_id = net.random_token()}, function(ok, value)
      if client.dead then return end
      if not ok then return server.fail(client, id, "failed", value) end
      server.reply(client, id, {result = {until_time = value.until_time}})
    end, function() return client.dead end)
  end
  -- `projects.fold {project, collapsed}` folds or unfolds the Project's row in the desktop Sidebar. The Project's
  -- process sends the fold to the Sidebar, so the Project must be open on the desktop. `projects.list` reports it.
  methods["projects.fold"] = function(client, id, params)
    local root = desktop_project(client, params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    if type(params.collapsed) ~= "boolean" then
      return server.fail(client, id, "invalid_request", "collapsed must be true or false")
    end
    if not hub then return server.fail(client, id, "disabled", "Agent control is disabled") end
    hub:editor_call(root, "project", {action = params.collapsed and "fold" or "unfold", path = root,
      request_id = net.random_token()}, function(ok, value)
      if client.dead then return end
      if not ok then return server.fail(client, id, "not_loaded", tostring(value)) end
      server.reply(client, id, {result = {}})
    end, function() return client.dead end)
  end
  -- `terminal.close {project, terminal}` closes the Terminal's View in the loaded Project, as the Sidebar's Close
  -- does. A busy session keeps the desktop's normal confirmation, and the reply says so.
  methods["terminal.close"] = function(client, id, params)
    local root = terminal_project(client, id, params)
    if not root then return end
    if not hub then return server.fail(client, id, "disabled", "Agent control is disabled") end
    if type(params.terminal) ~= "string" then return server.fail(client, id, "invalid_request", "Name a Terminal") end
    hub:editor_call(root, "terminal", {action = "close", terminal = params.terminal, request_id = net.random_token()},
      function(ok, value)
        if client.dead then return end
        if not ok then return server.fail(client, id, "failed", value) end
        server.reply(client, id, {result = {status = value.status}})
      end, function() return client.dead end)
  end
  -- The conversation of a running Terminal of the Project, or nil, an error code and a message.
  local function conversation(client, params)
    local record = reachable(client, params)
    if not record then
      return nil, "not_found", "This Project has no such running Terminal Session"
    end
    local item = observe(record)
    local peer = item and item.control.peers[params.terminal]
    if not peer or system.get_time() - peer.seen >= 10 or params.instance ~= nil and params.instance ~= peer.instance then
      return nil, "not_connected", "The original Pi conversation is not connected"
    end
    return peer, item.control
  end
  -- `pi.models {project, terminal}` gives Pi's conversation, model and thinking level, the models of its /model, the
  -- commands that it runs for a device, whether an extension compacts with a chosen model, and the Agent Name.
  methods["pi.models"] = function(client, id, params)
    local peer, code, message = conversation(client, params)
    if not peer then return server.fail(client, id, code, message) end
    if not peer.models then return server.fail(client, id, "not_supported", "Reload Pi to choose its model here") end
    server.reply(client, id, {result = {instance = peer.instance, model = peer.model, thinking = peer.thinking,
      models = json.array(peer.models), commands = json.array(peer.slash_commands or {}),
      compact_with_model = peer.compact_with_model == true, name = agent_name.for_terminal(params.terminal)}})
  end
  -- Sends `command` to the Pi conversation that `params` names, and answers when Pi accepts or refuses it.
  local function pi_command(client, id, params, command, late)
    local peer, control, message = conversation(client, params)
    if not peer then return server.fail(client, id, control, message) end
    -- An older extension of Pi would go back without the new text.
    if (command.action == "draft" or command.action == "dequeue" or command.text) and not peer.shares_draft then
      return server.fail(client, id, "not_supported", RELOAD)
    end
    local request = net.random_token()
    command.id, command.instance = request, params.instance
    local ok, err = pcall(control.queue_agent_command, control, params, command)
    if not ok then return server.fail(client, id, "failed", tostring(err)) end
    pending[request] = {terminal = params.terminal, instance = params.instance, control = control,
      -- Pi first stops its work to go back.
      deadline = system.get_time() + (command.action == "rewind" and 30 or 10), late = late, finish = function(accepted, why)
        -- A draft changes often. Its receipt has no more use.
        local peer = command.action == "draft" and control.peers[params.terminal]
        if peer then peer.receipts[request] = nil end
        if client.dead then return end
        if accepted then server.reply(client, id, {result = {}}) else server.fail(client, id, "failed", why) end
      end}
  end
  -- `pi.rewind {project, terminal, instance, entry, text}` goes back to before the user's message `entry`. It stops a
  -- running turn. Pi's session tree keeps the left branch. With `text`, that message goes to Pi in place of the old one.
  -- `entry` can then also name an answer of Pi, and `part` one of its texts. Pi goes on from the changed answer.
  methods["pi.rewind"] = function(client, id, params)
    if type(params.instance) ~= "string" or type(params.entry) ~= "string" or #params.entry > 128
        or params.text ~= nil and (type(params.text) ~= "string" or #params.text > 32768) then
      return server.fail(client, id, "invalid_request", "Name the conversation and a message")
    end
    pi_command(client, id, params, {action = "rewind", entry = params.entry, text = params.text,
      part = type(params.part) == "number" and params.part or nil}, "Pi did not go back")
  end
  -- `pi.dequeue {project, terminal, instance}` takes the messages that wait for Pi back into its editor, as Pi's own
  -- key does. It fails when no message waits.
  methods["pi.dequeue"] = function(client, id, params)
    if type(params.instance) ~= "string" then return server.fail(client, id, "invalid_request", "Name the conversation") end
    pi_command(client, id, params, {action = "dequeue"}, "Pi did not give the messages back")
  end
  -- `pi.draft {project, terminal, instance, text, base}` changes the draft in Pi's editor from `base` to `text`.
  -- `agent_transcript` with `draft` reads it.
  methods["pi.draft"] = function(client, id, params)
    local text, base = params.text, params.base
    if type(params.instance) ~= "string" or type(text) ~= "string" or type(base) ~= "string" or #text > 32768 or #base > 32768 then
      return server.fail(client, id, "invalid_request", "Name the conversation, and a draft of at most 32768 bytes")
    end
    pi_command(client, id, params, {action = "draft", text = text, base = base}, "Pi did not take the draft")
  end
  -- `pi.subagent {project, terminal, instance, agent, operation, text}` sends `text` to a subagent of an optional Pi
  -- extension (`operation = "send"`), or stops it ("stop"). A finished one goes on with the message.
  methods["pi.subagent"] = function(client, id, params)
    local stop, text = params.operation == "stop", params.text
    if type(params.instance) ~= "string" or type(params.agent) ~= "string" or #params.agent > 64
        or not stop and (params.operation ~= "send" or type(text) ~= "string" or #text > 32768) then
      return server.fail(client, id, "invalid_request", "Name the conversation, a subagent, and a message or a stop")
    end
    pi_command(client, id, params, {action = "subagent", agent = params.agent, operation = params.operation,
      text = not stop and text or nil}, "The subagent did not confirm it")
  end
  -- `pi.compact {project, terminal, instance, provider, model, instructions}` compacts Pi's context while Pi is idle.
  -- With a model, a Pi extension compacts with that model. The reply comes when Pi starts the compaction; the
  -- transcript's `context` reports its progress and its error.
  methods["pi.compact"] = function(client, id, params)
    if type(params.instance) ~= "string"
        or params.model ~= nil and (type(params.model) ~= "string" or type(params.provider) ~= "string")
        or params.instructions ~= nil and (type(params.instructions) ~= "string" or #params.instructions > 8192) then
      return server.fail(client, id, "invalid_request", "Name the conversation, and optionally a model and instructions")
    end
    pi_command(client, id, params, {action = "compact", provider = params.provider, model = params.model,
      instructions = params.instructions}, "Pi did not start the compaction")
  end
  -- `pi.configure {project, terminal, instance, provider, model, thinking}` switches the model, the thinking level, or
  -- both. The reply comes when Pi accepts the change.
  local levels = {off = true, minimal = true, low = true, medium = true, high = true, xhigh = true, max = true}
  methods["pi.configure"] = function(client, id, params)
    if type(params.instance) ~= "string" or params.thinking ~= nil and not levels[params.thinking]
        or params.model ~= nil and (type(params.model) ~= "string" or type(params.provider) ~= "string")
        or params.model == nil and params.thinking == nil then
      return server.fail(client, id, "invalid_request", "Name the conversation, and a model, a thinking level or both")
    end
    pi_command(client, id, params, {action = "configure", provider = params.provider, model = params.model,
      thinking = params.thinking}, "Pi did not confirm the change")
  end
  -- Pi saves the images of a conversation that a device reads (`agent_transcript` with `images`), and names them.
  -- `pi.image {project, terminal, name}` sends one. Images from more than a week ago go when the server starts.
  local images = USERDIR .. "/machine/images"
  for _, name in ipairs(system.list_dir(images) or {}) do
    local info = system.get_file_info(images .. "/" .. name)
    if info and info.modified and os.time() - info.modified > 7 * 24 * 3600 then os.remove(images .. "/" .. name) end
  end
  methods["pi.image"] = function(client, id, params)
    if not reachable(client, params) then
      return server.fail(client, id, "not_found", "This Project has no such running Terminal Session")
    end
    local name = params.name
    local extension = type(name) == "string" and #name <= 200 and name:match("^[%w_%-]+%.(%a+)$")
    if extension ~= "png" and extension ~= "jpg" and extension ~= "gif" and extension ~= "webp" then
      return server.fail(client, id, "invalid_request", "Invalid image name")
    end
    local file = io.open(images .. "/" .. name, "rb")
    if not file then return server.fail(client, id, "not_found", "Pi has no such image") end
    local bytes = file:read("*a")
    file:close()
    server.reply(client, id, {result = {size = #bytes}}, bytes)
  end
  -- Follow identifies an outcome by its state and Unix time. Pi's phase timestamps are milliseconds.
  local steps = {waiting_model = "Waiting for the model", thinking = "Thinking", writing = "Writing",
    preparing_tool = "Preparing a tool call", compacting = "Compacting"}
  local function agent_status(id, session)
    local item = registered[id]
    local peer = item and item.control.peers[id]
    if not peer or system.get_time() - peer.seen >= 10 then return end
    session.agent_app = "pi"
    session.agent_model = peer.model and peer.model.id
    session.agent_messaged = peer.messaged
    session.agent_state = peer.busy and "working" or peer.outcome or "idle"
    session.busy = true
    local activity = peer.activity
    if not activity then return end
    session.agent_since = math.floor(activity.since / 1000)
    if activity.phase == "waiting_user" then
      session.agent_state = "blocked"
      session.agent_message = activity.prompt and activity.prompt.title
    elseif peer.busy then
      local tool = activity.tools[#activity.tools]
      session.agent_step = tool and tool.name or steps[activity.phase]
      session.agent_step_since = session.agent_since
    end
  end
  return methods, observe, agent_status
end
return M
