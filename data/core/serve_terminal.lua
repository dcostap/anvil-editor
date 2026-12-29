-- The Terminal service of the Machine server (`core.serve`): the Terminal Sessions of the Machine's Projects, for
-- Terminals on a Client. The server attaches to a session's host as one more Client of the host, and carries the
-- host's framed records (`src/terminal_protocol.h`) in both directions. A View device attaches view-only.
local core = require "core"
local common = require "core.common"
local linux = package.loaded.linux_terminal and require "core.linux_terminal"
local terminal_native = linux or require "terminal_native"
local terminal_link = linux or require "terminal_link"
local agent_name = require "core.agent_name"
local storage = require "core.storage"
local json = require "core.lsp.json"

local terminal = {}

-- A reply carries at most CHUNK bytes of whole records. Each Client has at most MAX_LINKS attached sessions.
local CHUNK, MAX_LINKS = 1024 * 1024, 32

-- Returns the session's record, or nil.
local function read_record(id)
  if type(id) ~= "string" or #id ~= 32 or id:find("[^0-9a-f]") then return end
  if linux then return linux.read_record(id) end
  local text = terminal_native.read_session_record(id)
  local chunk = text and load(text, "=record", "t", {})
  local ok, record = pcall(chunk or function() end)
  if ok and type(record) == "table" and record.session_id == id and type(record.host_pid) == "number"
      and type(record.host_creation_time) == "string" and type(record.project_path) == "string" then
    return record
  end
end

