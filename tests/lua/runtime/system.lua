local common = require "core.common"
local test = require "core.test"

local temp_root
local original_cwd

test.describe("system", function()
  test.before_each(function(context)
    original_cwd = system.getcwd()
    if not original_cwd then
      original_cwd = USERDIR
      system.chdir(original_cwd)
    end
    temp_root = USERDIR
      .. PATHSEP .. "system-tests-"
      .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000)
    local ok, err = common.mkdirp(temp_root)
    test.ok(ok, err)
    context.original_cwd = original_cwd
    context.temp_root = temp_root
  end)

  test.after_each(function(context)
    if context.original_cwd then
      system.chdir(context.original_cwd)
    end
    if context.temp_root then test.ok(test.remove_tree(context.temp_root)) end
  end)

  test.test("handles filesystem utilities", function(context)
    local absolute = system.absolute_path(context.temp_root)
    test.not_nil(absolute)

    local info = system.get_file_info(absolute)
    test.not_nil(info)
    test.equal(info.type, "dir")

    local nested = absolute .. PATHSEP .. "nested"
    local created, err = system.mkdir(nested)
    test.ok(created, err)

    local file = io.open(nested .. PATHSEP .. "sample.txt", "wb")
    test.not_nil(file)
    file:write("hello")
    file:close()

    local entries, list_err = system.list_dir(nested)
    test.not_nil(entries, list_err)
    test.contains(entries, "sample.txt")

    local root_entries, info_err = system.list_dir_info(absolute)
    test.not_nil(root_entries, info_err)
    local nested_info
    for _, entry in ipairs(root_entries) do
      if entry.name == "nested" then nested_info = entry break end
    end
    test.not_nil(nested_info)
    test.equal(nested_info.type, "dir")

    local file_entries, file_entries_err = system.list_dir_info(
      nested, 10, nil, nil, true
    )
    test.not_nil(file_entries, file_entries_err)
    test.equal(#file_entries, 1)
    test.equal(file_entries[1].name, "sample.txt")
    test.equal(file_entries[1].type, "file")
    test.equal(file_entries[1].size, 5)
    test.type(file_entries[1].modified, "number")
    test.type(file_entries[1].symlink, "boolean")

    local limited_entries, limit_err = system.list_dir_info(absolute, 1)
    test.not_nil(limited_entries, limit_err)
    test.equal(#limited_entries, 1)

    local directories, directories_err = system.list_dir_info(absolute, 10, "dir")
    test.not_nil(directories, directories_err)
    test.equal(#directories, 1)
    test.equal(directories[1].name, "nested")
    test.equal(directories[1].type, "dir")

    local prefixed, prefixed_err = system.list_dir_info(
      absolute, 10, nil, "NEST"
    )
    test.not_nil(prefixed, prefixed_err)
    test.equal(#prefixed, 1)
    test.equal(prefixed[1].name, "nested")

    local removed, remove_err = os.remove(nested .. PATHSEP .. "sample.txt")
    test.ok(removed, remove_err)

    system.chdir(nested)
    test.equal(system.getcwd():gsub("[/\\]+$", ""), nested:gsub("[/\\]+$", ""))
    system.chdir(context.original_cwd)
    test.equal(system.getcwd():gsub("[/\\]+$", ""),
      context.original_cwd:gsub("[/\\]+$", ""))

    if PLATFORM == "Linux" then
      test.type(system.get_fs_type(nested), "string")
    end
  end)

  test.it("distinguishes a missing file from a failed path check", function(context)
    local missing = context.temp_root .. PATHSEP .. "missing.txt"
    local info, err, code = system.get_file_info(missing)
    test.is_nil(info)
    test.type(err, "string")
    test.equal(code, "not_found")
    local file_ops = require "core.file_ops"
    info, err = file_ops.info(missing)
    test.is_nil(info)
    test.is_nil(err)
    if PLATFORM == "Windows" then
      info, err = file_ops.info(context.temp_root .. PATHSEP .. "invalid|name")
      test.is_nil(info)
      test.type(err, "string")
    end
  end)

  test.it("validates a Recycle Bin batch before changing files", function(context)
    test.skip_if(PLATFORM ~= "Windows", "The Recycle Bin is Windows-only")
    test.ok(system.trash_files({}))
    local keep = context.temp_root .. PATHSEP .. "keep.txt"
    local file = assert(io.open(keep, "wb")); file:write("keep"); file:close()
    for _, invalid in ipairs { "relative.txt", "", context.temp_root .. PATHSEP .. "*",
      context.temp_root .. PATHSEP .. "bad\255", context.temp_root .. PATHSEP .. string.rep("x", 40000) } do
      local ok, err = system.trash_files { keep, invalid }
      test.not_ok(ok, "Invalid batch must fail")
      test.type(err, "string")
      test.not_nil(system.get_file_info(keep), "Validation must precede deletion")
    end
    test.not_ok(pcall(system.trash_files, { keep .. "\0.txt" }))
    test.ok(system.trash_files { context.temp_root .. PATHSEP .. "missing.txt" })
  end)

  test.test("provides process, time and environment helpers", function()
    local pid = system.get_process_id()
    test.ok(pid > 0)

    local start_time = system.get_time()
    system.sleep(0.01)
    local end_time = system.get_time()
    test.ok(end_time >= start_time)

    local key = "ANVIL_SYSTEM_TEST_ENV_" .. pid
    test.ok(system.setenv(key, "ok"))
    test.equal(os.getenv(key), "ok")

    local current_scale, refresh_rate, width, height, default_scale =
      system.get_display_info()
    test.ok(current_scale > 0)
    test.ok(refresh_rate >= 0)
    test.ok(width > 0)
    test.ok(height > 0)
    test.ok(default_scale > 0)

    local sandbox = system.get_sandbox()
    test.ok(sandbox == "none"
      or sandbox == "unknown"
      or sandbox == "flatpak"
      or sandbox == "snap"
      or sandbox == "macos")
  end)

  test.test("exposes bounded binary clipboard MIME lookup", function()
    test.type(system.get_clipboard_data, "function")
    test.equal(system.get_clipboard_data("application/x-anvil-missing-clipboard-test"), nil)
  end)

  test.test("reads only a short clipboard text for workers", function()
    test.skip_if(PLATFORM ~= "Windows", "Windows only")
    local text = system.read_clipboard_text(0)
    test.ok(text == nil or text == "")
    test.error(function() system.read_clipboard_text(-1) end)
  end)

  test.test("supports basic window helpers on a temporary window", function()
    local window = renwindow.create("system-test-window", 96, 72)
    test.not_nil(window)

    test.no_error(function() system.set_cursor("arrow") end)
    test.type(system.has_pending_events(), "boolean")
    test.type(system.wait_event(0), "boolean")

    local window_id = system.get_window_id(window)
    test.type(window_id, "number")
    test.ok(window_id > 0)
    test.equal(system.get_last_event_window_id(), nil)

    local width, height, x, y = system.get_window_size(window)
    test.ok(width > 0)
    test.ok(height > 0)
    test.type(x, "number")
    test.type(y, "number")

    test.no_error(function() system.set_window_title(window, "system-test-window-2") end)
    test.no_error(function() system.set_window_mode(window, "normal") end)
    test.equal(system.get_window_mode(window), "normal")
    test.no_error(function() system.set_window_visible(window, false) end)
    test.no_error(function() system.set_window_visible(window, true) end)
    test.no_error(function() system.set_window_bordered(window, true) end)
    test.no_error(function() system.set_window_hit_test(window, 32, 138, 8, 10, 20, 40, 20) end)
    test.no_error(function() system.set_window_hit_test(window) end)
    test.no_error(function() system.text_input(window, false) end)
    test.no_error(function() system.set_text_input_rect(window, 0, 0, 1, 1) end)
    test.no_error(function() system.clear_ime(window) end)
    test.no_error(function() system.raise_window(window) end)

    test.ok(system.get_scale(window) > 0)
    test.type(system.window_has_focus(window), "boolean")
    test.type(system.set_window_opacity(window, 1.0), "boolean")

    system.set_window_size(window, 80, 60, x, y)
    local resized_width, resized_height = renwindow.get_size(window)
    test.ok(resized_width > 0)
    test.ok(resized_height > 0)
  end)
end)
