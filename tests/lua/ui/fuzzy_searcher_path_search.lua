local load_preview = dofile("tests/fixtures/fuzzy_preview.lua")
local core = require "core"
local command = require "core.command"
local common = require "core.common"
local http = require "core.http"
local Project = require "core.project"
local project_paths = require "core.project_paths"
local test = require "core.test"

local fuzzy_searcher = require "plugins.fuzzy_searcher"
local helpers = fuzzy_searcher._test

local function join_path(...)
  return table.concat({...}, PATHSEP)
end

local function mkdirp(path)
  local ok, err = common.mkdirp(path)
  test.ok(ok, err)
end

local function write_file(path, text)
  local fp = assert(io.open(path, "wb"))
  fp:write(text or "test\n")
  fp:close()
end

local function result_for_path(results, path)
  for _, result in ipairs(results or {}) do
    if result.path and common.path_equals(result.path, path) then return result end
  end
end

-- `texts`, when given, collects each drawn text.
local function draw_without_window(draw, texts)
  local renderer = require "renderer"
  local saved = {}
  for name, fn in pairs(renderer) do
    if type(fn) == "function" and (name:match("^draw_") or name:match("^push_")
      or name:match("^pop_") or name == "set_clip_rect")
    then
      saved[name] = fn
      renderer[name] = function() end
    end
  end
  renderer.draw_text = function(font, text, x)
    if texts then texts[#texts + 1] = text end
    return x + font:get_width(text)
  end
  local ok, err = pcall(draw)
  for name, fn in pairs(saved) do renderer[name] = fn end
  return ok, err
end

local function wait_until(predicate, timeout)
  local deadline = system.get_time() + (timeout or 2)
  while not predicate() and system.get_time() < deadline do coroutine.yield(0.02) end
  return predicate()
end

test.describe("Fuzzy Searcher Path Search", function()
  test.before_each(function(context)
    context.http_get = http.get
    context.everything_state = helpers.everything_state()
    context.original_projects = core.projects
    context.original_recent_projects = core.recent_projects
    context.original_project_sidebar = core.project_sidebar
    context.original_open_file = core.open_file
    context.original_pane_request = system.pane_request
    context.original_cwd = system.getcwd()
    context.temp_root = common.normalize_path(USERDIR
      .. PATHSEP .. "fuzzy-path-search-tests-"
      .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000))
    context.project_root = join_path(context.temp_root, "project")
    context.external_root = join_path(context.temp_root, "external")
    mkdirp(join_path(context.project_root, "src"))
    mkdirp(context.external_root)
    core.projects = { Project(context.project_root) }
    core.recent_projects = {}
    system.chdir(context.project_root)
    project_paths.configure_workspace {}
  end)

  test.after_each(function(context)
    if core.fuzzy_searcher_active_view then core.fuzzy_searcher_active_view:close() end
    http.get = context.http_get
    helpers.set_everything_state(context.everything_state)
    project_paths.configure_workspace {}
    project_paths.load_workspace_state(nil)
    core.projects = context.original_projects
    core.recent_projects = context.original_recent_projects
    core.project_sidebar = context.original_project_sidebar
    core.open_file = context.original_open_file
    system.pane_request = context.original_pane_request
    if context.original_cwd then pcall(system.chdir, context.original_cwd) end
    if context.temp_root then test.ok(test.remove_tree(context.temp_root)) end
    if context.home_root then test.ok(test.remove_tree(context.home_root)) end
  end)

  test.it("keeps absolute paths inside the Project in Project File Search", function(context)
    local requests = {}
    http.get = function(_, params) requests[#requests+1] = params end
    helpers.set_everything_state("available")

    fuzzy_searcher.open(join_path(context.project_root, "src"))

    test.equal(#requests, 0)
    test.equal(core.fuzzy_searcher_active_view:is_path_search(), false)
  end)

  test.it("matches Project files behind an explicit current-directory prefix", function(context)
    local file = join_path(context.project_root, "src", "main.lua")
    write_file(file)
    helpers.set_file_cache_for_test({ assert(helpers.file_display_item(file)) })

    fuzzy_searcher.open("./")
    local picker = core.fuzzy_searcher_active_view

    test.ok(wait_until(function()
      for _, result in ipairs(picker.results or {}) do
        if result.file and common.path_equals(helpers.fullpath(result), file) then return true end
      end
    end), "expected ./ to preserve Project file results")
    -- The typed path's row shows after a worker reads it.
    test.ok(wait_until(function()
      return picker.results[1] and common.path_equals(picker.results[1].abs_path, context.project_root)
    end), "expected the Project folder first")
  end)

  test.it("keeps a Project directory prefix and search terms in Project File Search", function(context)
    local requests = {}
    http.get = function(_, params) requests[#requests+1] = params end
    helpers.set_everything_state("available")

    fuzzy_searcher.open(join_path(context.project_root, "src") .. " needle")

    test.equal(#requests, 0)
    test.equal(core.fuzzy_searcher_active_view:is_path_search(), false)

    core.fuzzy_searcher_active_view:close()
    fuzzy_searcher.open(context.project_root .. " needle")

    test.equal(#requests, 0)
    test.equal(core.fuzzy_searcher_active_view:is_path_search(), false)
  end)

  test.it("scopes included ignored files to an existing Project directory", function(context)
    local build = join_path(context.project_root, "build")
    mkdirp(build)
    local requests = {}
    http.get = function(_, params, options)
      requests[#requests+1] = { params = params, options = options }
    end
    helpers.set_everything_state("available")

    fuzzy_searcher.open("build" .. PATHSEP)
    local picker = core.fuzzy_searcher_active_view
    test.ok(picker:toggle_ignored_files())

    test.ok(wait_until(function() return #requests == 1 end),
      "expected a scoped Everything folder request")
    test.equal(#requests, 1)
    test.equal(requests[1].params.search, 'folder: ancestor:"' .. build .. '"')
    local analysis = join_path(build, "analysis")
    requests[1].options.on_done(true, nil, {
      totalResults = 1,
      results = { { type = "folder", path = build, name = "analysis" } },
    })
    test.equal(#requests, 2)
    test.equal(requests[2].params.search, 'file: ancestor:"' .. build .. '"')
    requests[2].options.on_done(true, nil, { totalResults = 0, results = {} })
    test.ok(wait_until(function() return result_for_path(picker.results, analysis) end),
      "expected the ignored Project folder result")
    test.equal(result_for_path(picker.results, analysis).kind, "folder")
    test.equal(picker:is_path_search(), false)
    test.equal(picker:search_modifier_text(), "Ignored files included")
  end)

  test.it("searches ignored Project files by name through Everything", function(context)
    local ignored = join_path(context.project_root, "build", "scratch_inventory.json")
    mkdirp(join_path(context.project_root, "build"))
    write_file(ignored)
    write_file(join_path(context.project_root, ".gitignore"), "build/\n")
    local requests = {}
    http.get = function(_, params, options)
      requests[#requests+1] = { params = params, options = options }
    end
    helpers.set_everything_state("available")

    fuzzy_searcher.open("scratch_inventor")
    local picker = core.fuzzy_searcher_active_view
    test.ok(picker:toggle_ignored_files())

    test.ok(wait_until(function() return #requests == 1 end),
      "expected a scoped Everything folder request")
    test.equal(requests[1].params.search,
      'folder: ancestor:"' .. context.project_root .. '" scratch_inventor')
    requests[1].options.on_done(true, nil, { totalResults = 0, results = {} })
    test.equal(#requests, 2)
    test.equal(requests[2].params.search,
      'file: ancestor:"' .. context.project_root .. '" scratch_inventor')
    requests[2].options.on_done(true, nil, {
      totalResults = 1,
      results = {
        {
          type = "file",
          path = join_path(context.project_root, "build"),
          name = "scratch_inventory.json",
        },
      },
    })

    test.ok(wait_until(function() return result_for_path(picker.results, ignored) end),
      "expected the ignored Project file result")
    test.equal(picker:is_path_search(), false)
    test.equal(picker:search_modifier_text(), "Ignored files included")
  end)

  test.it("starts scoped Path Search for an absolute path outside the Project", function(context)
    local requests = {}
    http.get = function(_, params, options)
      requests[#requests+1] = { params = params, options = options }
    end
    helpers.set_everything_state("available")

    fuzzy_searcher.open(join_path(context.external_root, "needle"))

    test.equal(#requests, 1)
    test.equal(requests[1].params.search,
      'folder: ancestor:"' .. context.external_root .. '" needle')
    requests[1].options.on_done(true, nil, { totalResults = 0, results = {} })
    test.equal(#requests, 2)
    test.equal(requests[2].params.search,
      'file: ancestor:"' .. context.external_root .. '" needle')
    local picker = core.fuzzy_searcher_active_view
    test.equal(picker:is_path_search(), true)
    -- Path Search is not full width: a wide picker shows its preview beside the list.
    picker.size.x = 2000 * SCALE
    test.ok(picker:list_metrics().list_w < picker.size.x)
  end)

  test.it("uses the longest existing directory prefix before search terms", function(context)
    local spaced_root = join_path(context.temp_root, "outside folder")
    mkdirp(spaced_root)
    local requests = {}
    http.get = function(_, params, options)
      requests[#requests+1] = { params = params, options = options }
    end
    helpers.set_everything_state("available")

    fuzzy_searcher.open(spaced_root .. " needle")

    test.equal(#requests, 1)
    test.equal(requests[1].params.search,
      'folder: ancestor:"' .. spaced_root .. '" needle')
    requests[1].options.on_done(true, nil, { totalResults = 0, results = {} })
    test.equal(#requests, 2)
    test.equal(requests[2].params.search,
      'file: ancestor:"' .. spaced_root .. '" needle')
  end)

  test.it("expands a home-relative path before starting Path Search", function(context)
    local home = common.normalize_path(common.home_expand("~"))
    test.not_equal(home, "~")
    local name = "fuzzy-home-path-tests-"
      .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000)
    local home_root = join_path(home, name)
    mkdirp(home_root)
    context.home_root = home_root
    local requests = {}
    http.get = function(_, params, options)
      requests[#requests+1] = { params = params, options = options }
    end
    helpers.set_everything_state("available")

    fuzzy_searcher.open("~/" .. name .. "/needle")

    test.equal(#requests, 1)
    test.equal(requests[1].params.search,
      'folder: ancestor:"' .. home_root .. '" needle')
    requests[1].options.on_done(true, nil, { totalResults = 0, results = {} })
    test.equal(#requests, 2)
    test.equal(requests[2].params.search,
      'file: ancestor:"' .. home_root .. '" needle')
  end)

  test.it("uses bounded direct folder contents when Everything is unavailable", function(context)
    local folder = join_path(context.external_root, "alpha-folder")
    local file = join_path(context.external_root, "alpha-file.txt")
    mkdirp(folder)
    write_file(file)
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open(join_path(context.external_root, "alpha"))
    local picker = core.fuzzy_searcher_active_view
    -- The typed path's row shows after a worker reads it.
    test.ok(wait_until(function() return picker.results[1].kind == "create_path" end),
      "expected the Create Path Result first")
    local folder_result = result_for_path(picker.results, folder)
    local file_result = result_for_path(picker.results, file)

    test.not_nil(folder_result)
    test.equal(folder_result.is_folder, true)
    test.equal(folder_result.project, folder)
    test.not_nil(file_result)
    test.equal(file_result.is_folder, false)
    test.equal(file_result.file, file)
    test.equal(picker.results[2].label, "Folders")
    for index, result in ipairs(picker.results) do
      if result == file_result then picker.selected = index break end
    end
    local preview = test.not_nil(load_preview(picker))
    test.ok(common.path_equals(preview.buffer.abs_filename, file))
    -- The test runner has no window, so draw calls do nothing here.
    local saved = {}
    for name, fn in pairs(renderer) do
      if type(fn) == "function" and (name:match("^draw_") or name:match("^push_")
        or name:match("^pop_") or name == "set_clip_rect") then
        saved[name] = fn
        renderer[name] = name == "draw_text" and function(font, text, x) return x + font:get_width(text) end
          or function() end
      end
    end
    local drawn, draw_error = pcall(function() picker:draw() end)
    for name, fn in pairs(saved) do renderer[name] = fn end
    test.ok(drawn, draw_error)
  end)

  test.it("fuzzy matches direct folder contents when Everything is unavailable", function(context)
    local folder = join_path(context.external_root, ".agents")
    local file = join_path(context.external_root, ".agents.txt")
    mkdirp(folder)
    write_file(file)
    helpers.set_everything_state("unavailable")

    for _, separator in ipairs({ "", " " }) do
      fuzzy_searcher.open("@" .. context.external_root .. PATHSEP .. separator .. "agents")
      local picker = test.not_nil(core.fuzzy_searcher_active_view)

      test.not_nil(result_for_path(picker.results, folder))
      test.not_nil(result_for_path(picker.results, file))
      picker:close()
    end
  end)

  test.it("asks how to open a Path Search folder", function(context)
    local folder = join_path(context.external_root, "alpha-folder")
    mkdirp(folder)
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("@" .. join_path(context.external_root, "alpha"))
    local picker = core.fuzzy_searcher_active_view
    -- The rows move when the typed path's row arrives. A user picks from the final rows.
    test.ok(wait_until(function() return not picker.direct_path_pending end), "the typed path was not read")
    local index
    for candidate_index, result in ipairs(picker.results) do
      if result.path and common.path_equals(result.path, folder) then
        index = candidate_index
        break
      end
    end
    picker.selected = test.not_nil(index)
    picker:confirm(false)

    test.equal(core.nag_view:get_title(), "Open Folder")
    for option_index, option in ipairs(core.nag_view.options) do
      if option.action == "cancel" then
        core.nag_view:change_hovered(option_index)
        break
      end
    end
    test.ok(command.perform("core:select_dialog_entry"))
    test.equal(core.fuzzy_searcher_active_view, picker)
  end)

  test.it("puts an exact hidden Project path before indexed results", function(context)
    local hidden_dir = join_path(context.project_root, ".hidden")
    local hidden_file = join_path(hidden_dir, "exact.txt")
    mkdirp(hidden_dir)
    write_file(hidden_file)
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open(".hidden/exact.txt")
    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function() return picker.results[1] ~= nil end), "expected an exact path result")
    local result = picker.results[1]

    test.equal(result.exact_path, true)
    test.ok(common.path_equals(result.abs_path, hidden_file))
  end)

  test.it("opens compiler file links at their line and column", function(context)
    local file = join_path(context.project_root, "src", "main.lua")
    write_file(file)
    helpers.set_everything_state("unavailable")
    local opened_path, opened_options
    core.open_file = function(path, options)
      opened_path, opened_options = path, options
      return { buffer = { set_selection = function() end } }
    end

    for _, suffix in ipairs({ ":4801,5", ":6:1", ":1:10" }) do
      fuzzy_searcher.open("src/main.lua" .. suffix)
      local picker = test.not_nil(core.fuzzy_searcher_active_view)
      test.ok(wait_until(function() return picker.results[1] ~= nil end), "expected a file link result")
      picker:confirm()

      local line, col = suffix:match(":(%d+)[,:](%d+)")
      test.ok(common.path_equals(opened_path, file))
      test.equal(opened_options.line, tonumber(line))
      test.equal(opened_options.col, tonumber(col))
    end
  end)

  test.it("creates and opens an explicit missing relative file path", function(context)
    local path = join_path(context.project_root, "new", "deep", "created.txt")
    local opened_path, opened_options
    core.open_file = function(file, options)
      opened_path, opened_options = file, options
      return { buffer = { set_selection = function() end } }
    end
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("./new/deep/created.txt")
    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function() return picker.results[1] ~= nil end), "expected a Create Path Result")
    test.equal(picker.results[1].kind, "create_path")
    -- Headless tests have no window, so drawing goes to stubbed primitives.
    local drawn, draw_error = draw_without_window(function() picker:draw() end)
    test.ok(drawn, draw_error)
    picker:confirm()
    test.ok(core.nag_view.visible, "Enter must ask before it creates the file")
    command.perform("core:select_dialog_no")
    test.is_nil(system.get_file_info(common.dirname(path)), "a cancelled creation must not change the disk")
    test.equal(core.fuzzy_searcher_active_view, picker, "a cancelled creation returns to the query")
    test.equal(core.active_view, picker.input.textview)

    picker:confirm()
    command.perform("core:select_dialog_yes")

    local info = system.get_file_info(path)
    test.not_nil(info)
    test.equal(info.type, "file")
    test.ok(common.path_equals(opened_path, path))
    test.equal(opened_options.placement, "current")
  end)

  test.it("creates an explicit folder path and refreshes it as exact", function(context)
    local path = join_path(context.project_root, "new", "folder")
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("./new/folder/")
    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function() return picker.results[1] ~= nil end), "expected a Create Path Result")
    test.equal(picker.results[1].kind, "create_path")
    picker:confirm()
    command.perform("core:select_dialog_yes")

    local info = system.get_file_info(path)
    test.not_nil(info)
    test.equal(info.type, "dir")
    test.equal(core.fuzzy_searcher_active_view, picker)
    test.ok(wait_until(function()
      return picker.results[1] and picker.results[1].exact_path
    end), "expected the created folder as an exact path")
    test.equal(picker.results[1].exact_path, true)
    test.ok(common.path_equals(picker.results[1].abs_path, path))
  end)

  test.it("offers to create a missing bare file name when no files match", function(context)
    helpers.set_everything_state("unavailable")
    helpers.set_file_cache_for_test({})

    fuzzy_searcher.open("missing.txt")

    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function()
      return picker.results[1] and picker.results[1].kind == "create_path"
    end), "expected a Create Path Result")
    local result = picker.results[1]
    test.equal(result.kind, "create_path")
    test.equal(result.create_type, "file")
    test.ok(common.path_equals(result.abs_path,
      join_path(context.project_root, "missing.txt")))
  end)

  test.it("offers bare file creation before a fuzzy file match, but selects the match", function(context)
    local file = join_path(context.project_root, "notes", "missing.txt")
    mkdirp(common.dirname(file))
    write_file(file)
    helpers.set_file_cache_for_test({ assert(helpers.file_display_item(file)) })
    -- A path that was read recently shows its row with the first rows.
    test.ok(wait_until(function()
      local result = helpers.path_search.direct_result("missing.txt")
      return result and result.kind == "create_path"
    end), "the typed path was not read")

    fuzzy_searcher.open("missing.txt")
    local picker = core.fuzzy_searcher_active_view

    test.ok(wait_until(function()
      for _, result in ipairs(picker.results) do
        if result.file and common.path_equals(helpers.fullpath(result), file) then
          return true
        end
      end
    end), "expected the matching file result")
    test.ok(wait_until(function() return picker.results[1].kind == "create_path" end),
      "expected the Create Path Result first")
    test.ok(common.path_equals(picker.results[1].abs_path,
      join_path(context.project_root, "missing.txt")))
    test.ok(common.path_equals(helpers.fullpath(picker:selected_result()), file),
      "the Create Path Result must not be the default selection")

    -- The user selects it explicitly, and a refresh keeps it.
    picker:select_delta(-1)
    test.equal(picker:selected_result().kind, "create_path")
    picker.force_refresh, picker.dirty = true, true
    picker:refresh(picker.input:get_text())
    test.ok(wait_until(function() return not picker:search_running() end), tostring(picker.status))
    test.equal(picker:selected_result().kind, "create_path")
  end)

  test.it("keeps the Create Path Result in place while the user types", function(context)
    local items = {}
    mkdirp(join_path(context.project_root, "notes"))
    for _, name in ipairs { "missing.txt", "missing-two.txt", "mist.txt" } do
      local file = join_path(context.project_root, "notes", name)
      write_file(file)
      items[#items + 1] = assert(helpers.file_display_item(file))
    end
    helpers.set_file_cache_for_test(items)
    fuzzy_searcher.open("mis")
    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function()
      return picker.results[1] and picker.results[1].kind == "create_path" and not picker:search_running()
    end), tostring(picker.status))

    -- Each new name is a new path, which a worker reads. The rows must not move while it reads.
    for _, char in ipairs { "s", "i", "n", "g" } do
      picker:on_text_input(char)
      local text = picker.input:get_text()
      for frame = 1, 10 do
        local first, selected = picker.results[1], picker:selected_result()
        test.equal(first and first.kind, "create_path", string.format("%q, frame %d: the first row", text, frame))
        test.not_equal(selected and selected.kind, "create_path",
          string.format("%q, frame %d: the selected row", text, frame))
        coroutine.yield(0)
      end
      test.ok(common.path_equals(picker.results[1].abs_path, join_path(context.project_root, text)))
    end
  end)

  test.it("keeps a file's size and edited time while the user types", function(context)
    local file = join_path(context.project_root, "notes", "sized.txt")
    mkdirp(common.dirname(file))
    write_file(file, string.rep("x", 2048))
    helpers.set_file_cache_for_test({ assert(helpers.file_display_item(file)) })
    local function size_text(picker)
      for _, result in ipairs(picker.results) do
        if result.file and common.path_equals(helpers.fullpath(result), file) then
          for _, part in ipairs(helpers.file_metadata_parts(result)) do
            if part.id == "size" then return part.text end
          end
        end
      end
    end

    fuzzy_searcher.open("size")
    local picker = core.fuzzy_searcher_active_view
    test.ok(wait_until(function() return (size_text(picker) or "") ~= "" end), "the size did not show")
    -- A new query makes new rows. The same file keeps its labels in each frame.
    picker:on_text_input("d")
    for frame = 1, 10 do
      local text = size_text(picker)
      test.ok(text == nil or text ~= "", string.format("frame %d: the size went away", frame))
      coroutine.yield(0)
    end
    test.not_nil(size_text(picker), "the file did not match the new query")
  end)

  test.it("uses an existing exact bare file instead of offering creation", function(context)
    local file = join_path(context.project_root, "existing.txt")
    write_file(file)
    helpers.set_file_cache_for_test({ assert(helpers.file_display_item(file)) })

    fuzzy_searcher.open("existing.txt")
    local picker = core.fuzzy_searcher_active_view

    test.ok(wait_until(function()
      return picker.results[1] and picker.results[1].exact_path
    end), "expected the exact file result")
    test.not_equal(picker.results[1].kind, "create_path")
    test.ok(common.path_equals(picker.results[1].abs_path, file))
  end)

  test.it("reads a typed path on a worker and offers creation only after the read", function(context)
    local blocking_calls = require "core.blocking_calls"
    local existing = join_path(context.project_root, "typed", "existing.txt")
    mkdirp(common.dirname(existing))
    write_file(existing)
    helpers.set_everything_state("unavailable")

    blocking_calls.start()
    local direct = helpers.path_search.direct_result(existing)
    local missing = helpers.path_search.direct_result(join_path(context.project_root, "typed", "missing.txt"))
    local calls = {}
    for _, caller in ipairs(blocking_calls.callers()) do
      calls[#calls + 1] = caller.name .. " at " .. caller.stack
    end
    blocking_calls.stop()
    -- A busy disk or a virus scan must not stop typing.
    test.same(calls, {}, "the typed path was read on the UI thread:\n" .. table.concat(calls, "\n"))
    test.is_nil(direct, "an unread path must not show as existing")
    test.is_nil(missing, "an unread path must not offer creation")

    test.ok(wait_until(function()
      local result = helpers.path_search.direct_result(existing)
      return result and result.exact_path
    end), "expected the existing path after its read")
    test.ok(wait_until(function()
      local result = helpers.path_search.direct_result(join_path(context.project_root, "typed", "missing.txt"))
      return result and result.kind == "create_path"
    end), "expected the Create Path Result after the read")
  end)

  test.it("opens a typed path on Enter before its worker read ends", function(context)
    local path = join_path(context.project_root, "typed-enter", "file.txt")
    mkdirp(common.dirname(path))
    write_file(path)
    local opened
    core.open_file = function(file)
      opened = file
      return { buffer = { set_selection = function() end } }
    end
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open(path)
    local picker = core.fuzzy_searcher_active_view
    test.ok(picker.direct_path_pending, "the typed path must still be read on a worker")
    picker:confirm()

    test.ok(opened and common.path_equals(opened, path), "Enter must open the typed path, not " .. tostring(opened))
  end)

  test.it("opens a confirmed path in its deepest known Project, even when Dormant", function(context)
    local nested = join_path(context.external_root, "notes")
    mkdirp(nested)
    local file = join_path(nested, "task.txt")
    write_file(file, "first\nsecond\nthird\n")
    core.project_sidebar = {
      {path = context.external_root, state = "ready", exists = true, window_id = 2},
      {path = nested, state = "dormant", exists = true},
    }
    local selected, request, local_open
    function system.pane_request(route, path, text)
      if route ~= "select" then return false end
      selected, request = path, assert(load("return " .. text, "=Pane request", "t", {}))()
      return true
    end
    core.open_file = function(path) local_open = path end
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("@" .. file .. ":2:3")
    local picker = assert(core.fuzzy_searcher_active_view)
    test.ok(wait_until(function() return result_for_path(picker.results, file) end), "expected a file result")
    test.is_nil(selected, "browsing the result must not select its Project")
    picker:confirm(false)

    test.equal(selected, nested)
    test.same(request, {action = "open_file", file = file, line = 2, col = 3, placement = "current"})
    test.is_nil(local_open, "the source Project must not open another copy")
  end)

  test.it("keeps a confirmed path in the source Project when no Project contains it", function(context)
    local file = join_path(context.external_root, "loose.txt")
    write_file(file)
    core.project_sidebar = {{path = context.external_root .. "-other", state = "ready", exists = true}}
    local selected, opened
    system.pane_request = function(route, path) if route == "select" then selected = path end end
    core.open_file = function(path) opened = path end
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("@" .. file)
    assert(core.fuzzy_searcher_active_view):confirm(false)

    test.is_nil(selected)
    test.equal(opened, file)
  end)

  test.it("keeps a bare Path Search query as a search term", function()
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("@missing.txt")

    for _, result in ipairs(core.fuzzy_searcher_active_view.results) do
      test.not_equal(result.kind, "create_path")
    end
  end)

  test.it("marks matching recent Projects before ordinary folders", function(context)
    local recent = join_path(context.external_root, "needle-project")
    mkdirp(recent)
    core.recent_projects = { recent }
    helpers.set_everything_state("unavailable")

    fuzzy_searcher.open("@needle")
    local picker = core.fuzzy_searcher_active_view
    local result = result_for_path(picker.results, recent)

    test.not_nil(result)
    test.equal(result.kind, "project")
    test.equal(result.path_search, true)
  end)

  -- The shell's Project Sidebar model, with this test's Project loaded in Window 1. The Window IDs are not the numbers.
  local function sidebar_model(context)
    local now, day = os.time(), 24 * 60 * 60
    local function project(id, path, state, window_id, age, fields)
      local item = {id = id, row_id = id, path = path, state = state, exists = true, window_id = window_id,
        activity = now - age, panes = {}, terminals = {}}
      for key, value in pairs(fields or {}) do item[key] = value end
      return item
    end
    return {
      project(1, "C:/Work/old-tool", "dormant", 0, 30 * day),
      project(2, "C:/Work/api-server", "starting", 4, 60),
      project(3, join_path(USERDIR, "scratch"), "dormant", 0, 5 * day, {scratch = true}),
      project(4, "C:/Work/notes", "dormant", 0, 2 * day, {terminals = {
        {id = "build", title = "npm run dev", state = "running", busy = 1, activity = now - 60},
        {id = "shell", title = "pwsh", state = "running", busy = 0, activity = now - 60},
      }}),
      project(5, "C:/Work/website", "ready", 9, 3 * day),
      project(6, context.project_root, "ready", 4, 0, {panes = {active = 1,
        {id = "a", name = "main.lua", icon = {kind = "file", path = "main.lua"}},
        {id = "b", name = "Build server", terminal = {session = "server", state = "running", busy = 0}},
      }}),
      windows = {{id = 9, selected_project = 5}, {id = 4, selected_project = 6}},
    }
  end

  -- The normalized paths of the Project results, or of plain paths.
  local function project_paths(results)
    local paths = {}
    for _, result in ipairs(results) do
      local path = type(result) == "string" and result or result.kind == "project" and result.path
      if path then paths[#paths + 1] = common.normalize_path(path) end
    end
    return paths
  end

  test.it("lists Scratch, then loaded Projects, then Dormant Projects by last activity", function(context)
    core.project_sidebar = sidebar_model(context)
    core.recent_projects = {"C:/Work/not-in-sidebar"}
    fuzzy_searcher.open("@")
    test.same(project_paths(core.fuzzy_searcher_active_view.results), project_paths({
      join_path(USERDIR, "scratch"), "C:/Work/api-server", "C:/Work/website",
      context.project_root, "C:/Work/notes", "C:/Work/old-tool",
    }))
  end)

  test.it("matches Scratch by its name, not by its folder", function(context)
    core.project_sidebar = sidebar_model(context)
    local scratch = common.normalize_path("C:/Data/anvil/user/scratch")
    core.project_sidebar[3].path = scratch
    local function lists_scratch(query)
      fuzzy_searcher.open("@" .. query)
      for _, path in ipairs(project_paths(core.fuzzy_searcher_active_view.results)) do
        if path == scratch then return true end
      end
      return false
    end
    test.ok(lists_scratch("scra"))
    test.ok(not lists_scratch("anvil"))
  end)

  test.it("shows each Project's Sidebar name and state", function(context)
    core.project_sidebar = sidebar_model(context)
    fuzzy_searcher.open("@")
    local picker = core.fuzzy_searcher_active_view
    picker.position.x, picker.position.y = 0, 0
    picker:set_size(1400, 600)
    picker.open_transition_complete = true
    picker:update()
    local texts = {}
    local drawn, draw_error = draw_without_window(function() picker:draw() end, texts)
    test.ok(drawn, draw_error)
    local shown = table.concat(texts, " | ")
    for _, expected in ipairs {"6 Projects", "SCRATCH", "starting", "Window 2", "1mo", "2 terminals, 1 busy"} do
      test.ok(shown:find(expected, 1, true), expected .. " is missing from: " .. shown)
    end
  end)

  test.it("separates same-path Projects and finds a Machine by its host", function(context)
    local path = "C:/Work/notes"
    local id = "fedcba9876543210"
    local key = "anvil-machine://" .. id .. "/" .. path
    local other = "anvil-machine://0000000000000001/" .. path
    mkdirp(join_path(USERDIR, "machines"))
    local record = join_path(USERDIR, "machines", id .. ".json")
    write_file(record, '{"machine":"' .. id .. '","host":"workstation"}')
    core.project_sidebar = {{path=path}, {path=key}, {path=other}}
    fuzzy_searcher.open("@notes")
    local picker = core.fuzzy_searcher_active_view
    for _, p in ipairs({path, key, other}) do test.not_nil(result_for_path(picker.results, p)) end
    local look = require "core.project_look"
    local loaded = wait_until(function() return look.name(core.project_sidebar[2]):find("workstation", 1, true) end, 5)
    test.ok(os.remove(record))
    test.ok(loaded, "Project name does not identify the paired host")
    test.not_equal(look.name(core.project_sidebar[1]), look.name(core.project_sidebar[3]))
    picker.input:set_text("@workstation")
    test.ok(wait_until(function() return result_for_path(picker.results, key) end), "No Project matched its Machine")
    test.is_nil(result_for_path(picker.results, path))
    picker:set_size(1400, 600)
    picker.open_transition_complete = true
    picker:update()
    local texts = {}
    local drawn, err = draw_without_window(function() picker:draw() end, texts)
    test.ok(drawn, err)
    test.ok(table.concat(texts):find("notes @ workstation", 1, true), "The Project row did not show its Machine")
  end)
end)
