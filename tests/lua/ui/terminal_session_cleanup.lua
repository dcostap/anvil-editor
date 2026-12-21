local ready = dofile("tests/fixtures/terminal_ready.lua")
local test = require "core.test"
local system = require "system"
local terminal = require "plugins.terminal"
local worker_pool = require "core.worker_pool"

local function write(path, text)
  local file = assert(io.open(path, "wb")); file:write(text); file:close()
end

local function run_worker(payload)
  local pool, result = worker_pool.system(), nil
  assert(pool:submit {
    kind = "core.workers.terminal_sessions", priority = "interactive", payload = payload,
    on_result = function(message) result = message.payload end,
  })
  local deadline = system.get_time() + 30
  repeat pool:drain(); coroutine.yield(0.01) until result or system.get_time() >= deadline
  return assert(result, "the Terminal Session worker did not answer")
end

test.describe("Terminal Session record cleanup", function()
  test.it("expires only closed sessions after 30 days and keeps ended Workspace sessions", function()
    test.skip_if(PLATFORM ~= "Windows", "Windows process identities")
    local ffi = require "ffi"
    ffi.cdef [[
      typedef struct { unsigned long low, high; } CleanupFileTime;
      void * __stdcall CreateFileA(const char *path, unsigned long access, unsigned long share,
        void *security, unsigned long disposition, unsigned long flags, void *template_file);
      int __stdcall SetFileTime(void *file, const CleanupFileTime *created,
        const CleanupFileTime *accessed, const CleanupFileTime *modified);
      int __stdcall CloseHandle(void *handle);
    ]]
    local kernel = ffi.load("kernel32")
    local directory = USERDIR .. "/terminal-sessions/"
    system.mkdir(directory)
    local outside = USERDIR .. "/keep-outside-snapshot.txt"
    write(outside, "keep")
    local view = ready(terminal.open { cwd = system.getcwd(), shell = "cmd.exe /D /Q" })
    local function age(path)
      local file = kernel.CreateFileA(path, 0x100, 7, nil, 3, 0x80, nil)
      test.ok(file ~= ffi.cast("void *", -1))
      local ticks = (os.time() - 31 * 86400 + 11644473600) * 10000000
      local modified = ffi.new("CleanupFileTime[1]")
      modified[0].low, modified[0].high = ticks % 4294967296, math.floor(ticks / 4294967296)
      local changed = kernel.SetFileTime(file, nil, nil, modified)
      kernel.CloseHandle(file)
      test.ok(changed ~= 0)
    end
    local function cleanup(id)
      local pool = worker_pool.system()
      local job = assert(terminal.cleanup_records(id))
      local deadline = system.get_time() + 30
      repeat pool:drain(); coroutine.yield(0.01)
      until pool:status(job).finished_at or system.get_time() >= deadline
      test.equal(pool:status(job).status, "complete")
    end
    local live = directory .. view.session_id
    local ended = ready(terminal.TerminalView {shell = "cmd.exe /D /Q"})
    local state, host = ended:get_state(), ended.session:stats().host_pid
    local restored
    local ids = { string.rep("a", 32), string.rep("b", 32) }
    local ok, err = pcall(function()
      write(live .. ".closed", "")
      age(live .. ".closed")
      for i, id in ipairs(ids) do
        write(directory .. id .. ".snapshot", "owned")
        write(directory .. id .. ".lua", string.format(
          "return {session_id=%q, host_pid=%d, host_creation_time=%q, snapshot_path=%q}",
          id, 0x7fffffff, "0000000000000001", outside))
        write(directory .. id .. ".closed", "")
        age(directory .. id .. ".lua")
        if i == 1 then age(directory .. id .. ".closed") end
      end
      ended:end_session()
      require("terminal_native").finish_close_commands()
      local deadline = system.get_time() + 30
      while system.process_state(host) ~= "ended" and system.get_time() < deadline do coroutine.yield(0.01) end
      test.equal(system.process_state(host), "ended")
      age(directory .. state.session_id .. ".lua")
      cleanup()
      restored = terminal.from_state(state, nil, "workspace")
      test.equal(restored.state, "deferred", "cleanup lost an ended Workspace session")
      test.equal(restored.session_id, state.session_id)
      test.equal(system.get_file_info(directory .. ids[1] .. ".lua"), nil, "expired dead record remained")
      test.equal(system.get_file_info(directory .. ids[1] .. ".snapshot"), nil)
      test.is_nil(system.get_file_info(directory .. ids[1] .. ".closed"))
      test.ok(system.get_file_info(directory .. ids[2] .. ".lua"), "recently closed record was removed")
      test.ok(system.get_file_info(live .. ".lua"), "live record was removed")
      test.ok(system.get_file_info(live .. ".closed"))
      test.ok(system.get_file_info(outside), "record supplied an unowned deletion path")
      test.ok(os.remove(directory .. ids[2] .. ".closed"))
      cleanup(ids[2])
      test.equal(system.get_file_info(directory .. ids[2] .. ".lua"), nil, "explicit dead-session cleanup did not finish")
    end)
    if restored then restored:on_close() end
    ended:on_close()
    os.remove(live .. ".closed")
    view:on_close()
    for _, id in ipairs(ids) do
      os.remove(directory .. id .. ".lua"); os.remove(directory .. id .. ".snapshot"); os.remove(directory .. id .. ".closed")
    end
    os.remove(outside)
    test.ok(ok, err)
  end)

  test.it("treats a host whose process ID now names a protected process as ended", function()
    test.skip_if(PLATFORM ~= "Windows", "Windows process identities")
    -- PID 4 is the System process: Anvil cannot open it, and it started long before this host.
    local userdir = USERDIR .. "/reused host id"
    local directory = userdir .. "/terminal-sessions/"
    system.mkdir(userdir); system.mkdir(directory)
    local id, conversation = string.rep("c", 32), userdir .. "/conversation.jsonl"
    write(directory .. id .. ".lua", string.format("return {session_id=%q, host_pid=4, host_creation_time=%q, "
      .. "busy=true, status='running', interrupted_pid=1234}", id, "0000000000000001"))
    write(directory .. id .. ".agent", "pid=1234\nppid=1\nsession=" .. conversation .. "\n")
    write(directory .. id .. ".closed", "")
    local ok, err = pcall(function()
      test.is_nil(run_worker({ userdir = userdir, agent_session = conversation, except = string.rep("d", 32) }).owner,
        "an ended host still owned its Pi conversation")
      test.equal(run_worker({ userdir = userdir, id = id }).removed, 1, "cleanup kept the ended host's record")
    end)
    test.ok(test.remove_tree(userdir))
    test.ok(ok, err)
  end)
end)