-- The IDs of the records without a closed marker, from one folder listing. The folder keeps the records of closed
-- Panes for 30 days, so most records have a marker. A caller that looks at each record reads only these.
local function open_ids()
  local names, closed, ids = system.list_dir(USERDIR .. PATHSEP .. "terminal-sessions") or {}, {}, {}
  for _, name in ipairs(names) do
    local id = name:match("^(%x+)%.closed$")
    if id then closed[id] = true end
  end
  for _, name in ipairs(names) do
    local id = name:match(linux and "^(%x+)%.json$" or "^(%x+)%.lua$")
    if id and not closed[id] then ids[#ids + 1] = id end
  end
  return ids
end

local function closed_marker(id)
  return USERDIR .. PATHSEP .. "terminal-sessions" .. PATHSEP .. id .. ".closed"
end

function terminal.belongs_to(id, project)
  local record = read_record(id)
  return record and common.path_equals(record.project_path, project)
end

-- The host keeps 63 bytes of a device name. The cut must not split a character.
local function device_name(name)
  if type(name) ~= "string" then return nil end
  local parts, bytes = {}, 0
  for char in common.utf8_chars(name) do
    if bytes + #char > 63 then break end
    parts[#parts + 1] = char
    bytes = bytes + #char
  end
  return table.concat(parts)
end

-- The session record fields of `terminal.list`.
local LISTED = {"title", "cwd", "shell", "busy", "attached", "activity", "command_started", "command_finished",
  "command_exit", "agent_state", "agent_kind", "agent_app", "agent_message", "agent_since", "agent_step",
  "agent_step_since", "agent_model", "agent_messaged"}

local function size_param(params, name, high)
  local value = params[name]
  return type(value) == "number" and value % 1 == 0 and value >= 1 and value <= high
end

-- `server` gives: reply, fail, project_root, machine_key, session_key, dialed, check_folder, log and on_close.
function terminal.new(server)
  local links, sequence = {}, 0
  -- A Project of this Machine, or the key of a Project on another Machine whose sessions `client` may reach.
  local function served(client, project)
    return server.project_root(project) or server.session_key(client, project)
  end
  -- Local MCP credentials follow live Terminal Sessions, not the saved list of shared Projects.
  local function live_record(id)
    local record = read_record(id)
    if record and record.status == "running"
        and terminal_link.host_alive(record.host_pid, record.host_creation_time)
        and not system.get_file_info(closed_marker(id)) then return record end
  end
  local function saved_session(id, root)
    local record = read_record(id)
    return record and (record.status == "running" or record.status == "exited")
      and common.path_equals(record.project_path, root) and not system.get_file_info(closed_marker(id))
  end
  -- What a Wakeup needs to know about a Terminal: its Project, whether it has a Pi, and whether its host runs. A Pi that
  -- waits for revival has only its recovery report.
  local function wakeup_terminal(id)
    if system.get_file_info(closed_marker(id)) then return nil, "closed" end
    local record = read_record(id)
    if not record then return nil, "Its saved Terminal Session cannot be read" end
    return {project = record.project_path, live = live_record(id) ~= nil,
      pi = record.agent_app == "pi" or (record.recovery_agent or "") ~= ""}
  end
  -- The desktop reading this Terminal can answer a Pi editor call when no Project process runs here.
  -- Carry requests in the next read, not a second connection or a polling loop. A move can detach the
  -- original link before the answer, so bind the reply to its authenticated connection and request ID.
  local pending = {}
  local function deliver(state)
    if not state.waiter or not state.calls then return end
    while #state.calls > 0 do
      local call = table.remove(state.calls, 1)
      if pending[call.id] then
        server.reply(state.client, state.waiter, {result = {editor = call}})
        state.waiter = nil
        return
      end
    end
    state.calls = nil
  end
  function server.terminal_editor(terminal_id, name, args, done)
    local state
    for _, link in pairs(links) do
      if link.editor and link.session_id == terminal_id and not link.client.dead and terminal.belongs_to(terminal_id, link.project) then
        if state then done(false, "More than one desktop shows this Terminal"); return true end
        state = link
      end
    end
    if not state then return false end
    if name == "project" and not server.project_root(args.path) then
      local path, _, reason = server.add_project(args.path)
      if not path then done(false, reason); return true end
      args.path = path
    end
    local id = require("net").random_token()
    pending[id] = {client = state.client, done = done}
    state.calls = state.calls or {}
    table.insert(state.calls, {id = id, name = name, args = args})
    deliver(state)
    core.add_thread(function()
      coroutine.yield(25)
      if pending[id] then pending[id] = nil; done(false, "The attached desktop did not answer") end
    end)
    return true
  end
  local agents, observe, agent_status = require("core.serve_agents").new(server, live_record, open_ids, saved_session,
    wakeup_terminal)

  local function find_record(client, id, params)
    local record = read_record(params.id)
    if record and record.status == "running" and served(client, record.project_path)
        and not system.get_file_info(closed_marker(params.id)) then
      return record
    end
    server.fail(client, id, "not_found", "This Machine has no such Terminal Session")
  end

  -- A read that waits for a removed link gets `done`, so the Client attaches again. A new shell ends when its
  -- Client never read it, for example after a lost reply. Nothing else knows its ID.
  local function remove(state)
    if links[state.id] ~= state then return end
    links[state.id] = nil
    state.client.links = state.client.links - 1
    local stop = state.started and not state.read
    if linux then linux.close(state.link, stop) else state.link:close(stop) end
    local waiter = state.waiter
    state.waiter = nil
    if waiter then server.reply(state.client, waiter, {result = {done = true}}) end
  end

  -- Answers the attach when the host does, then each read when records wait.
  local function pump(state)
    while links[state.id] == state do
      if state.client.dead then return remove(state) end
      local status, info = state.link:status()
      if state.attach_waiter and status ~= "connecting" then
        local waiter = state.attach_waiter
        state.attach_waiter = nil
        if status == "closed" then
          server.log("Machine server Terminal link %s did not open: error %s", state.id, tostring(info.error))
          server.fail(state.client, waiter, "attach_failed", "The Terminal Session did not answer")
          return remove(state)
        end
        info.link = state.id
        state.session_id = info.session_id
        local record = live_record(info.session_id)
        if record and served(state.client, record.project_path) then
          info.pane_identity = record.pane_identity
          if state.client.level == "full" and server.project_root(record.project_path) then
            state.project, info.editor = record.project_path, true
            info.movable = linux ~= nil or record.movable == true
          end
          observe(record)
        end
        server.reply(state.client, waiter, {result = info})
      end
      if state.waiter then
        local bytes = state.link:read(CHUNK)
        if bytes == nil then
          server.log("Machine server Terminal link %s ended: error %s", state.id, tostring(info.error))
          return remove(state)
        end
        if bytes ~= "" then
          local waiter = state.waiter
          state.waiter = nil
          server.reply(state.client, waiter, {result = {}}, bytes)
        end
      end
      coroutine.yield(0.004)
    end
  end

  -- Only `projects.list` opts into saved sessions. Attach, Follow and remote desktop lists require a live host.
  -- Also gives each Project's path as its records name it, by the same keys.
  local function scan(root, deferred)
    local only, projects, paths = root and common.path_compare_key(root), {}, {}
    -- The Project Sidebar saves each Snooze time by Terminal Session. A past time is no Snooze.
    local ok, snoozes = pcall(storage.load, "sidebar", "snoozes")
    snoozes = ok and type(snoozes) == "table" and snoozes or {}
    for _, id in ipairs(open_ids()) do
      local record = read_record(id)
      local key = record and common.path_compare_key(record.project_path)
      local session
      if record and (not only or key == only) and record.status == "running"
          and terminal_link.host_alive(record.host_pid, record.host_creation_time) then
        session = {id = id}
        for _, field in ipairs(LISTED) do session[field] = record[field] end
        if linux then agent_status(id, session) end
      elseif deferred and not linux and record and (record.status == "running" or record.status == "exited") then
        -- No stale command, step or attention state. Pi can have a recovery report but no current status.
        session = {id = id, deferred = true, title = record.title, activity = record.activity,
          agent_app = record.agent_app or (record.recovery_agent or "") ~= "" and "pi" or nil,
          agent_model = record.agent_model}
      end
      if session then
        -- A Client copies the Agent Address with this name, as the Sidebar does.
        session.agent_name = agent_name.for_terminal(record.session_id)
        local snoozed = tonumber(snoozes[record.session_id])
        if snoozed and snoozed > os.time() then session.snoozed_until = snoozed end
        projects[key], paths[key] = projects[key] or {}, record.project_path
        table.insert(projects[key], session)
      end
    end
    for _, sessions in pairs(projects) do
      table.sort(sessions, function(a, b)
        if (a.activity or 0) ~= (b.activity or 0) then return (a.activity or 0) > (b.activity or 0) end
        return a.id < b.id
      end)
    end
    return projects, paths
  end
  server.sessions_by_project = scan

  -- While the watch runs, `watched` is its scan after the last change in the session folder. Each answered Client
  -- sends its wait again at once, and the watch scan answers all of them. A list that does not wait scans again:
  -- a host can end, or a Snooze can expire, without a change on disk.
  local watched

  -- `projects` is a scan of all Projects, so one scan can answer each waiting Project.
  local function sessions_of(root, projects)
    return (projects or scan(root))[common.path_compare_key(root)] or {}
  end

  -- Each Project's last list gets a new revision when it changes. A waiting list request is answered when its
  -- Project's list changes. Only a change in the session folder wakes the waits, so a waiting Client costs no
  -- traffic.
  -- An empty list has revision 0 and is not kept, so a Client cannot grow the cache with Project keys that have no
  -- sessions. The other revisions come from one counter, so a list that is made again gets a new revision.
  local lists, waiters, watching, revisions = {}, {}, false, 0
  local function current(root, projects)
    local sessions = sessions_of(root, projects)
    if #sessions == 0 then
      lists[root] = nil
      return {revision = 0, sessions = sessions}
    end
    local state = lists[root]
    local text = common.serialize(sessions, {sort = true})
    if not state or text ~= state.text then
      revisions = revisions + 1
      state = {revision = revisions, text = text, sessions = sessions}
      lists[root] = state
    end
    return state
  end

  local function answer(waiter, state)
    server.reply(waiter.client, waiter.id, {result = {sessions = state.sessions, revision = state.revision}})
  end

  local function watch()
    if watching then return end
    watching = true
    local directory = USERDIR .. PATHSEP .. "terminal-sessions"
    local snoozes = USERDIR .. PATHSEP .. "storage" .. PATHSEP .. "sidebar"
    common.mkdirp(directory)
    common.mkdirp(snoozes)
    -- One watch for each folder. A single Windows watch of two folders moves up to their common parent, USERDIR,
    -- where each log write would start a scan.
    local DirWatch = require "core.dirwatch"
    local sessions_watch, snoozes_watch = DirWatch(), DirWatch()
    sessions_watch:watch(directory)
    -- A Snooze from the Sidebar changes the list too.
    snoozes_watch:watch(snoozes)
    core.add_thread(function()
      -- The first pass also finds a change from before the watch started.
      local first = true
      while #waiters > 0 do
        local sessions_changed = sessions_watch:check(function() end)
        local snoozes_changed = snoozes_watch:check(function() end)
        if sessions_changed or snoozes_changed or first then
          first = false
          local states, projects = {}, scan()
          watched = projects
          for i = #waiters, 1, -1 do
            local waiter = waiters[i]
            states[waiter.root] = states[waiter.root] or current(waiter.root, projects)
            if states[waiter.root].revision ~= waiter.known then
              table.remove(waiters, i)
              answer(waiter, states[waiter.root])
            end
          end
        end
        coroutine.yield(0.25)
      end
      watched = nil
      sessions_watch:unwatch(directory)
      snoozes_watch:unwatch(snoozes)
      watching = false
    end)
  end

  -- `terminal.list {project, known, wait}` lists the Project's sessions and gives the list's `revision`. With
  -- `wait` and the current revision as `known`, the reply waits until the list changes.
  local function list(client, id, params)
    local root = served(client, params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    local state = current(root, params.wait == true and watched or nil)
    if params.wait == true and params.known == state.revision then
      waiters[#waiters + 1] = {client = client, id = id, root = root, known = state.revision}
      return watch()
    end
    answer({client = client, id = id}, state)
  end

  local function valid_size(client, id, params)
    if size_param(params, "cols", 32767) and size_param(params, "rows", 32767)
        and size_param(params, "cell_width", 65535) and size_param(params, "cell_height", 65535) then
      return true
    end
    server.fail(client, id, "invalid_request", "The size is not valid")
  end

  local function room(client, id)
    client.links = client.links or 0
    if client.links < MAX_LINKS then return true end
    server.fail(client, id, "too_many", "This device has too many attached Terminal Sessions")
  end

  -- The reply to `id` waits until the host answers.
  local function add_link(client, id, link, label, started)
    sequence = sequence + 1
    local state = {id = tostring(sequence), client = client, link = link, attach_waiter = id, started = started}
    links[state.id], client.links = state, client.links + 1
    server.log("Machine server %s: link=%s level=%s", label, state.id, tostring(client.level))
    core.add_thread(function() pump(state) end)
  end

  -- `terminal.attach {id, cols, rows, cell_width, cell_height}` attaches to a session with the Client's size.
  -- The reply gives the `link`, the session's `session_id`, its `shell_pid` and its size. `terminal.read` then
  -- gives the snapshot and the output. A View device attaches view-only. Other Clients of the host see the paired
  -- device's name.
  local function attach(client, id, params)
    if not valid_size(client, id, params) then return end
    local record = find_record(client, id, params)
    if not record or not room(client, id) then return end
    local link, err = terminal_link.connect {session_id = record.session_id, host_pid = record.host_pid,
      pane = record.pane_attach and params.pane or nil,
      preserve_grid = params.preserve_grid == true,
      host_creation_time = record.host_creation_time, cols = params.cols, rows = params.rows,
      cell_width = params.cell_width, cell_height = params.cell_height, name = device_name(client.name),
      full = client.level == "full"}
    if not link then return server.fail(client, id, "not_found", err) end
    add_link(client, id, link, "attaches Terminal Session " .. record.session_id)
  end

  -- `terminal.start {project, cwd, shell, scrollback_lines, cols, rows, cell_width, cell_height}` starts a new shell
  -- in any folder of this Machine and attaches the Client as its Controller. The reply is the reply of `terminal.attach`.
  -- An empty `shell` starts the default shell.
  local function start(client, id, params)
    if not valid_size(client, id, params) then return end
    local root = server.project_root(params.project)
    if not root then return server.fail(client, id, "outside_project", "This Machine has no such Project") end
    local cwd, code, message = server.check_folder(params.cwd)
    if not cwd then return server.fail(client, id, code, message) end
    if type(params.shell) ~= "string" or type(params.scrollback_lines) ~= "number" then
      return server.fail(client, id, "invalid_request", "The shell and the scrollback lines are not valid")
    end
    if not room(client, id) then return end
    local ok, link = pcall(terminal_link.launch, {project = root, cwd = cwd, shell = params.shell,
      scrollback_lines = math.floor(params.scrollback_lines), cols = params.cols, rows = params.rows,
      cell_width = params.cell_width, cell_height = params.cell_height, name = device_name(client.name)})
    if not ok then return server.fail(client, id, "invalid_request", tostring(link)) end
    add_link(client, id, link, "starts a Terminal Session in " .. root, true)
  end

  -- `pi.start {project, shell, scrollback_lines, cols, rows, cell_width, cell_height}` starts a shell on this PC for
  -- `project`, the key of a Project on another Machine, and attaches the Client as its Controller. The shell starts
  -- in the key's work folder. The Client types `pi`, so a shell whose reply was lost ends before Pi starts, as for
  -- `terminal.start`. Pi then works on the other Machine with Remote Tools, through that Machine's Reverse Dial.
  local function start_pi(client, id, params)
    if not valid_size(client, id, params) then return end
    local key = server.machine_key(client, params.project)
    if not key then return server.fail(client, id, "outside_project", "This Machine cannot run Pi for this Project") end
    local machine_id = require("core.machine_project").parse(key)
    if not server.dialed(machine_id) then
      return server.fail(client, id, "not_dialed", "The Project's Machine has not dialed this PC")
    end
    if type(params.shell) ~= "string" or type(params.scrollback_lines) ~= "number" then
      return server.fail(client, id, "invalid_request", "The shell and the scrollback lines are not valid")
    end
    if not room(client, id) then return end
    local ok, link = pcall(terminal_link.launch, {project = key, cwd = require("core.machine_project").work_folder(key),
      shell = params.shell, scrollback_lines = math.floor(params.scrollback_lines), cols = params.cols, rows = params.rows,
      cell_width = params.cell_width, cell_height = params.cell_height, name = device_name(client.name)})
    if not ok then return server.fail(client, id, "invalid_request", tostring(link)) end
    add_link(client, id, link, "starts Pi's shell for " .. key, true)
  end

  local function find(client, id, params)
    local state = links[params.link]
    if state and state.client == client and not state.attach_waiter then return state end
    server.fail(client, id, "not_found", "The Terminal link has ended")
  end

  -- `terminal.read {link}` waits for records. Its reply carries them in the bytes. `done = true` ends the link.
  local function read(client, id, params)
    local state = find(client, id, params)
    if state then
      state.waiter, state.read = id, true
      state.editor = params.editor == true and state.project ~= nil
      deliver(state)
    end
  end

  agents["terminal.editor_reply"] = function(client, id, params, bytes)
    local call = pending[params.id]
    if not call or call.client ~= client then return server.fail(client, id, "not_found", "No such editor request") end
    pending[params.id] = nil
    local ok, value = pcall(json.decode, bytes)
    call.done(ok and params.ok == true, ok and value or "Invalid editor reply")
    server.reply(client, id, {result = {}})
  end

  -- A transfer changes ownership only after the destination has attached the same live shell. Never accept
  -- a raw PROJECT record from a device: both ends must be served folders on this Machine.
  agents["terminal.move"] = function(client, id, params)
    if client.level ~= "full" then return server.fail(client, id, "forbidden", "Full control required") end
    local state = find(client, id, params)
    if not state then return end
    local root = server.project_root(params.project)
    local record = live_record(state.session_id)
    if not root or not record or not server.project_root(record.project_path) then
      return server.fail(client, id, "not_found", "Both Projects must be on this Machine")
    end
    local function confirm(current)
      if not current or not common.path_equals(current.project_path, root) then return false end
      state.project = current.project_path
      observe(current)
      server.reply(client, id, {result = {project = root}})
      return true
    end
    if confirm(record) then return end
    if linux then
      if linux.move(record, root) and confirm(record) then return end
    elseif record.movable and state.link:set_project(root) then
      return core.add_thread(function()
        local deadline = system.get_time() + 10
        repeat
          coroutine.yield(.05)
          if client.dead or confirm(live_record(state.session_id)) then return end
        until system.get_time() >= deadline
        server.fail(client, id, "failed", "The Terminal host did not confirm the move")
      end)
    end
    server.fail(client, id, "failed", "The Terminal host refused the move")
  end

  -- `terminal.write {link}` sends the records in the bytes to the host. A View device can only detach. A DETACH,
  -- CLOSE or END record ends the link after the host reads it.
  local function write(client, id, params, bytes)
    local state = find(client, id, params)
    if not state then return end
    local ok, err = state.link:write(bytes or "")
    if ok then return server.reply(client, id, {result = {}}) end
    if err == "invalid" then return server.fail(client, id, "forbidden", "The Terminal link refused the records") end
    if err == "full" then return server.fail(client, id, "busy", "The Terminal Session reads its input slowly") end
    server.fail(client, id, "not_found", "The Terminal link has ended")
  end

  -- `terminal.detach {link}` ends the link. The host keeps the session.
  local function detach(client, id, params)
    local state = links[params.link]
    if state and state.client == client then remove(state) end
    server.reply(client, id, {result = {}})
  end

  server.on_close(function(client)
    for id, call in pairs(pending) do
      if call.client == client then pending[id] = nil; call.done(false, "The attached desktop disconnected") end
    end
    for _, state in pairs(links) do
      if state.client == client then remove(state) end
    end
    for i = #waiters, 1, -1 do
      if waiters[i].client == client then table.remove(waiters, i) end
    end
  end)

  agents["terminal.list"], agents["terminal.attach"], agents["terminal.read"] = list, attach, read
  agents["terminal.write"], agents["terminal.detach"], agents["terminal.start"] = write, detach, start
  if linux then
    linux.install(agents, server, observe, live_record)
  else
    agents["pi.start"] = start_pi
  end
  return agents
end

return terminal
