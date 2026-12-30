-- What a Conversation says about the subagents of its Pi. An optional Pi extension runs them, and `agent_transcript`
-- gives a row for each one (`subagents`; see docs/agent-control.md). This module has no View and no Pi request.
local M = {}

-- Seconds that a finished subagent stays with the ones that run.
local KEEP = 60

local OUTCOMES = {failed = "Failed", stopped = "Stopped", interrupted = "Interrupted"}
local STATES = {queued = "Queued", starting = "Starting", parked = "Waiting for its agents", stopping = "Stopping"}

local function number(value) return type(value) == "number" and value or nil end

---Which of `agents` belong above the message box at `now`: the ones that run, their parents, and what finished with them.
---`max` leaves out the finished ones when all of them do not fit. Returns a set by ID, and how many run.
function M.live(agents, now, max)
  local by_id, batches, running, count, total = {}, {}, {}, 0, 0
  for _, agent in ipairs(agents) do by_id[agent.id] = agent end
  local function add(agent, set)
    while agent and not set[agent.id] do
      set[agent.id], total = true, total + 1
      agent = by_id[agent.parent]
    end
  end
  for _, agent in ipairs(agents) do
    if agent.active then
      count = count + 1
      add(agent, running)
      if agent.batch then batches[agent.batch] = true end
    end
  end
  local all = {}
  for id in pairs(running) do all[id] = true end
  for _, agent in ipairs(agents) do
    if agent.batch and batches[agent.batch] or (number(agent.settled_at) or 0) / 1000 > now - KEEP then add(agent, all) end
  end
  return total <= max and all or running, count
end

---The rows of the agents in the set `wanted`, as a tree: each parent before its agents, each batch before its members.
---A row has `depth`, and either `agent` or the `title` and all `members` of a batch.
function M.tree(agents, wanted)
  local children, batches, rows = {}, {}, {}
  for _, agent in ipairs(agents) do
    if agent.batch then
      batches[agent.batch] = batches[agent.batch] or {}
      table.insert(batches[agent.batch], agent)
    end
    if wanted[agent.id] then
      local parent = agent.parent and wanted[agent.parent] and agent.parent or ""
      children[parent] = children[parent] or {}
      table.insert(children[parent], agent)
    end
  end
  local add
  local function add_agent(agent, depth)
    rows[#rows + 1] = {agent = agent, depth = depth}
    add(agent.id, depth + 1)
  end
  function add(parent, depth)
    local placed = {}
    for _, agent in ipairs(children[parent] or {}) do
      local batch = agent.batch
      if not batch or #batches[batch] == 1 then add_agent(agent, depth)
      elseif not placed[batch] then
        placed[batch] = true
        rows[#rows + 1] = {title = agent.batch_title or "Batch", members = batches[batch], depth = depth}
        for _, member in ipairs(children[parent]) do if member.batch == batch then add_agent(member, depth + 1) end end
      end
    end
  end
  add("", 0)
  return rows
end

---The agents that `id` started, and the ones that those started.
function M.below(agents, id)
  local inside, list = {[id] = true}, {}
  -- A parent is always older than its agents.
  for _, agent in ipairs(agents) do
    if agent.parent and inside[agent.parent] then inside[agent.id] = true; list[#list + 1] = agent end
  end
  return list
end

---What `agent` does now, or why it ended. Empty after a success.
function M.activity(agent)
  local text = type(agent.activity) == "string" and agent.activity or ""
  if agent.active then return agent.status ~= "running" and STATES[agent.status] or text ~= "" and text or "Working" end
  local outcome = OUTCOMES[agent.status]
  return outcome and (text ~= "" and outcome .. ": " .. text or outcome) or ""
end

---Seconds that `agent` worked, or nil before it started.
function M.seconds(agent, now)
  local started, settled = number(agent.started_at), number(agent.settled_at)
  if not started then return nil end
  if agent.active then return math.max(0, now - started / 1000) end
  return settled and math.max(0, (settled - started) / 1000) or nil
end

---The use of the context in percent, or nil.
function M.context(agent)
  local tokens, window = number(agent.context_tokens), number(agent.context_window)
  return tokens and window and window > 0 and tokens / window * 100 or nil
end

---The seconds from the first start to the last end of a batch, its cost, and how many members finished.
function M.batch(members, now)
  local first, last, cost, done = math.huge, 0, 0, 0
  for _, agent in ipairs(members) do
    local started = number(agent.started_at)
    if started then
      first = math.min(first, started / 1000)
      last = math.max(last, agent.active and now or (number(agent.settled_at) or started) / 1000)
    end
    cost = cost + (number(agent.cost) or 0)
    if not agent.active then done = done + 1 end
  end
  return first < math.huge and math.max(0, last - first) or nil, cost, done
end

return M
