local common = require "core.common"
local core = require "core"
local test = require "core.test"
local process_stream = require "core.process_stream"
local worker_pool = require "core.worker_pool"

local function lua_command(code)
  return { EXEFILE, "run", "-e", code }
end

-- Windows children write stdout in text mode, so "\n" arrives as "\r\n".
local function next_line(stream)
  local line = stream:read_line()
  return line and line:gsub("\r$", "")
end

local function read_all_lines(stream, timeout)
  local lines = {}
  local deadline = system.get_time() + (timeout or 10)
  while system.get_time() < deadline do
    local line = next_line(stream)
    if line then
      lines[#lines + 1] = line
    elseif stream.done then
      return lines
    else
      coroutine.yield(0.005)
    end
  end
  test.fail("Timed out waiting for the process stream to finish")
end

test.describe("process stream", function()
  test.it("delivers stdout lines in order, including an unterminated last line", function()
    local stream = test.not_nil(process_stream.start(lua_command(
      "io.stdout:write('first\\nsecond\\nlast') io.stderr:write('warned')"
    ), { stderr = true }))
    test.same(read_all_lines(stream), { "first", "second", "last" })
    test.equal(stream.exit_code, 0)
    test.is_nil(stream.error)
    test.equal(stream:take_stderr(), "warned")
  end)

  test.it("delivers all output when it exceeds the unread output window", function()
    local stream = test.not_nil(process_stream.start(lua_command(
      "for i = 1, 5000 do io.stdout:write(('line %05d\\n'):format(i)) end"
    ), { window_bytes = 1024 }))
    local lines = read_all_lines(stream)
    test.equal(#lines, 5000)
    test.equal(lines[1], "line 00001")
    test.equal(lines[5000], "line 05000")
  end)

  test.it("finishes a process that writes no output", function()
    local stream = test.not_nil(process_stream.start(lua_command("local quiet = true")))
    test.same(read_all_lines(stream), {})
    test.equal(stream.exit_code, 0)
  end)

  test.it("reports a command that cannot start", function()
    local stream = test.not_nil(process_stream.start({ USERDIR .. PATHSEP .. "missing-program.exe" }))
    test.same(read_all_lines(stream), {})
    test.not_nil(stream.error)
  end)

  test.it("refuses an owned tree when the process requests detach", function()
    local proc, reason = process.start(lua_command("os.exit(0)"), {kill_tree = true, detach = true})
    test.is_nil(proc)
    test.not_nil(reason)
  end)

  test.it("waits for the exit status after output closes", function()
    local stream = test.not_nil(process_stream.start(lua_command(
      "io.stdout:close() io.stderr:close() system.sleep(0.35) os.exit(19)"), {stderr = true}))
    test.same(read_all_lines(stream), {})
    test.equal(stream.exit_code, 19)
  end)

  test.it("keeps reading both pipes after the process exits until their output ends", function()
    -- The output collector can publish bytes after the process reports exit.
    local process_api = require "process"
    local pipes = {
      [process_api.STREAM_STDOUT] = { "", "", "last output" },
      [process_api.STREAM_STDERR] = { "", "", "", "last error" },
    }
    local child = {
      read = function(_, stream) return table.remove(pipes[stream], 1) end,
      running = function() return false end,
      returncode = function(self)
        if self.exited then return 17 end
        self.exited = true
      end,
      kill = function() end,
    }
    local old_process = _G.process
    _G.process = setmetatable({ start = function() return child end }, { __index = process_api })
    local out, err, code = {}, {}
    local deadline = system.get_time() + 5
    local ok, failure = pcall(function()
      require("core.workers.process_stream").run({ command = { "fake-child" }, stderr = "pipe" }, {
        cancelled = function() return system.get_time() >= deadline end,
        send = function(message)
          local payload = message.payload
          if message.type == "chunk" then
            out[#out + 1] = payload.stdout
            err[#err + 1] = payload.stderr
          elseif message.type == "final" then
            code = payload.code
          end
          return true
        end,
      })
    end)
    _G.process = old_process
    if not ok then error(failure, 0) end
    test.equal(table.concat(out), "last output")
    test.equal(table.concat(err), "last error")
    test.equal(code, 17)
  end)

  test.it("marks a stream cancelled before its worker reports termination", function()
    local original_named = worker_pool.named
    local callbacks
    local worker_finished = false
    local handle = { id = "cancel-seam" }
    local fake_pool = {
      submit = function(_, spec)
        callbacks = spec
        return handle
      end,
      cancel = function(_, cancelled_handle)
        test.equal(cancelled_handle, handle)
        core.add_thread(function()
          coroutine.yield(0)
          worker_finished = true
          callbacks.on_cancelled({})
        end)
      end,
    }
    worker_pool.named = function() return fake_pool end
    local ok, err = pcall(function()
      local stream = test.not_nil(process_stream.start({ "fake-child" }))
      stream:cancel()
      test.ok(stream.done)
      test.equal(stream.error, "cancelled")
      test.not_ok(worker_finished)
    end)
    worker_pool.named = original_named
    if not ok then error(err, 0) end
    local deadline = system.get_time() + 5
    while not worker_finished and system.get_time() < deadline do coroutine.yield(0.01) end
    test.ok(worker_finished, "the fake worker did not finish after cancellation returned")
  end)

  test.it("with kill_tree, a cancel stops a child that keeps stdout open after its parent ended", function()
    local folder = USERDIR .. PATHSEP .. "process-tree-" .. math.floor(system.get_time() * 1000) % 1000000
    test.ok(common.mkdirp(folder))
    local beat = folder .. PATHSEP .. "beat"
    -- The child writes a new count to `beat` until it stops.
    local child = ("local n = 0 while n < 400 do n = n + 1 local f = io.open(%q, 'wb') if f then f:write(n) f:close() end "
      .. "system.sleep(0.05) end"):format(beat)
    local parent = ("process.start({%q, 'run', '-e', %q}, {detach = true, background = false, stdin = process.REDIRECT_DISCARD, "
      .. "stdout = process.REDIRECT_PARENT, stderr = process.REDIRECT_DISCARD}) io.stdout:write('started\\n') "
      .. "io.stdout:flush()"):format(EXEFILE, child)
    local command = PLATFORM == "Windows" and lua_command(parent) or {"sh", "-c", '"$@" & echo started', "sh", EXEFILE, "run", "-e", child}
    local stream = test.not_nil(process_stream.start(command, { kill_tree = true }))
    local function count()
      local f = io.open(beat, "rb")
      local text = f and f:read("*a")
      if f then f:close() end
      return text
    end
    local function wait(predicate, message)
      local deadline = system.get_time() + 10
      while not predicate() do
        if system.get_time() > deadline then test.fail(message) end
        coroutine.yield(0.05)
      end
    end
    wait(function() return next_line(stream) == "started" end, "The parent did not start the child")
    wait(function() return count() ~= nil end, "The child did not start")
    -- The child holds the parent's stdout, so the stream does not end.
    local before = count()
    wait(function() return count() ~= before end, "The child does not run")
    test.not_ok(stream.done, "The stream ended while the child holds stdout")
    stream:cancel()
    local last, same_since = nil, system.get_time()
    wait(function()
      local now = count()
      if now ~= last then last, same_since = now, system.get_time() end
      return system.get_time() - same_since > 0.5
    end, "The child still runs after the cancel")
    test.ok(test.remove_tree(folder))
  end)

  test.it("cancels a running process stream", function()
    local stream = test.not_nil(process_stream.start(lua_command(
      "io.stdout:setvbuf('no') while true do io.stdout:write('tick\\n') system.sleep(0.02) end"
    )))
    local deadline = system.get_time() + 10
    local first
    repeat
      first = next_line(stream)
      if not first then coroutine.yield(0.005) end
    until first or stream.done or system.get_time() >= deadline
    test.equal(first, "tick")
    stream:cancel()
    test.ok(stream.done)
    test.is_nil(stream:read_line())
  end)
end)
