-- mod-version:3
-- First-party Git View commands.

local core = require "core"
local common = require "core.common"
local command = require "core.command"
local file_context = require "core.file_context"
local keymap = require "core.keymap"
local style = require "core.style"
local GitView = require "plugins.git.view"
local backend = require "plugins.git.backend"
local historical_buffer = require "plugins.git.historical_buffer"
local model = require "plugins.git.model"
local FragmentBuffer = require "plugins.diff.fragment_buffer"
local panes = require "core.panes"
panes.git_sessions = panes.git_sessions or setmetatable({}, { __mode = "v" })
if not getmetatable(panes.git_sessions) then
  setmetatable(panes.git_sessions, { __mode = "v" })
end

local git_view = {
  backend = backend,
  Model = model,
  View = GitView,
}
local next_session_number = 0

local function current_project()
  return core.projects and core.projects[1] or core.root_project and core.root_project()
end

local function project_for_repo(repo)
  local project = current_project()
  if not project or not project.path
      or (not common.path_equals(project.path, repo.root)
        and not common.path_belongs_to(project.path, repo.root)) then
    return { path = repo.root }
  end
  return project
end

local function project_key(project)
  if type(project) == "table" then return project.path or tostring(project) end
  return tostring(project or "")
end

local function next_session_key(project)
  local prefix = project_key(project) .. "\0git\0"
  repeat
    next_session_number = next_session_number + 1
  until not panes.git_sessions[prefix .. next_session_number]
  return prefix .. next_session_number
end

local function retained_session_is_stale(session)
  for _, view in pairs(session and session.git_tab_views or {}) do
    if view.__pane_owner and not panes.contains(view.__pane_owner) then return true end
  end
  local view = session and session.git_view
  return view and view.__pane_owner and not panes.contains(view.__pane_owner) or false
end

local function retained_session_has_live_view(session)
  for _, view in pairs(session and session.git_tab_views or {}) do
    if view.__pane_owner and panes.contains(view.__pane_owner) then return true end
  end
  local view = session and session.git_view
  return not not (view and view.__pane_owner and panes.contains(view.__pane_owner))
end

local function make_git_session(project, opts)
  opts = opts or {}
  local project_id = project_key(project)
  local key = opts.session_key or next_session_key(project)
  local session = {
    project = project,
    project_key = project_id,
    kind = "git",
    key = key,
    title = "Git - " .. tostring(type(project) == "table" and project.path or project),
    window = opts.window or core.window,
    window_id = opts.window_id or (core.window and system.get_window_id and system.get_window_id(core.window)),
    hidden = false,
  }
  function session:raise() self.hidden = false; return self end
  function session:hide()
    self.hidden = true
    if self.git_view then self.git_view.visible = false end
    return self
  end
  function session:show()
    self.hidden = false
    if self.git_view then git_view.ensure_tab_view(self, self.git_model:log_tab(), true) end
    return self
  end
  function session:activate_root()
    local view = self.git_view
    if view then
      local pane = panes.pane_for_view(view)
      if pane then panes.present(view, { pane = pane, focus = true, reuse = true }) end
      local focus = view.get_focus_view and (view:get_focus_view() or view) or view
      core.set_active_view(focus)
      return view
    end
  end
  panes.git_sessions[key] = session
  core.log_quiet("Git View created session %s for Project %s", key, project_id)
  return session
end

local function live_git_view(view)
  if not (view and view.model and view.model.log_tab) then return nil end
  if view.tab_id and view.tab_id ~= "log" then
    if not (view.model.find_tab and view.model:find_tab(view.tab_id)) then return nil end
    local session = view.git_session
    if session and session.git_tab_views and session.git_tab_views[view.tab_id] ~= view then return nil end
  end
  return view
end

local function focused_git_view()
  local view = core.active_view
  return live_git_view(view) or live_git_view(view and view.git_owner_view)
end

local function active_git_view()
  return focused_git_view()
end

local function copy_options(options)
  local result = {}
  for key, value in pairs(options or {}) do result[key] = value end
  return result
end

local function pane_for_session(session)
  local view = session and session.git_view
  return panes.pane_for_view(view) or panes.active()
end

local function remove_pane_view(view)
  local pane = panes.pane_for_view(view)
  return pane and panes.close_view(pane, { view = view, force = true }) or false
end

local function install_model_update_hook(session)
  if not session or not session.git_model then return end
  session.git_model.on_update = function()
    git_view.sync_tab_views(session)
    core.redraw = true
  end
end

