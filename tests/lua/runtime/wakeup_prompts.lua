local storage = require "core.storage"
local test = require "core.test"
local prompts = require "core.wakeup_prompts"

-- Seam: the saved Workspaces, Snoozes and state are real files. Only the Terminals and their Pis are simulated: each
-- has a conversation on its "disk", and Pi ignores an ID that the conversation has, as `pi-control.cjs` does.
local NINE = os.time {year = 2026, month = 12, day = 28, hour = 9, min = 0, sec = 0}
local DAY = 24 * 60 * 60

local function pane(id, session, extra)
  local state = {session_id = session}
  for key, value in pairs(extra or {}) do state[key] = value end
  return {id = id, view = {module = "plugins.terminal", state = state}}
end

local function save_workspace(groups)
  local state = {tab_groups = groups, panes = {}, groups = {}}
  local function add(group, id, session, extra)
    state.panes[#state.panes + 1] = pane(id, session, extra)
    state.groups[#state.groups + 1] = {id = "g" .. id, tab_group = group, layout = {kind = "pane", pane_id = id}}
  end
  add("daily", "p1", "one"); add("daily", "p2", "two"); add("daily", "p3", "shell"); add(nil, "p4", "root")
  test.ok(storage.save("ws", "wake-project-1", {version = 1, path = "C:\\wake-project", pane_state = state}))
end

local function daily(fields)
  local group = {id = "daily", name = "Daily", wake = {minute = 540}, prompt = "Check it", since = NINE - DAY}
  for key, value in pairs(fields or {}) do group[key] = value or nil end
  return group
end

local function world()
  local self = {terminals = {}, starts = {}, log = {}, window = true}
  for _, id in ipairs {"one", "two", "root"} do
    self.terminals[id] = {project = "C:\\wake-project", pi = true, live = false, conversation = {}}
  end
  self.terminals.shell = {project = "C:\\wake-project", pi = false, live = true, conversation = {}}
  local io = {log = function(...) self.log[#self.log + 1] = string.format(...) end}
  function io.terminal(id)
    local terminal = self.terminals[id]
    if not terminal then return nil, "closed" end
    return {project = terminal.project, pi = terminal.pi, live = terminal.live}
  end
  function io.start(_, id, done)
    self.starts[#self.starts + 1] = id
    if not self.window then return done(false, "Open Anvil on the desktop first", true) end
    if self.broken then return done(false, "It broke") end
    self.terminals[id].live = true
    self.terminals[id].queue = {}
    done(true)
  end
  function io.send(id, command)
    local terminal = self.terminals[id]
    if terminal.refuses and (terminal.refused or -1) < command.attempt then terminal.refused = command.attempt end
    if terminal.refuses then return {status = "failed", error = "No API key", attempt = command.attempt} end
    for _, item in ipairs(terminal.conversation) do if item.id == command.id then return {status = "accepted"} end end
    terminal.queue = terminal.queue or {}
    for _, item in ipairs(terminal.queue) do if item.id == command.id then return {status = "pending"} end end
    terminal.queue[#terminal.queue + 1] = {id = command.id, text = command.text}
    return {status = "pending"}
  end
  self.io, self.clock = io, 0
  -- Pi takes what waits in its queue.
  function self.read(id)
    local terminal = self.terminals[id]
    for _, item in ipairs(terminal.queue or {}) do terminal.conversation[#terminal.conversation + 1] = item end
    terminal.queue = {}
  end
  function self.step(service, now, seconds)
    self.clock = self.clock + (seconds or 1)
    service:check(now); service:deliver(now, self.clock)
  end
  return self
end

local function pending() return (storage.load("wakeups", "state") or {}).pending or {} end

test.describe("Wakeup prompts", function()
  local function clean()
    storage.clear("wakeups"); storage.clear("ws", "wake-project-1"); storage.clear("sidebar", "snoozes")
    test.remove_tree(USERDIR .. PATHSEP .. "storage-history" .. PATHSEP .. "wakeups")
  end
  test.before_each(clean)
  test.after_each(clean)

  test.it("reaches each Pi of the group once at its time, and no other Terminal", function()
    save_workspace {daily()}
    local w = world()
    local service = prompts.new(w.io)
    w.step(service, NINE - 1)
    test.equal(#pending(), 0)
    for second = 0, 5 do w.step(service, NINE + second) end
    test.equal(table.concat(w.starts, ","), "one,two", "Only unloaded Pis of the group start")
    test.equal(#pending(), 2, "A queued prompt is not a delivered one")
    w.read "one"; w.read "two"
    for second = 6, 9 do w.step(service, NINE + second) end
    test.equal(#pending(), 0)
    test.equal(w.terminals.one.conversation[1].text, "Check it")
    test.equal(#w.terminals.two.conversation, 1); test.equal(#w.terminals.root.conversation, 0)
    test.equal(w.terminals.shell.queue, nil)
    -- The next day it runs again.
    for second = 0, 3 do w.step(service, NINE + DAY + second); w.read "one"; w.read "two" end
    test.equal(#w.terminals.one.conversation, 2)
  end)

  test.it("runs one missed Wakeup late, not one for each day", function()
    save_workspace {daily {since = NINE - 9 * DAY}}
    local w = world()
    local service = prompts.new(w.io)
    for second = 0, 4 do w.step(service, NINE + 4 * DAY + 5 * 3600 + second); w.read "one"; w.read "two" end
    test.equal(#w.terminals.one.conversation, 1)
  end)

  test.it("does not run for a time that passed before the group had its prompt", function()
    save_workspace {daily {since = NINE + 60}}
    local w = world()
    local service = prompts.new(w.io)
    w.step(service, NINE + 3600)
    test.equal(#pending(), 0); test.equal(#w.starts, 0)
  end)

  test.it("leaves a Tab with its own longer Snooze alone until a Wakeup after it", function()
    save_workspace {daily()}
    storage.save("sidebar", "snoozes", {one = NINE + 3 * DAY - 60, two = NINE})
    local w = world()
    local service = prompts.new(w.io)
    for day = 0, 3 do
      for second = 0, 3 do w.step(service, NINE + day * DAY + second); w.read "one"; w.read "two" end
    end
    test.equal(#w.terminals.two.conversation, 4)
    test.equal(#w.terminals.one.conversation, 1)
  end)

  test.it("waits when it cannot read the Snoozes or its own state", function()
    save_workspace {daily()}
    local w = world()
    local service = prompts.new(w.io)
    test.ok(storage.save("sidebar", "snoozes", {}))
    local path = table.concat({USERDIR, "storage", "sidebar", "snoozes"}, PATHSEP)
    local file = assert(io.open(path, "wb")); file:write("return {"); file:close()
    w.step(service, NINE + 1)
    test.equal(#pending(), 0); test.equal(#w.starts, 0)
    test.ok(storage.save("sidebar", "snoozes", {}))
    w.step(service, NINE + 2)
    test.equal(#pending(), 2)
  end)

  test.it("shows why a prompt did not go out, and sends it when the user retries", function()
    save_workspace {daily()}
    local w = world()
    local service = prompts.new(w.io)
    w.broken = true
    for second = 0, 700, 5 do w.step(service, NINE + second, 5) end
    test.equal(#pending(), 2)
    test.equal(pending()[1].error, "It broke")
    local tries = #w.starts
    w.broken = nil
    for second = 701, 720 do w.step(service, NINE + second) end
    test.equal(#w.starts, tries, "A failed prompt waits for the user")
    storage.save("wakeups", "requests", {[prompts.key(pending()[1])] = {action = "retry", attempt = 0},
      [prompts.key(pending()[2])] = {action = "discard", attempt = 0}})
    for second = 721, 725 do w.step(service, NINE + second); w.read "one"; w.read "two" end
    test.equal(#pending(), 0)
    test.equal(#w.terminals.one.conversation, 1); test.equal(#w.terminals.two.conversation, 0)
  end)

  test.it("fails a Pi that refuses it, and one on another Machine, but not one that waits for Anvil's Window", function()
    save_workspace {daily()}
    local w = world()
    local service = prompts.new(w.io)
    w.window = false
    for second = 0, 900, 5 do w.step(service, NINE + second, 5) end
    test.equal(pending()[1].failed, nil, "Anvil had no Window")
    w.window, w.terminals.one.refuses = true, true
    for second = 901, 930 do w.step(service, NINE + second); w.read "two" end
    test.equal(#pending(), 1); test.equal(pending()[1].error, "No API key")
    -- The Tab closed, so nothing waits for its prompt.
    storage.save("wakeups", "requests", {[prompts.key(pending()[1])] = {action = "retry", attempt = 0}})
    w.terminals.one = nil
    w.step(service, NINE + 931)
    test.equal(#pending(), 0)
    clean()
    local state = {tab_groups = {daily()}, panes = {pane("p1", "far", {host = "machine"})},
      groups = {{id = "g1", tab_group = "daily", layout = {kind = "pane", pane_id = "p1"}}}}
    storage.save("ws", "wake-project-1", {version = 1, path = "C:\\wake-project", pane_state = state})
    service = prompts.new(w.io)
    w.step(service, NINE + 1)
    test.equal(pending()[1].error, "This Pi runs on another Machine")
  end)

  test.it("does not give up because the computer slept", function()
    save_workspace {daily()}
    local w = world()
    w.io.start = function() end
    local service = prompts.new(w.io)
    w.step(service, NINE)
    w.step(service, NINE + 8 * 3600, 8 * 3600)
    test.equal(pending()[1].failed, nil)
  end)

  -- The server, a Pi or its shell can end at any step. The prompt must still arrive exactly once.
  test.it("arrives exactly once whatever ends and whenever", function()
    math.randomseed(20261228)
    for round = 1, 150 do
      clean()
      save_workspace {daily()}
      local w = world()
      local service, now = prompts.new(w.io), NINE
      local save = storage.save
      for step = 1, 60 do
        now = now + 1
        local chaos = step < 40 and math.random(6) or 0
        local terminal = w.terminals[math.random(2) == 1 and "one" or "two"]
        if chaos == 1 then service = prompts.new(w.io) -- Anvil restarts.
        elseif chaos == 2 then terminal.live, terminal.queue = false, nil -- Pi and its shell die.
        elseif chaos == 3 then terminal.queue = {} -- The user presses Escape.
        elseif chaos == 4 then
          -- The disk refuses one save, and Anvil ends right after.
          storage.save = function() return false, "disk full" end
          pcall(w.step, service, now)
          storage.save = save
          service = prompts.new(w.io)
        end
        local ok, err = pcall(w.step, service, now)
        test.ok(ok, err)
        if math.random(3) == 1 or step > 45 then w.read "one"; w.read "two" end
      end
      for _, id in ipairs {"one", "two"} do
        test.equal(#w.terminals[id].conversation, 1, "round " .. round .. " " .. id)
      end
      test.equal(#pending(), 0, "round " .. round)
    end
  end)
end)
