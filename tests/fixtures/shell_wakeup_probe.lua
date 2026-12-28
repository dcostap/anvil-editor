-- mod-version:3
-- Seam: a Tab Group's Wakeup in a closed Project, with a real shell, Machine server, Pi and clock on a private desktop.
-- Only the model is scripted. A Project makes a group with a snoozed, unloaded Pi, and unloads. At the Wakeup, the
-- Project must load without focus, and the Pi's conversation must get the prompt once.
if os.getenv("ANVIL_PROJECT_PROBE") ~= "wakeup" then return end
local core, common, config = require "core", require "core.common", require "core.config"
local json, storage = require "core.json", require "core.storage"
local root = assert(os.getenv("ANVIL_PROJECT_PROBE_ROOT"))
local path = core.root_project().path:gsub("\\", "/")
local PROMPT = "ANVIL_EXPLICIT_ANSWER at the Wakeup"
-- Terminal hosts refresh PATH from the registry. Select the test Pi in the shell instead.
config.plugins.terminal.shell = [[powershell.exe -NoLogo -NoProfile -NoExit -Command "$env:Path = (Split-Path -Parent $env:ANVIL_TEST_PI) + ';' + $env:Path"]]
config.plugins.terminal.prepare_session, config.plugins.terminal.prepare_pi = false, false

local function save(name, value)
 local file = assert(io.open(root .. "/" .. name .. ".lua", "wb"))
 file:write("return ", common.serialize(value)); file:close()
end
local function load(name)
 local file = io.open(root .. "/" .. name .. ".lua", "rb")
 if not file then return end
 local text = file:read("*a"); file:close(); return assert(loadstring(text))()
end
local function wait(fn, seconds, message)
 local deadline = system.get_time() + seconds
 repeat local value = fn(); if value then return value end; coroutine.yield(.02) until system.get_time() >= deadline
 error(message or "Wakeup probe timed out")
end
local function endpoint(project)
 for _, name in ipairs(system.list_dir(USERDIR .. "/control") or {}) do
  local file = name:match("^%d+%.json$") and io.open(USERDIR .. "/control/" .. name, "rb")
  if file then
   local ok, value = pcall(json.decode, file:read("*a")); file:close()
   if ok and type(value) == "table" and type(value.project) == "string" and common.path_equals(value.project, project) then
    return value
   end
  end
 end
end
-- One MCP tool call to this Project, as an agent makes it.
local calls = 0
local function call(name, args)
 calls = calls + 1
 local own = wait(function() return endpoint(path) end, 30, "The Project published no control endpoint")
 local reply
 require("core.http").post(own.url .. "/mcp", "application/json", nil, {
  body = json.encode{jsonrpc="2.0", id=calls, method="tools/call", params={name=name, arguments=args}},
  decode_json = false, timeout = 30,
  headers = {Authorization = "Bearer " .. own.token, ["Content-Type"] = "application/json"},
  on_done = function(success, failure, body) reply = {success, failure, body} end})
 wait(function() return reply end, 40, "No reply to " .. name)
 assert(reply[1], "MCP request failed: " .. tostring(reply[2]))
 local result = json.decode(reply[3]).result
 assert(not result.isError, name .. " failed: " .. json.encode(result))
 return result.structuredContent
end
local function part(run)
 core.add_background_thread(function()
  local ok, err = pcall(run)
  if not ok then save("project-error", {error = path:match("[^/]+$") .. ": " .. tostring(err)}) end
 end)
end

if path:match("/driver$") then
 core.add_background_thread(function()
  local shell, model
  local ok, err = pcall(function()
   for _, name in ipairs {"agent", "sessions"} do assert(common.mkdirp(root .. "/" .. name)) end
   model = assert(require("core.process_stream").start({os.getenv("ANVIL_TEST_NODE"), os.getenv("ANVIL_PROBE_MODEL"), root}, {stderr = true}))
   local port = wait(function() return model:read_line() end, 30, "The scripted model did not start")
   local file = assert(io.open(root .. "/agent/models.json", "wb"))
   file:write(json.encode{providers = {["anvil-test"] = {baseUrl = "http://127.0.0.1:" .. port .. "/v1",
    api = "openai-completions", apiKey = "local-test", models = {{id = "scripted", name = "Scripted", reasoning = false,
     input = {"text"}, contextWindow = 32768, maxTokens = 1024,
     cost = {input = 0, output = 0, cacheRead = 0, cacheWrite = 0}}}}}})
   file:close()
   shell = assert(require("core.process").start({EXEFILE, "--shell", root .. "/Project"},
    {stdin=process.REDIRECT_DISCARD, stdout=process.REDIRECT_DISCARD, stderr=process.REDIRECT_DISCARD}))
   local done = wait(function() return load("done") or load("project-error") end, 280, "The Project did not finish")
   assert(not done.error, done.error)
  end)
  local file = assert(io.open(os.getenv("ANVIL_PROJECT_PROBE_RESULT"), "wb"))
  file:write("return ", common.serialize{ok=ok, error=ok and nil or tostring(err), action="wakeup"})
  file:close()
  save("finish", {go=true})
  if shell then
   local deadline = system.get_time() + 15
   while shell:running() and system.get_time() < deadline do coroutine.yield(.1) end
   if shell:running() then shell:terminate(); shell:wait(1) end
  end
  if model then model:cancel() end
  core.exit(function() core.quit_request = true end, true)
 end)
