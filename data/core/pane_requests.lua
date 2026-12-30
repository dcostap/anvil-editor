local core = require "core"
local common = require "core.common"
local panes = require "core.panes"
local layout = require "core.pane_layout"

local M = {}

local function fail(message)
  core.log_quiet("Pane request: rejected: %s", tostring(message))
  return nil, message
end

local function fields(value, allowed)
  if type(value) ~= "table" then return false end
  for key in pairs(value) do
    if not allowed[key] then return false end
  end
  return true
end

local function identifier(value)
  return type(value) == "string" and value ~= "" and not value:find("%z")
end

local function positive(value)
  return type(value) == "number" and value >= 1 and value % 1 == 0
end

-- A position without an anchor is the end of the Tab order, or of `tab_group`, so it needs no side. `tab_group` names
-- the Tab Group that takes the Pane, or is false for none. Without it, the Pane joins its anchor's Tab Group.
local function position(target)
  if not fields(target, {mode = true, anchor = true, side = true, tab_group = true})
    or (target.tab_group ~= nil and target.tab_group ~= false and not identifier(target.tab_group))
    or (target.mode ~= "group" and target.mode ~= "join")
    or (target.side ~= "before" and target.side ~= "after" and (target.anchor or target.side ~= nil))
    or (target.anchor ~= nil and not identifier(target.anchor))
    or (target.mode == "join" and not target.anchor) then
    return nil, "invalid position"
  end
  return true
end