local function activate_git_tab_view(session, view)
  if not session or not view then return end
  local pane = panes.pane_for_view(view) or pane_for_session(session)
  local placed, err = panes.present(view, { pane = pane, focus = true, reuse = true })
  if not placed then
    core.log_quiet("Git View: activation did not place the View: %s", tostring(err))
    return
  end
  session.hidden = false
  local focus = view.get_focus_view and (view:get_focus_view() or view) or view
  if focus ~= view and panes.pane_for_view(view) then
    panes.register_focus_target(view, focus)
  end
  local previous_event_window = core.event_window
  core.event_window = session.window
  local ok = pcall(core.set_active_view, focus)
  if not ok then
    core.event_window = core.window
    core.active_window = core.window
    core.set_active_view(focus)
  end
  core.event_window = previous_event_window
end

function git_view.ensure_tab_view(session, tab, focus, target_pane)
  if not session or not tab then return nil end
  session.git_tab_views = session.git_tab_views or {}
  local view = session.git_tab_views[tab.id]
  local created = false
  if not view then
    view = GitView(session.project, {
      model = session.git_model,
      tab_id = tab.id,
      defer_refresh = true,
      on_update = function()
        git_view.sync_tab_views(session)
        core.redraw = true
      end,
    })
    view.git_session = session
    view.git_model_tab = tab
    created = true
    function view:on_model_tab_open(opened_tab)
      git_view.ensure_tab_view(session, opened_tab, true)
    end
    session.git_tab_views[tab.id] = view
    if target_pane then
      panes.present(view, { pane = target_pane, focus = false })
    end
  end
  view.git_model_tab = tab
  if created then session.git_model:load_view(tab, function() core.redraw = true end) end
  if view and not panes.pane_for_view(view) then
    if target_pane then
      panes.present(view, { pane = target_pane, focus = false })
    end
  end
  if focus then
    session.git_model:load_view(tab, function() core.redraw = true end)
    activate_git_tab_view(session, view)
  end
  return view
end

function git_view.sync_tab_views(session)
  if not session or not session.git_model then return end
  session.syncing_tabs = true
  session.git_tab_views = session.git_tab_views or {}
  local valid = {}
  for _, tab in ipairs(session.git_model.tabs or {}) do valid[tab.id] = tab end
  for id, view in pairs(session.git_tab_views) do
    if not valid[id] then
      local moved_tab = view.git_model_tab
      if moved_tab and valid[moved_tab.id] == moved_tab then
        session.git_tab_views[id] = nil
        view.tab_id = moved_tab.id
        session.git_tab_views[moved_tab.id] = view
      else
        remove_pane_view(view)
        session.git_tab_views[id] = nil
      end
    end
  end
  for _, tab in ipairs(session.git_model.tabs or {}) do
    git_view.ensure_tab_view(session, tab, false)
  end
  session.syncing_tabs = false
end

function git_view.open_log(project, opts)
  opts = opts or {}
  project = project or current_project()
  if not project then
    core.warn("Git View: no project is open")
    return nil
  end

  local view
  local session = make_git_session(project, opts)
  session.hidden = opts.state and opts.state.hidden or false
  local git_view_opts = copy_options(opts.git_view_opts)
  if opts.state and opts.state.model then git_view_opts.state = opts.state.model end
  if opts.state and opts.state.hidden then git_view_opts.defer_refresh = true end
  git_view_opts.tab_id = "log"
  view = GitView(project, git_view_opts)
  view.git_session = session
  function view:on_model_tab_open(opened_tab)
    git_view.ensure_tab_view(session, opened_tab, true)
  end
  session.git_view = view
  session.git_model = view.model
  session.git_tab_views = { log = view }
  install_model_update_hook(session)
  local focus = not session.hidden and opts.focus ~= false
  git_view.ensure_tab_view(session, view.model:log_tab(), false)
  git_view.sync_tab_views(session)
  if focus then git_view.ensure_tab_view(session, view.model:log_tab(), true) end
  return session, view
end

local function active_file_view()
  local view = core.active_view
  if view and view.get_focus_view then view = view:get_focus_view() or view end
  local buffer = view and view.buffer
  if not buffer then return nil end
  local target = file_context.view_path_target(view)
  if not (target and common.is_absolute_path(target.path)) then return nil end
  return view, buffer
end

local function active_file_path()
  local target = file_context.current_path_target()
  return target and common.is_absolute_path(target.path) and target.path or nil
end

