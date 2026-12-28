local core = require "core"
local panes = require "core.panes"
local RootPanel = require "core.rootpanel"
local test = require "core.test"
local ready = dofile("tests/fixtures/terminal_ready.lua")
local format = require("core.control_terminal").format

-- Seam: the `terminal` control tool on a real shell, as an agent calls it.
test.describe("Agent work in a Terminal", function()
  local saved, control, view, requests

  test.before_each(function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    saved = {root = core.root_panel, active = core.active_view, focus = core.set_active_view}
    panes.reset_for_tests()
    core.set_active_view = function(target) core.active_view = target end
    core.root_panel = RootPanel()
    control = require("core.control").new()
    requests = 0
    require("plugins.terminal")._set_native_for_tests(nil)
  end)
  test.after_each(function()
    if view then view:on_close(); view = nil end
    if not saved then return end
    panes.reset_for_tests()
    core.root_panel, core.active_view, core.set_active_view = saved.root, saved.active, saved.focus
    saved = nil
  end)

  local function call(action, args)
    args = args or {}
    args.action, args.terminal = action, view.session_id
    if args.text then requests = requests + 1; args.request_id = "request-" .. requests end
    local value = control:call("terminal", args, "test-client")
    if not value.poll then return value end
    -- The transport polls a pending result in this way.
    local deadline = system.get_time() + (args.timeout_ms or 30000) / 1000
    repeat
      view:service_session(true)
      local done = value.poll(system.get_time() >= deadline)
      if done then return done end
      coroutine.yield(0.01)
    until false
  end

  local function open(shell)
    view = ready(require("plugins.terminal").open {cwd = system.getcwd(), shell = shell, placement = "new"})
    return view
  end

  local function open_powershell()
    open("powershell.exe -NoLogo -NoProfile")
    local deadline = system.get_time() + 30
    repeat
      view:service_session(true)
      if view.session:command().prompt == "empty" then return end
      coroutine.yield(0.01)
    until system.get_time() > deadline
    test.fail("The shell showed no prompt")
  end

  test.it("runs a command and returns its output and exit code", function()
    open_powershell()
    local result = call("run", {text = "'out-' + (40 + 2)"})
    test.equal(result.status, "idle")
    test.equal(result.exit_code, 0)
    test.contains(result.text, "out-42")
    result = call("run", {text = "cmd /c \"echo second& exit 7\""})
    test.equal(result.exit_code, 7)
    test.contains(result.text, "second")
    test.not_ok(result.text:find("out-42", 1, true), "The result repeats an earlier command: " .. result.text)
    test.ok(format(result):find("^status=idle exit_code=7 "), format(result))
  end)

  test.it("hands a long command over to wait, which returns only new output", function()
    open_powershell()
    local result = call("run", {timeout_ms = 5000, text = "'early'; Start-Sleep 9; 'la' + 'te'; cmd /c exit 3"})
    test.equal(result.timed_out, true)
    test.equal(result.status, "running")
    local refused, message = pcall(call, "run", {text = "'other'"})
    test.not_ok(refused, "A second command went into the running one")
    test.contains(message, "running")
    result = call("wait", {after = result.after})
    test.equal(result.status, "idle")
    test.equal(result.exit_code, 3)
    test.contains(result.text, "late")
    test.not_ok(result.text:find("early", 1, true), "Wait repeats delivered output: " .. result.text)
  end)

  test.it("waits for text, for quiet output, and stops when the command fails first", function()
    open_powershell()
    local sent = call("input", {text = "'star' + 'ting'; Start-Sleep 1; 'server re' + 'ady'; $a = Read-Host; \"got $a\"\r"})
    local result = call("wait", {after = sent.after, query = "SERVER READY"})
    test.equal(result.matches, 1)
    test.equal(result.status, "running")
    test.contains(result.text, "server ready")
    result = call("wait", {after = result.after, quiet_ms = 300})
    test.equal(result.status, "running")
    test.is_nil(result.timed_out)
    sent = call("input", {text = "an answer\r"})
    result = call("wait", {after = sent.after})
    test.equal(result.status, "idle")
    test.contains(result.text, "got an answer")
    sent = call("input", {text = "cmd /c exit 5\r"})
    result = call("wait", {after = sent.after, query = "never printed"})
    test.equal(result.matches, 0)
    test.equal(result.exit_code, 5)
    test.is_nil(result.timed_out)
  end)

  test.it("reports a line that the shell does not start", function()
    open_powershell()
    local result = call("run", {text = "if ($true) {"})
    test.equal(result.status, "not_started")
    test.is_nil(result.exit_code)
  end)

  test.it("never runs text that the user left at the prompt", function()
    open_powershell()
    call("input", {text = "user draft"})
    local deadline = system.get_time() + 10
    repeat
      view:service_session(true)
      coroutine.yield(0.01)
    until call("read").text:find("user draft", 1, true) or system.get_time() > deadline
    local ok, message = pcall(call, "run", {text = "'agent'"})
    test.not_ok(ok)
    test.contains(message, "unsent text")
    for _, text in ipairs {"one\rtwo", "one\ntwo", "\3"} do
      test.not_ok(pcall(call, "run", {text = text}), "Run accepted control characters")
    end
    local text = call("read").text
    test.contains(text, "user draft")
    test.not_ok(text:find("agent", 1, true))
  end)

  test.it("pages and filters the complete scrollback while new output arrives", function()
    open_powershell()
    local result = call("run", {text = "1..600 | % { if ($_ % 100) { \"line $_ \" + 'x' * 150 } else { \"MARK $_\" } }"})
    test.equal(result.exit_code, 0)
    test.ok(result.older, "A long output reported no older text")

    local found = call("read", {query = "mark ", after = nil})
    test.ok(found.matches >= 6)
    test.contains(found.text, "MARK 100\n--\nMARK 200")
    local around = call("read", {query = "MARK 300", context = 1})
    -- A line wider than the Terminal is one line again.
    test.contains(around.text, "line 299 " .. string.rep("x", 150) .. "\nMARK 300\nline 301 " .. string.rep("x", 150))

    -- Walk back through all pages. New output between two reads neither repeats nor hides a line.
    local parts, cursor, pages = {}, nil, 0
    repeat
      local page = call("read", {before = cursor, max_chars = 20000})
      table.insert(parts, 1, page.text)
      cursor, pages = page.before, pages + 1
      if pages == 1 then call("run", {text = "'appended ' + 'later'"}) end
      if pages == 2 then
        view.session:resize(60, 20, 10, 20)
        coroutine.yield(0.2)
        view:service_session(true)
      end
    until not page.older or pages > 50
    local all, seen = table.concat(parts, "\n") .. "\n", {}
    test.ok(pages > 3, "The scrollback fit into " .. pages .. " pages")
    for number in all:gmatch("\nline (%d+) x+") do
      test.is_nil(seen[number], "Line " .. number .. " repeats")
      seen[number] = true
    end
    for number = 1, 600 do
      if number % 100 ~= 0 then test.ok(seen[tostring(number)], "Line " .. number .. " is missing") end
    end
    test.not_ok(all:find("appended later", 1, true), "An older page has new output")

    local first = call("read", {from_start = true, max_chars = 1000})
    test.ok(first.newer)
    local second = call("read", {from_start = true, after = first.after, max_chars = 1000})
    test.not_equal(first.text, second.text)
    test.contains(call("read", {from_start = true, max_chars = 32000}).text, first.text .. "\n" .. second.text)
    test.not_ok(pcall(call, "read", {before = "c1"}), "An unknown cursor read other text")
    test.not_ok(pcall(call, "read", {before = "x"}))
  end)

  test.it("still reads, types and waits in a shell without command reports", function()
    open("cmd.exe /d /q")
    call("wait", {quiet_ms = 500})
    local ok, message = pcall(call, "run", {text = "echo hi"})
    test.not_ok(ok)
    test.contains(message, "Use input")
    local sent = call("input", {text = "echo plain-shell& ping -n 3 127.0.0.1 >nul\r"})
    local result = call("wait", {after = sent.after})
    test.equal(result.status, "idle")
    test.is_nil(result.exit_code)
    test.contains(result.text, "plain-shell")
  end)
end)
