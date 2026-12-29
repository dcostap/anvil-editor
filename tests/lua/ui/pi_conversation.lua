local command = require "core.command"
local core = require "core"
local json = require "core.lsp.json"
local panes = require "core.panes"
local test = require "core.test"
local external_agents = require "plugins.external_agents"
local pi_conversation = require "plugins.pi_conversation"
local terminal = require "plugins.terminal"

-- Seam: a Terminal View with a fake native session, and a fake Machine that answers for one Pi. The keys, the mouse,
-- the Pane and the Conversation are real.
local function fake_native()
  local session = {writes = {}, status = {kind = "running", revision = 1, agent_app = "pi", agent_state = "idle"}}
  function session:update() return true, self.status end
  function session:snapshot()
    return {rows = {}, cols = 80, row_count = 24, foreground = 0xffffff, background = 0, cursor = {x = 0, y = 0}, events = {}, title = "Pi"}
  end
  function session:write(text) self.writes[#self.writes + 1] = text; return true end
  function session:stats() return {session_id = "talk", attach_count = 1, host_pid = 0, shell_pid = 0, replay_bytes = 0} end
  setmetatable(session, {__index = function() return function() return true end end})
  return {new = function() return session end}, session
end

local function tool(name, arguments) return "\u{2192} " .. name .. " " .. json.encode(arguments) end

-- A Pi whose `entries` the test changes. `sent` has each request that changes something.
local function fake_pi()
  local pi = {entries = {}, sent = {}, working = false, thinking = "high", model = {provider = "local", id = "deep"},
    context = {tokens = 1000, window = 400000, percent = 12.5, auto = true}, full = {}, cut = {}}
  local function index_of(id)
    for i, entry in ipairs(pi.entries) do if entry.id == id then return i end end
  end
  function pi:answer(method, params)
    if method == "agent_transcript" then
      if params.overview then
        return nil, {commands = {{name = "mean", source = "prompt", text = "Get what I mean?"},
          {name = "simple", source = "prompt", description = "Simplicity"},
          {name = "usage", source = "extension", description = "Show usage"}}}
      elseif params.entry_id then
        return nil, {messages = {{id = params.entry_id, text = self.full[params.entry_id]}}}
      end
      local first, last = 1, #self.entries
      if params.after then
        local at = index_of(params.after)
        if not at then return {code = "not_connected", message = "Entry is not on the current branch"} end
        first = at + 1
      elseif params.before then last = index_of(params.before) - 1; first = math.max(1, last - params.limit + 1)
      elseif not params.from_start then first = math.max(1, last - params.limit + 1) end
      local messages = {}
      for i = first, last do
        local copy = {}
        for key, value in pairs(self.entries[i]) do copy[key] = value end
        messages[#messages + 1] = copy
      end
      return nil, {instance = "i1", messages = messages, active_turn = self.working, context = self.context,
        next_before = not params.after and first > 1 and self.entries[first].id or nil,
        partial_message = self.partial and {text = self.partial}, prompt_suggestion = self.suggestion}
    elseif method == "agent_read" then
      return nil, {model = self.model, thinking = self.thinking, waiting_for_user = self.question ~= nil,
        activity = {phase = self.working and "thinking" or "idle", since = os.time() * 1000, tools = {},
          prompt = self.question and {title = self.question}}}
    elseif method == "pi.models" then
      return nil, {models = {{provider = "local", id = "deep", name = "Deep", levels = {"low", "high"}},
        {provider = "local", id = "fast", name = "Fast", levels = {"off"}}}}
    elseif method == "files.put_temp" then
      return nil, {path = "C:/temp/anvil-pastes/1/" .. params.name}
    end
    self.sent[#self.sent + 1] = {method = method, params = params}
    if self.refuse then return {code = "failed", message = self.refuse} end
    if method == "pi.rewind" then
      for i = #self.entries, index_of(params.entry), -1 do table.remove(self.entries, i) end
    end
    return nil, {}
  end
  pi.client = {request = function(_, method, params, _, on_reply)
    core.add_thread(function() on_reply(pi:answer(method, params)) end)
  end}
  return pi
end

test.describe("Pi Conversation", function()
  local function wait_until(predicate, message)
    local deadline = system.get_time() + 30
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.02)
    end
    test.fail(message)
  end

  local function press(key, event) return core.on_event("keypressed", key, event or {}) end

  test.before_each(function(context)
    panes.reset_for_tests()
    context.active = core.active_view
    local native
    native, context.session = fake_native()
    terminal._set_native_for_tests(native)
    context.pi = fake_pi()
    context.client = external_agents.client
    external_agents.client = function() return context.pi.client end
    context.clipboard = system.get_clipboard()
  end)

  test.after_each(function(context)
    for _, view in ipairs(terminal.open_views()) do
      local pane = panes.pane_for_view(view)
      if pane then panes.close(pane, {force = true}) else view:on_close() end
    end
    panes.reset_for_tests()
    terminal._set_native_for_tests(nil)
    external_agents.client = context.client
    system.set_clipboard(context.clipboard or "")
    if context.active then core.set_active_view(context.active) end
  end)

  -- Opens Pi's Terminal, and its Conversation with the command.
  local function open(context, entries)
    context.pi.entries = entries or {}
    local view = terminal.open {cwd = "C:/work/demo", focus = true, placement = "new"}
    wait_until(function() return view.agent_app == "pi" end, "The Terminal did not report Pi")
    view.session_id = view.session_id or "talk"
    test.ok(command.perform("terminal:toggle_conversation"))
    local conversation = view.conversation
    wait_until(function() return conversation.loaded and conversation.setup and #conversation.commands > 0 end, "The Conversation did not load")
    return conversation, view
  end

  -- The zone of the thing with this ID, once it draws.
  local function zone(conversation, id)
    local found
    wait_until(function()
      for i = 1, conversation.zones.count or 0 do
        if conversation.zones[i].id == id then found = conversation.zones[i]; return true end
      end
    end, "The Conversation does not show " .. id)
    return found
  end

  local function click(view, target)
    local x, y = target.x + target.w / 2, target.y + target.h / 2
    view:on_mouse_moved(x, y, 0, 0)
    view:on_mouse_pressed("left", x, y, 1)
    view:on_mouse_released("left", x, y)
  end

  local TALK = {
    {id = "u1", role = "user", text = "Fix the build"},
    {id = "a1", role = "assistant", text = tool("bash", {command = "make"}) .. "\n" .. tool("read", {path = "a.c"}), tool_call_ids = {"c1", "c2"}},
    {id = "r1", role = "toolResult", tool_name = "bash", tool_call_id = "c1", text = "error: line 3", is_error = true},
    {id = "r2", role = "toolResult", tool_name = "read", tool_call_id = "c2", text = "int main"},
    {id = "a2", role = "assistant", text = "Fixed the **build**."},
  }
  local function talk()
    local copy = {}
    for i, entry in ipairs(TALK) do copy[i] = entry end
    return copy
  end

  test.it("shows Pi's messages in the Terminal's Pane, and switches back with the same command", function(context)
    local conversation, view = open(context, talk())
    test.equal(core.active_view, conversation)
    test.equal(panes.pane_for_view(conversation).current_view, view, "The Pane must keep its Terminal View")
    wait_until(function() return #conversation.items == 3 end, "The messages did not show")
    test.same({conversation.items[1].kind, conversation.items[2].kind, conversation.items[3].kind}, {"user", "run", "assistant"})
    test.ok(command.perform("terminal:toggle_conversation"))
    test.equal(core.active_view, view)
    core.on_event("textinput", "x")
    wait_until(function() return context.session.writes[1] == "x" end, "The Terminal did not take its input back")
  end)

  test.it("folds the tool calls, and opens a run, then one step", function(context)
    local conversation, view = open(context, talk())
    click(view, zone(conversation, "a1:call:1:run"))
    click(view, zone(conversation, "a1:call:1"))
    wait_until(function()
      for _, item in ipairs(conversation.items) do
        if item.kind == "detail" and item.text:get_text():find("error: line 3", 1, true) then return true end
      end
    end, "The step did not show its output")
    click(view, zone(conversation, "a1:call:1:run"))
    wait_until(function() return #conversation.items == 3 end, "The run did not fold")
  end)

  test.it("loads a step that Pi cut when it opens", function(context)
    context.pi.full.r1 = "first\n" .. ("line\n"):rep(100) .. "the end"
    local conversation, view = open(context, {
      {id = "a1", role = "assistant", text = tool("bash", {command = "make"}), tool_call_ids = {"c1"}},
      {id = "r1", role = "toolResult", tool_name = "bash", tool_call_id = "c1", text = "first", truncated = true},
    })
    click(view, zone(conversation, "a1:call:1"))
    wait_until(function()
      local detail = conversation.items[2]
      return detail and detail.text:get_text():find("the end", 1, true)
    end, "The rest of the output did not load")
  end)

  test.it("sends a message, shows it at once, and follows Pi's live answer", function(context)
    local conversation = open(context)
    core.on_event("textinput", "Run the tests")
    context.pi.working = true
    test.ok(press("return"))
    test.equal(conversation.field:get_text(), "")
    test.equal(conversation.outbox[1].shown, "Run the tests")
    wait_until(function() return #context.pi.sent == 1 end, "The message did not reach Pi")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.text}, {"chat.send", "Run the tests"})
    test.equal(context.pi.sent[1].params.recipient.instance, "i1")
    context.pi.entries = {{id = "u1", role = "user", text = "Run the tests"}}
    context.pi.partial = "All"
    wait_until(function() return #conversation.outbox == 0 and conversation.texts.partial end, "The live answer did not show")
    local live = conversation.texts.partial.view
    context.pi.partial = "All green"
    wait_until(function() return live:get_text() == "All green" end, "The live answer did not grow")
    context.pi.partial, context.pi.working = nil, false
    table.insert(context.pi.entries, {id = "a1", role = "assistant", text = "All green now"})
    wait_until(function() return #conversation.items == 2 and not conversation.partial end, "The answer did not arrive")
    test.equal(conversation.items[2].text, live, "The answer must go on in the text that the user reads")
    test.equal(live:get_text(), "All green now")
  end)

  test.it("gives a refused message back, with the reason", function(context)
    local conversation = open(context)
    context.pi.refuse = "Conversation changed"
    core.on_event("textinput", "Hello")
    press("return")
    wait_until(function() return conversation.field.error end, "The refusal did not show")
    test.same({conversation.field:get_text(), conversation.field.error, #conversation.outbox}, {"Hello", "Conversation changed", 0})
  end)

  test.it("goes back to before a message from its button, and with /undo", function(context)
    local entries = talk()
    entries[6] = {id = "u2", role = "user", text = "Now the tests"}
    entries[7] = {id = "a3", role = "assistant", text = "Done"}
    local conversation, view = open(context, entries)
    core.on_event("textinput", "/undo")
    press("return")
    wait_until(function() return conversation.field:get_text() == "Now the tests" end, "/undo did not bring the message back")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.entry}, {"pi.rewind", "u2"})
    wait_until(function() return #conversation.messages == 5 and not conversation.rewound end, "The later messages did not go")
    local item = conversation.items[1]
    local x, width = conversation:column()
    view:on_mouse_moved(x + width / 2, conversation.position.y - conversation.scroll.y + item.y + 2, 0, 0)
    click(view, zone(conversation, "edit:u1"))
    wait_until(function() return conversation.field:get_text() == "Fix the build" and #conversation.items == 0 end,
      "The button did not go back")
  end)

  test.it("completes a saved prompt and Pi's predicted prompt with Tab", function(context)
    context.pi.suggestion = "run the tests"
    local conversation = open(context)
    wait_until(function() return conversation:ghost() == "run the tests" end, "The prediction did not show")
    press("tab")
    test.equal(conversation.field:get_text(), "run the tests")
    conversation:set_draft("")
    core.on_event("textinput", "Hm. ge")
    test.is_nil(conversation:ghost())
    core.on_event("textinput", "t w")
    test.equal(conversation:ghost(), "hat I mean?")
    press("tab")
    test.equal(conversation.field:get_text(), "Hm. Get what I mean?")
    conversation:set_draft("")
    press("escape")
    test.is_nil(conversation:ghost(), "Escape must dismiss the prediction")
  end)

  test.it("chooses the model and the thinking level from a list", function(context)
    local conversation, view = open(context)
    core.on_event("textinput", "/mod")
    test.equal(conversation.picker.list:selected_row().text, "model")
    press("return")
    test.equal(conversation.picker.title, "Model")
    test.equal(conversation.picker.list:selected_row().text, "Deep", "The list must start at the current model")
    core.on_event("textinput", "fas")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The model did not change")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.model}, {"pi.configure", "fast"})
    context.pi.model = {provider = "local", id = "deep"}
    wait_until(function() return conversation.model.id == "deep" end, "The status did not update")
    conversation:set_draft("half a draft")
    click(view, zone(conversation, "thinking"))
    test.same({conversation.picker.title, conversation.picker.list:selected_row().text}, {"Thinking level", "high"})
    press("escape")
    test.is_nil(conversation.picker)
    test.equal(conversation.field:get_text(), "half a draft", "A closed list must give the draft back")
  end)

  test.it("runs a command that needs the Terminal there", function(context)
    local conversation, view = open(context)
    core.on_event("textinput", "/usage")
    press("return")
    test.equal(core.active_view, view)
    wait_until(function() return #context.session.writes == 2 end, "The command did not run")
    test.same(context.session.writes, {"/usage", "\r"})
    test.equal(conversation.field:get_text(), "")
  end)

  test.it("sends a dropped file by its path", function(context)
    local conversation, view = open(context)
    local path = USERDIR .. PATHSEP .. "conversation-drop.txt"
    local file = assert(io.open(path, "wb")); file:write("data"); file:close()
    test.ok(view:on_drop {files = {path}, text = ""})
    test.ok(os.remove(path))
    wait_until(function() return conversation.attachments[1] and conversation.attachments[1].path end, "The file did not reach the Machine")
    core.on_event("textinput", "Look")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The message did not reach Pi")
    test.equal(context.pi.sent[1].params.text, "Look\n\nC:/temp/anvil-pastes/1/conversation-drop.txt")
  end)

  test.it("stops Pi with Escape, and copies the conversation", function(context)
    context.pi.working = true
    local conversation = open(context, talk())
    wait_until(function() return conversation.working end, "Pi does not work")
    press("escape")
    wait_until(function() return context.pi.sent[1] end, "Pi did not get the stop")
    test.equal(context.pi.sent[1].method, "agent_interrupt")
    core.on_event("textinput", "/copy")
    press("return")
    test.equal(system.get_clipboard(), "Fixed the **build**.")
    core.on_event("textinput", "/copy-all")
    press("return")
    wait_until(function() return conversation.copied == "all" end, "The conversation was not copied")
    test.ok(system.get_clipboard():find("^USER:\nFix the build\n\n%-%-%-\n\nASSISTANT:\n"))
  end)

  test.it("keeps the place while older messages load above", function(context)
    local entries = {}
    for i = 1, 90 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message " .. i .. ("\n\nmore"):rep(4)} end
    local conversation = open(context, entries)
    wait_until(function() return conversation.scroll.y > 0 and conversation.scroll.y == conversation.scroll.to.y end, "The end does not show")
    test.equal(conversation.messages[1].id, "m51")
    conversation.scroll.to.y, conversation.scroll.y = 0, 0
    wait_until(function() return conversation.messages[1].id ~= "m51" end, "The older messages did not load")
    local function top()
      for _, item in ipairs(conversation.items) do
        if item.key == "m51" then return item.y - conversation.scroll.y end
      end
    end
    wait_until(function() return conversation.scroll.y > conversation.size.y end, "The place moved to the older messages")
    test.ok(math.abs(top()) < conversation.size.y, "The message that the user read left the View")
  end)

  test.it("keeps its draft in the Workspace, and shows Pi's question", function(context)
    local conversation, view = open(context)
    core.on_event("textinput", "later")
    local state = view:get_state()
    test.same(state.conversation, {shown = true, draft = "later"})
    context.pi.question = "Allow this command?"
    zone(conversation, "waiting")
    test.equal(conversation.waiting, "Allow this command?")
    click(view, zone(conversation, "waiting"))
    test.equal(core.active_view, view)
    local restored = terminal.from_state(state)
    test.equal(restored.conversation:get_draft(), "later")
    test.equal(restored:get_focus_view(), restored.conversation)
    restored:on_close()
  end)

  test.it("shows the shell again when Pi ends", function(context)
    local _, view = open(context, talk())
    wait_until(function() return view.conversation.had_pi end, "The View did not see Pi")
    context.session.status = {kind = "running", revision = 2}
    wait_until(function() return view.conversation_shown == nil end, "The Conversation stayed without Pi")
    test.equal(core.active_view, view)
    test.not_ok(command.perform("terminal:toggle_conversation"), "A shell has no Conversation")
  end)
end)
