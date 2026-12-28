-- Reads and commands of the `terminal` control tool. `view` is a TerminalView with a running session.
-- `run` and `wait` return a pending result, {poll, timeout_ms}. The transport calls `poll(timed_out)` until it
-- returns the result.
local M = {}

-- A shell can take a moment to read new input. Do not mistake the prompt before the command for its end.
local IDLE_SECONDS = 2
-- Text at the prompt is about to run, or it is a draft or an incomplete line.
local START_SECONDS = 5
local MAX_WAIT_MS = 30000

local function cursor(id) return id and string.format("c%d", id) end
local function cursor_id(text)
  if not text then return end
  return assert(tonumber(text:match("^c(%d+)$")), "Use a cursor from an earlier result")
end

local function status(view, command)
  if not view.session or view.state ~= "running" then return view.state == "running" and "closed" or view.state end
  if command.running then return "running" end
  -- A background child keeps the shell busy, but the shell takes a command at its prompt.
  if command.prompt then return "idle" end
  if view.busy == nil then return "unknown" end
  return view.busy and "running" or "idle"
end

local function page(view, args)
  if not view.session then return {} end
  local value, err = view.session:page {
    after = cursor_id(args.after), before = cursor_id(args.before), from_start = args.from_start,
    query = args.query, context = args.context, max_bytes = args.max_chars or 12000,
  }
  if not value then error(err, 0) end
  return value
end

local function result(view, args, fields)
  local command = view.session and view.session:command() or {}
  local value = page(view, args)
  local out = {terminal = view.session_id, status = status(view, command), text = value.text or "",
    before = cursor(value.first), after = cursor(value.last), older = value.older, newer = value.newer,
    lost = value.lost, matches = args.query and value.matches or nil}
  if out.status == "idle" then out.exit_code = command.exit_code end
  for key, field in pairs(fields or {}) do out[key] = field end
  return out
end

-- The cursor at the newest text.
local function here(view) return cursor(page(view, {max_chars = 1}).last) end

function M.read(view, args) return result(view, args) end

function M.input(view, args)
  local after = here(view)
  assert(view:write_input(args.text), "Terminal input was rejected")
  return {status = "accepted", after = after}
end

-- Runs one line at the shell's own prompt, as if the user typed it.
function M.run(view, args)
  local command = view.session:command()
  assert(not args.text:find("%c"), "Run takes one line without control characters. Use input for other text.")
  assert(command.prompt ~= "typed", "The prompt has unsent text. Do not run it with your command: ask the user, or clear it with input.")
  if not command.prompt then
    assert(not command.running and view.busy ~= true, "A command is running. Use wait, or input to answer it.")
    error("This shell does not report its commands. Use input with a carriage return, then wait.", 0)
  end
  local after = here(view)
  assert(view:write_input(args.text .. "\r"), "Terminal input was rejected")
  local started = system.get_time()
  return {timeout_ms = args.timeout_ms or MAX_WAIT_MS, poll = function(timed_out)
    local now = view.session and view.session:command()
    local fields = {}
    if now and view.state == "running" and now.finished == command.finished then
      if now.started == command.started and system.get_time() - started >= START_SECONDS then
        fields.status = "not_started"
      elseif not timed_out then return end
      fields.timed_out = timed_out or nil
    end
    return result(view, {after = after, max_chars = args.max_chars}, fields)
  end}
end

-- Waits until new text contains `query`, output stays quiet for `quiet_ms`, or no command runs.
function M.wait(view, args)
  assert(not (args.before or args.from_start or args.context), "Wait takes only after, query, quiet_ms, timeout_ms and max_chars")
  local after = args.after or here(view)
  local finished = view.session:command().finished
  local generation, changed, idle, checked
  return {timeout_ms = args.timeout_ms or MAX_WAIT_MS, poll = function(timed_out)
    local now, fields = system.get_time(), {}
    if view.session and view.state == "running" then
      local command = view.session:command()
      local current = view.session:stats().render_generation
      if current ~= generation then generation, changed = current, now end
      local found
      if args.query and checked ~= current then
        checked = current
        local value, err = view.session:page {after = cursor_id(after), query = args.query}
        if not value then error(err, 0) end
        fields.matches = value.matches
        found = value.matches > 0
      end
      if status(view, command) == "idle" then idle = idle or now else idle = nil end
      local ended = command.finished > finished
        or idle and now - idle >= (command.prompt == "typed" and START_SECONDS or IDLE_SECONDS)
      local quiet = args.quiet_ms and now - changed >= args.quiet_ms / 1000
      if not (found or ended or quiet or timed_out) then return end
      if args.query then fields.matches = found and fields.matches or 0 end
      fields.timed_out = timed_out and not (found or ended or quiet) or nil
    end
    return result(view, {after = after, max_chars = args.max_chars}, fields)
  end}
end

-- A result as text for the model: one line of facts, then the Terminal's own text without JSON escapes.
function M.format(value)
  local facts = {}
  for _, key in ipairs {"status", "exit_code", "timed_out", "matches", "older", "newer", "lost", "before", "after"} do
    if value[key] ~= nil and value[key] ~= false then facts[#facts + 1] = key .. "=" .. tostring(value[key]) end
  end
  return table.concat(facts, " ") .. "\n" .. value.text
end

return M
