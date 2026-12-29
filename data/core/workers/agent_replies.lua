-- Reads what each agent said last from the end of its Pi session file, also for a Terminal that waits for revival.
-- `sessions` are Terminal Session IDs. `known` has the stamp of each reply that the caller has, so an unchanged file
-- is not read again. The answer has only the replies that changed.
local json = require "core.json"
local worker = {}

local TAILS = {128 * 1024, 2 * 1024 * 1024}
local TEXT_LIMIT, STEP_LIMIT, STEPS = 1200, 160, 3

local function read(path, limit)
  local file = io.open(path, "rb")
  local text = file and file:read(limit)
  if file then file:close() end
  return text
end

-- The live report of the agent comes before the Terminal's record, which a checkpoint writes.
local function session_file(directory, id)
  local report = read(directory .. id .. ".agent", 65536)
  local path = report and report:match("session=([^\r\n]+)")
  if path then return path end
  local text = read(directory .. id .. ".lua", 1024 * 1024)
  local chunk = text and load(text, "@session", "t", {})
  local ok, record = pcall(chunk or function() end)
  local saved = ok and type(record) == "table" and record.recovery_agent
  return type(saved) == "string" and saved:match("session=([^\r\n]+)") or nil
end

-- Cuts at a whole UTF-8 character.
local function cut(text, limit)
  if #text <= limit then return text end
  local stop = limit
  while stop > 0 and (text:byte(stop + 1) or 0) >= 0x80 and (text:byte(stop + 1) or 0) < 0xC0 do stop = stop - 1 end
  return text:sub(1, stop) .. "\u{2026}"
end

-- A call as one line, such as "bash: npm test". The first of these arguments tells the most.
local function step_text(call)
  local arguments, detail = type(call.arguments) == "table" and call.arguments or {}, nil
  for _, key in ipairs {"command", "path", "file_path", "url", "query", "pattern", "prompt", "task", "title", "text"} do
    if type(arguments[key]) == "string" and arguments[key]:find("%S") then detail = arguments[key]; break end
  end
  local name = tostring(call.name or "tool"):gsub("^mcp__.-__", "")
  return cut(detail and name .. ": " .. detail:gsub("%s+", " ") or name, STEP_LIMIT)
end

---The last reply in `text`, the end of a session file: `text`, and `steps`, the newest calls of the last turn, newest
---first. `whole` means that the text starts at the start of the file. Returns nil when the reply is not in it.
function worker.last_reply(text, whole)
  local lines, reply, steps, in_turn, parent = {}, nil, {}, true, nil
  for line in text:gmatch("[^\n]+") do lines[#lines + 1] = line end
  for index = #lines, whole and 1 or 2, -1 do
    local line = lines[index]
    -- A rewind appends a different branch to the same file. Follow its parents, including non-message entries.
    local ok, entry = pcall(json.decode, line)
    if ok and type(entry) == "table" and (not parent or entry.id == parent) then
      parent = entry.parentId
      local message = entry.type == "message" and entry.message
      if type(message) == "table" and message.role == "user" then in_turn = false
      elseif type(message) == "table" and message.role == "assistant" and message.stopReason == "error" then
        reply = reply or cut(type(message.errorMessage) == "string" and message.errorMessage or "Pi stopped with an error", TEXT_LIMIT)
        break
      elseif type(message) == "table" and message.role == "assistant" and type(message.content) == "table" then
        local parts = {}
        for i = #message.content, 1, -1 do
          local part = message.content[i]
          if type(part) == "table" and part.type == "toolCall" and in_turn and #steps < STEPS then
            steps[#steps + 1] = step_text(part)
          elseif type(part) == "table" and part.type == "text" and type(part.text) == "string" and part.text:find("%S") then
            table.insert(parts, 1, part.text)
          end
        end
        if not reply and #parts > 0 then reply = cut(table.concat(parts, "\n\n"), TEXT_LIMIT) end
      end
      if type(entry.id) == "string" and type(parent) ~= "string" then break end
      if reply and (not in_turn or #steps == STEPS) then break end
    end
  end
  if not reply and not whole then return nil end
  return {text = reply, steps = steps}
end

local function last_reply(path, size)
  for index, limit in ipairs(TAILS) do
    local file = io.open(path, "rb")
    if not file then return end
    local whole = size <= limit
    if not whole then file:seek("set", size - limit) end
    local reply = worker.last_reply(file:read("*a") or "", whole)
    file:close()
    if reply or whole then return reply end
    if index == #TAILS then return {steps = {}} end
  end
end

function worker.run(payload, context)
  local directory, changed = payload.userdir .. "/terminal-sessions/", {}
  for _, id in ipairs(payload.sessions) do
    if context.cancelled() then return end
    local path = id:find("^[0-9a-f]+$") and session_file(directory, id)
    local info = path and system.get_file_info(path)
    local known = payload.known[id]
    if info and info.type == "file" then
      local stamp = table.concat({path, tostring(info.modified), tostring(info.size)}, "|")
      if known ~= stamp then
        local reply = last_reply(path, info.size) or {steps = {}}
        reply.stamp = stamp
        changed[id] = reply
      end
    elseif path and known and known ~= path then
      -- /new reports its path before Pi creates the file.
      changed[id] = {stamp = path, steps = {}}
    end
  end
  context.send {type = "final", payload = {changed = changed}}
end

return worker
