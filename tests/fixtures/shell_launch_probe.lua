-- mod-version:3
-- Seam: external `anvil --shell` launches on isolated owned Windows. A launch reaches the running shell for its
-- executable and user directory, and never starts a duplicate Project runtime.
local action = os.getenv("ANVIL_PROJECT_PROBE")
if not action or not action:match("^launch%-") then return end
local core, common = require "core", require "core.common"
local ffi = require "ffi"
ffi.cdef [[
 unsigned long __stdcall GetCurrentProcessId(void);
 int __stdcall EnumWindows(int (__stdcall *)(void *, intptr_t), intptr_t);
 unsigned long __stdcall GetWindowThreadProcessId(void *, unsigned long *);
 void * __stdcall GetPropW(void *, const wchar_t *);
 int __stdcall IsIconic(void *);
 int __stdcall PostMessageW(void *, unsigned int, uintptr_t, intptr_t);
 void * __stdcall OpenProcess(unsigned long, int, unsigned long);
 unsigned long __stdcall WaitForSingleObject(void *, unsigned long);
 int __stdcall TerminateProcess(void *, unsigned int);
 int __stdcall CloseHandle(void *);
 long __stdcall NtSuspendProcess(void *);
 long __stdcall NtResumeProcess(void *);
]]
local user32, kernel, ntdll = ffi.load("user32"), ffi.load("kernel32"), ffi.load("ntdll")
local root = assert(os.getenv("ANVIL_PROJECT_PROBE_ROOT"))
local path = core.root_project().path:gsub("\\", "/")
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
 local deadline = system.get_time() + (seconds or 10)
 repeat local value = fn(); if value then return value end; coroutine.yield(.01) until system.get_time() >= deadline
 error(message or "shell launch probe timed out")
end
local function trace()
 local file = assert(io.open(os.getenv("ANVIL_SURFACE_LOG"), "rb"))
 local text = file:read("*a"); file:close(); return text