local function active_selection_line_range()
  local view, buffer = active_file_view()
  if not buffer or not buffer.has_any_selection or not buffer:has_any_selection() then return nil end
  local target = file_context.view_path_target(view)
  local filename = target and target.path
  local function normalized_range(line1, col1, line2, col2)
    if line1 == line2 and col1 == col2 then return nil end
    if line2 < line1 or (line1 == line2 and col2 < col1) then
      line1, col1, line2, col2 = line2, col2, line1, col1
    end
    if line2 > line1 and col2 == 1 then line2 = line2 - 1 end
    if line2 >= line1 then
      if buffer.fragment_source then
        line1 = FragmentBuffer.map_line(buffer, line1)
        line2 = FragmentBuffer.map_line(buffer, line2)
      end
      return line1, line2
    end
  end

  local line1, col1, line2, col2 = buffer:get_selection(true)
  local start_line, end_line = normalized_range(line1, col1, line2, col2)
  if start_line then return filename, start_line, end_line end

  for _, sline1, scol1, sline2, scol2 in buffer:get_selections(true) do
    start_line, end_line = normalized_range(sline1, scol1, sline2, scol2)
    if start_line then return filename, start_line, end_line end
  end
end

local function show_git_progress(message)
  if core.status_bar and core.status_bar.show_message then
    core.status_bar:show_message("i", style.dim, message)
  end
end

local function active_or_open_view(opts)
  local view = active_git_view()
  if view then
    return view.git_session, view
  end
  return git_view.open_log(current_project(), opts)
end

local function when_model_ready(view, action)
  if not view then return end
  local model = view.model
  local log_tab = model:log_tab()
  if view.refresh_started and model.repo and not log_tab.loading then
    action(view)
    return
  end
  view:set_refresh_pending(function(v)
    action(v)
    core.redraw = true
  end)
end

-- Diff Notes by the repository path of their file. A note on the old side
-- of a renamed file can name its old path.
local function notes_by_path(root, notes)
  local by_path = {}
  for _, note in ipairs(notes or {}) do
    local path = common.relative_path(root, common.normalize_path(note.path)):gsub("\\", "/")
    by_path[path] = by_path[path] or {}
    table.insert(by_path[path], { side = note.side, line = note.line, end_line = note.end_line, text = note.text })
  end
  return by_path
end

