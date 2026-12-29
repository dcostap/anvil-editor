local common = require "core.common"
local json = require "core.json"
local test = require "core.test"
local worker_pool = require "core.worker_pool"
local replies = require "core.workers.agent_replies"

local function entry(role, content) return json.encode {type = "message", message = {role = role, content = content}} end
local function text(value) return {type = "text", text = value} end
local function call(name, arguments) return {type = "toolCall", name = name, arguments = arguments} end

-- Seam: the end of a Pi session file as what the agent said last.
test.describe("Agent replies", function()
  test.it("finds the last text, and the newest steps of the last turn", function()
    local file = table.concat({
      entry("user", {text "Fix it"}),
      entry("assistant", {text "Old", call("bash", {command = "old"})}),
      entry("user", {text "Go on"}),
      entry("assistant", {text "I'll look.", call("bash", {command = "rg a\nls"}), call("mcp__tools__read", {path = "a.c"})}),
      entry("toolResult", {text "found"}),
      entry("assistant", {call("bash", {command = "make"}), call("wait")}),
    }, "\n") .. "\n"
    local reply = replies.last_reply(file, true)
    test.same(reply, {text = "I'll look.", steps = {"wait", "bash: make", "read: a.c"}})
  end)

  test.it("gives the reply of an earlier turn, but not its steps", function()
    local reply = replies.last_reply(entry("assistant", {text "Done", call("bash", {command = "a"})}) .. "\n" .. entry("user", {text "More"}), true)
    test.same(reply, {text = "Done", steps = {}})
  end)

  test.it("shows an error instead of the previous success", function()
    local error_entry = json.encode {type = "message", message = {role = "assistant", content = {}, stopReason = "error", errorMessage = "No connection"}}
    test.equal(replies.last_reply(entry("assistant", {text "Done"}) .. "\n" .. error_entry, true).text, "No connection")
  end)

  test.it("skips a reply on an abandoned branch", function()
    local file = table.concat({
      json.encode {id = "a", type = "message", message = {role = "assistant", content = {text "Kept"}}},
      json.encode {id = "b", parentId = "a", type = "message", message = {role = "assistant", content = {text "Dropped"}}},
      json.encode {id = "c", parentId = "a", type = "branch_summary", summary = "Went back"},
    }, "\n")
    test.equal(replies.last_reply(file, true).text, "Kept")
  end)

  test.it("skips broken lines, and tells when a part of a file has no reply", function()
    test.same(replies.last_reply("", true), {steps = {}})
    test.is_nil(replies.last_reply(entry("assistant", {text "Cut"}) .. "\n" .. entry("toolResult", {text "x"}), false))
    test.equal(replies.last_reply(entry("assistant", {text "Fine"}) .. '\n{"role":"assistant"', true).text, "Fine")
    local long = replies.last_reply(entry("assistant", {text(("é"):rep(2000))}), true).text
    test.ok(#long < 1300 and long:find("\u{2026}$") and not long:find("\xC3\u{2026}"), "A cut keeps whole characters")
  end)

  test.it("reads only the files that changed", function()
    local root = USERDIR .. PATHSEP .. "agent-replies"
    test.ok(common.mkdirp(root .. PATHSEP .. "terminal-sessions"))
    local function write(name, data) local file = assert(io.open(root .. PATHSEP .. name, "wb")); file:write(data); file:close() end
    write("talk.jsonl", entry("assistant", {text "Hello"}) .. "\n")
    write("terminal-sessions" .. PATHSEP .. "ab12.lua", "return " .. common.serialize {
      session_id = "ab12", recovery_agent = "pid=1\nsession=" .. root .. PATHSEP .. "talk.jsonl\n"})
    local function read(known)
      local changed
      worker_pool.system():submit {kind = "core.workers.agent_replies", payload = {userdir = root, sessions = {"ab12", "cd34"}, known = known},
        on_result = function(message) changed = message.payload.changed end, on_error = function(message) test.fail(tostring(message.error)) end}
      local deadline = system.get_time() + 30
      while not changed and system.get_time() < deadline do coroutine.yield(0.01) end
      return changed
    end
    local first = read {}
    test.equal(first.ab12.text, "Hello")
    test.is_nil(first.cd34)
    test.same(read {ab12 = first.ab12.stamp}, {})
    write("terminal-sessions" .. PATHSEP .. "ab12.agent", "session=" .. root .. PATHSEP .. "fresh.jsonl\n")
    local fresh = read {ab12 = first.ab12.stamp}
    test.ok(fresh.ab12 and not fresh.ab12.text, "A new conversation has no reply yet")
    test.ok(test.remove_tree(root))
  end)
end)
