-- The command service of the Machine server (`core.serve`): runs a shell command in a Project folder for a Pi on
-- another Machine. See docs/pi-from-another-machine.md. It needs Full control. A command runs with the rights of
-- this PC's user, like a Terminal: the folder is only where it starts, not a limit.
local core = require "core"
local process_stream = require "core.process_stream"

local exec = {}

-- A reply carries at most CHUNK bytes. A command stops being read while it holds that much unread output.
-- A command whose Client sends no read for IDLE_SECONDS after the last reply ends, also after it finished.
-- Commands have their own workers, so long commands never stop a search.
local CHUNK, MAX_COMMANDS, IDLE_SECONDS = 1024 * 1024, 8, 60

-- Git Bash, because Pi's bash tool expects bash. Windows' own bash.exe starts WSL, so the PATH is not used.
local function bash_path()
  if PLATFORM ~= "Windows" then return "bash" end
  for _, root in ipairs({os.getenv("ProgramFiles"), os.getenv("ProgramFiles(x86)"), os.getenv("ProgramW6432")}) do
    local path = root and root .. "\\Git\\bin\\bash.exe"
    if path and system.get_file_info(path) then return path end
  end
end

-- `server` gives: reply, fail, check_path and log.
function exec.new(server)
  local commands, count, sequence = {}, 0, 0

  local function remove(state)
    if commands[state.id] ~= state then return end
    commands[state.id], count = nil, count - 1
    state.stream:cancel()
    local waiter = state.waiter
    state.waiter = nil
    if waiter and not state.client.dead then server.fail(state.client, waiter, "not_found", "The command has ended") end
  end

  local function answer(state)
    local waiter = state.waiter
    if not waiter or (#state.output == 0 and not state.finished) then return end
    state.waiter, state.last_read = nil, system.get_time()
    local bytes = table.concat(state.output)
    state.output, state.bytes = {}, 0
    local result = {done = state.finished or nil}
    if state.finished then
      result.code, result.error = state.stream.exit_code, state.stream.error
      remove(state)
    end
    server.reply(state.client, waiter, {result = result}, bytes)
  end

  -- Runs until the Client reads the end, or until it stops reading. A finished command keeps its last output for
  -- the next read.
  local function pump(state)
    while commands[state.id] == state do
      if state.client.dead or not state.waiter and system.get_time() - state.last_read > IDLE_SECONDS then
        server.log("Machine server command ends: id=%s client=%s", state.id, state.client.dead and "gone" or "idle")
        return remove(state)
      end
      local text = not state.finished and state.bytes < CHUNK and state.stream:read_available(CHUNK - state.bytes)
      if text then
        state.output[#state.output + 1] = text
        state.bytes = state.bytes + #text
      else
        if state.stream.done and state.bytes < CHUNK then state.finished = true end
        answer(state)
        coroutine.yield(0.01)
      end
    end
  end

  -- `exec.start {cwd, command}` runs `command` with bash in `cwd`, a folder of one of the Projects, and gives its
  -- `id`. Standard error goes into the output.
  local function start(client, id, params)
    if type(params.command) ~= "string" or params.command == "" then
      return server.fail(client, id, "invalid_request", "command must be text")
    end
    local cwd, code, message, disk_cwd = server.check_path(params.cwd)
    if not cwd then return server.fail(client, id, code, message) end
    local info = system.get_file_info(disk_cwd)
    if not info or info.type ~= "dir" then return server.fail(client, id, "not_a_folder", "The folder does not exist") end
    local bash = bash_path()
    if not bash then return server.fail(client, id, "no_shell", "This Machine has no Git Bash") end
    -- Commands that another Client still reads keep running. A new command waits for room instead.
    if count >= MAX_COMMANDS then return server.fail(client, id, "busy", "This Machine runs too many commands") end
    local stream, err = process_stream.start({bash, "-c", "exec 2>&1\n" .. params.command},
      {cwd = disk_cwd, kill_tree = true, pool = require("core.worker_pool").named("exec", {worker_count = MAX_COMMANDS})})
    if not stream then return server.fail(client, id, "exec_failed", tostring(err)) end
    sequence = sequence + 1
    local state = {id = tostring(sequence), client = client, stream = stream, output = {}, bytes = 0,
      last_read = system.get_time()}
    commands[state.id], count = state, count + 1
    server.log("Machine server runs a command: id=%s cwd=%s", state.id, cwd)
    core.add_thread(function() pump(state) end)
    server.reply(client, id, {result = {id = state.id}})
  end

  local function find(client, id, params)
    local state = commands[params.id]
    if state and state.client == client then return state end
    server.fail(client, id, "not_found", "The command has ended")
  end

  -- `exec.read {id}` waits for output. Its reply carries the output in the bytes. `done = true` ends the command
  -- and gives its exit `code`.
  local function read(client, id, params)
    local state = find(client, id, params)
    if not state then return end
    if state.waiter then return server.fail(client, id, "busy", "Another read of the command waits") end
    state.waiter, state.last_read = id, system.get_time()
    answer(state)
  end

  -- `exec.cancel {id}` stops the command and its child processes.
  local function cancel(client, id, params)
    local state = find(client, id, params)
    if not state then return end
    remove(state)
    server.reply(client, id, {result = {}})
  end

  server.on_close(function(client)
    for _, state in pairs(commands) do
      if state.client == client then remove(state) end
    end
  end)

  return {["exec.start"] = start, ["exec.read"] = read, ["exec.cancel"] = cancel}
end

return exec
