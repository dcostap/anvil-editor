-- mod-version:3
-- Seam: native Window Close and native controls on isolated owned Windows, with real Project Close choices.
-- Window A holds Project and Other; Window B holds Replacement.
local action = os.getenv("ANVIL_PROJECT_PROBE")
if not action or not action:match("^windows%-close") then return end
local restart = action == "windows-close-restart"
local dirty = action == "windows-close-dirty" or action == "windows-close-cleanup-cancel"
  or action == "windows-close-all-cancel" or restart
local terminals = action == "windows-close-terminals-keep" or action == "windows-close-terminals-end"
  or action == "windows-close-all-terminals" or restart
local core, common = require "core", require "core.common"
local command = require "core.command"
local ffi = require "ffi"
ffi.cdef [[
 unsigned long __stdcall GetCurrentProcessId(void);
 int __stdcall EnumWindows(int (__stdcall *)(void *, intptr_t), intptr_t);
 unsigned long __stdcall GetWindowThreadProcessId(void *, unsigned long *);
 void * __stdcall GetPropW(void *, const wchar_t *);
 int __stdcall IsWindowVisible(void *);
 int __stdcall IsIconic(void *);
 int __stdcall PostMessageW(void *, unsigned int, uintptr_t, intptr_t);
 void * __stdcall GetWindow(void *, unsigned int);
 int __stdcall GetWindowTextW(void *, wchar_t *, int);
 void * __stdcall OpenProcess(unsigned long, int, unsigned long);
 unsigned long __stdcall WaitForSingleObject(void *, unsigned long);
 int __stdcall TerminateProcess(void *, unsigned int);
 int __stdcall CloseHandle(void *);
 long __stdcall NtSuspendProcess(void *);
 long __stdcall NtResumeProcess(void *);
 typedef struct { long left, top, right, bottom; } AnvilProbeRect;
 int __stdcall GetWindowRect(void *, AnvilProbeRect *);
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
 error(message or "Window Close probe timed out")
end
local function trace()
 local file = assert(io.open(os.getenv("ANVIL_SURFACE_LOG"), "rb"))
 local text = file:read("*a"); file:close(); return text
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
local function window_title(window)
 local text = ffi.new("wchar_t[128]")
 local length = user32.GetWindowTextW(window, text, 128)
 local label = {}; for i=0,length-1 do label[#label+1] = string.char(text[i] < 128 and text[i] or 63) end
 return table.concat(label)
end
local function dialog(pid, title)
 local found
 local cb = ffi.cast("int (__stdcall *)(void *, intptr_t)", function(window)
  local owner = ffi.new("unsigned long[1]"); user32.GetWindowThreadProcessId(window, owner)
  if tonumber(owner[0]) == pid and user32.IsWindowVisible(window) ~= 0 then
   if window_title(window) == title then found = window; return 0 end
  end
  return 1
 end)
 user32.EnumWindows(cb, 0); cb:free(); return found
end
local function quit() core.exit(function() core.quit_request = true end, true) end
-- A reopened Project starts again and numbers its Close choices from 1.
local function forget(name)
 for _, kind in ipairs {"ready", "cleanup"} do os.remove(root .. "/" .. name .. "-" .. kind .. ".lua") end
 for i = 1, 4 do
  for _, kind in ipairs {"nag", "answer", "cancelled"} do os.remove(root .. "/" .. kind .. "-" .. name .. "-" .. i .. ".lua") end
 end
end
-- App State lists the Windows that the next start opens.
local function saved_windows()
 local file = assert(io.open(root .. "/user/shell-windows.state", "rb"))
 local text = file:read("*a"); file:close()
 local ids = {}
 for id in text:gmatch("\nwindow (%d+) ") do ids[#ids + 1] = tonumber(id) end
 table.sort(ids)
 return ids
end
local names = {[root .. "/Project"] = "a", [root .. "/Replacement"] = "b", [root .. "/Other"] = "c"}
local scratch_close = action == "windows-close-scratch"

if path:match("/driver$") then
 core.add_background_thread(function()
  local subject, restarted_shell
  local handles = {}
  local terminal_states = {}
  local ok, err = pcall(function()
   subject = assert(require("core.process").start({EXEFILE,"--shell",root .. "/Project"}, {
    stdin=process.REDIRECT_DISCARD, stdout=process.REDIRECT_DISCARD, stderr=process.REDIRECT_DISCARD}))
   local a = wait(function() return load("a-ready") end, 20)
   local b = wait(function() return load("b-ready") end, 20)
   local shell = a.shell_pid
   local function open(pid)
    local handle = assert(kernel.OpenProcess(0x1F0FFF, 0, pid)); handles[#handles+1] = handle; return handle
   end
   local function running(handle) return kernel.WaitForSingleObject(handle, 0) == 258 end
   local function count() local _, n = windows(shell); return n end
   local all = windows(shell); local aw, bw = assert(all[a.window_id]), assert(all[b.window_id])
   local pa, pb = open(a.pid), open(b.pid)
   -- Native controls of a Window must not wait for any Project.
   local function controls(window, label)
    user32.PostMessageW(window, 0x112, 0xf020, 0)
    wait(function() return user32.IsIconic(window) ~= 0 end, 3, label .. " native Minimize was blocked")
    user32.PostMessageW(window, 0x112, 0xf120, 0)
    wait(function() return user32.IsIconic(window) == 0 end, 3, label .. " native Restore was blocked")
   end
   local function new_window(window, label)
    local before = count()
    user32.PostMessageW(window, 0x112, 0xe010, 0)
    wait(function() return count() == before + 1 end, 5, label .. " native New Window was blocked")
    for id, item in pairs(windows(shell)) do
     if id ~= a.window_id and id ~= b.window_id then user32.PostMessageW(item, 0x10, 0, 0) end
    end
    wait(function() return count() == before end, 5, "empty Window Close was blocked")
   end
   local function finish_b()
    assert(not load("nag-b-1"), "Window A Close asked Window B's Project")
    assert(running(pb) and subject:running(), "Window A Close ended Window B's Project or the shell")
    assert(count() == 1 and windows(shell)[b.window_id], "Window A Close removed the wrong Window")
    controls(bw, "Window B")
    -- The last Window Close ends the shell through the normal shutdown.
    user32.PostMessageW(bw, 0x10, 0, 0)
    if dirty then
     wait(function() return load("nag-b-1") end, 8, "last Window Close did not ask its dirty Project")
     save("answer-b-1", "discard")
    end
    wait(function() return not subject:running() end, 15, "last Window Close did not end the shell")
    assert(subject:returncode() == 0, "last Window Close ended the shell with a failure")
   end

   if scratch_close then
    local scratch = wait(function() return load("scratch-ready") end, 20)
    assert(scratch.window == a.window_id)
    save("command-scratch", "core:close_current_window")
    wait(function() return count() == 1 end, 8, "Scratch blocked Window Close")
    local moved = wait(function() return load("scratch-moved") end, 5)
    assert(moved.window == b.window_id and moved.host == scratch.host, "Scratch lost its running Terminal")
    return finish_b()
   end
   if action == "windows-close-launch" then
    -- Other's launch worker is paused. Window A Close must wait for it, then close Other and Project.
    wait(function() return trace():find("Shell paused the owned Project launch worker", 1, true) end, 10)
    controls(aw, "Window A")
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return not running(pa) end, 20, "Window A Close did not close Project after a pending launch")
    wait(function() return count() == 1 end, 20, "Window A Close did not finish after a pending launch")
    for pid in trace():gsub("\\", "/"):gmatch("Shell started Project pid=(%d+) path=[^\r\n]+/Other[\r\n]") do
     assert(not running(open(tonumber(pid))), "Window A Close left the launched Project running")
    end
    return finish_b()
   end

   local c = wait(function() return load("c-ready") end, 20)
   assert(c.window_id == a.window_id, "Other did not load into Window A")
   local pc = open(c.pid)

   if action == "windows-close-terminals-keep" or action == "windows-close-terminals-end" then
    local ta, tb, tc = open(a.host_pid), open(b.host_pid), open(c.host_pid)
    terminal_states = {a.terminal, b.terminal, c.terminal}
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return load("nag-c-1") end, 15, "Window Close did not ask about idle Terminals")
    save("answer-c-1", "cancel")
    wait(function() return load("cancelled-c-1") end, 10)
    assert(running(pa) and running(pc) and running(ta) and running(tc), "Cancel ended a Project or Terminal")
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return load("nag-c-2") end, 15, "Window Close did not ask again after Cancel")
    save("answer-c-2", action == "windows-close-terminals-keep" and "keep" or "end")
    wait(function() return count() == 1 end, 20, "one Terminal choice did not close both Projects")
    assert(not load("nag-a-1"), "Window Close asked for each Project separately")
    assert(not load("nag-b-1") and running(pb) and running(tb), "Window Close affected another Window")
    if action == "windows-close-terminals-keep" then
     assert(running(ta) and running(tc), "Keep running ended an idle Terminal")
    else
     wait(function() return not running(ta) and not running(tc) end, 20, "End all left a Terminal running")
     for _, state in ipairs {a, c} do
      local file = assert(io.open(state.record, "rb"), "End all removed the revival record")
      file:close()
     end
    end
    user32.PostMessageW(bw, 0x10, 0, 0)
    wait(function() return load("nag-b-1") end, 15, "another Window reused the first Window's choice")
    save("answer-b-1", "end")
    wait(function() return not subject:running() and not running(tb) end, 20)
    return
   end

   if action == "windows-close-update-disconnect" then
    -- Hold the selected Project alive while its transport fails. Its later exit
    -- must still complete the update, even without a final exit notification.
    assert(ntdll.NtSuspendProcess(pc) >= 0)
    local function request_update()
     local request = assert(require("core.process").start({EXEFILE, "--prepare-update"}, {
      stdin=process.REDIRECT_DISCARD, stdout=process.REDIRECT_DISCARD, stderr=process.REDIRECT_DISCARD}))
     wait(function() return not request:running() end, 10, "update request did not return")
     assert(request:returncode() == 0, "shell rejected the update request")
    end
    request_update()
    user32.PostMessageW(aw, 0x804b, 8, 0) -- Break only this owned Project's pipe.
    wait(function() return trace():find("Shell connection failed: pipe connection ended", 1, true) end,
     10, "Project transport did not fail")
    request_update()
    assert(running(pc), "update retry killed a Project that had not finished")
    local warning = wait(function() return dialog(shell, "Anvil - Project not responding") end,
     15, "connection loss removed the pending Close's Wait choice")
    assert(user32.GetWindow(warning, 4) == aw, "Close warning used the wrong Window")
    user32.PostMessageW(warning, 0x466, 7, 0) -- TaskDialog Wait
    user32.PostMessageW(warning, 0x111, 7, 0) -- MessageBox fallback
    wait(function() return trace():find("Shell close timeout: Wait selected", 1, true) end, 5)
    assert(running(pc), "Wait ended the disconnected Project")
    assert(ntdll.NtResumeProcess(pc) >= 0)
    wait(function() return not running(pc) end, 30, "disconnected Project did not finish shutdown")
    wait(function() return not subject:running() end, 30, "update stopped after the disconnected Project exited")
    assert(not running(pa) and not running(pb), "update left another Project running")
    assert(subject:returncode() == 0, "update ended the shell with a failure")
    return
   end

   if action == "windows-close-cleanup-unload" then
    save("unload-c", true)
    wait(function() return load("cleanup-c") end, 10, "Other did not reach cleanup")
    wait(function()
     local text = ffi.new("wchar_t[128]")
     local length = user32.GetWindowTextW(aw, text, 128)
     local label = {}; for i=0,length-1 do label[#label+1] = string.char(text[i] < 128 and text[i] or 63) end
     return table.concat(label) == "Project"
    end, 5, "Unload kept the closing Project selected during cleanup")
    assert(running(pc) and running(pa), "Unload ended a Project before the cleanup check")
    assert(user32.IsWindowVisible(aw) ~= 0, "Project unload hid its Window")
    save("release-cleanup", true)
    wait(function() return not running(pc) end, 10)
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return count() == 1 end, 10)
    return finish_b()
   end

   if action == "windows-close-cleanup" then
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return load("cleanup-c") end, 10, "Other did not reach cleanup")
    wait(function() return load("cleanup-a") end, 5, "Window Close waited for Other's cleanup before closing Project")
    wait(function() return user32.IsWindowVisible(aw) == 0 end, 5, "Window stayed visible during cleanup")
    assert(running(pa) and running(pc), "cleanup fixture did not keep both Projects alive")
    assert(user32.IsWindowVisible(bw) ~= 0 and running(pb), "Close hid or ended the other Window")
    save("release-cleanup", true)
    wait(function() return count() == 1 end, 10, "Window cleanup did not finish")
    return finish_b()
   end

   if action == "windows-close-dirty" or action == "windows-close-cleanup-cancel" then
    -- Window A selects Other. Close asks it first, then Project. Cancel stops the remaining Close requests.
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return load("nag-c-1") end, 8, "Window A Close did not ask its selected dirty Project")
    assert(not load("nag-a-1"), "Window A Close asked two Projects at once")
    save("answer-c-1", "discard")
    if action == "windows-close-cleanup-cancel" then
     wait(function() return load("cleanup-c") end, 8, "Other did not reach cleanup")
    else
     wait(function() return not running(pc) end, 8, "accepted Close did not end Other")
    end
    wait(function() return load("nag-a-1") end, 8, "Window A Close did not ask its next dirty Project")
    save("answer-a-1", "cancel")
    wait(function() return load("cancelled-a-1") end, 5)
    coroutine.yield(1)
    assert(not load("nag-a-2"), "Cancel did not stop Window A's later Close requests")
    assert(running(pa) and count() == 2, "Cancel ended Project or removed Window A")
    if action == "windows-close-cleanup-cancel" then
     assert(running(pc), "cleanup fixture ended before cancellation")
     assert(user32.IsWindowVisible(aw) ~= 0, "Close hid a Window with a cancelled Project")
     save("release-cleanup", true)
     wait(function() return not running(pc) end, 8)
     coroutine.yield(.5)
     assert(not load("nag-a-2") and running(pa), "completed cleanup restarted the cancelled Window Close")
    end
    assert(not running(pc), "Cancel revived an accepted Close")
    assert(not load("nag-b-1") and running(pb), "Window A Close reached Window B")
    controls(aw, "Window A")
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return load("nag-a-2") end, 8, "second Window A Close did not ask its dirty Project")
    save("answer-a-2", "discard")
    wait(function() return not running(pa) end, 8, "accepted Close did not end Project")
    wait(function() return count() == 1 end, 8, "Window A did not close after its last Project")
    return finish_b()
   end

   if action == "windows-close-hang" then
    assert(ntdll.NtSuspendProcess(pc) >= 0)
    controls(aw, "Window A with a hung Project")
    new_window(bw, "Window B with a hung Project in Window A")
    user32.PostMessageW(aw, 0x10, 0, 0)
    local warning = wait(function() return dialog(shell, "Anvil - Project not responding") end, 10,
     "Window A Close did not offer Wait or Force close for its hung Project")
    assert(user32.GetWindow(warning, 4) == aw, "hung Project warning used the wrong Window")
    controls(bw, "Window B during Window A's close warning")
    new_window(bw, "Window B during Window A's close warning")
    user32.PostMessageW(warning, 0x466, 6, 0) -- TaskDialog Force close
    user32.PostMessageW(warning, 0x111, 6, 0) -- MessageBox fallback
    wait(function() return not running(pc) end, 8, "Force close did not end the hung Project")
    wait(function() return not running(pa) end, 8, "Window A Close did not continue with Project")
    wait(function() return count() == 1 end, 8, "Window A did not close after Force close")
    return finish_b()
   end

   if action == "windows-close-crash" then
    assert(kernel.TerminateProcess(pc, 3) ~= 0)
    wait(function() return trace():find("Shell state: Failed Project=[1-9]") end, 10, "shell did not mark the crashed Project Failed")
    controls(aw, "Window A with a crashed Project")
    new_window(bw, "Window B with a crashed Project in Window A")
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return not running(pa) end, 10, "Window A Close did not close Project after a crash")
    wait(function() return count() == 1 end, 10, "Window A did not close after a crashed Project")
    return finish_b()
   end

   if action == "windows-close-gpu" then
    -- Each Window owns its D3D11 device. A present failure in A must not reach B.
    user32.PostMessageW(aw, 0x804b, 5, 0)
    wait(function() return trace():find("Shell GPU failure", 1, true) end, 5, "present fault did not fail Window A")
    wait(function() return trace():find("Shell rebuilt GPU presentation", 1, true) end, 5, "Window A did not rebuild its GPU presentation")
    controls(aw, "Window A after its GPU failure")
    new_window(bw, "Window B after Window A's GPU failure")
    local _, failures = trace():gsub("Shell GPU failure", "")
    local _, rebuilds = trace():gsub("Shell rebuilt GPU presentation", "")
    assert(failures == 1 and rebuilds == 1, "Window A's GPU failure reached another Window")
    assert(not trace():find("Shell state: Failed Project=[1-9]"), "a GPU failure failed a Project")
    assert(running(pb) and running(pa), "GPU failure ended a Project")
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return not running(pa) and not running(pc) end, 10, "Window A Close did not close its Projects after a GPU failure")
    wait(function() return count() == 1 end, 10, "Window A did not close after its GPU failure")
    return finish_b()
   end

   if restart then
    local initial = {a = a, b = b, c = c}
    local hosts = {open(a.host_pid), open(b.host_pid), open(c.host_pid)}
    terminal_states = {a.terminal, b.terminal, c.terminal}
    local function first_prompt()
     for _, name in ipairs {"b", "c", "a"} do
      if load("nag-" .. name .. "-1") then return name end
     end
    end
    save("command-b", "core:restart_all_windows")
    local first = wait(first_prompt, 10, "Restart All Windows did not ask about unsaved changes")
    save("answer-" .. first .. "-1", "cancel")
    wait(function() return load("cancelled-" .. first .. "-1") end, 5)
    assert(subject:running() and count() == 2 and running(pa) and running(pb) and running(pc),
     "Cancel closed a Window or Project")

    save("command-" .. first, "core:restart_all_windows")
    wait(function()
     for name in pairs(initial) do
      local prompt = name .. (name == first and "-2" or "-1")
      if load("nag-" .. prompt) and not load("answer-" .. prompt) then save("answer-" .. prompt, "discard") end
     end
     return not subject:running()
    end, 20, "Restart All Windows did not close the original shell")
    assert(subject:returncode() == 0, "the original shell ended with a failure")
    local new_pid
    for name, state in pairs(initial) do
     local restored = wait(function() return load(name .. "-restarted") end, 20, "Restart did not restore Project " .. name)
     assert(restored.shell_pid ~= shell and restored.pid ~= state.pid, "Restart did not start a new process")
     assert(restored.window_id == state.window_id, "Restart moved a Project to another Window")
     assert(restored.host_pid == state.host_pid, "Restart did not reattach the same Terminal host")
     if not new_pid then new_pid = restored.shell_pid; restarted_shell = open(new_pid) end
     assert(restored.shell_pid == new_pid, "Restart started more than one shell")
    end
    local restored, n = windows(new_pid)
    assert(n == 2 and restored[a.window_id] and restored[b.window_id], "Restart did not restore both Windows")
    wait(function() return window_title(restored[a.window_id]) == "Other" end, 10,
     "Restart did not restore the Selected Project")
    save("finish-restart", true)
    wait(function() return not running(hosts[1]) and not running(hosts[2]) and not running(hosts[3]) end, 10)
    terminal_states = {}
    for _, window in pairs(restored) do user32.PostMessageW(window, 0x10, 0, 0) end
    wait(function() return not running(restarted_shell) end, 10)
    return
   end

   if action == "windows-close-all-terminals" then
    -- Close All Windows asks once for the Terminal Sessions of every Window.
    local ta, tb, tc = open(a.host_pid), open(b.host_pid), open(c.host_pid)
    terminal_states = {a.terminal, b.terminal, c.terminal}
    save("command-b", "core:close_all_windows")
    local first = wait(function() return load("nag-c-1") and "c" or load("nag-b-1") and "b" end, 15,
     "Close All Windows did not ask about idle Terminals")
    save("answer-" .. first .. "-1", "keep")
    wait(function() return not subject:running() end, 30, "Close All Windows did not end the shell")
    assert(subject:returncode() == 0, "Close All Windows ended the shell with a failure")
    assert(not load("nag-a-1") and not load(first == "c" and "nag-b-1" or "nag-c-1"),
     "Close All Windows asked about Terminals more than once")
    assert(running(ta) and running(tb) and running(tc), "Keep running ended a Terminal")
    local ids = saved_windows()
    assert(#ids == 2 and ids[1] == math.min(a.window_id, b.window_id) and ids[2] == math.max(a.window_id, b.window_id),
     "Close All Windows did not keep both Windows for the next start")
    return
   end

   if action == "windows-close-all-cancel" then
    -- Close All Windows closes the front Window first. A Cancel in the next Window keeps that Window open.
    save("command-b", "core:close_all_windows")
    local first = wait(function() return load("nag-c-1") and "c" or load("nag-b-1") and "b" end, 10,
     "Close All Windows did not ask its first dirty Project")
    local closed, survivor
    if first == "c" then
     save("answer-c-1", "discard")
     wait(function() return load("nag-a-1") end, 10, "Close All Windows did not ask the front Window's next Project")
     assert(not load("nag-b-1"), "Close All Windows asked two Windows at once")
     save("answer-a-1", "discard")
     wait(function() return load("nag-b-1") end, 10, "Close All Windows did not continue with the next Window")
     save("answer-b-1", "cancel")
     wait(function() return load("cancelled-b-1") end, 5)
     closed, survivor = {id=a.window_id, names={"a", "c"}}, "b"
    else
     save("answer-b-1", "discard")
     wait(function() return load("nag-c-1") end, 10, "Close All Windows did not continue with the next Window")
     save("answer-c-1", "cancel")
     wait(function() return load("cancelled-c-1") end, 5)
     closed, survivor = {id=b.window_id, names={"b"}}, "c"
    end
    coroutine.yield(1)
    assert(subject:running() and count() == 1, "Cancel did not keep the remaining Window open")
    assert(windows(shell)[closed.id] == nil, "Close All Windows closed the wrong Window")
    -- Reopen Closed Window returns the Window that Close All Windows closed before the Cancel.
    for _, name in ipairs(closed.names) do forget(name) end
    save("command-" .. survivor, "core:reopen_closed_window")
    wait(function() return count() == 2 end, 10, "Reopen Closed Window did not open the closed Window")
    assert(windows(shell)[closed.id], "Reopen Closed Window changed the Window ID")
    for _, name in ipairs(closed.names) do
     local state = wait(function() return load(name .. "-ready") end, 20, "a reopened Project did not start")
     assert(state.window_id == closed.id, "a reopened Project opened in another Window")
    end
    -- Close All Windows ends the shell when every Project accepts. The next start opens both Windows.
    save("command-" .. survivor, "core:close_all_windows")
    wait(function()
     for _, name in ipairs {"a", "b", "c"} do
      for i = 1, 4 do
       if load("nag-" .. name .. "-" .. i) and not load("answer-" .. name .. "-" .. i) then
        save("answer-" .. name .. "-" .. i, "discard")
       end
      end
     end
     return not subject:running()
    end, 30, "the second Close All Windows did not end the shell")
    assert(subject:returncode() == 0, "Close All Windows ended the shell with a failure")
    assert(#saved_windows() == 2, "Close All Windows did not keep both Windows for the next start")
    return
   end

   if action == "windows-close-reopen" then
    local before = ffi.new("AnvilProbeRect")
    assert(user32.GetWindowRect(aw, before) ~= 0)
    user32.PostMessageW(aw, 0x10, 0, 0)
    wait(function() return count() == 1 and not running(pa) and not running(pc) end, 15, "Window A did not close")
    -- Window A comes back with its ID, bounds, Selected Project and other loaded Project.
    forget("a"); forget("c")
    save("command-b", "core:reopen_closed_window")
    wait(function() return count() == 2 end, 10, "Reopen Closed Window did not open Window A")
    local reopened = assert(windows(shell)[a.window_id], "Reopen Closed Window changed the Window ID")
    local after = ffi.new("AnvilProbeRect")
    assert(user32.GetWindowRect(reopened, after) ~= 0)
    assert(after.left == before.left and after.top == before.top and after.right == before.right
     and after.bottom == before.bottom, "Reopen Closed Window changed the Window bounds")
    for _, name in ipairs {"a", "c"} do
     local state = wait(function() return load(name .. "-ready") end, 20, "a reopened Project did not start")
     assert(state.window_id == a.window_id, "a reopened Project opened in another Window")
    end
    wait(function() return window_title(reopened) == "Other" end, 10,
     "Reopen Closed Window did not select the Window's Selected Project")
    -- The list is empty now, so a second request opens nothing.
    save("command-b", "core:reopen_closed_window")
    coroutine.yield(1)
    assert(count() == 2, "Reopen Closed Window opened a Window that was not closed")
    save("command-b", "core:close_all_windows")
    wait(function() return not subject:running() end, 30, "Close All Windows did not end the shell")
    assert(subject:returncode() == 0, "Close All Windows ended the shell with a failure")
    assert(#saved_windows() == 2, "Close All Windows did not keep both Windows for the next start")
    return
   end

   if action == "windows-close-quit" then
    -- Quit inside a Project closes its assigned Window, including the Window's other Project.
    save("quit-c", true)
    wait(function() return not running(pc) end, 8, "Quit did not end its Project")
    wait(function() return not running(pa) end, 8, "Quit did not close the other Project in its Window")
    wait(function() return count() == 1 end, 8, "Quit did not close its assigned Window")
    return finish_b()
   end
   error("unknown Window Close probe " .. action)
  end)
  save("release-cleanup", true)
  if not ok and restarted_shell then kernel.TerminateProcess(restarted_shell, 1) end
  for _, state in ipairs(terminal_states) do
   local view = require("plugins.terminal").from_state(state)
   local deadline = system.get_time() + 20
   while view.session and view.state == "reconnecting" and system.get_time() < deadline do
    view:service_session(true); coroutine.yield(.01)
   end
   view:on_close()
  end
  local file=assert(io.open(os.getenv("ANVIL_PROJECT_PROBE_RESULT"),"wb"))
  file:write("return ",common.serialize{ok=ok,error=ok and nil or tostring(err),action=action}); file:close()
  for _, handle in ipairs(handles) do ntdll.NtResumeProcess(handle); kernel.CloseHandle(handle) end
  if subject and subject:running() then subject:terminate(); subject:wait(1) end
  quit()
 end)
