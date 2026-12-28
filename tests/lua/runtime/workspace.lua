local core = require "core"
local config = require "core.config"
local common = require "core.common"
local Project = require "core.project"
local BufferRegistry = require "core.buffer_registry"
local project_paths = require "core.project_paths"
local storage = require "core.storage"
local panes = require "core.panes"
local scale = require "plugins.scale"
require "plugins.workspace"
local test = require "core.test"

local function join_path(...)
  return table.concat({...}, PATHSEP)
end

local function replace_buffers(buffers)
  core.buffers = buffers or {}
  core.buffer_registry = BufferRegistry(core.buffers)
  for _, buffer in ipairs(core.buffers) do core.buffer_registry:register(buffer) end
end

local function leaf_state(label)
  return {
    version = 1,
    visible_group_id = "group-1",
    focused_pane_id = "pane-1",
    groups = { { id = "group-1", layout = { kind = "pane", pane_id = "pane-1" } } },
    panes = { { id = "pane-1", view = { module = "core.view", state = { label = label } } } },
  }
end

local function empty_leaf_state()
  return { version = 1, groups = {}, panes = {} }
end

local function has_key(keys, expected)
  for _, key in ipairs(keys or {}) do
    if key == expected then return true end
  end
  return false
end

local function workspace_keys_for_path(project_path)
  local matches = {}
  for _, key in ipairs(storage.keys("ws") or {}) do
    local workspace = storage.load("ws", key)
    if type(workspace) == "table" and common.path_equals(workspace.path, project_path) then
      matches[#matches + 1] = key
    end
  end
  table.sort(matches)
  return matches
end

local function run_last_captured_thread(context)
  local thread = table.remove(context.captured_threads or {})
  test.not_nil(thread)
  local co = coroutine.create(function() thread.fn(table.unpack(thread.args or {})) end)
  local steps = 0
  while coroutine.status(co) ~= "dead" do
    steps = steps + 1
    test.ok(steps <= 1000, "Workspace thread did not settle")
    local ok, err = coroutine.resume(co)
    test.ok(ok, err)
  end
end

-- Saves during use run on the real UI scheduler. Yielding from a test lets
-- them run.
local function wait_seconds(seconds)
  local deadline = system.get_time() + seconds
  while system.get_time() < deadline do coroutine.yield(0.05) end
end

-- Yielding runs real UI frames, so these tests keep the real root panel and
-- only replace the saved Pane state.
local function save_panes_with_view(view)
  panes.save_workspace_state = function(save_view)
    local state = empty_leaf_state()
    state.visible_group_id = "group-1"
    state.focused_pane_id = "pane-1"
    state.groups[1] = { id = "group-1", layout = { kind = "pane", pane_id = "pane-1" } }
    state.panes[1] = { id = "pane-1", view = save_view(view) }
    return state
  end
end

local function saved_label(key)
  local saved = storage.load("ws", key)
  local pane = saved and saved.pane_state and saved.pane_state.panes and saved.pane_state.panes[1]
  return pane and pane.view.state.label
end

local function make_fake_pane_host(label, state, buffer)
  local view = { buffer = buffer }
  function view:get_state()
    return state or { label = label }
  end
  function view:get_module()
    return "core.view"
  end

  local panel = { current_views = { view } }
  function panel:pane_views()
    return {}
  end
  function panel:close_all_textviews()
    self.current_views = {}
  end
  return panel, view
end

test.describe("Workspace persistence", function()
  test.before_each(function(context)
    context.original_diff_layout = config.plugins.diffview.layout
    config.plugins.diffview.layout = "unified"
    context.original_projects = core.projects
    context.original_recent_projects = core.recent_projects
    context.original_buffers = core.buffers
    context.original_buffer_registry = core.buffer_registry
    context.original_visited_files = core.visited_files
    context.original_root_panel = core.root_panel
    context.original_active_view = core.active_view
    context.original_add_thread = core.add_thread
    context.original_restart = core.restart
    context.original_restart_request = core.restart_request
    context.original_quit_request = core.quit_request
    context.original_empty_window_request = core.empty_window_request
    context.original_filetree_module = package.loaded["plugins.filetree"]
    context.original_panes_save_workspace_state = panes.save_workspace_state
    context.original_panes_restore_workspace_state = panes.restore_workspace_state
    context.original_panes_ordered = panes.ordered
    context.original_panes_views = panes.views
    context.original_interface_scale = scale.get()
    context.original_code_scale = scale.get_code()
    panes.save_workspace_state = function(save_view)
      local views = {}
      for _, view in ipairs(core.root_panel and core.root_panel.current_views or {}) do
        local saved = save_view(view)
        if saved then views[#views + 1] = saved end
      end
      local state = { version = 1, groups = {}, panes = {} }
      if views[1] then
        state.visible_group_id = "group-1"
        state.focused_pane_id = "pane-1"
        state.groups[1] = { id = "group-1", layout = { kind = "pane", pane_id = "pane-1" } }
        state.panes[1] = { id = "pane-1", view = views[1] }
      end
      return state
    end
    panes.restore_workspace_state = function(state)
      context.restore_called = true
      context.restored_pane_state = state
      return true
    end
    context.original_cwd = system.getcwd()
    context.temp_root = USERDIR
      .. PATHSEP .. "workspace-tests-"
      .. system.get_process_id() .. "-"
      .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(join_path(context.temp_root, "source_project")))
    test.ok(common.mkdirp(join_path(context.temp_root, "test_project")))
    test.ok(common.mkdirp(join_path(context.temp_root, "other_project")))
    storage.clear("ws")
    -- Each test starts in a Project whose Workspace is restored.
    context.original_workspace_restored = core.workspace_restored
    core.workspace_restored = true
    project_paths.load_workspace_state(nil)
    project_paths.configure_workspace {}
    core.add_thread = function(fn, ...)
      context.captured_threads = context.captured_threads or {}
      context.captured_threads[#context.captured_threads + 1] = { fn = fn, args = { ... } }
      return -#context.captured_threads
    end
  end)

  test.after_each(function(context)
    config.plugins.diffview.layout = context.original_diff_layout
    core.workspace_restored = context.original_workspace_restored
    core.projects = context.original_projects
    core.recent_projects = context.original_recent_projects
    core.buffers = context.original_buffers
    core.buffer_registry = context.original_buffer_registry
    core.visited_files = context.original_visited_files
    core.root_panel = context.original_root_panel
    core.active_view = context.original_active_view
    core.add_thread = context.original_add_thread
    core.restart = context.original_restart
    core.restart_request = context.original_restart_request
    core.quit_request = context.original_quit_request
    core.empty_window_request = context.original_empty_window_request
    package.loaded["plugins.filetree"] = context.original_filetree_module
    panes.save_workspace_state = context.original_panes_save_workspace_state
    panes.restore_workspace_state = context.original_panes_restore_workspace_state
    panes.ordered = context.original_panes_ordered
    panes.views = context.original_panes_views
    if context.filetree then context.filetree:on_close() end
    scale.set(context.original_interface_scale)
    scale.set_code(context.original_code_scale)
    if context.original_cwd then
      pcall(system.chdir, context.original_cwd)
    end
    project_paths.load_workspace_state(nil)
    project_paths.configure_workspace {}
    storage.clear("ws")
    if context.temp_root then test.ok(test.remove_tree(context.temp_root)) end
  end)

  test.test("reuses a path-identical workspace key instead of appending another basename slot", function(context)
    if PLATFORM ~= "Windows" then return end

    local project_path = join_path(context.temp_root, "test_project")
    local other_path = join_path(context.temp_root, "other_project")
    storage.save("ws", "test_project-10", {
      path = project_path:upper(),
      pane_state = empty_leaf_state(),
      directories = {},
      visited_files = {}
    })
    storage.save("ws", "test_project-11", {
      path = project_path,
      pane_state = empty_leaf_state(),
      directories = {},
      visited_files = {}
    })

    local panel, view = make_fake_pane_host("current")
    core.projects = { Project(project_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(other_path)

    local keys = storage.keys("ws")
    test.ok(has_key(keys, "test_project-10"), "expected existing path-identical key to be reused")
    test.not_ok(has_key(keys, "test_project-11"), "expected duplicate path-identical key to be cleared")
    test.not_ok(has_key(keys, "test_project-12"), "expected no appended duplicate key")
    test.same(workspace_keys_for_path(project_path), { "test_project-10" })

    local saved = storage.load("ws", "test_project-10")
    test.type(saved, "table")
    test.equal(#saved.pane_state.panes, 1)
    test.equal(saved.pane_state.panes[1].view.state.label, "current")
  end)

  test.test("skips views with invalid control characters in filenames", function(context)
    local project_path = join_path(context.temp_root, "source_project")
    local other_path = join_path(context.temp_root, "other_project")
    local panel, view = make_fake_pane_host("bad", { filename = "test.txt\n", scroll = { x = 0, y = 0 } })
    core.projects = { Project(project_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(other_path)

    local keys = workspace_keys_for_path(project_path)
    test.equal(#keys, 1)
    local saved = storage.load("ws", keys[1])
    test.type(saved, "table")
    test.equal(#saved.pane_state.panes, 0)
  end)

  test.test("skips named-file views that restored as missing new files", function(context)
    local project_path = join_path(context.temp_root, "source_project")
    local other_path = join_path(context.temp_root, "other_project")
    local buffer = { filename = "missing.txt", new_file = true }
    local panel, view = make_fake_pane_host("missing", { filename = "missing.txt", scroll = { x = 0, y = 0 } }, buffer)
    core.projects = { Project(project_path) }
    core.recent_projects = {}
    replace_buffers({ buffer })
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(other_path)

    local keys = workspace_keys_for_path(project_path)
    test.equal(#keys, 1)
    local saved = storage.load("ws", keys[1])
    test.type(saved, "table")
    test.equal(#saved.pane_state.panes, 0)
  end)

  test.test("restoring a workspace preserves local Project Paths on disk", function(context)
    local project_path = join_path(context.temp_root, "test_project")
    local source_path = join_path(context.temp_root, "source_project")
    local external_path = join_path(context.temp_root, "external_project")
    test.ok(common.mkdirp(external_path))
    storage.save("ws", "test_project-10", {
      path = project_path,
      pane_state = empty_leaf_state(),
      project_paths = {
        entries = {
          { path = external_path, label = "external-project", role = "external" },
        },
      },
      visited_files = {},
    })

    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(project_path)
    run_last_captured_thread(context)

    local saved = storage.load("ws", "test_project-10")
    test.type(saved, "table")
    test.type(saved.project_paths, "table")
    test.equal(saved.project_paths.entries[1].label, "external-project")
    test.equal(project_paths.resolve(join_path(external_path, "file.odin")).entry.label, "external-project")
  end)

  test.test("an empty Anvil window does not replace saved Project state", function(context)
    local project_path = join_path(context.temp_root, "test_project")
    storage.save("ws", "test_project-10", {
      path = project_path,
      pane_state = leaf_state("saved"),
      project_paths = {},
      visited_files = {},
    })

    local panel, view = make_fake_pane_host("empty-window")
    core.projects = { Project(project_path) }
    core.root_panel = panel
    core.active_view = view
    replace_buffers()
    core.empty_window_request = true

    core.save_workspace()

    local saved = test.not_nil(storage.load("ws", "test_project-10"))
    test.equal(saved.pane_state.panes[1].view.state.label, "saved")
  end)

  test.test("stores the Diff layout per Project and restores it", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local project_path = join_path(context.temp_root, "test_project")
    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(project_path)
    run_last_captured_thread(context)
    config.plugins.diffview.layout = "side-by-side"
    core.set_project(source_path)
    run_last_captured_thread(context)
    test.equal(config.plugins.diffview.layout, "unified")
    local key = test.not_nil(workspace_keys_for_path(project_path)[1])
    test.equal(storage.load("ws", key).diff_layout, "side-by-side")
    core.set_project(project_path)
    run_last_captured_thread(context)
    test.equal(config.plugins.diffview.layout, "side-by-side")
  end)

  test.test("keeps the Zoom when switching Projects", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local project_path = join_path(context.temp_root, "test_project")
    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(project_path)
    run_last_captured_thread(context)
    scale.increase()
    local expected_interface = scale.get()
    local expected_code = scale.get_code()

    core.set_project(source_path)
    run_last_captured_thread(context)
    test.equal(scale.get(), expected_interface)
    test.equal(scale.get_code(), expected_code)
  end)

  test.test("ignores legacy Pane layout while restoring independent Project Paths", function(context)
    local project_path = join_path(context.temp_root, "test_project")
    local source_path = join_path(context.temp_root, "source_project")
    local external_path = join_path(context.temp_root, "legacy_external")
    test.ok(common.mkdirp(external_path))
    storage.save("ws", "test_project-10", {
      path = project_path,
      documents = { panes = { left = { views = {} }, right = { views = {} } } },
      project_paths = {
        entries = { { path = external_path, label = "legacy-external", role = "external" } },
      },
      visited_files = {},
    })
    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    core.set_project(project_path)
    run_last_captured_thread(context)

    test.ok(context.restore_called)
    test.is_nil(context.restored_pane_state)
    test.equal(project_paths.resolve(join_path(external_path, "file.lua")).entry.label,
      "legacy-external")
  end)

  test.test("refreshes File Tree after Workspace Project Paths are loaded", function(context)
    local project_path = join_path(context.temp_root, "test_project")
    local source_path = join_path(context.temp_root, "source_project")
    local external_path = join_path(context.temp_root, "external_project")
    test.ok(common.mkdirp(external_path))
    local external_file = assert(io.open(join_path(external_path, "External.lua"), "wb"))
    external_file:write("return true\n")
    external_file:close()
    storage.save("ws", "test_project-10", {
      path = project_path,
      pane_state = empty_leaf_state(),
      project_paths = {
        entries = {
          { path = external_path, label = "external-project", role = "external" },
        },
      },
      visited_files = {},
    })

    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view

    local filetree = test.not_nil(require("plugins.filetree").new(project_path))
    context.filetree = filetree
    panes.ordered = function() return { {} } end
    panes.views = function() return { filetree } end

    local function shows_external_root()
      for _, line in ipairs(filetree.buffer.lines) do
        if line:find("external-project/", 1, true) then return true end
      end
      return false
    end
    test.not_ok(shows_external_root(), "File Tree showed an unloaded Project Path")

    core.set_project(project_path)
    run_last_captured_thread(context)

    test.ok(shows_external_root(), "File Tree did not show the loaded Project Path")
  end)

  test.test("saves two-pane Workspace state", function(context)
    local project_path = join_path(context.temp_root, "source_project")
    local other_path = join_path(context.temp_root, "other_project")
    local panel, view = make_fake_pane_host("main")
    core.projects = { Project(project_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view
    panes.save_workspace_state = function(save_view)
      test.type(save_view, "function")
      return { marker = "pane-state" }
    end

    core.set_project(other_path)

    local keys = workspace_keys_for_path(project_path)
    test.equal(#keys, 1)
    local saved = storage.load("ws", keys[1])
    test.type(saved, "table")
    test.same(saved.pane_state, { marker = "pane-state" })
    test.equal(saved.version, 1)
    test.is_nil(saved.documents)
  end)

  test.test("persists Recent File view and edit metadata in the Workspace", function(context)
    local project_path = join_path(context.temp_root, "source_project")
    local other_path = join_path(context.temp_root, "other_project")
    local recent_path = join_path(project_path, "recent.lua")
    local panel, view = make_fake_pane_host("main")
    core.projects = { Project(project_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {
      { path = recent_path, last_viewed = 123, last_edited = 100 },
    }
    core.root_panel = panel
    core.active_view = view

    core.set_project(other_path)

    local keys = workspace_keys_for_path(project_path)
    test.equal(#keys, 1)
    local saved = storage.load("ws", keys[1])
    test.equal(#saved.visited_files, 1)
    test.ok(common.path_equals(saved.visited_files[1].path, recent_path))
    test.equal(saved.visited_files[1].last_viewed, 123)
    test.equal(saved.visited_files[1].last_edited, 100)
  end)

  test.test("restores two-pane Workspace state", function(context)
    local project_path = join_path(context.temp_root, "test_project")
    local source_path = join_path(context.temp_root, "source_project")
    storage.save("ws", "test_project-10", {
      path = project_path,
      pane_state = { marker = "restored-pane-state" },
      visited_files = {},
    })

    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view
    panes.restore_workspace_state = function(state, load_view)
      test.type(load_view, "function")
      context.restored_pane_state = state
    end

    core.set_project(project_path)
    run_last_captured_thread(context)

    test.same(context.restored_pane_state, { marker = "restored-pane-state" })
  end)

  test.test("saves Workspace changes during use without a Project switch or exit", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local project_path = join_path(context.temp_root, "test_project")
    local view_state = { label = "restored" }
    local _, view = make_fake_pane_host("restored", view_state)
    save_panes_with_view(view)
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.set_project(project_path)
    run_last_captured_thread(context)
    core.add_thread = context.original_add_thread

    local blocking_calls = require "core.blocking_calls"
    local key
    local function save_label(label)
      view_state.label = label
      core.request_workspace_save("test edit")
      local deadline = system.get_time() + 15
      repeat
        coroutine.yield(0.05)
        key = blocking_calls.without(function() return workspace_keys_for_path(project_path)[1] end)
      until (key and blocking_calls.without(saved_label, key) == label) or system.get_time() > deadline
    end
    -- The first save finds the Workspace's storage key. Later saves know it.
    save_label("first edit")
    test.equal(saved_label(key), "first edit")
    blocking_calls.start()
    save_label("edited")
    -- A slow disk must not stop the UI while the user works.
    local calls = {}
    for _, caller in ipairs(blocking_calls.callers()) do
      if caller.stack:find("plugins/workspace.lua", 1, true) then
        calls[#calls + 1] = caller.name .. " at " .. caller.stack
      end
    end
    blocking_calls.stop()

    test.not_nil(key)
    test.equal(saved_label(key), "edited")
    test.same(calls, {}, "the save wrote on the UI thread:\n" .. table.concat(calls, "\n"))
  end)

  test.test("keeps a snapshot and a Journal entry for each change of the Panes", function(context)
    local project_path = join_path(context.temp_root, "journal_project")
    local _, view = make_fake_pane_host("terminal")
    view.terminal_view, view.session_id, view.get_name = true, "s1", function() return "Fix the parser" end
    save_panes_with_view(view)
    local group, shown = {}, {}
    panes.ordered = function() return shown end
    panes.views = function(pane) return {pane.current_view} end
    core.projects = { Project(project_path) }
    replace_buffers()
    core.visited_files = {}
    local function journal()
      local dir, text = USERDIR .. PATHSEP .. "journal", ""
      for _, name in ipairs(system.list_dir(dir) or {}) do
        if name:find("journal_project", 1, true) then
          local file = assert(io.open(dir .. PATHSEP .. name, "rb")); text = text .. file:read("*a"); file:close()
        end
      end
      return text
    end
    core.save_workspace()
    shown[1] = {id = "pane-1", current_view = view, group = group}
    core.save_workspace()
    group.snoozed = true
    core.save_workspace()
    core.save_workspace()
    shown[1] = nil
    core.save_workspace()
    local events = {}
    for event in journal():gmatch("%d%d:%d%d:%d%d (%l+) pane%-1 session=s1 name=\"Fix the parser\"") do
      events[#events + 1] = event
    end
    test.same(events, {"opened", "snoozed", "closed"})
    -- A Tab Group's schedule and prompt decide what runs while the user is away, so each change is on record.
    local saved_groups = panes.tab_groups
    panes.tab_groups = {{id = "tabs-1", name = "Daily", wake = {minute = 540}}}
    core.save_workspace(); core.save_workspace()
    panes.tab_groups = {{id = "tabs-1", name = "Daily", wake = {minute = 600}, prompt = "Go"}}
    core.save_workspace()
    panes.tab_groups = {}
    core.save_workspace()
    panes.tab_groups = saved_groups
    local changes = {}
    for change in journal():gmatch("%d%d:%d%d:%d%d ([%l ]*group [^\n]+)") do changes[#changes + 1] = change end
    test.same(changes, {'group tabs-1 name="Daily" wakes=09:00 prompt=0',
      'group tabs-1 name="Daily" wakes=10:00 prompt=2', 'removed group tabs-1 name="Daily" wakes=10:00 prompt=2'})
    local key = workspace_keys_for_path(project_path)[1]
    test.ok(#storage.snapshots("ws", key) >= 1)
  end)

  test.test("records the Pi conversation of each Terminal and the end of its Pi in the Journal", function(context)
    local project_path = join_path(context.temp_root, "pi_journal_project")
    local session = string.rep("5a", 16)
    local sessions = USERDIR .. PATHSEP .. "terminal-sessions"
    if not system.get_file_info(sessions) then test.ok(common.mkdirp(sessions)) end
    local report = sessions .. PATHSEP .. session .. ".agent"
    local file = assert(io.open(report, "wb"))
    file:write("pid=1\nppid=2\nsession=C:\\pi\\volvo.jsonl\n"); file:close()
    local _, view = make_fake_pane_host("terminal")
    local name = "Volvo COPILOT"
    view.terminal_view, view.session_id, view.get_name = true, session, function() return name end
    view.state, view.busy, view.agent_app = "running", true, "pi"
    save_panes_with_view(view)
    panes.ordered = function() return {{id = "pane-1", current_view = view, group = {}}} end
    panes.views = function(pane) return {pane.current_view} end
    core.projects = { Project(project_path) }
    replace_buffers()
    core.visited_files = {}
    core.save_workspace()
    -- Pi ends, and the shell stays with its own title.
    view.busy, view.agent_app, name = false, nil, "Terminal"
    core.save_workspace()
    core.save_workspace()
    os.remove(report)
    local dir, text = USERDIR .. PATHSEP .. "journal", ""
    for _, item in ipairs(system.list_dir(dir) or {}) do
      if item:find("pi_journal_project", 1, true) then
        local log = assert(io.open(dir .. PATHSEP .. item, "rb")); text = text .. log:read("*a"); log:close()
      end
    end
    test.ok(text:find('has pane-1 session=' .. session .. ' name="Volvo COPILOT" pi=C:\\pi\\volvo.jsonl', 1, true), text)
    local _, ended = text:gsub('Pi ended pane%-1 session=%x+ name="Volvo COPILOT" pi=C:\\pi\\volvo%.jsonl', "")
    test.equal(ended, 1, text)
  end)

  test.test("restores the Panes when another part of the Workspace cannot restore", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local project_path = join_path(context.temp_root, "test_project")
    storage.save("ws", "test_project-10", { path = project_path, pane_state = leaf_state("saved"), visited_files = 5 })
    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel, core.active_view = panel, view
    core.set_project(project_path)
    context.restore_called = nil
    pcall(run_last_captured_thread, context)
    test.ok(context.restore_called, "a damaged file list stopped the restore of the Panes")
    test.ok(core.workspace_restored, "Anvil saves no later change of the Panes")
  end)

  test.test("does not replace saved Workspace state before it is restored", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local project_path = join_path(context.temp_root, "test_project")
    storage.save("ws", "test_project-10", {
      path = project_path,
      pane_state = leaf_state("saved"),
      project_paths = {},
      visited_files = {},
    })
    local _, view = make_fake_pane_host("not-restored-yet")
    save_panes_with_view(view)
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}

    -- The restore thread stays captured, so the Workspace never finishes restoring.
    core.set_project(project_path)
    core.add_thread = context.original_add_thread
    core.request_workspace_save("test edit", 0)
    wait_seconds(1)

    test.equal(saved_label("test_project-10"), "saved")

    -- A Project switch and an exit during the restore keep it too.
    core.save_workspace()
    test.equal(saved_label("test_project-10"), "saved", "a save at exit replaced the layout that was not restored")
  end)

  test.test("same-window Project switch does not overwrite destination workspace with empty tabs", function(context)
    local source_path = join_path(context.temp_root, "source_project")
    local destination_path = join_path(context.temp_root, "test_project")
    storage.save("ws", "test_project-10", {
      path = destination_path,
      pane_state = leaf_state("destination"),
      directories = {},
      visited_files = {}
    })

    local panel, view = make_fake_pane_host("source")
    core.projects = { Project(source_path) }
    core.recent_projects = {}
    replace_buffers()
    core.visited_files = {}
    core.root_panel = panel
    core.active_view = view
    core.restart = function()
      core.exit(function()
        context.restart_called = true
      end, true)
    end

    core.open_project_in_same_window(destination_path)

    test.ok(context.restart_called, "expected project switch to request restart")
    local destination = storage.load("ws", "test_project-10")
    test.type(destination, "table")
    test.equal(#destination.pane_state.panes, 1)
    test.equal(destination.pane_state.panes[1].view.state.label, "destination")
    test.same(workspace_keys_for_path(destination_path), { "test_project-10" })
  end)
end)
