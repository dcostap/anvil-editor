-- The command service of the Machine server (`core.serve`): runs a shell command in a Project folder for a Pi on
-- another Machine. See docs/pi-from-another-machine.md. It needs Full control. A command runs with the rights of
-- this PC's user, like a Terminal: the folder is only where it starts, not a limit.
local common = require "core.common"
local core = require "core"
local process_stream = require "core.process_stream"

local exec = {}

-- A reply carries at most CHUNK bytes. A command stops being read while it holds that much unread output.
-- A command whose Client sends no read for IDLE_SECONDS after the last reply ends, also after it finished.
-- Commands have their own workers, so long commands never stop a search.
local CHUNK, MAX_COMMANDS, IDLE_SECONDS = 1024 * 1024, 8, 60

-- Git Bash when the PC has it, because Pi knows bash best. Windows' own bash.exe starts WSL, so the PATH is not used.
local function bash_path()
  if PLATFORM ~= "Windows" then return "bash" end
  for _, root in ipairs({os.getenv("ProgramFiles"), os.getenv("ProgramFiles(x86)"), os.getenv("ProgramW6432")}) do
    local path = root and root .. "\\Git\\bin\\bash.exe"
    if path and system.get_file_info(path) then return path end
  end
end

-- The shell that runs the commands. A Windows PC without Git still has Windows PowerShell.
function exec.shell()
  return bash_path() and "bash" or "powershell"
end

-- PowerShell runs a script file, because a command line is too short for a long command. The byte order mark makes
-- it read UTF-8. The added lines give UTF-8 output, and the exit code of the last command, as in bash.
local SCRIPT = "\239\187\191$ProgressPreference='SilentlyContinue';"
  .. "try{[Console]::OutputEncoding=$OutputEncoding=New-Object Text.UTF8Encoding $false}catch{};%s\n"
  .. "if(-not $?){if($LASTEXITCODE){exit $LASTEXITCODE};exit 1}\n"

local function script_directory()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "commands"
end

-- Returns the program and its arguments, and the script file to remove afterwards. Or nil and an error.
local function command_line(command)
  local bash = bash_path()
  if bash then return {bash, "-c", command} end
  local path = script_directory() .. PATHSEP .. require("net").random_token():sub(1, 16) .. ".ps1"
  common.mkdirp(script_directory())
  local file, err = io.open(path, "wb")
  if not file then return nil, err end
  file:write((SCRIPT:gsub("%%s", function() return command end)))
  file:close()
  return {(os.getenv("SystemRoot") or "C:\\Windows") .. "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", "-NoLogo",
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", path}, path
end

-- `server` gives: reply, fail, check_folder and log.
function exec.new(server)
  local commands, count, sequence = {}, 0, 0
  -- A forced stop can leave scripts behind.
  for _, name in ipairs(system.list_dir(script_directory()) or {}) do os.remove(script_directory() .. PATHSEP .. name) end

  local function remove(state)
    if commands[state.id] ~= state then return end
    commands[state.id], count = nil, count - 1
    state.stream:cancel()
    if state.script then os.remove(state.script) end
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

  -- `exec.start {cwd, command}` runs `command` with `exec.shell` in `cwd`, any folder of this Machine, and gives its
  -- `id`. Standard error goes into the output.
  local function start(client, id, params)
    if type(params.command) ~= "string" or params.command == "" then
      return server.fail(client, id, "invalid_request", "command must be text")
    end
    local cwd, code, message = server.check_folder(params.cwd)
    if not cwd then return server.fail(client, id, code, message) end
    -- Commands that another Client still reads keep running. A new command waits for room instead.
    if count >= MAX_COMMANDS then return server.fail(client, id, "busy", "This Machine runs too many commands") end
    local line, script = command_line(params.command)
    if not line then return server.fail(client, id, "exec_failed", tostring(script)) end
    local stream, err = process_stream.start(line,
      {cwd = cwd, stderr = "merge", kill_tree = true, pool = require("core.worker_pool").named("exec", {worker_count = MAX_COMMANDS})})
    if not stream then
      if script then os.remove(script) end
      return server.fail(client, id, "exec_failed", tostring(err))
    end
    sequence = sequence + 1
    local state = {id = tostring(sequence), client = client, stream = stream, script = script, output = {}, bytes = 0,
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
