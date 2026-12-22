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
local function host_state(record)
  return valid(record) and system.process_state(record.host_pid, record.host_creation_time) or "unknown"
end

local function read_record(path, id)
  local file = io.open(path, "rb")
  local text = file and file:read(1024 * 1024 + 1)
  if file then file:close() end
  local chunk = text and #text <= 1024 * 1024 and load(text, "@" .. path, "t", {})
  local ok, record = pcall(chunk or function() end)
  return ok and type(record) == "table" and record.session_id == id and record or nil
end

local function conversation_key(path)
  return path:gsub("/", "\\"):lower()
end

-- Pending revivals carry the *old* command in the record. The host serializes their
-- checks until the first launch publishes a live identity, not just a queued command.
local function check_owner(directory, id, listed, wanted)
  local text, report = nil, {}
  if listed then
    local file = io.open(directory .. id .. ".agent", "rb")
    text = file and file:read(65536)
    if file then file:close() end
    if text and #text < 65536 then
      for key, value in text:gmatch("([%w_]+)=([^\r\n]*)") do report[key] = value end
    end
    if report.session and conversation_key(report.session) ~= wanted then return end
  end
  local record = read_record(directory .. id .. ".lua", id)
  if not record then return nil, "Cannot read Terminal Session " .. id end
  if record.status == "exited" or record.resume_claimed ~= nil then return end
  if record.busy == false and not report.session then return end
  if not listed then
    local saved = (record.recovery_agent or ""):match("\nsession=([^\r\n]+)")
    if not saved or conversation_key(saved) ~= wanted then return end
  end
  local state, pid = host_state(record), record.interrupted_pid
  if state == "ended" then return end
  -- The record can be stale in either direction. A matching report from a live
  -- process cannot be ignored just because the last checkpoint showed an idle shell.
  local agent = tonumber(report.pid)
  local created = record.recovery_agent == text and record.agent_created or nil
  local live = agent and system.process_state(agent, created)
  if live == "ended" and state == "running" then return end
  if state ~= "running" or record.status ~= "running" or record.busy ~= true
      or not report.session or not agent or type(pid) ~= "number" then
    return nil, "Cannot verify Pi ownership in Terminal Session " .. id
  end
  if live == "running" and pid > 0 and (pid == agent or pid == tonumber(report.ppid)) then return id end
  return nil, "Waiting for the Pi process in Terminal Session " .. id
end

local function check_resume(directory, payload)
  local except, conversation = payload.except, payload.agent_session
  if payload.exe then
    local record = read_record(directory .. except .. ".lua", except)
    -- Queuing the decision does not mean the host received it. After acceptance
    -- it keeps its claim until a verified report or the end of the command.
    if record and not record.resume_pending then
      if record.resume_claimed then return {pending = true} end
      return {done = true, opened = record.resume_claimed == nil and (record.recovery_agent or "") ~= ""}
    end
    if payload.sent then return {pending = true} end
    if not record or not record.resume_claimed then return {error = "Waiting for the Pi launch claim"} end
    -- The host may have recovered a newer selection than the pre-launch record.
    -- Check and launch exactly the conversation for which it took the claim.
    local saved = (record.recovery_agent or ""):match("\nsession=([^\r\n]+)")
    if saved and saved ~= conversation then return {updated = record} end
  end
  local names, err = system.list_dir(directory)
  if not names then return {error = err or "Cannot list Terminal Sessions"} end
  local wanted, reports = conversation_key(conversation), {}
  for _, name in ipairs(names) do
    local id, ext = name:match("^([0-9a-f]+)%.(%w+)$")
    if id and #id == 32 and id ~= except then
      if ext == "agent" then reports[id] = true
      elseif ext == "lua" and not reports[id] then reports[id] = false end
    end
  end
  local uncertain
  for id, listed in pairs(reports) do
    local owner, reason = check_owner(directory, id, listed, wanted)
    if owner then return {owner = owner} end
    uncertain = uncertain or reason
  end
  if uncertain then return {error = uncertain} end
  if not payload.exe then return {} end
  local exe = system.get_file_info(payload.exe)
  local script = payload.script and system.get_file_info(payload.script)
  if not exe or exe.type ~= "file" or payload.script and (not script or script.type ~= "file") then
    return {error = "Cannot find the saved Pi executable or script"}
  end
  if conversation:find("%.jsonl$") then
    local info, reason, code = system.get_file_info(conversation)
    if not info and code == "not_found" then
      local dir = conversation:match("^(.+)[/\\][^/\\]+$")
      local parent = dir and system.get_file_info(dir)
      if parent and parent.type == "dir" then return {fresh = dir} end
    end
    if not info or info.type ~= "file" then return {error = reason or "Cannot inspect the Pi conversation"} end
  end
  return {}
end

return { run = function(payload, ctx)
  local directory = payload.userdir .. "/terminal-sessions/"
  if payload.agent_session then
    ctx.send { type = "result", payload = check_resume(directory, payload) }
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
          if record and host_state(record) == "ended" and os.remove(path) then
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
