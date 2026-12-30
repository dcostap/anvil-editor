local command = require "core.command"
local common = require "core.common"
local core = require "core"
local fs = require "core.fs"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local panes = require "core.panes"
local Project = require "core.project"
local project_files = require "core.project_files"
local project_paths = require "core.project_paths"
local fuzzy_searcher = require "plugins.fuzzy_searcher"
local test = require "core.test"

-- Seam: the File Search picker in a Project process that uses a Machine. The Machine keeps its files
-- under a private folder (`--test-root`). The Client has other files at the same path, and the Machine
-- guard refuses raw reads of them.
test.describe("File Search on a Machine", function()
  local raw_open, raw_info = io.open, system.get_file_info

  local function write_file(path, text)
    common.mkdirp(common.dirname(path))
    local file = assert(raw_open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function machine_copy(context, path)
    return context.store .. PATHSEP .. path:gsub("^(%a):", "%1")
  end

  local function file_rows(picker)
    local names = {}
    for _, row in ipairs(picker.results or {}) do
      if row.kind == "file" then names[#names + 1] = common.basename(tostring(row.file)) end
    end
    table.sort(names)
    return names
  end


  local function wait_until(condition)
    local deadline = system.get_time() + 15
    while not condition() and system.get_time() < deadline do coroutine.yield(0.02) end
    return condition()
  end

  test.before_each(function(context)
    -- The mapped path holds this folder twice, so a short name stays within the Windows path limit.
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "ms" .. math.floor(system.get_time() * 1000) % 1000000
    context.user = context.root .. PATHSEP .. "user"
    context.store = context.root .. PATHSEP .. "machine"
    context.project = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.user))
    write_file(context.project .. PATHSEP .. "client-only.md", "Client\n")
    write_file(context.project .. PATHSEP .. "notes.md", "Wrong PC\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "notes.md"), "Notes\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "sub" .. PATHSEP .. "plan.md"), "Plan\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "sub" .. PATHSEP .. "steps.md"),
      "one\nfind the café needle\n")
    write_file(context.project .. PATHSEP .. "client-steps.md", "a needle on the Client\n")
    context.projects, context.visited_files = core.projects, core.visited_files
    core.visited_files = {}
    core.projects = { Project(context.project) }
    project_paths.configure_workspace {}
    context.server = machine_server.start(context.user, { "--test-root", context.store, context.project })
    fs.use_machine(machine_server.discovery_path(context.user), { context.project })
  end)

  test.after_each(function(context)
    if core.fuzzy_searcher_active_view then core.fuzzy_searcher_active_view:close() end
    for _, pane in ipairs(panes.ordered()) do
      for _, view in ipairs(panes.views(pane)) do
        local buffer = view.buffer
        if buffer and buffer.abs_filename and common.path_belongs_to(buffer.abs_filename, context.root) then
          panes.close_view(pane, { view = view, force = true })
        end
      end
    end
    project_files.invalidate(context.project)
    fs.use_local()
    if context.restore_machine then context.restore_machine() end
    project_paths.configure_workspace {}
    core.projects, core.visited_files = context.projects, context.visited_files
    machine_server.stop(context.server)
    test.ok(test.remove_tree(context.root))
  end)

  test.it("opens a Machine document and finds its file reference without a local path lookup", function(context)
    local path = context.project .. PATHSEP .. "diagnostic.md"
    local text = string.rep("a", 94) .. "\n"
    text = "notes.md:1\nclient-only.md:1\n" .. string.rep(text, 104)
    write_file(machine_copy(context, path), text)
    local view = assert(core.open_file(path, { placement = "new" }))
    test.ok(wait_until(function() return table.concat(view.buffer.lines) == text end), "Machine file did not load")
    view:update()
    local target
    test.ok(wait_until(function()
      for _, item in ipairs(core.log_items) do
        if item.text:find("core.workers.file_locations refused a Project path", 1, true)
            and item.text:find(context.project, 1, true) then test.fail(item.text) end
      end
      for _, point in ipairs(require("core.editor_file_pois").points_of_interest(nil, view)) do
        test.not_ok(common.path_equals(point.path, context.project .. PATHSEP .. "client-only.md"))
        if common.path_equals(point.path, context.project .. PATHSEP .. "notes.md") then target = point end
      end
      return target
    end), "The editor did not find the Machine file reference")
    local opened = assert(target.activate(view, target, { placement = "new" }))
    test.ok(wait_until(function() return table.concat(opened.buffer.lines) == "Notes\n" end))
  end)

  test.it("finds and previews an Odin file in the Machine's saved Project Path", function(context)
    local extra = context.root .. PATHSEP .. "lib"
    local source = extra .. PATHSEP .. "core.odin"
    write_file(source, "Wrong PC\n")
    write_file(machine_copy(context, source), "package core\n")
    write_file(context.user .. PATHSEP .. "storage" .. PATHSEP .. "ws" .. PATHSEP .. "project-1",
      "return " .. common.serialize({path = context.project, project_paths = {entries = {{path = extra, label = "lib", role = "external"}}}}))
    local mp = require "core.machine_project"
    local original, current, paths, ready = mp.machine_file, mp.current, mp.paths, core.workspace_restored
    context.restore_machine = function()
      mp.machine_file, mp.current, mp.paths, core.workspace_restored = original, current, paths, ready
      project_files.invalidate(extra)
    end
    core.workspace_restored = true
    mp.machine_file = function() return machine_server.discovery_path(context.user) end
    mp.use(mp.key("abcd", context.project))
    test.ok(wait_until(function() return #project_paths.search_roots() == 2 end), "Missing Machine search root")
    fuzzy_searcher.open(".odin")
    local picker = test.not_nil(core.fuzzy_searcher_active_view)
    test.ok(wait_until(function() return #file_rows(picker) == 1 end), "Missing Odin file")
    test.same(file_rows(picker), {"core.odin"})
    test.ok(wait_until(function()
      local view = picker.preview_view
      return view and view.buffer and table.concat(view.buffer.lines) == "package core\n"
    end), "Preview did not read the Machine's copy")
  end)

  test.it("finds the Machine's files and opens the chosen file", function(context)
    fuzzy_searcher.open("md")
    local picker = test.not_nil(core.fuzzy_searcher_active_view)
    test.ok(wait_until(function() return #file_rows(picker) == 3 end),
      "status=" .. tostring(picker.status) .. " files=" .. table.concat(file_rows(picker), ", "))
    test.same(file_rows(picker), { "notes.md", "plan.md", "steps.md" })

    picker.input:set_text("plan")
    test.ok(wait_until(function() return #file_rows(picker) == 1 end), table.concat(file_rows(picker), ", "))
    -- As in a local Project, a bare missing name offers its creation first.
    test.equal(picker.results[1].kind, "create_path")
    test.ok(command.perform("fuzzy:next"))
    test.ok(wait_until(function()
      local preview = picker.preview_view
      return preview and preview.buffer and table.concat(preview.buffer.lines) == "Plan\n"
    end), "The preview did not show the Machine's text")
    test.ok(command.perform("fuzzy:confirm"))
    local plan = context.project .. PATHSEP .. "sub" .. PATHSEP .. "plan.md"
    test.ok(wait_until(function()
      local buffer = core.buffer_registry:find(plan)
      return buffer and not buffer:is_loading() and table.concat(buffer.lines) == "Plan\n"
    end), "The chosen file did not open with the Machine's text")

    -- A line number in the query finds the Machine's file. The open goes to that line.
    for _, query in ipairs({ "steps:2", "steps:2 sort:name" }) do
      fuzzy_searcher.open(query)
      picker = test.not_nil(core.fuzzy_searcher_active_view)
      test.ok(wait_until(function() return #file_rows(picker) == 1 end),
        query .. ": status=" .. tostring(picker.status) .. " files=" .. table.concat(file_rows(picker), ", "))
      picker:close()
    end

    -- With ignored files, a path query still searches the Machine's files, not this PC's folder.
    fuzzy_searcher.open("sub/st")
    picker = test.not_nil(core.fuzzy_searcher_active_view)
    test.ok(command.perform("fuzzy:toggle_ignored_files"))
    test.ok(wait_until(function() return #file_rows(picker) == 1 end),
      "status=" .. tostring(picker.status) .. " files=" .. table.concat(file_rows(picker), ", "))
    test.same(file_rows(picker), { "steps.md" })
  end)

  test.it("creates the file that the query names on the Machine, and opens it", function(context)
    local path = context.project .. PATHSEP .. "made" .. PATHSEP .. "new.md"
    fuzzy_searcher.open(path)
    local picker = test.not_nil(core.fuzzy_searcher_active_view)
    local function create_row()
      for _, row in ipairs(picker.results or {}) do
        if row.create_path then return row end
      end
    end
    test.ok(wait_until(create_row), "status=" .. tostring(picker.status))
    picker:activate_create_path(create_row())
    command.perform("core:select_dialog_yes")
    test.ok(wait_until(function() return system.get_file_info(machine_copy(context, path)) ~= nil end),
      "The Machine has no new file")
    test.ok(wait_until(function()
      local buffer = core.buffer_registry:find(path)
      return buffer and not buffer:is_loading()
    end), "The new file did not open")
    test.is_nil(raw_info(context.project .. PATHSEP .. "made"))
  end)

  -- The Machine serves only its Projects. A path outside them names no file of the Machine, and this PC's file at
  -- that path is not the Machine's file. So the picker shows neither, and offers no creation.
  test.it("tells that a path outside the Machine's Projects is not available", function(context)
    -- This PC's own folders, such as USERDIR and the temp folder, stay on this PC. So the path is another folder
    -- that this PC has.
    local outside = assert(os.getenv("SystemRoot"))
    local missing = outside .. PATHSEP .. "anvil-missing-" .. math.floor(system.get_time() * 1000)
    for _, query in ipairs({ outside, outside .. PATHSEP, outside .. PATHSEP .. "sys",
        missing .. PATHSEP, missing .. PATHSEP .. "new.md", outside .. " sort:name" }) do
      fuzzy_searcher.open(query)
      local picker = test.not_nil(core.fuzzy_searcher_active_view)
      test.ok(wait_until(function() return tostring(picker.status):find("not in a Project of this Machine", 1, true) end),
        query .. ": status=" .. tostring(picker.status))
      test.same(picker.results, {}, query)
      picker:close()
    end
  end)

  -- A Machine that serves its Sidebar's Projects adds the folder to them, and the folder opens as a Project.
  test.it("opens a folder of the Machine outside its Projects as a Project", function(context)
    machine_server.stop(context.server)
    local folder = assert(os.getenv("SystemRoot")) .. PATHSEP .. "anvil-photos-" .. math.floor(system.get_time() * 1000)
    write_file(machine_copy(context, folder .. PATHSEP .. "photo.png"), "png")
    write_file(context.user .. PATHSEP .. "appstate.lua", string.format("return { recents = { %q } }\n", context.project))
    context.server = machine_server.start(context.user, { "--test-root", context.store })
    fs.use_machine(machine_server.discovery_path(context.user), { context.project })
    local mp = require "core.machine_project"
    local current, open = mp.current, core.open_project_in_same_window
    local opened
    context.restore_machine = function() mp.current, core.open_project_in_same_window = current, open end
    core.open_project_in_same_window = function(key) opened = key; return true end
    test.ok(wait_until(function() return fs.machine.state == "ready" end), "The Client did not connect")
    mp.current = mp.key(fs.machine.machine, context.project)

    fuzzy_searcher.open(folder .. PATHSEP)
    local picker = test.not_nil(core.fuzzy_searcher_active_view)
    test.ok(wait_until(function()
      local row = picker.results[1]
      return row and row.kind == "machine_folder" and common.path_equals(row.path, folder)
    end), "status=" .. tostring(picker.status))
    test.equal(#picker.results, 1)
    test.ok(command.perform("fuzzy:confirm"))
    test.ok(wait_until(function() return opened end), "The folder did not open as a Project")
    test.equal(opened, mp.key(fs.machine.machine, folder))
    local state = dofile(context.user .. PATHSEP .. "appstate.lua")
    test.ok(common.path_equals(state.recents[1], folder))
  end)

  test.it("tells that a Text Search did not reach the Machine", function(context)
    machine_server.stop(context.server)
    test.ok(wait_until(function() return fs.machine.state == "waiting" end), "The Client did not see the disconnect")
    -- Exact and fuzzy text use different searches.
    for _, query in ipairs({ "#needle", "#find needle" }) do
      fuzzy_searcher.open(query)
      local picker = test.not_nil(core.fuzzy_searcher_active_view)
      test.ok(wait_until(function() return tostring(picker.status):find("failed", 1, true) ~= nil end),
        query .. ": " .. tostring(picker.status))
      picker:close()
    end
  end)

  -- Each query uses a different search path: exact text, fuzzy text, text in the files that match a name, and
  -- text with a query modifier.
  test.it("finds the text of the Machine's files", function(context)
    local path = context.project .. PATHSEP .. "sub" .. PATHSEP .. "steps.md"
    for _, query in ipairs({ "#needle", "#find cafe", "steps #cafe", "#cafe sort:name", "#café",
      path .. " #cafe", path .. " #cafe sort:name" }) do
      fuzzy_searcher.open(query)
      local picker = test.not_nil(core.fuzzy_searcher_active_view)
      local function lines()
        local found = {}
        for _, row in ipairs(picker.results or {}) do
          if row.kind == "grep" then
            found[#found + 1] = common.basename(tostring(row.file)) .. ":" .. tostring(row.line) .. ":" .. tostring(row.text)
          end
        end
        return table.concat(found, ", ")
      end
      test.ok(wait_until(function() return lines() == "steps.md:2:find the café needle" end),
        query .. ": status=" .. tostring(picker.status) .. " lines=" .. lines())
      picker:close()
    end
  end)
end)
