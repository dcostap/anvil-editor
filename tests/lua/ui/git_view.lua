local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local file_context = require "core.file_context"
local style = require "core.style"
local test = require "core.test"
local panes = require "core.panes"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local View = require "core.view"
local RootPanel = require "core.rootpanel"
local layout = require "core.pane_layout"
local git_view = require "plugins.git_view"
local diffview = require "plugins.diffview"
local path_tree = require "plugins.path_tree"
local real_backend = require "plugins.git.backend"
require "core.poi"
require "plugins.intellij_actions"

local function fake_window(id)
  return { get_size = function() return 640, 480 end, id = id }
end

local fake_backend = {
  repo_for_path = function(path) return { root = path } end,
  build_log_args = function() return { "log" } end,
  diff_endpoint_for_commit = real_backend.diff_endpoint_for_commit,
  WORKING_TREE = real_backend.WORKING_TREE,
  EMPTY_TREE = real_backend.EMPTY_TREE,
  parse_status_z = function() return {} end,
  parse_log_page = function() return { commits = {} } end,
  changed_files = function(repo, left, right, opts, callback)
    callback({}, nil)
    return { cancel = function() end }
  end,
  file_at = function(repo, rev, relpath, opts, callback)
    callback("", nil)
    return { cancel = function() end }
  end,
  file_history = function(repo, relpath, opts, callback)
    callback({ commits = {}, has_more = false }, nil)
    return { cancel = function() end }
  end,
  selection_history = function(repo, relpath, start_line, end_line, opts, callback)
    callback({ commits = {}, has_more = false }, nil)
    return { cancel = function() end }
  end,
  run_git = function(repo, args, opts, callback)
    callback({ code = 0, stdout = "" }, nil)
    return { cancel = function() end }
  end,
}

local function open_fake_git_view(project)
  return git_view.open_log(project, {
    window = fake_window(1111),
    window_id = 1111,
    git_view_opts = { backend = fake_backend },
  })
end

local function wait_until(predicate, timeout, message)
  local deadline = system.get_time() + (timeout or 1)
  while not predicate() do
    if system.get_time() >= deadline then
      test.fail(message or "timed out waiting for condition", 2)
    end
    coroutine.yield(0.01)
  end
end

local function use_fake_command_git_views(context, backend)
  git_view.open_log = function(project, opts)
    opts = opts or {}
    opts.window = fake_window(2222)
    opts.window_id = 2222
    opts.git_view_opts = { backend = backend or fake_backend }
    return context.original_open_log(project, opts)
  end
end

