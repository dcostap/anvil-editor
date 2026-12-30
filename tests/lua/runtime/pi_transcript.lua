local json = require "core.lsp.json"
local test = require "core.test"
local transcript = require "plugins.pi_conversation.transcript"

-- Seam: the entries of `agent_transcript` as the blocks of a Conversation.
test.describe("Pi transcript", function()
  local function call(name, arguments) return "\u{2192} " .. name .. " " .. json.encode(arguments) end

  test.it("puts each result in the row of its call, also for parallel calls of one tool", function()
    local blocks = transcript.blocks({
      {id = "1", role = "user", text = "Fix it"},
      {id = "2", role = "assistant", text = "I'll look.\n" .. call("bash", {command = "rg foo\nls"}) .. "\n"
        .. call("bash", {command = "make"}) .. "\n" .. call("read", {path = "C:\\work\\src\\main.c"}), tool_call_ids = {"a", "b", "c"}},
      {id = "3", role = "toolResult", tool_name = "bash", tool_call_id = "b", text = "error", is_error = true, duration_ms = 1500},
      {id = "4", role = "toolResult", tool_name = "bash", tool_call_id = "a", text = "found"},
    }, "C:/work")
    test.equal(#blocks, 3)
    test.same({blocks[1].kind, blocks[2].kind, blocks[2].text, blocks[3].kind}, {"user", "assistant", "I'll look.", "run"})
    local steps = blocks[3].steps
    test.same({steps[1].summary, steps[1].output, steps[1].failed}, {"rg foo ls", "found"})
    test.same({steps[2].output, steps[2].failed, steps[2].seconds}, {"error", true, 1.5})
    test.same({steps[3].name, steps[3].summary, steps[3].running}, {"read", "src\\main.c", true})
    local text, failures = transcript.run_summary(blocks[3])
    test.same({text, failures}, {"2 bash · 1 read", 1})
  end)

  test.it("puts the subagents of parallel starts in one block after their calls", function()
    local start = call("subagent_start", {title = "A"})
    local blocks = transcript.blocks {
      {id = "1", role = "assistant", text = start .. "\n" .. start, tool_call_ids = {"a", "b"}},
      {id = "2", role = "toolResult", tool_name = "subagent_start", tool_call_id = "a", text = "Started", subagents = {"sa-1"}},
      {id = "3", role = "toolResult", tool_name = "subagent_start", tool_call_id = "b", text = "Started", subagents = {"sa-2"}},
      {id = "4", role = "custom", custom_type = "subagent-updates", text = "# Done", subagents = {"sa-1"}},
    }
    test.same({#blocks, blocks[1].kind, blocks[2].kind, blocks[3].kind}, {3, "run", "agents", "run"})
    test.same(blocks[2].agents, {"sa-1", "sa-2"})
    test.same(blocks[3].steps[1].agents, {"sa-1"})
  end)

  test.it("tells how much of a usage limit's time has gone", function()
    local now = 1000000
    local limits = {sessionResetAt = (now + 2 * 3600) * 1000, weeklyResetAt = (now + 86400) * 1000, weeklyWindowMinutes = 2880}
    test.equal(transcript.pace(limits, "session", now), 60)
    test.equal(transcript.pace(limits, "weekly", now), 50, "Pi can report another window")
    test.is_nil(transcript.pace(limits, "session", now + 7200), "The limit has reset")
    test.is_nil(transcript.pace({}, "weekly", now))
    test.equal(transcript.pace({sessionResetAt = (now + 90000) * 1000}, "session", now), 0)
  end)

  test.it("keeps calls of later messages in one run until Pi writes text", function()
    local blocks = transcript.blocks {
      {id = "1", role = "assistant", text = call("bash", {command = "a"}), tool_call_ids = {"a"}},
      {id = "2", role = "toolResult", tool_name = "bash", tool_call_id = "a", text = ""},
      {id = "3", role = "custom", custom_type = "background-notice", text = "Job done"},
      {id = "4", role = "assistant", text = call("mcp__anvil__agent_read", {terminal = "t"}), tool_call_ids = {"b"}},
      {id = "5", role = "assistant", text = "Finished"},
      {id = "6", role = "assistant", text = call("bash", {}), tool_call_ids = {"c"}},
    }
    test.equal(#blocks, 3)
    test.equal(#blocks[1].steps, 3)
    test.same({blocks[1].steps[2].name, blocks[1].steps[3].name}, {"background notice", "agent_read"})
    test.equal(blocks[2].text, "Finished")
  end)

  test.it("does not take an arrow in Pi's text for a call", function()
    local blocks = transcript.blocks {{id = "1", role = "assistant", text = "Flow:\n\u{2192} next {step}\nEnd"}}
    test.same({#blocks, blocks[1].text}, {1, "Flow:\n\u{2192} next {step}\nEnd"})
  end)

  test.it("shows calls that Pi cut, and names the entry to load", function()
    local message = {id = "1", role = "assistant", capped = true, tool_call_ids = {"a"},
      text = '\u{2192} write {"path":"src/a.lua","content":"local x = \\"1…'}
    local step = transcript.blocks({message})[1].steps[1]
    test.equal(step.summary, "src/a.lua")
    test.equal(step.entries[1], message)
    test.ok(transcript.detail(step):find("local x", 1, true))
  end)

  test.it("shows an agent's message without Anvil's header, and only a change of model", function()
    local blocks = transcript.blocks {
      {id = "0", role = "model", text = "local/deep"}, {id = "00", role = "thinking_level", text = "high"},
      {id = "1", role = "custom", custom_type = "anvil-task", text = "Anvil agent task from brave-otter\nRequest: 12\n\nCheck\n\nthis"},
      {id = "2", role = "model", text = "local/deep"},
      {id = "3", role = "model", text = "local/fast"}, {id = "4", role = "thinking_level", text = "off"},
    }
    test.equal(#blocks, 2)
    test.same({blocks[1].author, blocks[1].text}, {"brave-otter", "Check\n\nthis"})
    test.equal(blocks[2].text, "Model: fast · Thinking: off")
  end)

  test.it("shows an open edit as a diff, and output with fences unbroken", function()
    local detail = transcript.detail {arguments = json.encode {path = "a.lua", edits = {{oldText = "one", newText = "two\nthree"}}},
      output = "```\ncode\n```"}
    test.ok(detail:find("```diff\n-one\n+two\n+three\n```", 1, true))
    test.ok(detail:find("````\n```\ncode\n```\n````", 1, true))
    test.is_nil(detail:find("a.lua", 1, true), "The row already says the path")
    test.ok(transcript.detail({arguments = json.encode {command = "make `x`"}}):find("^```sh\nmake `x`\n```"))
    test.equal(transcript.detail {arguments = "{}"}, "")
  end)

  test.it("holds back a table row of a live answer until it is whole", function()
    local head, rule, row = "Found:\n\n| A | B |\n", "|---|---|\n", "| 1 | 2 |\n"
    for _, case in ipairs {
      {"Found:\n\n| A", "Found:\n\n"}, {head, "Found:\n\n"}, {head .. "|---|-", "Found:\n\n"},
      {head .. rule, head .. rule}, {head .. rule .. "|", head .. rule}, {head .. rule .. row .. "| 3 |", head .. rule .. row},
      {head .. rule .. row .. "\nDone | re", head .. rule .. row .. "\nDone | re"}, {"| A | B |\n", ""}, {"Plain", "Plain"}, {"", ""},
    } do
      test.equal(transcript.live_text(case[1]), case[2])
    end
  end)

  test.it("formats tokens, times and summaries as Pi does", function()
    test.same({transcript.tokens(999), transcript.tokens(1234), transcript.tokens(85000), transcript.tokens(1.5e6)},
      {"999", "1.2k", "85k", "1.5M"})
    test.same({transcript.duration(0.42), transcript.duration(200), transcript.duration(7500)}, {"0.4s", "3m 20s", "2h 5m"})
    test.equal(transcript.cache_miss {tokens = 85000, idle_ms = 720000, cost = 0.42},
      "Cache miss after 12m idle: 85k tokens re-billed (~$0.42)")
    test.equal(transcript.summary_markdown("## Goal\nShip\n<read-files>\na.lua\nb.lua\n</read-files>"),
      "## Goal\nShip\n\n### Read files\n\n- a.lua\n- b.lua")
    test.equal(transcript.summary_preview("## Goal\n\n1. Ship **it**\n"), "Ship **it**")
  end)
end)