function M.place(pane, target)
  local valid, err = position(target)
  if not valid then return fail(err) end
  pane = panes.find(pane)
  if not pane then return fail("Pane not found") end
  local anchor = target.anchor and panes.find(target.anchor)
  if target.anchor and not anchor then return fail("anchor Pane not found") end
  local unchanged = false
  if target.mode == "group" and target.tab_group and not anchor then
    pane, err = panes.move_to_tab_group(pane, target.tab_group)
  elseif target.mode == "group" then
    local tab_group = target.tab_group
    if not anchor then
      tab_group = false
      local ordered = panes.navigable()
      anchor = ordered[#ordered] or panes.ordered()[1]
    end
    local side = target.anchor and target.side or "after"
    if #layout.leaves(pane.group.root) == 1 then
      local source_index, anchor_index
      for i, group in ipairs(panes.groups) do
        if group == pane.group then source_index = i end
        if group == anchor.group then anchor_index = i end
      end
      local wanted = tab_group
      if wanted == nil then wanted = anchor.group.tab_group end
      unchanged = (source_index == anchor_index or source_index == anchor_index + (side == "before" and -1 or 1))
        and (wanted or nil) == pane.group.tab_group
    end
    if not unchanged then pane, err = panes.move_to_group_boundary(pane, anchor, side, tab_group) end
  else
    unchanged = pane == anchor
    if pane.group == anchor.group then
      local ordered = layout.leaves(pane.group.root)
      local source_index, anchor_index
      for i, item in ipairs(ordered) do
        if item == pane then source_index = i end
        if item == anchor then anchor_index = i end
      end
      unchanged = unchanged or source_index == anchor_index + (target.side == "before" and -1 or 1)
    end
    if not unchanged then
      local _, parent = layout.find(anchor.group.root, anchor)
      local vertical = parent and parent.axis == "y"
      local direction = target.side == "before" and (vertical and "up" or "left")
        or (vertical and "down" or "right")
      pane, err = panes.reorder(pane, anchor, direction)
    end
  end
  if not pane then return fail(err) end
  panes.focus(pane)
  core.log_quiet("Pane request: placed %s mode=%s unchanged=%s", pane.id, target.mode, tostring(unchanged))
  return pane
end

local schemas = {
  key = {pane = true, stroke = true, keep_sidebar = true, project_row = true},
  -- `tab_group` names the Tab Group that takes the Panes that the command opens. `branch` is the ID of a branch's row.
  -- The command works in that checkout.
  perform = {pane = true, command = true, machine = true, tab_group = true, branch = true},
  focus = {pane = true, feedback = true, history = true}, close = {pane = true}, move = {pane = true, target = true},
  -- Tab Groups. `op` is "create" from an optional Pane, "add" and "leave" for a Pane, "customize", "remove", or "move"
  -- beside `anchor`, a Pane or a Tab Group.
  tab_group = {op = true, id = true, tab = true, anchor = true, side = true},
  -- Moves the Tabs of the Pane's branch beside those of the branch of `anchor`, a Pane.
  branch = {pane = true, anchor = true, side = true},
  snooze = {pane = true}, unsnooze = {pane = true}, unload_terminals = {pane = true, branch = true, shown = true},
  open = {files = true, text = true, target = true},
  launch = {files = true},
  open_project = {keyboard = true},
  drop = {pane = true, files = true, text = true},
  export = {pane = true, to = true, target = true, transfer = true, focus = true},
  import = {snapshot = true, target = true, source = true, transfer = true},
  transferred = {transfer = true, ok = true, error = true, contents_verified = true},
  drag = {phase = true, source = true, pane = true},
  terminal_find = {session = true, query = true, case_sensitive = true, row = true},
  terminal_focus = {session = true},
  project_search = {from = true, id = true, mode = true, query = true, case_sensitive = true, limit = true},
  project_results = {source = true, id = true, rows = true, more = true},
  search = {text = true},
  open_file = {file = true, line = true, col = true, filetree = true, placement = true},
}
for _, schema in pairs(schemas) do schema.action = true end

local function validate(request)
  if type(request) ~= "table" or type(request.action) ~= "string" then return nil, "invalid request" end
  local schema = schemas[request.action]
  if not schema or not fields(request, schema) then return nil, "unknown action or field" end
  if request.action == "key" and (not identifier(request.stroke)
    or request.project_row ~= nil and (request.project_row ~= true or request.pane ~= nil)
    or request.keep_sidebar ~= nil and request.keep_sidebar ~= true) then return nil, "invalid key" end
  if request.action == "tab_group" then
    local op = request.op
    local known = op == "create" or op == "add" or op == "leave" or op == "customize" or op == "remove" or op == "move"
    if not known or (op == "add" or op == "customize" or op == "remove" or op == "move") and not identifier(request.id)
      or (op == "add" or op == "leave") and not identifier(request.tab)
      or request.tab ~= nil and not identifier(request.tab) or request.anchor ~= nil and not identifier(request.anchor)
      or request.side ~= nil and request.side ~= "before" and request.side ~= "after" then
      return nil, "invalid Tab Group request"
    end
    return true
  end
  if request.action == "branch" and (not identifier(request.anchor)
      or request.side ~= "before" and request.side ~= "after") then return nil, "invalid branch move" end
  if request.branch ~= nil and not identifier(request.branch) then return nil, "invalid branch" end
  if request.action == "perform" and not identifier(request.command) then return nil, "invalid command" end
  -- A Sidebar item can name the Machine of its command, such as New Pi on a Machine. The command gets it as its
  -- argument.
  if request.machine ~= nil and (type(request.machine) ~= "string" or not request.machine:match("^%x+$")
      or #request.machine > 64) then
    return nil, "invalid Machine"
  end
  if request.action == "open_project" and request.keyboard ~= nil and request.keyboard ~= true then
    return nil, "invalid keyboard entry"
  end
  -- A key or command without a Pane acts in the Project's active Pane.
  local optional = request.action == "key" or request.action == "perform" or request.action == "unload_terminals"
  if schema.pane and (not optional or request.pane ~= nil) and not identifier(request.pane) then
    return nil, "invalid Pane ID"
  end
  if request.shown ~= nil and request.shown ~= true then return nil, "invalid shown Project" end
  if request.feedback ~= nil and request.feedback ~= "numbered" then return nil, "invalid focus feedback" end
  if request.history ~= nil and type(request.history) ~= "number" then return nil, "invalid history entry" end
  if schema.target then
    local ok, err = position(request.target)
    if not ok then return nil, err end
  end
  -- A Project is a path, or the key of a Project on a Machine.
  for _, key in ipairs {"to", "source", "from"} do
    if schema[key] and (not identifier(request[key]) or not (common.is_absolute_path(request[key])
        or require("core.machine_project").is_key(request[key]))) then
      return nil, "invalid Project path"
    end
  end
  if schema.transfer and not identifier(request.transfer) then return nil, "invalid transfer ID" end
  if schema.snapshot and type(request.snapshot) ~= "table" then return nil, "invalid snapshot" end
  if request.action == "export" and request.focus ~= nil and type(request.focus) ~= "boolean" then
    return nil, "invalid focus"
  end
  if request.action == "transferred" and (type(request.ok) ~= "boolean"
    or (request.contents_verified ~= nil and type(request.contents_verified) ~= "boolean")
    or (request.error ~= nil and type(request.error) ~= "string")) then return nil, "invalid transfer result" end
  if request.action == "terminal_find" and (not identifier(request.session) or not identifier(request.query)
    or type(request.case_sensitive) ~= "boolean" or type(request.row) ~= "number"
    or request.row % 1 ~= 0 or request.row < 0) then
    return nil, "invalid Terminal match"
  end
  if request.action == "terminal_focus" and not identifier(request.session) then
    return nil, "invalid Terminal Session"
  end
  if (schema.id or schema.line) and not (positive(request.id or 1) and positive(request.line or 1)
    and positive(request.col or 1) and positive(request.limit or 1)) then
    return nil, "invalid number"
  end
  if request.action == "project_search" and (not identifier(request.query)
    or (request.mode ~= "files" and request.mode ~= "text")
    or type(request.case_sensitive) ~= "boolean") then return nil, "invalid search" end
  if request.action == "project_results" and (type(request.rows) ~= "table"
    or request.more ~= nil and type(request.more) ~= "boolean") then return nil, "invalid search rows" end
  if request.action == "search" and type(request.text) ~= "string" then return nil, "invalid search text" end
  if request.action == "open_file" and (not identifier(request.file) or not common.is_absolute_path(request.file)
    or request.placement ~= nil and request.placement ~= "current" and request.placement ~= "new"
    or request.filetree ~= nil and request.filetree ~= true) then
    return nil, "invalid file open"
  end
  if request.action == "drag" and request.phase ~= "move" and request.phase ~= "drop"
    and request.phase ~= "leave" then return nil, "invalid drag phase" end
  if schema.files then
    if request.text ~= nil and type(request.text) ~= "string" then return nil, "invalid drop text" end
    if request.files ~= nil then
      if type(request.files) ~= "table" then return nil, "invalid files" end
      local count = 0
      for index, path in pairs(request.files) do
        if type(index) ~= "number" or index < 1 or index % 1 ~= 0
          or not identifier(path) or not common.is_absolute_path(path) then return nil, "invalid file path" end
        count = count + 1
      end
      if count ~= #request.files then return nil, "invalid file list" end
    end
    if not request.text and (not request.files or #request.files == 0) then return nil, "empty drop" end
  end
  return true
end

local function execute(request, x, y)
  local action = request.action
  -- The Sidebar enters a Project with this request. Keyboard entry keeps the active Pane and selects the first Launcher
  -- button, if the Launcher shows. A click shows the Launcher.
  if action == "open_project" then
    if request.keyboard then require("core.project_launcher").current().focus_from_keyboard() else panes.show_launcher() end
    return true
  end
  if action == "drag" then
    -- A Tab of another Project has the same Pane IDs, so the source Project must be this one. The Sidebar names a
    -- Project on a Machine by its key.
    local project = core.root_project()
    local key = project and require("core.machine_project").root_key(project.path)
    local own = key and (key == request.source or common.path_equals(key, request.source))
    core.title_bar:sidebar_pane_drag(own and panes.find(request.pane) or nil, request.phase, x, y)
    return true
  end
  if action == "export" or action == "import" or action == "transferred" then
    return require("core.pane_transfer").perform(request)
  end
  -- A search in another Project, and this Project's answer to one.
  if action == "project_search" then return require("plugins.fuzzy_searcher.other_projects").answer(request) end
  if action == "project_results" then return require("plugins.fuzzy_searcher.other_projects").receive(request) end
  -- The More row of another Project's search: the same search in this Project.
  if action == "search" then
    if core.fuzzy_searcher_active_view then core.fuzzy_searcher_active_view:close("replaced") end
    require("plugins.fuzzy_searcher").open(request.text)
    return true
  end
  -- Open a file in the Project that the shell selected for it.
  if action == "open_file" then
    if request.filetree then
      return require("core.command").perform_with_context("filetree:open_at_current_path",
        {placement = "current", source_pane = panes.active()}, request.file)
    end
    local view, err = core.open_file(request.file,
      {placement = request.placement or "current", line = request.line, col = request.col, focus = true})
    return view and true, err
  end
  -- A Text Search match in a Terminal Session of this Project.
  if action == "terminal_find" then
    return require("plugins.terminal").show_match(request.session, request.query, request.case_sensitive, request.row)
  end
  if action == "terminal_focus" then
    local terminal = require "plugins.terminal"
    -- Runtime readiness includes Workspace restore. Select or open the session before completing this request.
    if terminal.focus_session(request.session) then
      core.log_quiet("Terminal Session %s focused for the Sidebar", request.session)
      return true
    end
    local view, err = terminal.open_session(request.session)
    if view then
      core.log_quiet("Terminal Session %s opened for the Sidebar", request.session)
    else
      core.warn("Cannot open Terminal Session %s: %s", request.session, tostring(err))
    end
    return not not view, err
  end
  local pane = request.pane and panes.find(request.pane)
  if request.pane and not pane then return nil, "Pane not found" end
  -- A key from the Sidebar acts as if the user pressed it in the cursor's Pane, or in this Project.
  if action == "key" then
    if pane then panes.focus(pane) end
    local perform = require("core.keymap").perform
    local context = request.project_row and {project_row = true} or nil
    local performed = require("core.command").with_context(context, perform, request.stroke)
    -- A key that left the keyboard in the Sidebar can ask a question, such as a close of an unsaved file. The
    -- answer needs the keyboard.
    local asks = core.active_view == core.nag_view or core.active_view == core.global_prompt_bar
    if request.keep_sidebar and asks then system.focus_project_sidebar(false) end
    if not request.keep_sidebar then require("core.project_launcher").current().focus_from_keyboard() end
    core.log_quiet("Sidebar key: %s Pane=%s performed=%s keep_sidebar=%s asks=%s", request.stroke,
      tostring(request.pane), tostring(performed), tostring(request.keep_sidebar), tostring(asks))
    return true
  end
  -- A Sidebar Context Menu item runs its command in the named Pane, or in this Project. A View that it opens takes
  -- a new Pane.
  if action == "perform" then
    local command = require "core.command"
    if not command.map[request.command] then return nil, "unknown command" end
    local checkout
    if request.branch then
      checkout = require("core.pane_report").checkout(request.branch)
      if not checkout then return nil, "branch not found" end
    end
    if pane then panes.focus(pane) end
    local before = {}
    for _, open in ipairs(request.tab_group and panes.ordered() or {}) do before[open] = true end
    local performed = command.perform_with_context(request.command,
      {placement = "new", directory = checkout and checkout.path, checkout = checkout}, request.machine)
    if request.tab_group then
      local opened = {}
      for _, open in ipairs(panes.ordered()) do if not before[open] then opened[#opened + 1] = open end end
      local grouped, err = panes.set_tab_group(opened, request.tab_group, true)
      if not grouped then return nil, err end
    end
    core.log_quiet("Sidebar command: %s Pane=%s performed=%s", request.command, tostring(request.pane),
      tostring(performed))
    return true
  end
  -- An external launch names files, including new ones. Each opens in a new Pane, as from a Terminal.
  if action == "launch" then
    -- Each new Pane comes first, so the last file opens first to keep the files in order.
    for index = #request.files, 1, -1 do
      local path = request.files[index]
      local opened, err = core.open_file(path, { placement = "new", reason = "launch" })
      core.log_quiet("Pane request: launch opened %s: %s", path, opened and "yes" or tostring(err))
      if opened == nil then core.error("Cannot open %s: %s", path, tostring(err)) end
    end
    return true
  end
  if action == "focus" then
    -- A Pane History move from another Project.
    if request.history then require("core.pane_history").arrive(pane.id, request.history) end
    panes.focus(pane, request.feedback)
    return true
  end
  if action == "tab_group" then
    local tab_groups, op = require "core.tab_groups", request.op
    if op == "create" then return require("core.tab_group_dialog").create(request.tab) end
    if op == "customize" then return require("core.tab_group_dialog").open(request.id) end
    if op == "add" then return panes.set_tab_group({request.tab}, request.id) end
    if op == "leave" then return panes.set_tab_group({request.tab}, nil) end
    if op == "move" then return panes.move_tab_group(request.id, request.anchor, request.side) end
    return tab_groups.remove(request.id)
  end
  if action == "branch" then return panes.move_branch(pane, request.anchor, request.side) end
  if action == "close" then panes.close(pane); return true end
  if action == "snooze" then return require("core.snoozed_panes").snooze(pane) end
  if action == "unsnooze" then return require("core.snoozed_panes").wake(pane) end
  -- An unload keeps the Selected Project. A question needs an answer, so the shell first shows this Project.
  if action == "unload_terminals" then
    local reroute = not request.shown and function()
      return system.pane_request("select", require("core.machine_project").root_key(core.root_project().path),
        common.serialize({action = "unload_terminals", pane = request.pane, branch = request.branch, shown = true}, {escape = true}))
    end
    local views = pane and panes.views(pane)
    if request.branch then
      -- The Tabs that the branch's row has below it.
      views = {}
      for _, member in ipairs(panes.ordered()) do
        if not member.group.tab_group and not member.group.snoozed
            and (panes.branch(member) or "/main") == request.branch then
          for _, view in ipairs(panes.views(member)) do views[#views + 1] = view end
        end
      end
    end
    return require("plugins.terminal").unload(views, reroute or nil)
  end
  if action == "move" then
    local placed, err = M.place(pane, request.target)
    return placed and true, err
  end
  if request.target and request.target.anchor and not panes.find(request.target.anchor) then
    return nil, "anchor Pane not found"
  end
  local root = core.root_panel
  local files = request.files or {}
  local text = (request.text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if action == "drop" then
    if root:deliver_drop_to_view(pane, {files = files, text = text}) then return true end
    core.log_quiet("Pane request: View declined drop; opening %d files in %s", #files, pane.id)
    for _, path in ipairs(files) do
      if not root:open_dropped_file(path, nil, nil, {kind = "current", pane = pane}) then
        return nil, "could not open dropped file"
      end
    end
    return true
  end
  local target = request.target
  local function place_view(view)
    if not view then return nil, "could not open dropped content" end
    local placed, err = M.place(panes.pane_for_view(view), target)
    if not placed then return nil, err end
    target = {mode = target.mode, anchor = placed.id, side = "after"}
    return true
  end
  for _, path in ipairs(files) do
    local ok, err = place_view(root:open_dropped_file(path, nil, nil, {kind = "new"}))
    if not ok then return nil, err end
  end
  if text ~= "" then
    local Buffer = require "core.buffer"
    local buffer = Buffer(nil, nil, true)
    buffer:insert(1, 1, text)
    local ok, err = place_view(root:open_buffer(buffer, {placement = "new", reason = "text-drop"}))
    if not ok then return nil, err end
  end
  return true
end

function M.perform(text, x, y)
  if type(text) ~= "string" then return fail("request text must be a string") end
  local chunk, err = load("return " .. text, "=Pane request", "t", {})
  if not chunk then return fail(err) end
  local loaded, request = pcall(chunk)
  if not loaded then return fail(request) end
  local valid
  valid, err = validate(request)
  if not valid then return fail(err) end
  -- A drag sends a request for each pointer move, and a search one for each query.
  local quiet = request.phase == "move" or request.action == "project_search" or request.action == "project_results"
  if not quiet then
    core.log_quiet("Pane request: %s pointer=%s,%s", request.action, tostring(x), tostring(y))
  end
  local called, result
  called, result, err = pcall(execute, request, x, y)
  if not called then return fail(result) end
  if not result then return fail(err or "action failed") end
  if not quiet then core.log_quiet("Pane request: completed %s", request.action) end
  return true
end

return M
