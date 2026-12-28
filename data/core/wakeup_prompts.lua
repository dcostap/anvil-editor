-- Sends a Tab Group's prompt to its Pis at each Wakeup, also when its Project or its Pis are not loaded. It runs in the
-- Machine server, which reaches every Pi of this PC and lives as long as Anvil.
--
-- The saved state has the last Wakeup that ran for each group, and one entry for each prompt that a Pi must still get.
-- One save writes both, so a crash neither loses a Wakeup nor runs it twice. An entry keeps its ID in each try, and Pi
-- ignores an ID that its conversation has, so another try cannot repeat a prompt. An entry goes away only when the
-- conversation has the prompt, the Tab closed, or the user discards it.
local common = require "core.common"
local storage = require "core.storage"
local wakeup = require "core.wakeup"

local prompts = {}
prompts.__index = prompts

-- Pis that start at the same time. Each one needs much memory and processor time.
local STARTS = 2
-- A start holds its place until Pi has the prompt, for at most START seconds. A running Pi gets CONNECT seconds to report.
local START, CONNECT = 60, 20
-- How long an entry can go without a Pi that takes it, and the pause between two tries, in seconds.
local GIVE_UP, RETRY = 300, 10
-- Steps come each second. A longer pause than this means that the computer slept.
local ASLEEP = 30
-- A Wakeup comes at least once a week, so an older record of the last one has no use.
local FORGET = 30 * 24 * 60 * 60

---`io` reaches the rest of the Machine server:
---`terminal(id)` returns the saved Terminal: {project, pi, live}, or nil and "closed" or an error.
---`start(project, id, done)` loads the Project and revives the Terminal. `done(ok, error, waiting)` runs once.
---`send(id, command)` gives Pi the command, once for each ID, and returns Pi's receipt, or nil and an error.
function prompts.new(io)
  return setmetatable({io = io, state = nil, workspaces = {}, tries = {}}, prompts)
end

function prompts:load()
  if self.state then return true end
  local saved, err = storage.load("wakeups", "state")
  -- Never replace a file that cannot be read: it can hold prompts that must still go out.
  if err or saved ~= nil and type(saved) ~= "table" then return false, err or "invalid state" end
  saved = saved or {}
  self.state = {done = type(saved.done) == "table" and saved.done or {},
    pending = type(saved.pending) == "table" and saved.pending or {}}
  return true
end

function prompts:save(state)
  local saved, err = storage.save("wakeups", "state", state, {history = true})
  if not saved then
    self.io.log("Wakeup prompts: state not saved: %s", tostring(err))
    return false
  end
  self.state = state
  return true
end

-- The saved Workspace of each Project, read again when its file changes. Two slots of one Project use the rule of
-- `workspace_slots`: the one with more Panes.
function prompts:read_workspaces()
  local found, best = {}, {}
  for _, key in ipairs(storage.keys("ws")) do
    if key:match("%-%d+$") and not key:find("%.tmp%-") then
      local path = table.concat({USERDIR, "storage", "ws", common.encode_filename_component(key)}, PATHSEP)
      local info, known = system.get_file_info(path), self.workspaces[key]
      if info and not (known and known.modified == info.modified and known.size == info.size) then
        local value = storage.load("ws", key)
        if type(value) == "table" and type(value.path) == "string" then
          known = {modified = info.modified, size = info.size, path = value.path, panes = value.pane_state}
        end
      end
      found[key] = info and known or nil
    end
  end
  self.workspaces = found
  local function count(item) return type(item.panes) == "table" and #(item.panes.panes or {}) or 0 end
  for key, item in pairs(found) do
    local id = common.path_compare_key(item.path)
    local other = best[id]
    if not other or count(item) > count(other.item) or count(item) == count(other.item) and key < other.key then
      best[id] = {key = key, item = item}
    end
  end
  return best
end