end
-- Each Project runtime writes its own ready record, so duplicate runtimes stay visible.
local function ready(name)
 local found = {}
 for _, file in ipairs(system.list_dir(root) or {}) do
  local pid = file:match("^" .. name .. "%-ready%-(%d+)%.lua$")
  if pid then found[#found + 1] = load(name .. "-ready-" .. pid) end
 end
 return found
end
local function windows(pid)
 local found, count = {}, 0
 local property = ffi.new("wchar_t[17]", {65,110,118,105,108,83,104,101,108,108,87,105,110,100,111,119,0})
 local text = trace()
 local cb = ffi.cast("int (__stdcall *)(void *, intptr_t)", function(window)
  local owner = ffi.new("unsigned long[1]"); user32.GetWindowThreadProcessId(window, owner)
  if tonumber(owner[0]) == pid and user32.GetPropW(window, property) ~= nil then
   for id, hex in text:gmatch("Shell Window record: id=(%d+) SDL=%d+ hwnd=(%x+)") do
    if ffi.cast("void *", tonumber(hex, 16)) == window then found[tonumber(id)] = window; count = count + 1 end
   end
  end
  return 1
 end)
 user32.EnumWindows(cb, 0); cb:free(); return found, count
end
local function quit() core.exit(function() core.quit_request = true end, true) end
-- Measurements that the driver reports with its result.
local detail
local names = {[root .. "/Project"] = "a", [root .. "/Replacement"] = "b", [root .. "/user/scratch"] = "s"}
-- A Project on a Machine has the folder's native path inside its process.
if require("core.machine_project").current then names[path] = "m" end

if path:match("/driver$") then
 core.add_background_thread(function()
  local launched, handles = {}, {}
  local options = {stdin=process.REDIRECT_DISCARD, stdout=process.REDIRECT_DISCARD, stderr=process.REDIRECT_DISCARD}
  local function launch(target, extra)
   local item = assert(require("core.process").start({EXEFILE, "--shell", target},
    common.merge(options, extra or {})))
   launched[#launched + 1] = item; return item
  end
  local function open(pid)
   local handle = assert(kernel.OpenProcess(0x1F0FFF, 0, pid)); handles[#handles + 1] = handle; return handle
  end
  local function running(handle) return kernel.WaitForSingleObject(handle, 0) == 258 end
  local function exits(item, seconds, label)
   wait(function() return not item:running() end, seconds, label .. " launcher did not exit")
   return item:returncode()
  end
  local function controls(window, label)
   user32.PostMessageW(window, 0x112, 0xf020, 0)
   wait(function() return user32.IsIconic(window) ~= 0 end, 3, label .. " native Minimize was blocked")
   user32.PostMessageW(window, 0x112, 0xf120, 0)
   wait(function() return user32.IsIconic(window) == 0 end, 3, label .. " native Restore was blocked")
  end
  -- Closes every Window of `item`. The last Window Close ends that shell through the normal shutdown.
  local function close_shell(item, label)
   for _, window in pairs(windows(item:pid())) do user32.PostMessageW(window, 0x10, 0, 0) end
   wait(function() return not item:running() end, 15, label .. " Close did not end the shell")
   assert(item:returncode() == 0, label .. " shell ended with a failure")
  end
  local ok, err = pcall(function()
   if action == "launch-machine-server" then
    -- The shell starts the Machine server of its user folder. The server ends with the shell.
    local shell = launch(root .. "/Project")
    wait(function() return ready("a")[1] end, 30)
    local discovery = wait(function()
     local file = io.open(root .. "/user/machine/server.json", "rb")
     if not file then return end
     local found = require("core.json").decode(file:read("*a") or ""); file:close()
     return type(found) == "table" and found.pid and found
    end, 30, "the shell did not start a Machine server")
    local server = open(discovery.pid)
    assert(running(server), "the Machine server is not running")
    close_shell(shell, "Machine server")
    wait(function() return not running(server) end, 10, "the Machine server did not end with its shell")
    detail = {port = discovery.port}
    return
   end

   if action == "launch-machine-project" then
    -- Project selects the Machine key of Scratch on this PC's own server. A new Project process reads it from there.
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 30)
    local m = wait(function() return ready("m")[1] end, 60, "the Machine Project did not load")
    assert(m.machine, "the Machine Project did not connect to its Machine")
    assert(m.window_id == a.window_id, "the Machine Project opened in another Window")
    local files = wait(function() return load("m-files") end, 30, "the Machine Project did not list its files")
    assert(files.ok, files.error)
    assert(#ready("s") == 0, "the Machine key loaded the local Scratch Project")
    return close_shell(shell, "Machine Project")
   end

   if action == "launch-machine-unfocused" then
    local shell = launch(root .. "/Project")
    wait(function() return ready("a")[1] end, 30)
    wait(function() return ready("m")[1] end, 60, "the Machine Project did not load")
    local result = wait(function() return load("m-unfocused") end, 90, "the Machine Terminal check did not finish")
    assert(result.ok, result.error)
    detail = {late_seconds = result.late_seconds, chat_seconds = result.chat_seconds}
    return close_shell(shell, "Machine Terminal")
   end

   if action == "launch-terminal-editor" then
    local shell = launch(root .. "/Project")
    wait(function() return ready("a")[1] end, 30)
    local result = wait(function() return load("terminal-editor") end, 45,
     "the Terminal launch did not complete")
    assert(result.ok, result.error)
    assert(#ready("a") == 1 and #ready("b") == 0, "Terminal launch loaded another Project")
    assert(select(2, windows(shell:pid())) == 1, "Terminal launch opened another Window")
    return close_shell(shell, "Terminal editor")
   end

   if action == "launch-terminal-move" then
    -- Project moves its Terminal to Replacement. An `anvil` file launch in it then opens in Replacement.
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 30)
    assert(exits(launch(root .. "/Replacement"), 20, "second Project") == 0, "second Project launch failed")
    local b = wait(function() return ready("b")[1] end, 30, "second Project did not load")
    assert(a.window_id == b.window_id, "second Project opened in another Window")
    local result = wait(function() return load("terminal-move") end, 90, "the Terminal move did not complete")
    assert(result.ok, result.error)
    assert(#ready("a") == 1 and #ready("b") == 1, "the Terminal move started a duplicate Project runtime")
    return close_shell(shell, "Terminal move")
   end

   if action == "launch-file-search" then
    -- Replacement's File Search lists Project's files from Project's own file index, while Project stays in the
    -- background. Opening one selects Project and opens it there.
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 30)
    assert(exits(launch(root .. "/Replacement"), 20, "second Project") == 0, "second Project launch failed")
    local b = wait(function() return ready("b")[1] end, 30, "second Project did not load")
    assert(a.window_id == b.window_id, "second Project opened in another Window")
    local result = wait(function() return load("file-search") end, 90, "the File Search did not complete")
    assert(result.ok, result.error)
    detail = result.latency
    return close_shell(shell, "File Search")
   end

   if action == "launch-path-search" then
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 30)
    local opened = wait(function() return load("path-search-opened") end, 30,
     "Path Search did not select the Dormant Project and open its file")
    assert(opened.window_id == a.window_id, "Path Search started the Dormant Project in another Window")
    assert(opened.line == 2 and opened.col == 3, "Path Search lost the requested line or column")
    local moved = wait(function() return load("path-search-moved") end, 20, "Replacement did not move")
    local second = wait(function() return load("path-search-second") end, 20,
     "Path Search did not open the file in the other Window")
    assert(moved ~= a.window_id and second.window_id == moved, "Path Search changed the Project's Window")
    assert(#ready("b") == 1, "Path Search started a duplicate Project runtime")
    return close_shell(shell, "Path Search")
   end

   if action == "launch-forward" then
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 20)
    local aw = assert(windows(shell:pid())[a.window_id])
    user32.PostMessageW(aw, 0x112, 0xf020, 0)
    wait(function() return user32.IsIconic(aw) ~= 0 end, 3)
    -- A junction alias with a trailing separator names the loaded Project. It raises the owning Window.
    local alias = launch(root .. "/alias/")
    assert(exits(alias, 20, "aliased") == 0, "aliased launch failed")
    wait(function() return user32.IsIconic(aw) == 0 end, 5, "aliased launch did not raise the minimized owner")
    assert(trace():find("Shell launch foreground grant to pid=" .. shell:pid(), 1, true),
     "launcher did not grant foreground permission before its raise request")
    assert(#ready("a") == 1, "aliased launch started a duplicate Project runtime")
    controls(aw, "Window A after a forwarded launch")
    -- A new Project opens in the Window that the user used last. A relative path uses the launcher's directory.
    local other = launch("Replacement", {cwd=root})
    assert(exits(other, 20, "new Project") == 0, "new Project launch failed")
    local b = wait(function() return ready("b")[1] end, 20, "forwarded launch did not load its Project")
    assert(b.shell_pid == shell:pid(), "new Project did not load in the running shell")
    assert(b.window_id == a.window_id, "new Project did not open in the Window used last")
    local _, count = windows(shell:pid()); assert(count == 1, "new Project opened another Window")
    -- A repeated launch of the second Project selects it again without a second runtime.
    assert(exits(launch(root .. "/REPLACEMENT"), 20, "repeated") == 0, "repeated launch failed")
    assert(#ready("b") == 1 and select(2, windows(shell:pid())) == 1, "repeated launch duplicated its Project")
    return close_shell(shell, "forwarded")
   end

   if action == "launch-files" then
    -- Files open in new Panes of the deepest known Project that contains them, in the Window used last.
    -- The runner lists Project and Replacement as recent Projects.
    assert(common.mkdirp(root .. "/Project/sub") and common.mkdirp(root .. "/Replacement/deep")
     and common.mkdirp(root .. "/Loose"))
    local inner, new, deep = root .. "/Project/sub/inner.txt", root .. "/Project/sub/new.txt",
     root .. "/Replacement/deep/deep.txt"
    local loose = root .. "/Loose/loose.txt"
    for _, name in ipairs {inner, deep, loose} do
     local file = assert(io.open(name, "wb")); file:write("on disk\n"); file:close()
    end
    local function opened(name, path)
     wait(function() local files = load(name .. "-files"); return files and files[path:lower()] end, 20,
      "Project " .. name .. " did not open " .. path)
    end
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 30)
    -- A loaded Project opens a file from its subfolder, and a new file there. No Project starts at the subfolder.
    assert(exits(launch(inner), 20, "subfolder file") == 0, "subfolder file launch failed")
    opened("a", inner)
    assert(exits(launch(new), 20, "new file") == 0, "new file launch failed")
    opened("a", new)
    -- A known Project that is not loaded starts at its root, in the same Window.
    assert(require("core.storage").save("ws", "Replacement-1", {
     path = common.normalize_path(root .. "/Replacement"),
     pane_state = {version = 1, groups = {}, panes = {}},
    }))
    assert(exits(launch(deep), 20, "known Project file") == 0, "known Project file launch failed")
    local b = wait(function() return ready("b")[1] end, 30, "file launch did not start its known Project")
    opened("b", deep)
    assert(b.window_id == a.window_id, "known Project did not open in the Window used last")
    -- A file that no known Project contains opens in the Scratch Project, in the same Window.
    assert(exits(launch(loose), 20, "loose file") == 0, "loose file launch failed")
    local s = wait(function() return ready("s")[1] end, 30, "loose file did not open the Scratch Project")
    opened("s", loose)
    assert(s.window_id == a.window_id, "Scratch Project did not open in the Window used last")
    assert(#ready("a") == 1 and #ready("b") == 1 and #ready("s") == 1,
     "file launches started duplicate Project runtimes")
    assert(select(2, windows(shell:pid())) == 1, "file launches opened another Window")
    return close_shell(shell, "file launches")
   end

   if action == "launch-concurrent" then
    -- No shell runs yet. Concurrent launchers end with one shell and one runtime per Project.
    local items = {}
    for i = 1, 4 do items[i] = launch(root .. "/Project") end
    local a = wait(function() return ready("a")[1] end, 20)
    wait(function()
     local alive = 0; for _, item in ipairs(items) do if item:running() then alive = alive + 1 end end
     return alive == 1
    end, 20, "concurrent launchers did not leave exactly one shell")
    local shell
    for _, item in ipairs(items) do
     if item:running() then shell = item else assert(item:returncode() == 0, "a concurrent launch failed") end
    end
    assert(a.shell_pid == shell:pid(), "Project loaded outside the remaining shell")
    coroutine.yield(1)
    assert(#ready("a") == 1, "concurrent launches started duplicate Project runtimes")
    assert(select(2, windows(shell:pid())) == 1, "concurrent launches opened duplicate Windows")
    return close_shell(shell, "concurrent")
   end

   if action == "launch-stale" then
    -- An ended shell leaves an abandoned record. The next launch becomes the shell.
    local first = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 20)
    local child = open(a.pid)
    assert(kernel.TerminateProcess(open(first:pid()), 9) ~= 0)
    wait(function() return not first:running() end, 5)
    kernel.TerminateProcess(child, 9)
    local second = launch(root .. "/Replacement")
    local b = wait(function() return ready("b")[1] end, 20, "launch after a stale shell did not load its Project")
    assert(second:running() and b.shell_pid == second:pid(), "launch after a stale shell did not become the shell")
    return close_shell(second, "replacement")
   end

   if action == "launch-hung" then
    -- A shell that cannot answer fails the launch within its bound. No second shell starts.
    local shell = launch(root .. "/Project")
    local a = wait(function() return ready("a")[1] end, 20)
    local handle = open(shell:pid())
    assert(ntdll.NtSuspendProcess(handle) >= 0)
    local started = system.get_time()
    local late = launch(root .. "/Replacement")
    local code = exits(late, 25, "hung shell")
    ntdll.NtResumeProcess(handle)
    assert(code ~= 0, "launch reported success from a hung shell")
    assert(system.get_time() - started < 20, "launch to a hung shell exceeded its bound")
    assert(#ready("b") == 0, "launch to a hung shell started its Project elsewhere")
    controls(assert(windows(shell:pid())[a.window_id]), "Window A after a resumed shell")
    return close_shell(shell, "resumed")
   end

   if action == "launch-link" then
    -- C:\Projects can be a link to D:\Projects. A launch through a link to the app reaches the running shell.
    local shell = launch(root .. "/Project")
    wait(function() return ready("a")[1] end, 20)
    local linked = assert(require("core.process").start(
     {os.getenv("ANVIL_PROBE_LINKED_EXE"), "--shell", root .. "/Replacement"}, options))
    launched[#launched + 1] = linked
    assert(exits(linked, 20, "linked") == 0, "linked launch failed")
    local b = wait(function() return ready("b")[1] end, 20, "linked launch did not load its Project")
    assert(b.shell_pid == shell:pid(), "linked launch started a second shell")
    return close_shell(shell, "linked")
   end

   if action == "launch-handoff" then
    -- An instance outside this shell shows Project. Selecting Project in a shell Window raises that
    -- instance. The Window keeps its other Project.
    local direct = assert(require("core.process").start({EXEFILE, "--direct", root .. "/Project"}, options))
    launched[#launched + 1] = direct
    wait(function() return ready("a")[1] end, 20, "direct instance did not load Project")
    local shell = launch(root .. "/Replacement")
    local b = wait(function() return ready("b")[1] end, 20)
    local exits_before = select(2, trace():gsub("Anvil shell surface process exited", ""))
    save("select", {path = root .. "/Project"})
    wait(function() return select(2, trace():gsub("Anvil shell surface process exited", "")) > exits_before end,
     20, "hand-off Project did not exit")
    coroutine.yield(2)
    assert(shell:running(), "hand-off ended the shell")
    assert(kernel.WaitForSingleObject(open(b.pid), 0) == 258, "hand-off closed the Window's other Project")
    assert(select(2, windows(shell:pid())) == 1, "hand-off closed the Window")
    assert(direct:running(), "hand-off ended the instance that shows Project")
    assert(#ready("a") == 1, "hand-off started a duplicate Project runtime")
    return close_shell(shell, "hand-off")
   end

   if action == "launch-userdir" then
    -- Another user directory has its own shell, even for the same Project.
    local shell = launch(root .. "/Project")
    wait(function() return ready("a")[1] end, 20)
    local other = launch(root .. "/Project", {env={ANVIL_USERDIR=root .. "/user2"}})
    wait(function() return #ready("a") == 2 end, 20, "another user directory did not get its own shell")
    assert(shell:running() and other:running(), "user directories shared one shell")
    close_shell(other, "second user directory")
    return close_shell(shell, "first user directory")
   end
   error("unknown shell launch probe " .. action)
  end)
  local file = assert(io.open(os.getenv("ANVIL_PROJECT_PROBE_RESULT"), "wb"))
  file:write("return ", common.serialize{ok=ok, error=ok and nil or tostring(err), action=action, detail=detail})
  file:close()
  for _, handle in ipairs(handles) do ntdll.NtResumeProcess(handle) end
  for _, item in ipairs(launched) do
   if item:running() then item:terminate(); item:wait(1) end
  end
  for _, name in ipairs({"a", "b", "s"}) do
   for _, record in ipairs(ready(name)) do
    local handle = kernel.OpenProcess(0x1F0FFF, 0, record.pid)
    if handle ~= nil then kernel.TerminateProcess(handle, 9); kernel.CloseHandle(handle) end
   end
  end
  for _, handle in ipairs(handles) do kernel.CloseHandle(handle) end
  quit()
 end)
elseif names[path] then
 local pid = tonumber(kernel.GetCurrentProcessId())
 core.add_background_thread(function()
  coroutine.yield(.2)
  save(names[path] .. "-ready-" .. pid, {pid=pid, shell_pid=system.get_window_process_id(),
   window_id=system.get_anvil_window_id(), machine=require("core.fs").machine ~= nil})
  if action == "launch-terminal-editor" and names[path] == "a" then
   local terminal, panes = require "plugins.terminal", require "core.panes"
   local Editor = require "core.editor"
   local view
   local ok, err = pcall(function()
    wait(function() return trace():find("Shell Project runtime ready:", 1, true) end, 20)
    view = terminal.open {cwd=path, shell="powershell.exe -NoLogo -NoProfile", focus=true}
    wait(function() return view.state == "running" and view.busy == false end, 20)
    local pane, session = panes.active(), view.session
    local function quote(text) return "'" .. text:gsub("'", "''") .. "'" end
    local function output(marker)
     return ("\n" .. view.session:text_capture().text:gsub("\r", "") .. "\n"):find("\n" .. marker .. "\n", 1, true)
    end
    -- Match the user's PowerShell function. Change directory outside the Project before the bare launch.
    assert(view:write_input("function anvil { & " .. quote(EXEFILE) .. " @args }; Set-Location " ..
     quote(root .. "/Replacement") .. "; Write-Output 'ANVIL_SETUP_DONE'\r"))
    wait(function() return output("ANVIL_SETUP_DONE") end, 10)
    for attempt = 1, 2 do
     assert(view:write_input("anvil\r"))
     wait(function()
      return core.active_view ~= view
     end, 20, "bare anvil did not open an Editor: " .. view.session:text_capture().text)
     assert(core.active_view:is(Editor) and not core.active_view.buffer.abs_filename,
      "launch did not focus an Untitled Editor")
     assert(view.busy == false, "launch opened an Editor before the command ended")
     assert(view.session == session and view.state == "running", "launch closed the Terminal Session")
     -- The Editor opens in the Terminal's Pane. Closing it shows the Terminal again.
     assert(panes.close_view(panes.active()))
     assert(panes.focus(pane))
     assert(pane.current_view == view, "launch did not retain the Terminal")
    end
    -- File arguments use the Terminal's Project, but resolve from its changed directory.
    local filename = root .. "/Replacement/terminal file.txt"
    local file = assert(io.open(filename, "wb")); file:write("from the Terminal\n"); file:close()
    assert(view:write_input("anvil './terminal file.txt' './new file.txt'\r"))
    wait(function() return core.active_view ~= view end, 20,
     "file arguments did not open an Editor in the originating Project")
    assert(core.active_view:is(Editor), "file launch did not focus an Editor")
    assert(core.active_view.buffer.abs_filename:gsub("\\", "/") == root .. "/Replacement/new file.txt",
     "file launch did not resolve the new file from the Terminal directory")
    assert(core.buffer_registry:find(filename), "file launch did not open the existing file")
    assert(view.busy == false, "file launch opened an Editor before the command ended")
    assert(view.session == session and view.state == "running", "file launch closed the Terminal Session")
    assert(core.root_project().path:gsub("\\", "/") == path, "file launch changed the Project")
    -- Save the new file so the isolated shell can close without a save prompt.
    core.active_view.buffer:save()
    assert(panes.focus(pane))
    assert(pane.current_view == view, "file launch did not retain the Terminal")
    -- An explicit CLI argument must keep its normal behavior.
    assert(view:write_input("anvil --version; Write-Output 'ANVIL_ARGS_DONE'\r"))
    wait(function() return output("ANVIL_ARGS_DONE") end, 15)
    assert(pane.current_view == view, "a CLI argument opened an Untitled Editor")
    -- A program in the Terminal, such as a GUI app, opens a file as any other program does. It does not wait for
    -- the Terminal's command, which sleeps longer than the wait. A job runs it, so the shell is not its parent.
    local program_file = path .. "/from a program.txt"
    file = assert(io.open(program_file, "wb")); file:write("from a program\n"); file:close()
    assert(view:write_input("$exe = " .. quote(EXEFILE) .. "; $file = " .. quote(program_file) ..
     "; Start-Job { & $using:exe $using:file } | Out-Null; Start-Sleep 120\r"))
    wait(function() return core.buffer_registry:find(program_file) end, 40,
     "a program in the Terminal did not open its file: " .. view.session:text_capture().text)
    assert(core.root_project().path:gsub("\\", "/") == path, "the program's file changed the Project")
   end)
   if view then view:on_close() end
   save("terminal-editor", {ok=ok, error=ok and nil or tostring(err)})
  end
  if action == "launch-terminal-move" then
   local terminal, panes = require "plugins.terminal", require "core.panes"
   local function record(id)
    local text = require("terminal_native").read_session_record(id)
    return text and assert(loadstring(text))()
   end
   local function output(view, marker)
    return ("\n" .. view.session:text_capture().text:gsub("\r", "") .. "\n"):find("\n" .. marker .. "\n", 1, true)
   end
   local function scans() return select(2, trace():gsub("Shell Sidebar status scan started", "")) end
   local view
   local ok, err = pcall(function()
    wait(function() return trace():find("Shell Project runtime ready:", 1, true) end, 20)
    if names[path] == "a" then
     view = terminal.open {cwd=path, shell="powershell.exe -NoLogo -NoProfile", focus=true}
     wait(function() return view.state == "running" and view.busy == false end, 20, "the Terminal did not start")
     local function quote(text) return "'" .. text:gsub("'", "''") .. "'" end
     assert(view:write_input("function anvil { & " .. quote(EXEFILE) .. " @args }; Write-Output 'ANVIL_SETUP_DONE'\r"))
     wait(function() return output(view, "ANVIL_SETUP_DONE") end, 10)
     wait(function() local r = record(view.session_id); return r and r.movable end, 10, "the host is not movable")
     wait(function() return ready("b")[1] end, 30)
     local pane, id = panes.pane_for_view(view), view.session_id
     save("terminal-move-id", {id=id})
     assert(require("core.pane_transfer").perform {action="export", pane=pane.id, to=root .. "/Replacement",
      transfer="probe-terminal-move", target={mode="group"}, focus=true})
     wait(function() return not panes.find(pane.id) end, 30, "the source kept the moved Pane")
     view = nil
     return
    end
    local id = wait(function() local moved = load("terminal-move-id"); return moved and moved.id end, 60)
    view = wait(function()
     for _, pane in ipairs(panes.ordered()) do
      for _, candidate in ipairs(panes.views(pane)) do
       if candidate.session_id == id then return candidate end
      end
     end
    end, 30, "Replacement did not receive the Terminal")
    wait(function() return view.state == "running" end, 20, "the moved Terminal did not attach")
    wait(function() return common.path_equals(record(id).project_path, path) end, 20,
     "the host did not record Replacement")
    -- The shell routes by the Sidebar's Terminal list. Each command start and end rewrites the record, and a
    -- scan starts only after the last one ends, so the second new scan follows a complete one.
    local before = scans()
    assert(view:write_input("Write-Output 'ANVIL_MOVE_SYNC'\r"))
    wait(function() return output(view, "ANVIL_MOVE_SYNC") and scans() >= before + 2 end, 20,
     "the Sidebar did not scan the moved record")
    assert(view:write_input("anvil './moved file.txt'\r"))
    wait(function() return core.active_view ~= view end, 20, "the file launch did not open in Replacement")
    local Editor = require "core.editor"
    assert(core.active_view:is(Editor), "the file launch did not focus an Editor")
    assert(core.active_view.buffer.abs_filename:gsub("\\", "/") == root .. "/Project/moved file.txt",
     "the file launch did not resolve from the Terminal directory")
    core.active_view.buffer:save()
    assert(view.state == "running", "the file launch closed the moved Terminal Session")
   end)
   if view then view:on_close() end
   if names[path] == "b" or not ok then save("terminal-move", {ok=ok, error=ok and nil or tostring(err)}) end
  end
  if action == "launch-file-search" and names[path] == "a" then
   -- Report the file that Replacement's File Search opens here.
   wait(function()
    local buffer = core.active_view and core.active_view.buffer
    return buffer and buffer.abs_filename and buffer.abs_filename:gsub("\\", "/") == root .. "/Project/second.txt"
   end, 90, "Project did not open the chosen file")
   save("file-search-opened", {project = core.root_project().path})
  end
  if action == "launch-path-search" then
   local target = root .. "/Replacement"
   local filename = common.normalize_path(target .. "/path search.txt")
   local second = common.normalize_path(target .. "/edited.txt")
   if names[path] == "a" then
    local file = assert(io.open(filename, "wb")); file:write("first\nsecond\n"); file:close()
    wait(function()
     for _, item in ipairs(core.project_sidebar or {}) do
      if item.state == "dormant" and item.exists and common.path_equals(item.path, target) then return true end
     end
    end, 20, "Replacement is not a Dormant Project in the Sidebar")
    require("plugins.fuzzy_searcher").open("@" .. filename .. ":2:3")
    assert(core.fuzzy_searcher_active_view):confirm(false)
    assert(not core.buffer_registry:find(filename), "Path Search also opened the file in the source Project")
    local moved = wait(function() return load("path-search-moved") end, 20)
    wait(function()
     for _, item in ipairs(core.project_sidebar or {}) do
      if item.window_id == moved and common.path_equals(item.path, target) then return true end
     end
    end, 20, "the source Project did not see the move")
    require("plugins.fuzzy_searcher").open("@" .. second)
    assert(core.fuzzy_searcher_active_view):confirm(false)
    assert(not core.buffer_registry:find(second), "Path Search opened the second file in the source Project")
   elseif names[path] == "b" then
    local function active_file(file)
     local view = core.active_view
     if view and view.buffer and common.path_equals(view.buffer.abs_filename, file) then return view end
    end
    local editor = wait(function() return active_file(filename) end, 20, "Path Search did not focus the file")
    local line, col = editor.buffer:get_selection()
    local owner = system.get_anvil_window_id()
    save("path-search-opened", {window_id = owner, line = line, col = col})
    local project = wait(function()
     for _, item in ipairs(core.project_sidebar or {}) do
      if item.state == "ready" and common.path_equals(item.path, target) then return item end
     end
    end, 20, "Replacement did not become Ready")
    assert(system.move_project(project.id, 0))
    local moved = wait(function()
     local window = system.get_anvil_window_id()
     if window ~= owner then return window end
    end, 20, "Replacement did not move to a new Window")
    save("path-search-moved", moved)
    wait(function() return active_file(second) end, 20, "Path Search did not focus the second file")
    save("path-search-second", {window_id = system.get_anvil_window_id()})
   end
  end
  if action == "launch-file-search" and names[path] == "b" then
   local ok, latency = pcall(function()
    local fuzzy_searcher = require "plugins.fuzzy_searcher"
    local project, second = root .. "/Project", root .. "/Project/second.txt"
    wait(function()
     for _, item in ipairs(core.project_sidebar or {}) do
      if common.path_equals(item.path, project) and item.state == "ready" then return true end
     end
    end, 30, "Project is not ready in the Sidebar model")
    -- The row of Project's file, once Project answered `query`. The list keeps the previous query's rows until
    -- this Project's own results arrive, so the row must come from the answer to this query.
    local function row(picker, query)
     local state = picker.other_projects
     if not state or state.query ~= query then return end
     for _, rows in pairs(state.rows) do
      for _, result in ipairs(rows) do
       if result.abs_path:gsub("\\", "/") == second then
        for index, shown in ipairs(picker.results) do
         if shown == result then return index end
        end
       end
      end
     end
    end
    fuzzy_searcher.open("second")
    local picker = assert(core.fuzzy_searcher_active_view)
    -- Project builds its file index after startup, and answers nothing before. A new query asks again.
    local warm = {"second", "second.txt"}
    local round = 0
    wait(function()
     round = round + 1
     picker.input:set_text(warm[round % 2 + 1])
     local deadline = system.get_time() + 1
     repeat coroutine.yield(.01) until row(picker, warm[round % 2 + 1]) or system.get_time() > deadline
     return row(picker, warm[round % 2 + 1])
    end, 45, "Project never answered File Search")
    local queries, times = {"secon", "econd", "seco", "cond", "second.t", "sec", "ond.txt", "second"}, {}
    for index = 1, 24 do
     local query = queries[(index - 1) % #queries + 1]
     local started = system.get_time()
     picker.input:set_text(query)
     wait(function() return row(picker, query) end, 10, "Project did not answer " .. query)
     times[#times + 1] = (system.get_time() - started) * 1000
    end
    table.sort(times)
    -- Text Search asks Project too. Project runs ripgrep while it stays in the background.
    local text_times = {}
    for index, query in ipairs {"instance", "second instance", "nstance", "secon instan"} do
     local started = system.get_time()
     picker.input:set_text("#" .. query)
     wait(function() return row(picker, query) end, 10, "Project did not answer the Text Search " .. query)
     text_times[index] = (system.get_time() - started) * 1000
    end
    table.sort(text_times)
    picker.input:set_text(queries[#queries])
    wait(function() return row(picker, queries[#queries]) end, 10, "Project did not answer " .. queries[#queries])
    picker.selected = row(picker, queries[#queries])
    picker:confirm(false)
    local opened = wait(function() return load("file-search-opened") end, 20, "Project did not open the chosen file")
    assert(common.path_equals(opened.project, project), "the chosen file opened in another Project")
    return {rounds = #times, min_ms = times[1], p50_ms = times[math.ceil(#times / 2)], max_ms = times[#times],
     text_min_ms = text_times[1], text_max_ms = text_times[#text_times]}
   end)
   save("file-search", {ok = ok, error = not ok and tostring(latency) or nil, latency = ok and latency or nil})
  end
  if action == "launch-files" then
   -- A Buffer can survive after restore removes its Pane. Report only files shown in Panes.
   -- Save new files so the isolated shell can close without a save prompt.
   local reported = -1
   while true do
    local files, count = {}, 0
    for _, pane in ipairs(require("core.panes").ordered()) do
     local buffer = pane.current_view and pane.current_view.buffer
     if buffer and buffer.abs_filename then
      if not system.get_file_info(buffer.abs_filename) then buffer:save() end
      files[buffer.abs_filename:gsub("\\", "/"):lower()] = true
      count = count + 1
     end
    end
    if count ~= reported then save(names[path] .. "-files", files); reported = count end
    coroutine.yield(.1)
   end
  end
  if action == "launch-handoff" and names[path] == "b" then
   local request = wait(function() return load("select") end, 30)
   assert(system.select_project(request.path), "Replacement could not select Project")
  end
  if (action == "launch-machine-project" or action == "launch-machine-unfocused") and names[path] == "a" then
   local scratch = root .. "/user/scratch"
   local note = assert(io.open(scratch .. "/machine-note.md", "wb")); note:write("note\n"); note:close()
   -- A Git repository makes the Git plugin run in the Machine Project.
   local git = assert(process.start({"git", "init", "-q", scratch}, {stdin=process.REDIRECT_DISCARD}))
   wait(function() return not git:running() end, 20, "git init did not finish")
   local id = wait(function()
    local file = io.open(root .. "/user/machine/id", "rb")
    local text = file and file:read("*a"); if file then file:close() end
    return io.open(root .. "/user/machine/server.json", "rb") and text
   end, 30, "the shell did not start a Machine server")
   local key = require("core.machine_project").key(id, (scratch:gsub("/", "\\")))
   assert(core.open_project_in_same_window(key), "Project could not select the Machine Project")
  end
  if action == "launch-machine-unfocused" and names[path] == "m" then
   -- An unfocused Window runs only background threads, 5 seconds after its last redraw. A remote shell, then an
   -- External Agent, sends output, stays quiet longer than that, and sends more. The private desktop gives the Window
   -- no focus.
   local view, chat, late, chat_late
   local ok, err = pcall(function()
    wait(function() local machine = require("core.fs").machine; return machine and machine.state == "ready" end, 30,
     "the Machine Project did not connect")
    view = require("plugins.terminal").open {cwd=path, shell=[[powershell.exe -NoLogo -NoProfile -Command ]]
     .. [["Write-Output ANVIL_EARLY; Start-Sleep 9; Write-Output ANVIL_LATE; Start-Sleep 120"]]}
    local function shown(marker)
     return view.session and view.session:text_capture().text:find(marker, 1, true)
    end
    wait(function() return shown("ANVIL_EARLY") end, 30, "the Machine Terminal did not start")
    local early = system.get_time()
    assert(not system.window_has_focus(core.window), "the Window has the focus, so the check is not valid")
    wait(function() return shown("ANVIL_LATE") end, 30, "the Machine Terminal showed no output while the Window had no focus")
    late = system.get_time() - early
    -- The shell prints 9 seconds after ANVIL_EARLY.
    assert(late < 13, string.format("the Machine Terminal output waited %.1f seconds while the Window had no focus", late - 9))

    local function request(method, params)
     local done, failure, result
     params.project = path:gsub("/", "\\")
     require("core.fs").machine:request(method, params, nil, function(e, r) done, failure, result = true, e, r end)
     wait(function() return done end, 10, method .. " got no answer")
     assert(not failure, failure and failure.message)
     return result
    end
    local agent = request("external.register", {}).agent
    request("external.read", {agent=agent, listen=true})
    request("external.post", {agent=agent, text="ANVIL_EARLY_MESSAGE", from={kind="self"}})
    chat = require("plugins.external_agents").open(agent)
    wait(function() return #chat.messages == 1 end, 30, "the External Agent View did not load its thread")
    coroutine.yield(9)
    assert(not system.window_has_focus(core.window), "the Window has the focus, so the check is not valid")
    request("external.post", {agent=agent, text="ANVIL_LATE_MESSAGE", from={kind="self"}})
    local posted = system.get_time()
    wait(function() return #chat.messages == 2 end, 30, "the External Agent View showed no message while the Window had no focus")
    chat_late = system.get_time() - posted
    assert(chat_late < 4, string.format("the External Agent message waited %.1f seconds while the Window had no focus", chat_late))
   end)
   if view then view:on_close() end
   if chat then chat:on_close() end
   save("m-unfocused", {ok=ok, error=ok and nil or tostring(err), late_seconds=late, chat_seconds=chat_late})
  end
  if action == "launch-machine-project" and names[path] == "m" then
   local ok, err = pcall(function()
    local files = wait(function()
     local list = require("core.project_files").list(path)
     for _, file in ipairs(list or {}) do
      if file.path:match("machine%-note%.md$") then return list end
     end
    end, 30, "the Machine's file list has no machine-note.md")
    -- A refusal of the guard is an error that the user sees. Startup and an open file must not cause one.
    local note = path:gsub("/", "\\") .. "\\machine-note.md"
    core.open_file(note)
    local buffer = wait(function() return core.buffer_registry:find(note) end, 10, "the Machine's file did not open")
    wait(function() return buffer.lines[1] == "note\n" end, 20, "the Machine's file did not load")
    local storage = require "core.storage"
    local project_key = require("core.machine_project").root_key(core.root_project().path)
    local function contains_note(value)
     if type(value) ~= "table" then
      return type(value) == "string" and (value == "machine-note.md" or common.path_equals(value, note))
     end
     for _, child in pairs(value) do if contains_note(child) then return true end end
     return false
    end
    core.request_workspace_save("Machine Project probe", 0)
    wait(function()
     for _, item in ipairs(core.log_items) do
      assert(item.level ~= "ERROR" or not item.text:find("refused", 1, true), item.text)
     end
     for _, key in ipairs(storage.keys("ws")) do
      local saved = storage.load("ws", key)
      if saved and saved.path == project_key and contains_note(saved.pane_state) then return true end
     end
    end, 20, "the Machine Workspace did not save its open file during use")
   end)
   save("m-files", {ok=ok, error=ok and nil or tostring(err)})
  end
 end)
end