elseif path == root .. "/Project" then
 part(function()
  local editor = core.open_file(path .. "/edited.txt")
  local other = root .. "/Replacement"
  call("project", {action = "open", path = other, request_id = "open"})
  local pi = wait(function() return load("snoozed") end, 180, "The other Project did not snooze its Pi")
  call("project", {action = "unload", path = other, request_id = "unload"})
  wait(function() return not endpoint(other) end, 30, "The other Project kept running")
  assert(os.time() < pi.wake, "The Wakeup came before the Project unloaded")
  local function state() return storage.load("wakeups", "state") or {} end
  local function delivered()
   local file = assert(io.open(pi.conversation, "rb")); local text = file:read("*a"); file:close()
   local count = 0
   for line in text:gmatch("[^\n]+") do
    if line:find('"custom_message"', 1, true) and line:find("anvil-wakeup", 1, true) and line:find(PROMPT, 1, true) then
     count = count + 1
    end
   end
   return count
  end
  local ok = pcall(wait, function() return delivered() > 0 and #(state().pending or {}) == 0 end, 200)
  assert(ok, "The prompt did not arrive: " .. common.serialize(state()))
  -- A second copy would come soon after the first one.
  local quiet = system.get_time() + 8
  wait(function() return system.get_time() > quiet end, 10)
  assert(delivered() == 1, "The prompt arrived " .. delivered() .. " times")
  assert(core.active_view == editor, "The Wakeup took the editor's focus")
  local file = assert(io.open(os.getenv("ANVIL_SURFACE_LOG"), "rb"))
  local text = file:read("*a"); file:close()
  for line in text:gmatch("[^\n]+") do
   assert(not (line:find("Shell selected loaded Project", 1, true) and line:find("Replacement", 1, true)),
    "The Wakeup selected its Project: " .. line)
  end
  save("delivered", {go = true})
  wait(function() return load("ended") end, 40, "The Pi did not end")
  save("done", {go = true})
 end)
 core.add_background_thread(function()
  wait(function() return load("finish") end, 300)
  require("core.command").perform("core:close_current_window")
 end)
elseif path == root .. "/Replacement" then
 part(function()
  local terminal_plugin, panes = require "plugins.terminal", require "core.panes"
  local first = load("snoozed")
  if first then
   -- The Wakeup loaded this Project again.
   wait(function() return load("delivered") or load("finish") end, 280)
   for _, view in ipairs(terminal_plugin.open_views()) do
    if view.session_id == first.terminal then
     view:end_session()
     save("ended", {go = true})
    end
   end
   return
  end
  local launched = call("pi_start", {cwd = path, provider = "anvil-test", model = "scripted", thinking = "off",
   task = "ANVIL_EXPLICIT_ANSWER first", request_id = "pi"})
  local ready
  wait(function()
   ready = call("operation_read", {operation = launched.operation})
   coroutine.yield(.2)
   return ready.status ~= "starting"
  end, 90, "Pi did not connect")
  assert(ready.status == "ready", ready.error)
  local view = assert(panes.find(ready.pane or launched.pane)).current_view
  local file = assert(io.open(USERDIR .. "/terminal-sessions/" .. ready.terminal .. ".agent", "rb"))
  local conversation = assert(file:read("*a"):match("\nsession=([^\r\n]+)")); file:close()
  wait(function()
   local saved = io.open(conversation, "rb")
   local text = saved and saved:read("*a") or ""
   if saved then saved:close() end
   return text:find("ANVIL_PARENT_RESULT", 1, true)
  end, 60, "Pi did not finish its task")
  -- Unload the Pi, so the Wakeup has the longest way to go.
  core.open_file(path .. "/edited.txt")
  wait(function() return not view:unload_blocker() end, 60, "Pi did not become idle")
  assert(view:unload())
  -- The next full minute with enough time to snooze and unload.
  local now = os.date("*t", os.time() + 90)
  call("tab_group", {action = "create", name = "Daily", wake_time = string.format("%02d:%02d", now.hour, now.min),
   wake_prompt = PROMPT, terminals = {ready.terminal}, request_id = "group"})
  call("snooze", {action = "set", terminal = ready.terminal, until_group_wakes = true, request_id = "snooze"})
  local wake = wait(function() return (storage.load("sidebar", "snoozes") or {})[ready.terminal] end, 20, "The Snooze was not saved")
  assert(core.save_workspace())
  save("snoozed", {terminal = ready.terminal, conversation = conversation, wake = wake})
 end)
end
