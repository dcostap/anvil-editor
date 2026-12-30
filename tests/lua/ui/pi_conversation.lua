local command = require "core.command"
local config = require "core.config"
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
    if method == "agent_transcript" and params.subagent then
      -- A subagent's own conversation. `talks` has its entries, and `agents` its row.
      local row
      for _, agent in ipairs(self.agents) do if agent.id == params.subagent then row = agent end end
      local messages, seen = {}, params.after == nil
      for _, entry in ipairs(self.talks[params.subagent] or {}) do
        if seen then messages[#messages + 1] = entry end
        seen = seen or entry.id == params.after
      end
      return nil, {instance = "i1", messages = messages, active_turn = row.active, subagent = row,
        context = {tokens = row.context_tokens, window = row.context_window, percent = 25, auto = true}}
    elseif method == "agent_transcript" then
      if params.overview then
        return nil, {commands = {{name = "mean", source = "prompt", text = "Get what I mean?"},
          {name = "simple", source = "prompt", description = "Simplicity"},
          {name = "limits", source = "extension", description = "Show the limits"}}}
      elseif params.entry_id then
        if not self.full[params.entry_id] then return {code = "failed", message = "The entry is too large"} end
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
        partial_message = self.partial and {text = self.partial}, prompt_suggestion = self.suggestion,
        draft = params.draft and self.draft or nil,
        subagents = self.agents and params.subagents and {revision = 1, agents = self.agents} or nil}
    elseif method == "agent_read" then
      return nil, {model = self.model, thinking = self.thinking, waiting_for_user = self.question ~= nil,
        activity = {phase = self.working and "thinking" or "idle", since = os.time() * 1000, tools = self.tools or {},
          prompt = self.question and {title = self.question}}}
    elseif method == "pi.models" then
      return nil, {models = {{provider = "local", id = "deep", name = "Deep", levels = {"low", "high"}, level = "high"},
        {provider = "local", id = "fast", name = "Fast", levels = {"off"}}}, compact_with_model = self.compact_with_model}
    elseif method == "files.put_temp" then
      return nil, {path = "C:/temp/anvil-pastes/1/" .. params.name}
    end
    if method == "pi.draft" and self.lose_draft then return {code = "offline", message = "Not connected"} end
    if method == "pi.draft" and self.draft then
      if params.base ~= self.draft then return {code = "failed", message = "The draft changed in Pi's Terminal"} end
      self.draft = params.text
      return nil, {}
    end
    self.sent[#self.sent + 1] = {method = method, params = params}
    if self.refuse then return {code = "failed", message = self.refuse} end
    if method == "pi.dequeue" then self.draft = "Queued\n\n" .. self.draft
    elseif method == "pi.rewind" then
      for i = #self.entries, index_of(params.entry), -1 do table.remove(self.entries, i) end
    end
    return nil, {}
  end
  pi.client = {features = {"pi.subagent"}, request = function(_, method, params, _, on_reply)
    core.add_thread(function()
      local err, result = pi:answer(method, params)
      -- As over the wire, the View gets its own tables.
      on_reply(err, result and json.decode(json.encode(result)))
    end)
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
    context.client = external_agents.own_client
    external_agents.own_client = function() return context.pi.client end
    context.clipboard = system.get_clipboard()
  end)

  test.after_each(function(context)
    if context.finish then context.finish() end
    for _, view in ipairs(terminal.open_views()) do
      local pane = panes.pane_for_view(view)
      if pane then panes.close(pane, {force = true}) else view:on_close() end
    end
    panes.reset_for_tests()
    terminal._set_native_for_tests(nil)
    external_agents.own_client = context.client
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
    test.equal(core.active_view, conversation.box)
    test.equal(panes.pane_for_view(conversation.box).current_view, view, "The Pane must keep its Terminal View")
    wait_until(function() return #conversation.items == 3 end, "The messages did not show")
    test.same({conversation.items[1].kind, conversation.items[2].kind, conversation.items[3].kind}, {"user", "run", "assistant"})
    test.ok(command.perform("terminal:toggle_conversation"))
    test.equal(core.active_view, view)
    core.on_event("textinput", "x")
    wait_until(function() return context.session.writes[1] == "x" end, "The Terminal did not take its input back")
  end)

  test.it("shows the mark of the model's maker before the model, when it knows the maker", function(context)
    local conversation = open(context)
    local draw_canvas, marks = renderer.draw_canvas, {}
    renderer.draw_canvas = function(canvas, x, y, ...)
      marks[#marks + 1] = {x = x, y = y}
      return draw_canvas(canvas, x, y, ...)
    end
    context.finish = function() renderer.draw_canvas = draw_canvas end
    local function marked()
      local place, found = zone(conversation, "model"), false
      for _, mark in ipairs(marks) do
        found = found or mark.x >= place.x and mark.x < place.x + place.w and mark.y >= place.y and mark.y < place.y + place.h
      end
      return found
    end
    -- The frame loop draws the Conversation.
    local label = zone(conversation, "model").w
    test.not_ok(marked(), "A model of an unknown maker has a mark")
    context.pi.model = {provider = "local", id = "claude-opus-5-6"}
    wait_until(function() core.redraw = true; return zone(conversation, "model").w > label and marked() end, "The model has no mark")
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
    test.equal(conversation.box:get_text(), "")
    test.equal(conversation.outbox[1].text, "Run the tests")
    local typed = conversation.outbox[1].key
    wait_until(function() return #context.pi.sent == 1 end, "The message did not reach Pi")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.text}, {"chat.send", "Run the tests"})
    test.equal(context.pi.sent[1].params.recipient.instance, "i1")
    context.pi.entries = {{id = "u1", role = "user", text = "Run the tests"}}
    context.pi.partial = "All"
    local card
    wait_until(function()
      for _, item in ipairs(conversation.items) do if item.key == typed then card = item.text; return true end end
    end, "The sent message did not show")
    wait_until(function() return #conversation.outbox == 0 and conversation.texts.partial end, "The live answer did not show")
    test.equal(conversation.texts.u1.view, card, "The message must stay the text that the user sent")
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
    wait_until(function() return conversation.error end, "The refusal did not show")
    test.same({conversation.box:get_text(), conversation.error, #conversation.outbox}, {"Hello", "Conversation changed", 0})
  end)

  test.it("goes back to before a message with /undo", function(context)
    local entries = talk()
    entries[6] = {id = "u2", role = "user", text = "Now the tests"}
    entries[7] = {id = "a3", role = "assistant", text = "Done"}
    local conversation = open(context, entries)
    core.on_event("textinput", "/undo")
    press("return")
    wait_until(function() return conversation.box:get_text() == "Now the tests" end, "/undo did not bring the message back")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.entry}, {"pi.rewind", "u2"})
    wait_until(function() return #conversation.messages == 5 and not conversation.rewound end, "The later messages did not go")
  end)

  test.it("completes a saved prompt and Pi's predicted prompt with Tab", function(context)
    context.pi.suggestion = "run the tests"
    local conversation = open(context)
    wait_until(function() return conversation:ghost() == "run the tests" end, "The prediction did not show")
    press("tab")
    test.equal(conversation.box:get_text(), "run the tests")
    conversation.box:set_text("")
    core.on_event("textinput", "Hm. ge")
    test.is_nil(conversation:ghost())
    core.on_event("textinput", "t w")
    test.equal(conversation:ghost(), "hat I mean?")
    press("tab")
    test.equal(conversation.box:get_text(), "Hm. Get what I mean?")
    conversation.box:set_text("")
    press("escape")
    test.is_nil(conversation:ghost(), "Escape must dismiss the prediction")
  end)

  test.it("starts the hint and the predicted prompt at the caret, also after a space in the empty box", function(context)
    local conversation = open(context)
    local draw_text, starts = renderer.draw_text, {}
    renderer.draw_text = function(font, text, x, ...)
      starts[text] = x
      return draw_text(font, text, x, ...)
    end
    context.finish = function() renderer.draw_text = draw_text end
    core.on_event("textinput", " ")
    test.equal(conversation.box:get_text(), "")
    local function at_caret(text)
      local caret = conversation.box:get_caret_screen_position(1, 1)
      test.ok(caret > conversation.box.position.x, "The space did not move the caret")
      wait_until(function() core.redraw = true; return starts[text] == caret end, text .. " does not start at the caret")
    end
    at_caret("Message Pi")
    context.pi.suggestion = "run the tests"
    at_caret("run the tests")
  end)

  test.it("chooses the model and the thinking level from a list", function(context)
    local conversation, view = open(context)
    core.on_event("textinput", "/mod")
    test.equal(conversation.picker.list:selected_row().text, "model")
    press("return")
    test.equal(conversation.picker.title, "Model")
    test.equal(core.active_view, conversation.picker.input)
    test.equal(conversation.picker.list:selected_row().text, "Deep", "The list must start at the current model")
    core.on_event("textinput", "fas")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The model did not change")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.model}, {"pi.configure", "fast"})
    context.pi.model = {provider = "local", id = "deep"}
    wait_until(function() return conversation.model.id == "deep" end, "The status did not update")
    conversation.box:set_text("half a draft")
    click(view, zone(conversation, "thinking"))
    test.same({conversation.picker.title, conversation.picker.list:selected_row().text}, {"Thinking level", "high"})
    press("escape")
    test.is_nil(conversation.picker)
    test.equal(conversation.box:get_text(), "half a draft", "A closed list must give the draft back")
  end)

  test.it("runs a command that needs the Terminal there", function(context)
    local conversation, view = open(context)
    core.on_event("textinput", "/limits")
    press("return")
    wait_until(function() return core.active_view == view end, "The Terminal did not show")
    wait_until(function() return #context.session.writes == 2 end, "The command did not run")
    test.same(context.session.writes, {"/limits", "\r"})
    test.equal(conversation.box:get_text(), "")
  end)

  test.it("puts the path of a dropped file at the caret, and shows it as a link", function(context)
    local conversation, view = open(context)
    local path = USERDIR .. PATHSEP .. "conversation-drop.txt"
    local file = assert(io.open(path, "wb")); file:write("data"); file:close()
    core.on_event("textinput", "Look at and tell")
    conversation.box.buffer:set_selection(1, 8)
    test.ok(view:on_drop {files = {path}, text = ""})
    test.equal(conversation.box:get_text(), "Look at " .. path .. " and tell")
    conversation.box.buffer:set_selection(1, 1)
    local function link()
      local render = conversation.box:get_line_render(1)
      for _, fragment in ipairs(render and render.fragments or {}) do
        if fragment.link and fragment.link.path == path then return fragment.text == "conversation-drop.txt" end
      end
    end
    wait_until(link, "The path does not show as a link")
    conversation.box.buffer:set_selection(1, 12)
    wait_until(function() return not link() end, "A caret in the path must show its text")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The message did not reach Pi")
    test.equal(context.pi.sent[1].params.text, "Look at " .. path .. " and tell")
    test.ok(os.remove(path))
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

  -- Records each frame that shows messages, with animations on: how far the end is, the texts that it draws, and the
  -- lowest edge of the last message.
  local function watch(context, conversation)
    local frames, draw, draw_text, transitions = {}, conversation.draw, renderer.draw_text, config.transitions
    config.transitions = true
    conversation.draw = function(self)
      local texts = {}
      renderer.draw_text = function(font, text, ...)
        texts[#texts + 1] = tostring(text)
        return draw_text(font, text, ...)
      end
      local ok, err = pcall(draw, self)
      renderer.draw_text = draw_text
      if not ok then error(err, 0) end
      local last = self.items[#self.items]
      if not last then return end
      local places = {}
      for _, item in ipairs(self.items) do places[item.id] = item.y - self.scroll.y end
      frames[#frames + 1] = {places = places, left = self:max_scroll() - self.scroll.y, drawn = table.concat(texts, "\n"),
        bottom = last.y + last.h - self.scroll.y, messages = #self.messages}
    end
    context.finish = function() config.transitions, conversation.draw, renderer.draw_text = transitions, nil, draw_text end
    return frames
  end

  -- Opens Pi's Terminal, and watches its Conversation from the first frame.
  local function open_watched(context, entries)
    context.pi.entries = entries
    local view = terminal.open {cwd = "C:/work/demo", focus = true, placement = "new"}
    wait_until(function() return view.agent_app == "pi" end, "The Terminal did not report Pi")
    view.session_id = view.session_id or "talk"
    test.ok(command.perform("terminal:toggle_conversation"))
    local frames = watch(context, view.conversation)
    wait_until(function() return view.conversation.setup and #view.conversation.commands > 0 end, "The Conversation did not load")
    return view.conversation, frames, view
  end

  local function draw_for(seconds)
    local deadline = system.get_time() + seconds
    while system.get_time() < deadline do core.redraw = true; coroutine.yield(0.01) end
  end

  test.it("shows the end of the conversation, whole and formatted, from its first frame", function(context)
    local entries = {}
    for i = 1, 60 do
      entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant",
        text = ("Message %d is **bold**.\n\n## Title\n\n- one\n- two"):format(i)}
    end
    -- Pi cuts a long answer to fit its page.
    local long = {}
    for i = 1, 150 do long[i] = ("Line %d is **bold** too.\n"):format(i) end
    context.pi.full.m60 = table.concat(long, "\n") .. "\nThe last line."
    entries[60].text, entries[60].truncated, entries[60].total_chars = context.pi.full.m60:sub(1, 800), true, #context.pi.full.m60
    local conversation, frames = open_watched(context, entries)
    draw_for(0.5)
    test.ok(#frames > 3, "The Conversation did not draw")
    for i, frame in ipairs(frames) do
      test.ok(math.abs(frame.left) < 1, ("Frame %d is %d pixels from the end"):format(i, frame.left))
      test.not_ok(frame.drawn:find("**", 1, true), ("Frame %d shows Markdown source"):format(i))
      test.ok(frame.drawn:find("The last line.", 1, true), ("Frame %d shows a cut message"):format(i))
      test.ok(frame.drawn:find("deep", 1, true), ("Frame %d does not show the model"):format(i))
    end
    test.equal(#conversation.messages, 40, "It must not load older messages while the end shows")
  end)

  test.it("keeps a short end in place while older messages fill the View", function(context)
    local entries = {}
    for i = 1, 30 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message " .. i} end
    local ids, lines = {}, {}
    for i = 1, 60 do ids[i], lines[i] = "c" .. i, tool("read", {path = "f" .. i}) end
    entries[31] = {id = "calls", role = "assistant", text = table.concat(lines, "\n"), tool_call_ids = ids}
    for i = 1, 60 do entries[31 + i] = {id = "r" .. i, role = "toolResult", tool_name = "read", tool_call_id = "c" .. i, text = "ok"} end
    entries[92] = {id = "end", role = "assistant", text = "Done."}
    local conversation, frames = open_watched(context, entries)
    wait_until(function() return conversation:max_scroll() > 0 end, "The older messages did not fill the View")
    draw_for(0.2)
    for i, frame in ipairs(frames) do
      test.ok(math.abs(frame.bottom - frames[1].bottom) < 1, ("Frame %d moved the last message"):format(i))
    end
  end)

  test.it("scrolls on without a jump when older messages load on the way", function(context)
    local entries = {}
    for i = 1, 160 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message " .. i} end
    local conversation, frames = open_watched(context, entries)
    wait_until(function()
      if conversation.scroll.to.y > 0 then conversation:scroll_by(-150) end
      coroutine.yield(0.01)
      return #conversation.messages == #entries
    end, "The older messages did not load")
    for i = 2, #frames do
      for id, y in pairs(frames[i].places) do
        local before = frames[i - 1].places[id]
        test.ok(not before or y >= before - 1, ("Frame %d moved %s up by %d pixels"):format(i, id, before and before - y or 0))
      end
    end
  end)

  test.it("keeps a run open while older steps join it", function(context)
    local entries = {{id = "u1", role = "user", text = ("Start\n\n"):rep(60)}}
    local ids, lines = {}, {}
    for i = 1, 30 do ids[i], lines[i] = "c" .. i, tool("read", {path = "f" .. i}) end
    entries[2] = {id = "calls", role = "assistant", text = table.concat(lines, "\n"), tool_call_ids = ids}
    for i = 1, 30 do entries[2 + i] = {id = "r" .. i, role = "toolResult", tool_name = "read", tool_call_id = "c" .. i, text = "ok"} end
    for i = 1, 25 do entries[32 + i] = {id = "m" .. i, role = i % 2 == 1 and "assistant" or "user", text = ("Message " .. i .. "\n\n"):rep(4)} end
    local conversation = open(context, entries)
    local run = conversation.items[1]
    test.equal(run.kind, "run")
    local steps = run.count
    conversation:toggle(run.key)
    wait_until(function() return conversation.items[2].kind == "step" end, "The run did not open")
    conversation:scroll_by(-math.huge)
    wait_until(function() return #conversation.messages == #entries end, "The older messages did not load")
    wait_until(function()
      for i, item in ipairs(conversation.items) do
        if item.kind == "run" then return item.count > steps and conversation.items[i + 1].kind == "step" end
      end
    end, "The run closed")
  end)

  test.it("goes straight to what is new when it shows again, and glides only to live messages", function(context)
    local entries = {}
    for i = 1, 30 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message **" .. i .. "**"} end
    local conversation, frames, view = open_watched(context, entries)
    terminal.open {cwd = "C:/work/demo", focus = true, placement = "new"}
    wait_until(function() return not conversation.session.shown() end, "The Conversation still shows")
    draw_for(0.3)
    for i = 31, 60 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message **" .. i .. "**"} end
    panes.focus(panes.pane_for_view(view))
    wait_until(function() return #conversation.messages == 60 end, "The new messages did not load")
    draw_for(0.3)
    for i, frame in ipairs(frames) do
      test.ok(math.abs(frame.left) < 1, ("Frame %d is %d pixels from the end"):format(i, frame.left))
      test.not_ok(frame.drawn:find("**", 1, true), ("Frame %d shows Markdown source"):format(i))
    end
    local before = #frames
    entries[61] = {id = "m61", role = "assistant", text = ("One more\n\n"):rep(6)}
    wait_until(function() return #conversation.messages == 61 end, "The live message did not arrive")
    draw_for(0.5)
    local glided = false
    for i = before + 1, #frames do glided = glided or frames[i].left > 1 end
    test.ok(glided, "A live message must glide in")
    test.ok(math.abs(frames[#frames].left) < 1, "The end does not show")
  end)

  -- A long talk, scrolled to its end. Each message is one line, "Message <n>", between blank space.
  local function long_talk(context)
    local entries = {}
    for i = 1, 40 do entries[i] = {id = "m" .. i, role = i % 2 == 1 and "user" or "assistant", text = "Message " .. i} end
    local conversation, view = open(context, entries)
    wait_until(function() return conversation.scroll.y > 0 and conversation.scroll.y == conversation.scroll.to.y end, "The end does not show")
    return conversation, view
  end

  -- The middle of the text of message `key` on the screen, and its left and right edges.
  local function text_place(conversation, key)
    for _, item in ipairs(conversation.items) do
      if item.key and item.key:match("^m%d+") == key then
        local x = conversation:column() + item.x
        local y = conversation.position.y - conversation.scroll.y + item.y + (item.head or 0) + item.pad
        return y + item.text:get_line_height() / 2, x, x + item.w
      end
    end
  end

  test.it("scrolls with the mouse wheel", function(context)
    local conversation = long_talk(context)
    local x, width = conversation:column()
    core.on_event("mousemoved", x + width / 2, conversation.position.y + 40, 1, 1)
    local before = conversation.scroll.y
    core.on_event("mousewheel", 1, 0)
    wait_until(function() return conversation.scroll.y < before end, "The wheel did not scroll the messages")
  end)

  test.it("selects across messages, scrolls at the edge, and copies the selection", function(context)
    local conversation, view = long_talk(context)
    local y, x = text_place(conversation, "m39")
    local y2, _, right = text_place(conversation, "m40")
    view:on_mouse_pressed("left", x, y, 1)
    view:on_mouse_moved(right - 1, y2, 1, 1)
    view:on_mouse_released("left", right - 1, y2)
    test.ok(command.perform("conversation:copy_messages"))
    test.equal(system.get_clipboard(), "Message 39\n\nMessage 40")

    -- Upwards from the blank space below the last message, with the pointer above the View.
    local start = conversation.scroll.y
    local below = text_place(conversation, "m40") + conversation.items[#conversation.items].text:get_line_height()
    view:on_mouse_pressed("left", x, below, 1)
    view:on_mouse_moved(x, conversation.position.y - 60, 0, -1)
    wait_until(function() return conversation.scroll.y < start / 2 end, "The drag did not scroll")
    view:on_mouse_released("left", x, conversation.position.y - 60)
    command.perform("conversation:copy_messages")
    local copied = system.get_clipboard()
    test.ok(copied:find("Message 20\n\nMessage 21\n\n", 1, true) and copied:find("Message 40$"), copied)

    -- A click takes the selection away.
    view:on_mouse_pressed("left", x, conversation.position.y + 1, 1)
    view:on_mouse_released("left", x, conversation.position.y + 1)
    test.is_nil(conversation.selection:selected_text())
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
    test.equal(restored:get_focus_view(), restored.conversation.box)
    restored:on_close()
  end)

  test.it("shares one draft with Pi's editor, both ways", function(context)
    context.pi.draft = "from the Terminal"
    local conversation, view = open(context)
    wait_until(function() return conversation.box:get_text() == "from the Terminal" end, "The draft of Pi did not show")
    core.on_event("textinput", ", and here")
    command.perform("terminal:toggle_conversation")
    test.equal(core.active_view, view)
    wait_until(function() return context.pi.draft == "from the Terminal, and here" end, "The draft did not reach Pi")
    context.pi.draft = "changed there"
    command.perform("terminal:toggle_conversation")
    wait_until(function() return conversation.box:get_text() == "changed there" end, "The change in Pi did not show")
    -- Both sides change at once.
    core.on_event("textinput", " and here")
    context.pi.draft = "another text"
    wait_until(function() return conversation.box:get_text() == "another text\n\nchanged there and here" end, "A text got lost")
    wait_until(function() return context.pi.draft == conversation.box:get_text() end, "The two drafts differ")
  end)

  test.it("leaves the keys to the Terminal while that shows", function(context)
    local conversation, view = open(context)
    command.perform("terminal:toggle_conversation")
    test.equal(core.active_view, view)
    for _, name in ipairs {"send", "cancel", "complete", "edit_messages", "insert_model", "paste_image", "insert_new_line"} do
      test.not_ok(command.is_valid("conversation:" .. name), name .. " must not take a key of the Terminal")
    end
    command.perform("terminal:toggle_conversation")
    test.equal(core.active_view, conversation.box)
    test.ok(command.is_valid("conversation:send"))
  end)

  test.it("leaves Tab and Escape to the text when it has no use for them", function(context)
    local conversation = open(context)
    core.on_event("textinput", "one two")
    conversation.box.buffer:set_selection(1, 1, 1, 4)
    press("escape")
    test.not_ok(conversation.box:has_selection(), "Escape leaves the selection")
    test.not_ok(command.is_valid("conversation:complete"))
    test.not_ok(command.is_valid("conversation:cancel"))
  end)

  test.it("keeps a refused message and the next draft", function(context)
    local conversation = open(context)
    context.pi.refuse = "Pi is busy"
    core.on_event("textinput", "First")
    press("return")
    core.on_event("textinput", "Second")
    wait_until(function() return conversation.error end, "The refusal did not show")
    test.equal(conversation.box:get_text(), "First\n\nSecond")
  end)

  test.it("sends a deletion again after a lost request, and a command only after its draft", function(context)
    context.pi.draft = "hello world"
    local conversation, view = open(context)
    wait_until(function() return conversation.box:get_text() == "hello world" end, "The draft of Pi did not show")
    context.pi.lose_draft = true
    conversation.box:set_text("hello")
    wait_until(function() return conversation.failed_draft end, "The request did not fail")
    context.pi.lose_draft = nil
    wait_until(function() return context.pi.draft == "hello" end, "The deletion did not reach Pi")
    test.equal(conversation.box:get_text(), "hello")
    context.pi.lose_draft = true
    conversation.box:set_text("/limits")
    press("return")
    wait_until(function() return conversation.error end, "The failure did not show")
    test.same({core.active_view, conversation.box:get_text(), #context.session.writes}, {conversation.box, "/limits", 0})
    context.pi.lose_draft = nil
    press("return")
    wait_until(function() return core.active_view == view end, "The command did not go to the Terminal")
    test.equal(context.pi.draft, "")
  end)

  test.it("sends a text that starts with a path, and shows a sent prompt once", function(context)
    local conversation = open(context)
    core.on_event("textinput", "/limits/data.csv is wrong")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The message did not reach Pi")
    test.equal(context.pi.sent[1].params.text, "/limits/data.csv is wrong")
    context.pi.entries[1] = {id = "u1", role = "user", text = "/limits/data.csv is wrong"}
    wait_until(function() return #conversation.messages == 1 end, "The message did not show")
    context.pi.working = true
    conversation.box:set_text("/simple now")
    press("return")
    wait_until(function() return conversation.outbox[1] and conversation.outbox[1].accepted end, "Pi did not take the prompt")
    context.pi.entries[2] = {id = "u2", role = "user", text = "Make it as simple as you can."}
    wait_until(function() return #conversation.messages == 2 end, "The prompt did not show")
    test.equal(#conversation.outbox, 0)
  end)

  test.it("does not edit a message that Pi cut", function(context)
    local conversation = open(context, {{id = "u1", role = "user", text = "The start of", truncated = true, total_chars = 900}})
    wait_until(function() return conversation.messages[1].incomplete end, "The View did not ask for the rest")
    test.not_ok(conversation:edit_messages())
  end)

  test.it("sends to the queue, and takes the queue back", function(context)
    context.pi.working, context.pi.draft = true, ""
    local conversation = open(context, talk())
    wait_until(function() return conversation.working end, "Pi does not work")
    core.on_event("textinput", "Later")
    test.ok(command.perform("conversation:send_after_work"))
    wait_until(function() return context.pi.sent[1] end, "The message did not reach Pi")
    test.equal(context.pi.sent[1].params.queue, true)
    core.on_event("textinput", "half")
    test.ok(command.perform("conversation:take_queue_back"))
    wait_until(function() return conversation.box:get_text() == "Queued\n\nhalf" end, "The queue did not come back")
  end)

  test.it("edits messages in their place, and drops the changes on Escape", function(context)
    local entries = talk()
    entries[6] = {id = "u2", role = "user", text = "Now the tests"}
    entries[7] = {id = "a3", role = "assistant", text = "Done\nand more"}
    local conversation = open(context, entries)
    core.on_event("textinput", "draft")
    test.ok(command.perform("conversation:edit_messages"))
    local function editing() return core.active_view.block and core.active_view.block.key end
    test.equal(editing(), "a3:0")
    core.on_event("textinput", "!")
    test.equal(core.active_view:get_text(), "Done\nand more!")
    command.perform("core:move_to_previous_line")
    test.equal(editing(), "a3:0", "The caret goes through the lines of a message first")
    command.perform("core:move_to_previous_line")
    test.equal(editing(), "u2")
    command.perform("core:move_to_previous_line")
    test.equal(editing(), "a2:0")
    command.perform("core:move_to_previous_line")
    test.equal(editing(), "u1", "The caret skips the tool calls")
    for _ = 1, 5 do command.perform("core:move_to_next_line") end
    test.equal(core.active_view, conversation.box, "Down goes back to the draft")
    command.perform("core:move_to_previous_line")
    test.ok(core.active_view == conversation.box, "Up stays in the draft")
    test.ok(command.perform("conversation:edit_messages"))
    test.equal(core.active_view:get_text(), "Done\nand more!", "F2 resumes the unsent edit")
    test.ok(press("escape"))
    test.same({core.active_view, conversation.box:get_text(), #context.pi.sent}, {conversation.box, "draft", 0})
    command.perform("conversation:edit_messages")
    command.perform("core:move_to_next_line")
    test.is_nil(conversation.copies, "Returning to the prompt finishes an unchanged edit")
  end)

  test.it("keeps lines around the caret visible, as other Editors do", function(context)
    local lines = {}
    for i = 1, 200 do lines[i] = "Line " .. i .. "  " end
    local text = table.concat(lines, "\n")
    local conversation = open(context, {{id = "a1", role = "assistant", text = text}})
    test.ok(command.perform("conversation:edit_messages"))
    local box = core.active_view
    local function around()
      local y, h = box:row_top() + conversation.scroll.y - conversation.scroll.to.y, box:get_line_height()
      return (y - conversation.position.y) / h, (conversation:messages_bottom() - y) / h
    end
    local function move(name, count)
      for _ = 1, count do command.perform(name) end
      wait_until(function() return (conversation.caret or ""):match("^(%d+):") == tostring((box:caret())) end, "The View did not follow the caret")
    end
    move("core:move_to_previous_line", 100)
    local above = around()
    test.ok(above > 4, "Only " .. above .. " lines show above the caret")
    move("core:move_to_next_line", 60)
    local _, below = around()
    test.ok(below > 5, "Only " .. below .. " lines show below the caret")
    command.perform("conversation:cancel")
    -- A draft that is taller than the box scrolls in it.
    conversation.box:set_text(text)
    conversation.box:set_caret(100, 1)
    local own = conversation.box
    wait_until(function() return own:get_visible_scroll_context_lines() > 2 end, "The box keeps no lines around the caret")
    conversation.box:set_text("One line")
    wait_until(function() return own:get_visible_scroll_context_lines() == 0 end, "A text that fits must not scroll")
  end)

  test.it("sends an edited message in place of the old one", function(context)
    local entries = talk()
    entries[6] = {id = "u2", role = "user", text = "Now the tests"}
    entries[7] = {id = "a3", role = "assistant", text = "Done"}
    local conversation, view = open(context, entries)
    wait_until(function() return #conversation.items == 5 end, "The messages did not show")
    local item = conversation.items[4]
    local x, width = conversation:column()
    view:on_mouse_moved(x + width / 2, conversation.position.y - conversation.scroll.y + item.y + 2, 0, 0)
    click(view, zone(conversation, "edit:u2"))
    core.on_event("textinput", " and docs")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "The message did not reach Pi")
    test.same({context.pi.sent[1].method, context.pi.sent[1].params.entry, context.pi.sent[1].params.text},
      {"pi.rewind", "u2", "Now the tests and docs"})
    wait_until(function() return #conversation.messages == 5 end, "The later messages did not go")
    test.same({conversation.copies == nil, core.active_view, conversation.outbox[1].text}, {true, conversation.box, "Now the tests and docs"})
  end)

  test.it("goes on from an answer of Pi that the user changed", function(context)
    local conversation = open(context, talk())
    command.perform("conversation:edit_messages")
    test.not_ok(command.perform("conversation:send_edited"), "The old text sends nothing")
    core.on_event("textinput", " Not the tests.")
    press("return")
    test.equal(#context.pi.sent, 0)
    test.equal(core.active_view:get_text(), "Fixed the **build**. Not the tests.\n", "Enter types a new line in an answer")
    test.ok(command.perform("conversation:send_edited"))
    wait_until(function() return context.pi.sent[1] end, "The answer did not reach Pi")
    local sent = context.pi.sent[1].params
    test.same({sent.entry, sent.part, sent.text}, {"a2", 0, "Fixed the **build**. Not the tests."})
    test.is_nil(conversation.copies)
  end)

  test.it("shows each running tool with its command, and folds them when Pi goes on", function(context)
    local entries = talk()
    entries[6] = {id = "a3", role = "assistant", tool_call_ids = {"c3", "c4"},
      text = tool("bash", {command = "cd src\nmake"}) .. "\n" .. tool("read", {path = "b.c"})}
    context.pi.working, context.pi.tools = true, {{id = "c3", name = "bash", started_at = os.time() * 1000}}
    local conversation = open(context, entries)
    local function kinds()
      local list = {}
      for i = 4, #conversation.items do list[#list + 1] = conversation.items[i].kind end
      return table.concat(list, " ")
    end
    wait_until(function() return conversation.running.c3 and kinds() == "step call step" end, "The running tools did not show")
    test.equal(conversation.items[5].lines[1], "make")
    context.pi.working, context.pi.tools = false, {}
    wait_until(function() return kinds() == "run" end, "The tools did not fold")
  end)

  test.it("inserts a model's ID at the caret, and shows the context and the limits", function(context)
    context.pi.context.limits = {name = "Claude", session = 86, weekly = 20}
    local conversation, view = open(context)
    core.on_event("textinput", "Use for this")
    conversation.box.buffer:set_selection(1, 5)
    command.perform("conversation:insert_model")
    core.on_event("textinput", "deep")
    press("return")
    test.equal(conversation.box:get_text(), "Use local/deep (high reasoning) for this")
    click(view, zone(conversation, "usage"))
    test.ok(conversation.popover)
    click(view, zone(conversation, "compact"))
    wait_until(function() return context.pi.sent[1] end, "Pi did not compact")
    test.same({context.pi.sent[1].method, conversation.popover}, {"pi.compact"})
  end)

  test.it("compacts with a chosen model when a Pi extension can do that", function(context)
    context.pi.compact_with_model = true
    local conversation, view = open(context)
    core.on_event("textinput", "/compact-with-model keep the names")
    press("return")
    test.equal(conversation.picker.title, "Compact with model")
    core.on_event("textinput", "fas")
    press("return")
    wait_until(function() return context.pi.sent[1] end, "Pi did not compact")
    local sent = context.pi.sent[1]
    test.same({sent.method, sent.params.provider, sent.params.model, sent.params.instructions},
      {"pi.compact", "local", "fast", "keep the names"})
    click(view, zone(conversation, "usage"))
    click(view, zone(conversation, "compact_model"))
    test.same({conversation.popover, conversation.picker.title}, {nil, "Compact with model"})
    test.equal(#context.session.writes, 0, "The Terminal must not take the command")
  end)

  test.it("does not offer to compact with a model when Pi cannot", function(context)
    local conversation, view = open(context)
    click(view, zone(conversation, "usage"))
    zone(conversation, "compact")
    for i = 1, conversation.zones.count do test.not_equal(conversation.zones[i].id, "compact_model") end
  end)

  test.it("takes the preview of a path away when its image opens", function(context)
    local overlay = require "core.image_overlay"
    local path = USERDIR .. PATHSEP .. "conversation-preview.png"
    test.ok(canvas.new(8, 8):save_image(path))
    local conversation = open(context, {{id = "u1", role = "user", text = path}, {id = "a1", role = "assistant", text = "I see it."}})
    wait_until(function() return #conversation.items == 2 end, "The messages did not show")
    local x, y
    wait_until(function()
      local text = conversation:place_text(conversation.items[1])
      x, y = text.position.x + 12 * SCALE, text.position.y + text:get_line_height() / 2
      core.on_event("mousemoved", x, y, 0, 0)
      return conversation.hovered_path == path
    end, "The path is not a link")
    core.on_event("mousepressed", "left", x, y, 1)
    test.ok(overlay.is_open())
    test.is_nil(conversation.hovered_path)
    core.on_event("mousereleased", "left", x, y)
    overlay.close()
    core.on_event("mousemoved", x, y, 0, 0)
    test.equal(conversation.hovered_path, path)
    core.on_event("mousemoved", x, y + 200 * SCALE, 0, 200 * SCALE)
    test.is_nil(conversation.hovered_path, "The preview must not follow the pointer")
    test.ok(os.remove(path))
  end)

  test.it("opens Pi as a Conversation when the setting is on, but keeps the user's choice", function(context)
    local settings = require("core.config").plugins.terminal
    test.equal(settings.open_pi_as_conversation, false)
    settings.open_pi_as_conversation = true
    context.finish = function() settings.open_pi_as_conversation = false end
    local view = terminal.open {cwd = "C:/work/demo", focus = true, placement = "new"}
    wait_until(function() return view.conversation_shown end, "The Conversation did not show")
    test.equal(core.active_view, view.conversation.box)
    command.perform("terminal:toggle_conversation")
    coroutine.yield(0.2)
    test.is_nil(view.conversation_shown, "The user's choice stays")
    local restored = terminal.from_state(view:get_state())
    restored:update()
    test.is_nil(restored.conversation_shown, "The Workspace keeps the choice")
    restored:on_close()
    context.session.status = {kind = "running", revision = 2}
    wait_until(function() return not view.agent_app end, "Pi did not end")
    context.session.status = {kind = "running", revision = 3, agent_app = "pi", agent_state = "idle"}
    wait_until(function() return view.conversation_shown end, "The next Pi did not show as a Conversation")
  end)

  test.it("turns the default on and off with a command, and saves it", function(context)
    local settings = require("core.config").plugins.terminal
    local user_settings = require "plugins.settings"
    local path, saved_config = USERDIR .. PATHSEP .. "user_settings.lua", user_settings.config
    user_settings.config = {}
    context.finish = function()
      settings.open_pi_as_conversation = false
      user_settings.config = saved_config
      os.remove(path)
    end
    local name = "terminal:toggle_conversation_by_default"
    test.ok(command.perform(name), "The command must work without a Pi")
    test.equal(settings.open_pi_as_conversation, true)
    test.equal(command.get_status(name), true)
    test.equal(dofile(path).config.plugins.terminal.open_pi_as_conversation, true)
    test.ok(command.perform(name))
    test.equal(settings.open_pi_as_conversation, false)
    test.equal(command.get_status(name), false)
    test.equal(dofile(path).config.plugins.terminal.open_pi_as_conversation, false)
  end)

  -- A Pi with a batch of two subagents, and one that the first of them started.
  local function with_agents(context)
    local function agent(id, title, value)
      value.id, value.title, value.model, value.created_at = id, title, {provider = "local", id = "gpt-5"}, #context.pi.agents + 1
      value.active = value.status == "running"
      table.insert(context.pi.agents, value)
    end
    context.pi.agents, context.pi.talks = {}, {}
    agent("sa-old", "Old review", {status = "completed", managed = true, settled_at = 5000})
    agent("sa-1", "Grid sizing", {status = "running", managed = true, batch = "b1", batch_title = "Milestone", activity = "bash — make",
      started_at = (os.time() - 90) * 1000, context_tokens = 50, context_window = 200, cost = 0.5, thinking = "low"})
    agent("sa-2", "Resize form", {status = "failed", managed = true, batch = "b1", batch_title = "Milestone", activity = "No credit",
      started_at = 1000, settled_at = 5000})
    agent("sa-3", "Read the docs", {status = "running", parent = "sa-1", started_at = os.time() * 1000})
    context.pi.talks["sa-1"] = {{id = "s1", role = "user", text = "Size the grid"}, {id = "s2", role = "assistant", text = "Halfway"}}
    context.pi.talks["sa-3"] = {{id = "n1", role = "user", text = "Read them"}}
    return {
      {id = "u1", role = "user", text = "Start two agents"},
      {id = "a1", role = "assistant", text = tool("subagent_start", {title = "Milestone"}), tool_call_ids = {"c1"}},
      {id = "r1", role = "toolResult", tool_name = "subagent_start", tool_call_id = "c1", text = "Started", subagents = {"sa-1", "sa-2"}},
      {id = "a2", role = "assistant", text = "They run."},
    }
  end

  test.it("shows the subagents where Pi started them, and the ones that run above the message box", function(context)
    local conversation = open(context, with_agents(context))
    zone(conversation, "agent:r1:agents:sa-1")
    zone(conversation, "agent:r1:agents:sa-2")
    zone(conversation, "agent:live:sa-1")
    zone(conversation, "agent:live:sa-3")
    local shown = {}
    for _, row in ipairs(conversation.live_rows) do shown[#shown + 1] = row.agent and row.agent.id or row.title end
    test.same(shown, {"Milestone", "sa-1", "sa-3", "sa-2"}, "A batch stays together, and an agent goes below its parent")
    test.ok(command.perform("conversation:show_subagents"))
    test.equal(#conversation.picker.rows, 4, "The list has the finished ones too")
    press("escape")
    context.pi.agents[2].active, context.pi.agents[2].status, context.pi.agents[2].settled_at = false, "completed", 6000
    context.pi.agents[4].active, context.pi.agents[4].status, context.pi.agents[4].settled_at = false, "completed", 6000
    wait_until(function() return #conversation.live_rows == 0 and conversation.live_h == 0 end, "The finished agents did not leave")
  end)

  test.it("shows nothing about subagents for a Pi without them", function(context)
    local conversation = open(context, talk())
    context.pi.working = true
    wait_until(function() return conversation.working end, "Pi does not work")
    test.same({conversation.agent_count, conversation.live_h}, {0, 0})
    test.not_ok(command.perform("conversation:show_subagents"))
  end)

  test.it("opens a subagent's session, sends it a message and stops it", function(context)
    local conversation, view = open(context, with_agents(context))
    core.on_event("textinput", "For Pi")
    click(view, zone(conversation, "agent:live:sa-1"))
    local child = conversation.aside.view
    wait_until(function() return #child.items == 2 end, "The session did not show")
    test.equal(child.items[2].text:get_text(), "Halfway")
    test.equal(core.active_view, child.box, "The keys must go to the subagent")
    test.equal(panes.pane_for_view(child.box).current_view, view)
    table.insert(context.pi.talks["sa-1"], {id = "s3", role = "assistant", text = "Nearly done"})
    wait_until(function() return #child.items == 3 end, "The session did not follow the subagent")

    -- Its messages go to the subagent. Commands that would change Pi stay text.
    core.on_event("textinput", "/undo")
    test.is_nil(child.picker, "A subagent has no /undo")
    press("return")
    local function sent()
      for _, request in ipairs(context.pi.sent) do if request.method == "pi.subagent" then return request.params end end
    end
    wait_until(sent, "The message did not reach the subagent")
    test.same({sent().agent, sent().operation, sent().text, sent().instance}, {"sa-1", "send", "/undo", "i1"})
    context.pi.sent = {}
    click(view, zone(child, "send"))
    wait_until(sent, "The stop did not reach the subagent")
    test.same({sent().agent, sent().operation}, {"sa-1", "stop"})
    test.equal(#context.pi.sent, 1, "Pi itself must go on")

    -- An unsent message waits for its subagent.
    core.on_event("textinput", "Later")
    test.ok(press("escape"))
    test.is_nil(conversation.aside)
    test.equal(core.active_view, conversation.box)
    test.equal(conversation.box:get_text(), "For Pi")
    click(view, zone(conversation, "agent:live:sa-1"))
    test.equal(conversation.aside.view.box:get_text(), "Later")
    click(view, zone(conversation, "aside:close"))
    test.is_nil(conversation.aside)
  end)

  test.it("only shows the session of a subagent's own subagent, and goes back to its parent", function(context)
    local conversation, view = open(context, with_agents(context))
    click(view, zone(conversation, "agent:live:sa-3"))
    local child = conversation.aside.view
    wait_until(function() return #child.items == 1 end, "The session did not show")
    core.on_event("textinput", "Hello")
    press("return")
    test.same({child.box:get_text(), child.box_h, #child.outbox}, {"", 0, 0}, "Pi cannot reach it")
    click(view, zone(conversation, "aside:back"))
    test.equal(conversation.aside.view.subagent, "sa-1")
    zone(conversation.aside.view, "agent:live:sa-3")
  end)

  test.it("closes the subagent's session when Pi starts another conversation", function(context)
    local conversation, view = open(context, with_agents(context))
    click(view, zone(conversation, "agent:live:sa-1"))
    local answer = context.pi.answer
    context.pi.answer = function(pi, method, params)
      if method == "agent_transcript" and params.instance == "i1" then return {code = "replaced", message = "Another one"} end
      pi.agents = nil
      return answer(pi, method, params)
    end
    wait_until(function() return not conversation.aside end, "The old session still shows")
    test.equal(core.active_view, conversation.box)
    wait_until(function() return conversation.agent_count == 0 end, "The old subagents still show")
  end)

  test.it("warns about a cold cache only after a long quiet time", function(context)
    local entries = talk()
    entries[5] = {id = "a2", role = "assistant", text = "Fixed", timestamp = os.date("!%Y-%m-%dT%H:%M:%S.000Z", os.time() - 600)}
    local conversation = open(context, entries)
    test.is_nil(conversation:cold_for())
    table.insert(context.pi.entries, {id = "a3", role = "assistant", text = "Old", timestamp = os.date("!%Y-%m-%dT%H:%M:%S.000Z", os.time() - 3900)})
    wait_until(function() return conversation:cold_for() end, "The warning did not show")
    test.ok(math.abs(conversation:cold_for() - 3900) < 60)
    context.pi.working = true
    wait_until(function() return conversation.working end, "Pi does not work")
    test.is_nil(conversation:cold_for(), "Pi just used the cache")
  end)

  test.it("shows the shell again when Pi ends", function(context)
    local _, view = open(context, talk())
    test.equal(view.agent_app, "pi")
    context.session.status = {kind = "running", revision = 2}
    wait_until(function() return view.conversation_shown == nil end, "The Conversation stayed without Pi")
    test.equal(core.active_view, view)
    test.not_ok(command.perform("terminal:toggle_conversation"), "A shell has no Conversation")
  end)
end)
