local core = require "core"
local test = require "core.test"

local function wait_for_running(session)
  local deadline = system.get_time() + 30
  repeat
    local _, status = session:update()
    if status.kind == "running" then return end
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  test.fail("Terminal Session did not start")
end

local function snapshot_text(snapshot)
  local parts = {}
  for _, row in ipairs(snapshot.rows or {}) do
    for _, run in ipairs(row.text_runs or {}) do
      parts[#parts + 1] = run.text
    end
    parts[#parts + 1] = "\n"
  end
  return table.concat(parts)
end


-- A new host waits up to 30 seconds for its shell on a loaded machine. Each wait ends as soon as its
-- condition holds.
local TIMEOUT = 30

local function wait_for_text(session, expected)
  local deadline = system.get_time() + TIMEOUT
  local text = ""
  local snapshot
  while system.get_time() < deadline and not text:find(expected, 1, true) do
    session:update()
    snapshot = session:snapshot(snapshot)
    text = snapshot_text(snapshot)
    if not text:find(expected, 1, true) then coroutine.yield(0.005) end
  end
  return text, snapshot
end

-- A PowerShell that reads raw input bytes until `terminator` and prints them in hex.
-- `kitty_flags` pushes Kitty keyboard flags before ANVIL_KEYS_READY.
local function key_bytes_shell(kitty_flags, terminator)
  local push = kitty_flags and ("[Console]::Write($e+'[>" .. kitty_flags .. "u'); ") or ""
  return [[powershell.exe -NoLogo -NoProfile -Command "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class AnvilConsoleMode { [DllImport(\"kernel32.dll\")] public static extern IntPtr GetStdHandle(int n); [DllImport(\"kernel32.dll\")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport(\"kernel32.dll\")] public static extern bool SetConsoleMode(IntPtr h, uint m); }'; $h=[AnvilConsoleMode]::GetStdHandle(-10); $m=0; [AnvilConsoleMode]::GetConsoleMode($h,[ref]$m)|Out-Null; [AnvilConsoleMode]::SetConsoleMode($h,($m -band (-bnot 7)) -bor 0x200)|Out-Null; $e=[char]27; ]]
    .. push .. [[[Console]::Write('ANVIL_KEYS_READY'); $s=[Console]::OpenStandardInput(); $bytes=New-Object 'System.Collections.Generic.List[byte]'; do { $v=$s.ReadByte(); if ($v -lt 0) { break }; $bytes.Add([byte]$v) } while ($v -ne ]]
    .. terminator .. [[); [Console]::WriteLine('ANVIL_KEYS='+(($bytes | ForEach-Object { $_.ToString('X2') }) -join '-'))"]]
end

local function start_key_reader(kitty_flags, terminator)
  local terminal_native = require "terminal_native"
  local session, start_error = terminal_native.new({
    cols = 80, rows = 8, cell_width = 8, cell_height = 16,
    cwd = system.getcwd(),
    shell = key_bytes_shell(kitty_flags, terminator),
  })
  test.ok(session, start_error)
  local text = wait_for_text(session, "ANVIL_KEYS_READY")
  test.ok(text:find("ANVIL_KEYS_READY", 1, true), text)
  return session
end

test.describe("Native terminal session", function()
  test.it("applies configured default and ANSI colors", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      foreground = 0x123456,
      background = 0x234567,
      cursor_color = 0x345678,
      palette = {
        0x010101, 0x654321, 0x030303, 0x040404,
        0x050505, 0x060606, 0x070707, 0x080808,
        0x090909, 0x0a0a0a, 0x0b0b0b, 0x0c0c0c,
        0x0d0d0d, 0x0e0e0e, 0x0f0f0f, 0x101010,
      },
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; [Console]::Write($e+'[31mANVIL_THEME_RED'+$e+'[0m')"]],
    })
    test.ok(session, start_error)

    local text, snapshot = wait_for_text(session, "ANVIL_THEME_RED")
    test.ok(text:find("ANVIL_THEME_RED", 1, true), text)
    test.equal(snapshot.foreground, 0x123456)
    test.equal(snapshot.background, 0x234567)
    test.equal(snapshot.cursor.color, 0x345678)
    local found_red = false
    for _, row in ipairs(snapshot.rows) do
      for _, run in ipairs(row.text_runs or {}) do
        if run.text:find("ANVIL_THEME_RED", 1, true) then
          found_red = run.fg == 0x654321
        end
      end
    end
    session:close()
    test.ok(found_red, "ANSI red did not use the configured palette")
  end)

  test.it("reports the configured light color scheme", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      foreground = 0x080808,
      background = 0xffffff,
      cursor_color = 0x000000,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_color_scheme_query.ps1]],
    })
    test.ok(session, start_error)

    local text = wait_for_text(session, "ANVIL_LIGHT_SCHEME")
    session:close()
    test.ok(text:find("ANVIL_LIGHT_SCHEME", 1, true), text)
  end)

  test.it("notifies subscribed programs when the terminal appearance changes", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 100, rows = 8, cell_width = 8, cell_height = 16,
      foreground = 0x080808, background = 0xffffff,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_color_scheme_query.ps1 -Watch]],
    })
    test.ok(session, start_error)
    local function expect_text(expected)
      local text = wait_for_text(session, expected)
      if not text:find(expected, 1, true) then
        session:close()
        test.fail("Missing " .. expected .. ": " .. text)
      end
    end
    expect_text("ANVIL_WATCH_READY")
    test.ok(session:set_colors({ background = 0x101010 }))
    expect_text("ANVIL_CHANGED_1")
    test.ok(session:set_colors({ background = 0xffffff }))
    expect_text("ANVIL_CHANGED_2")
    test.ok(session:set_colors({ background = 0xeeeeee }))
    test.ok(session:write("!"))
    expect_text("ANVIL_WATCH_OFF")
    test.ok(session:set_colors({ background = 0x101010 }))
    test.ok(session:write("!"))
    expect_text("ANVIL_WATCH_DONE")
    session:close()
  end)

  test.it("reports the current appearance after a subscribed program reconnects", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local native = require "terminal_native"
    local session = assert(native.new {
      cols = 100, rows = 8, cell_width = 8, cell_height = 16,
      foreground = 0x080808, background = 0xffffff,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_color_scheme_query.ps1 -Watch]],
    })
    local restored
    local ok, err = pcall(function()
      test.ok(wait_for_text(session, "ANVIL_WATCH_READY"):find("ANVIL_WATCH_READY", 1, true))
      test.ok(session:set_colors { background = 0x101010 })
      test.ok(wait_for_text(session, "ANVIL_CHANGED_1"):find("ANVIL_CHANGED_1", 1, true))
      local id = session:stats().session_id
      session:detach()
      local deadline = system.get_time() + TIMEOUT
      local record
      repeat
        local text = native.read_session_record(id)
        record = text and assert(load(text, "record", "t", {}))()
        if record and not record.attached then break end
        coroutine.yield(0.01)
      until system.get_time() >= deadline
      test.ok(record and not record.attached, "Terminal Session did not detach")
      restored = assert(native.new {
        session_id = record.session_id, host_pid = record.host_pid,
        host_creation_time = record.host_creation_time, pipe_name = record.pipe_name,
        foreground = 0x080808, background = 0xffffff,
      })
      local text = wait_for_text(restored, "ANVIL_CHANGED_2")
      test.ok(text:find("ANVIL_CHANGED_2", 1, true), "Missing light appearance after reconnect: " .. text)
      test.ok(restored:write("!"))
      test.ok(wait_for_text(restored, "ANVIL_WATCH_OFF"):find("ANVIL_WATCH_OFF", 1, true))
      test.ok(restored:write("!"))
      test.ok(wait_for_text(restored, "ANVIL_WATCH_DONE"):find("ANVIL_WATCH_DONE", 1, true))
    end)
    if restored then restored:close() end
    session:close()
    native.finish_close_commands()
    test.ok(ok, err)
  end)

  test.it("keeps app-positioned text around OSC 133 semantic markers", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 136, rows = 24, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_semantic_prompt_repaint.ps1]],
    })
    test.ok(session, start_error)

    local text, snapshot = wait_for_text(session, "ANVIL_FRESH_LINE")
    local capture, capture_error = session:text_capture()
    session:close()

    test.ok(text:find("ANVIL_SEMANTIC_MESSAGE", 1, true), text)
    local fresh_line_row
    for row_index, row in ipairs(snapshot.rows) do
      for _, run in ipairs(row.text_runs or {}) do
        if run.text:find("ANVIL_FRESH_LINE", 1, true) then
          fresh_line_row = row_index
        end
      end
    end
    test.equal(fresh_line_row, 21)
    test.ok(capture, capture_error)
    test.ok(capture.text:find("ANVIL_SEMANTIC_MESSAGE", 1, true), capture.text)
  end)

  test.it("describes each text run cell by its grapheme bytes and columns", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::OutputEncoding = [Text.Encoding]::UTF8; [Console]::Write('CELLS:A' + [char]0x754C + 'e' + [char]0x0301 + 'B')"]],
    })
    test.ok(session, start_error)

    local text, snapshot = wait_for_text(session, "\204\129B")
    session:close()

    local cells
    for _, row in ipairs(snapshot.rows) do
      for _, run in ipairs(row.text_runs or {}) do
        local start = run.text:find("A", 1, true)
        if run.text:find("CELLS:", 1, true) and start then
          cells = {}
          local offset = 1
          for index = 1, #run.cells, 2 do
            local bytes, columns = run.cells:byte(index, index + 1)
            if offset >= start then
              cells[#cells + 1] = { run.text:sub(offset, offset + bytes - 1), columns }
            end
            offset = offset + bytes
          end
          test.equal(offset, #run.text + 1)
        end
      end
    end
    test.ok(cells, text)
    test.same(cells, {
      { "A", 1 }, { "界", 2 }, { "e\204\129", 1 }, { "B", 1 },
    })
  end)

  test.it("runs a ConPTY command and parses its VT output", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80,
      rows = 24,
      cell_width = 8,
      cell_height = 16,
      cwd = system.getcwd(),
      shell = 'powershell.exe -NoLogo -NoProfile -Command "Write-Output ANVIL_TERMINAL_TEST; Start-Sleep -Seconds 1"',
    })
    test.ok(session, start_error)

    local deadline = system.get_time() + TIMEOUT
    local text = ""
    local changed_count = 0
    local snapshot
    while system.get_time() < deadline and not text:find("ANVIL_TERMINAL_TEST", 1, true) do
      local changed = session:update()
      if changed then changed_count = changed_count + 1 end
      snapshot = session:snapshot(snapshot)
      text = snapshot_text(snapshot)
      if not text:find("ANVIL_TERMINAL_TEST", 1, true) then coroutine.yield(0.01) end
    end
    test.ok(
      text:find("ANVIL_TERMINAL_TEST", 1, true),
      string.format("changed=%d snapshot=%q", changed_count, text)
    )
    local first_row = snapshot.rows[1]
    local clean_snapshot = session:snapshot(snapshot)
    test.ok(clean_snapshot.rows[1] == first_row)
    test.ok(type(first_row.text_runs) == "table")
    test.ok(type(first_row.backgrounds) == "table")
    test.equal(#first_row, 0)
    local row_text = session:row_text(0)
    test.ok(row_text.text:find("ANVIL_TERMINAL_TEST", 1, true), row_text.text)
    test.type(row_text.generation, "number")
    test.type(row_text.columns[1], "number")
    test.ok(session:select(0, 0, 79, 23, false))
    local selected = session:selected_text()
    test.ok(session:resize(80, 4, 8, 16))
    local resized_snapshot = session:snapshot(snapshot)
    test.equal(#resized_snapshot.rows, 4)
    session:close()
    test.ok(selected:find("ANVIL_TERMINAL_TEST", 1, true), selected)
  end)

  test.it("wakes the editor when delayed terminal output arrives", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      -- The shell prints after a line of input, so the output reaches the running session's
      -- reader. Output that arrives before the attach comes as replay, which needs no wake.
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$null = [Console]::ReadLine(); Write-Output 'ANVIL_DELAYED_OUTPUT'"]],
    })
    test.ok(session, start_error)
    wait_for_running(session)

    local woke = false
    local previous_on_event = core.on_event
    core.on_event = function(event_type, ...)
      if event_type == "terminaloutput" then woke = true end
      return previous_on_event(event_type, ...)
    end
    test.ok(session:key("return", {}))
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline and not woke do
      coroutine.yield(0.01)
    end
    core.on_event = previous_on_event
    local text = wait_for_text(session, "ANVIL_DELAYED_OUTPUT")
    session:close()
    test.ok(woke, "terminal output did not wake the editor event loop")
    test.ok(text:find("ANVIL_DELAYED_OUTPUT", 1, true), text)
  end)

  test.it("records raw ConPTY output only while a VT trace is active", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local trace_path = core.temp_filename(".vt")
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "Start-Sleep -Milliseconds 150; [Console]::Write('ANVIL_TRACE_FIRST'); Start-Sleep -Milliseconds 1000; [Console]::Write('ANVIL_TRACE_SECOND')"]],
    })
    test.ok(session, start_error)
    local started, trace_error = session:trace(trace_path)
    test.ok(started, trace_error)

    local first = wait_for_text(session, "ANVIL_TRACE_FIRST")
    test.ok(first:find("ANVIL_TRACE_FIRST", 1, true), first)
    local stopped, bytes, stop_error = session:trace()
    test.ok(stopped, stop_error)
    test.ok(bytes > 0)
    wait_for_text(session, "ANVIL_TRACE_SECOND")
    session:close()

    local file = test.not_nil(io.open(trace_path, "rb"))
    local raw = file:read("*a")
    file:close()
    os.remove(trace_path)
    test.ok(raw:find("ANVIL_TRACE_FIRST", 1, true), raw)
    test.not_ok(raw:find("ANVIL_TRACE_SECOND", 1, true), raw)
  end)

  test.it("reports the child exit code", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 24, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = 'cmd.exe /d /s /c "exit 23"',
    })
    test.ok(session, start_error)

    local status = { kind = "running" }
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline and status.kind ~= "exited" do
      local _
      _, status = session:update()
      if status.kind ~= "exited" then coroutine.yield(0.01) end
    end
    local _, final_status = session:update()
    test.equal(final_status.kind, "exited")
    test.equal(final_status.exit_code, 23)
    test.ok(session:snapshot())
    session:close()
    test.equal(status.kind, "exited")
    test.equal(status.exit_code, 23)
  end)

  test.it("drains final output before it reports process exit", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$chunk='x'*4096; 1..512 | ForEach-Object { [Console]::Write($chunk) }; [Console]::Write('ANVIL_FINAL_OUTPUT_TAIL')"]],
    })
    test.ok(session, start_error)

    local saw_running, saw_draining = false, false
    local draining_write_reason
    local status, snapshot
    local deadline = system.get_time() + 30
    while system.get_time() < deadline do
      local changed
      changed, status = session:update()
      test.type(changed, "boolean")
      test.type(status, "table")
      saw_running = saw_running or status.kind == "running"
      if status.kind == "draining" then
        saw_draining = true
        local ok
        ok, draining_write_reason = session:write("ignored")
        test.not_ok(ok)
        test.not_ok(session:resize(40, 4, 8, 16))
      end
      snapshot = session:snapshot(snapshot)
      if status.kind == "exited" then break end
      coroutine.yield(0.002)
    end

    local text = snapshot_text(snapshot or {})
    session:close()
    test.ok(saw_running)
    test.ok(saw_draining)
    test.equal(draining_write_reason, "draining")
    test.equal(status.kind, "exited")
    test.ok(text:find("ANVIL_FINAL_OUTPUT_TAIL", 1, true), text)
  end)

  test.it("reports exit code 259 instead of treating it as active", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 24, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = 'powershell.exe -NoLogo -NoProfile -Command "exit 259"',
    })
    test.ok(session, start_error)
    local status = { kind = "running" }
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline and status.kind ~= "exited" do
      local _
      _, status = session:update()
      if status.kind ~= "exited" then coroutine.yield(0.01) end
    end
    session:close()
    test.equal(status.kind, "exited")
    test.equal(status.exit_code, 259)
  end)

  test.it("sends text and encoded keys to the default PowerShell", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80,
      rows = 24,
      cell_width = 8,
      cell_height = 16,
      cwd = system.getcwd(),
    })
    test.ok(session, start_error)
    wait_for_running(session)
    test.ok(session:paste("Write-Output ANVIL_TERMINAL_INPUT", false))
    test.ok(session:key("return", {}))

    local deadline = system.get_time() + TIMEOUT
    local text = ""
    while system.get_time() < deadline and not text:find("ANVIL_TERMINAL_INPUT", 1, true) do
      session:update()
      text = snapshot_text(session:snapshot())
      if not text:find("ANVIL_TERMINAL_INPUT", 1, true) then coroutine.yield(0.01) end
    end
    session:close()

    test.ok(text:find("ANVIL_TERMINAL_INPUT", 1, true), text)
  end)

  test.it("encodes text keys with the text they receive", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local session = start_key_reader(nil, 0x29)
    local num_lock, caps_lock = 0x1000, 0x2000
    for _, key in ipairs({
      { "o", num_lock, 18, "o", 0 },
      { "o", caps_lock, 18, "O", caps_lock },
      { "semicolon", 0, 51, "m", 0 }, -- French layout text, not the US key name
      { "8", 0x0001, 37, "(", 0x0001 },
      { "9", 0x0002 + caps_lock, 38, ")", 0x0002 },
    }) do
      test.ok(session:key(key[1], { raw = key[2] }, "press", {
        scancode = key[3],
        text = key[4],
        unshifted_codepoint = string.byte(key[1]),
        consumed_modifiers = key[5],
      }), "the terminal should encode " .. key[4])
    end
    local text = wait_for_text(session, "ANVIL_KEYS=")
    session:close()
    test.ok(text:find("ANVIL_KEYS=6F-4F-6D-28-29", 1, true), text)
  end)

  test.it("reports Shift text keys with their text through the Kitty keyboard protocol", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local session = start_key_reader(31, 0x75)
    test.ok(session:key("8", { raw = 0x0001 }, "press", {
      scancode = 37,
      text = "(",
      unshifted_codepoint = string.byte("8"),
      consumed_modifiers = 0x0001,
    }))
    local text = wait_for_text(session, "ANVIL_KEYS=")
    session:close()
    -- CSI 56:40;2;40u is key 8 with shifted key (, Shift, and the text (.
    test.ok(text:find("ANVIL_KEYS=1B-5B-35-36-3A-34-30-3B-32-3B-34-30-75", 1, true), text)
  end)

  test.it("reports the shifted layout key with Alt through the Kitty keyboard protocol", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local session = start_key_reader(31, 0x75)
    test.ok(session:key("/", { shift = true, alt = true }, "press", {
      scancode = 36,
      text = "/",
      unshifted_codepoint = string.byte("7"),
      consumed_modifiers = 1,
    }))
    local text = wait_for_text(session, "ANVIL_KEYS=")
    session:close()
    -- CSI 55:47;4u is key 7 with shifted key /, Shift and Alt.
    test.ok(text:find("ANVIL_KEYS=1B-5B-35-35-3A-34-37-3B-34-75", 1, true), text)
  end)

  -- Polls until a scan of the current content ends.
  local function find_all(session, query, case_sensitive)
    local deadline = system.get_time() + TIMEOUT
    repeat
      session:update()
      local matches, stale, shift = session:find(query, case_sensitive)
      if matches and not stale then return matches, shift end
      coroutine.yield(0.005)
    until system.get_time() >= deadline
    test.fail("Terminal find did not finish")
  end

  local function match_cells(matches)
    local cells = {}
    for index, match in ipairs(matches) do cells[index] = { match.col1, match.col2 } end
    return cells
  end

  test.it("finds each match in live terminal output", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); Write-Output ('Needle needle '+[char]0x754c+'needle'); Start-Sleep -Milliseconds 1500; Write-Output 'needle later'; Start-Sleep -Seconds 30"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "needle")
    test.ok(text:find("Needle needle", 1, true), text)

    local matches, shift = find_all(session, "needle", false)
    -- The wide character takes two cells.
    test.same({ { 0, 6 }, { 7, 13 }, { 16, 22 } }, match_cells(matches))
    test.same({ { 7, 13 }, { 16, 22 } }, match_cells((find_all(session, "needle", true))))

    test.ok(session:scroll("row", matches[1].row - shift))
    test.ok(session:row_text(0).text:find("^Needle needle"))

    text = wait_for_text(session, "needle later")
    test.ok(text:find("needle later", 1, true), text)
    matches = find_all(session, "needle", false)
    session:close()
    test.equal(#matches, 4)
    test.same({ 0, 6 }, { matches[4].col1, matches[4].col2 })
    test.ok(matches[4].row > matches[1].row)
  end)

  test.it("captures complete scrollback without changing the terminal selection", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 4, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); 1..12 | ForEach-Object { Write-Output ('ANVIL_CAPTURE_ROW_'+$_) }; [Console]::Write('ANVIL_CURSOR_'+[char]0x754c); Start-Sleep -Seconds 1"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_CURSOR_界")
    test.ok(text:find("ANVIL_CURSOR_界", 1, true), text)
    local cursor_capture, cursor_capture_error = session:text_capture()
    test.ok(cursor_capture, cursor_capture_error)
    test.ok(cursor_capture.text:find("ANVIL_CURSOR_界", 1, true), cursor_capture.text)
    test.equal(cursor_capture.cursor_col, 17)

    test.ok(session:scroll("top"))
    test.ok(session:select(0, 1, 8, 1, false))
    local selected_before = session:selected_text()

    local capture, capture_error = session:text_capture()

    local selected_after = session:selected_text()
    session:close()
    test.ok(capture, capture_error)
    test.ok(capture.text:find("ANVIL_CAPTURE_ROW_1", 1, true), capture.text)
    test.ok(capture.text:find("ANVIL_CAPTURE_ROW_12", 1, true), capture.text)
    test.ok(capture.text:find("ANVIL_CURSOR_界", 1, true), capture.text)
    test.equal(selected_after, selected_before)
    test.equal(capture.cursor_line, 1)
    test.equal(capture.cursor_col, 1)
    test.equal(capture.viewport_line, 1)
  end)

  test.it("captures terminal text colors and font styles", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 4, cell_width = 8, cell_height = 16,
      foreground = 0x112233,
      background = 0x010203,
      palette = {
        0x000000, 0xa1b2c3, 0x020202, 0x030303,
        0x040404, 0x050505, 0x060606, 0x070707,
        0x080808, 0x090909, 0x0a0a0a, 0x0b0b0b,
        0x0c0c0c, 0x0d0d0d, 0x0e0e0e, 0x0f0f0f,
      },
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; [Console]::Write($e+'[1;31mANVIL_CAPTURE_COLOR'+$e+'[0m')"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_CAPTURE_COLOR")
    test.ok(text:find("ANVIL_CAPTURE_COLOR", 1, true), text)

    local capture, capture_error = session:text_capture()
    session:close()

    test.ok(capture, capture_error)
    test.equal(capture.foreground, 0x112233)
    test.equal(capture.background, 0x010203)
    local colored
    for _, line_styles in pairs(capture.styles or {}) do
      for _, span in ipairs(line_styles) do
        if span.fg == 0xa1b2c3 and span.bold then colored = span end
      end
    end
    test.ok(colored, "Captured terminal color and bold style were missing")
  end)

  test.it("captures OSC 8 links with their text columns", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 4, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); $e=[char]27; $s=$e+'\'; [Console]::Write('ANVIL_LINK '+[char]0x754c+' '+$e+']8;;https://example.test/a'+$s+'label'+$e+']8;;'+$s+' tail'); Start-Sleep -Seconds 1"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "label tail")
    test.ok(text:find("label tail", 1, true), text)

    local capture, capture_error = session:text_capture()
    session:close()

    test.ok(capture, capture_error)
    local found
    for line, links in pairs(capture.links or {}) do
      for _, link in ipairs(links) do found = { line = line, link = link } end
    end
    test.ok(found, "Captured terminal link was missing")
    local line = capture.text:match("[^\n]*ANVIL_LINK[^\n]*")
    test.equal(line:sub(found.link.col1, found.link.col2 - 1), "label")
    test.equal(found.link.uri, "https://example.test/a")
  end)

  test.it("retains output within a configured larger scrollback limit", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 4, cell_width = 8, cell_height = 16,
      scrollback_lines = 10000,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$lines=1..1500 | ForEach-Object { 'ANVIL_SCROLLBACK_ROW_'+$_ }; [Console]::Write(($lines -join [Environment]::NewLine)+[Environment]::NewLine+'ANVIL_SCROLLBACK_DONE'); Start-Sleep -Seconds 1"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_SCROLLBACK_DONE")
    test.ok(text:find("ANVIL_SCROLLBACK_DONE", 1, true), text)

    local capture, capture_error = session:text_capture()
    session:close()

    test.ok(capture, capture_error)
    test.ok(capture.text:find("ANVIL_SCROLLBACK_ROW_1\n", 1, true), capture.text)
    test.ok(capture.text:find("ANVIL_SCROLLBACK_ROW_1500", 1, true), capture.text)
  end)

  test.it("reports bounded terminal bell and clipboard effects", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; $b=[char]7; [Console]::Write($b); [Console]::Write($e + ']52;c;dGVzdA==' + $b)"]],
    })
    test.ok(session, start_error)
    local events = {}
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline and #events < 2 do
      session:update()
      local snapshot = session:snapshot()
      for _, event in ipairs(snapshot.events or {}) do events[#events + 1] = event end
      if #events < 2 then coroutine.yield(0.01) end
    end
    session:close()
    test.equal(events[1].type, "bell")
    test.equal(events[1].count, 1)
    test.equal(events[2].type, "clipboard")
    test.equal(events[2].text, "test")
  end)

  test.it("coalesces terminal desktop notifications without losing their count", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; $b=[char]7; [Console]::Write($e+']9;first'+$b+$e+']9;second'+$b)"]],
    })
    test.ok(session, start_error)
    local notification
    local deadline = system.get_time() + TIMEOUT
    while system.get_time() < deadline and not notification do
      session:update()
      for _, event in ipairs(session:snapshot().events or {}) do
        if event.type == "notification" then notification = event end
      end
      if not notification then coroutine.yield(0.01) end
    end
    session:close()
    test.ok(notification)
    test.equal(notification.count, 2)
    test.equal(notification.body, "second")
  end)

  test.it("drains multi-megabyte output without losing the tail", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 100, rows = 12, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$chunk='x'*4096; $b=[char]7; 1..1280 | ForEach-Object { [Console]::Write($chunk+$b) }; [Console]::WriteLine('ANVIL_STRESS_TAIL')"]],
    })
    test.ok(session, start_error)
    coroutine.yield(0.2)
    local text, snapshot, bell_count = "", nil, 0
    local deadline = system.get_time() + 45
    while system.get_time() < deadline and
        (not text:find("ANVIL_STRESS_TAIL", 1, true) or bell_count < 1280) do
      session:update()
      snapshot = session:snapshot(snapshot)
      text = snapshot_text(snapshot)
      for _, event in ipairs(snapshot.events or {}) do
        if event.type == "bell" then bell_count = bell_count + (event.count or 1) end
      end
      coroutine.yield(0.001)
    end
    session:close()
    test.ok(text:find("ANVIL_STRESS_TAIL", 1, true),
      "expected the terminal tail after more than 4 MiB of output")
    test.equal(bell_count, 1280)
  end)

  test.it("handles alternate-screen TUI output", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$e=[char]27; [Console]::WriteLine('ANVIL_PRIMARY_SCREEN'); [Console]::Write($e+'[?1049h'+$e+'[2J'+$e+'[3;7H'+$e+'[1;34mANVIL_TUI_SCREEN'+$e+'[0m'); Start-Sleep -Milliseconds 300; [Console]::Write($e+'[?1049l'); [Console]::WriteLine('ANVIL_TUI_EXIT')"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_TUI_SCREEN")
    test.ok(text:find("ANVIL_TUI_SCREEN", 1, true), text)
    text = wait_for_text(session, "ANVIL_TUI_EXIT")
    session:close()
    test.ok(text:find("ANVIL_TUI_EXIT", 1, true), text)
    test.ok(text:find("ANVIL_PRIMARY_SCREEN", 1, true), text)
    test.equal(text:find("ANVIL_TUI_SCREEN", 1, true), nil)
  end)

  test.it("answers an interactive shell prompt", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "$answer=Read-Host 'ANVIL_INTERACTIVE_PROMPT'; Write-Output ('ANVIL_INTERACTIVE_REPLY='+$answer)"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_INTERACTIVE_PROMPT")
    test.ok(text:find("ANVIL_INTERACTIVE_PROMPT", 1, true), text)
    test.ok(session:write("terminal reply\r"))
    text = wait_for_text(session, "ANVIL_INTERACTIVE_REPLY=terminal reply")
    session:close()
    test.ok(text:find("ANVIL_INTERACTIVE_REPLY=terminal reply", 1, true), text)
  end)

  test.it("recovers after one input queue rejection and reports counters", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "Start-Sleep -Seconds 5"]],
    })
    test.ok(session, start_error)
    wait_for_running(session)
    local ok, reason = session:write(string.rep("x", 4 * 1024 * 1024 + 1))
    test.not_ok(ok)
    test.equal(reason, "queue_full")
    test.ok(session:write("small input"))
    local stats = session:stats()
    session:close()
    test.equal(stats.rejected_writes, 1)
    test.ok(stats.input_bytes_queued >= #"small input")
    test.ok(stats.write_queue_high_water >= #"small input")
  end)

  test.it("sets the fixed Anvil terminal environment identity", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 100, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::Write($env:TERM_PROGRAM+'|'+$env:TERM_PROGRAM_VERSION+'|'+$env:TERM+'|'+$env:COLORTERM)"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "anvil|")
    session:close()
    test.ok(text:find("anvil|", 1, true), text)
    test.ok(text:find("|xterm-256color|truecolor", 1, true), text)
  end)

  test.it("lets Pi send hyperlinks and clipboard copies", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 100, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "[Console]::Write('hyperlinks=' + $env:PI_HYPERLINKS + '|osc52=' + $env:PI_CLIPBOARD_OSC52 + '|end')"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "|end")
    session:close()
    test.ok(text:find("hyperlinks=1|", 1, true), text)
    test.ok(text:find("osc52=1|", 1, true), text)
  end)

  test.it("repeatedly starts and closes native sessions", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    for index = 1, 8 do
      local marker = "ANVIL_CYCLE_" .. index
      local session, start_error = terminal_native.new({
        cols = 40, rows = 4, cell_width = 8, cell_height = 16,
        cwd = system.getcwd(),
        shell = string.format('cmd.exe /d /s /c "echo %s"', marker),
      })
      test.ok(session, start_error)
      local text = wait_for_text(session, marker)
      session:close()
      test.ok(text:find(marker, 1, true), text)
    end
  end)

  test.it("keeps every native method safe after close", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 20, rows = 4, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[powershell.exe -NoLogo -NoProfile -Command "Start-Sleep -Seconds 5"]],
    })
    test.ok(session, start_error)
    session:close()
    session:close()

    local calls = {
      function() return session:update() end,
      function() return session:write("x") end,
      function() return session:paste("x", true) end,
      function() return session:resize(20, 4, 8, 16) end,
      function() return session:clear() end,
      function() return session:key("return", {}) end,
      function() return session:scroll("bottom") end,
      function() return session:selection_gesture("press", 0, 0, 0, 0, 1, false) end,
      function() return session:select(0, 0, 1, 1, false) end,
      function() return session:clear_selection() end,
      function() return session:reset_selection_gesture() end,
      function() return session:selected_text() end,
      function() return session:text_capture() end,
      function() return session:find("x", false) end,
      function() return session:row_text(0) end,
      function() return session:mouse("press", "left", 0, 0, {}) end,
      function() return session:hyperlink(0, 0) end,
      function() return session:focus(false) end,
      function() return session:set_colors({}) end,
      function() return session:snapshot() end,
    }
    for index, call in ipairs(calls) do
      local ok, result = pcall(call)
      test.ok(ok, string.format("native method %d raised after close", index))
      test.ok(result == false or result == nil,
        string.format("native method %d succeeded after close", index))
    end
  end)

  test.it("kills an active process tree when its session closes", function()
    test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
    local terminal_native = require "terminal_native"
    local marker = system.getcwd() .. "/terminal-active-close-marker"
    os.remove(marker)
    local quoted_marker = marker:gsub("'", "''")
    local shell = string.format(
      [[powershell.exe -NoLogo -NoProfile -Command "$path='%s'; $job=Start-Job -ScriptBlock { param($p) Start-Sleep -Seconds 2; Set-Content -LiteralPath $p -Value escaped } -ArgumentList $path; Write-Output 'ANVIL_ACTIVE_READY'; Wait-Job $job"]],
      quoted_marker
    )
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(), shell = shell,
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_ACTIVE_READY")
    test.ok(text:find("ANVIL_ACTIVE_READY", 1, true), text)
    session:close()
    coroutine.yield(3)
    test.equal(system.get_file_info(marker), nil)
    os.remove(marker)
  end)

  test.it("runs a command through the default WSL distribution", function()
    test.skip_if(PLATFORM ~= "Windows", "WSL is Windows-specific")
    local probe = process.start({ "wsl.exe", "-e", "sh", "-lc", "exit 0" }, {
      stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD,
      stderr = process.REDIRECT_DISCARD,
    })
    local probe_exit = probe and probe:wait(15, 0.05)
    test.skip_if(probe_exit ~= 0, "No usable default WSL distribution is available")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(),
      shell = [[wsl.exe -e sh -lc "printf ANVIL_WSL_TERMINAL"]],
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "ANVIL_WSL_TERMINAL")
    session:close()
    test.ok(text:find("ANVIL_WSL_TERMINAL", 1, true), text)
  end)

  test.it("runs the Windows OpenSSH client", function()
    test.skip_if(PLATFORM ~= "Windows", "OpenSSH test is Windows-specific")
    local windir = os.getenv("WINDIR") or "C:/Windows"
    local ssh = windir .. "/System32/OpenSSH/ssh.exe"
    test.skip_if(not system.get_file_info(ssh), "Windows OpenSSH is unavailable")
    local terminal_native = require "terminal_native"
    local session, start_error = terminal_native.new({
      cols = 80, rows = 8, cell_width = 8, cell_height = 16,
      cwd = system.getcwd(), shell = string.format('"%s" -V', ssh),
    })
    test.ok(session, start_error)
    local text = wait_for_text(session, "OpenSSH")
    session:close()
    test.ok(text:find("OpenSSH", 1, true), text)
  end)
end)