-- Keep the notes of changed files. Return the changed paths and the paths of
-- the notes that this diff does not show.
local function attach_notes(tab, by_path)
  local files, unplaced, notes = {}, {}, {}
  for _, record in ipairs(tab.changed_files or {}) do
    local path = record.new_path or record.path or record.old_path
    files[#files + 1] = path
    for _, alias in ipairs { path, record.old_path } do
      for _, note in ipairs(by_path[alias] or {}) do
        notes[path] = notes[path] or {}
        table.insert(notes[path], note)
      end
      by_path[alias] = nil
    end
  end
  for path in pairs(by_path) do unplaced[#unplaced + 1] = path end
  table.sort(unplaced)
  tab.notes = next(notes) and notes or nil
  tab.diff_view_seen_generation = nil
  return files, unplaced
end

---Open a Commit Diff View from revision `request.left` to `request.right`, or
---to the working tree when `right` is nil, with Diff Notes. Each note has an
---absolute `path`, a `side` (1 old, 2 new), `line`, `end_line` and `text`.
---`request.place` holds `panes.place` options. `done(result)` runs after the
---changed files load: `{ pane, files, unplaced }`, or `{ error }`. The same
---range keeps its View and takes the new notes and title.
function git_view.open_diff(project, request, done)
  local session
  for _, candidate in pairs(panes.git_sessions) do
    if candidate.project_key == project_key(project) and candidate.git_view then session = candidate; break end
  end
  local view
  if session then view = session.git_view else session, view = git_view.open_log(project, { focus = false }) end
  if not view then return done({ error = "The Git View could not start" }) end
  when_model_ready(view, function(v)
    local git = v.model
    if not git.repo then return done({ error = "This Project is not in a Git repository" }) end
    local by_path = notes_by_path(git.repo.root, request.notes)
    local right = request.right or git.backend.WORKING_TREE
    local subject = request.title or (request.left .. " → " .. (request.right or "working tree"))
    local tab_view
    local tab, err = git:open_commit_diff({ kind = "commit_range", left = request.left, right = right, subject = subject },
      function(_, load_err, ready)
        if load_err then return done({ error = load_err.message or load_err.kind or tostring(load_err) }) end
        local files, unplaced = attach_notes(ready, by_path)
        core.log_quiet("Git View: diff %s..%s shows %d file(s); %d note path(s) not in it",
          request.left, right, #files, #unplaced)
        local pane = tab_view and panes.pane_for_view(tab_view)
        done({ pane = pane and pane.id, files = files, unplaced = unplaced })
        core.redraw = true
      end)
    if not tab then return done({ error = err and (err.message or err.kind) or "The diff could not open" }) end
    tab.title = "Diff " .. subject
    tab_view = git_view.ensure_tab_view(session, tab, false)
    if not panes.pane_for_view(tab_view) then
      panes.place(function() return tab_view end, request.place)
    elseif request.place.focus then
      activate_git_tab_view(session, tab_view)
    end
  end)
end

function git_view.save_state(session)
  if not session or not session.git_view or not session.git_view.model then return nil end
  return {
    kind = "git",
    session_key = session.key,
    hidden = session.hidden and true or false,
    model = session.git_view.model:get_state(),
  }
end

function git_view.restore_state(project, state, opts)
  local key = state and state.session_key
  local existing = key and panes.git_sessions[key]
  if existing and existing.git_view then
    if retained_session_is_stale(existing) or not retained_session_has_live_view(existing) then
      panes.git_sessions[key] = nil
      existing = nil
    end
  end
  if existing and existing.git_view then
    if state and state.model then existing.git_view.model:apply_state(state.model) end
    existing.git_model = existing.git_view.model
    install_model_update_hook(existing)
    git_view.sync_tab_views(existing)
    existing.git_view.refresh_started = false
    existing.git_view.refresh_inflight = false
    existing.git_view.refresh_callbacks = nil
    if state and state.hidden then
      existing:hide()
    else
      if not opts or opts.focus ~= false then existing:show() else existing.hidden = false end
      existing.git_view:set_refresh_pending()
    end
    return existing, existing.git_view
  end
  opts = copy_options(opts)
  opts.state = state
  opts.session_key = key
  return git_view.open_log(project, opts)
end

local function open_local_changes(view, filename)
  when_model_ready(view, function(v)
    local repo = v.model.repo
    local path = filename and repo and common.path_belongs_to(filename, repo.root)
      and common.relative_path(common.normalize_path(repo.root), filename)
    local tab, err = v.model:open_working_tree_diff(function(_, _, ready)
      local opened = git_view.ensure_tab_view(v.git_session, ready, false)
      if ready.selected_file_path then
        opened:select_changed_file_point({
          index = ready.selected_file, record = ready.changed_files[ready.selected_file],
        })
      end
      git_view.ensure_tab_view(v.git_session, ready, true)
      core.redraw = true
    end, { selected_file_path = path })
    if not tab and err then core.warn("Git View: Cannot open the Local Changes Diff: %s", err.message or err.kind) end
  end)
end

---Open the Local Changes Diff of `project` at the file `filename`.
function git_view.open_local_changes(project, filename)
  local _, view = git_view.open_log(project, { focus = false })
  open_local_changes(view, filename)
end

-- Opens the whole work of `checkout`: its commits since it left the main branch, with the changed files in its folder.
-- Without commits, it opens the Local Changes Diff.
local function open_checkout_diff(checkout)
  -- A worktree is another folder of the same repository, so it needs no Project of its own.
  local place = {path = common.normalize_path(checkout.path)}
  if (checkout.ahead or 0) == 0 or not checkout.main then return git_view.open_local_changes(place) end
  backend.run_git(place.path, {"merge-base", "refs/heads/" .. checkout.main, checkout.head}, {}, function(result, err)
    local base = not err and result and result.stdout:match("%x+")
    if not base then return core.warn("Git View: %s and %s have no common commit", checkout.name, checkout.main) end
    git_view.open_diff(place, {left = base, title = checkout.name, place = {placement = "new", focus = true}},
      function(opened)
        if opened.error then core.warn("Git View: Cannot open %s: %s", checkout.name, opened.error) end
      end)
  end)
end

-- The commands of a branch's row in the Project Sidebar. The row gives them its `checkout`.
command.add(function() return (command.get_invocation_context() or {}).checkout ~= nil end, {
  ["git:open_checkout_diff"] = function() open_checkout_diff(command.get_invocation_context().checkout) end,
  ["git:copy_checkout_path"] = function()
    system.set_clipboard(common.normalize_path(command.get_invocation_context().directory))
  end,
  ["git:show_checkout_in_folder"] = function()
    common.show_in_folder(common.normalize_path(command.get_invocation_context().directory))
  end,
})

command.add(nil, {
  ["git:open_log"] = command.palette(function()
    git_view.open_log()
  end, {
    keywords = { "version control", "history", "changes" },
    opens_view = true,
  }),

  ["git:reload"] = command.palette(function()
    local session, view = active_or_open_view()
    if view then view.model:refresh_log(function() core.redraw = true end) end
  end),

  ["git:open_selected_commit_diff"] = {
    perform = function()
      local session, view = active_or_open_view()
      local function open_diff(v)
        v:sync_selection_from_pane()
        local source = v:model_tab()
        if source and source.kind == "file_history" and source.loading then
          v.model:load_file_history(source, function() open_diff(v) end)
          return
        end
        local tab, err = v.model:open_selected_commit_diff(source, function() core.redraw = true end)
        if tab then git_view.ensure_tab_view(v.git_session, tab, true) end
      if not tab and err then core.warn("Git View: Cannot open the selected Commit Diff: %s", err.message or err.kind) end
      end
      when_model_ready(view, open_diff)
    end,
    metadata = { opens_view = true },
  },

  ["git:open_working_tree_diff"] = command.palette(function()
    local filename = active_file_path()
    local _, view = active_or_open_view({ focus = false })
    open_local_changes(view, filename)
  end, { opens_view = true }),

  ["git:show_file_history"] = command.palette(function()
    local filename = active_file_path()
    if not filename then
      core.warn("Git View: File History requires a file-backed View")
      return
    end
    show_git_progress("Loading File History…")
    backend.repo_for_path_async(filename, function(repo, err)
      if not repo then
        core.warn("Git View: Cannot show File History: %s", err and (err.message or err.kind) or "repository not found")
        return
      end
      local project = project_for_repo(repo)
      local session, view = git_view.open_log(project, { focus = false })
      when_model_ready(view, function(v)
        if v.model.repo and not common.path_equals(repo.root, v.model.repo.root) then
          v.model.repo = repo
        end
        local presented = false
        local function present_history(_, _, ready)
          if presented then return end
          if not (ready and ready.kind == "file_history") then return end
          presented = true
          local history_view = git_view.ensure_tab_view(v.git_session, ready, true)
          local _, diff_err = history_view:open_history_diff_view(ready)
          if diff_err and diff_err ~= "Git history preview is not available" then
            local message = type(diff_err) == "table" and (diff_err.message or diff_err.kind) or diff_err
            core.warn("Git View: Cannot open File History Diff: %s", message)
          end
          core.redraw = true
        end
        local tab, tab_err = v.model:open_file_history(repo.relpath, present_history)
        if tab and not tab.loading and not tab.preview_loading then present_history(nil, nil, tab) end
        if not tab and tab_err then core.warn("Git View: Cannot show File History: %s", tab_err.message or tab_err.kind) end
        core.redraw = true
      end)
    end)
  end, { opens_view = true }),

  ["git:show_selection_history"] = command.palette(function()
    if not active_file_path() then
      core.warn("Git View: Selection History requires a file-backed View")
      return
    end
    local filename, start_line, end_line = active_selection_line_range()
    if not filename then
      core.warn("Git View: Selection History requires selected text")
      return
    end
    show_git_progress("Loading Selection History…")
    backend.repo_for_path_async(filename, function(repo, err)
      if not repo then
        core.warn("Git View: Cannot show Selection History: %s", err and (err.message or err.kind) or "repository not found")
        return
      end
      local project = project_for_repo(repo)
      local session, view = git_view.open_log(project, { focus = false })
      when_model_ready(view, function(v)
        if v.model.repo and not common.path_equals(repo.root, v.model.repo.root) then v.model.repo = repo end
        local presented = false
        local function present_history(_, _, ready)
          if presented then return end
          if not (ready and ready.kind == "file_history") then return end
          presented = true
          local history_view = git_view.ensure_tab_view(v.git_session, ready, true)
          local _, diff_err = history_view:open_history_diff_view(ready)
          if diff_err and diff_err ~= "Git history preview is not available" then
            local message = type(diff_err) == "table" and (diff_err.message or diff_err.kind) or diff_err
            core.warn("Git View: Cannot open Selection History Diff: %s", message)
          end
          core.redraw = true
        end
        local tab, tab_err = v.model:open_selection_history(
          repo.relpath, start_line, end_line, present_history
        )
        if tab and not tab.loading and not tab.preview_loading then present_history(nil, nil, tab) end
        if not tab and tab_err then core.warn("Git View: Cannot show Selection History: %s", tab_err.message or tab_err.kind) end
        core.redraw = true
      end)
    end)
  end, { opens_view = true }),

  ["git:open_file_working_tree_diff"] = command.palette(function()
    local filename = active_file_path()
    local info = filename and system.get_file_info(filename)
    if not filename or info and info.type == "dir" then
      core.warn("Git View: File Diff requires a file-backed View")
      return
    end
    local target_pane = panes.active()
    show_git_progress("Loading Current File Diff…")
    backend.repo_for_path_async(filename, function(repo, err)
      if not repo then
        core.warn("Git View: Cannot open File Diff: %s", err and (err.message or err.kind) or "repository not found")
        return
      end
      local project = project_for_repo(repo)
      local session, view = git_view.open_log(project, { focus = false })
      when_model_ready(view, function(v)
        v.model.repo = repo
        local path = repo.relpath:gsub("\\", "/")
        local tab, tab_err = v.model:open_working_tree_diff(function(_, load_err, ready)
          if load_err then
            core.warn("Git View: Cannot open File Diff: %s", load_err.message or load_err.kind)
            return
          end
          if ready.selected_file_path ~= path then
            core.warn("Git View: No Local Changes for %s", path)
            return
          end
          local source = git_view.ensure_tab_view(v.git_session, ready, false)
          source:open_file_comparison(source:pane_view("file-list"), function(done)
            done(ready)
            return true
          end, function()
            return ready.selected_file_path == path
          end, { pane = target_pane })
          core.redraw = true
        end, {
          selected_file_path = path,
        })
        if not tab and tab_err then core.warn("Git View: Cannot open File Diff: %s", tab_err.message or tab_err.kind) end
      end)
    end)
  end, { opens_view = true }),

  ["git:copy_selected_commit_hash"] = command.palette(function()
    local view = active_git_view()
    local commit = view and view.model:selected_commit(view:model_tab())
    if not (commit and commit.hash) then
      core.warn("Git View: No commit hash is selected")
      return false
    end
    system.set_clipboard(commit.hash)
    return true
  end),

  ["git:copy_selected_commit_message"] = command.palette(function()
    local view = active_git_view()
    local commit = view and view.model:selected_commit(view:model_tab())
    if not commit then
      core.warn("Git View: No commit is selected")
      return false
    end
    local message = commit.subject or ""
    if commit.body and commit.body ~= "" then message = message .. "\n\n" .. commit.body end
    system.set_clipboard(message)
    return true
  end),

  ["git:open_selected_historical_buffer"] = {
    perform = function()
      local view = active_git_view()
      if not view then
        core.warn("Git View: Open a Commit Diff View before opening a Historical Buffer")
        return
      end
      local request, request_err = view.model:selected_historical_buffer(view:model_tab())
      if not request then
        core.warn("Git View: Cannot open a Historical Buffer: %s", request_err.message or request_err.kind)
        return
      end
      if historical_buffer.activate_existing(request.repo, request.rev, request.relpath) then
        core.redraw = true
        return
      end
      view.model.backend.file_at(request.repo, request.rev, request.relpath, {}, function(text, err)
        if err then
          core.warn("Git View: Cannot open a Historical Buffer: %s", err.message or err.kind)
          return
        end
        local _, open_err = historical_buffer.open(request.repo, request.rev, request.relpath, text or "")
        if open_err then
          core.warn("Git View: Cannot open a Historical Buffer: %s", open_err.message or open_err.kind or open_err)
          return
        end
        core.redraw = true
      end)
    end,
    metadata = { opens_view = true },
  },

})

command.add(function()
  local view = focused_git_view()
  return view and view.tab_id == "log" and view.model.repo
    and #view:pane_view("log-list"):get_selected_rows() > 1, view
end, {
  ["git:copy_range_patch"] = command.palette(function(view)
    local revision, selection_err = view:sync_log_selection()
    if not (revision and revision.kind == "commit_range") then
      core.warn("Git View: Cannot copy a range patch: %s",
        selection_err and selection_err.message or "Select a commit range")
      return
    end
    local repo, count = view.model.repo, revision.count
    core.log_quiet("Git View copying range patch: %d commits, %s → %s",
      count, revision.left, revision.right)
    view.model.backend.diff_patch(repo, revision.left, revision.right, {}, function(patch, err)
      if err then
        core.warn("Git View: Cannot copy a range patch: %s", err.message or err.kind)
        return
      end
      system.set_clipboard(patch)
      core.log("Git View: Copied range patch (%d commits, %d bytes)", count, #patch)
    end)
  end),
})

command.add(function()
  local view = focused_git_view()
  if view then return true, view end
  return false
end, {
  ["git:select_next_row"] = function(view)
    if view and view.select_relative then view:select_relative(1) end
  end,

  ["git:select_previous_row"] = function(view)
    if view and view.select_relative then view:select_relative(-1) end
  end,

  ["git:focus_diff_pane"] = function(view)
    if view and view.focus_diff_pane then view:focus_diff_pane() end
  end,
})

local function save_selected_buffers(repo, paths)
  if not (repo and repo.root and core.buffer_registry) then return true end
  local selected = {}
  for _, path in ipairs(paths) do selected[path:gsub("\\", "/")] = true end
  for _, buffer in ipairs(core.buffer_registry:list()) do
    if buffer.abs_filename and buffer.is_dirty and buffer:is_dirty() then
      local relpath = common.relative_path(repo.root, buffer.abs_filename):gsub("\\", "/")
      if selected[relpath] then
        local ok, err = pcall(buffer.save, buffer)
        if not ok then return false, err end
      end
    end
  end
  return true
end

local function latest_commit(view)
  local model = view and view.model
  local tab = model and model.log_tab and model:log_tab()
  for _, commit in ipairs(tab and tab.commits or {}) do
    if commit and commit.hash and commit.kind ~= "working_tree" then return commit end
  end
end

-- Capture file menu targets before the prompt takes focus. Never expand a folder into a commit.
function git_view.add_file_commit_items(items, filenames)
  if not items or not filenames or #filenames == 0 then return items end
  local status = require "plugins.file_git_status"
  local repo, has_head, paths, verb = nil, false, {}, nil
  for _, filename in ipairs(filenames) do
    if require("core.fs").on_machine(filename) or require("core.project_paths").is_read_only(filename) then return items end
    local info = status:lookup(filename, false)
    local kind = info and info.kind
    if info and info.error or kind == "ignored" or kind == "unmerged" or kind == "renamed" then return items end
    if not kind then
      local buffer = core.buffer_registry and core.buffer_registry:find(filename)
      if not buffer or not buffer:is_dirty() or not status:is_settled(filename, false) then return items end
      kind = "modified"
    end
    local state = status:state_for(filename, false)
    if not state or repo and repo ~= state.repo then return items end
    repo = state.repo
    has_head = state.controller.has_head
    paths[#paths + 1] = common.relative_path(repo.root, filename):gsub("\\", "/")
    local action = (kind == "added" or kind == "untracked") and "Add" or kind == "deleted" and "Delete" or "Update"
    verb = (not verb or verb == action) and action or "Update"
  end
  local args = {{ repo = repo, paths = paths, count = #paths, backend = backend, verb = verb }}
  local noun = #paths == 1 and "File" or "Selected Files"
  items[#items + 1] = "-"
  items[#items + 1] = { label = "Commit " .. noun .. "…", command = "git:commit_selected_files", args = args }
  if has_head then
    items[#items + 1] = { label = "Amend with " .. noun .. "…", command = "git:commit_amend_selected_files", args = args }
  end
  return items
end

local function commit_context(target)
  if type(target) == "table" and target.repo and target.paths then return true, target end
  local pane = core.active_view
  local view = pane and pane.git_owner_view
  if not view then return false end
  local paths, count = view:selected_unstaged_paths(pane)
  if #paths == 0 then return false end
  return true, { repo = view.model.repo, backend = view.model.backend, view = view, paths = paths, count = count }
end

local function prompt_commit(target, amend_message, body)
  local paths, file_count = target.paths, target.count
  local noun = file_count == 1 and "file" or "files"
  local summary = paths[#paths]:match("[^/]+$")
  if file_count == 2 and #paths == 2 then
    local first = paths[1]:match("[^/]+$")
    summary = first == summary and table.concat(paths, " and ") or first .. " and " .. summary
  elseif file_count > 1 then summary = file_count .. " files" end
  core.global_prompt_bar:enter(string.format("%s message (%d %s)", amend_message and "Amend commit" or "Commit", file_count, noun), {
    text = amend_message or (target.verb or "Update") .. " " .. summary,
    select_text = true,
    show_suggestions = false,
    validate = function(message)
      if message:find("%S") then return true end
      core.warn("Git View: Enter a commit message")
      return false
    end,
    submit = function(message)
      local saved, save_err = save_selected_buffers(target.repo, paths)
      if not saved then
        core.warn("Git View: Cannot save a selected Buffer before commit: %s", tostring(save_err))
        return
      end
      show_git_progress(string.format("%s %d selected %s…", amend_message and "Amending" or "Committing", file_count, noun))
      local commit = amend_message and target.backend.amend_files or target.backend.commit_files
      if body and body:find("%S") then message = message .. "\n\n" .. body end
      commit(target.repo, paths, message, function(_, err)
        if err then
          core.warn("Git View: Cannot commit the selected files: %s", err.message or err.kind)
          return
        end
        require("plugins.file_git_status"):request(target.repo.root, "commit")
        if target.view then target.view.model:refresh_log(function() core.redraw = true end) end
      end)
    end,
  })
end

command.add(commit_context, {
  ["git:commit_selected_files"] = command.palette(function(target) prompt_commit(target) end),
})

command.add(function(arg)
  local valid, target = commit_context(arg)
  if not valid then return false end
  local commit = latest_commit(target.view)
  return not target.view or commit ~= nil, target, commit
end, {
  ["git:commit_amend_selected_files"] = command.palette(function(target, commit)
    if commit then return prompt_commit(target, commit.subject or "", commit.body) end
    local origin = core.active_view
    backend.run_git(target.repo, { "log", "-1", "--format=%s%x00%b" }, {}, function(result, err)
      if err then core.warn("Cannot amend: %s", err.message or err.kind); return end
      local subject, body = result.stdout:match("^(.-)%z(.*)$")
      if core.active_view == origin then prompt_commit(target, subject or "", body) end
    end)
  end),
})

local function close_git_view_tab(view)
  if not view then return end
  local session = view.git_session
  if view.tab_id == "log" and session then
    local pane = pane_for_session(session)
    local active = pane and pane.current_view
    if active and active.model == view.model and active.tab_id ~= "log" then view = active end
  end
  if view.tab_id == "log" then
    remove_pane_view(view)
    return
  end
  local pane = panes.pane_for_view(view)
  for i, tab in ipairs(view.model.tabs or {}) do
    if tab.id == view.tab_id and tab.closable then
      if view.dispose_tab_resources then view:dispose_tab_resources(tab) end
      if view.model.dispose_tab then view.model:dispose_tab(tab) end
      table.remove(view.model.tabs, i)
      break
    end
  end
  if session and session.git_tab_views then session.git_tab_views[view.tab_id] = nil end
  local previous_active = core.active_view
  remove_pane_view(view)
  local active = pane and panes.contains(pane) and pane.current_view
  if previous_active == view or previous_active and previous_active.git_owner_view == view then
    local focus_target = active and active.model == view.model and active or session and session.git_view
    if focus_target and focus_target ~= view and focus_target.focus_list_pane then
      focus_target:focus_list_pane()
    end
  end
  core.redraw = true
end

command.add(function()
  local view = focused_git_view()
  if view then return true, view end
  return false
end, {
  ["git:focus_list_pane"] = function(view)
    if view and view.focus_list_pane then view:focus_list_pane() end
  end,
  ["git:activate_selected_row"] = function(view)
    if not view then return end
    local diff_tab, err = view:activate_selected_point(function() core.redraw = true end)
    if not diff_tab and err then core.warn("Git View: Cannot activate the selected row: %s", err.message or err.kind) end
  end,
  ["git:close_selected_tab"] = close_git_view_tab,
})

command.add(function()
  local view = core.active_view
  return view and view.git_owner_view and view.set_row_selection_mode ~= nil, view
end, {
  ["git:toggle_row_selection_mode"] = command.palette(function(view)
    view:set_row_selection_mode(not view.row_selection_mode)
    core.log_quiet("Git View %s Row Selection Mode: %s", view.git_pane, tostring(view.row_selection_mode))
  end),
})
command.set_status("git:toggle_row_selection_mode", function()
  return core.active_view and core.active_view.row_selection_mode
end)

command.add(function()
  local view = core.active_view
  return view and view.git_owner_view and view.row_selection_mode == false
    and view.set_row_selection_mode ~= nil, view
end, {
  ["git:exit_text_selection_mode"] = function(view)
    view:set_row_selection_mode(true)
    core.log_quiet("Git View %s returned to Row Selection Mode", view.git_pane)
  end,
})

keymap.add({
  ["escape"] = "git:exit_text_selection_mode",
  ["f2"] = "git:toggle_row_selection_mode",
  ["ctrl+k"] = "git:open_log",
  ["return"] = "git:activate_selected_row",
})

if not core.__git_focus_refresh_wrapped then
  core.__git_focus_refresh_wrapped = true
  local previous_on_event = core.on_event
  local git_focus_was_lost = false
  core.on_event = function(type, ...)
    local result = previous_on_event(type, ...)
    if type == "focuslost" then
      git_focus_was_lost = true
    elseif type == "focusgained" and git_focus_was_lost then
      git_focus_was_lost = false
      local view = active_git_view()
      if view then
        view:set_refresh_pending(nil, true)
        core.log_quiet("Git View requested refresh after application focus returned")
      end
    end
    return result
  end
end

return git_view
