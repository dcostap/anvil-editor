-- mod-version:3
local core = require "core"
local command = require "core.command"
local common = require "core.common"
local storage = require "core.storage"
local project_paths = require "core.project_paths"
local machine_project = require "core.machine_project"
local language_mode = require "core.language_mode"
local panes = require "core.panes"
local diffview = require "plugins.diffview"
local untitled_recovery = require "plugins.untitled_recovery"

local STORAGE_MODULE = "ws"

-- Saves during use bound how much Workspace state a crash loses. A save waits
-- for activity to settle, but never longer than the maximum delay.
local SAVE_QUIET_SECONDS = 1
local SAVE_MAX_DELAY_SECONDS = 10
local SAVE_EVENTS = {
  keypressed = true, textinput = true, mousepressed = true, mousereleased = true,
  mousewheel = true, filedropped = true, textdropped = true, singleinstanceopen = true,
}

local function invalid_workspace_filename(filename)
  return type(filename) == "string" and filename:find("[%z\1-\31]") ~= nil
end

local function view_has_invalid_named_file(view)
  local buffer = view and view.buffer
  return buffer
     and not buffer.intellij_untitled
     and (invalid_workspace_filename(buffer.filename) or invalid_workspace_filename(buffer.abs_filename))
end

local function close_unattached_view_buffer(view)
  local buffer = view and view.buffer
  if not buffer then return end
  for _, open_buffer in ipairs(core.buffers or {}) do
    if open_buffer == buffer then
      if #core.get_views_referencing_buffer(buffer) == 0 then
        if core.buffer_registry then core.buffer_registry:remove(buffer, true) end
      end
      return
    end
  end
end

local loaded_workspace_key
local loaded_workspace_path
local client_path_settings
local suppress_next_exit_workspace_save = false
-- False while a Project's Workspace restores. Saves during use would replace
-- the saved state with the partly restored one.
core.workspace_restored = false
local pending_save
local save_thread_running = false
local last_saved_key
local last_saved_text
local last_saved_groups
local save_failed = false
-- What the Journal last said about each Pane.
local journal_panes = {}

local function skip_workspace()
  return core.wait_window or core.empty_window_request == true
end

local slots = require "core.workspace_slots"
local workspace_key_entries_for = slots.for_project
local count_saved_views = slots.count_views
local function matching_workspace_entries(project_dir)
  return slots.matching(project_dir, storage.load)
end


local function clear_duplicate_workspace_entries(entries, keep_key)
  for _, entry in ipairs(entries) do
    if entry.key ~= keep_key and storage.snapshot(STORAGE_MODULE, entry.key) then
      storage.clear(STORAGE_MODULE, entry.key)
      if core.log_quiet then
        core.log_quiet(
          "Workspace: removed duplicate state %s for %s",
          entry.key,
          tostring(entry.workspace and entry.workspace.path)
        )
      end
    end
  end
end


local function allocate_workspace_key(project_dir)
  local basename = common.basename(project_dir)
  local used_ids = {}
  for _, entry in ipairs(workspace_key_entries_for(project_dir)) do
    used_ids[entry.id] = true
  end
  local id = 1
  while used_ids[id] do
    id = id + 1
  end
  return basename .. "-" .. id
end


local function loaded_key_for(project_dir)
  if loaded_workspace_key
  and loaded_workspace_path
  and common.path_equals(loaded_workspace_path, project_dir) then
    return loaded_workspace_key
  end
end


