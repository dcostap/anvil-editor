local command = require "core.command"
local common = require "core.common"
local context_menu = require "core.context_menu"
local core = require "core"
local json = require "core.json"
local launcher = require "core.project_launcher"
local panes = require "core.panes"
local pending = require "core.pending_panes"
local process = require "core.process"
local tab_groups = require "core.tab_groups"
local test = require "core.test"
local external_agents = require "plugins.external_agents"
local terminal = require "plugins.terminal"
local unmerged = require "plugins.git.unmerged"
local board = require "plugins.project_board"

-- Seam: Terminal Views with fake native sessions and a fake Machine. The Panes, the input events, the board and its
-- Conversation are real.
local function fake_native(sessions)
  return {new = function()
    local session = {writes = {}, status = {kind = "running", revision = 1, agent_app = "pi", agent_state = "idle"}}
    function session:update() return true, self.status end
    function session:snapshot()
      return {rows = {}, cols = 80, row_count = 24, foreground = 0xffffff, background = 0, cursor = {x = 0, y = 0}, events = {},
        title = "\u{03C0} - " .. self.name .. " - demo"}
    end
    function session:write(text) self.writes[#self.writes + 1] = text; return true end
    function session:stats() return {session_id = self.id, attach_count = 1, host_pid = 0, shell_pid = 0, replay_bytes = 0} end
    setmetatable(session, {__index = function() return function() return true end end})
    sessions[#sessions + 1] = session
    session.id, session.name = ("%032x"):format(#sessions), "Session " .. #sessions
    return session
  end}
end

test.describe("Project Board", function()
  local function wait_until(predicate, message)
    local deadline = system.get_time() + 30
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.02)
    end
    test.fail(message)
  end

  local function press(key) return core.on_event("keypressed", key, {}) end

  test.before_each(function(context)
    panes.reset_for_tests()
    core.clear_active_view()
    context.sessions, context.sent, context.requests = {}, {}, {}
    terminal._set_native_for_tests(fake_native(context.sessions))
    context.saved = {client = external_agents.own_client, request = system.pane_request, times = pending.times, sidebar = core.project_sidebar,
      git = board.git, read_git = board.read_git, peek = system.get_peek_pane, idle = system.get_idle_time, focus = system.window_has_focus}
    context.times = {seen = {}, snoozes = {}}
    pending.times = function() return context.times end
    board.read_git, board.git, board.selected, board.read = function() end, nil, nil, {}
    system.pane_request = function(route, path, text)
      context.requests[#context.requests + 1] = json.decode(text)
      return true
    end
    external_agents.own_client = function()
      return {request = function(_, method, params, _, on_reply)
        core.add_thread(function()
          if method == "agent_transcript" then
            if params.overview then return on_reply(nil, {commands = {}}) end
            return on_reply(nil, {instance = "i1", messages = params.after and {} or {{id = "a1", role = "assistant", text = "Ready"}}})
          elseif method == "pi.models" then return on_reply(nil, {models = {}})
          elseif method == "agent_read" then return on_reply(nil, {activity = {phase = "idle", tools = {}}}) end
          context.sent[#context.sent + 1] = {method = method, params = params}
          on_reply(nil, {})
        end)
      end}
    end
  end)

  test.after_each(function(context)
    system.get_peek_pane, system.get_idle_time, system.window_has_focus = context.saved.peek, context.saved.idle, context.saved.focus
    context_menu.close()
    board.close_panel()
    for _, view in ipairs(terminal.open_views()) do
      local pane = panes.pane_for_view(view)
      if pane then panes.close(pane, {force = true}) else view:on_close() end
    end
    panes.reset_for_tests()
    panes.tab_groups = {}
    terminal._set_native_for_tests(nil)
    external_agents.own_client, system.pane_request, pending.times = context.saved.client, context.saved.request, context.saved.times
    core.project_sidebar, board.git, board.read_git = context.saved.sidebar, context.saved.git, context.saved.read_git
  end)

  -- Opens `count` Pis, and shows the board. Returns their Panes, the first session first.
  local function open(context, count, agents)
    local list, records = {}, {}
    for i = count, 1, -1 do
      terminal.open {cwd = "C:/work/demo", focus = true, placement = "new"}
      list[i] = panes.active()
    end
    for i, pane in ipairs(list) do
      local view = pane.current_view
      wait_until(function() return view.agent_app == "pi" and view:get_name():find("Session", 1, true) end, "The Terminal did not report Pi")
      view.session_id = view.session_id or ("%032x"):format(100 + i)
      records[i] = common.merge({id = view.session_id, state = "running", agent_app = "pi", agent_state = "idle",
        agent_since = os.time() - 60, agent_message = ""}, agents and agents[i])
    end
    core.project_sidebar = {{path = require("core.machine_project").root_key(core.root_project().path), terminals = records}}
    panes.show_launcher()
    wait_until(function() return board.zones.count > 0 and #board.cards == count end, "The board did not show")
    return list, records
  end

  -- The place that takes a click, in a frame that draws after this call.
  local function zone(id)
    local found
    local frame = board.frame
    wait_until(function()
      if board.frame == frame then core.redraw = true; return false end
      for i = 1, board.zones.count do if board.zones[i].id == id then found = board.zones[i] end end
      return found
    end, "The board does not show " .. id)
    return found
  end

  local function center(target) return target.x + target.w / 2, target.y + target.h / 2 end

  local function click(id, button)
    local x, y = center(zone(id))
    core.on_event("mousemoved", x, y, 0, 0)
    core.on_event("mousepressed", button or "left", x, y, 1)
    core.on_event("mousereleased", button or "left", x, y)
  end

  local function drag(id, x, y)
    local from_x, from_y = center(zone(id))
    core.on_event("mousemoved", from_x, from_y, 0, 0)
    core.on_event("mousepressed", "left", from_x, from_y, 1)
    core.on_event("mousemoved", (from_x + x) / 2, (from_y + y) / 2, 0, 0)
    core.on_event("mousemoved", x, y, 0, 0)
    core.on_event("mousereleased", "left", x, y)
  end

  test.it("takes the place of the Launcher while the Project has a session", function(context)
    test.equal(launcher.current(), launcher)
    local list = open(context, 1)
    test.equal(launcher.current(), board)
    test.equal(board.cards[1].title, "Session 1")
    panes.close(list[1], {force = true})
    test.equal(launcher.current(), launcher)
  end)

  test.it("opens a Conversation beside the columns, and gives it the keys until Escape", function(context)
    local list = open(context, 2)
    click("card:" .. list[2].id)
    test.equal(board.open_card().id, list[2].id)
    test.is_nil(panes.visible_group(), "The board stays")
    local conversation = board.panel.conversation
    wait_until(function() return conversation.loaded and #conversation.items == 1 end, "The Conversation did not load")
    core.on_event("textinput", "Go on")
    test.equal(conversation.box:get_text(), "Go on")
    press("return")
    wait_until(function() return context.sent[1] end, "The message did not reach Pi")
    test.same({context.sent[1].method, context.sent[1].params.text}, {"chat.send", "Go on"})
    press("escape")
    test.is_nil(board.panel)
    test.is_nil(core.active_view)
    click("card:" .. list[1].id)
    click("panel:open")
    test.equal(panes.active(), list[1])
    wait_until(function() return board.panel == nil end, "The board kept the Conversation of a shown Pane")
    test.equal(core.active_view, list[1].current_view)
  end)

  test.it("shows Pi's Terminal when a command needs it", function(context)
    local list = open(context, 1)
    click("card:" .. list[1].id)
    command.perform("terminal:toggle_conversation")
    test.equal(panes.active(), list[1])
    test.equal(core.active_view, list[1].current_view)
  end)

  test.it("keeps the keys when opening a Pane that already shows the Conversation", function(context)
    local list = open(context, 1)
    local view = list[1].current_view
    panes.focus(list[1])
    command.perform("terminal:toggle_conversation")
    panes.show_launcher()
    click("card:" .. list[1].id)
    click("panel:open")
    wait_until(function() return not board.panel end, "The board did not release its Conversation")
    test.ok(core.active_view == view.conversation.box, "The Conversation lost the keyboard")
  end)

  test.it("closes the side panel if the last Pi leaves", function(context)
    local list = open(context, 1)
    click("card:" .. list[1].id)
    context.sessions[1].status = {kind = "running", revision = 2}
    wait_until(function() return not list[1].current_view.agent_app end, "Pi did not end")
    coroutine.yield(0.1)
    test.equal(launcher.current(), launcher)
    test.ok(not board.panel and not core.active_view, "The hidden Conversation still has the keyboard")
  end)

  test.it("keeps the open Conversation through a Sidebar Peek", function(context)
    local list = open(context, 2)
    click("card:" .. list[1].id)
    local box = core.active_view
    system.get_peek_pane = function() return tonumber(list[2].id:match("%d+")) end
    core.redraw = true
    coroutine.yield(0.1)
    system.get_peek_pane = context.saved.peek
    test.ok(board.panel and core.active_view == box, "A Peek must not release the Conversation")
  end)

  test.it("leaves a Snooze unread until the user returns", function(context)
    local list, records = open(context, 1)
    system.window_has_focus = function() return true end
    system.get_idle_time = function() return 3600 end
    context.times.snoozes[records[1].id] = os.time() - 10
    click("card:" .. list[1].id)
    zone("panel:open")
    test.equal(#context.requests, 0)
    system.get_idle_time = function() return 0 end
    core.redraw = true
    wait_until(function() return context.requests[1] end, "The result stayed unread")
    test.equal(context.requests[1].action, "read")
  end)

  test.it("reorders Tab Groups by dragging their names", function(context)
    local list = open(context, 2)
    local first = assert(tab_groups.create({name = "First"}, {list[1].id}))
    local second = assert(tab_groups.create({name = "Second"}, {list[2].id}))
    local target = zone("group:" .. first.id)
    drag("group:" .. second.id, target.x + 1, target.y + 3)
    test.equal(tab_groups.list()[1].id, second.id)
  end)

  test.it("moves a held card to another place and to another group, and stays open", function(context)
    local list = open(context, 3)
    local group = assert(tab_groups.create({name = "Work", color = "green"}, {}))
    panes.show_launcher()
    wait_until(function() return #board.columns == 2 and board.columns[2].x end, "The group did not show")
    local column = board.columns[2]
    drag("card:" .. list[1].id, column.x + column.w / 2, column.y + column.h / 2)
    test.equal(list[1].group.tab_group, group.id)
    test.ok(board.shown(), "The board stays")
    local function order()
      local ids = {}
      for _, card in ipairs(board.columns[1].cards) do ids[#ids + 1] = card.id end
      return ids
    end
    test.same(order(), {list[2].id, list[3].id})
    wait_until(function() return board.places[list[2].id] and board.places[list[2].id].y == 0 end, "The cards did not move up")
    local top = zone("card:" .. list[2].id)
    drag("card:" .. list[3].id, top.x + top.w / 2, top.y + 1)
    test.same(order(), {list[3].id, list[2].id})
    test.is_nil(board.panel, "A drag is not a click")
  end)

  test.it("shows what needs the user, and tells the Sidebar what the user read", function(context)
    local list, records = open(context, 3, {{agent_state = "blocked", agent_message = "Publish now?"}, {agent_state = "done"}, {agent_state = "working", agent_step = "bash: make"}})
    test.same({board.cards[1].state, board.cards[1].question, board.cards[2].state, board.cards[3].state}, {"blocked", "Publish now?", "unread", "working"})
    local has_focus = system.window_has_focus
    system.window_has_focus = function() return true end
    click("chip:unread")
    test.equal(board.selected, list[2].id)
    click("card:" .. list[2].id)
    wait_until(function() return board.find(list[2].id).state == "idle" end, "The result stayed unread")
    system.window_has_focus = has_focus
    test.same({context.requests[1].action, context.requests[1].session, #context.requests}, {"read", records[2].id, 1})
  end)

  test.it("snoozes a session from its menu, and shows it as a row", function(context)
    local list, records = open(context, 2)
    click("card:" .. list[1].id, "right")
    test.ok(context_menu.is_open())
    context_menu.close()
    command.perform("project_board:snooze", board.find(list[1].id), os.time() + 3600)
    test.same({context.requests[1].action, context.requests[1].pane, context.requests[1].session}, {"snooze", list[1].id, records[1].id})
    context.times.snoozes[records[1].id] = os.time() + 3600
    list[1].group.snoozed = true
    wait_until(function() return board.columns[1] and #board.columns[1].snoozed == 1 end, "The session is still a card")
    test.equal(#board.columns[1].cards, 1)
    zone("card:" .. list[1].id)
  end)

  test.it("chooses and opens a card with the keyboard", function(context)
    local list = open(context, 3)
    test.ok(launcher.current().focus_from_keyboard())
    press("down")
    press("down")
    press("up")
    test.equal(board.selected, list[2].id)
    press("return")
    test.equal(board.open_card().id, list[2].id)
  end)

  test.it("moves a selected card and opens its Snooze menu with the keyboard", function(context)
    local list = open(context, 3)
    board.focus_from_keyboard()
    local function shift(key)
      core.on_event("keypressed", key, {modifiers = 1, alt = false, shift = true})
      core.on_event("keyreleased", "left shift", {modifiers = 0, alt = false, shift = false})
    end
    shift("down")
    test.equal(panes.ordered()[2].id, list[1].id)
    local group = assert(tab_groups.create({name = "Work"}, {}))
    zone("group:" .. group.id)
    shift("right")
    test.equal(list[1].group.tab_group, group.id)
    zone("card:" .. list[1].id)
    press("s")
    test.ok(context_menu.is_open())
  end)

  test.it("associates the working directory reported by Pi with its worktree", function(context)
    local list = open(context, 1)
    local view = list[1].current_view
    view.snapshot.pwd = "file:///C:/work/feature%20one/src"
    board.collect()
    local sessions = board.sessions_in {path = "C:/work/feature one"}
    test.equal(#sessions, 1)
    test.equal(sessions[1].id, list[1].id)
  end)

  test.it("opens the whole work of a branch or a worktree in the Git View", function()
    local root = USERDIR .. PATHSEP .. "board-git"
    local repo, tree = root .. PATHSEP .. "repo", root .. PATHSEP .. "tree"
    test.ok(common.mkdirp(repo))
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
    write(tree .. PATHSEP .. "new.txt", "untracked\n")
    git(tree, "add", "a.txt")
    write(tree .. PATHSEP .. "a.txt", "changed\nmore\n")
    local summary, failure
    require("plugins.git.session_status").load(repo, {one = tree .. PATHSEP .. "src", two = repo, three = tree},
      function(result, err) summary, failure = result, err end)
    wait_until(function() return summary or failure end, "No session Git status")
    test.ok(summary, failure)
    test.equal(summary.root.subject, "Add c")
    test.is_nil(summary.sessions.two)
    local checkout = summary.sessions.one
    test.equal(checkout, summary.sessions.three)
    test.equal(checkout.branch, "feature")
    test.ok(checkout.linked)
    test.equal(checkout.added, 2)
    test.equal(checkout.removed, 1)
    test.equal(checkout.untracked, 1)
    os.remove(tree .. PATHSEP .. "new.txt")
    local function files(item)
      local count = panes.count()
      unmerged.open({path = repo}, "main", item)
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
      end, "The diff did not open")
      return names
    end
    test.same(files {name = "feature", head = "feature", ahead = 1, changes = 1, path = tree}, {"a.txt", "b.txt"})
    test.same(files {name = "feature", head = "feature", ahead = 1, changes = 0}, {"b.txt"})
    test.same(files {name = "feature", head = "feature", ahead = 0, changes = 1, path = tree}, {"a.txt"})
    panes.reset_for_tests()
    test.ok(test.remove_tree(root, 30))
  end)
end)
