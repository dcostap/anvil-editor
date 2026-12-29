local core = require "core"
local common = require "core.common"
local Editor = require "core.editor"
local machine_project = require "core.machine_project"
local panes = require "core.panes"
local system = require "system"

local M = {}
local pending = {}

local function serialize(value)
  return common.serialize(value, { escape = true })
end

local function refuse(reason)
  reason = tostring(reason)
  core.log_quiet("Pane transfer refused: %s", reason)
  core.warn("Pane transfer: %s", reason)
  return nil, reason
end

local function send(route, path, request)
  local text = serialize(request)
  -- The request header has four 32-bit fields. The path has no terminator.
  if #text > 65536 - 16 - #path then return nil, "Pane exceeds the transfer size limit" end
  if not system.pane_request(route, path, text) then
    return nil, "Could not send the Pane transfer request"
  end
  return true
end

-- A Terminal Session has one client. The source detaches each Terminal before the target attaches it.
local function live_terminals(views)
  local terminals = {}
  for _, view in ipairs(views) do
    if view.move_refusal then terminals[#terminals + 1] = view end
  end
  return terminals
end

local function reattach(terminals)
  for _, view in ipairs(terminals) do view:reattach_session() end
end

local function detach_restored_terminals(views)
  for _, view in ipairs(live_terminals(views)) do
    view:detach_session()
    view:release_session()
  end
end

-- A Project process reaches the files of its own Machine only, and only inside its Project. A Pane snapshot has
-- paths, not their Machine, so a Pane moves only where its paths name the same files.
local function machine_refusal(views, to)
  local source = machine_project.parse(machine_project.current)
  local target, root = machine_project.parse(to)
  if source ~= target then return "a Pane cannot move between Machines" end
  if not target then return nil end
  -- A Text View names its Buffer's file, an Image View its image and a File Tree its folder.
  for _, view in ipairs(views) do
    for _, path in pairs { view.buffer and view.buffer.abs_filename or nil, view.path, view.root_dir } do
      if type(path) == "string" and not (common.path_equals(path, root) or common.path_belongs_to(path, root)) then
        return "the target Project cannot reach " .. path
      end
    end
  end
end

local function export(request)
  local pane = panes.find(request.pane)
  if not pane then return refuse("Pane is no longer available") end
  if pending[request.transfer] then return refuse("Transfer is already pending") end
  local views = panes.views(pane)
  local refusal = machine_refusal(views, request.to)
  if refusal then return refuse(refusal) end
  local terminals = live_terminals(views)
  for _, view in ipairs(terminals) do
    local reason = view:move_refusal()
    if reason then return refuse(reason) end
  end
  local buffers = {}
  for _, view in ipairs(views) do
    local buffer = view.buffer
    if buffer and not buffers[buffer] then
      if buffer.filename and buffer:is_dirty() then
        core.log_quiet("Pane transfer saving %s", buffer.filename)
        local ok, err = pcall(buffer.save, buffer)
        if not ok or buffer:is_dirty() then
          return refuse("Could not save " .. buffer.filename .. ": " .. tostring(err or "unsaved edits remain"))
        end
      end
      buffers[buffer] = { revision = buffer.text_revision, filename = buffer.abs_filename,
        crlf = buffer.crlf, encoding = buffer.encoding }
    end
  end
  local snapshot, err = panes.snapshot(pane)
  if not snapshot then return refuse(err) end
  -- Older targets ignore extra snapshot fields. Older sources reject extra confirmation fields.
  snapshot.verify_contents = true
  -- Workspace state can omit text backed by this Project's recovery folder. A move cannot use that folder.
  for index, view in ipairs(views) do
    local buffer, state = view.buffer, snapshot.views[index].state
    if buffer and not buffer.filename and view:is(Editor) then
      state.text = buffer:get_text(1, 1, math.huge, math.huge)
      state.intellij_untitled_backing_current = nil
      snapshot.views[index].untitled = true
    elseif buffer and buffer.abs_filename and state.filename then
      state.filename = buffer.abs_filename
    end
  end
  local project = core.root_project()
  for _, view in ipairs(terminals) do view:detach_session() end
  pending[request.transfer] = { pane = pane, views = views, buffers = buffers, terminals = terminals }
  local ok
  -- A focused move selects the target Project, as a Sidebar drop does. The direct route leaves the selection.
  ok, err = send(request.focus and "select" or "direct", request.to, { action = "import", snapshot = snapshot,
    source = machine_project.root_key(project and project.path or system.getcwd()), target = request.target,
    transfer = request.transfer })
  if not ok then
    pending[request.transfer] = nil
    reattach(terminals)
    return refuse(err)
  end
  core.log_quiet("Pane transfer %s exported %s to %s", request.transfer, pane.id, request.to)
  return true
end

local function finish_import(request, pane, ok, err)
  if not ok and pane then
    -- The source attaches its Terminals again. Closing them here would end their shells.
    detach_restored_terminals(panes.views(pane))
    panes.close(pane, { force = true })
  end
  core.log_quiet("Pane transfer %s import: %s", request.transfer, ok and "restored" or tostring(err))
  local reply = { action = "transferred", transfer = request.transfer, ok = ok,
    error = not ok and tostring(err) or nil }
  if request.snapshot.verify_contents == true then reply.contents_verified = ok end
  local sent, send_error = send("direct", request.source, reply)
  if not sent then return refuse(send_error) end
  if not ok then return refuse(err) end
  return true
end

local function import(request)
  local pane
  local ok, err = pcall(function()
    local reason
    pane, reason = panes.restore(request.snapshot, { focus = false, transfer = true,
      on_restore_failure = detach_restored_terminals })
    assert(pane, reason)
    local views = panes.views(pane)
    for index, saved in ipairs(request.snapshot.views) do
      if saved.untitled or saved.state.intellij_untitled then
        local buffer = views[index] and views[index].buffer
        assert(type(saved.state.text) == "string" and buffer
          and buffer:get_text(1, 1, math.huge, math.huge) == saved.state.text
          and not not buffer.crlf == not not saved.state.crlf,
          "The target did not restore the Untitled text")
      end
    end
    local placed
    placed, reason = require("core.pane_requests").place(pane, request.target)
    assert(placed, reason)
  end)
  local _, source = machine_project.parse(request.source)
  local _, target = machine_project.parse(machine_project.current)
  local terminals = ok and source and target and live_terminals(panes.views(pane))
  if not terminals or #terminals == 0 then return finish_import(request, pane, ok, err) end
  -- Restoring a remote View only starts its attach. Keep the source until the Machine confirms ownership.
  core.add_background_thread(function()
    local move = require("core.machine_terminal").move
    for i, view in ipairs(terminals) do
      local moved, reason = move(view.remote, target)
      if not moved then
        for j = 1, i - 1 do move(terminals[j].remote, source) end
        return finish_import(request, pane, false, reason)
      end
    end
    finish_import(request, pane, true)
  end)
  return true
end

local function transferred(request)
  local transfer = pending[request.transfer]
  if not transfer then
    core.log_quiet("Pane transfer %s answer ignored: no pending transfer", request.transfer)
    return true
  end
  pending[request.transfer] = nil
  if not request.ok or not request.contents_verified then
    reattach(transfer.terminals)
    return refuse(request.error or "The target did not verify the Pane contents; the source stays open")
  end
  -- The target owns the Terminal Sessions now. Closing these Views leaves them running.
  for _, view in ipairs(transfer.terminals) do view:release_session() end
  local pane = transfer.pane
  if panes.find(pane.id) ~= pane then
    core.log_quiet("Pane transfer %s confirmed after source closed", request.transfer)
    return true
  end
  -- The target restored the Views and text that the snapshot held. Scrolling and focus can change meanwhile.
  local views = panes.views(pane)
  local changed = #views ~= #transfer.views
  for index, view in ipairs(views) do
    if view ~= transfer.views[index] then changed = true end
  end
  for buffer, saved in pairs(transfer.buffers) do
    if buffer.text_revision ~= saved.revision or buffer.abs_filename ~= saved.filename
        or buffer.crlf ~= saved.crlf or buffer.encoding ~= saved.encoding
        or (buffer.filename and buffer:is_dirty()) then changed = true end
  end
  if changed then
    for _, view in ipairs(transfer.terminals) do
      if panes.pane_for_view(view) == pane then
        panes.close_view(pane, { view = view, force = true, keep_pane = true, focus = false })
      end
    end
    core.log_quiet("Pane transfer %s kept source: Pane changed after export", request.transfer)
    return true
  end
  panes.close(pane, { force = true })
  core.log_quiet("Pane transfer %s confirmed; source %s closed", request.transfer, pane.id)
  return true
end

function M.perform(request)
  core.log_quiet("Pane transfer %s: %s", tostring(request.transfer), tostring(request.action))
  if request.action == "export" then return export(request) end
  if request.action == "import" then return import(request) end
  if request.action == "transferred" then return transferred(request) end
  return nil, "Unknown Pane transfer action"
end

return M
