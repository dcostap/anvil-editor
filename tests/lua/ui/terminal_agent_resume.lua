local ready = dofile("tests/fixtures/terminal_ready.lua")
local test = require "core.test"
local terminal = require "plugins.terminal"
local core = require "core"
local json = require "core.json"
local panes = require "core.panes"

local function wait_for(view, predicate, seconds)
  local deadline = system.get_time() + (seconds or 10)
  repeat
    if view and view.session then view:service_session(true) end
    if predicate() then return true end
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  return false
end

local function record(id)
  local text = assert(require("terminal_native").read_session_record(id))
  return assert(load(text, "session record", "t", {}))()
end

local ffi, kernel
if PLATFORM == "Windows" then
  ffi = require "ffi"
  ffi.cdef [[
    void * __stdcall OpenProcess(unsigned long access, int inherit, unsigned long pid);
    int __stdcall TerminateProcess(void *process, unsigned int code);
    unsigned long __stdcall WaitForSingleObject(void *handle, unsigned long milliseconds);
    int __stdcall CloseHandle(void *handle);
    int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char *, int, wchar_t *, int);
    void * __stdcall CreateFileW(const wchar_t *, unsigned long, unsigned long, void *, unsigned long, unsigned long, void *);
  ]]
  kernel = ffi.load("kernel32")
end

local function block_record(id)
  local path = USERDIR .. "/terminal-sessions/" .. id .. ".lua"
  local length = kernel.MultiByteToWideChar(65001, 0, path, -1, nil, 0)
  local wide = ffi.new("wchar_t[?]", length)
  test.equal(kernel.MultiByteToWideChar(65001, 0, path, -1, wide, length), length)
  local handle = kernel.CreateFileW(wide, 0x80000000, 1, nil, 3, 128, nil)
  test.ok(handle ~= ffi.cast("void *", -1))
  return function() kernel.CloseHandle(handle) end
end

local function screen_text(view)
  local capture = view.session and view.session:text_capture()
  return capture and capture.text or ""
end

local function checkpoint_on_detach(view, state)
  local path = record(state.session_id).snapshot_path
  test.ok(wait_for(view, function() return record(state.session_id).attached end))
  os.remove(path)
  view:detach_session()
  test.ok(wait_for(nil, function() return not record(state.session_id).attached end))
  test.ok(system.get_file_info(path), "host acknowledged detach without saving its screen")
end

