local subagents = require "plugins.pi_conversation.subagents"
local test = require "core.test"

-- Seam: the rows of `agent_transcript` as what a Conversation says about them.
test.describe("Pi subagent rows", function()
  local function ids(set)
    local list = {}
    for id in pairs(set) do list[#list + 1] = id end
    table.sort(list)
    return list
  end

  test.it("keeps the agents that run with their parents and batches, and drops old results", function()
    local agents = {
      {id = "lead", status = "completed", settled_at = 1000}, {id = "child", parent = "lead", active = true},
      {id = "mate", batch = "b", settled_at = 1000}, {id = "worker", batch = "b", active = true},
      {id = "fresh", settled_at = 990000}, {id = "old", settled_at = 1000},
    }
    local set, count = subagents.live(agents, 1000, 9)
    test.same(ids(set), {"child", "fresh", "lead", "mate", "worker"})
    test.equal(count, 2)
    test.same(ids((subagents.live(agents, 1000, 4))), {"child", "lead", "worker"}, "The ones that run go first")
    test.same(ids((subagents.live({}, 1000, 4))), {})
  end)

  test.it("puts agents below their parents and batches, without a header for a batch of one", function()
    local rows = subagents.tree({
      {id = "a", batch = "b", batch_title = "Both"}, {id = "solo", batch = "s", batch_title = "Alone"},
      {id = "b", batch = "b"}, {id = "below", parent = "a"}, {id = "orphan", parent = "gone"},
    }, {a = true, b = true, solo = true, below = true, orphan = true})
    local shown = {}
    for _, row in ipairs(rows) do shown[#shown + 1] = row.depth .. " " .. (row.agent and row.agent.id or row.title) end
    test.same(shown, {"0 Both", "1 a", "2 below", "1 b", "0 solo", "0 orphan"})
  end)

  test.it("sums a batch, and says what an agent does", function()
    local seconds, cost, done = subagents.batch({{active = true, started_at = 10000, cost = 1},
      {started_at = 5000, settled_at = 9000, cost = 0.5}, {active = true, status = "queued"}}, 25)
    test.same({seconds, cost, done}, {20, 1.5, 1})
    test.is_nil((subagents.batch({}, 25)))
    test.equal(subagents.activity {active = true, status = "running", activity = "bash"}, "bash")
    test.equal(subagents.activity {active = true, status = "queued", activity = "bash"}, "Queued")
    test.equal(subagents.activity {status = "failed", activity = "No credit"}, "Failed: No credit")
    test.equal(subagents.activity {status = "completed"}, "")
    test.is_nil(subagents.context {context_tokens = 5, context_window = 0})
  end)
end)
