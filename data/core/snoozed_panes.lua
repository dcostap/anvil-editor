-- Snoozed Panes. The Project Sidebar saves each Snooze time by Terminal Session, then asks this Project to snooze
-- or wake the Terminal's Pane. Saved times also repair a Workspace whose Snooze flags were not saved yet.
-- A Snoozed Pane without a saved time wakes too, so a lost time cannot hide a Pane. Snoozed Panes can share a Pane
-- Group. Each keeps its own time, and leaves the group when it wakes before the others.
local core = require "core"
local panes = require "core.panes"
local layout = require "core.pane_layout"
local storage = require "core.storage"

local snoozed_panes = {}
-- Counts the changes that follow a new saved time. Times that a worker read before such a change are old.
local changes = 0

-- How often, in seconds, this Project compares the Snooze times with the clock.
local INTERVAL = 5

-- The Terminal Session that the Pane shows, or else one that its history keeps.
function snoozed_panes.session(pane)
  local current = pane.current_view
  if current and current.terminal_view and current.session_id then return current.session_id end
  for _, view in ipairs(panes.views(pane)) do
    if view.terminal_view and view.session_id then return view.session_id end
  end
  return nil
end

local function changed()
  changes = changes + 1
  if core.request_workspace_save then core.request_workspace_save("snooze") end
end

function snoozed_panes.snooze(target)
  local pane = panes.find(target)
  if not pane then return nil, "Pane not found" end
  if not snoozed_panes.session(pane) then return nil, "only a Terminal's Pane can snooze" end
  panes.snooze(pane)
  core.log_quiet("Snoozed Pane %s: session=%s", pane.id, snoozed_panes.session(pane))
  changed()
  return true
end

function snoozed_panes.wake(target)
  local count = panes.wake {target}
  core.log_quiet("Snoozed Pane %s woke on request: %s", tostring(target and target.id or target), count > 0 and "yes" or "no")
  if count > 0 then changed() end
  return true
end

-- Returns nil when the times cannot be read. An invalid time must not stop the other Snoozes.
local function checked_times(times, err)
  if err or times ~= nil and type(times) ~= "table" then
    core.log_quiet("Snoozed Panes: times not read: %s", tostring(err or times))
    return nil
  end
  local valid = {}
  for session, time in pairs(times or {}) do
    if type(session) == "string" and type(time) == "number" then valid[session] = time
    else core.log_quiet("Snoozed Panes: invalid saved time for session=%s: %s", tostring(session), tostring(time)) end
  end
  return valid
end

-- Reads on the UI thread. The regular check uses `refresh`, because a slow disk must not stop the UI.
function snoozed_panes.read_times()
  local ok, times, err = pcall(storage.load, "sidebar", "snoozes")
  if not ok then times, err = nil, times end
  return checked_times(times, err)
end

-- The Sidebar owns the saved deadline. Do not publish a wake until it removes that deadline.
local wake_requests = setmetatable({}, {__mode="k"})
function snoozed_panes.allow_shared_wake(pane,root)
  local session = snoozed_panes.session(pane)
  if not session then return true end
  local times = snoozed_panes.read_times()
  if not times then return false end
  if (times[session] or 0) <= os.time() then
    wake_requests[pane], changes = nil, changes + 1
    return true
  end
  if (wake_requests[pane] or 0) <= system.get_time() then
    local path = require("core.machine_project").root_key(root)
    system.pane_request("sidebar",path,require("core.json").encode({action="snooze",path=path,pane=pane.id,session=session}))
    wake_requests[pane] = system.get_time() + INTERVAL
  end
  return false
end