-- The Meson test PATH omits user installs, so look where Node and Bun install themselves.
local function find_runtime(name)
  local localappdata, home = os.getenv("LOCALAPPDATA") or "", os.getenv("USERPROFILE") or ""
  local candidates = {}
  if name == "node" then
    candidates[1] = (os.getenv("ProgramFiles") or "") .. "/nodejs/node.exe"
    for _, entry in ipairs(system.list_dir(localappdata .. "/Programs") or {}) do
      if entry:find("^node%-") then candidates[#candidates + 1] = localappdata .. "/Programs/" .. entry .. "/node.exe" end
    end
  else
    candidates[1] = home .. "/.bun/bin/bun.exe"
    candidates[2] = localappdata .. "/Microsoft/WinGet/Links/bun.exe"
    local packages = localappdata .. "/Microsoft/WinGet/Packages"
    for _, entry in ipairs(system.list_dir(packages) or {}) do
      if entry:find("^Oven%-sh%.Bun_") then candidates[#candidates + 1] = packages .. "/" .. entry .. "/bun-windows-x64/bun.exe" end
    end
  end
  for _, path in ipairs(candidates) do
    if system.get_file_info(path) then return path end
  end
end

local function launches(dir)
  local file = io.open(dir .. "/launches.log", "rb")
  if not file then return {} end
  local result = {}
  for line in file:lines() do result[#result + 1] = json.decode(line) end
  file:close()
  return result
end

-- A launch's arguments without the status extension that Anvil's preload adds.
local function without_extension(args)
  local result = {}
  local i = 1
  while args[i] do
    if args[i] == "--extension" then i = i + 2 else result[#result + 1] = args[i]; i = i + 1 end
  end
  return result
end

local function session_file_name(dir)
  for _, entry in ipairs(system.list_dir(dir) or {}) do
    if entry:find("%.jsonl$") then return entry end
  end
end

test.describe("Terminal agent resume", function()
  test.it("runs Bun scripts and subcommands with the Terminal preload and inherited preloads", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("bun")
    test.skip_if(not exe, "bun is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/bun subcommands"
    system.mkdir(dir)
    local function write(name, text)
      local file = assert(io.open(dir .. "/" .. name, "wb"))
      file:write(text); file:close()
    end
    write("probe.cjs", [[
      console.log("BUN_" + process.argv[2] + "_OK");
    ]])
    write("probe.test.ts", [[
      import { test } from "bun:test";
      test("runs with the Terminal preload", () => {
        console.log("BUN_TEST_OK");
      });
    ]])
    write("package.json", [[{"scripts":{"hi":"bun probe.cjs RUN"}}]])
    write("inherited.cjs", [[console.log("INHERITED_PRELOAD_OK");]])
    local inherited = os.getenv("BUN_OPTIONS") or ""
    local view
    local ok, err = pcall(function()
      for _, options in ipairs { "", "--preload ./inherited.cjs", "--preload=./inherited.cjs" } do
        system.setenv("BUN_OPTIONS", options)
        view = ready(terminal.open { cwd = dir, shell = "cmd.exe /D /Q" })
        system.setenv("BUN_OPTIONS", inherited)
        for _, launch in ipairs {
          { "probe.cjs SCRIPT", "BUN_SCRIPT_OK" },
          { "test ./probe.test.ts", "BUN_TEST_OK" },
          { "run hi", "BUN_RUN_OK" },
        } do
          test.ok(view.session:write(string.format('"%s" %s\r', exe, launch[1])))
          test.ok(wait_for(view, function()
            return screen_text(view):find(launch[2], 1, true)
          end, 30), "Bun failed with " .. options .. ": " .. screen_text(view))
        end
        if options ~= "" then
          test.ok(screen_text(view):find("INHERITED_PRELOAD_OK", 1, true), "Bun lost the inherited preload")
        end
        view:on_close(); view = nil
      end
    end)
    system.setenv("BUN_OPTIONS", inherited)
    if view then view:on_close() end
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  for _, runtime in ipairs { "node", "bun" } do
    test.it("resumes the Pi session that a Pi on " .. runtime .. " had open when its host ended", function()
      test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
      local exe = find_runtime(runtime)
      test.skip_if(not exe, runtime .. " is not installed")
      terminal._set_native_for_tests(nil)
      local dir = USERDIR .. "/pi sessions " .. runtime
      system.mkdir(dir)
      local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
      local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
      local state = view:get_state()
      local handle = kernel.OpenProcess(0x100001, 0, view.session:stats().host_pid)
      local restored, held_record
      local ok, err = pcall(function()
        test.ok(view.session:write(string.format('"%s" "%s" --session-dir "%s" --model-events\r', exe, cli, dir)))
        test.ok(wait_for(view, function()
          local saved = record(state.session_id)
          return screen_text(view):find("FAKE_PI_READY", 1, true)
            and saved.interrupted_command and saved.interrupted_command:find("cli.js", 1, true)
        end), "Pi did not start: " .. screen_text(view))
        local first, current = session_file_name(dir)
        -- Model a scanner that permits reads but blocks replacement of the record.
        held_record = block_record(state.session_id)
        local function read_log()
          local file = assert(io.open(USERDIR .. "/logs/terminal-session-" .. state.session_id .. ".log", "rb"))
          local text = file:read("*a"); file:close(); return text
        end
        local log_start = #read_log() + 1
        test.ok(view:write_input("new\r"))
        test.ok(wait_for(view, function()
          return read_log():find("failure: registry write Windows error=", log_start, true)
        end), "the locked record did not block its replacement")
        held_record(); held_record = nil
        test.ok(wait_for(view, function()
          for _, name in ipairs(system.list_dir(dir)) do
            if name:match("%.jsonl$") and name ~= first then current = name end
          end
          local report = record(state.session_id).recovery_agent
          return current and report and report:find(current, 1, true)
        end), "the saved recovery report did not follow Pi's new conversation")
        checkpoint_on_detach(view, state)
        kernel.TerminateProcess(handle, 99); kernel.WaitForSingleObject(handle, 5000)
        restored = panes.place(function() return terminal.from_state(state) end, { placement = "current" })
        test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15),
          "revival did not resume Pi: " .. screen_text(restored))
        local resumed = without_extension(launches(dir)[2])
        test.equal(#resumed, 2)
        test.equal(resumed[1], "--session")
        test.equal(resumed[2]:match("[^/\\]+$"), current)
        local option = core.nag_view.options and core.nag_view.options[1]
        test.ok(not (option and option.rerun), "revival asked before resuming Pi")
      end)
      if held_record then held_record() end
      if core.nag_view.options and core.nag_view.options[1] and core.nag_view.options[1].rerun then
        core.nag_view.hovered_item = 2; require("core.command").perform("core:select_dialog_entry")
      end
      if restored then restored:on_close() end
      view:on_close()
      if kernel.WaitForSingleObject(handle, 0) == 258 then kernel.TerminateProcess(handle, 99) end
      kernel.CloseHandle(handle)
      test.ok(test.remove_tree(dir))
      test.ok(ok, err)
    end)

    test.it("reports the step of a Pi on " .. runtime .. " but gives a Pi subcommand no extension", function()
      test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
      local exe = find_runtime(runtime)
      test.skip_if(not exe, runtime .. " is not installed")
      terminal._set_native_for_tests(nil)
      local dir = USERDIR .. "/pi status " .. runtime
      system.mkdir(dir)
      local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
      local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
      local state = view:get_state()
      local ok, err = pcall(function()
        -- `pi update` reads --extension as a package to install.
        test.ok(view.session:write(string.format('"%s" "%s" update --session-dir "%s"\r', exe, cli, dir)))
        test.ok(wait_for(view, function() return #launches(dir) == 1 end), "pi update did not run")
        test.same(launches(dir)[1], {"update", "--session-dir", dir})
        test.ok(view.session:write(string.format('"%s" "%s" --session-dir "%s" --model-events\r', exe, cli, dir)))
        local saved
        test.ok(wait_for(view, function()
          saved = record(state.session_id)
          return saved.agent_step == "bash: npm test"
        end, 15), "Pi's step is missing: " .. screen_text(view))
        test.equal(saved.agent_step, "bash: npm test")
        test.equal(saved.agent_state, "working")
        test.ok(wait_for(view, function()
          saved = record(state.session_id)
          return saved.agent_model == "GPT Test" and view.agent_model == "GPT Test"
        end, 15), "Pi's selected model is missing")
        for _, name in ipairs {"Other Model", "Fable Test", "Claude Test"} do
          test.ok(view.session:write(name .. "\r"))
          test.ok(wait_for(view, function()
            saved = record(state.session_id)
            return saved.agent_model == name and view.agent_model == name
          end, 15), "Pi's selected model did not change to " .. name)
          test.equal(saved.agent_state, "working", "A model change changed Pi's run status")
          test.equal(saved.agent_step, "bash: npm test")
          local item = require("core.tab").describe({current_view=view}, 1)
          test.equal(item.terminal.model, name)
        end
        test.ok(view.session:write("suspend\r"))
        test.ok(wait_for(view, function()
          return screen_text(view):find("FAKE_PI_RESUMED", 1, true)
        end, 15), "Pi did not return from its external program")
        test.ok(wait_for(view, function()
          saved = record(state.session_id)
          return saved.agent_model == "Claude Test" and view.agent_model == "Claude Test"
        end, 15), "Pi lost its selected model after its terminal resumed")
        test.equal(require("core.tab").describe({current_view=view}, 1).terminal.model, "Claude Test")
        test.ok(view.session:write("idle\r"))
        test.ok(wait_for(view, function() return record(state.session_id).agent_state == "idle" end, 15))
        test.equal(record(state.session_id).agent_model, "Claude Test", "An idle Pi lost its selected model")
      end)
      view:on_close()
      test.ok(ok, err)
    end)
  end

  test.it("resumes the same idle Pi conversation when its closed Pane reopens", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi closed pane"
    system.mkdir(dir)
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    -- Store PowerShell can start a direct child outside the Terminal's job.
    local pwsh = os.getenv("LOCALAPPDATA") .. "/Microsoft/WindowsApps/Microsoft.PowerShell_8wekyb3d8bbwe/pwsh.exe"
    local store = system.get_file_info(pwsh)
    local shell = store and ('"%s" -NoLogo -NoProfile'):format(pwsh) or "cmd.exe /D /Q"
    local view = ready(terminal.open { cwd = system.getcwd(), shell = shell })
    local id = view.session_id
    local restored
    local ok, err = pcall(function()
      test.ok(view:write_input((store and "& " or "") .. string.format('"%s" "%s" --session-dir "%s" --model-events\r', exe, cli, dir)))
      test.ok(wait_for(view, function()
        return screen_text(view):find("FAKE_PI_READY", 1, true)
          and record(id).interrupted_pid > 0
      end, 30), "The host did not detect Pi: " .. screen_text(view))
      local first, current = session_file_name(dir)
      test.ok(view:write_input("new\r"))
      test.ok(wait_for(view, function()
        for _, name in ipairs(system.list_dir(dir)) do
          if name:match("%.jsonl$") and name ~= first then current = name end
        end
        return current and (record(id).recovery_agent or ""):find(current, 1, true)
      end, 30), "The host did not record the new conversation")
      test.ok(view:write_input("idle\r"))
      test.ok(wait_for(view, function() return record(id).agent_state == "idle" end, 30))
      test.ok(panes.close(panes.pane_for_view(view)), "closing idle Pi asked for confirmation")
      test.not_ok(terminal.session_available(id), "a closed Terminal stayed available outside Reopen")
      test.ok(require("core.command").perform("core:reopen_last_closed_pane"))
      restored = panes.active().current_view
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30),
        "Reopen did not resume Pi: " .. screen_text(restored))
      test.equal(restored.session_id, id)
      local resumed = without_extension(launches(dir)[2])
      test.equal(#resumed, 2)
      test.equal(resumed[1], "--session")
      test.equal(resumed[2]:match("[^/\\]+$"), current)
    end)
    if restored then restored:on_close() end
    view:on_close()
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("does not resume a Pi conversation that another running Terminal has open", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi open elsewhere"
    system.mkdir(dir)
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
    local id = view.session_id
    local other, restored
    local ok, err = pcall(function()
      test.ok(view:write_input(string.format('"%s" "%s" --session-dir "%s" --model-events\r', exe, cli, dir)))
      test.ok(wait_for(view, function()
        return screen_text(view):find("FAKE_PI_READY", 1, true) and (record(id).recovery_agent or "") ~= ""
      end, 30), "Pi did not start: " .. screen_text(view))
      test.ok(view:write_input("idle\r"))
      test.ok(wait_for(view, function() return record(id).agent_state == "idle" end, 30))
      test.ok(panes.close(panes.pane_for_view(view)), "closing idle Pi asked for confirmation")
      -- Another Terminal opens the same conversation, as /resume does.
      local file = dir .. "/" .. session_file_name(dir)
      other = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
      test.ok(other:write_input(string.format('"%s" "%s" --session "%s"\r', exe, cli, file)))
      test.ok(wait_for(other, function()
        return (record(other.session_id).recovery_agent or ""):find(session_file_name(dir), 1, true)
      end, 30), "the other Pi did not start: " .. screen_text(other))
      test.ok(require("core.command").perform("core:reopen_last_closed_pane"))
      restored = panes.active().current_view
      test.equal(restored.session_id, id)
      -- A device opening the same row during recovery must get a shell, not a promise of a second Pi.
      local control = require("core.control").new()
      local job = control:call("terminal", {action = "revive", terminal = id, request_id = "resume"}, "test")
      test.ok(wait_for(restored, function()
        control:tick()
        return record(id).recovery_agent == "" and control:call("operation_read", {operation = job.operation}, "test").status == "ready"
      end, 30),
        "the revived Terminal kept the conversation that the other Terminal has open")
      test.equal(control:call("operation_read", {operation = job.operation}, "test").pi, false)
      test.equal(#launches(dir), 2, "revival resumed a conversation that another Pi has open")
    end)
    if restored then restored:on_close() end
    if other then other:on_close() end
    view:on_close()
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("resumes the same Pi after End when the Workspace has lost the saved screen", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi sessions ended"
    system.mkdir(dir)
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
    local state = view:get_state()
    local handle = kernel.OpenProcess(0x100001, 0, view.session:stats().host_pid)
    local previous_quit = core.quit_request
    local restored
    local ok, err = pcall(function()
      test.ok(view.session:write(string.format('"%s" "%s" --session-dir "%s"\r', exe, cli, dir)))
      test.ok(wait_for(view, function()
        local saved = record(state.session_id)
        return screen_text(view):find("FAKE_PI_READY", 1, true)
          and saved.interrupted_command and saved.interrupted_command:find("cli.js", 1, true)
      end), "Pi did not start: " .. screen_text(view))
      core.quit(true)
      test.ok(core.nag_view.visible, "quit did not ask about the Terminal")
      for i, option in ipairs(core.nag_view.options) do
        if option.action == "end" then
          core.nag_view:change_hovered(i)
          test.ok(require("core.command").perform "core:select_dialog_entry")
          break
        end
      end
      test.ok(core.quit_request ~= previous_quit, "the End answer did not accept quit")
      core.quit_request = previous_quit
      require("terminal_native").finish_close_commands()
      test.equal(kernel.WaitForSingleObject(handle, 10000), 0, "End did not end the host")
      test.ok(os.remove(record(state.session_id).snapshot_path))
      restored = terminal.from_state(state, nil, "workspace")
      test.equal(restored.state, "deferred")
      panes.place(function() return restored end, { placement = "current" })
      restored:update()
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15),
        "the ended Terminal did not resume Pi: " .. screen_text(restored))
      test.equal(restored.session_id, state.session_id)
      local resumed = without_extension(launches(dir)[2])
      test.equal(resumed[1], "--session")
      test.equal(resumed[2]:match("[^/\\]+$"), session_file_name(dir))
    end)
    core.quit_request = previous_quit
    if restored then restored:on_close() end
    view:on_close()
    if kernel.WaitForSingleObject(handle, 0) == 258 then kernel.TerminateProcess(handle, 99) end
    kernel.CloseHandle(handle)
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  -- Starts the fake Pi in the default shell and waits until the record names it.
  local function start_pi(exe, dir, view, session)
    view = ready(view or terminal.open { cwd = system.getcwd() })
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    local options = session and string.format('--session "%s" --model-events', session)
      or string.format('--session-dir "%s" --model-events', dir)
    test.ok(view:write_input(string.format('& "%s" "%s" %s\r', exe, cli, options)))
    test.ok(wait_for(view, function()
      local saved = record(view.session_id)
      return screen_text(view):find("FAKE_PI_READY", 1, true) and saved.interrupted_pid > 0
        and saved.recovery_agent ~= ""
    end), "Pi did not start: " .. screen_text(view))
    return view
  end

  local function finish(view)
    local state, host = view:get_state(), view.session:stats().host_pid
    view:end_session()
    require("terminal_native").finish_close_commands()
    test.ok(wait_for(nil, function() return system.process_state(host) == "ended" end, 30))
    return state
  end

  local function recovery_case(name, folder, run)
    test.it(name, function()
      test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
      local exe = find_runtime("node")
      test.skip_if(not exe, "node is not installed")
      terminal._set_native_for_tests(nil)
      local dir = USERDIR .. "/" .. folder
      system.mkdir(dir)
      local views, release = {}
      local function open(state, shell)
        local view = state and terminal.from_state(state) or terminal.TerminalView {cwd = system.getcwd(), shell = shell}
        views[#views + 1] = view
        return view
      end
      local function block(view)
        release = block_record(view.session_id)
        return function() release(); release = nil end
      end
      local ok, err = pcall(run, exe, dir, open, block)
      if release then release() end
      for _, view in ipairs(views) do view:on_close() end
      require("terminal_native").finish_close_commands()
      test.ok(test.remove_tree(dir))
      test.ok(ok, err)
    end)
  end

  -- Ends Pi's own process as Windows does when it runs out of memory. Its shell stays.
  local function kill_pi(view)
    local pid = tonumber(record(view.session_id).recovery_agent:match("pid=(%d+)"))
    local process = kernel.OpenProcess(0x100001, 0, pid)
    test.ok(kernel.TerminateProcess(process, 3) ~= 0 and kernel.WaitForSingleObject(process, 5000) == 0)
    kernel.CloseHandle(process)
  end

  for _, shell in ipairs { "PowerShell", "cmd.exe" } do
    recovery_case("keeps a Pi that crashed in " .. shell .. " and resumes it on Enter", "pi crash " .. shell, function(exe, dir, open)
      local view
      if shell == "cmd.exe" then
        view = ready(open(nil, "cmd.exe /D /Q"))
        local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
        test.ok(view:write_input(string.format('"%s" "%s" --session-dir "%s" --model-events\r', exe, cli, dir)))
        test.ok(wait_for(view, function() return record(view.session_id).recovery_agent ~= "" end, 30))
      else view = start_pi(exe, dir, open()) end
      test.ok(view:write_input("title Volvo COPILOT\r"))
      test.ok(wait_for(view, function() return record(view.session_id).title == "Volvo COPILOT" end, 30))
      local id, host = view.session_id, view.session:stats().host_pid
      kill_pi(view)
      test.ok(wait_for(view, function() return view.state == "deferred" end, 30),
        "a crashed Pi left a plain shell: " .. view:get_name())
      test.equal(view.session_id, id)
      test.equal(view:get_name(), "Volvo COPILOT")
      test.equal(view.agent_app, "pi")
      test.equal(view.agent_state, "error", "the Sidebar shows no mark for the crash")
      test.ok(wait_for(nil, function() return system.process_state(host) == "ended" end, 30))
      -- A restart of Anvil reads only the record.
      local saved = record(id)
      test.equal(saved.title, "Volvo COPILOT")
      test.equal(saved.agent_state, "error")
      test.equal(#launches(dir), 1, "Pi started again before the user looked")
      test.ok(view:on_key_pressed("return"))
      test.ok(wait_for(view, function() return #launches(dir) == 2 end, 30), "Enter did not resume Pi")
      test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
      test.ok(wait_for(view, function() return record(id).recovery_agent ~= "" and not record(id).resume_claimed end, 30))
      -- Pi can crash again in the resumed shell, which hides Pi's exit code.
      kill_pi(view)
      test.ok(wait_for(view, function() return view.state == "deferred" end, 30), "the second crash lost Pi")
    end)
  end

  recovery_case("keeps a crashed Pi in the record while no Anvil shows it", "pi crash detached", function(exe, dir, open)
    local view = start_pi(exe, dir, open())
    local state = view:get_state()
    view:detach_session()
    test.ok(wait_for(nil, function() return not record(state.session_id).attached end, 30))
    kill_pi(state)
    test.ok(wait_for(nil, function() return record(state.session_id).resume_pending end, 30), "the host forgot Pi")
    local attached = open(state)
    test.ok(wait_for(attached, function() return #launches(dir) == 2 end, 30))
    test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
  end)

  recovery_case("leaves the shell when the user quits Pi", "pi quit", function(exe, dir, open)
    local view = start_pi(exe, dir, open())
    test.ok(view:write_input("exit\r"))
    test.ok(wait_for(view, function() return view.busy == false and record(view.session_id).recovery_agent == "" end, 30))
    test.not_ok(wait_for(view, function() return view.state ~= "running" or view.agent_app end, 1.5))
  end)

  recovery_case("tracks Pi ahead of a background shell child", "pi background", function(exe, dir, open)
    local view = ready(open(nil, "cmd.exe /D /Q"))
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    test.ok(view:write_input(string.format('start "" /b ping.exe -n 90 127.0.0.1 >nul & "%s" "%s" --session-dir "%s"\r', exe, cli, dir)))
    test.ok(wait_for(view, function() return record(view.session_id).recovery_agent ~= "" end, 20),
      "the background child hid Pi")
    local restored = open(finish(view))
    test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30))
    test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
  end)

  recovery_case("recovers a switch that reached the Pi report but not the host record", "pi switch crash", function(exe, dir, open, block)
    local view = start_pi(exe, dir, open())
    local state, first = view:get_state(), session_file_name(dir)
    local unblock = block(view)
    test.ok(view:write_input("new\r"))
    local current
    test.ok(wait_for(view, function()
      local f = io.open(USERDIR .. "/terminal-sessions/" .. state.session_id .. ".agent", "rb")
      if not f then return end
      current = f:read("*a"):match("session=([^\r\n]+)"); f:close()
      return current and not current:find(first, 1, true)
    end, 30))
    local host = kernel.OpenProcess(0x100001, 0, view.session:stats().host_pid)
    test.ok(kernel.TerminateProcess(host, 99) ~= 0 and kernel.WaitForSingleObject(host, 5000) == 0)
    kernel.CloseHandle(host); unblock(); view:detach_session()
    local restored = open(state)
    test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30))
    test.equal(without_extension(launches(dir)[2])[2], current)
  end)

  recovery_case("keeps recovery if the automatic command fails before Pi starts", "pi failed launch", function(exe, dir, open)
    local state = finish(start_pi(exe, dir, open()))
    local saved = record(state.session_id).recovery_agent
    local old = os.getenv("NODE_OPTIONS") or ""
    system.setenv("NODE_OPTIONS", "--invalid-anvil-test-option")
    local ok, failed = pcall(open, state)
    system.setenv("NODE_OPTIONS", old)
    test.ok(ok, failed)
    test.ok(wait_for(failed, function()
      local r = record(state.session_id)
      return r.command_finished > 0 and not r.resume_claimed and screen_text(failed):find("not allowed", 1, true)
    end, 30), "the failed resume did not release its claim")
    finish(failed)
    test.equal(record(state.session_id).recovery_agent, saved)
    local restored = open(state)
    test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30))
    test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
  end)

  recovery_case("releases a fast failed cmd.exe launch without losing recovery", "pi failed cmd", function(exe, dir, open)
    local original = ready(open(nil, "cmd.exe /D /Q"))
    local cli = system.getcwd() .. "/tests/fixtures/fake-pi/dist/cli.js"
    test.ok(original:write_input(string.format('"%s" "%s" --session-dir "%s"\r', exe, cli, dir)))
    test.ok(wait_for(original, function() return record(original.session_id).recovery_agent ~= "" end, 30))
    local state = finish(original)
    local old = os.getenv("NODE_OPTIONS") or ""
    system.setenv("NODE_OPTIONS", "--invalid-anvil-test-option")
    local ok, failed = pcall(open, state)
    system.setenv("NODE_OPTIONS", old)
    test.ok(ok, failed)
    test.ok(wait_for(failed, function() return screen_text(failed):find("not allowed", 1, true) end, 30))
    test.ok(wait_for(failed, function() return not record(state.session_id).resume_claimed end, 10), "cmd kept the claim")
    failed:detach_session()
    local attached = ready(open(state))
    local restored = open(finish(attached))
    test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30))
  end)

  recovery_case("continues the pending ownership check after reattaching", "pi pending attach", function(exe, dir, open)
    local state = finish(start_pi(exe, dir, open()))
    local file = dir .. "/" .. session_file_name(dir)
    test.ok(os.rename(file, file .. ".held")); test.ok(system.mkdir(file))
    local pending = open(state)
    test.ok(wait_for(pending, function()
      return pending.state == "running" and record(state.session_id).resume_claimed and not pending.agent_resume_command
    end, 30))
    pending:detach_session()
    test.ok(wait_for(nil, function() return not record(state.session_id).attached end, 30))
    test.ok(test.remove_tree(file)); test.ok(os.rename(file .. ".held", file))
    local attached = open(state)
    test.ok(wait_for(attached, function() return #launches(dir) == 2 end, 20), "reattachment stranded Pi")
    test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
  end)

  recovery_case("does not add a pending resume to a line the user started", "pi typed line", function(exe, dir, open)
    local state = finish(start_pi(exe, dir, open()))
    local saved = record(state.session_id).recovery_agent
    -- A folder in place of the conversation keeps the ownership check pending.
    local file = dir .. "/" .. session_file_name(dir)
    test.ok(os.rename(file, file .. ".held")); test.ok(system.mkdir(file))
    local view = ready(open(state))
    -- The prompt can wrap anywhere in the line.
    local function shown() return (screen_text(view):gsub("%s*\n", "")) end
    test.ok(wait_for(view, function()
      return record(state.session_id).resume_claimed and not view.agent_resume_command
    end, 30))
    test.ok(view:on_text_input("echo TYPED_"))
    test.ok(wait_for(view, function() return shown():find("echo TYPED_", 1, true) end, 30))
    test.ok(test.remove_tree(file)); test.ok(os.rename(file .. ".held", file))
    test.ok(wait_for(view, function() return not view.agent_resume_session end, 60), "the resume never settled")
    test.equal(record(state.session_id).recovery_agent, saved, "typing discarded the saved conversation")
    test.ok(view:on_text_input("LINE"))
    test.ok(view:on_key_pressed("return"))
    test.ok(wait_for(view, function() return select(2, shown():gsub("TYPED_LINE", "")) == 2 end, 30),
      "the typed line did not run alone: " .. screen_text(view))
    test.not_ok(shown():find("Start-Process", 1, true), screen_text(view))
    test.equal(#launches(dir), 1)
  end)

  recovery_case("rechecks an undelivered resume after transport reconnect", "pi transport", function(exe, dir, open)
    local state = finish(start_pi(exe, dir, open()))
    local restored = open(state)
    -- Simulate a queued write lost with the pipe before it reaches the host.
    local write = restored.write_input
    function restored:write_input(text, resume)
      if not resume then return write(self, text, resume) end
      self.write_input = nil
      require("terminal_native")._break_transport_for_tests(self.session)
      return true
    end
    test.ok(wait_for(restored, function() return restored.session:stats().attach_count > 1 end, 30))
    test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15), "the queued launch was lost with the pipe")
    test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
  end)

  recovery_case("does not discard recovery for a stale busy record after Pi exits", "pi stale owner", function(exe, dir, open, block)
    local state = finish(start_pi(exe, dir, open()))
    local other = start_pi(exe, dir, open(), dir .. "/" .. session_file_name(dir))
    local unblock = block(other)
    test.ok(other:write_input("exit\r"))
    test.ok(wait_for(other, function() return other.busy == false end, 30))
    local restored = open(state)
    test.ok(wait_for(restored, function()
      return #launches(dir) == 3 or record(state.session_id).recovery_agent == ""
    end, 30))
    unblock()
    test.ok(wait_for(other, function() return record(other.session_id).recovery_agent == "" end, 30))
    test.equal(#launches(dir), 3, "the other Pi was gone but its stale record blocked revival")
  end)

  recovery_case("holds the launch claim through detach until the live record is published", "pi blocked publication", function(exe, dir, open, block)
    local one = finish(start_pi(exe, dir, open()))
    local two = finish(start_pi(exe, dir, open(), dir .. "/" .. session_file_name(dir)))
    local first = open(one)
    -- Let the shell attach but don't let its View dispatch the resume yet.
    test.ok(wait_for(nil, function()
      local _, status = first.session:update()
      return status.kind == "running" and not status.replaying and record(one.session_id).resume_claimed
    end, 30))
    local host = first.session:stats().host_pid
    local unblock = block(first)
    test.ok(wait_for(first, function()
      local log = io.open(USERDIR .. "/logs/terminal-session-" .. one.session_id .. ".log", "rb")
      if not log then return end
      local text = log:read("*a"); log:close()
      return #launches(dir) == 3 and text:find("live or new command released", 1, true)
    end, 30))
    first:detach_session()
    local second = open(two)
    test.ok(wait_for(second, function() return second.state == "running" end, 30))
    local duplicate = wait_for(second, function() return #launches(dir) > 3 end, 3)
    unblock()
    local attached = ready(open(one))
    test.equal(attached.session:stats().host_pid, host, "detach killed the host when it could not replace its record")
    test.not_ok(duplicate, "the second Terminal wrote while the first Pi was live but not yet published")
    test.ok(wait_for(second, function() return record(two.session_id).recovery_agent == "" end, 30))
    test.equal(#launches(dir), 3)
    test.equal(attached.session_id, one.session_id)
  end)

  test.it("resumes only one writer when two saved Terminals revive the same conversation together", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/simultaneous Pi revival"
    system.mkdir(dir)
    local first, second, a, b
    local ok, err = pcall(function()
      first = start_pi(exe, dir, terminal.TerminalView {cwd = system.getcwd()})
      local one = finish(first)
      local file = dir .. "/" .. session_file_name(dir)
      second = start_pi(exe, dir, terminal.TerminalView {cwd = system.getcwd()}, file)
      local two = finish(second)
      a, b = terminal.from_state(one), terminal.from_state(two)
      test.ok(wait_for(a, function()
        b:service_session(true)
        local count = #launches(dir)
        return count > 3 or count == 3 and (record(one.session_id).recovery_agent == ""
          or record(two.session_id).recovery_agent == "")
      end, 30), "the two revivals did not resolve ownership")
      test.equal(#launches(dir), 3, "both Terminals resumed the same conversation")
    end)
    if a then a:on_close() end
    if b then b:on_close() end
    if first then first:on_close() end
    if second then second:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("reports Pi on explicit revival and resumes the saved conversation without a Workspace Pane", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi revived by device"
    system.mkdir(dir)
    local view, restored
    local ok, err = pcall(function()
      -- End leaves a record; closing a Pane instead would delete or mark it closed.
      view = start_pi(exe, dir, terminal.TerminalView {cwd = system.getcwd()})
      local id, host = view.session_id, view.session:stats().host_pid
      view:end_session()
      require("terminal_native").finish_close_commands()
      test.ok(wait_for(nil, function() return system.process_state(host) == "ended" end, 30))
      local control = require("core.control").new()
      local job = control:call("terminal", {action = "revive", terminal = id, request_id = "resume"}, "test")
      restored = panes.find(job.pane).current_view
      test.ok(wait_for(restored, function()
        control:tick()
        return #launches(dir) == 2 and control:call("operation_read", {operation = job.operation}, "test").status ~= "starting"
      end, 30),
        "Pi did not resume: " .. tostring(restored.state) .. " " .. tostring(restored.launch_error) .. " " .. screen_text(restored))
      local result = control:call("operation_read", {operation = job.operation}, "test")
      test.equal(result.status, "ready")
      test.equal(result.terminal, id)
      test.ok(result.pi)
      local args = without_extension(launches(dir)[2])
      test.equal(args[1], "--session")
      test.equal(args[2]:match("[^/\\]+$"), session_file_name(dir))
    end)
    if restored then restored:on_close() end
    if view then view:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("keeps a running Pi in the record when its report cannot be read", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi report unreadable"
    system.mkdir(dir)
    local view, report, hidden
    local ok, err = pcall(function()
      view = start_pi(exe, dir)
      local pid = record(view.session_id).interrupted_pid
      -- Pi can start outside the shell's Windows job. Then its report is the host's only way to find it.
      report = USERDIR .. "/terminal-sessions/" .. view.session_id .. ".agent"
      hidden = report .. ".hidden"
      test.ok(os.rename(report, hidden))
      local changed = wait_for(view, function() return record(view.session_id).interrupted_pid ~= pid end, 3)
      test.not_ok(changed, "a failed report read removed the running Pi from the record")
    end)
    if hidden and system.get_file_info(hidden) then os.rename(hidden, report) end
    if view then view:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("resumes Pi from its report when the record lost Pi's process", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi record lost"
    system.mkdir(dir)
    local view, restored
    local ok, err = pcall(function()
      view = start_pi(exe, dir)
      local state, host = view:get_state(), view.session:stats().host_pid
      view:end_session()
      require("terminal_native").finish_close_commands()
      test.ok(wait_for(nil, function() return system.process_state(host) == "ended" end), "End did not end the host")
      -- An older host saved a running Pi without its process. The record still shows Pi's status.
      local path = USERDIR .. "/terminal-sessions/" .. state.session_id .. ".lua"
      local file = assert(io.open(path, "rb"))
      local text = file:read("*a"); file:close()
      text = text:gsub("\n  interrupted_command = [^\n]*", '\n  interrupted_command = "",', 1)
        :gsub("\n  interrupted_pid = %d+", "\n  interrupted_pid = 0", 1)
        :gsub("\n  recovery_agent = [^\n]*", '\n  recovery_agent = "",', 1)
      file = assert(io.open(path, "wb")); file:write(text); file:close()
      local saved = record(state.session_id)
      test.equal(saved.interrupted_pid, 0)
      test.equal(saved.agent_app, "pi")
      -- Drop the first Client before it can dispatch the legacy report.
      restored = terminal.from_state(state)
      test.ok(wait_for(nil, function()
        local _, status = restored.session:update()
        return status.kind == "running" and not status.replaying
      end, 30))
      restored:detach_session()
      test.ok(wait_for(nil, function() return not record(state.session_id).attached end, 30))
      restored = panes.place(function() return terminal.from_state(state) end, { placement = "current" })
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15),
        "reattachment did not resume legacy Pi: " .. screen_text(restored))
      local resumed = without_extension(launches(dir)[2])
      test.equal(resumed[1], "--session")
      test.equal(resumed[2]:match("[^/\\]+$"), session_file_name(dir))
    end)
    if restored then restored:on_close() end
    if view then view:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("starts Pi again when its conversation has no saved file", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi conversation unsaved"
    system.mkdir(dir)
    local view, restored
    local ok, err = pcall(function()
      view = start_pi(exe, dir, nil, dir .. "/previous.jsonl")
      test.ok(view:write_input("new\r"))
      local missing
      test.ok(wait_for(view, function()
        missing = record(view.session_id).recovery_agent:match("session=([^\r\n]+)")
        return missing and not missing:find("previous.jsonl", 1, true)
      end, 30))
      local state, host = view:get_state(), view.session:stats().host_pid
      view:end_session()
      require("terminal_native").finish_close_commands()
      test.ok(wait_for(nil, function() return system.process_state(host) == "ended" end), "End did not end the host")
      -- Pi writes its conversation file with the first reply. A Pi that never replied leaves none.
      test.ok(os.remove(missing))
      restored = panes.place(function() return terminal.from_state(state) end, { placement = "current" })
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15),
        "revival did not start Pi again: " .. screen_text(restored))
      test.equal(without_extension(launches(dir)[2])[1], "--session-dir")
    end)
    if restored then restored:on_close() end
    if view then view:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("keeps recovery when the conversation cannot be inspected and retries on the next revival", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi unavailable conversation"
    system.mkdir(dir)
    local original, blocked, restored
    local ok, err = pcall(function()
      original = start_pi(exe, dir, terminal.TerminalView {cwd = system.getcwd()})
      local saved = record(original.session_id).recovery_agent
      local state = finish(original)
      local file = dir .. "/" .. session_file_name(dir)
      test.ok(os.rename(file, file .. ".saved"))
      system.mkdir(file) -- The path exists but isn't a readable conversation file.
      blocked = terminal.from_state(state)
      test.ok(wait_for(blocked, function()
        return blocked.state == "running" and not blocked.agent_resume_session
      end, 30), "the ownership check never finished")
      finish(blocked)
      test.equal(#launches(dir), 1)
      test.equal(record(state.session_id).recovery_agent, saved, "an inconclusive check erased recovery")
      test.ok(test.remove_tree(file))
      test.ok(os.rename(file .. ".saved", file))
      restored = terminal.from_state(state)
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 30))
      test.equal(without_extension(launches(dir)[2])[2]:match("[^/\\]+$"), session_file_name(dir))
    end)
    if original then original:on_close() end
    if blocked then blocked:on_close() end
    if restored then restored:on_close() end
    require("terminal_native").finish_close_commands()
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("keeps the Pi session when its revived shell ends before the resume runs", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi shell lost"
    system.mkdir(dir)
    -- Removing the exited View focuses an editor, which changes the working directory to its Project.
    local cwd = system.getcwd()
    local cli = cwd .. "/tests/fixtures/fake-pi/dist/cli.js"
    -- Model Windows ending the new shell, as a PowerShell Store update does, while the flag exists.
    local flag = dir .. "/end shell"
    local shell = string.format('cmd.exe /D /Q /K if exist "%s" exit 7', (flag:gsub("/", "\\")))
    local view = ready(terminal.open { cwd = cwd, shell = shell })
    local state = view:get_state()
    local handle = kernel.OpenProcess(0x100001, 0, view.session:stats().host_pid)
    local lost, restored
    local ok, err = pcall(function()
      test.ok(view.session:write(string.format('"%s" "%s" --session-dir "%s"\r', exe, cli, dir)))
      test.ok(wait_for(view, function()
        local saved = record(state.session_id)
        return screen_text(view):find("FAKE_PI_READY", 1, true) and (saved.recovery_agent or "") ~= ""
      end, 30), "Pi did not start: " .. screen_text(view))
      checkpoint_on_detach(view, state)
      kernel.TerminateProcess(handle, 99); kernel.WaitForSingleObject(handle, 5000)
      local file = assert(io.open(flag, "wb")); file:close()
      lost = panes.place(function() return terminal.from_state(state) end, { placement = "current" })
      -- An exited View leaves its Pane and closes.
      test.ok(wait_for(lost, function() return lost.state == "exited" or lost.state == "closed" end, 15),
        "the revived shell did not end: " .. tostring(lost.state))
      test.equal(#launches(dir), 1, "Pi ran in the shell that ended")
      local saved = record(state.session_id)
      test.equal(saved.status, "exited")
      test.ok((saved.recovery_agent or ""):find(session_file_name(dir), 1, true),
        "the ended shell erased the Pi session from its record")
      os.remove(flag)
      restored = panes.place(function() return terminal.from_state(state) end, { placement = "current" })
      test.ok(wait_for(restored, function() return #launches(dir) == 2 end, 15),
        "the next revival did not resume Pi: " .. screen_text(restored))
      local resumed = without_extension(launches(dir)[2])
      test.equal(resumed[1], "--session")
      test.equal(resumed[2]:match("[^/\\]+$"), session_file_name(dir))
    end)
    os.remove(flag)
    if restored then restored:on_close() end
    if lost then lost:on_close() end
    view:on_close()
    if kernel.WaitForSingleObject(handle, 0) == 258 then kernel.TerminateProcess(handle, 99) end
    kernel.CloseHandle(handle)
    require("terminal_native").finish_close_commands()
    system.chdir(cwd)
    test.ok(test.remove_tree(dir))
    test.ok(ok, err)
  end)

  test.it("reports Pi's step in an Anvil that a Terminal Session started", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local exe = find_runtime("node")
    test.skip_if(not exe, "node is not installed")
    terminal._set_native_for_tests(nil)
    local dir = USERDIR .. "/pi nested"
    system.mkdir(dir)
    local fixtures = system.getcwd() .. "/tests/fixtures/fake-pi"
    local inherited = os.getenv("NODE_OPTIONS") or ""
    system.setenv("NODE_OPTIONS", string.format('--require "%s/inherited-preload.cjs"', (fixtures:gsub("\\", "/"))))
    local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
    system.setenv("NODE_OPTIONS", inherited)
    local state = view:get_state()
    local ok, err = pcall(function()
      test.ok(view.session:write(string.format('"%s" "%s/dist/cli.js" --session-dir "%s"\r', exe, fixtures, dir)))
      test.ok(wait_for(view, function() return record(state.session_id).agent_step ~= nil end, 15),
        "Pi's step is missing: " .. screen_text(view))
    end)
    view:on_close()
    test.ok(ok, err)
  end)
end)