local function session_views(session)
  local result, seen = {}, {}
  for _, pane in ipairs(panes.ordered()) do
    for _, entry in ipairs(pane.history.entries) do
      local view = entry.view
      if view and view.git_session == session and not seen[view] then
        seen[view] = true
        result[#result + 1] = view
      end
    end
  end
  return result
end

local function buffer_text(buffer)
  return table.concat(buffer.lines or {})
end

local function capture_root_draw_text()
  local text = {}
  local old_draw_text = renderer.draw_text
  local old_draw_text_known_bounds = renderer.draw_text_known_bounds
  local function capture(font, value, ...)
    if type(value) == "string" then text[#text + 1] = value end
  end
  renderer.draw_text = function(font, value, ...)
    capture(font, value, ...)
    return old_draw_text(font, value, ...)
  end
  renderer.draw_text_known_bounds = function(font, value, ...)
    capture(font, value, ...)
    return old_draw_text_known_bounds(font, value, ...)
  end
  local ok, err = pcall(function()
    core.root_panel:update()
    renderer.begin_frame(core.window)
    local drawn, draw_err = pcall(core.root_panel.draw, core.root_panel)
    renderer.end_frame()
    if not drawn then error(draw_err, 0) end
  end)
  renderer.draw_text = old_draw_text
  renderer.draw_text_known_bounds = old_draw_text_known_bounds
  if not ok then error(err, 0) end
  return table.concat(text)
end

test.describe("Git View command", function()
  test.before_each(function(context)
    panes.reset_for_tests()
    context.original_projects = core.projects
    context.original_active_view = core.active_view
    context.original_active_window = core.active_window
    context.original_root_panel = core.root_panel
    context.original_nag_show = core.nag_view.show
    context.original_status_show_message = core.status_bar.show_message
    context.original_set_clipboard = system.set_clipboard
    context.original_open_log = git_view.open_log
    context.original_linewrapping_default = config.plugins.linewrapping.enable_by_default
    context.original_scroll_context_lines = config.scroll_context_lines
    context.original_diff_layout = config.plugins.diffview.layout
    panes.git_sessions = {}
    context.project = { path = "C:/repo" }
  end)

  test.after_each(function(context)
    if context.file_diff then context.file_diff:on_close() end
    if context.file_buffer then context.file_buffer:on_close() end
    panes.reset_for_tests()
    core.projects = context.original_projects
    core.active_view = context.original_active_view
    core.active_window = context.original_active_window
    core.root_panel = context.original_root_panel
    core.nag_view.show = context.original_nag_show
    core.status_bar.show_message = context.original_status_show_message
    system.set_clipboard = context.original_set_clipboard
    git_view.open_log = context.original_open_log
    config.plugins.linewrapping.enable_by_default = context.original_linewrapping_default
    config.scroll_context_lines = context.original_scroll_context_lines
    config.plugins.diffview.layout = context.original_diff_layout
    panes.git_sessions = {}
  end)

  test.test("each Git Log open creates an independent Git session", function(context)
    local first_session, first_view = open_fake_git_view(context.project)
    local second_session, second_view = open_fake_git_view(context.project)

    test.ok(first_session ~= second_session)
    test.ok(first_view ~= second_view)
    test.ok(first_view.model ~= second_view.model)
  end)

  test.test("git:open_log preserves the invoking Pane and creates its own group", function(context)
    local first_session, first_view = open_fake_git_view(context.project)
    local first_pane = panes.pane_for_view(first_view)
    local invoking_pane = panes.split(first_pane, "right", {
      factory = function() return View() end,
      focus = true,
    })
    core.projects = { context.project }
    use_fake_command_git_views(context)

    test.equal(command.perform("git:open_log"), true)

    local opened = panes.active().current_view
    test.not_equal(panes.active().group, invoking_pane.group)
    test.ok(opened ~= first_view)
    test.ok(opened.git_session ~= first_session)
    test.equal(first_pane.current_view, first_view)
  end)

  test.it("warns when file commands target an Untitled Buffer", function()
    local messages = {}
    core.status_bar.show_message = function(_, icon, color, text)
      messages[#messages + 1] = { icon = icon, color = color, text = text }
    end
    core.active_view = Editor(Buffer(nil, nil, true))

    command.perform("git:show_file_history")
    command.perform("git:show_selection_history")
    command.perform("git:open_file_working_tree_diff")

    test.equal(#messages, 3)
    test.ok(messages[1].text:find("File History", 1, true))
    test.ok(messages[2].text:find("Selection History", 1, true))
    test.ok(messages[3].text:find("File Diff", 1, true))
    for _, message in ipairs(messages) do
      test.equal(message.icon, style.log.WARN.icon)
      test.equal(message.color, style.log.WARN.color)
    end
  end)

  test.it("loads usable Diff content without focusing the new tab", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local tab = {
      id = "restored-diff-load",
      kind = "commit_diff",
      title = "Restored Diff",
      closable = true,
      left = "parent",
      right = "commit",
      changed_files = {
        { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" },
      },
      selected_file = 1,
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local backend = log_view.model.backend
    local old_file_at = backend.file_at
    backend.file_at = function(_, revision, path, _, callback)
      callback(revision .. " " .. path .. "\n", nil)
    end
    local ok, err = pcall(function()
      local tab_view = git_view.ensure_tab_view(session, tab, false)
      local comparison = tab_view:ensure_diff_view(tab)
      test.contains(buffer_text(comparison.buffer_view_a.buffer), "parent src/app.lua")
      test.contains(buffer_text(comparison.buffer_view_b.buffer), "commit src/app.lua")
      test.not_equal(panes.active().current_view, tab_view)
    end)
    backend.file_at = old_file_at
    if not ok then error(err, 0) end
  end)

  test.it("opens a file's HEAD comparison directly without presenting Git lists", function(context)
    local root = USERDIR .. PATHSEP .. "direct-file-diff"
    test.ok(common.mkdirp(root .. PATHSEP .. "src"))
    local function git(args)
      local done, result, err
      real_backend.run_git(root, args, {}, function(value, failure)
        result, err, done = value, failure, true
      end)
      wait_until(function() return done end, 10, "Git fixture command did not finish")
      test.not_nil(result, err and err.message)
    end
    local path = root .. PATHSEP .. "src" .. PATHSEP .. "app.lua"
    local function write_text(text)
      local file = assert(io.open(path, "wb"))
      file:write(text)
      file:close()
    end
    git({ "init" })
    git({ "config", "user.email", "anvil@example.test" })
    git({ "config", "user.name", "Anvil Test" })
    write_text("committed\n")
    git({ "add", "src/app.lua" })
    git({ "commit", "-m", "Initial content" })
    write_text("staged\n")
    git({ "add", "src/app.lua" })

    -- The file belongs to a repository below the loaded Project root.
    core.projects = { require("core.project")(USERDIR) }
    local buffer = Buffer(path, path)
    context.file_buffer = buffer
    core.buffer_registry:register(buffer, path)
    buffer:insert(1, 1, "unsaved ")
    local editor = Editor(buffer)
    panes.create { factory = function() return editor end }

    test.ok(command.perform("git:open_file_working_tree_diff"))
    test.equal(panes.active().current_view, editor)
    wait_until(function() return panes.active().current_view.buffer_view_b ~= nil end,
      30, "File Diff did not open")

    local diff = panes.active().current_view
    context.file_diff = diff
    test.equal(buffer_text(diff.buffer_view_a.buffer), "committed\n")
    test.equal(diff.buffer_view_b.buffer, buffer)
    test.equal(buffer_text(diff.buffer_view_b.buffer), "unsaved staged\n")
    for _, pane in ipairs(panes.ordered()) do
      for _, view in ipairs(panes.views(pane)) do
        test.not_ok(view:extends(git_view.View), "File Diff must not open a Git list")
      end
    end
  end)

  test.it("selects the focused nested file when the working-tree Diff loads asynchronously", function(context)
    local target = View()
    target.get_path_target = function() return { path = "C:/repo/src/main/z-current.lua" } end
    core.active_view = target
    core.projects = { context.project }
    local complete_files
    local backend = setmetatable({
      changed_files = function(repo, left, right, opts, callback)
        complete_files = callback
        return { cancel = function() end }
      end,
    }, { __index = fake_backend })
    use_fake_command_git_views(context, backend)
    local performed = command.perform("git:open_working_tree_diff")
    test.ok(performed)
    test.not_nil(complete_files)
    complete_files({
      { status = "modified", old_path = "a.lua", new_path = "a.lua" },
      { status = "modified", old_path = "src/main/z-current.lua", new_path = "src/main/z-current.lua" },
    }, nil)

    local view = panes.active().current_view
    view:update()
    view:update()

    test.equal(core.active_view.git_pane, "file-list")
    local selected = test.not_nil(file_context.view_path_target(core.active_view))
    test.equal(selected.path, common.normalize_path("C:/repo/src/main/z-current.lua"))
  end)

  for _, case in ipairs {
    { name = "no file is focused" },
    { name = "the focused file is outside the repository", path = "C:/elsewhere/app.lua" },
    { name = "the focused file has no Local Changes", path = "C:/repo/unchanged.lua" },
  } do
    test.it("opens the working-tree Diff when " .. case.name, function(context)
      local target = View()
      target.get_path_target = function() return case.path and { path = case.path } end
      core.active_view = target
      core.projects = { context.project }
      use_fake_command_git_views(context, setmetatable({
        changed_files = function(repo, left, right, opts, callback)
          callback({
            { status = "modified", old_path = "root.lua", new_path = "root.lua" },
            { status = "modified", old_path = "src/changed.lua", new_path = "src/changed.lua" },
          })
        end,
      }, { __index = fake_backend }))

      test.ok(command.perform("git:open_working_tree_diff"))

      local view = panes.active().current_view
      view:update()
      test.equal(core.active_view.git_pane, "file-list")
      local selected = test.not_nil(file_context.view_path_target(core.active_view))
      test.equal(selected.path, common.normalize_path("C:/repo/src/changed.lua"))
    end)
  end

  test.test("opening a Git Pane Tab focuses the visible list TextView", function(context)
    local session, view = open_fake_git_view(context.project)
    test.equal(core.active_view.git_owner_view, view)
    test.equal(core.active_view.git_pane, "log-list")
  end)

  test.test("focus gained restores Git Log pane focus from the shell view", function(context)
    local session, view = open_fake_git_view(context.project)
    core.active_view = view
    core.active_window = core.window

    core.on_event("focusgained")

    test.equal(core.active_view.git_owner_view, view)
    test.equal(core.active_view.git_pane, "log-list")
  end)

  test.test("clicking a commit row updates selected commit details", function(context)
    local session, view = open_fake_git_view(context.project)
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 800, 600
    view.model:log_tab().commits = {
      { hash = "a", short_hash = "a", subject = "First" },
      { hash = "b", short_hash = "b", subject = "Second" },
    }
    local second_row_y = view:commit_list_y() + view:row_height()
    view:on_mouse_pressed("left", 10, second_row_y, 1)
    test.equal(view.model:selected_commit().hash, "b")
    test.equal(session.hidden, false)
  end)

  test.it("routes auxiliary mouse navigation before Git pointer input", function(context)
    local root = RootPanel()
    root.position.x, root.position.y = 0, 0
    root.size.x, root.size.y = 1000, 600
    core.root_panel = root

    local first = View()
    local active_pane = panes.create { factory = function() return first end }
    local second = View()
    panes.present(second, { pane = active_pane })

    local git_pane = panes.split(active_pane, "right", {
      factory = function() return Editor(Buffer(nil, nil, true)) end,
      focus = true,
    })
    local _, view = open_fake_git_view(context.project)
    local tab = view.model:log_tab()
    tab.commits = {
      { hash = "a", short_hash = "a", subject = "First", parents = {} },
    }
    tab.selected_commit = 1

    panes.focus(active_pane)
    root:update()
    local x = view.position.x + view.size.x / 2
    local y = view.position.y + view.size.y / 2
    local tab_count = #view.model.tabs

    core.on_event("mousepressed", "x", x, y, 2)
    core.on_event("mousereleased", "x", x, y)

    test.equal(panes.active(), active_pane)
    test.equal(active_pane.current_view, first)
    test.equal(git_pane.current_view, view)
    test.equal(#view.model.tabs, tab_count)

    core.on_event("mousepressed", "y", x, y, 1)
    core.on_event("mousereleased", "y", x, y)

    test.equal(panes.active(), active_pane)
    test.equal(active_pane.current_view, second)
    test.equal(git_pane.current_view, view)
    test.equal(#view.model.tabs, tab_count)
  end)

  test.it("keeps existing commits visible while the Git Log refreshes", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = view.model:log_tab()
    tab.commits = { { hash = "abc", short_hash = "abc", subject = "Existing commit" } }
    tab.loading = true

    view:update_pane_buffers()

    test.ok(view:pane_view("log-list").buffer:get_utf8_line(1):find("Existing commit", 1, true))
  end)

  test.it("shows the repository commit total instead of the loaded page size", function(context)
    local _, view = open_fake_git_view(context.project)
    local tab = view.model:log_tab()
    tab.commits = {}
    for index = 1, 500 do tab.commits[index] = { hash = tostring(index) } end
    tab.has_more = true
    tab.total_commits = 1234

    test.equal(view:log_commit_count_text(tab), "1234 commits")
  end)

  test.it("loads the next Log page when scrolling near the loaded end", function(context)
    local _, view = open_fake_git_view(context.project)
    local tab = view.model:log_tab()
    tab.commits = {}
    for index = 1, 500 do
      tab.commits[index] = { hash = tostring(index), short_hash = tostring(index), subject = "Commit" }
    end
    tab.has_more = true
    tab.next_offset = 500
    local list = view:pane_view("log-list")
    view:update_pane_buffers()
    list.size.y = 200
    list.scroll.y = 500 * view:row_height()
    list.scroll.to.y = list.scroll.y
    view.model.load_more_log = function(model, callback)
      tab.commits[#tab.commits + 1] = {
        hash = "page-501", short_hash = "page-501", subject = "New page commit",
      }
      tab.has_more = false
      if callback then callback(model, nil) end
      return true
    end

    view:update()
    view:update_pane_buffers()

    test.contains(buffer_text(list.buffer), "New page commit")
  end)

  test.it("loads the next File History page near its loaded end", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local tab = {
      id = "history-auto-page",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      commits = {},
      selected_commit = 1,
      has_more = true,
      next_offset = 100,
    }
    for index = 1, 100 do
      tab.commits[index] = { hash = tostring(index), short_hash = tostring(index), subject = "Revision" }
    end
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local history_view = git_view.ensure_tab_view(session, tab, true)
    history_view:update_pane_buffers()
    local list = history_view:pane_view("history-list")
    list.size.y = 200
    list.scroll.y = 100 * history_view:row_height()
    list.scroll.to.y = list.scroll.y
    log_view.model.load_file_history = function(model, candidate, callback)
      candidate.commits[#candidate.commits + 1] = {
        hash = "page-101", short_hash = "page-101", subject = "New history revision",
      }
      candidate.has_more = false
      if callback then callback(model, nil, candidate) end
      return true
    end

    history_view:update()
    history_view:update_pane_buffers()

    test.contains(buffer_text(list.buffer), "New history revision")
  end)

  test.it("keeps File History refreshes invisible when commits are already visible", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "history-test",
      kind = "file_history",
      title = "History: src/app.lua",
      relpath = "src/app.lua",
      commits = { { hash = "abc", short_hash = "abc", subject = "Existing revision" } },
      selected_commit = 1,
      loading = true,
      refreshing = true,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    view.tab_id = tab.id

    view:update_pane_buffers()

    local buffer = view:pane_view("history-list").buffer
    test.ok(buffer:get_utf8_line(1):find("Existing revision", 1, true))
    test.equal((buffer:get_utf8_line(2) or ""):find("Loading", 1, true), nil)
  end)

  test.test("opened Git items become Pane history Views", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-test",
      kind = "commit_diff",
      title = "Diff abc123",
      closable = true,
      changed_files = {},
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)

    test.not_nil(tab_view)
    test.equal(tab_view.tab_id, "diff-test")
    test.equal(panes.active().current_view, tab_view)
    test.equal(#session_views(session), 2)
    test.equal(session.hidden, false)
  end)

  test.test("file history click hit-testing matches rendered rows", function(context)
    local session, view = open_fake_git_view(context.project)
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 800, 600
    local tab = {
      id = "history-test",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      commits = {
        { hash = "a", short_hash = "a", subject = "First" },
        { hash = "b", short_hash = "b", subject = "Second" },
      },
      selected_commit = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local history_view = git_view.ensure_tab_view(session, tab, true)
    history_view.position.x, history_view.position.y = 0, 0
    history_view.size.x, history_view.size.y = 800, 600
    tab.scroll = history_view:row_height()
    history_view:on_mouse_pressed("left", 10, history_view:history_commits_y() - 2, 1)
    test.equal(tab.selected_commit, 1)
    tab.scroll = 0
    history_view:on_mouse_pressed("left", 10, history_view:history_commits_y() + 1, 1)
    test.equal(tab.selected_commit, 1)
    history_view:on_mouse_pressed("left", 10, history_view:history_commits_y() + history_view:row_height() + 1, 1)
    test.equal(tab.selected_commit, 2)
    tab.has_more = true
    tab.scroll = 999999
    history_view:clamp_history_scroll(tab)
    test.ok(tab.scroll < 999999)
    test.equal(session.hidden, false)
  end)

  test.it("persists File History Text View scroll state", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local tab = {
      id = "history-scroll-state",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      commits = {},
      selected_commit = 1,
    }
    for index = 1, 100 do
      tab.commits[index] = { hash = tostring(index), short_hash = tostring(index), subject = "Revision" }
    end
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local history_view = git_view.ensure_tab_view(session, tab, true)
    history_view:update_pane_buffers()
    local list = history_view:pane_view("history-list")
    list.size.y = 100
    core.active_view = list

    list.scroll.y = 250
    list.scroll.to.y = 250
    history_view:update()

    local saved
    for _, item in ipairs(log_view.model:get_state().tabs) do
      if item.id == tab.id then saved = item end
    end
    test.ok(saved.scroll > 0)
  end)

  test.it("refreshes the current Git View when application focus returns", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = view.model:log_tab()
    tab.commits = { { hash = "old", short_hash = "old", subject = "Old commit" } }
    view:update_pane_buffers()
    view.model.refresh_log = function(_, callback)
      tab.commits = { { hash = "new", short_hash = "new", subject = "Refreshed commit" } }
      view:update_pane_buffers()
      if callback then callback(view.model, nil) end
    end
    core.active_view = view:pane_view("log-list")
    core.active_window = core.window

    core.on_event("focuslost")
    core.on_event("focusgained")

    test.contains(buffer_text(view:pane_view("log-list").buffer), "Refreshed commit")
    test.not_ok(buffer_text(view:pane_view("log-list").buffer):find("Old commit", 1, true))
  end)

  test.it("uses the represented file as a File History Path Target", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "history-path-target",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      commits = {},
      selected_commit = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view:update_pane_buffers()

    local target = test.not_nil(file_context.view_path_target(tab_view:pane_view("history-list")))
    test.equal(target.path, common.normalize_path(context.project.path .. PATHSEP .. "src/app.lua"))
    test.is_nil(target.line)
  end)

  test.it("opens File History from a selected Path Target", function(context)
    local session = open_fake_git_view(context.project)
    local target = View()
    target.get_path_target = function()
      return { path = "C:/repo/src/from-tree.lua" }
    end
    core.active_view = target
    use_fake_command_git_views(context)
    local old_lookup = real_backend.repo_for_path_async
    real_backend.repo_for_path_async = function(path, callback)
      callback({ root = "C:/repo", relpath = "src/from-tree.lua" }, nil)
    end

    command.perform("git:show_file_history")
    real_backend.repo_for_path_async = old_lookup

    local opened = panes.active().current_view
    local found = opened:model_tab()
    test.ok(opened.git_session ~= session)
    test.not_nil(found)
    test.equal(found.relpath, "src/from-tree.lua")
  end)

  test.it("opens File History with its Diff View in a separate Pane", function(context)
    local source = View()
    source.get_path_target = function()
      return { path = "C:/repo/src/from-tree.lua" }
    end
    core.active_view = source
    core.projects = { context.project }
    use_fake_command_git_views(context)
    local old_lookup = real_backend.repo_for_path_async
    local old_history = fake_backend.file_history
    local old_file_at = fake_backend.file_at
    real_backend.repo_for_path_async = function(path, callback)
      callback({ root = "C:/repo", relpath = "src/from-tree.lua" }, nil)
    end
    fake_backend.file_history = function(repo, relpath, opts, callback)
      callback({ commits = {
        { hash = "history-commit", short_hash = "history", subject = "History" },
      }, has_more = false }, nil)
      return { cancel = function() end }
    end
    fake_backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(rev .. ":" .. relpath, nil)
      return { cancel = function() end }
    end

    command.perform("git:show_file_history")

    real_backend.repo_for_path_async = old_lookup
    fake_backend.file_history = old_history
    fake_backend.file_at = old_file_at

    local history_view
    for _, pane in ipairs(panes.ordered()) do
      local candidate = pane.current_view
      if candidate and candidate.tab_id and candidate.tab_id ~= "log" then
        history_view = candidate
        break
      end
    end
    test.not_nil(history_view)
    local tab = history_view:model_tab()
    test.equal(tab.kind, "file_history")
    test.not_nil(tab.history_diff_view)
    test.ok(panes.pane_for_view(tab.history_diff_view))
    test.not_equal(panes.pane_for_view(history_view), panes.pane_for_view(tab.history_diff_view))
  end)

  test.it("opens Selection History from a file-backed Diff fragment", function(context)
    local session = open_fake_git_view(context.project)
    local source = Buffer("src/source.lua", "C:/repo/src/source.lua", true)
    source:insert(1, 1, "before\nselected\nafter")
    local diff = diffview.open({
      contents = {
        diffview.content.text("old"),
        diffview.content.fragment(source, 2, 1, 2, 9),
      },
    }, true)
    core.active_view = diff.buffer_view_b
    diff.buffer_view_b:with_selection_state(function()
      diff.buffer_view_b.buffer:set_selection(1, 1, 1, 5)
    end)
    use_fake_command_git_views(context)
    local old_lookup = real_backend.repo_for_path_async
    real_backend.repo_for_path_async = function(path, callback)
      callback({ root = "C:/repo", relpath = "src/source.lua" }, nil)
    end

    command.perform("git:show_selection_history")
    real_backend.repo_for_path_async = old_lookup

    local opened = panes.active().current_view
    local found = opened:model_tab()
    test.ok(opened.git_session ~= session)
    test.not_nil(found)
    test.equal(found.relpath, "src/source.lua")
    test.equal(found.history_context.start_line, 2)
    test.equal(found.history_context.end_line, 2)
    diff:dispose_integrations()
    diff:dispose_owned_buffers()
    source:on_close()
  end)

  test.test("selecting a history commit updates its separate Diff View", function(context)
    local session, view = open_fake_git_view(context.project)
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 800, 600
    local file_at_calls = 0
    view.model.repo = { root = "C:/repo" }
    view.model.backend = {
      WORKING_TREE = real_backend.WORKING_TREE,
      EMPTY_TREE = real_backend.EMPTY_TREE,
      diff_endpoint_for_commit = real_backend.diff_endpoint_for_commit,
      file_at = function(repo, rev, relpath, opts, callback)
        file_at_calls = file_at_calls + 1
        callback(rev .. ":" .. relpath, nil)
        return { cancel = function() end }
      end,
    }
    local tab = {
      id = "history-selection-test",
      kind = "file_history",
      title = "History: src/app.lua:1-1",
      closable = true,
      relpath = "src/app.lua",
      history_context = { type = "selection", start_line = 1, end_line = 1 },
      commits = {
        { hash = "a", short_hash = "a", subject = "First", parents = {} },
        { hash = "b", short_hash = "b", subject = "Second", parents = {} },
      },
      selected_commit = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local history_view = git_view.ensure_tab_view(session, tab, true)
    history_view.position.x, history_view.position.y = 0, 0
    history_view.size.x, history_view.size.y = 800, 600
    tab.preview_left_text = "a:src/app.lua"
    tab.preview_right_text = "a:src/app.lua"
    tab.preview_left_name = "a:src/app.lua"
    tab.preview_right_name = "a:src/app.lua"
    tab.preview_generation_value = 1
    history_view:focus_pane_view("history-list")
    test.ok(command.perform("core:activate_point_of_interest"))
    local initial_diff = test.not_nil(tab.history_diff_view)
    local history_pane = panes.pane_for_view(history_view)
    local diff_pane = panes.pane_for_view(initial_diff)
    test.ok(history_pane ~= diff_pane)
    panes.focus(history_pane)
    history_view:focus_pane_view("history-list")
    history_view:update()
    local list = history_view:pane_view("history-list")
    list.size.x, list.size.y = style.code_font:get_width("a"), 600
    test.equal(core.active_view, list)
    test.equal(list.buffer:get_selection(), 1)
    test.equal(list.git_commit_line_meta[1].text, "a  First")
    list.scroll.y, list.scroll.to.y = 0, 0
    test.equal(history_view:history_overflow_label(list), "a  First")
    list.size.x = 800
    test.equal(history_view:history_overflow_label(list), nil)
    test.ok(command.perform("core:activate_point_of_interest"))
    test.equal(panes.active(), diff_pane)
    test.equal(diff_pane.current_view, initial_diff)
    test.equal(core.active_view, initial_diff:get_focus_view())
    list.size.x = style.code_font:get_width("a")
    test.equal(history_view:history_overflow_label(list), nil)
    local _, split = layout.find(history_pane.group.root, history_pane)
    test.ok(split.ratio * 800 < style.code_font:get_width("00000000000000000000") + style.padding.x * 5)
    file_at_calls = 0

    history_view:on_mouse_pressed("left", 10, history_view:history_commits_y() + history_view:row_height() + 1, 1)
    history_view:update()

    test.equal(tab.selected_commit, 2)
    test.equal(file_at_calls, 1)
    test.equal(tab.preview_right_text, "b:src/app.lua")
    test.equal(initial_diff, tab.history_diff_view)
    test.not_nil(tab.history_diff_view_pending)
    initial_diff.buffer_view_a:set_wrapping_enabled(false)
    initial_diff.buffer_view_b:set_wrapping_enabled(true)
    initial_diff.unified_view:set_wrapping_enabled(true)
    wait_until(function()
      history_view:update()
      return tab.history_diff_view ~= initial_diff
    end, 1, "history Diff View did not finish refreshing")
    test.equal(tab.history_diff_view.buffer_view_a:is_wrapping_enabled(), false)
    test.equal(tab.history_diff_view.buffer_view_b:is_wrapping_enabled(), true)
    test.equal(tab.history_diff_view.unified_view:is_wrapping_enabled(), true)
    test.not_nil(panes.pane_for_view(tab.history_diff_view))

    local preview = tab.history_diff_view
    history_view.model:load_history_preview(tab)
    wait_until(function()
      history_view:update()
      return not tab.history_diff_view_pending
    end, 1, "unchanged history preview did not settle")
    test.equal(tab.history_diff_view, preview)

    local tab_count = #view.model.tabs
    history_view:on_mouse_pressed(
      "left", 10,
      history_view:history_commits_y() + history_view:row_height() + 1,
      2
    )
    test.equal(#view.model.tabs, tab_count)

  end)

  test.test("a history Diff View behind another View refreshes only when shown again", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model.repo = { root = "C:/repo" }
    view.model.backend = {
      WORKING_TREE = real_backend.WORKING_TREE,
      EMPTY_TREE = real_backend.EMPTY_TREE,
      diff_endpoint_for_commit = real_backend.diff_endpoint_for_commit,
      file_at = function(_, rev, relpath, _, callback)
        callback(rev .. ":" .. relpath, nil)
        return { cancel = function() end }
      end,
    }
    local tab = {
      id = "history-hidden-refresh-test",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      commits = { { hash = "a", short_hash = "a", subject = "First", parents = {} } },
      selected_commit = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local history_view = git_view.ensure_tab_view(session, tab, true)
    tab.preview_left_text, tab.preview_right_text = "old", "new"
    tab.preview_left_name, tab.preview_right_name = "left", "right"
    tab.preview_generation_value = 1
    local initial_diff = test.not_nil(history_view:open_history_diff_view(tab))
    initial_diff.buffer_view_a:set_wrapping_enabled(true)
    initial_diff.buffer_view_b:set_wrapping_enabled(true)
    local diff_pane = panes.pane_for_view(initial_diff)
    local editor = Editor(Buffer(nil, nil, true))
    test.ok(panes.place(function() return editor end, { pane = diff_pane, placement = "current" }))

    tab.preview_right_text = "newer"
    tab.preview_generation_value = 2
    local deadline = system.get_time() + 0.5
    while system.get_time() < deadline do
      history_view:update()
      coroutine.yield(0.01)
    end
    test.equal(diff_pane.current_view, editor)
    test.equal(tab.history_diff_view, initial_diff)

    panes.back(diff_pane)
    test.equal(diff_pane.current_view, initial_diff)
    wait_until(function()
      history_view:update()
      return tab.history_diff_view ~= initial_diff
    end, 1, "history Diff View did not refresh after it was shown again")
    test.equal(tab.history_diff_view.buffer_view_a:is_wrapping_enabled(), true)
    test.equal(tab.history_diff_view.buffer_view_b:is_wrapping_enabled(), true)
    test.equal(diff_pane.current_view, tab.history_diff_view)
  end)

  test.it("commit diff file list renders changed files as a project-relative tree", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-tree",
      kind = "commit_diff",
      title = "Diff tree",
      closable = true,
      changed_files = {
        { status = "modified", old_path = "src/main/App.kt", new_path = "src/main/App.kt", size = 1536, stat = { additions = 2, deletions = 44 } },
        { status = "deleted", old_path = "README.md", new_path = "README.md", stat = { additions = 0, deletions = 5 } },
        { status = "added", old_path = "src/main/Util.kt", new_path = "src/main/Util.kt", stat = { additions = 3, deletions = 0 } },
      },
      selected_file = 3,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)

    tab_view:update_pane_buffers()
    local list = tab_view:pane_view("file-list")
    test.ok(list:extends(path_tree.View))
    test.equal(list.buffer.lines[1], "src/main/\n")
    test.equal(list.buffer.lines[2], "\tApp.kt\n")
    test.equal(list.buffer.lines[3], "\tUtil.kt\n")
    test.equal(list.buffer.lines[4], "README.md\n")
    test.equal(list.git_file_line_to_index[2], 1)
    test.equal(list.git_file_line_to_index[3], 3)
    test.equal(list.git_file_index_to_line[3], 3)
    test.equal(list.git_file_index_to_line[2], 4)
    test.equal(list.buffer:get_selection(), 3)
    local hint = list:get_line_hint(2)
    test.equal(hint[1].text, "+2")
    test.equal(hint[2].text, " −44")
    test.equal(hint[3].text, "    2K")
    local folder_hint = list:get_line_hint(1)
    test.equal(folder_hint[3].text, "      ")

    core.active_view = list
    list.buffer:set_selection(1, 1)
    tab_view:sync_selection_from_pane()
    test.equal(tab.selected_file, 3)
    list.buffer:set_selection(2, 1)
    tab_view:sync_selection_from_pane()
    test.equal(tab.selected_file, 1)

    list.buffer:set_selection(1, 1)
    test.equal(command.perform("git:activate_selected_row"), true)
    test.equal(list.buffer.lines[2], "README.md\n")
    test.equal(list.buffer.lines[3], nil)
    test.equal(tab.selected_file, 1)
    test.equal(command.perform("git:activate_selected_row"), true)
    test.equal(list.buffer.lines[2], "\tApp.kt\n")
    test.equal(list.buffer.lines[3], "\tUtil.kt\n")

    tab_view:select_relative(1)
    test.equal(tab.selected_file, 3)
    test.equal(list.buffer:get_selection(), 3)
    tab_view:select_relative(1)
    test.equal(tab.selected_file, 2)
    test.equal(list.buffer:get_selection(), 4)

    view.model:log_tab().commits = {
      { hash = "tree", subject = "Tree", changed_files = tab.changed_files, changed_files_loaded = true },
    }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()
    local details = view:pane_view("details")
    test.ok(details:extends(path_tree.View))
    test.same(details.path_tree:lines(), list.path_tree:lines())
  end)

  test.it("uses changed-file rows as Git Path Targets", function(context)
    local session, view = open_fake_git_view(context.project)
    local changed = { status = "modified", old_path = "src/App.kt", new_path = "src/App.kt" }
    local tab = {
      id = "diff-path-target",
      kind = "commit_diff",
      title = "Diff Path Target",
      closable = true,
      changed_files = { changed },
      selected_file = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view:update_pane_buffers()
    local list = tab_view:pane_view("file-list")
    list.buffer:set_selection(list.path_tree:line_for_record(1), 1)

    view.model:log_tab().commits = {
      { hash = "target", subject = "Target", changed_files = { changed }, changed_files_loaded = true },
    }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()
    local details = view:pane_view("details")
    details.buffer:set_selection(details.path_tree_line_offset + details.path_tree:line_for_record(1), 1)

    local expected = common.normalize_path(context.project.path .. PATHSEP .. "src/App.kt")
    test.equal(test.not_nil(file_context.view_path_target(list)).path, expected)
    test.equal(test.not_nil(file_context.view_path_target(details)).path, expected)
  end)

  test.it("keeps an inactive list caret on the collapsed ancestor of its selected file", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-collapsed-selection",
      kind = "commit_diff",
      title = "Diff collapsed selection",
      closable = true,
      changed_files = {
        { status = "modified", old_path = "README.md", new_path = "README.md" },
        { status = "modified", old_path = "src/main/App.kt", new_path = "src/main/App.kt" },
      },
      selected_file = 2,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view:update_pane_buffers()
    local list = tab_view:pane_view("file-list")
    core.active_view = list
    list.buffer:set_selection(1, 1)

    test.equal(command.perform("git:activate_selected_row"), true)
    test.equal(tab.selected_file, 2)
    test.equal(list.buffer.lines[1], "src/main/\n")
    test.equal(list.buffer.lines[2], "README.md\n")

    core.active_view = tab_view
    tab_view:update_pane_buffers()
    test.equal(list.buffer:get_selection(), 1)
  end)

  test.it("opens the first visible changed file directly from a Git Log row", function(context)
    local session, view = open_fake_git_view(context.project)
    local commit = {
      hash = "log-row-file",
      subject = "Log row file",
      parents = { "log-row-parent" },
    }
    local files = {
      { status = "modified", old_path = "MainScreen.kt", new_path = "MainScreen.kt" },
      { status = "modified", old_path = "src/AlmacenPendientesScreen.kt", new_path = "src/AlmacenPendientesScreen.kt" },
    }
    local backend = {}
    for key, value in pairs(fake_backend) do backend[key] = value end
    backend.changed_files = function(repo, left, right, opts, callback)
      callback(files, nil)
      return { cancel = function() end }
    end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(rev .. ":" .. relpath .. "\n", nil)
      return { cancel = function() end }
    end
    view.model.backend = backend
    view.model:log_tab().commits = { commit }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()

    local log_list = view:pane_view("log-list")
    core.active_view = log_list
    log_list.buffer:set_selection(1, 1)
    test.not_nil(log_list:get_point_of_interest_at(1))

    test.equal(command.perform("core:activate_point_of_interest"), true)
    test.not_equal(panes.active().current_view, view)
    test.not_nil(panes.active().current_view.buffer_view_a)
    test.not_nil(panes.active().current_view.buffer_view_b)
    test.equal(panes.active().current_view.buffer_view_a.buffer:get_utf8_line(1),
      "log-row-parent:src/AlmacenPendientesScreen.kt\n")
  end)

  test.it("keeps folder collapse state with its commit when changed-file data is shared", function(context)
    local session, view = open_fake_git_view(context.project)
    local files = {
      { status = "modified", old_path = "src/App.kt", new_path = "src/App.kt" },
      { status = "modified", old_path = "src/Util.kt", new_path = "src/Util.kt" },
    }
    local first = {
      hash = "first-shared-tree",
      subject = "First",
      changed_files = files,
      changed_files_loaded = true,
    }
    local second = {
      hash = "second-shared-tree",
      subject = "Second",
      changed_files = files,
      changed_files_loaded = true,
    }
    local log = view.model:log_tab()
    log.commits = { first, second }
    log.selected_commit = 1
    view:update_pane_buffers()

    local details = view:pane_view("details")
    local folder_line = details.path_tree_line_offset + details.path_tree:line_for_path("src", "dir")
    test.equal(view:toggle_details_tree_folder(details, folder_line), true)
    test.equal(details.path_tree:is_expanded("src"), false)

    -- The Git Log list owns the selected commit.
    local list = view:pane_view("log-list")
    core.active_view = list
    list.buffer:set_selection(2, 1)
    view:sync_selection_from_pane()
    view:update_pane_buffers()

    test.equal(log.selected_commit, 2)
    test.equal(details.path_tree:is_expanded("src"), true)
  end)

  test.it("opens a file comparison directly from Git Log details", function(context)
    local session, view = open_fake_git_view(context.project)
    local commit = {
      hash = "details-tree",
      subject = "Details tree",
      parents = { "details-parent" },
      changed_files_loaded = true,
      changed_files = {
        { status = "modified", old_path = "src/App.kt", new_path = "src/App.kt" },
        { status = "deleted", old_path = "README.md", new_path = nil },
        { status = "added", old_path = nil, new_path = "src/Util.kt" },
      },
    }
    local backend = {}
    for key, value in pairs(fake_backend) do backend[key] = value end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(rev .. ":" .. relpath .. "\n", nil)
      return { cancel = function() end }
    end
    view.model.backend = backend
    view.model:log_tab().commits = { commit }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()

    local details = view:pane_view("details")
    details.position.x, details.position.y = 0, 0
    details.size.x, details.size.y = 400, 300
    core.active_view = details
    -- Folder rows are not selectable, so a click toggles them.
    local function click_folder()
      local folder_line = details.path_tree_line_offset + details.path_tree:line_for_path("src", "dir")
      local x, y = details:get_line_screen_position(folder_line, 1)
      x = x + math.max(1, details:get_font():get_width("s") / 2)
      y = y + details:get_line_height() / 2
      test.ok(view:on_mouse_pressed("left", x, y, 1))
      test.ok(view:on_mouse_released("left", x, y))
      view:update_pane_buffers()
    end
    click_folder()
    test.equal(details.path_tree:is_expanded("src"), false)
    test.equal(details.path_tree:line_for_record(3), nil)
    click_folder()
    test.equal(details.path_tree:is_expanded("src"), true)

    local line = details.path_tree_line_offset + details.path_tree:line_for_record(3)
    details.buffer:set_selection(line, 1)
    test.not_nil(details:get_point_of_interest_at(line))

    test.equal(command.perform("core:activate_point_of_interest"), true)
    test.equal(panes.pane_for_view(view).current_view, view)
    test.not_equal(panes.active().group, panes.pane_for_view(view).group)
    local opened
    for _, candidate in ipairs(view.model.tabs) do
      if candidate.kind == "commit_diff" then opened = candidate end
    end
    test.not_nil(opened)
    test.equal(opened.kind, "commit_diff")
    test.equal(opened.selected_file_path, "src/Util.kt")
    test.equal(opened.selected_file, 3)
    test.not_nil(panes.active().current_view.buffer_view_a)
    test.not_nil(panes.active().current_view.buffer_view_b)
    test.equal(panes.active().current_view.buffer_view_b.buffer:get_utf8_line(1), "details-tree:src/Util.kt\n")
  end)

  test.it("invalidates embedded Path Tree layout when Git details rows are replaced", function(context)
    local session, view = open_fake_git_view(context.project)
    local long_name = string.rep("i", 260) .. ".txt"
    local commit = {
      hash = "details-layout",
      subject = "Details layout",
      parents = {},
      changed_files_loaded = true,
      changed_files = {
        { status = "modified", old_path = "a/b/" .. long_name, new_path = "a/b/" .. long_name },
      },
    }
    view.model:log_tab().commits = { commit }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()
    local details = view:pane_view("details")
    local line = details.path_tree_line_offset + details.path_tree:line_for_record(1)
    local before = details:get_col_x_offset(line, 100)
    local before_revision = details.buffer.text_revision

    commit.changed_files = {
      { status = "modified", old_path = "a/x.txt", new_path = "a/x.txt" },
      { status = "modified", old_path = long_name, new_path = long_name },
    }
    view:update_pane_buffers()
    local after = details:get_col_x_offset(line, 100)

    test.not_equal(before, after)
    test.ok(details.buffer.text_revision > before_revision)
  end)

  test.test("opens a standalone comparison and restores its source", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-focus",
      kind = "commit_diff",
      title = "Diff abc123",
      closable = true,
      changed_files = { { status = "modified", old_path = "a.lua", new_path = "a.lua" } },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    core.active_view = tab_view

    test.equal(command.perform("git:focus_diff_pane"), true)
    test.equal(core.active_view.git_owner_view, nil)
    test.not_nil(panes.active().current_view.buffer_view_a)
    git_view.ensure_tab_view(session, tab, true)
    test.equal(core.active_view.git_owner_view, tab_view)
    git_view.sync_tab_views(session)
    test.equal(core.active_view.git_owner_view, tab_view)
    test.equal(command.perform("git:focus_list_pane"), true)
    test.equal(core.active_view.git_owner_view, tab_view)
    test.equal(core.active_view.git_pane, "file-list")
  end)

  test.it("preserves Diff Side scroll when changed content replaces the viewer", function(context)
    local _, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-scroll-reload",
      kind = "commit_diff",
      title = "Diff scroll reload",
      closable = true,
      changed_files = { { status = "modified", old_path = "a.lua", new_path = "a.lua" } },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    local first = view:ensure_diff_view(tab)
    first.buffer_view_a.scroll.x, first.buffer_view_a.scroll.to.x = 24, 28
    first.buffer_view_a.scroll.y, first.buffer_view_a.scroll.to.y = 320, 324
    first.buffer_view_b.scroll.x, first.buffer_view_b.scroll.to.x = 12, 16
    first.buffer_view_b.scroll.y, first.buffer_view_b.scroll.to.y = 320, 324

    tab.left_text = "replaced old\n"
    tab.right_text = "replaced new\n"
    tab.diff_generation = 2
    local replacement = view:ensure_diff_view(tab)

    test.ok(replacement ~= first)
    test.same(replacement.buffer_view_a.scroll, { x = 24, y = 320, to = { x = 28, y = 324 } })
    test.same(replacement.buffer_view_b.scroll, { x = 12, y = 320, to = { x = 16, y = 324 } })
    test.equal(replacement.pending_first_change_reveal, false)
    replacement:dispose_integrations()
    replacement:dispose_owned_buffers()
  end)

  test.it("keeps an attached Diff Side selection and scroll after identical refresh", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local left_lines, right_lines = {}, {}
    for line = 1, 80 do
      left_lines[line] = "line " .. line
      right_lines[line] = line == 60 and "changed line 60" or left_lines[line]
    end
    local left_text = table.concat(left_lines, "\n") .. "\n"
    local right_text = table.concat(right_lines, "\n") .. "\n"
    local tab = {
      id = "diff-identical-refresh",
      kind = "commit_diff",
      title = "Identical Diff Refresh",
      closable = true,
      left = "parent",
      right = "commit",
      changed_files = {
        { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" },
      },
      selected_file = 1,
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local backend = session.git_model.backend
    local old_file_at = backend.file_at
    backend.file_at = function(_, revision, _, _, callback)
      callback(revision == "parent" and left_text or right_text, nil)
    end

    local ok, err = pcall(function()
      test.ok(session.git_model:load_selected_diff_file(tab))
      local source = git_view.ensure_tab_view(session, tab, true)
      local comparison = source:ensure_diff_view(tab)
      require("plugins.git.comparison").attach(
        comparison, source, tab, source:pane_view("file-list")
      )
      local pane = test.not_nil(panes.pane_for_view(source))
      panes.present(comparison, { pane = pane, focus = true })
      comparison.size.x, comparison.size.y = 800, 500
      wait_until(function()
        comparison:update()
        return comparison.diff_model ~= nil and comparison.updater_idx == nil
      end, 5, "the Diff View did not finish computing")

      local side = comparison.buffer_view_b
      side.buffer:set_selection(60, 6)
      side:scroll_to_line(60, false, true)
      comparison:update()
      local before_line, before_col = side.buffer:get_selection()
      local _, before_y = side:get_line_screen_position(60)
      local before_scroll = side.scroll.y
      test.same({ before_line, before_col }, { 60, 6 })
      test.ok(before_scroll > 0, "the selected line did not scroll into view")

      test.ok(session.git_model:load_selected_diff_file(tab))
      local refreshed = source:ensure_diff_view(tab)
      panes.present(refreshed, { pane = pane, focus = true })
      refreshed:update()
      local refreshed_side = refreshed.buffer_view_b
      local after_line, after_col = refreshed_side.buffer:get_selection()
      local _, after_y = refreshed_side:get_line_screen_position(60)
      test.same({ after_line, after_col }, { 60, 6 })
      test.near(after_y, before_y, 1, "the selected line moved after identical refresh")
      test.near(refreshed_side.scroll.y, before_scroll, 1,
        "the Diff Side scroll moved after identical refresh")
    end)
    backend.file_at = old_file_at
    if not ok then error(err, 0) end
  end)

  test.it("reveals the first change when another Git file opens", function(context)
    config.plugins.diffview.layout = "side-by-side"
    local _, view = open_fake_git_view(context.project)
    local first_file = { status = "modified", old_path = "first.lua", new_path = "first.lua" }
    local second_file = { status = "modified", old_path = "second.lua", new_path = "second.lua" }
    local tab = {
      id = "diff-file-reveal",
      kind = "commit_diff",
      title = "Diff file reveal",
      closable = true,
      changed_files = { first_file, second_file },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "first.lua",
      right_name = "first.lua",
      diff_generation = 1,
    }
    local first = view:ensure_diff_view(tab)
    first.buffer_view_a.scroll.y, first.buffer_view_a.scroll.to.y = 320, 320
    first.buffer_view_b.scroll.y, first.buffer_view_b.scroll.to.y = 320, 320

    local prefix = {}
    for i = 1, 40 do prefix[i] = "unchanged " .. i end
    tab.selected_file = 2
    tab.selected_file_path = "second.lua"
    tab.left_text = table.concat(prefix, "\n") .. "\nold value\n"
    tab.right_text = table.concat(prefix, "\n") .. "\nnew value\n"
    tab.left_name = "second.lua"
    tab.right_name = "second.lua"
    tab.diff_generation = 2
    local replacement = view:ensure_diff_view(tab)
    replacement.position.x, replacement.position.y = 0, 0
    replacement.size.x, replacement.size.y = 800, 200
    wait_until(function() return replacement.updater_idx == nil end, 1, "expected diff computation to finish")
    replacement:update()

    test.equal(replacement.buffer_view_b.buffer:get_selection(), 41)
    test.ok(replacement.buffer_view_b.scroll.to.y > 0)
    replacement:dispose_integrations()
    replacement:dispose_owned_buffers()
  end)

  test.it("uses old and new paths for renamed Git Diff Sides", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-side-path-targets",
      kind = "commit_diff",
      title = "Renamed Diff",
      closable = true,
      changed_files = {
        { status = "renamed", old_path = "src/old.lua", new_path = "src/new.lua" },
      },
      selected_file = 1,
      left_text = "old one\nold two\n",
      right_text = "new one\nnew two\n",
      left_name = "src/old.lua",
      right_name = "src/new.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    local diff = tab_view:ensure_diff_view(tab)
    diff.buffer_view_b:with_selection_state(function()
      diff.buffer_view_b.buffer:set_selection(2, 1)
    end)

    local left = test.not_nil(file_context.view_path_target(diff.buffer_view_a))
    local right = test.not_nil(file_context.view_path_target(diff.buffer_view_b))
    test.equal(left.path, common.normalize_path(context.project.path .. PATHSEP .. "src/old.lua"))
    test.equal(right.path, common.normalize_path(context.project.path .. PATHSEP .. "src/new.lua"))
    test.equal(left.line, 2)
    test.equal(right.line, 2)

    local copied
    system.set_clipboard = function(text) copied = text end
    core.active_view = diff.buffer_view_b
    test.ok(command.perform("editor:copy_absolute_filepath_with_line"))
    test.equal(copied, right.path .. ":2")
  end)

  test.it("focuses the standalone comparison rather than a source sub-area", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-caret",
      kind = "commit_diff",
      title = "Diff caret",
      closable = true,
      changed_files = { { status = "modified", old_path = "a.lua", new_path = "a.lua" } },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view.position.x, tab_view.position.y = 0, 0
    tab_view.size.x, tab_view.size.y = 800, 600

    test.equal(command.perform("git:focus_diff_pane"), true)
    local diff = panes.active().current_view
    local buffer_view = diff.buffer_view_b
    test.equal(core.active_view, buffer_view)
    test.equal(core.active_view.git_owner_view, nil)
  end)

  test.it("uses the canonical editable Buffer for a working-tree Diff Side", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model.repo = { root = "C:/repo" }
    local path = common.normalize_path("C:/repo/src/app.lua")
    local buffer = Buffer("src/app.lua", path, true)
    buffer:insert(1, 1, "unsaved current")
    core.buffer_registry:register(buffer, path)
    local tab = {
      id = "working-buffer",
      kind = "commit_diff",
      title = "Working Diff",
      left = "HEAD",
      right = real_backend.WORKING_TREE,
      changed_files = { { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } },
      selected_file = 1,
      left_text = "committed\n",
      right_text = "",
      right_current_path = "src/app.lua",
      left_name = "src/app.lua",
      right_name = "src/app.lua",
      diff_generation = 1,
    }
    local diff = view:ensure_diff_view(tab)

    test.equal(diff.buffer_view_b.buffer, buffer)
    test.equal(table.concat(diff.buffer_view_b.buffer.lines), "unsaved current\n")
    diff.buffer_view_b:on_text_input("edited ")
    test.equal(table.concat(buffer.lines), "edited unsaved current\n")
    buffer:on_close()
  end)

  test.it("uses an Image Comparison View for binary image revisions", function(context)
    local _, view = open_fake_git_view(context.project)
    view.position.y = 40
    local image_path = DATADIR .. PATHSEP .. "core" .. PATHSEP
      .. "assets" .. PATHSEP .. "wallpaper.jpg"
    local tab = {
      id = "image-comparison",
      kind = "commit_diff",
      title = "Image comparison",
      changed_files = {
        { status = "modified", old_path = "before.jpg", new_path = "after.jpg", binary = true },
      },
      selected_file = 1,
      left_name = "before.jpg",
      right_name = "after.jpg",
      non_text = { kind = "binary", message = "Binary file changed" },
      binary_paths = { left = image_path, right = image_path },
      binary_generation_value = 1,
    }

    local list = view:layout_diff_tab(tab, 0)
    local comparison = view:ensure_image_comparison_view(tab)

    test.equal(tostring(comparison), "ImageComparisonView")
    test.equal(list.position.y, view.position.y)
    test.not_nil(comparison.left_view.image)
    test.not_nil(comparison.right_view.image)
    test.equal(comparison.left_title, "Before — before.jpg")
    test.equal(comparison.right_title, "After — after.jpg")
    test.equal(tab.diff_view, nil)
  end)

  test.it("uses remote POIs to continue into the next changed file", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model.repo = { root = "C:/repo" }
    local tab = {
      id = "cross-file-navigation",
      kind = "commit_diff",
      title = "Diff",
      left = "parent",
      right = "commit",
      changed_files = {
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
      },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local source = git_view.ensure_tab_view(session, tab, true)
    require("core.poi").set_remote_source(source:pane_view("file-list"))
    test.ok(command.perform("core:next_remote_point_of_interest"))
    test.equal(tab.selected_file, 1)
    test.ok(command.perform("core:next_remote_point_of_interest"))
    test.equal(tab.selected_file, 2)
  end)

  test.test("opening Git keeps a dirty Untitled Editor without a close question", function(context)
    local buffer = Buffer(nil, nil, true)
    buffer.intellij_untitled = true
    buffer.intellij_untitled_name = "Untitled-Git-Open"
    buffer:insert(1, 1, "keep me")
    local untitled_pane = panes.create { factory = function() return Editor(buffer) end }
    local editor = untitled_pane.current_view
    local _, git_log = open_fake_git_view(context.project)
    test.not_ok(core.nag_view.visible)
    test.equal(buffer_text(buffer), "keep me\n")
    test.equal(untitled_pane.current_view, editor)
    test.not_equal(panes.pane_for_view(git_log), untitled_pane)
    test.equal(core.active_view, git_log:get_focus_view())
  end)

  test.it("keeps only the changed-file tree in the commit source", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-update",
      kind = "commit_diff",
      title = "Diff update",
      closable = true,
      changed_files = {
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
      },
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view.position.x, tab_view.position.y = 0, 0
    tab_view.size.x, tab_view.size.y = 800, 600
    tab_view:update()
    test.same(tab_view:get_surface_focus_targets(), { tab_view:pane_view("file-list") })
    test.equal(tab.diff_view, nil)
  end)

  test.it("keeps the previous Diff rendered while the next file loads", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local root = core.root_panel
    local root_rect = {
      root.position.x, root.position.y, root.size.x, root.size.y,
    }
    root.size.x, root.size.y = 1000, 700
    local tab = {
      id = "diff-loading-presentation",
      kind = "commit_diff",
      title = "Diff loading presentation",
      closable = true,
      left = "parent",
      right = "commit",
      changed_files = {
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
      },
      selected_file = 1,
      left_text = "old a\n",
      right_text = "new a\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local backend = session.git_model.backend
    local old_file_at = backend.file_at
    backend.file_at = function(_, revision, path, _, callback)
      callback(revision .. " " .. path .. "\n", nil)
    end
    local pending = {}
    local ok, err = pcall(function()
      local source = git_view.ensure_tab_view(session, tab, true)
      local source_pane = test.not_nil(panes.pane_for_view(source))
      local split_pane = panes.split(source_pane, "right", {
        factory = function() return View() end, focus = false,
      })
      local points = source:changed_file_points()
      test.not_nil(points[1])
      test.not_nil(points[2])
      test.ok(source:open_changed_file(points[1], { pane = split_pane }))
      test.equal(tab.right_text, "commit a.lua\n")
      local function find_comparison(text)
        for _, pane in ipairs(panes.ordered()) do
          local current = pane.current_view
          if current and current.buffer_view_b
              and buffer_text(current.buffer_view_b.buffer):find(text, 1, true) then
            return pane, current
          end
        end
      end
      wait_until(function()
        return find_comparison("commit a.lua") ~= nil
      end, 3, "the first Diff View did not open")
      local destination, previous = find_comparison("commit a.lua")
      panes.focus(destination)
      root:update()
      test.equal(panes.visible_group(), destination.group)
      test.ok(root:contains_view(previous), "the comparison is not in the Root Panel")
      test.ok(previous.buffer_view_b.size.x > 0 and previous.buffer_view_b.size.y > 0,
        "the comparison's right side has no visible area")
      wait_until(function()
        root:update()
        return destination.current_view == previous and previous.diff_model
          and not previous.pending_first_change_reveal
      end, 3, "the first Diff View did not finish its update")
      local initial_text = capture_root_draw_text()
      test.contains(initial_text, "commit a.lua", initial_text)

      backend.file_at = function(_, revision, path, _, callback)
        pending[#pending + 1] = { revision = revision, path = path, callback = callback }
        return { cancel = function() end }
      end
      test.ok(source:open_changed_file(points[2], { pane = destination }))
      wait_until(function() return #pending == 2 end, 3,
        "the next file comparison did not reach the backend")
      test.equal(destination.current_view, previous)
      local loading_text = capture_root_draw_text()
      test.contains(loading_text, "commit a.lua", loading_text)
      test.not_ok(loading_text:find("commit b.lua", 1, true), loading_text)

      for _, request in ipairs(pending) do
        request.callback(request.revision .. " " .. request.path .. "\n", nil)
      end
      wait_until(function()
        root:update()
        local pane, view = find_comparison("commit b.lua")
        return pane == destination and view.diff_model
          and not view.pending_first_change_reveal
      end, 3, "the next file comparison did not open")
      local loaded_pane = find_comparison("commit b.lua")
      test.equal(loaded_pane, destination)
      local loaded_text = capture_root_draw_text()
      test.contains(loaded_text, "commit b.lua", loaded_text)
      test.not_ok(loaded_text:find("commit a.lua", 1, true), loaded_text)
    end)
    backend.file_at = old_file_at
    root.position.x, root.position.y = root_rect[1], root_rect[2]
    root.size.x, root.size.y = root_rect[3], root_rect[4]
    root:update_layout()
    if not ok then error(err, 0) end
  end)

  test.it("keeps Git Log pane TextViews unwrapped", function(context)
    config.plugins.linewrapping.enable_by_default = true
    local session, view = open_fake_git_view(context.project)
    view:update_pane_buffers()
    local list = view:pane_view("log-list")
    local details = view:pane_view("details")
    test.equal(list:is_wrapping_enabled(), false)
    test.equal(details:is_wrapping_enabled(), false)
  end)

  test.it("uses the rendered Git commit fonts for caret geometry", function(context)
    local _, view = open_fake_git_view(context.project)
    local commit = { hash = "abcdef0", short_hash = "abcdef0", subject = "Variable width subject" }
    view.model:log_tab().commits = { commit }
    view:update_pane_buffers()
    local list = view:pane_view("log-list")
    local line = list.buffer.lines[1]:gsub("\n$", "")
    local expected = style.code_font:get_width(commit.short_hash)
      + list:get_font():get_width("  " .. commit.subject)

    test.equal(list:get_col_x_offset(1, #line + 1), expected)
  end)

  test.it("lays out commit graph lanes and ref indicators in Git Log rows", function(context)
    local _, view = open_fake_git_view(context.project)
    view.model:log_tab().commits = {
      {
        hash = "merge", short_hash = "merge", subject = "Merge work",
        parents = { "left", "right" },
        ref_labels = { { kind = "head", label = "main" }, { kind = "tag", label = "v1" } },
      },
      { hash = "left", short_hash = "left", subject = "Left", parents = { "base" } },
      { hash = "right", short_hash = "right", subject = "Right", parents = { "base" } },
      { hash = "base", short_hash = "base", subject = "Base", parents = {} },
    }

    view:update_pane_buffers()

    local list = view:pane_view("log-list")
    test.ok(list:get_gutter_width() > 0)
    test.equal(list.git_graph_rows.max_lanes, 2)
    test.equal(list.git_graph_rows[3].node_lane, 2)
    local line = list.buffer:get_utf8_line(1)
    local main_position = test.not_nil(line:find("main", 1, true))
    local tag_position = test.not_nil(line:find("v1", 1, true))
    local subject_position = test.not_nil(line:find("Merge work", 1, true))
    test.ok(main_position < subject_position)
    test.ok(tag_position < subject_position)
  end)

  test.it("presents Local Changes without a fake commit hash", function(context)
    local _, view = open_fake_git_view(context.project)
    view.model:log_tab().commits = {
      {
        kind = "working_tree", short_hash = "", subject = "Local Changes",
        parents = { "head" }, changed_files = { { kind = "modified", path = "src/app.lua" } },
        changed_files_loaded = true,
      },
      { hash = "head", short_hash = "head", subject = "HEAD commit", parents = {} },
    }

    view:update_pane_buffers()

    local list = view:pane_view("log-list")
    local details = view:pane_view("details")
    local details_text = table.concat(details.buffer.lines)
    test.equal(list.buffer:get_utf8_line(1), "Local Changes\n")
    test.ok(details_text:find("app.lua", 1, true))
    test.ok(not details_text:find("Hash:", 1, true))
  end)

  test.it("omits redundant Git commit detail section headings", function(context)
    local _, view = open_fake_git_view(context.project)
    view.model:log_tab().commits = {
      {
        hash = "headings",
        subject = "Heading-free commit",
        changed_files = { { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } },
        changed_files_loaded = true,
      },
    }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()

    local details = view:pane_view("details")
    local details_text = table.concat(details.buffer.lines)
    test.equal(details.buffer:get_utf8_line(1), "Heading-free commit\n")
    test.ok(not details_text:find("Details", 1, true))
    test.ok(not details_text:find("Changed files", 1, true))
  end)

  test.it("wraps a long commit message to the details pane instead of scrolling sideways", function(context)
    local _, view = open_fake_git_view(context.project)
    local paragraph = string.rep("The engine reads each card and repeats it through the loop unit. ", 12)
    view.model:log_tab().commits = {
      {
        hash = "wrapping", subject = "Wrap the message", author_name = "Ada", body = paragraph,
        changed_files = { { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } },
        changed_files_loaded = true,
      },
    }
    view.model:log_tab().selected_commit = 1
    view:update_pane_buffers()

    local details = view:pane_view("details")
    details.position.x, details.position.y = 0, 0
    details.size.x, details.size.y = 400, 600
    details:update()
    local body_line
    for line = 1, #details.buffer.lines do
      if details.buffer.lines[line]:find("engine reads", 1, true) then body_line = line end
    end
    test.not_nil(body_line)
    test.equal(details:get_h_scrollable_size(), details.size.x)
    test.ok(details:get_position_visual_row_height(body_line, 1) > details:get_line_height() * 2,
      "the message must take several wrapped rows")
    local file_line = details.path_tree_line_offset + details.path_tree:line_for_record(1)
    local _, body_y = details:get_line_screen_position(body_line)
    local _, file_y = details:get_line_screen_position(file_line)
    test.ok(file_y >= body_y + details:get_position_visual_row_height(body_line, 1),
      "changed files must follow the complete message")
  end)

  test.test("Local Focus Cycle enters and wraps through Git Log targets", function(context)
    local session, view = open_fake_git_view(context.project)
    core.active_view = view

    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view.git_owner_view, view)
    test.equal(core.active_view.git_pane, "log-list")
    session:activate_root()
    test.equal(core.active_view.git_pane, "log-list")
    local list_selection = { core.active_view.buffer:get_selection() }
    session:activate_root()
    test.same({ core.active_view.buffer:get_selection() }, list_selection)
    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view.git_pane, "details")
    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view.git_pane, "log-list")
    test.equal(command.perform("pane:focus_local_previous"), true)
    test.equal(core.active_view.git_pane, "details")
  end)

  test.it("flattens Git surfaces and an ordinary sibling Pane into one local cycle", function(context)
    local _, view = open_fake_git_view(context.project)
    local git_pane = panes.pane_for_view(view)
    local editor_pane = panes.split(git_pane, "right", {
      factory = function() return View() end,
      focus = false,
    })
    panes.focus(git_pane)
    view:focus_list_pane()

    test.ok(command.perform("pane:focus_local_next"))
    test.equal(core.active_view.git_pane, "details")
    test.ok(command.perform("pane:focus_local_next"))
    test.equal(panes.active(), editor_pane)
    test.equal(core.active_view, editor_pane.current_view)
    test.ok(command.perform("pane:focus_local_next"))
    test.equal(panes.active(), git_pane)
    test.equal(core.active_view.git_pane, "log-list")

    test.ok(command.perform("pane:focus_local_previous"))
    test.equal(panes.active(), editor_pane)
    test.ok(command.perform("pane:focus_local_previous"))
    test.equal(core.active_view.git_pane, "details")
    test.ok(panes.validate())
  end)

  test.it("opens and restores a Git View through Pane history", function(context)
    local session, view = git_view.open_log(context.project, {
      root = core.root_panel,
      git_view_opts = { backend = fake_backend },
    })
    local pane = panes.pane_for_view(view)
    test.not_nil(pane)
    panes.present(View(), { pane = pane })
    session:activate_root()
    test.equal(pane.current_view, view)
    test.equal(core.active_view.git_owner_view, view)
  end)

  test.it("Local Focus Cycle keeps the commit tree separate from comparison sides", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-panes",
      kind = "commit_diff",
      title = "Diff panes",
      closable = true,
      changed_files = { { status = "modified", old_path = "a.lua", new_path = "a.lua" } },
      selected_file = 1,
      left_text = "same\nold\nsame\n",
      right_text = "same\nnew\nsame\n",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    core.active_view = tab_view

    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view.git_pane, "file-list")
    git_view.ensure_tab_view(session, tab, true)
    test.equal(core.active_view.git_pane, "file-list")
    test.equal(command.perform("git:focus_diff_pane"), true)
    local diff = panes.active().current_view
    test.equal(diff.request.kind, "git")
    test.equal(nil, diff.request.metadata)
    test.equal(diff.request.user_data.selected_file_path, "a.lua")
    test.equal(diff.request.user_data.source, "git")
    test.equal(diff.request.user_data.read_only_reason, "Historical Git content is read-only")
    test.equal(diff.request.editable_policy, "content")
    test.equal(core.active_view, diff.buffer_view_b)
    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view, diff.buffer_view_a)
    test.equal(command.perform("pane:focus_local_next"), true)
    test.equal(core.active_view, diff.buffer_view_b)

    test.equal(command.perform("pane:focus_local_previous"), true)
    test.equal(core.active_view, diff.buffer_view_a)
    test.equal(command.perform("pane:focus_local_previous"), true)
    test.equal(core.active_view, diff.buffer_view_b)
    test.equal(command.perform("pane:focus_local_previous"), true)
    test.equal(core.active_view, diff.buffer_view_a)
    test.ok(command.perform("core:show_remote_point_of_interest_source"))
    test.equal(core.active_view.git_pane, "file-list")

  end)

  test.test("keyboard row commands navigate and activate Git rows", function(context)
    local session, view = open_fake_git_view(context.project)
    core.active_view = view
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 800, 600
    view.model.repo = { root = "C:/repo" }
    view.model:log_tab().commits = {
      { hash = "a", short_hash = "a", subject = "First", parents = {} },
      { hash = "b", short_hash = "b", subject = "Second", parents = {} },
    }

    test.equal(command.perform("git:select_next_row"), true)
    test.equal(view.model:selected_commit().hash, "b")
    local list = view:pane_view("log-list")
    test.equal(list.buffer:get_selection(), 2)
    test.equal(command.perform("core:activate_point_of_interest"), true)
    local opened
    for _, candidate in ipairs(view.model.tabs) do
      if candidate.kind == "commit_diff" then opened = candidate end
    end
    test.not_nil(opened)
    test.equal(#session_views(session), 2)

    core.active_view = {}
    test.equal(command.perform("git:select_next_row"), false)
  end)

  test.it("gives Git commit rows complete mouse interaction", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model:log_tab().commits = {
      { hash = "a", short_hash = "a", subject = "First", parents = {} },
      { hash = "b", short_hash = "b", subject = "Second", parents = {},
        changed_files_loaded = true,
        changed_files = {{ status = "added", new_path = "b.lua" }} },
    }
    view:update_pane_buffers()
    local list = view:pane_view("log-list")
    list.position.x, list.position.y = 0, 0
    list.size.x, list.size.y = 500, 200
    list.scroll.x, list.scroll.y = 0, 0
    list.scroll.to.x, list.scroll.to.y = 0, 0
    local x, y = list:get_line_screen_position(2, 1)
    x = x + math.max(1, list:get_font():get_width("b") / 2)
    y = y + list:get_line_height() / 2
    list.buffer:set_selection(1, 1)

    view:on_mouse_moved(x, y, 0, 0)

    test.equal(list.buffer:get_selection(), 1)
    test.equal(view.cursor, "hand")
    test.equal(list.git_hovered_action_line, 2)

    test.ok(view:on_mouse_pressed("left", x, y, 1))
    test.equal(list.git_pressed_action_line, 2)
    local line1, col1, line2, col2 = list.buffer:get_selection(true)
    test.same({ line1, col1, line2, col2 }, { 2, 1, 2, #list.buffer.lines[2] })
    test.ok(view:on_mouse_released("left", x, y))
    test.is_nil(list.git_pressed_action_line)
    test.equal(#session_views(session), 1)

    local text = list.buffer:get_utf8_line(1):gsub("\n$", "")
    local text_x = select(1, list:get_line_screen_position(1, #text + 1))
    local outside_x = math.min(list.position.x + list.size.x - 2, text_x + 20)
    local outside_y = select(2, list:get_line_screen_position(1, 1)) + list:get_line_height() / 2
    local tab_count = #view.model.tabs
    view:on_mouse_moved(outside_x, outside_y, 0, 0)
    test.not_equal(view.cursor, "hand")
    test.is_nil(list.git_hovered_action_line)
    test.ok(view:on_mouse_pressed("left", outside_x, outside_y, 2))
    test.ok(view:on_mouse_released("left", outside_x, outside_y))
    test.equal(#view.model.tabs, tab_count)

    test.ok(view:on_mouse_pressed("left", x, y, 2))
    test.ok(view:on_mouse_released("left", x, y))
    test.not_nil(panes.active().current_view.buffer_view_b)
    test.not_equal(panes.active().group, panes.pane_for_view(view).group)
  end)

  test.it("uses mouse interaction for changed-file folders", function(context)
    local session, log_view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-folder-mouse",
      kind = "commit_diff",
      title = "Diff folder mouse",
      closable = true,
      changed_files = {
        { status = "modified", old_path = "src/a.lua", new_path = "src/a.lua" },
        { status = "modified", old_path = "src/b.lua", new_path = "src/b.lua" },
      },
      selected_file = 1,
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local view = git_view.ensure_tab_view(session, tab, true)
    view:update_pane_buffers()
    local list = view:pane_view("file-list")
    list.position.x, list.position.y = 0, 0
    list.size.x, list.size.y = 300, 200
    list.scroll.x, list.scroll.y = 0, 0
    list.scroll.to.x, list.scroll.to.y = 0, 0
    local folder_line = list.path_tree:line_for_path("src", "dir")
    local x, y = list:get_line_screen_position(folder_line, 1)
    x = x + math.max(1, list:get_font():get_width("s") / 2)
    y = y + list:get_line_height() / 2

    view:on_mouse_moved(x, y, 0, 0)
    test.equal(view.cursor, "hand")
    test.equal(list.git_hovered_action_line, folder_line)

    test.ok(view:on_mouse_pressed("left", x, y, 2))
    test.ok(view:on_mouse_released("left", x, y))
    test.equal(list.path_tree:is_expanded("src"), false)
  end)

  test.it("captures every loaded Git Log item as text", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model.repo = { root = "C:/repo" }
    local selected = {
      hash = "bbbbbbbb",
      short_hash = "bbbbbbbb",
      subject = "Selected commit",
      author_name = "Dario",
      author_email = "dario@example.test",
      body = "First body line\nSecond body line",
      parents = { "aaaaaaaa" },
      changed_files_loaded = true,
      changed_files = {
        { status = "modified", old_path = "src/a.lua", new_path = "src/a.lua", stat = { additions = 2, deletions = 1 } },
        { status = "added", old_path = nil, new_path = "src/deep/b.lua", stat = { additions = 4, deletions = 0 } },
      },
    }
    local log = view.model:log_tab()
    log.commits = {
      { hash = "aaaaaaaa", short_hash = "aaaaaaaa", subject = "Earlier commit", parents = {} },
      selected,
    }
    log.selected_commit = 2
    log.has_more = true
    view.model.details_tree_collapsed[selected.hash] = { src = true }
    view:update_pane_buffers()
    core.active_view = view:pane_view("log-list")

    test.ok(command.perform("core:open_text_capture"))

    local capture = panes.active().current_view
    test.ok(capture and capture.text_capture)
    test.ok(capture.buffer.read_only)
    local text = buffer_text(capture.buffer)
    test.contains(text, "Repository: C:/repo")
    test.contains(text, "Earlier commit")
    test.contains(text, "Selected commit")
    test.contains(text, "First body line")
    test.contains(text, "src/a.lua")
    test.contains(text, "src/deep/b.lua")
    test.contains(text, "More commits: yes")
  end)

  test.it("captures a Commit Diff View list and both text sides", function(context)
    local session, log_view = open_fake_git_view(context.project)
    log_view.model.repo = { root = "C:/repo" }
    local tab = {
      id = "diff-text-capture",
      kind = "commit_diff",
      title = "Diff text capture",
      closable = true,
      left = "parent-revision",
      right = "commit-revision",
      changed_files = {
        { status = "modified", old_path = "src/a.lua", new_path = "src/a.lua" },
        { status = "renamed", old_path = "old.lua", new_path = "new.lua" },
      },
      selected_file = 2,
      left_text = "old text\n",
      right_text = "new text\n",
      left_name = "parent:old.lua",
      right_name = "commit:new.lua",
      diff_generation = 1,
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local view = git_view.ensure_tab_view(session, tab, true)
    view:update()
    core.active_view = view:pane_view("file-list")

    test.ok(command.perform("core:open_text_capture"))

    local text = buffer_text(panes.active().current_view.buffer)
    test.contains(text, "Diff text capture")
    test.contains(text, "parent-revision")
    test.contains(text, "commit-revision")
    test.contains(text, "src/a.lua")
    test.contains(text, "old.lua -> new.lua")
    test.contains(text, "Left: parent:old.lua")
    test.contains(text, "old text")
    test.contains(text, "Right: commit:new.lua")
    test.contains(text, "new text")
  end)

  test.it("captures every loaded File History revision and comparison", function(context)
    local session, log_view = open_fake_git_view(context.project)
    log_view.model.repo = { root = "C:/repo" }
    local tab = {
      id = "history-text-capture",
      kind = "file_history",
      title = "History: src/app.lua",
      closable = true,
      relpath = "src/app.lua",
      history_context = { type = "selection", start_line = 4, end_line = 9 },
      commits = {
        { hash = "bbbbbbbb", short_hash = "bbbbbbbb", subject = "Newest", parents = { "aaaaaaaa" } },
        { hash = "aaaaaaaa", short_hash = "aaaaaaaa", subject = "Oldest", parents = {} },
      },
      selected_commit = 1,
      has_more = true,
      preview_left_text = "before history\n",
      preview_right_text = "after history\n",
      preview_left_name = "aaaaaaaa:src/app.lua",
      preview_right_name = "bbbbbbbb:src/app.lua",
    }
    log_view.model.tabs[#log_view.model.tabs + 1] = tab
    local view = git_view.ensure_tab_view(session, tab, true)
    tab.preview_left_text = "before history\n"
    tab.preview_right_text = "after history\n"
    tab.preview_left_name = "aaaaaaaa:src/app.lua"
    tab.preview_right_name = "bbbbbbbb:src/app.lua"
    tab.preview_generation_value = (tab.preview_generation_value or 0) + 1
    test.not_nil(view:open_history_diff_view(tab))
    view:update()
    core.active_view = test.not_nil(tab.history_diff_view).buffer_view_a

    test.ok(command.perform("core:open_text_capture"))

    local text = buffer_text(panes.active().current_view.buffer)
    test.contains(text, "Path: src/app.lua")
    test.contains(text, "Selected lines: 4-9")
    test.contains(text, "Newest")
    test.contains(text, "Oldest")
    test.contains(text, "More revisions: yes")
    test.contains(text, "before history")
    test.contains(text, "after history")
  end)

  test.it("does not activate a Git row while another Pane View has focus", function(context)
    local session, view = git_view.open_log(context.project, {
      root = core.root_panel,
      git_view_opts = { backend = fake_backend },
    })
    core.projects = { context.project }
    view.model:log_tab().commits = {
      { hash = "a", short_hash = "a", subject = "First", parents = {} },
    }
    local panel = View()
    panes.create { factory = function() return panel end, focus = true }

    test.equal(command.perform("git:activate_selected_row"), false)
    test.equal(#view.model.tabs, 1)
    test.equal(view.model:log_tab().kind, "log")
  end)

  test.test("mouse wheel scrolls a long log", function(context)
    local session, view = open_fake_git_view(context.project)
    view.position.x, view.position.y = 0, 0
    view.size.x, view.size.y = 800, 120
    core.active_view = view
    view.model:log_tab().commits = {}
    for i = 1, 20 do
      view.model:log_tab().commits[i] = { hash = tostring(i), short_hash = tostring(i), subject = "Commit " .. i }
    end
    test.equal(view:on_mouse_wheel(0, -1), false)
    test.equal(view.scroll.to.y, 0)
    view:on_mouse_wheel(-1, 0)
    test.ok(view.scroll.to.y > 0)
    test.equal(session.hidden, false)
  end)

  test.it("scrolls the rendered Path Tree while navigating an inactive diff file list", function(context)
    local session, view = open_fake_git_view(context.project)
    local files = {}
    for index = 1, 40 do
      local path = string.format("src/file-%03d.lua", index)
      files[index] = { status = "modified", old_path = path, new_path = path }
    end
    local tab = {
      id = "diff-path-tree-scroll",
      kind = "commit_diff",
      title = "Diff Path Tree scroll",
      closable = true,
      changed_files = files,
      selected_file = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view:update_pane_buffers()
    local list = tab_view:pane_view("file-list")
    list.position.x, list.position.y = 0, 0
    list.size.x, list.size.y = 240, 80
    core.active_view = tab_view

    for _ = 1, 20 do tab_view:select_relative(1) end
    test.equal(tab.selected_file, 21)
    test.ok(list.scroll.y > 0)

    local before = list.scroll.to.y
    tab_view:on_mouse_moved(list.position.x + 1, list.position.y + 1, 0, 0)
    test.equal(tab_view:on_mouse_wheel(-1, 0), true)
    test.ok(list.scroll.to.y > before)
  end)

  test.it("lets the changed-file Path Tree scrollbar own pointer input", function(context)
    local session, view = open_fake_git_view(context.project)
    local files = {}
    for index = 1, 40 do
      local path = string.format("src/file-%03d.lua", index)
      files[index] = { status = "modified", old_path = path, new_path = path }
    end
    local tab = {
      id = "diff-path-tree-scrollbar",
      kind = "commit_diff",
      title = "Diff Path Tree scrollbar",
      closable = true,
      changed_files = files,
      selected_file = 1,
      left_text = "old\n",
      right_text = "new\n",
      left_name = "old",
      right_name = "new",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view.position.x, tab_view.position.y = 0, 0
    tab_view.size.x, tab_view.size.y = 800, 120
    tab_view:update()

    local list = tab_view:pane_view("file-list")
    local x, y, width, height = list.v_scrollbar:get_thumb_rect()
    test.ok(width > 0 and height > 0)
    local selected_line = list.buffer:get_selection()
    core.active_view = tab_view

    test.equal(tab_view:on_mouse_pressed("left", x + width / 2, y + height / 2, 1), true)
    test.equal(list.v_scrollbar.dragging, true)
    test.equal(core.active_view, list)
    test.equal(list.buffer:get_selection(), selected_line)

    local before = list.scroll.to.y
    tab_view:on_mouse_moved(x + width / 2, y + height / 2 + 20, 0, 20)
    test.ok(list.scroll.to.y > before)
    tab_view:on_mouse_released("left", x + width / 2, y + height / 2 + 20)
    test.equal(list.v_scrollbar.dragging, false)
  end)

  test.it("scrolls a standalone comparison without moving the source tree", function(context)
    config.plugins.diffview.layout = "side-by-side"
    local session, view = open_fake_git_view(context.project)
    local lines = {}
    for index = 1, 40 do lines[index] = "line " .. index end
    local tab = {
      id = "diff-hover-scroll",
      kind = "commit_diff",
      title = "Diff hover scroll",
      closable = true,
      changed_files = {
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
      },
      selected_file = 1,
      left_text = table.concat(lines, "\n"),
      right_text = table.concat(lines, "\n") .. "\nadded",
      left_name = "a.lua",
      right_name = "a.lua",
      diff_generation = 1,
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    tab_view.position.x, tab_view.position.y = 0, 0
    tab_view.size.x, tab_view.size.y = 800, 120
    tab_view:update()

    local list = tab_view:pane_view("file-list")
    local diff = tab_view:ensure_diff_view(tab)
    diff.position.x, diff.position.y = 0, 0
    diff.size.x, diff.size.y = 800, 120
    diff:update()
    core.active_view = diff.buffer_view_a
    diff:on_mouse_moved(diff.position.x + 10, diff.position.y + 10, 0, 0)

    diff:on_mouse_wheel(-1, 0)
    test.equal(list.scroll.to.y, 0)
    test.ok(diff.buffer_view_a.scroll.to.y > 0)
    test.ok(diff.buffer_view_b.scroll.to.y > 0)
  end)

  test.test("reloads the Git Log after repository changes only while its tab is shown", function(context)
    local notify
    local status_service = {
      subscribe = function(_, _, callback) notify = callback end,
      unsubscribe = function() end,
      lookup = function() end,
    }
    local log_runs = 0
    local backend = common.merge({}, fake_backend)
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "log" then log_runs = log_runs + 1 end
      callback({ code = 0, stdout = "" }, nil)
      return { cancel = function() end }
    end
    local _, view = git_view.open_log(context.project, {
      window = fake_window(1111),
      window_id = 1111,
      git_view_opts = { backend = backend, status_service = status_service },
    })
    test.not_nil(notify, "the Git View must follow shared repository changes")
    local loaded = log_runs

    local pane = panes.pane_for_view(view)
    panes.present(View(), { pane = pane })
    notify("C:/repo", "filesystem")
    core.root_panel:update()
    test.equal(log_runs, loaded, "a background Git View tab must not reload its log")

    panes.present(view, { pane = pane })
    core.root_panel:update()
    test.equal(log_runs, loaded + 1, "showing the Git View must load the pending change")
  end)

  test.test("saves and restores hidden Git View Pane Tab state", function(context)
    local session, view = open_fake_git_view(context.project)
    local history_tab = view.model:open_file_history("src/app.lua")
    session:hide()

    test.equal(view:get_state().session.hidden, true)
    local state = git_view.save_state(session)
    panes.git_sessions = {}
    local restored = git_view.restore_state(context.project, state, {
        window = fake_window(2222),
        window_id = 2222,
        git_view_opts = { backend = fake_backend },
    })

    test.not_nil(restored)
    test.equal(panes.git_sessions[state.session_key], restored)
    test.equal(restored.hidden, true)
    test.not_nil(restored.git_view.model:find_tab(history_tab.id))
  end)

  test.it("round-trips the selected Git tab through Pane Workspace state", function(context)
    core.projects = { context.project }
    local session, view = open_fake_git_view(context.project)
    local history_tab = view.model:open_file_history("src/app.lua")
    local history_view = git_view.ensure_tab_view(session, history_tab, true)
    local state = panes.save_workspace_state(function(candidate)
      return { module = candidate:get_module(), state = candidate:get_state() }
    end)
    local saved_current
    for _, record in ipairs(state.panes) do
      if record.id == state.focused_pane_id then saved_current = record.view end
    end
    test.equal(saved_current.state.tab_id, history_tab.id)

    panes.reset_for_tests()
    test.equal(panes.git_sessions[session.key], session)
    test.ok(panes.restore_workspace_state(state, function(saved)
      return require(saved.module).from_state(saved.state)
    end))

    local restored = panes.active().current_view
    test.equal(restored.tab_id, history_tab.id)
    test.ok(restored ~= history_view)
    test.equal(panes.git_sessions[session.key].git_tab_views[history_tab.id], restored)
  end)

  test.it("restores a commit comparison and its capture without losing the shared destination", function(context)
    core.projects = { context.project }
    use_fake_command_git_views(context)
    local session, source = open_fake_git_view(context.project)
    local commit = {
      hash = "saved-commit", parents = { "saved-parent" }, subject = "Saved",
      changed_files_loaded = true,
      changed_files = {
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
      },
    }
    source.model:log_tab().commits = { commit }
    source.model:log_tab().selected_commit = 1
    source:update_pane_buffers(true)
    local poi = require "core.poi"
    test.ok(poi.activate(source:pane_view("details"), source:detail_file_points()[1]))
    local destination = panes.active()
    local comparison = destination.current_view
    local owner = panes.constraint(destination)
    test.ok(comparison:open_text_capture())
    local state = panes.save_workspace_state(function(candidate)
      return { module = candidate:get_module(), state = candidate:get_state() }
    end)
    test.ok(panes.restore_workspace_state(state, function(saved)
      return require(saved.module).from_state(saved.state)
    end))
    destination = test.not_nil(panes.pane_for_constraint(owner))
    test.ok(destination.current_view.text_capture)
    test.not_nil(panes.back(destination).buffer_view_b)
    local restored_source = panes.git_sessions[session.key].git_view
    restored_source.model:log_tab().commits = { commit }
    restored_source.model:log_tab().selected_commit = 1
    restored_source:update_pane_buffers(true)
    panes.focus(panes.pane_for_view(restored_source))
    test.ok(poi.activate(restored_source:pane_view("details"), restored_source:detail_file_points()[2]))
    test.equal(panes.active(), destination)
    test.equal(panes.count(), 2)
    test.ok(panes.validate())
  end)

  test.test("syncing real tabs follows model tab id changes", function(context)
    local session, view = open_fake_git_view(context.project)
    view.model.repo = { root = "C:/repo" }
    local tab = {
      id = "diff-old",
      kind = "commit_diff",
      title = "Diff old",
      closable = true,
      left = "old",
      right = real_backend.WORKING_TREE,
      changed_files = {},
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local old_view = git_view.ensure_tab_view(session, tab, true)
    tab.id = "diff-new"
    tab.title = "Diff new"
    git_view.sync_tab_views(session)

    test.equal(session.git_tab_views["diff-old"], nil)
    test.not_nil(session.git_tab_views["diff-new"])
    test.equal(session.git_tab_views["diff-new"], old_view)
    test.equal(panes.active().current_view.tab_id, "diff-new")
  end)

  test.test("restoring over an existing Git View applies saved hidden state", function(context)
    local session, view = open_fake_git_view(context.project)
    local old_tab = view.model:open_file_history("old.lua")
    git_view.ensure_tab_view(session, old_tab, true)
    test.equal(#session_views(session), 2)
    git_view.restore_state(context.project,
      {
        kind = "git",
        session_key = session.key,
        hidden = true,
        model = {
          repo = { root = "C:/repo" },
          tabs = { { id = "log", kind = "log", selected_commit = 1 } },
        },
      })
    test.equal(session.hidden, true)
    test.equal(view.model:find_tab("history\0file\0C:/repo\0old.lua"), nil)
    test.equal(session.git_tab_views[old_tab.id], nil)
    test.equal(#session_views(session), 1)
  end)

  test.test("commands refresh a hidden restored Git View before using it", function(context)
    local log_calls = 0
    local backend = {
      repo_for_path = function(path) return { root = path } end,
      build_log_args = function() return { "log" } end,
      parse_status_z = function() return {} end,
      parse_log_page = function() return {
        commits = { { hash = "abc123", short_hash = "abc123", subject = "Initial", parents = {} } },
        has_more = false,
      } end,
      diff_endpoint_for_commit = require("plugins.git.backend").diff_endpoint_for_commit,
      WORKING_TREE = require("plugins.git.backend").WORKING_TREE,
      EMPTY_TREE = require("plugins.git.backend").EMPTY_TREE,
      changed_files = function(repo, left, right, opts, callback)
        callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
        return { cancel = function() end }
      end,
      file_at = function(repo, rev, relpath, opts, callback)
        callback("", nil)
        return { cancel = function() end }
      end,
      run_git = function(repo, args, opts, callback)
        if args[1] == "status" then
          callback({ code = 0, stdout = "" }, nil)
        else
          log_calls = log_calls + 1
          callback({ code = 0, stdout = "" }, nil)
        end
        return { cancel = function() end }
      end,
    }
    local restored = git_view.restore_state(context.project,
      {
        kind = "git",
        hidden = true,
        model = {
          repo = { root = "C:/repo" },
          tabs = { { id = "log", kind = "log", selected_commit = 1, selected_commit_hash = "abc123" } },
        },
      }, {
        window = fake_window(3333),
        window_id = 3333,
        git_view_opts = { backend = backend },
    })
    test.equal(restored.git_view.refresh_started, nil)
    test.equal(log_calls, 0)

    core.projects = { context.project }
    core.active_view = restored.git_view
    command.perform("git:open_selected_commit_diff")

    test.equal(log_calls, 1)
    local opened
    for _, candidate in ipairs(restored.git_view.model.tabs) do
      if candidate.kind == "commit_diff" then opened = candidate end
    end
    test.not_nil(opened)
  end)

  test.test("close command closes the focused real Git tab", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-close",
      kind = "commit_diff",
      title = "Diff close",
      closable = true,
      changed_files = {},
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local tab_view = git_view.ensure_tab_view(session, tab, true)
    core.projects = { context.project }
    core.active_view = tab_view

    test.equal(command.perform("git:close_selected_tab"), true)
    test.equal(view.model:find_tab(tab.id), nil)
    test.equal(session.git_tab_views[tab.id], nil)
    test.equal(session.hidden, false)
  end)

  test.test("closing the Git Log hides it while retaining project Git state", function(context)
    local session, view = open_fake_git_view(context.project)
    local closed = false
    local pane = panes.pane_for_view(view)
    closed = panes.close_view(pane, { view = view })
    test.equal(closed, true)
    test.equal(session.hidden, true)
    test.equal(session.git_view, view)
    test.equal(panes.git_sessions[session.key], session)
  end)

  test.test("closing the Git Log leaves sibling Git Views open", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-sibling",
      kind = "commit_diff",
      title = "Diff sibling",
      closable = true,
      changed_files = {},
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    local sibling = git_view.ensure_tab_view(session, tab, true)
    core.active_view = sibling
    local pane = panes.pane_for_view(view)
    panes.close_view(pane, { view = view })
    test.equal(panes.git_sessions[session.key], session)
    test.ok(panes.pane_for_view(sibling) ~= nil)
    test.ok(core.active_view == sibling or core.active_view.git_owner_view == sibling)
    test.ok(panes.validate())
  end)

  test.test("closing a Git Pane with sibling tabs focuses a remaining Pane", function(context)
    local session, view = open_fake_git_view(context.project)
    local tab = {
      id = "diff-close-pane",
      kind = "commit_diff",
      title = "Diff close Pane",
      closable = true,
      changed_files = {},
    }
    view.model.tabs[#view.model.tabs + 1] = tab
    git_view.ensure_tab_view(session, tab, true)
    local git_pane = panes.pane_for_view(view)
    local remaining = panes.split(git_pane, "right", {
      factory = function() return View() end,
      focus = false,
    })
    panes.focus(git_pane)

    test.ok(command.perform("pane:close"))

    test.not_ok(panes.contains(git_pane))
    test.equal(panes.active(), remaining)
    test.equal(core.active_view, remaining.current_view)
    test.ok(panes.validate())
  end)

  test.test("command predicates tolerate zero-Pane focus", function(context)
    local old_text_input = system.text_input
    system.text_input = function() return true end
    panes.reset_for_tests()
    core.active_view = {}

    local ok = pcall(command.is_valid, "git:focus_list_pane")
    system.text_input = old_text_input
    test.equal(ok, true)
  end)

  test.test("command is registered", function()
    test.not_nil(command.map["git:open_log"])
    test.not_nil(command.map["git:open_selected_commit_diff"])
    test.not_nil(command.map["git:open_working_tree_diff"])
    test.not_nil(command.map["git:show_file_history"])
    test.not_nil(command.map["git:open_file_working_tree_diff"])
    test.not_nil(command.map["git:copy_selected_commit_hash"])
    test.not_nil(command.map["git:copy_selected_commit_message"])
    test.not_nil(command.map["git:commit_amend_selected_files"])
    test.not_nil(command.map["git:show_selection_history"])
    test.not_nil(command.map["git:open_selected_historical_buffer"])
    test.not_nil(command.map["git:close_selected_tab"])
    test.not_nil(command.map["git:select_next_row"])
    test.not_nil(command.map["git:select_previous_row"])
    test.not_nil(command.map["git:activate_selected_row"])
    test.not_nil(command.map["git:focus_diff_pane"])
    test.not_nil(command.map["git:focus_list_pane"])
    for _, name in ipairs {
      "git:open_log",
      "git:open_selected_commit_diff",
      "git:open_working_tree_diff",
      "git:show_file_history",
      "git:show_selection_history",
      "git:open_file_working_tree_diff",
      "git:open_selected_historical_buffer",
    } do
      test.ok(command.get_metadata(name).opens_view, name)
    end
    test.not_ok(command.get_metadata("git:open_selected_commit_diff").palette)
    test.not_ok(command.get_metadata("git:open_selected_historical_buffer").palette)
  end)
end)

test.describe("The diff of a branch in the Project Sidebar", function()
  local process = require "core.process"
  local root, saved
  test.before_each(function()
    panes.reset_for_tests()
    saved = {root = core.root_panel, focus = core.set_active_view, active = core.active_view}
    core.set_active_view = function(view) core.active_view = view end
    core.root_panel = RootPanel()
    root = USERDIR .. PATHSEP .. "branch-diff"
    test.ok(common.mkdirp(root .. PATHSEP .. "repo"))
  end)
  test.after_each(function()
    panes.reset_for_tests()
    core.root_panel, core.set_active_view, core.active_view = saved.root, saved.focus, saved.active
    test.ok(test.remove_tree(root, 30))
  end)

  test.it("shows the commits and changed files that the main branch does not have, or else the local changes", function()
    local repo, tree = root .. PATHSEP .. "repo", root .. PATHSEP .. "tree"
    local function git(cwd, ...)
      local proc = assert(process.start({"git", "-c", "user.name=Test", "-c", "user.email=test@example.com", ...}, {cwd = cwd,
        stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_STDOUT}))
      test.equal(proc:wait(process.WAIT_INFINITE, 0.01), 0)
    end
    local function write(path, text) local file = assert(io.open(path, "wb")); file:write(text); file:close() end
    git(repo, "init", "-b", "main")
    write(repo .. PATHSEP .. "a.txt", "a\n")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "First")
    git(repo, "worktree", "add", "-b", "feature", tree)
    write(tree .. PATHSEP .. "b.txt", "b\n")
    git(tree, "add", ".")
    git(tree, "commit", "-m", "Add b")
    -- The main branch goes on. Its new commit is not a part of the branch's work.
    write(repo .. PATHSEP .. "c.txt", "c\n")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "Add c")
    write(tree .. PATHSEP .. "a.txt", "changed\n")
    local function files(ahead)
      local count = panes.count()
      command.perform_with_context("git:open_checkout_diff",
        {checkout = {name = "feature", head = "feature", main = "main", ahead = ahead, path = tree}})
      local names
      wait_until(function()
        if panes.count() == count then return false end
        local view = panes.active().current_view
        local shown = view.model_tab and view:model_tab()
        if not shown or not shown.changed_files or #shown.changed_files == 0 then return false end
        names = {}
        for _, record in ipairs(shown.changed_files) do names[#names + 1] = record.new_path or record.old_path end
        table.sort(names)
        return true
      end, 60, "The diff did not open")
      return names
    end
    test.same(files(1), {"a.txt", "b.txt"})
    test.same(files(0), {"a.txt"})
  end)
end)