elseif scratch_close and core.is_scratch_project(path) then
 core.add_background_thread(function()
  local terminal = require("plugins.terminal").open {shell="cmd.exe /D /Q", cwd=path}
  wait(function() return terminal.session and terminal.session:stats().host_pid > 0 end, 20)
  local function state() return {window=system.get_anvil_window_id(), host=terminal.session:stats().host_pid} end
  local before = state()
  save("scratch-ready", before)
  assert(command.perform(wait(function() return load("command-scratch") end)))
  wait(function() return system.get_anvil_window_id() ~= before.window end, 15)
  local after = state()
  terminal:end_session()
  save("scratch-moved", after)
 end)
elseif names[path] then
 local name = names[path]
 if (action == "windows-close-cleanup" and name ~= "b")
   or ((action == "windows-close-cleanup-cancel" or action == "windows-close-cleanup-unload") and name == "c") then
  -- Hold final destruction at the process boundary, after normal saves and exit intent.
  local guard = newproxy(true)
  getmetatable(guard).__gc = function()
   save("cleanup-" .. name, true)
   local deadline = system.get_time() + 20
   while not load("release-cleanup") and system.get_time() < deadline do system.sleep(.01) end
  end
  core.close_probe_guard = guard
 end
 core.add_background_thread(function()
  -- Let first-run Workspace setup finish before editing.
  coroutine.yield(.2)
  local editor
  local terminal
  if restart and load(name .. "-ready") then
   terminal = wait(function()
    for _, view in ipairs(require("plugins.terminal").open_views()) do
     view:service_session(true)
     if view.state == "running" then return view end
    end
   end, 15, "Restart did not restore the Terminal View")
   save(name .. "-restarted", {pid=tonumber(kernel.GetCurrentProcessId()), shell_pid=system.get_window_process_id(),
    window_id=system.get_anvil_window_id(), host_pid=terminal.session:stats().host_pid})
   wait(function() return load("finish-restart") end, 30)
   terminal:end_session()
   return
  end
  if terminals then
   terminal = require("plugins.terminal").open {shell="cmd.exe /D /Q", cwd=path, placement="new"}
   wait(function()
    terminal:service_session(true)
    return terminal.state == "running" and terminal:close_status().busy == false
   end, 30, "Terminal did not start idle")
  end
  if dirty then
   editor = core.open_file(path .. "/edited.txt", restart and {placement = "new"} or nil)
   core.set_active_view(editor)
   editor.buffer:insert(1, 1, "DIRTY_" .. name .. "_")
  end
  save(name .. "-ready", {pid=tonumber(kernel.GetCurrentProcessId()), shell_pid=system.get_window_process_id(),
   window_id=system.get_anvil_window_id(), terminal=terminal and terminal:get_state(),
   host_pid=terminal and terminal.session:stats().host_pid,
   record=terminal and (USERDIR .. "/terminal-sessions/" .. terminal.session_id .. ".lua")})
  if name == "a" and not load("b-ready") then
   -- The paused launch worker serves the second Project, so select Other before opening Window B.
   assert(system.select_project(scratch_close and USERDIR .. "/scratch" or root .. "/Other"))
   assert(core.open_project_in_new_window(root .. "/Replacement"))
  end
  -- Answer each Close choice as the driver asks. Each choice is numbered per Project.
  local asked, pending = 0, false
  while true do
   if load("unload-" .. name) then command.perform("core:unload_project"); return end
   if load("quit-" .. name) then quit(); return end
   local requested = load("command-" .. name)
   if requested then
    os.remove(root .. "/command-" .. name .. ".lua")
    assert(command.perform(requested), requested .. " did not run")
   end
   local visible = core.nag_view.visible and core.nag_view:get_title() ==
    (terminals and not restart and "Running Terminals" or "Unsaved Changes")
   if visible and not pending then asked = asked + 1; pending = true; save("nag-" .. name .. "-" .. asked, true) end
   local answer = pending and load("answer-" .. name .. "-" .. asked)
   if answer then
    pending = false
    if terminals and not restart then
     for i, option in ipairs(core.nag_view.options) do
      if option.action == answer then
       core.nag_view:change_hovered(i)
       assert(command.perform("core:select_dialog_entry"))
       break
      end
     end
     if answer == "cancel" then
      wait(function() return not core.nag_view.visible end, 5)
      save("cancelled-" .. name .. "-" .. asked, true)
     end
    elseif answer == "discard" then
     command.perform("core:select_dialog_yes")
    else
     command.perform("core:select_dialog_no")
     wait(function() return not core.nag_view.visible end, 5)
     assert(editor.buffer:is_dirty(), "cancelled Close lost the unsaved edit")
     save("cancelled-" .. name .. "-" .. asked, true)
    end
   end
   coroutine.yield(.01)
  end
 end)
end