-- The Terminals of the Tab Group `id` in a saved Workspace, as {session, elsewhere}.
local function members(state, id)
  local panes, result, known = {}, {}, {}
  for _, pane in ipairs(state.panes or {}) do panes[pane.id] = pane end
  local function add(node)
    if type(node) ~= "table" then return end
    local view = (panes[node.pane_id or false] or {}).view
    local session = view and view.module == "plugins.terminal" and type(view.state) == "table" and view.state.session_id
    -- Two Panes can show one session.
    if session and not known[session] then
      known[session] = true
      result[#result + 1] = {session = session, elsewhere = view.state.host ~= nil}
    end
    for _, child in pairs(node) do if type(child) == "table" then add(child) end end
  end
  for _, group in ipairs(state.groups or {}) do if group.tab_group == id then add(group) end end
  return result
end

-- Makes an entry for each Pi of each group whose Wakeup came.
function prompts:check(now)
  if not self:load() then return end
  local due = {}
  for _, slot in pairs(self:read_workspaces()) do
    for _, group in ipairs(type(slot.item.panes) == "table" and slot.item.panes.tab_groups or {}) do
      local wake = type(group) == "table" and type(group.prompt) == "string" and wakeup.valid(group.wake)
      local time = wake and wakeup.previous(wake, now)
      if time and time > (group.since or now) and time > (self.state.done[group.id] or 0) then
        due[#due + 1] = {group = group, time = time, project = slot.item.path, panes = slot.item.panes}
      end
    end
  end
  if #due == 0 then return end
  local snoozes, err = storage.load("sidebar", "snoozes")
  -- Without the Snoozes, a Tab with its own time could get the prompt. The next check tries again.
  if err then return self.io.log("Wakeup prompts: Snoozes not read: %s", tostring(err)) end
  local state = {done = {}, pending = {}}
  for id, time in pairs(self.state.done) do if time > now - FORGET then state.done[id] = time end end
  local fresh = {}
  for _, item in ipairs(due) do
    local group, count = item.group, 0
    state.done[group.id] = item.time
    for _, member in ipairs(members(item.panes, group.id)) do
      local terminal, why = self.io.terminal(member.session)
      -- A Terminal that cannot be read can be a Pi. Its entry then shows the error.
      local pi = member.elsewhere or terminal and terminal.pi or not terminal and why ~= "closed"
      local snooze = type(snoozes) == "table" and tonumber(snoozes[member.session]) or 0
      -- Its own longer Snooze keeps a Tab out of this Wakeup.
      if pi and snooze <= item.time then
        count = count + 1
        local entry = {id = string.format("wake-%s-%d", group.id, item.time), terminal = member.session,
          project = item.project, group = group.name, text = group.prompt, time = item.time, attempt = 0}
        if member.elsewhere then entry.error, entry.failed = "This Pi runs on another Machine", now end
        fresh[#fresh + 1] = entry
        -- A Pi gets one prompt of a group, not one for each day that it could not get.
        fresh[member.session] = group.id
      end
    end
    self.io.log("Wakeup of %s in %s: time=%d late=%ds prompts=%d", group.id, item.project, item.time, now - item.time, count)
  end
  for _, entry in ipairs(self.state.pending) do
    local replaced = fresh[entry.terminal] and entry.id:find("wake-" .. fresh[entry.terminal] .. "-", 1, true) == 1
    if not replaced then state.pending[#state.pending + 1] = entry end
  end
  for _, entry in ipairs(fresh) do state.pending[#state.pending + 1] = entry end
  self:save(state)
end

-- Saves the state with `entry` changed by `fields`, or without the entry for nil.
function prompts:change(entry, fields)
  local state = {done = self.state.done, pending = {}}
  for _, other in ipairs(self.state.pending) do
    if other ~= entry then state.pending[#state.pending + 1] = other
    elseif fields then
      local copy = {}
      for key, value in pairs(other) do copy[key] = value end
      for key, value in pairs(fields) do copy[key] = value or nil end
      state.pending[#state.pending + 1] = copy
    end
  end
  return self:save(state)
end

local function key_of(entry) return entry.id .. " " .. entry.terminal end
prompts.key = key_of

-- What the user asked for in the Sidebar: "retry" or "discard" for the key of an entry. The Sidebar writes the file.
function prompts:read_requests()
  local info = system.get_file_info(table.concat({USERDIR, "storage", "wakeups", "requests"}, PATHSEP))
  if not info or info.modified == self.requests_modified then return end
  local requests = storage.load("wakeups", "requests")
  if type(requests) ~= "table" then return end
  self.requests_modified = info.modified
  for _, entry in ipairs({table.unpack(self.state.pending)}) do
    local request = requests[key_of(entry)]
    if entry.failed and type(request) == "table" and (request.attempt or 0) == entry.attempt then
      self.io.log("Wakeup prompt %s: %s", key_of(entry), tostring(request.action))
      if request.action == "discard" then self:change(entry)
      else self:change(entry, {error = false, failed = false, attempt = entry.attempt + 1}) end
    end
  end
end

function prompts:fail(entry, why, now)
  self.io.log("Wakeup prompt %s not sent: %s", key_of(entry), tostring(why))
  if self:change(entry, {error = tostring(why), failed = now}) then self.tries[key_of(entry)] = nil end
end

-- One step of the delivery. `clock` counts seconds and does not jump, `now` is Unix time.
function prompts:deliver(now, clock)
  if not self:load() then return end
  self:read_requests()
  -- The computer slept. That time says nothing about a Pi.
  if self.last_step and clock - self.last_step > ASLEEP then
    for _, try in pairs(self.tries) do try.since, try.started, try.next = clock, nil, clock end
  end
  self.last_step = clock
  local starting = 0
  for _, try in pairs(self.tries) do
    if try.started and clock - try.started >= START then try.started = nil end
    if try.started then starting = starting + 1 end
  end
  for _, entry in ipairs({table.unpack(self.state.pending)}) do
    local key = key_of(entry)
    if not entry.failed then
      local try = self.tries[key] or {since = clock, next = 0}
      self.tries[key] = try
      local terminal, why = self.io.terminal(entry.terminal)
      local receipt, err
      if terminal and terminal.live then
        receipt, err = self.io.send(entry.terminal, {action = "wakeup", id = entry.id, text = entry.text,
          group = entry.group, attempt = entry.attempt})
      end
      if why == "closed" then
        self.io.log("Wakeup prompt %s dropped: its Tab closed", key)
        if self:change(entry) then self.tries[key] = nil end
      elseif receipt and receipt.status == "accepted" then
        self.io.log("Wakeup prompt %s delivered: late=%ds", key, now - entry.time)
        if self:change(entry) then self.tries[key] = nil end
      elseif receipt and receipt.status == "failed" then
        self:fail(entry, receipt.error or "Pi refused the prompt", now)
      elseif receipt then
        -- Pi has it, and a busy Pi can take hours to read it.
        try.since, try.started = clock, nil
      elseif not terminal then
        try.error = why
      elseif not terminal.pi then
        try.error = "Pi does not run in this Terminal"
      else
        if err then try.error = err end
        -- A running Pi connects soon. A shell without a connected Pi can hold one that stopped, and its Project revives it.
        local needs_start = not terminal.live or clock - try.since >= CONNECT
        if needs_start and not try.started and clock >= try.next then
          if starting < STARTS then
            starting, try.started, try.next = starting + 1, clock, clock + RETRY
            self.io.start(terminal.project, entry.terminal, function(ok, start_error, waiting)
              if ok then return end
              self.io.log("Wakeup prompt %s: Pi not started: %s", key, tostring(start_error))
              try.error, try.started = start_error, nil
              -- No Window can load the Project yet. That is not a failure of this Pi.
              if waiting then try.since = clock end
            end)
          elseif not terminal.live then
            try.since = clock -- Others start first.
          end
        end
      end
      if self.tries[key] == try and clock - try.since > GIVE_UP then
        self:fail(entry, try.error or "Pi did not start", now)
      end
    end
  end
end

return prompts