-- Wakes the Snoozed Panes whose time has come, oldest Snooze first. An unreadable file wakes nothing.
function snoozed_panes.check(times)
  times = times or snoozed_panes.read_times()
  if not times then return 0 end
  local now, due = os.time(), {}
  -- Snapshot the list: snoozing a Pane changes its group and the group order.
  local recovered = 0
  for _, pane in ipairs(panes.ordered()) do
    local view = pane.current_view
    local time = view and view.terminal_view and times[view.session_id]
    if type(time) == "number" and time > now and not pane.group.snoozed then
      panes.snooze(pane, true)
      recovered = recovered + 1
    end
  end
  if recovered > 0 then
    core.log_quiet("Snoozed Panes: restored %d saved Snooze(s)", recovered)
    changed()
  end
  for _, group in ipairs(panes.groups) do
    local members, held = group.snoozed and layout.leaves(group.root) or {}, false
    for _, pane in ipairs(members) do held = held or (times[snoozed_panes.session(pane) or ""] or 0) > now end
    for _, pane in ipairs(members) do
      local time = times[snoozed_panes.session(pane) or ""]
      -- The user can open a Pane beside a shown Snoozed Pane. It stays there while its group shows.
      local beside = not time and held and group == panes.visible_group()
      if (time or 0) <= now and not beside then due[#due + 1] = {pane = pane, time = time or 0} end
    end
  end
  if #due == 0 then return 0 end
  table.sort(due, function(a, b) return a.time < b.time end)
  local list = {}
  for index, item in ipairs(due) do
    list[index] = item.pane
    core.log_quiet("Snoozed Pane %s came due: session=%s %s", item.pane.id, tostring(snoozed_panes.session(item.pane)),
      item.time > 0 and string.format("time=%d late=%ds", item.time, now - item.time) or "no saved time")
  end
  local count = panes.wake(list)
  changed()
  return count
end

-- The last times that a worker read, and the number of changes then. A Snooze still ends when a later read fails.
local known, failures = nil, 0
-- How long, in seconds, to wait for a read, and how many reads in a row fail before the user sees it.
local READ_TIMEOUT, SHOWN_FAILURES = 30, 6

local function read_failed(why)
  failures = failures + 1
  local usable = known and known.changes == changes
  core.log_quiet("Snoozed Panes: check %d failed, last known times %s: %s", failures, usable and "used" or "missing", why)
  if failures == SHOWN_FAILURES then
    core.error("Anvil cannot read the Snooze times, so Snoozed Panes can stay hidden: %s", why)
  end
  if usable then
    snoozed_panes.check(known.times)
    known.changes = changes
  end
end

-- Reads the saved times in a worker, then checks them. Runs in a coroutine.
function snoozed_panes.refresh()
  local before, finished, result, failure = changes, false, nil, nil
  local deadline = system.get_time() + READ_TIMEOUT
  local function done(message)
    finished, failure = true, type(message) == "table" and message.error or failure
  end
  local job = require("core.worker_pool").system():submit {
    kind = "storage_load", priority = "background",
    payload = {userdir = USERDIR, module = "sidebar", keys = {"snoozes"}},
    on_result = function(message) result = message.payload end,
    on_complete = done, on_error = done, on_cancelled = done,
  }
  while job and not finished and system.get_time() < deadline do coroutine.yield(0.05) end
  if not result then
    return read_failed(tostring(failure or not job and "no worker" or finished and "no result" or "the worker did not answer"))
  end
  -- The next check reads again after a change that these times can miss.
  if changes ~= before then return end
  local times = checked_times(result.values.snoozes, result.errors.snoozes)
  if not times then return read_failed(tostring(result.errors.snoozes or "invalid file")) end
  failures = 0
  snoozed_panes.check(times)
  known = {times = times, changes = changes}
end

-- How long, in seconds, a Snoozed Pi must stay idle before it unloads. Pi can look idle between two turns, such as
-- during a session move.
snoozed_panes.IDLE = 15
local idle_since = setmetatable({}, {__mode = "k"})

-- Unloads each Pi of a Snoozed Pane that stayed idle, to free its memory. A Pi that the user looks at stays.
function snoozed_panes.unload_idle()
  local now, visible = system.get_time(), panes.visible_group()
  for _, group in ipairs(panes.groups) do
    for _, pane in ipairs(group.snoozed and layout.leaves(group.root) or {}) do
      for _, view in ipairs(panes.views(pane)) do
        if group == visible or not view.can_unload or view.agent_app ~= "pi" or not view:can_unload()
            or view:unload_blocker() then
          idle_since[view] = nil
        else
          idle_since[view] = idle_since[view] or now
          if now - idle_since[view] >= snoozed_panes.IDLE then
            idle_since[view] = nil
            core.log_quiet("Snoozed Pane %s: unload idle Pi session=%s", pane.id, view.session_id)
            view:unload()
          end
        end
      end
    end
  end
end

-- Starts the check in a Project that the shell hosts. Only the shell's Sidebar sets Snoozes.
function snoozed_panes.start()
  if snoozed_panes.started or not system.is_hosted_surface() then return end
  snoozed_panes.started = true
  core.add_thread(function()
    while true do
      core.try(snoozed_panes.refresh)
      core.try(snoozed_panes.unload_idle)
      coroutine.yield(INTERVAL)
    end
  end)
end

return snoozed_panes