local function consume_workspace(project_dir)
  local entries = matching_workspace_entries(project_dir)
  client_path_settings = nil
  if #entries == 0 then
    loaded_workspace_key = nil
    loaded_workspace_path = nil
    return nil
  end

  local chosen = entries[1]
  if machine_project.current then client_path_settings = chosen.workspace.project_paths end
  -- Keep the chosen workspace file durable. Local Project Paths are stored in
  -- workspace state; deleting the restored file makes them depend on a later
  -- clean exit/save and loses them after restart/crash. Only remove duplicate
  -- workspace slots for the same project.
  clear_duplicate_workspace_entries(entries, chosen.key)
  -- The restore can leave out Views, such as missing files. Keep the state from before it.
  local kept, keep_err = storage.snapshot(STORAGE_MODULE, chosen.key)
  if not kept then core.log_quiet("Workspace: no snapshot of %s: %s", chosen.key, tostring(keep_err)) end
  loaded_workspace_key = chosen.key
  loaded_workspace_path = chosen.workspace.path or project_dir
  if core.log_quiet then
    core.log_quiet(
      "Workspace: restored %s for %s with %d view(s), consumed %d duplicate(s)",
      chosen.key,
      tostring(chosen.workspace.path),
      chosen.saved_view_count,
      math.max(0, #entries - 1)
    )
  end
  return chosen.workspace
end


---@param view core.view
local function save_view(view)
  local state = view:get_state()
  local module = view:get_module()
  if state and invalid_workspace_filename(state.filename) then
    if core.log_quiet then core.log_quiet("Workspace: skipped view with invalid filename %q", state.filename) end
    return nil
  end
  if view_has_invalid_named_file(view) then
    if core.log_quiet then core.log_quiet("Workspace: skipped view with invalid buffer filename %q", view.buffer.filename or view.buffer.abs_filename) end
    return nil
  end
  if state and state.filename and view.buffer and view.buffer.new_file and not view.buffer.intellij_untitled then
    if core.log_quiet then core.log_quiet("Workspace: skipped missing named file view %q", state.filename) end
    return nil
  end
  if state and module then
    return {
      module = module,
      active = (core.active_view == view),
      state = state,
    }
  end
end


local function load_view(t, times, shared_id)
  t.module = t.module or (t.type == "buffer" and "core.editor")
  if t.module then
    local View = require(t.module)
    -- compatibility with old state data
    if t.scroll then
      t.state = {
        scroll = t.scroll,
        filename = t.filename,
        selection = t.selection,
        crlf = t.crlf,
        text = t.text
      }
    end
    if t.state and invalid_workspace_filename(t.state.filename) then
      if core.log_quiet then core.log_quiet("Workspace: skipped invalid filename from saved state %q", t.state.filename) end
      return nil
    end
    local deadline = times and t.module == "plugins.terminal" and t.state and times[t.state.session_id] or nil
    local view = View and View.from_state(t.state, deadline, t.module == "plugins.terminal" and "workspace" or nil, shared_id)
    if view_has_invalid_named_file(view) then
      if core.log_quiet then core.log_quiet("Workspace: dropped invalid named file restored from saved state %q", view.buffer.filename or view.buffer.abs_filename) end
      close_unattached_view_buffer(view)
      return nil
    end
    if view and view.buffer and view.buffer.filename and (view.buffer.file_missing
        or (view.buffer.new_file and not view.buffer.intellij_untitled)) then
      if core.log_quiet then core.log_quiet("Workspace: skipped missing named file from saved state %q", view.buffer.filename) end
      close_unattached_view_buffer(view)
      return nil
    end
    return view
  end
end


local function refresh_project_path_consumers(reason)
  local ok, filetree = pcall(require, "plugins.filetree")
  if ok and filetree and filetree.refresh_preserving_selection_paths then
    filetree:refresh_preserving_selection_paths(true)
    if core.log_quiet then
      core.log_quiet("Workspace: refreshed File Tree after Project Path state change (%s)", tostring(reason or "workspace"))
    end
  end
end

function core.refresh_project_path_consumers(reason)
  return refresh_project_path_consumers(reason)
end

-- A save during use writes on a worker, so a slow disk cannot stop the UI. The save thread
-- waits for it. A save at a Project switch or at exit writes at once, after that write ends.
local background_write
-- A save at exit waits this long for a write during use. Then it writes anyway.
local BACKGROUND_WRITE_WAIT_SECONDS = 5

-- One line for each Pane that opened, closed, snoozed, woke or shows another Terminal Session since the last save, and
-- for each Pi that started or ended in one.
local function journal_changes(key)
  local lines, now = {}, {}
  local session_of = require("core.snoozed_panes").session
  local first = key ~= journal_panes.key
  if first then
    journal_panes = {key = key, panes = {}, groups = {}}
    lines[1] = "Project " .. core.root_project().path
    for _, item in ipairs(panes.unrestored) do
      lines[#lines + 1] = string.format("not restored %s session=%s", item.record.id,
        tostring(item.record.view.state.session_id))
    end
  end
  for _, pane in ipairs(panes.ordered()) do
    local view = pane.current_view
    local session, snoozed = session_of(pane), pane.group.snoozed == true
    local item = {session = session, snoozed = snoozed, text = string.format("%s session=%s name=%q", pane.id,
      tostring(session), tostring(view.get_name and view:get_name()))}
    local old = journal_panes.panes[pane.id]
    local change = not old and (first and "has" or "opened") or old and old.session ~= session and "shows"
      or old and old.snoozed ~= snoozed and (snoozed and "snoozed" or "woke")
    if change then lines[#lines + 1] = change .. " " .. item.text .. (snoozed and change ~= "snoozed" and " snoozed" or "") end
    if view.terminal_view and view.session_id == session then
      local ran = old and old.session == session and old.pi
      -- The program is unknown while the View connects, so only an idle shell is proof that Pi ended.
      item.pi = view.agent_app == "pi" or ran and not (view.state == "running" and view.busy == false)
      item.stopped = view.pi_stopped
      if item.stopped and not (old and old.stopped) then lines[#lines + 1] = "Pi stopped " .. item.text
      elseif item.pi and not ran and not change then lines[#lines + 1] = "Pi started " .. item.text
      -- The shell's own title replaced the title of Pi.
      elseif ran and not item.pi then lines[#lines + 1] = "Pi ended " .. old.text end
    end
    now[pane.id] = item
  end
  for id, old in pairs(journal_panes.panes) do
    if not now[id] then lines[#lines + 1] = "closed " .. old.text end
  end
  journal_panes.panes = now
  -- Snapshots hold the prompts, so a line gives only a prompt's length.
  local groups = {}
  for _, group in ipairs(panes.tab_groups) do
    groups[group.id] = string.format("%s name=%q wakes=%s prompt=%d", group.id, group.name,
      group.wake and require("core.wakeup").text(group.wake) or "never", #(group.prompt or ""))
    if groups[group.id] ~= journal_panes.groups[group.id] then lines[#lines + 1] = "group " .. groups[group.id] end
  end
  for id, text in pairs(journal_panes.groups) do
    if not groups[id] then lines[#lines + 1] = "removed group " .. text end
  end
  journal_panes.groups = groups
  return lines
end

local function write_in_background(key, workspace, history, journal)
  local write = { done = false }
  local function finish(success, err)
    write.done, write.success, write.error = true, success, err
  end
  write.job = require("core.worker_pool").named("storage", { worker_count = 1 }):submit {
    kind = "storage_save", priority = "background",
    payload = { userdir = USERDIR, module = STORAGE_MODULE, key = key, value = workspace, history = history,
      journal = journal },
    on_result = function(message) finish(message.payload.success, message.payload.error) end,
    on_error = function(message) finish(false, message.error) end,
    on_cancelled = function() finish(false, "save cancelled") end,
  }
  if not write.job then
    require("core.journal").append(key, journal)
    return storage.save(STORAGE_MODULE, key, workspace, { history = history })
  end
  background_write = write
  while not write.done do coroutine.yield(0.01) end
  if background_write == write then background_write = nil end
  return write.success, write.error
end

local function wait_for_background_write()
  local write = background_write
  local deadline = system.get_time() + BACKGROUND_WRITE_WAIT_SECONDS
  while write and not write.done and system.get_time() < deadline do
    require("core.worker_pool").named("storage"):drain { max_ms = 10, max_messages = 100 }
    if not write.done then system.sleep(0.001) end
  end
end

---@param during_use? boolean A save while the Project stays open. It reuses the
---restored key and skips the write when nothing changed.

local function save_workspace(during_use)
  if skip_workspace() then
    if not during_use then core.log_quiet("Workspace: skipped save for this window") end
    return true
  end
  -- The Panes do not show the saved layout yet, so a save now would replace it with a part of it.
  if not core.workspace_restored then
    core.log_quiet("Workspace: kept the saved state, because it did not finish its restore")
    return true
  end

  local project = core.root_project and core.root_project()
  if not (project and project.path) then return end

  local save_started = system.get_time()
  -- A Project on another Machine saves its key, so a local folder with the same path keeps its own Workspace.
  local project_dir = machine_project.root_key(project.path)
  local key = loaded_key_for(project_dir)
  if not (during_use and key) then
    local entries = matching_workspace_entries(project_dir)
    if not key then
      key = entries[1] and entries[1].key or allocate_workspace_key(project_dir)
    end
    clear_duplicate_workspace_entries(entries, key)
  end
  local discovery_ended = system.get_time()

  -- Untitled recovery flushes changed buffers on its own schedule. A save
  -- during use only needs the pending ones.
  untitled_recovery.flush_all("workspace save", not during_use)
  local recovery_ended = system.get_time()
  local pane_state = panes.save_workspace_state(save_view)
  local workspace = {
    version = 1,
    path = project_dir,
    pane_state = pane_state,
    project_paths = not machine_project.paths and project_paths.save_workspace_state() or client_path_settings,
    language_modes = language_mode.save_workspace_state(),
    visited_files = core.prune_visited_files and core.prune_visited_files() or core.visited_files,
    diff_layout = diffview.save_workspace_state(),
  }
  local snapshot_ended = system.get_time()
  local text = common.serialize(workspace, { sort = true })
  local serialization_ended = system.get_time()
  local journal = journal_changes(key)
  if during_use and key == last_saved_key and text == last_saved_text and #journal == 0 then return true end
  -- A change to the Panes or Tab Groups keeps a snapshot. Other changes, such as a cursor move, are too many.
  local groups = common.serialize(pane_state and {pane_state.groups, pane_state.tab_groups} or {}, { sort = true })
  local history = #journal > 0 or groups ~= last_saved_groups
  local saved, err
  if during_use then
    saved, err = write_in_background(key, workspace, history, journal)
  else
    wait_for_background_write()
    saved, err = storage.save(STORAGE_MODULE, key, workspace, { history = history })
    require("core.journal").append(key, journal)
  end
  if not saved then
    -- A retry follows. Show only the first failure in a row.
    local report = save_failed and core.log_quiet or core.error
    save_failed = true
    report("Could not save the Pane layout of %s: %s", project_dir, tostring(err))
    return false
  end
  local write_ended = system.get_time()
  last_saved_key, last_saved_text, last_saved_groups = key, text, groups
  save_failed = false
  loaded_workspace_key = key
  loaded_workspace_path = project_dir
  if core.log_quiet then
    core.log_quiet(
      "Workspace: saved %s for %s with %d view(s)%s",
      key,
      project_dir,
      count_saved_views(pane_state),
      during_use and " during use" or ""
    )
    core.log_quiet(
      "Workspace save timings: discovery=%.3fms recovery=%.3fms snapshot=%.3fms serialize=%.3fms write=%.3fms",
      (discovery_ended - save_started) * 1000,
      (recovery_ended - discovery_ended) * 1000,
      (snapshot_ended - recovery_ended) * 1000,
      (serialization_ended - snapshot_ended) * 1000,
      (write_ended - serialization_ended) * 1000
    )
  end
  return true
end


local function run_pending_saves()
  while pending_save do
    local now = system.get_time()
    local due = math.min(pending_save.due_at, pending_save.first_at + SAVE_MAX_DELAY_SECONDS)
    if now < due then
      coroutine.yield(due - now)
    else
      local reason = pending_save.reason
      pending_save = nil
      if core.workspace_restored then
        local ok, saved = core.try(save_workspace, true)
        if not ok or saved == false then
          local retry_at = system.get_time() + SAVE_MAX_DELAY_SECONDS
          pending_save = { first_at = retry_at, due_at = retry_at, reason = "retry failed save" }
        end
      else
        core.log_quiet("Workspace: skipped save during use (%s) before the Workspace restored", reason)
      end
    end
  end
  save_thread_running = false
end


---Saves the Workspace once activity settles.
---@param reason string
---@param delay? number Seconds of quiet before the save. Defaults to a short delay.
function core.request_workspace_save(reason, delay)
  local now = system.get_time()
  local due_at = now + (delay or SAVE_QUIET_SECONDS)
  if pending_save then
    pending_save.due_at = delay == 0 and due_at or math.max(pending_save.due_at, due_at)
  else
    pending_save = { first_at = now, due_at = due_at }
  end
  pending_save.reason = reason
  if not save_thread_running then
    save_thread_running = true
    core.add_thread(run_pending_saves)
  end
end


function core.save_workspace()
  return save_workspace()
end

local function workspace_ready(first_layout)
  core.workspace_restored = true
  -- Requests during the restore saved nothing.
  core.request_workspace_save("Workspace restored")
  -- The Machine can answer while a View yields during Workspace restore.
  if machine_project.paths then
    local _, changed = project_paths.load_workspace_state(machine_project.paths)
    if changed then refresh_project_path_consumers("Machine Project Paths") end
  end
  if system.is_hosted_surface() and not skip_workspace() and core.root_project() then
    require("core.shared_layout").start(core.root_project().path, first_layout)
  end
end

local function load_workspace()
  core.add_thread(function()
    local function restore_workspace_state()
      if skip_workspace() then
        core.visited_files = {}
        diffview.load_workspace_state(nil)
        language_mode.load_workspace_state(nil)
        project_paths.load_workspace_state(nil)
        core.log_quiet("Workspace: skipped restore for this window")
        return
      end

      local workspace = consume_workspace(machine_project.root_key(core.root_project().path))
      -- An error in one of these parts must not stop the restore of the Panes.
      core.try(diffview.load_workspace_state, workspace and workspace.diff_layout)
      core.try(language_mode.load_workspace_state, workspace and workspace.language_modes)
      core.try(function()
        local _, project_paths_changed = project_paths.load_workspace_state(
          machine_project.paths or workspace and workspace.project_paths,
          not machine_project.paths and workspace and workspace.directories
        )
        if project_paths_changed then
          refresh_project_path_consumers("workspace load")
        elseif core.log_quiet then
          core.log_quiet("Workspace: skipped unchanged Project Path consumer refresh")
        end
      end)
      core.try(function()
        if workspace and type(workspace.visited_files) == "table" then
          core.visited_files = workspace.visited_files
          local legacy_recent_files = type(core.visited_files[1]) == "string"
          if core.prune_visited_files then core.prune_visited_files() end
          if legacy_recent_files then
            core.log_quiet("Workspace: migrated path-only Recent Files to view/edit metadata")
          end
        end
      end)
      local times = workspace and system.is_hosted_surface() and require("core.snoozed_panes").read_times()
      local function load(t,id) return load_view(t,times,id) end
      local first
      if system.is_hosted_surface() and require("core.fs").machine then
        first = require("core.shared_layout").restore(core.root_project().path, workspace and workspace.pane_state, load)
      elseif workspace then
        panes.restore_workspace_state(workspace.pane_state, load)
      end
      untitled_recovery.restore_project(machine_project.root_key(core.root_project().path))
      return first
    end

    local ok, first = core.try(restore_workspace_state)
    if ok then return workspace_ready(first) end
    -- A save now would replace the saved layout with a part of it.
    core.error("The Panes of this Project did not restore. Anvil keeps the saved layout, and saves no changes to it "
      .. "until you load the Project again")
  end)
end


if not core.__workspace_hooks_installed then
  core.__workspace_hooks_installed = true

  local function close_workspace_views()
    for _, pane in ipairs(panes.ordered()) do
      for _, view in ipairs(panes.views(pane)) do
        if view.context == "workspace" and view.on_workspace_close then core.try(view.on_workspace_close, view) end
      end
    end
  end

  local set_project = core.set_project
  function core.set_project(project)
    local was_empty_window = core.empty_window_request
    core.try(save_workspace)
    close_workspace_views()
    core.workspace_restored = false
    if was_empty_window then
      core.empty_window_request = false
      core.log_quiet("Workspace: enabled persistence after the empty window opened a Project")
    end
    project = set_project(project)
    if not project then return false end
    core.try(load_workspace)
    return project
  end

  local open_project_in_same_window = core.open_project_in_same_window
  function core.open_project_in_same_window(project, ...)
    if system.is_hosted_surface() then return open_project_in_same_window(project, ...) end
    local flush = untitled_recovery.flush_all("same-window Project switch", true)
    if not flush.all_safe then return false end
    suppress_next_exit_workspace_save = true
    local result = table.pack(pcall(open_project_in_same_window, project, ...))
    if not result[1] then
      suppress_next_exit_workspace_save = false
      error(result[2], 0)
    end
    if suppress_next_exit_workspace_save then
      suppress_next_exit_workspace_save = false
    end
    return table.unpack(result, 2, result.n)
  end

  local exit = core.exit
  function core.exit(quit_fn, force)
    if force then
      core.begin_shutdown_diagnostics()
      system.log_shutdown("Workspace exit save begin")
      if suppress_next_exit_workspace_save then
        suppress_next_exit_workspace_save = false
        if core.log_quiet then
          core.log_quiet(
            "Workspace: skipped forced-exit save for %s during same-window project switch",
            tostring(core.root_project() and core.root_project().path)
          )
        end
      else
        core.try(save_workspace)
      end
      system.log_shutdown("Workspace exit save end")
      close_workspace_views()
    end
    exit(quit_fn, force)
  end

  local on_event = core.on_event
  function core.on_event(type, ...)
    local result = on_event(type, ...)
    if type == "focuslost" then
      core.request_workspace_save(type, 0)
    elseif SAVE_EVENTS[type] then
      core.request_workspace_save(type)
    end
    return result
  end

  -- Covers Views opened without input, such as files sent by another process.
  local set_active_view = core.set_active_view
  function core.set_active_view(view, focus_context)
    focus_context = focus_context or core.focus_change_context(2)
    local result = set_active_view(view, focus_context)
    core.request_workspace_save("active view")
    return result
  end
end

local run = core.run
function core.run(...)
  if #core.buffers == 0 then
    core.try(load_workspace)
  else
    -- Files opened at startup replace the saved Workspace; the exit save
    -- already treats this session as the current state.
    local workspace = not skip_workspace() and consume_workspace(machine_project.root_key(core.root_project().path))
    diffview.load_workspace_state(workspace and workspace.diff_layout)
    workspace_ready()
  end
  require("core.snoozed_panes").start()
  core.run = run
  return core.run(...)
end
