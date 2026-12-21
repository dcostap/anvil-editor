local ffi = require "ffi"
local system = require "system"

ffi.cdef [[
  unsigned long __stdcall WaitForSingleObject(void *handle, unsigned long milliseconds);
  int __stdcall CloseHandle(void *handle);
  void * __stdcall CreateMutexA(void *security, int owner, const char *name);
  int __stdcall ReleaseMutex(void *handle);
]]
local kernel = ffi.load("kernel32")

local function valid(record)
  return type(record.host_pid) == "number" and record.host_pid % 1 == 0 and
    record.host_pid > 0 and record.host_pid <= 0xffffffff and
    type(record.host_creation_time) == "string" and #record.host_creation_time == 16 and
    not record.host_creation_time:find("[^0-9a-f]")
end

-- Only proof counts. A reused ID can name a process that Anvil cannot open, such as a protected service.
local function dead(record)
  return valid(record) and system.process_state(record.host_pid, record.host_creation_time) == "ended"
end

local function read_record(path, id)
  local file = io.open(path, "rb")
  local text = file and file:read(1024 * 1024 + 1)
  if file then file:close() end
  local chunk = text and #text <= 1024 * 1024 and load(text, "@" .. path, "t", {})
  local ok, record = pcall(chunk or function() end)
  return ok and type(record) == "table" and record.session_id == id and record or nil
end

-- Finds another running Terminal Session whose Pi has this session file open. Anvil's
-- agent preload writes <id>.agent with the session file and the process that writes it.
local function agent_owner(directory, conversation, except)
  local wanted = conversation:gsub("/", "\\"):lower()
  for _, name in ipairs(system.list_dir(directory) or {}) do
    local id = name:match("^([0-9a-f]+)%.agent$")
    if id and #id == 32 and id ~= except then
      local file = io.open(directory .. name, "rb")
      local text = file and file:read(65536) or ""
      if file then file:close() end
      local report = {}
      for key, value in text:gmatch("([%w_]+)=([^\r\n]*)") do report[key] = value end
      if report.session and report.session:gsub("/", "\\"):lower() == wanted then
        local record = read_record(directory .. id .. ".lua", id)
        if record and record.busy and record.status == "running" and type(record.interrupted_pid) == "number"
            and (record.interrupted_pid == tonumber(report.pid) or record.interrupted_pid == tonumber(report.ppid))
            and valid(record) and not dead(record) then return id end
      end
    end
  end
end

return { run = function(payload, ctx)
  local directory = payload.userdir .. "/terminal-sessions/"
  if payload.agent_session then
    ctx.send { type = "result", payload = { owner = agent_owner(directory, payload.agent_session, payload.except) } }
    return
  end
  -- End keeps a session for its Workspace indefinitely. Only Close starts the Reopen retention period.
  local cutoff = os.time() - 30 * 24 * 60 * 60
  local entries = payload.id and { payload.id .. ".closed" } or system.list_dir(directory) or {}
  local removed = 0
  for _, name in ipairs(entries) do
    if ctx.cancelled() then break end
    local id = name:match("^([0-9a-f]+)%.closed$")
    if id and #id == 32 then
      local mutex = kernel.CreateMutexA(nil, 0, "Local\\AnvilTerminalRecord-" .. id)
      local waited = mutex ~= nil and kernel.WaitForSingleObject(mutex, 5000) or -1
      if waited == 0 or waited == 0x80 then
        -- The host uses this mutex before revival and each record replacement.
        local marker = directory .. name
        local info = not payload.id and system.get_file_info(marker)
        if payload.id or (info and info.modified < cutoff) then
          local path = directory .. id .. ".lua"
          local record = read_record(path, id)
          if record and dead(record) and os.remove(path) then
            os.remove(directory .. id .. ".snapshot")
            os.remove(directory .. id .. ".agent")
            os.remove(marker)
            removed = removed + 1
          end
        end
        kernel.ReleaseMutex(mutex)
      end
      if mutex ~= nil then kernel.CloseHandle(mutex) end
    end
  end
  ctx.send { type = "result", payload = { removed = removed } }
end }
