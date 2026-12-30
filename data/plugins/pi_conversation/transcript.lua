-- What a Pi conversation shows, from the entries of `agent_transcript` (`format=json`, `include_tools`). Pi writes each
-- tool call into the assistant text as one line, `→ name {json arguments}`, and lists the call IDs in `tool_call_ids`.
-- Each result is a separate entry with the `tool_call_id` of its call, and shows in the row of its call.
-- This module has no View and no Pi request.
local json = require "core.lsp.json"

local M = {}

local ARROW = "\u{2192} "
-- The argument that says most about a call, in this order. Another call shows its first text argument.
local TELLING = {"command", "path", "file_path", "pattern", "query", "url", "title", "task", "text", "action"}

local function one_line(text) return (text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")) end

-- The arguments as a table, or nil when Pi cut them and they are no longer JSON.
local function decode(arguments)
  local ok, value = pcall(json.decode, arguments)
  return ok and type(value) == "table" and value or nil
end

local function sorted_keys(values)
  local keys = {}
  for key in pairs(values) do if type(key) == "string" then keys[#keys + 1] = key end end
  table.sort(keys)
  return keys
end

-- The most telling text of a call, or nil.
local function telling(values)
  for _, key in ipairs(TELLING) do
    local value = values[key]
    if type(value) == "string" and value:find("%S") then return value end
  end
  for _, key in ipairs(sorted_keys(values)) do
    local value = values[key]
    if type(value) == "string" and value:find("%S") then return value end
  end
end

-- The path without the conversation's folder.
local function inside(path, root)
  if not root or root == "" then return path end
  local prefix = root:gsub("\\", "/"):gsub("/+$", "") .. "/"
  if path:sub(1, #prefix):gsub("\\", "/"):lower() == prefix:lower() then return path:sub(#prefix + 1) end
  return path
end

local function summary(arguments, root)
  local values = decode(arguments)
  if not values then
    -- Pi cut the arguments. Their first text is still worth showing.
    local text = arguments:match('^{"[^"]*":"(.*)$')
    text = text and text:gsub('","[%w_]+":.*$', ""):gsub("\\[nrt]", " "):gsub('\\(["\\/])', "%1") or arguments
    return one_line(inside(text, root))
  end
  local text = telling(values)
  return text and one_line(inside(text, root)) or next(values) and one_line(arguments) or ""
end

---The lines of a call's most telling text, such as its command, up to `max`. The last one says when there are more.
function M.call_lines(step, max)
  local values, lines = step.arguments and decode(step.arguments), {}
  local text = values and telling(values)
  -- Pi cut the arguments, so they are no longer JSON.
  if not values and step.arguments then
    text = (step.arguments:match('^{"[^"]*":"(.*)$') or ""):gsub("\\n", "\n"):gsub('\\(["\\/])', "%1")
  end
  for line in (text or ""):gmatch("[^\r\n]+") do
    if line:find("%S") then lines[#lines + 1] = (line:gsub("\t", "  ")) end
  end
  if #lines == 0 then lines[1] = step.summary end
  if #lines > max then
    lines[max] = lines[max] .. " …"
    for i = #lines, max + 1, -1 do lines[i] = nil end
  end
  return lines
end

-- "mcp__anvil__agent_read" as "agent_read".
local function tool_name(name) return name and (name:match("^mcp__.-__(.+)$") or name) or "tool" end

local function first_line(text)
  for line in text:gmatch("[^\n]+") do
    if line:find("%S") then return one_line(line) end
  end
  return ""
end

local function failed(output) return output ~= nil and (output.is_error == true or output.process_failed == true) end

-- A message from another agent: who sent it, and its text without Anvil's header.
local function sent_by_agent(message)
  local text, kind = message.text, message.custom_type
  if kind == "anvil-task" or kind == "anvil-steering" or kind == "anvil-reply" then
    local author, body = text:match("^Anvil agent %w+ from ([^\n]+)\n[^\n]*\n\n(.*)$")
    return author or "Agent", body or text
  end
end

local LINES = {model = "Model", thinking_level = "Thinking"}

---The blocks of `messages`, in order. `root` is the conversation's folder. Each block has a stable `key` and a `kind`:
---  "user"       a message to Pi, with `text` and `message`. `author` names another sender.
---  "assistant"  text from Pi, with `text`, `message` and `part`: its number among the texts of that message
---  "run"        tool calls and notices in a row, with `steps`. Each step has `key`, `name`, `summary`, `failed`,
---               `running`, `seconds`, `arguments`, `output` and `entries`: the entries to load when Pi cut them.
---               A step about subagents has their IDs in `agents`. A call also has its `id`, and `batch`: the ID of the message that made it.
---               `result` is the ID of its result: the key that its step had before the call itself loaded.
---  "summary"    Pi's summary of earlier turns, with `title` and `text`
---  "agents"     the subagents that Pi just started, with their IDs in `agents`
---  "line"       a change of model or thinking level, or a cache miss, with `text` and `tone`
---Blocks and steps have the `time` of their entry, as Pi writes it.
function M.blocks(messages, root)
  local blocks, calls, shown = {}, {}, {}
  local run
  local function add(block)
    if block.kind ~= "run" then run = nil end
    blocks[#blocks + 1] = block
    return block
  end
  local function step(value)
    if not run then run = add {kind = "run", key = value.key .. ":run", steps = {}} end
    run.steps[#run.steps + 1] = value
    return value
  end
  for _, message in ipairs(messages) do
    local role, id, text = message.role, message.id, (message.text or ""):gsub("\r\n", "\n")
    if role == "user" then
      add {kind = "user", key = id, text = text, message = message, time = message.timestamp}
    elseif role == "assistant" then
      local miss = message.cache_miss
      if type(miss) == "table" then add {kind = "line", key = id .. ":cache", text = M.cache_miss(miss), tone = "warning"} end
      local ids, call_index, part, prose = message.tool_call_ids or {}, 0, 0, {}
      local function flush()
        local body = table.concat(prose, "\n"):gsub("^%s*\n", ""):gsub("%s+$", "")
        prose = {}
        if body:find("%S") then
          add {kind = "assistant", key = id .. ":" .. part, text = body, message = message, part = part, time = message.timestamp}
          part = part + 1
        end
      end
      for line in (text .. "\n"):gmatch("(.-)\n") do
        local name, arguments
        if line:sub(1, #ARROW) == ARROW and call_index < #ids then name, arguments = line:sub(#ARROW + 1):match("^(%S+) ({.*)$") end
        if name then
          flush()
          call_index = call_index + 1
          local call = step {key = id .. ":call:" .. call_index, name = tool_name(name), summary = summary(arguments, root),
            arguments = arguments, running = true, id = ids[call_index], batch = id, time = message.timestamp, entries = message.capped and {message} or {}}
          calls[ids[call_index]] = call
        else
          prose[#prose + 1] = line
        end
      end
      flush()
    elseif role == "toolResult" then
      local call = calls[message.tool_call_id]
      if not call then
        call = step {key = id, name = tool_name(message.tool_name), summary = first_line(text), time = message.timestamp, entries = {}}
      end
      call.output, call.result, call.running, call.failed = text, id, nil, failed(message) or nil
      call.seconds = type(message.duration_ms) == "number" and message.duration_ms / 1000 or nil
      if message.truncated then call.entries[#call.entries + 1] = message end
      call.agents = type(message.subagents) == "table" and message.subagents or nil
      if call.agents and call.name == "subagent_start" then
        -- Calls that ran at once show their subagents together.
        local last = blocks[#blocks]
        if last.kind ~= "agents" then last = add {kind = "agents", key = id .. ":agents", agents = {}} end
        for _, agent in ipairs(call.agents) do last.agents[#last.agents + 1] = agent end
      end
    elseif role == "custom" then
      local author, body = sent_by_agent(message)
      if author then
        add {kind = "user", key = id, text = body, author = author, message = message, time = message.timestamp}
      else
        step {key = id, name = (message.custom_type or "notice"):gsub("[-_]", " "), summary = first_line(text), output = text,
          agents = type(message.subagents) == "table" and message.subagents or nil, notice = true, time = message.timestamp, entries = message.truncated and {message} or {}}
      end
    elseif role == "compaction_summary" or role == "branch_summary" then
      local title = role == "branch_summary" and "Summary of the other branch" or "Compacted context"
      if type(message.tokens_before) == "number" then title = title .. " · " .. M.tokens(message.tokens_before) .. " tokens" end
      add {kind = "summary", key = id, title = title, text = M.summary_markdown(text), message = message, time = message.timestamp}
    elseif LINES[role] and shown[role] ~= text then
      -- A new conversation starts with its model and its level. Only a change is news.
      local changed = shown[role] ~= nil
      shown[role] = text
      if changed then
        local label = LINES[role] .. ": " .. (role == "model" and text:gsub("^[^/]+/", "") or text)
        local last = blocks[#blocks]
        if last and last.change then last.text = last.text .. " · " .. label
        else add {kind = "line", key = id, text = label, change = true} end
      end
    end
  end
  return blocks
end

---What a folded run says: its tools by use, such as "8 bash · 3 read", and how many steps failed.
---`count` limits it to the first steps.
function M.run_summary(run, count)
  local counts, order, failures = {}, {}, 0
  for i = 1, count or #run.steps do
    local step = run.steps[i]
    if not counts[step.name] then order[#order + 1] = step.name; counts[step.name] = 0 end
    counts[step.name] = counts[step.name] + 1
    if step.failed then failures = failures + 1 end
  end
  for i, name in ipairs(order) do order[name] = i end
  table.sort(order, function(a, b)
    if counts[a] ~= counts[b] then return counts[a] > counts[b] end
    return order[a] < order[b]
  end)
  local parts = {}
  for i, name in ipairs(order) do
    if i > 4 then parts[#parts + 1] = "…"; break end
    parts[#parts + 1] = counts[name] .. " " .. name
  end
  return table.concat(parts, " · "), failures
end

-- A code block whose fence is longer than each fence in `text`.
local function fenced(text, language)
  local longest = 2
  for ticks in text:gmatch("`+") do longest = math.max(longest, #ticks) end
  local fence = ("`"):rep(longest + 1)
  return fence .. (language or "") .. "\n" .. text:gsub("%s+$", "") .. "\n" .. fence
end

local function diff(old, new)
  local lines = {}
  for line in (old .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = "-" .. line end
  for line in (new .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = "+" .. line end
  return table.concat(lines, "\n")
end

---An open step as Markdown: its arguments, then its output.
function M.detail(step)
  local parts = {}
  local values = step.arguments and decode(step.arguments)
  if values then
    local edits = values.edits
    if type(edits) ~= "table" and type(values.oldText or values.old_string) == "string" then edits = {values} end
    local function is_edits()
      if type(edits) ~= "table" or #edits == 0 then return false end
      for _, edit in ipairs(edits) do
        if type(edit) ~= "table" or type(edit.oldText or edit.old_string) ~= "string"
            or type(edit.newText or edit.new_string) ~= "string" then return false end
      end
      return true
    end
    local as_diff = is_edits()
    if as_diff then
      for _, edit in ipairs(edits) do
        parts[#parts + 1] = fenced(diff(edit.oldText or edit.old_string, edit.newText or edit.new_string), "diff")
      end
    end
    for _, key in ipairs(sorted_keys(values)) do
      local value = values[key]
      -- The row of the step already says the path.
      local hidden = key == "path" or key == "file_path"
        or as_diff and (key == "edits" or key:find("^old") or key:find("^new"))
      if type(value) == "string" and key == "command" then
        table.insert(parts, 1, fenced(value, "sh"))
      elseif not hidden and type(value) == "string" and value:find("\n") then
        parts[#parts + 1] = "**" .. key .. "**\n\n" .. fenced(value)
      elseif not hidden and value ~= json.null then
        local text = type(value) == "table" and json.encode(value) or tostring(value)
        if text ~= "" then parts[#parts + 1] = "**" .. key .. "** " .. fenced(text):gsub("^(`+)\n(.*)\n`+$", "`` %2 ``") end
      end
    end
  elseif step.arguments then
    parts[#parts + 1] = fenced(step.arguments)
  end
  local output = step.output
  if output and output:find("%S") then
    parts[#parts + 1] = step.notice and output or fenced(output, output:find("^@@") and "diff" or nil)
  end
  return table.concat(parts, "\n\n")
end

---A token count as Pi writes it: "999", "1.2k", "85k", "1.5M".
function M.tokens(count)
  if count < 1000 then return ("%d"):format(count) end
  if count < 10000 then return ("%.1fk"):format(count / 1000) end
  if count < 1000000 then return ("%dk"):format(math.floor(count / 1000 + 0.5)) end
  if count < 10000000 then return ("%.1fM"):format(count / 1000000) end
  return ("%dM"):format(math.floor(count / 1000000 + 0.5))
end

---Pi's notice for a cache miss, such as "Cache miss after 12m idle: 85k tokens re-billed (~$0.42)".
function M.cache_miss(miss)
  local idle, cost = tonumber(miss.idle_ms) or 0, tonumber(miss.cost) or 0
  local label = miss.model_changed == true and "Cache miss after model switch"
    or idle >= 300000 and ("Cache miss after %dm idle"):format(math.floor(idle / 60000 + 0.5)) or "Cache miss"
  return label .. ": " .. M.tokens(tonumber(miss.tokens) or 0) .. " tokens re-billed"
    .. (cost >= 0.01 and (" (~$%.2f)"):format(cost) or "")
end

local FILE_LISTS = {["read-files"] = "Read files", ["modified-files"] = "Changed files"}

---Pi's summary of earlier turns as Markdown. The file lists of its tags show as lists, and other tags go.
function M.summary_markdown(text)
  local out, listing = {}, false
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local close, tag, rest = line:match("^%s*<(/?)([a-z][a-z%-]*)>(.*)$")
    if tag then
      listing = close == "" and FILE_LISTS[tag] ~= nil
      if listing then out[#out + 1] = "\n### " .. FILE_LISTS[tag] .. "\n" end
      line = rest
    end
    if not tag or line:find("%S") then
      out[#out + 1] = listing and line:find("%S") and "- " .. line:match("^%s*(.-)%s*$") or line
    end
  end
  return (table.concat(out, "\n"):gsub("\n\n\n+", "\n\n"):gsub("^%s+", ""):gsub("%s+$", ""))
end

---The first line of a summary that is not a heading, such as its first goal, for a closed summary.
function M.summary_preview(markdown)
  for line in markdown:gmatch("[^\n]+") do
    if line:find("%S") and not line:find("^%s*#") then return one_line((line:gsub("^%s*[%-%*]%s+", ""):gsub("^%s*%d+%.%s+", ""))) end
  end
  return ""
end

---A running time in whole seconds: "4s", "3m 20s", "2h 5m".
function M.elapsed(seconds)
  seconds = math.max(0, math.floor(seconds))
  return seconds < 60 and seconds .. "s" or M.duration(seconds)
end

---The time until or since something, rounded to minutes: "45m", "3h 20m", "2d 4h".
function M.span(seconds)
  local minutes = math.max(1, math.floor(seconds / 60))
  if minutes < 60 then return minutes .. "m" end
  local hours, days = math.floor(minutes / 60), math.floor(minutes / 1440)
  if days == 0 then return hours .. "h" .. (minutes % 60 > 0 and " " .. minutes % 60 .. "m" or "") end
  return days .. "d" .. (hours % 24 > 0 and " " .. hours % 24 .. "h" or "")
end

---How much of a usage limit's time has gone, in percent: the use that spends the limit evenly. `key` is "session" or
---"weekly". Nil without a reset time, or after the reset.
function M.pace(limits, key, now)
  local reset, minutes = limits[key .. "ResetAt"], limits[key .. "WindowMinutes"]
  if type(reset) ~= "number" or reset / 1000 <= now then return nil end
  local window = (type(minutes) == "number" and minutes > 0 and minutes or key == "session" and 300 or 10080) * 60
  return math.max(0, math.min(100, (1 - (reset / 1000 - now) / window) * 100))
end

---The part of an unfinished answer that can show. A table shows its Markdown source while its last row is incomplete or
---its header has no rule yet, so those lines wait.
function M.live_text(text)
  local before, last = text:match("^(.*\n)([^\n]*)$")
  if not before then before, last = "", text end
  if last:find("^%s*|") then text = before elseif last ~= "" then return text end
  local above, header = text:match("^(.*\n)([^\n]*)\n$")
  if not above then above, header = "", text end
  if header:find("^%s*|") and not above:find("|[^\n]*\n$") then return above end
  return text
end

---The time of an entry in seconds, as `os.time` gives it. Nil without a valid time.
function M.time(timestamp)
  local year, month, day, hour, min, sec = tostring(timestamp or ""):match("^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)")
  if not year then return nil end
  -- Pi writes UTC. `os.time` reads its table as local time, so move it by the offset of that day.
  local as_local = os.time {year = year, month = month, day = day, hour = hour, min = min, sec = sec}
  local utc = os.date("!*t", as_local)
  utc.isdst = os.date("*t", as_local).isdst
  return as_local + os.difftime(as_local, os.time(utc))
end

---The local time of an entry, "14:32", with its date when that is not today. Nil without a valid time.
function M.clock(timestamp, now)
  local time = M.time(timestamp)
  if not time then return nil end
  now = now or os.time()
  local today = os.date("%Y%m%d", time) == os.date("%Y%m%d", now)
  return (os.date(today and "%H:%M" or "%b %d, %H:%M", time))
end

---A time span: "0.4s", "12s", "3m 20s", "2h 5m".
function M.duration(seconds)
  if seconds < 10 then return ("%.1fs"):format(seconds) end
  seconds = math.floor(seconds)
  if seconds < 60 then return seconds .. "s" end
  if seconds < 3600 then return ("%dm %ds"):format(math.floor(seconds / 60), seconds % 60) end
  return ("%dh %dm"):format(math.floor(seconds / 3600), math.floor(seconds / 60) % 60)
end

return M
