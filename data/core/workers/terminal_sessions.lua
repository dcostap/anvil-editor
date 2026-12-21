local ffi = require "ffi"
local system = require "system"

ffi.cdef [[
  typedef struct { unsigned long low, high; } AnvilSessionFileTime;
  void * __stdcall OpenProcess(unsigned long access, int inherit, unsigned long pid);
  unsigned long __stdcall WaitForSingleObject(void *handle, unsigned long milliseconds);
  unsigned long __stdcall GetLastError(void);
  int __stdcall GetProcessTimes(void *handle, AnvilSessionFileTime *created,
    AnvilSessionFileTime *exited, AnvilSessionFileTime *kernel, AnvilSessionFileTime *user);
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

local function dead(record)
  if not valid(record) then return false end
  local process = kernel.OpenProcess(0x100000 + 0x1000, 0, record.host_pid)
  if process == nil then return kernel.GetLastError() == 87 end -- Invalid PID, not access denied.
  local ended = kernel.WaitForSingleObject(process, 0) == 0
  if not ended and type(record.host_creation_time) == "string" then
    local times = ffi.new("AnvilSessionFileTime[4]")
    if kernel.GetProcessTimes(process, times, times + 1, times + 2, times + 3) ~= 0 then
      local created = string.format("%08x%08x", tonumber(times[0].high), tonumber(times[0].low))
      ended = created ~= record.host_creation_time
    end
  end
  kernel.CloseHandle(process)
  return ended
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
  -- A session's log can outlive its record, so a failed session can be examined. Session logs use the same limit.
  if not payload.id then
    local logs = payload.userdir .. "/logs/"
    local oldest = os.time() - 7 * 24 * 60 * 60
    for _, name in ipairs(system.list_dir(logs) or {}) do
      if ctx.cancelled() then break end
      local id = name:match("^terminal%-session%-([0-9a-f]+)%.log$")
      if id and #id == 32 then
        local info = system.get_file_info(logs .. name)
        local _, _, reason = system.get_file_info(directory .. id .. ".lua")
        if info and info.modified < oldest and reason == "not_found" then os.remove(logs .. name) end
      end
    end
  end
  ctx.send { type = "result", payload = { removed = removed } }
end }
