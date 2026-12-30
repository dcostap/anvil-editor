-- The Conversation: Anvil's own view of a Pi session, with its messages, a message box and Pi's status. Pi keeps
-- running in its Terminal. The View reads and answers it through the Machine server, as the Companion does.
-- See docs/development/conversation.md.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.lsp.json"
local live_render = require "core.markdown.live_render"
local MessageText = require "core.markdown.message_text"
local net = require "net"
local path_links = require "core.path_links"
local ui = require "core.ui"
local List = require "core.ui.list"
local View = require "core.view"
local worker_pool = require "core.worker_pool"
local MessageBox = require "plugins.pi_conversation.message_box"
local Selection = require "plugins.pi_conversation.selection"
local transcript = require "plugins.pi_conversation.transcript"

local Conversation = View:extend()
Conversation.context = "workspace"

function Conversation:__tostring() return "Conversation" end

local EMPTY = {}
-- A page of entries, and the size of its text. Pi answers with at most 256 KiB.
local PAGE, PAGE_CHARS, TOOL_CHARS = 40, 32000, 400
-- A long session drops its oldest entries from memory while the end shows. They load again on a scroll up.
local MAX_ENTRIES, KEEP_ENTRIES = 600, 300
-- One entry loads in at most this many parts of PAGE_CHARS. This many entries load at once, for at most this many
-- seconds before their page shows without them. Pi takes 16 reads at once, also from other devices.
local MAX_PARTS, PARALLEL_ENTRIES, ENTRY_WAIT = 16, 6, 1
-- A page shows when its messages are formatted, or after FORMAT_WAIT seconds. One frame gives a long one at most FORMAT_SLICE seconds.
local FORMAT_WAIT, FORMAT_SLICE = 0.5, 0.008
-- Seconds of a frame that can go to the format of other texts that it shows, such as a live answer or an opened step.
local SETTLE_SECONDS = 0.02
-- Seconds from one read to the next: while Pi works, and while it is idle.
local WORKING_PAUSE, IDLE_PAUSE = 0.2, 1
-- The conversation and the message box are at most this wide, at scale 1, so that lines stay easy to read.
local MAX_WIDTH = 820
-- The box shows at most this many rows, and a running command this many lines, as in Pi's Terminal.
local MAX_ROWS, CALL_LINES = 14, 5
-- The Machine refuses a longer request.
local MAX_DRAFT = 60000
-- Seconds of quiet typing before the draft goes to Pi.
local DRAFT_PAUSE = 0.2
-- The working line and the running tools move this often. A smooth animation would draw each frame for hours.
local WORKING_FRAME = 0.1
local FOLD_RATE = 18
-- Providers keep a prompt cache for up to an hour. The next message after this much quiet can cost a whole new prompt.
local CACHE_SECONDS = 50 * 60

-- Commands that the Conversation runs itself. Pi runs its prompts and skills, and Pi's Terminal the rest.
local NATIVE = {
  {name = "model", description = "Choose the model"},
  {name = "thinking", description = "Choose the thinking level"},
  {name = "undo", description = "Go back to before your last message, and edit it"},
  {name = "tree", description = "Go back to one of your messages"},
  {name = "copy", description = "Copy Pi's last message", reads = true},
  {name = "copy-all", description = "Copy the whole conversation", reads = true},
  {name = "compact", description = "Compact the context"},
  {name = "usage", description = "Show the context and the usage limits", reads = true},
}
-- The Conversation of a subagent runs only the ones with `reads`. The others change Pi itself.
local NATIVE_NAMES = {}
for _, item in ipairs(NATIVE) do item.source = "native"; NATIVE_NAMES[item.name] = item end

local function number(value) return type(value) == "number" and value or nil end
local function text_or_nil(value) return type(value) == "string" and value ~= "" and value or nil end

---`session` connects the View to one Pi:
---  terminal()        its Terminal Session ID, or nil before it has one
---  project()         the Project of that Terminal, as its Machine names it
---  client()          a Machine Client, or nil and an error
---  cwd()             Pi's folder
---  on_this_pc()      whether Pi runs on this PC, so that it can read this PC's files
---  shown()           whether the user can see the View now
---  open_terminal(text)  shows Pi's Terminal, and types `text` there when given
---  add_box(box), remove_box(box)  follow each box that can have the focus
---  subagent, owner  the row of a subagent to show in place of Pi, and the Conversation of that Pi
function Conversation:new(session)
  Conversation.super.new(self)
  self.session = session
  self.scrollable = true
  self.owner, self.agent = session.owner, session.subagent
  self.subagent = self.agent and self.agent.id
  -- Pi reaches only the subagents that it started itself.
  self.read_only = self.agent ~= nil and self.agent.managed ~= true
  self.commands, self.uploads, self.files, self.zones = {}, 0, {}, {}
  self.open, self.texts, self.folds, self.moves, self.births, self.seen, self.running = {}, {}, {}, {}, {}, {}, {}
  self.run_keys = {}
  self.stick, self.last_max, self.content_h, self.box_h, self.live_h = true, 0, 0, 0, 0
  self.selection = Selection(self)
  -- The box below the messages, and the box that takes the keys: this one, a message that the user edits, or a list's.
  self.box = self:new_box("")
  self.focused = self.box
  self.box.buffer.read_only = self.read_only
  self:forget_agents()
  self:reset()
  if self.owner then self.instance, self.setup = self.owner.instance, self.owner.setup end
  -- An unfocused window runs only background threads, and a visible conversation must still follow Pi.
  core.add_background_thread(function() self:follow() end)
end

function Conversation:get_name() return "Conversation" end

function Conversation:new_box(text)
  local box
  box = MessageBox(text, {conversation = self, on_change = function() self:box_changed(box) end, on_height = function() self:changed() end})
  self:show_paths(box)
  self.session.add_box(box)
  return box
end

function Conversation:close_box(box)
  self.session.remove_box(box)
  box:on_close()
end

---Gives the keys to `box`.
function Conversation:focus(box)
  local had_focus = core.active_view and core.active_view.in_conversation == self
  self.focused = box
  if had_focus and core.active_view ~= box then core.set_active_view(box) end
  core.redraw = true
end

-- `text` shows a path as a link when it names a file or folder of this PC, or a file that went to Pi's Machine from here.
function Conversation:show_paths(text)
  text.markdown_path_links = function(path) return self:is_file(path) end
  text.markdown_open_path = function(path, x, y)
    local file = self:local_file(path)
    if file then path_links.open(file, x, y) end
    return true
  end
end

---The file on this PC that `path` in a message names, or nil.
function Conversation:local_file(path)
  if self.session.on_this_pc() then return path end
  return self.files[path] and self.files[path].source
end

function Conversation:is_file(path)
  local known = self.files[path]
  if not known then
    known = {exists = false}
    self.files[path] = known
  end
  if known.exists or known.job or known.checked and system.get_time() < known.checked + 2 or not self.session.on_this_pc() then
    return known.exists
  end
  local function finish(exists)
    known.job, known.checked, known.exists = nil, system.get_time(), exists
    if not exists or self.closed then return end
    for _, entry in pairs(self.texts) do live_render.refresh(entry.view) end
    for _, box in pairs(self.copies or EMPTY) do live_render.refresh(box) end
    live_render.refresh(self.box)
  end
  known.job = worker_pool.system():submit {kind = "file_info", priority = "interactive", payload = {paths = {path}},
    on_result = function(message) finish(message.payload.infos[1] and true or false) end,
    on_error = function() finish(false) end}
  return false
end

function Conversation:on_close()
  self.closed = true
  for _, entry in pairs(self.texts) do entry.view:on_close() end
  self.texts = {}
  if self.picker and self.picker.input then self:close_box(self.picker.input) end
  for _, box in pairs(self.copies or EMPTY) do self:close_box(box) end
  self:close_box(self.box)
end

---Shows `message` above the box until the user types.
function Conversation:set_error(message)
  self.error = message
  core.redraw = true
end

-- Forgets the messages, for another conversation or another branch of this one.
function Conversation:reset()
  self.messages, self.blocks, self.items, self.outbox = {}, {}, {}, {}
  self.older, self.loaded, self.partial = nil, false, nil
  self:stop_editing()
  self.selection:clear()
  self:changed()
end

function Conversation:changed()
  self.laid_out = nil
  core.redraw = true
end

------------------------------------------------------------------------------------------------------------------
-- Pi, through its Machine

---Sends one request about this Pi. `on_reply(err, result)` runs once.
function Conversation:request(method, params, on_reply, bytes)
  local client, why = self.session.client()
  local terminal = self.session.terminal()
  if not client or not terminal then
    return on_reply({code = "offline", message = why or "Pi is not connected"})
  end
  if method == "agent_transcript" then params.subagent = self.subagent end
  params.project, params.terminal = self.session.project(), terminal
  client:request(method, params, bytes, function(err, result, body)
    if self.closed then return end
    if not err and body and #body > 0 then
      local ok, value = pcall(json.decode, body)
      if ok then result = value else err = {code = "failed", message = "Pi sent an invalid answer"} end
    end
    on_reply(err, result)
    core.redraw = true
  end)
end

-- Sends a request from a thread. The function that it returns waits for the answer, so requests can run at once.
function Conversation:ask(method, params)
  local done, err, result
  self:request(method, params, function(e, r) done, err, result = true, e, r end)
  local deadline = system.get_time() + 20
  return function()
    while not done and not self.closed and system.get_time() < deadline do coroutine.yield(0.02) end
    if not done then return {code = "timeout", message = "Pi did not answer"} end
    return err, result
  end
end

-- Sends a request from a thread, and waits for its answer.
function Conversation:call(method, params) return self:ask(method, params)() end

-- Changes this conversation: `on_done()` runs when Pi accepted it. A refusal shows at the message box, and runs `on_fail()`.
function Conversation:act(method, params, on_done, on_fail)
  params.instance = self.instance
  self:request(method, params, function(err)
    if err then
      if on_fail then on_fail() end
      return self:set_error(err.message or err.code)
    end
    self.hurry = true
    if on_done then on_done() end
  end)
end

-- True when Pi's Machine knows `method`.
local function supports(self, method)
  local client = self.session.client()
  for _, name in ipairs(client and client.features or EMPTY) do if name == method then return true end end
  return false
end

local function page_options(self)
  return {instance = self.instance, format = "json", include_tools = true, limit = PAGE, max_chars = PAGE_CHARS,
    tool_chars = TOOL_CHARS}
end

function Conversation:follow()
  while not self.closed do
    local shown, started = self.session.shown(), system.get_time()
    -- What Pi wrote while the View was hidden is not live.
    if not shown then self.catching_up = true end
    -- The draft also goes to Pi when the user just switched to its Terminal.
    self:sync_draft()
    if (shown or self.failed_draft) and not self.closed then
      local again = self:refresh()
      if again then goto continue end
    end
    do
      local now = system.get_time()
      local pause = not shown and 0.25 or self.working and WORKING_PAUSE or IDLE_PAUSE
      local deadline, frame = math.max(started + pause, now + 0.05), now
      while not self.closed and not self.hurry do
        now = system.get_time()
        if now >= deadline or self.draft_due and now >= self.draft_due then break end
        if self.session.shown() ~= shown then break end
        if shown and (self.working or self.live_count > 0) and now >= frame then core.redraw, frame = true, now + WORKING_FRAME end
        coroutine.yield(0.05)
      end
      self.hurry = false
    end
    ::continue::
  end
end

-- One draft: Pi's own editor holds it, and the box shows it. So the user can switch between the two at any time, and
-- what saves Pi's draft, such as an extension, also saves this one. `pi_draft` is the last text that both had.
-- `failed_draft` is a text that Pi perhaps got: a request for it failed, and the next read tells.

-- Pi's editor changes these characters in the text that it gets.
local function in_editor(text) return (text:gsub("\r\n?", "\n"):gsub("\t", "    ")) end

-- Sends the draft to Pi after a change, and then does what waits for it.
function Conversation:sync_draft()
  self.draft_due = nil
  local err
  while not err and not self.failed_draft and self.pi_draft and self.instance do
    -- The user can type during a request, so the text can have changed again.
    local text = in_editor(self.box:get_text())
    if text == self.pi_draft then break end
    local params = {instance = self.instance, text = text, base = self.pi_draft}
    if #json.encode(params) > MAX_DRAFT then
      err = {message = "This text is too long for Pi's Terminal"}
      self:set_error(err.message)
    else
      err = self:call("pi.draft", params)
      if self.closed then return end
      if err then self.failed_draft = text else self.pi_draft = text end
    end
  end
  local after = self.after_draft
  -- After a failed request, the next read comes first, unless Pi cannot answer at all.
  if not after or self.failed_draft and not err and not self.failure then return end
  self.after_draft = nil
  after(err or self.failed_draft and {message = self.failure} or nil)
end

---Runs `action(err)` in the reading thread, when Pi's editor has the text of the box, or when that failed.
function Conversation:when_synced(action)
  self.after_draft, self.hurry = action, true
end

local function receive_draft(self, draft)
  local text, failed = in_editor(self.box:get_text()), self.failed_draft
  self.failed_draft = nil
  if failed and draft == self.pi_draft then return -- The request did not arrive. The next one has the same base.
  elseif failed and draft == failed then self.pi_draft = draft; return
  elseif self.pi_draft == nil or failed then
    -- The first draft from Pi, or both sides changed. No text gets lost: an extension of Pi can have an older draft.
    if text == "" or text == self.saved_draft and draft ~= "" then text = draft
    elseif draft ~= "" and not text:find(draft, 1, true) then text = draft:find(text, 1, true) and draft or draft .. "\n\n" .. text end
    self.saved_draft, self.pi_draft = nil, draft
  elseif text ~= self.pi_draft then return
  else text, self.pi_draft = draft, draft end
  if text == in_editor(self.box:get_text()) then return end
  local line, col = self.box:caret()
  local at_end = self.box:caret_at_end()
  self.box:set_text(text)
  if not at_end then self.box:set_caret(line, col) end
end

-- Reads what is new. Returns true when Pi has more.
function Conversation:refresh()
  local options = page_options(self)
  options.include_partial = true
  if not self.subagent then
    options.draft, options.background = true, ""
    if supports(self, "pi.subagent") then options.subagents = self.agents_revision or 0 end
  end
  local last = self.messages[#self.messages]
  options.after = last and last.id
  local transcript_reply = self:ask("agent_transcript", options)
  local status_reply = not self.subagent and self:ask("agent_read", {instance = self.instance})
  local err, result = transcript_reply()
  if self.closed then return end
  if err then
    local message = tostring(err.message or err.code)
    if err.code == "replaced" and not self.subagent then
      -- Pi started another conversation in this Terminal.
      self:reset()
      self:forget_agents()
      self.instance, self.setup, self.pi_context, self.rewound, self.pi_draft, self.failed_draft = nil, nil, nil, nil, nil, nil
      return true
    elseif message:find("current branch", 1, true) then
      -- Pi went back in its session tree.
      self:reset()
      return true
    end
    self.failure = message
    self.failing_since = self.failing_since or system.get_time()
    core.redraw = true
    coroutine.yield(0.5)
    return
  end
  self.failure, self.failing_since = nil, nil
  if self.subagent and type(result.subagent) ~= "table" then
    -- This is Pi's own conversation.
    self.failure, self.failing_since = "Reload this Pi to get Anvil's new extension", 0
    return
  end
  -- The messages show whole, together with the status, so nothing that shows moves for what comes after it.
  self:complete_messages(result.messages or EMPTY)
  if not self.loaded or self.catching_up then self:prepare_messages(result.messages or EMPTY) end
  local status_err, status
  if status_reply then status_err, status = status_reply() end
  if self.closed then return end
  local more = self:receive(result)
  if status and not status_err then self:receive_status(status) end
  self:load_setup()
  return more
end

---Takes one page of `agent_transcript`. Returns true when Pi has more new entries.
function Conversation:receive(result)
  local first = #self.messages == 0
  local entries = result.messages or EMPTY
  if self.rewound then
    -- Pi goes back after its turn ends. Until then, it still sends the messages that the user left.
    local still = false
    for _, message in ipairs(entries) do still = still or message.id == self.rewound.id end
    if still and system.get_time() < self.rewound.deadline then return false end
    self.rewound = nil
  end
  self.instance = result.instance or self.instance
  if first then self.older = text_or_nil(result.next_before) end
  self:add_messages(entries)
  if self.working ~= (result.active_turn == true) then
    self.working = result.active_turn == true
    self:changed()
  end
  local context = type(result.context) == "table" and result.context or nil
  if context then
    local failure = type(context.error) == "table" and context.error or nil
    if failure and self.pi_context and failure.time ~= self.compaction_failure then self:set_error(failure.text) end
    self.compaction_failure = failure and failure.time
    self.pi_context = context
  end
  if type(result.draft) == "string" then receive_draft(self, result.draft) end
  local more_agents = self:receive_agents(result.subagents)
  if self.subagent then self:receive_agent(result.subagent) end
  self.jobs = type(result.background) == "table" and result.background or EMPTY
  self.suggestion = not self.working and text_or_nil(result.prompt_suggestion) or nil
  if self.suggestion == self.dismissed_suggestion then self.suggestion = nil
  elseif self.suggestion then self.dismissed_suggestion = nil end
  local partial = type(result.partial_message) == "table" and text_or_nil(result.partial_message.text) or nil
  partial = partial and text_or_nil(transcript.live_text(partial))
  if partial ~= self.partial then
    self.partial = partial
    self.glide = self.loaded and not self.catching_up
    self:changed()
  end
  if not self.working then
    self.stopping = nil
    -- An accepted message that Pi wrote in another form, such as an expanded prompt, does not stay here.
    for i = #self.outbox, 1, -1 do
      local sent = self.outbox[i]
      if sent.accepted and system.get_time() - sent.accepted > 3 then table.remove(self.outbox, i); self:changed() end
    end
  end
  self.loaded = true
  core.redraw = true
  local more = text_or_nil(result.next_after) ~= nil
  if not more then self.catching_up = nil end
  return more_agents or more
end

local function comparable(text)
  return (text:gsub("%[Image: original[^\n]*%]", ""):gsub("%[image%]", ""):gsub("%s+", ""))
end

-- True for a text that Pi replaces with one of its prompts or skills.
function Conversation:is_prompt(text)
  local name = text:match("^/(%S+)")
  for _, command in ipairs(name and self.commands or EMPTY) do if command.name == name then return true end end
  return false
end

function Conversation:add_messages(entries, before)
  local known = {}
  for _, message in ipairs(self.messages) do known[message.id] = true end
  local added = {}
  for _, message in ipairs(entries) do
    if not known[message.id] then added[#added + 1] = message end
  end
  if #added == 0 then return end
  -- Only what Pi just wrote fades in, and moves the messages up smoothly.
  self.quiet = before or not self.loaded or self.catching_up
  self.glide = not self.quiet
  if before then
    for i = #added, 1, -1 do table.insert(self.messages, 1, added[i]) end
  else
    for _, message in ipairs(added) do
      self.messages[#self.messages + 1] = message
      if message.role == "user" then
        local prompt
        for i, sent in ipairs(self.outbox) do
          if sent.accepted and self:is_prompt(sent.text) then prompt = prompt or i end
          local wanted = comparable(sent.text)
          if comparable(message.text or ""):sub(1, #wanted) == wanted then
            table.remove(self.outbox, i)
            -- The text that the user sent goes on as this message, in its place.
            if not self.texts[message.id] then self.texts[message.id], self.texts[sent.key] = self.texts[sent.key], nil end
            self.moves[message.id], self.moves[sent.key] = self.moves[sent.key], nil
            self.births[message.id], self.seen[message.id] = {amount = 0.6}, true
            prompt = nil
            break
          end
        end
        -- Pi writes the text of a prompt or skill, not its command.
        if prompt then table.remove(self.outbox, prompt) end
      elseif message.role == "toolResult" then
        self.git_due = true
      end
    end
    -- The live text goes on as the entry that it became.
    for _, message in ipairs(added) do
      local live = self.texts.partial
      if live and message.role == "assistant" and (message.text or ""):find("%S") then
        if not self.texts[message.id .. ":0"] then self.texts[message.id .. ":0"], self.texts.partial = live, nil end
        self.seen[message.id .. ":0"] = true
        self.partial = nil
      end
    end
    if self:at_end() and #self.messages > MAX_ENTRIES then
      local kept = {}
      for i = #self.messages - KEEP_ENTRIES + 1, #self.messages do kept[#kept + 1] = self.messages[i] end
      self.messages, self.older = kept, kept[1].id
    end
  end
  self:rebuild()
end

-- A run gets its key from its first step. It keeps that key while older steps join it, or while its first steps go, so it
-- stays open and in its place.
local function keep_run_keys(self)
  local keys, taken = {}, {}
  for _, block in ipairs(self.blocks) do
    if block.kind == "run" then
      for _, step in ipairs(block.steps) do
        local key = self.run_keys[step.key] or step.result and self.run_keys[step.result]
        if key and not taken[key] then block.key = key; break end
      end
      taken[block.key] = true
      for _, step in ipairs(block.steps) do keys[step.key] = block.key end
    end
  end
  self.run_keys = keys
end

function Conversation:rebuild()
  self.blocks = transcript.blocks(self.messages, self.session.cwd())
  keep_run_keys(self)
  for _, entry in pairs(self.texts) do entry.prepared = nil end
  self.answered = nil
  for i = #self.messages, 1, -1 do
    if self.messages[i].role == "assistant" then self.answered = transcript.time(self.messages[i].timestamp); break end
  end
  self:changed()
end

-- Reads one page of older entries.
function Conversation:load_older()
  if self.loading_older or not self.older then return end
  self.loading_older = true
  core.add_background_thread(function()
    local options = page_options(self)
    options.before = self.older
    local err, result = self:call("agent_transcript", options)
    if not err then
      self:complete_messages(result.messages or EMPTY)
      self:prepare_messages(result.messages or EMPTY)
    end
    self.loading_older = false
    if err or self.closed or not self.older or options.before ~= self.older then return end
    self.older = text_or_nil(result.next_before)
    self:add_messages(result.messages or EMPTY, true)
  end)
end

-- What a subagent does now, from its row.
function Conversation:receive_agent(agent)
  self.agent = agent
  self.model, self.thinking = type(agent.model) == "table" and agent.model or nil, text_or_nil(agent.thinking)
  self.running = {}
  for _, tool in ipairs(type(agent.tools) == "table" and agent.tools or EMPTY) do
    self.running[tool.id or ""] = {since = number(tool.since), name = tool.name}
  end
  self.phase = next(self.running) and "running_tools" or nil
end

---Seconds since Pi's last answer, when that is so long ago that the provider has probably dropped its prompt cache.
function Conversation:cold_for()
  local idle = self.answered and not self.subagent and not self.working and os.time() - self.answered or 0
  return idle >= CACHE_SECONDS and idle or nil
end

-- Pi's model, its thinking level and what it does now. The Machine knows them without a question to Pi.
function Conversation:receive_status(status)
  self.model = type(status.model) == "table" and status.model or nil
  self.thinking = text_or_nil(status.thinking)
  local activity = type(status.activity) == "table" and status.activity or EMPTY
  self.phase, self.phase_since = activity.phase, number(activity.since)
  -- The start of each running tool, by the ID of its call.
  self.running = {}
  for _, tool in ipairs(type(activity.tools) == "table" and activity.tools or EMPTY) do
    self.running[tool.id or ""] = {since = number(tool.started_at), name = tool.name, detail = tool.detail}
  end
  local waiting = status.waiting_for_user == true
  if waiting ~= (self.waiting ~= nil) then self:changed() end
  self.waiting = waiting and (type(activity.prompt) == "table" and text_or_nil(activity.prompt.title) or "") or nil
end

-- The models and the commands of a Pi that the View did not know yet.
function Conversation:load_setup()
  if self.setup or self.subagent or not self.instance then return end
  self.setup = {models = EMPTY}
  local failure, setup = self:call("pi.models", {})
  if not failure then self.setup = setup end
  if not self:load_commands() then self.commands = setup and setup.commands or EMPTY end
end

-- Every command of Pi. An extension can add one at any time.
function Conversation:load_commands()
  local _, overview = self:call("agent_transcript", {instance = self.instance, format = "json", overview = true})
  local commands = overview and overview.commands
  if type(commands) == "table" then self.commands = commands; return true end
end

-- The whole text of an entry that Pi cut, or nil and an error.
function Conversation:read_entry(message)
  local parts, offset = {}, 0
  for _ = 1, MAX_PARTS do
    local err, result = self:call("agent_transcript", {instance = self.instance, format = "json", include_tools = true,
      entry_id = message.id, offset = offset, max_chars = PAGE_CHARS})
    local part = not err and result.messages and result.messages[1]
    if not part then return nil, err end
    parts[#parts + 1] = part.text
    offset = number(part.next_offset)
    if not offset then break end
  end
  return table.concat(parts) .. (offset and "\n…" or ""), nil, offset ~= nil
end

local function complete(self, message)
  local text, _, cut = self:read_entry(message)
  -- An entry that Pi cannot give in full stays as it is, without another try. It cannot replace the whole one.
  if text then message.text, message.capped = text, nil end
  message.incomplete = not text or cut or nil
  message.truncated = nil
end

-- True when the text of `message` is not whole. In a capped one, only the arguments of its tools can miss a part.
local function is_cut(message)
  if message.incomplete then return true end
  return message.truncated and message.role ~= "toolResult"
    and (not message.capped or ((message.text or ""):ulen() or 0) < (number(message.total_chars) or 0)) or false
end

-- Loads the rest of each of `messages` that Pi cut to fit its page, before they show. One that takes too long follows
-- later. A tool call loads its rest when the user opens it.
function Conversation:complete_messages(messages)
  local cut = {}
  for i = #messages, 1, -1 do if is_cut(messages[i]) then cut[#cut + 1] = messages[i] end end
  local at, running, late = 0, math.min(#cut, PARALLEL_ENTRIES), false
  for _ = 1, running do
    core.add_background_thread(function()
      while at < #cut and not self.closed do
        at = at + 1
        complete(self, cut[at])
      end
      running = running - 1
      if late and not self.closed then self:rebuild() end
    end)
  end
  local deadline = system.get_time() + ENTRY_WAIT
  while running > 0 and not self.closed and system.get_time() < deadline do coroutine.yield(0.01) end
  late = running > 0
end

-- Formats the last screen of `messages` in the background, before they show. So they do not show their Markdown source
-- first, and the window does not wait for them.
function Conversation:prepare_messages(messages)
  local _, width = self:column()
  local blocks, waiting, h = transcript.blocks(messages, self.session.cwd()), {}, 0
  for i = #blocks, 1, -1 do
    local block = blocks[i]
    local w = block.kind == "assistant" and width or block.kind == "user" and self:card_w(width)
    if w then
      local view = self:text_for(block.key, block.text)
      local entry = self.texts[block.key]
      entry.prepared = true
      waiting[#waiting + 1] = {key = block.key, entry = entry, w = w}
      h = h + view:measure(w)
      if h > self.size.y then break end
    end
  end
  local deadline = system.get_time() + FORMAT_WAIT
  repeat
    local ready = true
    for _, text in ipairs(waiting) do
      -- Another branch or conversation can have closed it.
      if self.texts[text.key] == text.entry then
        local view = text.entry.view
        view:measure(text.w)
        view:settle_wrap(system.get_time() + FORMAT_SLICE)
        ready = ready and view:is_settled()
      end
    end
    if not ready then coroutine.yield(0.005) end
  until ready or self.closed or system.get_time() >= deadline
end

------------------------------------------------------------------------------------------------------------------
-- What the user does

---Sends the text of `box`: the draft, or a message that the user edited in its place. A command runs instead. A busy Pi
---reads the message after its current step, or after all of its work with `queue`.
function Conversation:send(box, queue)
  if box ~= self.box then return self:send_edited(box) end
  local text = box:get_text():gsub("^%s*\n", ""):gsub("%s+$", "")
  if self.uploads > 0 then return false end
  -- A path such as "/export/data" is no command.
  local name, args = (text .. "\n"):match("^/([%w:._%-]+)%s+(.*)$")
  args = args and args:gsub("%s+$", "")
  if name and self:run_command(name, args) then return true end
  if text == "" or not self.instance then return false end
  self.suggestion = nil
  box:set_text("")
  local sent = self:show_sent(text, box)
  sent.queue = queue and self.working or nil
  local function done(err) self:sent(sent, err, box) end
  if self.subagent then
    self:request("pi.subagent", {instance = self.instance, agent = self.subagent, operation = "send", text = text}, done)
  else
    self:request("chat.send", {recipient = {terminal = self.session.terminal(), instance = self.instance}, text = text,
      queue = queue or nil, literal = true}, done)
  end
  return true
end

-- Shows `text` below the messages until Pi has it. It moves there from `box`.
function Conversation:show_sent(text, box)
  local sent = {text = text, key = net.random_token()}
  self.outbox[#self.outbox + 1] = sent
  self.moves[sent.key], self.seen[sent.key] = {from = box.position.y}, true
  self.stick, self.glide = true, true
  self:changed()
  return sent
end

function Conversation:sent(sent, err, box)
  if not err then sent.accepted, self.hurry = system.get_time(), true; return end
  for i, item in ipairs(self.outbox) do if item == sent then table.remove(self.outbox, i); break end end
  -- The user can have started the next message.
  box:set_text(box:is_blank() and sent.text or sent.text .. "\n\n" .. box:get_text())
  self:set_error(err.message or err.code)
  self:changed()
end

-- True when Send does something in `box`. An answer of Pi must be another text first.
function Conversation:can_send(box)
  if box:is_blank() or self.uploads > 0 or not self.instance or self.read_only then return false end
  if box == self.box then return true end
  local block = box.block
  return block ~= nil and not block.author and not box.buffer.read_only
    and (block.kind == "user" or box:get_text() ~= box.original)
end

-- Goes back to before the message that the user edited, and sends the new text in its place. After a changed answer, Pi
-- goes on from it. The old messages stay on another branch of Pi's session.
function Conversation:send_edited(box)
  if not self:can_send(box) then return false end
  local block, text = box.block, box:get_text():gsub("%s+$", "")
  -- The text stays as Pi gets it, until Pi went back.
  box.buffer.read_only = true
  self:act("pi.rewind", {entry = block.message.id, text = text, part = block.part}, function()
    self:leave_messages(block.message)
    self:stop_editing()
    if block.kind == "user" then self:show_sent(text, box).accepted = system.get_time() end
  end, function() box.buffer.read_only = false end)
  return true
end

---The unsent message, or nil.
function Conversation:get_draft() return text_or_nil(self.box:get_text()) end

---Takes the draft that the Workspace saved. Pi's own draft wins, unless it is empty.
function Conversation:restore_draft(text)
  self.box:set_text(text)
  self.saved_draft = text
end

---Takes the messages that wait for Pi back into the box.
function Conversation:take_queue()
  self:when_synced(function(err)
    err = err or self:call("pi.dequeue", {instance = self.instance})
    if err then return self:set_error(err.message or err.code) end
    for i = #self.outbox, 1, -1 do if self.outbox[i].accepted then table.remove(self.outbox, i) end end
    self:changed()
  end)
end

function Conversation:stop()
  if not self.working or self.stopping or self.read_only then return false end
  self.stopping = true
  if self.subagent then
    self:act("pi.subagent", {agent = self.subagent, operation = "stop"}, nil, function() self.stopping = nil end)
  else
    self:act("agent_interrupt", {request_id = net.random_token()})
  end
  core.redraw = true
  return true
end

---Runs the command `name`. Returns false for a command that goes to Pi as a message, such as a prompt.
function Conversation:run_command(name, args)
  if self.subagent and not (NATIVE_NAMES[name] and NATIVE_NAMES[name].reads) then return false end
  if NATIVE_NAMES[name] then
    self.box:set_text("")
    if name == "model" then self:pick_model(args)
    elseif name == "thinking" then
      if args ~= "" then self:act("pi.configure", {thinking = args}) else self:pick_thinking() end
    elseif name == "undo" then self:undo(tonumber(args) or 1)
    elseif name == "tree" then self:pick_message()
    elseif name == "copy" then self:copy_last()
    elseif name == "copy-all" then self:copy_all()
    elseif name == "compact" then
      self:compact(args ~= "" and args or nil)
    elseif name == "usage" then self:show_usage()
    end
    return true
  end
  -- A Pi extension brings this command. An older one compacts only in Pi's Terminal.
  if name == "compact-with-model" and self:compacts_with_model() then
    self.box:set_text("")
    self:pick_compact_model(args ~= "" and args or nil)
    return true
  end
  for _, command in ipairs(self.commands) do
    if command.name == name and (command.source == "extension" or command.source == "builtin") then
      self.box:set_text("")
      -- Pi types it after its editor is empty too.
      local text = "/" .. name .. (args ~= "" and " " .. args or "")
      self:when_synced(function(err)
        if not err then return self.session.open_terminal(text) end
        if self.box:is_blank() then self.box:set_text(text) end
        self:set_error(err.message or err.code)
      end)
      return true
    end
  end
  return false
end

-- The user's own messages, oldest first.
function Conversation:user_messages()
  local list = {}
  for _, message in ipairs(self.messages) do if message.role == "user" then list[#list + 1] = message end end
  return list
end

-- Takes `message` and everything after it away. Pi sends them until it went back.
function Conversation:leave_messages(message)
  self.rewound = {id = message.id, deadline = system.get_time() + 15}
  for i, item in ipairs(self.messages) do
    if item == message then
      for last = #self.messages, i, -1 do table.remove(self.messages, last) end
      break
    end
  end
  self.partial, self.stick = nil, true
  self:rebuild()
end

-- The text of a message without the notes that stand for its images. The images stay with the message.
local function without_images(text)
  return (text:gsub("%[Image: original[^\n]*%]\n?", ""):gsub("\n*%[image%]", ""))
end

---Goes back to before the user's `message`, and puts its text in the box. Undo brings the old draft back.
function Conversation:rewind(message)
  if not self.instance then return end
  self:act("pi.rewind", {entry = message.id}, function()
    self:leave_messages(message)
    self.box:set_text(without_images(message.text or ""))
  end)
end

function Conversation:compact(instructions) self:act("pi.compact", {instructions = instructions}) end

---Whether an extension of this Pi compacts with a chosen model.
function Conversation:compacts_with_model()
  return self.setup ~= nil and self.setup.compact_with_model == true and #(self.setup.models or EMPTY) > 0
end

function Conversation:pick_compact_model(instructions)
  self:open_picker {kind = "compact_model", title = "Compact with model", rows = self:model_rows(), choose = function(row)
    self:act("pi.compact", {provider = row.model.provider, model = row.model.id, instructions = instructions})
  end}
end

function Conversation:undo(count)
  local list = self:user_messages()
  local message = list[#list - count + 1]
  if message then self:rewind(message) else self:set_error("There is no message to go back to") end
end

function Conversation:copy(text, key)
  system.set_clipboard(text)
  self.copied, self.copied_time = key, system.get_time()
  core.redraw = true
end

function Conversation:copy_last()
  for i = #self.blocks, 1, -1 do
    local block = self.blocks[i]
    if block.kind == "assistant" then return self:copy(block.text, block.key) end
  end
end

---Copies every message and summary of the conversation, without tool calls.
function Conversation:copy_all()
  local instance = self.instance
  core.add_thread(function()
    local parts, after = {}, nil
    repeat
      local options = {instance = instance, format = "json", limit = 100, max_chars = PAGE_CHARS, after = after,
        from_start = not after or nil}
      local err, page = self:call("agent_transcript", options)
      if err then return self:set_error(err.message or err.code) end
      for _, message in ipairs(page.messages or EMPTY) do
        local label = ({user = "USER", assistant = "ASSISTANT", compaction_summary = "COMPACTION SUMMARY",
          branch_summary = "BRANCH SUMMARY"})[message.role]
        if label then
          local text = message.truncated and self:read_entry(message) or message.text
          parts[#parts + 1] = label .. ":\n" .. text:gsub("%s+$", "")
        end
      end
      after = text_or_nil(page.next_after)
    until not after or self.closed
    if #parts > 0 then self:copy(table.concat(parts, "\n\n---\n\n"), "all") end
  end)
end

---Opens or closes the run, step or summary `key`.
function Conversation:toggle(key, step)
  self.open[key] = not self.open[key] or nil
  self.hold = key
  if self.open[key] and step and #step.entries > 0 then
    core.add_thread(function()
      for _, message in ipairs(step.entries) do complete(self, message) end
      if not self.closed then self:rebuild() end
    end)
  end
  self:changed()
end

------------------------------------------------------------------------------------------------------------------
-- Messages as text: the user edits copies of them in their place.

---Puts the caret into the message `key`. `place(box)` returns its line and column; without it, the caret goes to the end.
function Conversation:edit_message(key, place)
  local block
  for _, candidate in ipairs(self.blocks) do if candidate.key == key then block = candidate end end
  if not block then return false end
  self.selection:clear()
  self.copies = self.copies or {}
  local box = self.copies[key]
  if not box then
    local text = without_images(block.text)
    box = self:new_box(text)
    box.block, box.original = block, text
    self.copies[key] = box
    self:changed()
  end
  self:focus(box)
  self:layout(select(2, self:column()))
  for _, item in ipairs(self.items) do if item.text == box then self:place_text(item) end end
  local line, col = math.huge, math.huge
  if place then line, col = place(box) end
  box:set_caret(line, col)
  return true
end

---Starts to edit messages, at the last one that shows.
function Conversation:edit_messages()
  local last, changed
  for _, item in ipairs(self.items) do
    if item.editable and (not last or item.y - self.scroll.y < self:messages_bottom() - self.position.y) then last = item end
    if self.copies and self.copies[item.key] then changed = item end
  end
  last = changed or last
  return last ~= nil and self:edit_message(last.key)
end

---Drops the copies. The caret goes back to the box.
function Conversation:stop_editing()
  local copies = self.copies
  if not copies then return false end
  self.copies = nil
  self:focus(self.box)
  for _, box in pairs(copies) do self:close_box(box) end
  self:changed()
  return true
end

-- Returning to the prompt ends message navigation. Keep unsent changes for F2 or Escape.
local function return_to_prompt(self)
  self:focus(self.box)
  for key, box in pairs(self.copies) do
    if box:get_text() == box.original then
      self.copies[key] = nil
      self:close_box(box)
      self:changed()
    end
  end
  if not next(self.copies) then self.copies = nil end
end

-- Moves the caret out of `box`, to the text before (-1) or after (1) it. Up and Down keep its place on the row.
local function leave(self, box, direction, keep_x)
  local list, at = {}, nil
  for _, item in ipairs(self.items) do
    if item.editable then
      list[#list + 1] = item
      if item.text == box then at = #list end
    end
  end
  at = (at or #list + 1) + direction
  local _, x = box:row_top()
  local function place(target)
    local last = #target.buffer.lines
    if not keep_x then return direction < 0 and last or 1, direction < 0 and math.huge or 1 end
    local y = direction < 0 and target:row_top(last, #target.buffer.lines[last]) or target:row_top(1, 1)
    return target:resolve_screen_position(x, y + target:get_line_height() / 2)
  end
  if list[at] then return self:edit_message(list[at].key, place) end
  if direction < 0 then return false end
  return_to_prompt(self)
  self.box:set_caret(place(self.box))
  self.stick = true
  return true
end

---Takes the caret moves of `box` that go to a list, to another message, or to the scroll position.
function Conversation:on_move(box, name)
  name = name:match("^core:(.+)$")
  if not name then return false end
  local picker = self.picker
  if picker and box == (picker.input or self.box) and (name:find("^move_to_%a+_line$") or name:find("^move_to_%a+_page$")) then
    return picker.list:perform(name)
  elseif name == "select_all" and self.selection.focus then
    self.selection:select_message()
    return true
  elseif name:find("^move_to_%a+_page$") then
    local page = math.max(1, self:messages_bottom() - self.position.y) * 0.9
    self:scroll_by(name:find("previous") and -page or page)
    return true
  elseif box == self.box or not self.copies or box:has_selection() then return false
  elseif name == "move_to_previous_line" then return box:caret_on_first_row() and leave(self, box, -1, true)
  elseif name == "move_to_next_line" then return box:caret_on_last_row() and leave(self, box, 1, true)
  elseif name == "move_to_next_char" then return box:caret_at_end() and leave(self, box, 1)
  elseif name == "move_to_previous_char" then
    local line, col = box:caret()
    return line == 1 and col == 1 and leave(self, box, -1)
  end
  return false
end

------------------------------------------------------------------------------------------------------------------
-- Files go into the text as their paths, at the caret. A pasted image, and a file for a Pi on another Machine, goes to
-- that Machine first.

local function insert_path(box, path)
  local line, col = box:caret()
  local before, after = box.buffer.lines[line]:sub(col - 1, col - 1), box.buffer.lines[line]:sub(col, col)
  box:insert(((before == "" or before:find("%s")) and "" or " ") .. path .. (after == " " and "" or " "))
end

-- `source` is the same file on this PC, if there is one.
function Conversation:upload(box, name, bytes, source)
  self.uploads = self.uploads + 1
  self:request("files.put_temp", {name = name}, function(err, result)
    self.uploads = self.uploads - 1
    if err then return self:set_error(name .. ": " .. tostring(err.message or err.code)) end
    self.files[result.path] = {exists = true, source = source}
    if not box.closed then insert_path(box, result.path) end
  end, bytes)
  core.redraw = true
end

-- Pi's models read PNG, but Windows puts many screenshots on the clipboard as BMP.
local function as_png(data)
  local image = canvas.load_image_data(data)
  local path = USERDIR .. PATHSEP .. ".conversation-paste-" .. system.get_process_id() .. ".png"
  local file = image and image:save_image(path, "png") and io.open(path, "rb")
  local png = file and file:read("*a")
  if file then file:close() end
  os.remove(path)
  return png
end

---Pastes the image of the clipboard into `box`. Returns false without one.
function Conversation:paste_image(box)
  local data, format = require("core.clipboard_image")()
  if not data then return false end
  local extension = format.extension
  if extension == "bmp" then
    local png = as_png(data)
    if png then data, extension = png, "png" end
  end
  self:upload(box, "clipboard-" .. os.date("%Y%m%d-%H%M%S") .. "." .. extension, data)
  return true
end

function Conversation:on_drop(drop)
  local box = self:text_box()
  for _, path in ipairs(drop.files) do
    if self.session.on_this_pc() then
      insert_path(box, path)
    else
      local info = system.get_file_info(path)
      local limit = require("core.machine_client").MAX_FILE
      local file = info and info.type == "file" and info.size <= limit and io.open(path, "rb")
      if file then
        self:upload(box, common.basename(path), file:read("*a"), path)
        file:close()
      else
        self:set_error(common.basename(path) .. ": only files up to 16 MiB can go to Pi")
      end
    end
  end
  if #drop.files == 0 and drop.text ~= "" then box:insert(drop.text) end
  return true
end

------------------------------------------------------------------------------------------------------------------
-- The message box: its popup, and the text that completes it

-- A saved prompt that continues the last words of `box`, as {typed = bytes, text = prompt}. The words must
-- start the prompt, from four letters or its whole first word.
local function prompt_completion(self, box)
  if not box:caret_at_end() then return end
  local lower, start = box.buffer.lines[#box.buffer.lines]:gsub("\n$", ""):lower(), 1
  while start and start <= #lower do
    local typed = lower:sub(start)
    for _, command in ipairs(self.commands) do
      local prompt = text_or_nil(command.text)
      if prompt and #prompt > #typed and #typed >= math.min(4, #prompt:match("^%S+"):gsub("%p+$", ""))
          and prompt:lower():sub(1, #typed) == typed then
        return {typed = #typed, text = prompt}
      end
    end
    local _, space = lower:find("%s+", start)
    start = space and space + 1 or nil
  end
end

-- The box for text: the focused one, unless that filters a list.
function Conversation:text_box()
  return self.picker and self.picker.input and self.picker.back or self.focused
end

---The text that Tab adds: Pi's predicted next prompt in an empty box, or the rest of a saved prompt.
function Conversation:ghost()
  if self.picker then return nil end
  local box = self.focused
  if box:is_blank() then return box == self.box and box:get_text() == "" and self.suggestion or nil end
  local match = prompt_completion(self, box)
  return match and match.text:sub(match.typed + 1) or nil, match
end

function Conversation:accept_ghost()
  local ghost, match = self:ghost()
  if not ghost then return false end
  -- The saved prompt also gives its own capitals.
  self.focused:insert(match and match.text or ghost, match and match.typed)
  return true
end

-- Follows each change of a box.
function Conversation:box_changed(box)
  self.error = nil
  if self.selection.focus then self.selection:clear() end
  core.redraw = true
  local picker = self.picker
  if picker and box == picker.input then return self:filter_picker() end
  if box ~= self.box then return end
  self.draft_due = system.get_time() + DRAFT_PAUSE
  local query = box:get_text():match("^/([%w:._%-]*)$")
  if not query then self.command_dismissed = nil end
  if picker and picker.kind == "command" then
    if query then self:filter_picker() else self.picker = nil end
  elseif query and not picker and not self.command_dismissed then
    self:pick_command()
  end
end

local function command_rows(self)
  local rows, names = {}, {}
  local function add(command)
    if names[command.name] then return end
    names[command.name] = true
    rows[#rows + 1] = {text = command.name, info = text_or_nil(command.description) or text_or_nil(command.text), command = command}
  end
  for _, command in ipairs(NATIVE) do if command.reads or not self.subagent then add(command) end end
  -- Prompts and skills first: Pi runs them here.
  for _, here in ipairs {true, false} do
    for _, command in ipairs(self.commands) do
      if (command.source ~= "extension" and command.source ~= "builtin") == here then add(command) end
    end
  end
  return rows
end

function Conversation:pick_command()
  local picker = {kind = "command", rows = command_rows(self), choose = function(row, complete_only)
    local command = row.command
    if text_or_nil(command.text) then
      self.box:set_text(command.text)
    elseif complete_only or command.source ~= "native" and command.source ~= "extension" and command.source ~= "builtin" then
      self.box:set_text("/" .. command.name .. " ")
    else
      self:run_command(command.name, "")
    end
  end}
  self:open_picker(picker)
  if not self.instance or self.subagent then return end
  core.add_thread(function()
    if self:load_commands() and self.picker == picker then
      picker.rows, picker.query = command_rows(self), nil
      self:filter_picker()
    end
  end)
end

---Shows a list above the message box. Its rows have `text` and `info`. The commands filter with the message box, and
---each other list with a box of its own.
function Conversation:open_picker(picker)
  if self.picker then self:close_picker() end
  self.popover = nil
  picker.list = List {row_height = math.floor(ui.metrics().control_sm_h), max_rows = 9, click_activates = true,
    empty = picker.empty or "No matches", draw_row = function(row, x, y, w, h, state) self:draw_picker_row(picker, row, x, y, w, h, state) end,
    on_activate = function(row) self:choose(row) end}
  if picker.kind ~= "command" then
    picker.back = self.focused
    picker.input = self:new_box(picker.start or "")
    picker.input:set_caret(math.huge, math.huge)
  end
  self.picker = picker
  if picker.input then self:focus(picker.input) end
  self:filter_picker()
  for i, row in ipairs(picker.list.rows) do if row.current then picker.list:select(i) end end
end

function Conversation:filter_picker()
  local picker = self.picker
  local query = picker.input and picker.input:get_text() or self.box:get_text():gsub("^/", "")
  if picker.query == query then return end
  picker.query = query
  local rows = picker.rows
  if query ~= "" then
    rows = {}
    local lower = query:lower()
    -- A name that starts with the query goes before one that only contains its letters.
    for _, row in ipairs(picker.rows) do if row.text:lower():sub(1, #lower) == lower then rows[#rows + 1] = row end end
    for _, row in ipairs(common.fuzzy_match(picker.rows, query)) do
      if row.text:lower():sub(1, #lower) ~= lower then rows[#rows + 1] = row end
    end
    if picker.kind == "command" and #rows == 0 then self.picker = nil; return end
  end
  picker.list.h = math.min(#rows, picker.list.max_rows) * picker.list.row_height
  picker.list:set_rows(rows)
  core.redraw = true
end

function Conversation:close_picker()
  local picker = self.picker
  self.picker = nil
  if not picker then return end
  if picker.kind == "command" then self.command_dismissed = true end
  if picker.input then
    self:focus(picker.back.closed and self.box or picker.back)
    self:close_box(picker.input)
  end
  core.redraw = true
end

function Conversation:choose(row, complete_only)
  local picker = self.picker
  if not picker or not row then return end
  self:close_picker()
  self.command_dismissed = nil
  picker.choose(row, complete_only)
end

function Conversation:model_rows()
  local rows, current = {}, self.model or EMPTY
  for _, model in ipairs(self.setup and self.setup.models or EMPTY) do
    rows[#rows + 1] = {text = model.name, info = model.provider, model = model,
      current = model.id == current.id and model.provider == current.provider}
  end
  return rows
end

function Conversation:pick_model(query)
  local rows = self:model_rows()
  if #rows == 0 then return self:set_error("Pi has no models to choose from here") end
  self:open_picker {kind = "model", title = "Model", rows = rows, start = query, choose = function(row)
    self:act("pi.configure", {provider = row.model.provider, model = row.model.id}, function() self.model = row.model end)
  end}
end

---Puts the ID of a model with its thinking level at the caret, for a task that names one.
function Conversation:insert_model()
  local rows, box = {}, self:text_box()
  for _, model in ipairs(self.setup and self.setup.models or EMPTY) do
    local id = model.provider .. "/" .. model.id
    rows[#rows + 1] = {text = id, info = text_or_nil(model.level) or model.name,
      insert = id .. (text_or_nil(model.level) and " (" .. model.level .. " reasoning) " or " ")}
  end
  if #rows == 0 then return self:set_error("Pi has no models to choose from here") end
  self:open_picker {kind = "insert", title = "Insert a model", rows = rows, choose = function(row) box:insert(row.insert) end}
end

function Conversation:pick_thinking()
  local rows, current = {}, self.model or EMPTY
  for _, model in ipairs(self.setup and self.setup.models or EMPTY) do
    if model.id == current.id and model.provider == current.provider then
      for _, level in ipairs(model.levels or EMPTY) do rows[#rows + 1] = {text = level, current = level == self.thinking} end
    end
  end
  if #rows == 0 then return self:set_error("This model has no thinking levels") end
  self:open_picker {kind = "thinking", title = "Thinking level", rows = rows, choose = function(row)
    self:act("pi.configure", {thinking = row.text}, function() self.thinking = row.text end)
  end}
end

function Conversation:pick_message()
  local rows, list = {}, self:user_messages()
  for i = #list, 1, -1 do
    local text = (list[i].text or ""):gsub("%s+", " ")
    rows[#rows + 1] = {text = text, message = list[i]}
  end
  if #rows == 0 then return self:set_error("There is no message to go back to") end
  self:open_picker {kind = "message", title = "Go back to before…", rows = rows,
    choose = function(row) self:rewind(row.message) end}
end

---Shows the changed files. The chosen one opens in the Local Changes Diff.
function Conversation:pick_change()
  local git, rows = self.git, {}
  if not git then return end
  for _, file in ipairs(git.list or EMPTY) do
    rows[#rows + 1] = {text = file.path, added = file.added, removed = file.removed, state = file.kind, path = file.path}
  end
  local folder = self.session.cwd()
  self:open_picker {kind = "git", title = git.branch, empty = "No changed files", rows = rows, choose = function(row)
    -- Pi can work in a repository inside the Project, or in a worktree next to it.
    require("plugins.git.backend").repo_for_path_async(folder, function(repo)
      if not repo then return end
      require("plugins.git_view").open_local_changes({path = repo.root}, common.normalize_path(repo.root .. PATHSEP .. row.path))
    end)
  end}
end

---Shows the context, the session's tokens and the account's limits, or hides them.
function Conversation:show_usage()
  if self.picker then self:close_picker() end
  self.popover = not self.popover and {amount = 0, amount_time = system.get_time()} or nil
  core.redraw = true
end

------------------------------------------------------------------------------------------------------------------
-- Git: the branch and the changed files of Pi's folder

function Conversation:update_git()
  local now = system.get_time()
  if self.git_job or now < (self.git_next or 0) then return end
  if self.git and not self.git_due and now < self.git_checked + 15 then return end
  self.git_job, self.git_due, self.git_next, self.git_checked = true, false, now + 3, now
  local backend = require "plugins.git.backend"
  local folder = self.session.cwd()
  if not folder or not backend.is_enabled() then self.git_job = nil; return end
  local git = {}
  backend.run_git(folder, {"status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"}, {low_priority = true}, function(result)
    if self.closed then return end
    if not result then self.git, self.git_job = nil, nil; return end
    git.branch = result.stdout:match("# branch%.head ([^%z]+)")
    if git.branch == "(detached)" then git.branch = (result.stdout:match("# branch%.oid (%x+)") or ""):sub(1, 8) end
    git.list = backend.parse_status_v2_z(result.stdout)
    git.files = #git.list
    backend.run_git(folder, {"diff", "--numstat", "--no-renames", "-z", "HEAD", "--"}, {low_priority = true}, function(stats)
      self.git_job = nil
      git.added, git.removed = 0, 0
      local by_path = {}
      for _, file in ipairs(git.list) do by_path[file.path] = file end
      for added, removed, path in (stats and stats.stdout or ""):gmatch("(%d+)\t(%d+)\t([^%z]*)") do
        added, removed = tonumber(added), tonumber(removed)
        git.added, git.removed = git.added + added, git.removed + removed
        local file = by_path[path:gsub("\\", "/")]
        if file then file.added, file.removed = added, removed end
      end
      self.git = git
      core.redraw = true
    end)
  end)
end

------------------------------------------------------------------------------------------------------------------
-- Layout

local function row_h() return ui.metrics().control_xs_h + ui.metrics().text_gap end
local function button_size() return ui.metrics().control_xs_h end
local function footer_h() return ui.role_font("meta"):get_height() + 2 * ui.metrics().gap + 2 * ui.metrics().text_gap end
Conversation.sizes = {row = row_h, button = button_size, footer = footer_h}

-- Only a whole message can take the place of the old one.
local function editable(self, block) return not self.subagent and not is_cut(block.message) end

-- The room for the send button at the right of a message. A sent message keeps it, so its text does not wrap anew.
local function trail_w() return button_size() + ui.metrics().gap end

function Conversation:column()
  local w = math.max(1, math.min(self.size.x - 2 * ui.metrics().row_pad_x, math.floor(MAX_WIDTH * SCALE)))
  return self.position.x + math.floor((self.size.x - w) / 2), w
end

-- The width of the text in a message card.
function Conversation:card_w(width)
  local pad = ui.metrics().pad_x
  return math.max(1, width - pad - math.max(pad, trail_w()))
end

function Conversation:text_for(key, text)
  local entry = self.texts[key]
  if not entry then
    entry = {view = MessageText(text, function() self:changed() end)}
    self:show_paths(entry.view)
    self.texts[key] = entry
  else
    entry.view:set_text(text)
  end
  entry.used = true
  return entry.view
end

-- How far the fold `key` is open, from 0 to 1. It moves toward `on`.
function Conversation:fold(key, on)
  local state = self.folds[key]
  if not state then
    if not on then return 0 end
    state = {amount = 0, amount_time = system.get_time()}
    self.folds[key] = state
  end
  local target = on and 1 or 0
  local amount = ui.approach(state, "amount", target, FOLD_RATE)
  if amount ~= target then self.folding = true
  else
    if self.hold == key then self.hold_ends = true end
    if not on then self.folds[key] = nil end
  end
  return amount
end

-- Places the blocks below each other. Each item has `y` from the top of the conversation and `h`. An item in a fold that
-- opens or closes also has `clip`: the lowest place that it can draw to.
function Conversation:layout(width)
  local m = ui.metrics()
  local size = ui.font():get_size()
  local key = self.laid_out
  -- While older messages can still load, a short conversation stands at the end, so that they do not move it.
  local room = self.older and self.size.y - self:composer_h() or 0
  if key and key.width == width and key.size == size and key.room == room and not self.folding then return end
  self.laid_out, self.folding = {width = width, size = size, room = room}, false
  local items, y, line, folded = {}, m.section_gap, row_h(), false
  for _, entry in pairs(self.texts) do entry.used = false end
  local used = {}
  local function add(item, h, gap)
    item.y, item.h, item.id = y, h, item.kind .. ":" .. (item.key or item.block and item.block.key or "")
    items[#items + 1] = item
    y = y + h + (gap or 0)
    if item.key and not self.seen[item.key] then
      self.seen[item.key] = true
      if not self.quiet and not folded and config.transitions then self.births[item.key] = {amount = 0, amount_time = system.get_time()} end
    end
    return item
  end
  local function add_text(item, text_key, text, x, w, pad, gap)
    item.key, item.x, item.w, item.pad = text_key, x, math.max(1, w), pad
    item.text = self.copies and self.copies[text_key] or self:text_for(text_key, text)
    used[text_key] = true
    return add(item, item.text:measure(item.w) + 2 * pad, gap)
  end
  -- Runs `body`, which adds items, and shows the part of them that the fold `fold_key` leaves open.
  local function add_fold(fold_key, on, body)
    local amount = self:fold(fold_key, on)
    if amount == 0 then return end
    local first, top, outer = #items + 1, y, folded
    folded = true
    body()
    folded = outer
    if amount == 1 then return end
    y = top + math.floor((y - top) * amount)
    for i = first, #items do items[i].clip = math.min(items[i].clip or math.huge, y) end
  end
  local function add_card(item, text_key, text)
    local head = item.author and ui.role_font("strong"):get_height() + m.text_gap or 0
    add_text(item, text_key, text, m.pad_x, self:card_w(width), m.gap, 0)
    item.head, item.h, y = head, item.h + head, y + head + m.section_gap
  end
  local function add_step(step, indent, live)
    local item = add({kind = "step", key = step.key, step = step, x = indent}, line)
    if live then
      local lines = transcript.call_lines(step, CALL_LINES)
      if #lines > 1 then
        item.summary = table.remove(lines, 1)
        add({kind = "call", key = step.key .. ":lines", lines = lines, x = indent + line}, #lines * ui.role_font("description"):get_height(), m.text_gap)
      end
    end
    add_fold(step.key, self.open[step.key], function()
      local detail = transcript.detail(step)
      if detail == "" then return end
      local x = indent + line
      add_text({kind = "detail", copy = detail}, step.key .. ":detail", detail, x, width - x - m.gap, m.text_gap, m.gap)
    end)
  end
  for index, block in ipairs(self.blocks) do
    if block.kind == "user" then
      add_card({kind = "user", block = block, author = block.author, editable = editable(self, block)}, block.key, block.text)
    elseif block.kind == "assistant" then
      add_text({kind = "assistant", block = block, editable = editable(self, block)}, block.key, block.text, 0, width, 0, m.section_gap)
    elseif block.kind == "line" then
      add({kind = "line", key = block.key, block = block}, ui.role_font("meta"):get_height(), m.section_gap)
    elseif block.kind == "summary" then
      add({kind = "summary", key = block.key, block = block, x = 0}, line)
      add_fold(block.key, self.open[block.key], function()
        add_text({kind = "detail", copy = block.text}, block.key .. ":text", block.text, line, width - line - m.gap, m.text_gap, 0)
      end)
      y = y + m.section_gap
    elseif block.kind == "agents" then
      local rows = self:agent_rows(block.agents)
      if #rows > 0 then add({kind = "agents", key = block.key, rows = rows}, #rows * line + 2 * m.text_gap, m.section_gap) end
    elseif #block.steps == 1 then
      add_step(block.steps[1], 0, self.working and index == #self.blocks)
      y = y + m.section_gap
    else
      -- The calls that Pi made last show one by one while they run, as in its Terminal. Then they join the others.
      local steps = block.steps
      local live, first = self.working and index == #self.blocks and not self.partial, #steps + 1
      while first > 1 and steps[#steps].batch and steps[first - 1].batch == steps[#steps].batch do first = first - 1 end
      local before = live and first - 1 or #steps
      if before > 0 then
        add({kind = "run", key = block.key, block = block, x = 0, count = before}, line)
        add_fold(block.key, self.open[block.key], function()
          for i = 1, before do add_step(steps[i], line) end
        end)
      end
      if live or not self.open[block.key] then
        add_fold(block.key .. ":live", live, function()
          for i = first, #steps do add_step(steps[i], 0, true) end
        end)
      end
      y = y + m.section_gap
    end
  end
  if self.partial then
    add_text({kind = "assistant"}, "partial", self.partial, 0, width, 0, m.section_gap)
  end
  for _, sent in ipairs(self.outbox) do add_card({kind = "user", sent = sent}, sent.key, sent.text) end
  if self.waiting then add({kind = "waiting"}, m.control_h + 2 * m.gap, m.section_gap) end
  self.quiet = false
  for text_key, entry in pairs(self.texts) do
    if not entry.used and not entry.prepared and not used[text_key] then
      self.selection:forget(entry.view)
      entry.view:on_close()
      self.texts[text_key] = nil
    end
  end
  if y < room then
    for _, item in ipairs(items) do
      item.y = item.y + room - y
      if item.clip then item.clip = item.clip + room - y end
    end
    y = room
  end
  self.items, self.content_h = items, y
  -- Pi can leave the message that the user edits, for another branch.
  for text_key, box in pairs(self.copies or EMPTY) do
    if not used[text_key] then
      self.copies[text_key] = nil
      if self.focused == box then self:focus(self.box) end
      self:close_box(box)
    end
  end
end

---Places the text of `item` where it shows now, and returns it.
function Conversation:place_text(item)
  item.text:place(self:column() + item.x, self.position.y - self.scroll.y + item.y + item.pad + (item.head or 0), item.w)
  return item.text
end

-- The height below the messages: the live subagents, Pi's status line, the message box and the footer.
function Conversation:composer_h() return self.live_h + self.box_h + footer_h() + ui.metrics().gap + row_h() end

function Conversation:messages_bottom() return self.position.y + self.size.y - self:composer_h() end
function Conversation:get_scrollable_size() return self.content_h + self:composer_h() end
function Conversation:max_scroll() return math.max(0, self:get_scrollable_size() - self.size.y) end
function Conversation:at_end() return self.scroll.to.y >= self:max_scroll() - 1 end

function Conversation:scroll_by(amount)
  self.scroll.to.y = common.clamp(self.scroll.to.y + amount, 0, self:max_scroll())
  self.stick = false
  core.redraw = true
end

-- Keeps the caret of a message that the user edits in view.
local function follow_caret(self)
  local box = self.focused
  if not box.block then self.caret = nil; return end
  local line, col = box:caret()
  local key = line .. ":" .. col .. ":" .. box.buffer.text_revision
  if self.caret == key and self.caret_box == box then return end
  self.caret, self.caret_box = key, box
  for _, item in ipairs(self.items) do if item.text == box then self:place_text(item) end end
  local h = box:get_line_height()
  -- The place after the scroll that is under way.
  local y = box:row_top() + self.scroll.y - self.scroll.to.y
  local top, bottom = self.position.y, self:messages_bottom()
  local pad = box:get_visible_scroll_context_lines(bottom - top)
  -- A click must not move the text under the pointer.
  if box.mouse_selecting then pad = math.min(pad, 1) end
  self:scroll_by(common.clamp(0, y + (1 + pad) * h - bottom, y - pad * h - top))
end

-- What the user reads stays in place when something above it changes its height, such as an older page. `items` are
-- those of the last layout. The first one that shows can be gone, so the next ones also count.
local function keep_place(self, items)
  if items == self.items then return end
  local places
  for _, item in ipairs(items) do
    if item.y + item.h > self.scroll.y then
      if not places then
        places = {}
        for _, now in ipairs(self.items) do places[now.id] = now.y end
      end
      if places[item.id] then
        local moved = places[item.id] - item.y
        if moved ~= 0 then
          -- A scroll that is under way goes on from the new place.
          self.scroll.y, self.scroll.to.y, self.scroll.move_data_y = self.scroll.y + moved, self.scroll.to.y + moved, nil
        end
        return
      end
    end
  end
end

-- Shows the end. Only what is new and live moves the messages smoothly, by at most one screen.
local function keep_end(self)
  self.scroll.to.y = self:max_scroll()
  local first = self.glide and self.scroll.to.y - self.size.y or self.scroll.to.y
  if self.scroll.y < first or not self.glide then self.scroll.y, self.scroll.move_data_y = first, nil end
end

-- Lays the messages out for `width`, and scrolls to what must show.
local function place_messages(self, width)
  local items = self.items
  self:layout(width)
  if self.stick then keep_end(self) else keep_place(self, items) end
end

-- Formats the messages that show, or that the scroll goes to, up to `deadline`. Returns true when that changed a height.
local function settle_messages(self, deadline)
  if core.live_resize_active() then return false end
  local first = math.min(self.scroll.y, self.scroll.to.y)
  local last = math.max(self.scroll.y, self.scroll.to.y) + self.size.y
  for _, item in ipairs(self.items) do
    if item.text and item.y + item.h > first and item.y < last and system.get_time() < deadline then item.text:settle(deadline) end
  end
  return self.laid_out == nil
end

function Conversation:update()
  local m = ui.metrics()
  -- The View follows new messages while it shows its end. A click that opens something keeps the place.
  self.stick = not self.hold and not self.selection.drag and (self.stick or self.scroll.to.y >= self.last_max - 1)
  local x, width = self:column()
  local box = self.box
  local rows = math.max(1, math.min(MAX_ROWS, math.floor(self.size.y * 0.4 / box:get_line_height())))
  box:place(x + m.pad_x, box.position.y, width - m.pad_x - math.max(m.pad_x, trail_w()), rows * box:get_line_height())
  self.box_h = self.read_only and 0 or box.text_h + 2 * m.gap
  self.box_x, self.box_y, self.box_w = x, self.position.y + self.size.y - footer_h() - self.box_h, width
  box:place(x + m.pad_x, self.box_y + m.gap, width - m.pad_x - math.max(m.pad_x, trail_w()), rows * box:get_line_height())
  box:update()
  self.selection:scroll()
  -- A format can change the heights, and so bring other messages into view.
  local deadline = system.get_time() + SETTLE_SECONDS
  place_messages(self, width)
  while settle_messages(self, deadline) do place_messages(self, width) end
  if self.hold_ends then self.hold, self.hold_ends = nil, nil end
  local top = self.position.y - self.scroll.y
  for _, item in ipairs(self.items) do
    if item.text and top + item.y + item.h > self.position.y and top + item.y < self.position.y + self.size.y then
      item.text:update()
    end
  end
  self.last_max = self:max_scroll()
  self.stick = false
  follow_caret(self)
  Conversation.super.update(self)
  if self.scroll.y == self.scroll.to.y then self.glide = false end
  self.selection:follow()
  if self.picker and self.picker.input then self.picker.input:update() end
  -- Older messages load when the user scrolls near the top, and while the messages do not fill the View.
  if self.loaded and self.older and self.scroll.y < self.size.y and (self.last_max == 0 or not self:at_end()) then self:load_older() end
  if self.session.shown() then self:update_git() end
end

------------------------------------------------------------------------------------------------------------------
-- Input. Drawing records a zone for each thing that takes a click. The newest zone under the pointer wins.

function Conversation:zone(id, x, y, w, h, action, item)
  local zones = self.zones
  zones.count = zones.count + 1
  local zone = zones[zones.count] or {}
  zones[zones.count] = zone
  zone.id, zone.x, zone.y, zone.w, zone.h, zone.action, zone.item = id, x, y, w, h, action, item
  return self.hovered_zone == id
end

local function contains(rect, x, y) return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h end

function Conversation:zone_at(x, y)
  for i = self.zones.count or 0, 1, -1 do
    if contains(self.zones[i], x, y) then return self.zones[i] end
  end
end

function Conversation:over_box(x, y)
  return x >= self.box_x and x < self.box_x + self.box_w and y >= self.box_y and y < self.box_y + self.box_h
end

function Conversation:item_at(x, y)
  -- The messages end where the message box starts.
  if y >= self:messages_bottom() then return end
  local left, width = self:column()
  if x < left or x >= left + width then return end
  local offset = y - self.position.y + self.scroll.y
  for _, item in ipairs(self.items) do
    if offset >= item.y and offset < math.min(item.y + item.h, item.clip or math.huge) then return item end
  end
end

function Conversation:text_at(x, y)
  local item = self:item_at(x, y)
  return item and item.text and item.text:contains(x, y) and item.text or nil, item
end

function Conversation:over_popup(x, y)
  local popup = self.picker or self.popover
  return popup and popup.box and contains(popup.box, x, y) and popup or nil
end

-- Lets the box under the pointer handle the button. When it does not, the bindings for text handle it: they set the
-- caret, add another one, or select a word, in the active View.
local function press_box(self, box, button, x, y, clicks)
  self:focus(box)
  self.selection:clear()
  self.pressed_box = box
  return box:on_mouse_pressed(button, x, y, clicks) == true
end

function Conversation:on_mouse_pressed(button, x, y, clicks)
  clicks = clicks or 1
  -- The path's preview goes, so it does not show below the image or the menu that a click opens.
  self.hovered_path = nil
  local popup = self:over_popup(x, y)
  if popup and popup.input and popup.input:contains(x, y) then return press_box(self, popup.input, button, x, y, clicks) end
  if not popup and button == "left" then
    -- The footer parts that open a popup also close it.
    local zone = self:zone_at(x, y)
    if self.picker and not (self.picker.kind == "command" and self:over_box(x, y)) then
      local kind = self.picker.kind
      self:close_picker()
      if zone and zone.id == kind then return true end
    end
    if self.popover and not (zone and zone.id == "usage") then self.popover = nil end
  end
  if popup and popup.list and contains(popup.list, x, y) then
    if button == "left" then popup.list:on_mouse_pressed(x, y, clicks) end
    return true
  end
  if not popup and Conversation.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local zone = self:zone_at(x, y)
  if zone and button == "left" then
    self.pressed_zone = zone.id
    core.redraw = true
    return true
  end
  if popup then return true end
  if self:over_box(x, y) then
    if self.copies then return_to_prompt(self) end
    return press_box(self, self.box, button, x, y, clicks)
  end
  if button ~= "left" then return true end
  local text, item = self:text_at(x, y)
  if self.copies and text and item.editable and (self.focused ~= self.box or self.copies[item.key]) then
    if text ~= self.copies[item.key] then
      self:edit_message(item.key, function(box) return box:resolve_screen_position(x, y) end)
    end
    return press_box(self, self.copies[item.key], button, x, y, clicks)
  end
  self.selection:press(button, x, y, clicks)
  return true
end

-- The path of the link under the pointer, for its preview.
local function hovered_path(text)
  local hit = text and text.hovered_render_fragment
  local link = hit and hit.link
  return link and link.kind == "path" and link.path or nil
end

function Conversation:on_mouse_moved(x, y, dx, dy)
  self.pointer_x, self.pointer_y = x, y
  if self.selection.drag then
    self.selection:move(x, y, dx, dy)
    self.cursor = "ibeam"
    return true
  elseif self.pressed_box then
    self.pressed_box:on_mouse_moved(x, y, dx, dy)
    self.cursor = "ibeam"
    return true
  end
  local popup = self:over_popup(x, y)
  local list = self.picker and self.picker.list
  if list then
    list.hovered = popup ~= nil and contains(list, x, y)
    if list.hovered then
      self.cursor, self.hovered_zone = "hand", nil
      list:on_mouse_moved(x, y)
      return true
    end
  end
  if not popup and Conversation.super.on_mouse_moved(self, x, y, dx, dy) then return true end
  local zone = self:zone_at(x, y)
  local text, item
  if popup then text = popup.input and popup.input:contains(x, y) and popup.input or nil
  elseif self:over_box(x, y) then text = self.box
  else text, item = self:text_at(x, y) end
  if zone then text, item = nil, zone.item or item end
  if text ~= self.hovered_text then
    if self.hovered_text then self.hovered_text:on_mouse_left() end
    self.hovered_text = text
  end
  -- The text shows its own pointer looks, such as a link's hand.
  if text then text:on_mouse_moved(x, y, dx, dy) end
  local id, path = zone and zone.id, hovered_path(text)
  if id ~= self.hovered_zone or item ~= self.hovered_item or path ~= self.hovered_path then core.redraw = true end
  if path ~= self.hovered_path then self.hovered_path_time = system.get_time() end
  self.hovered_zone, self.hovered_item, self.hovered_path = id, item, path
  self.cursor = zone and zone.action and "hand" or text and text.cursor or "arrow"
end

function Conversation:on_mouse_left()
  Conversation.super.on_mouse_left(self)
  if self.hovered_text then self.hovered_text:on_mouse_left() end
  if self.picker then self.picker.list.hovered = false end
  self.hovered_zone, self.hovered_item, self.hovered_text, self.hovered_path = nil, nil, nil, nil
  core.redraw = true
end

function Conversation:on_mouse_released(button, x, y)
  Conversation.super.on_mouse_released(self, button, x, y)
  if self.selection.drag then
    if self.selection:release(button, x, y) then self.stick = true end
  end
  if self.pressed_box then
    if not self.pressed_box.closed then self.pressed_box:on_mouse_released(button, x, y) end
    self.pressed_box = nil
  end
  local pressed, zone = self.pressed_zone, self:zone_at(x, y)
  self.pressed_zone = nil
  if pressed and zone and zone.id == pressed then
    core.redraw = true
    if zone.action then zone.action() end
  end
  return true
end

function Conversation:on_mouse_wheel(y)
  local mx, my = core.root_panel.mouse.x, core.root_panel.mouse.y
  local popup = self:over_popup(mx, my)
  if popup then
    if popup.list then popup.list:on_mouse_wheel(y) end
  elseif not (self:over_box(mx, my) and self.box:scroll_lines(y)) then
    self:scroll_by(-y * config.mouse_wheel_scroll)
  end
  return true
end

-- Typed text goes to the focused box. A test or a scene can send it here.
function Conversation:on_text_input(text)
  self.focused:insert(text)
  return true
end

---True when Enter chooses from a list or sends in `box`. In an answer of Pi it types a new line.
function Conversation:enter_applies(box)
  return self.picker ~= nil or not box.block or box.block.kind == "user"
end

function Conversation:submit(box)
  local picker = self.picker
  if picker then
    local row = picker.list:selected_row()
    if row then self:choose(row) end
  else self:send(box) end
end

---What Tab does: it completes the command, or takes the text that shows after the caret.
function Conversation:complete()
  local picker = self.picker
  if picker then self:choose(picker.list:selected_row(), picker.kind == "command") else self:accept_ghost() end
end

---What Escape does in `box`, as a function, or nil when nothing is left. It leaves the innermost thing first, and stops
---Pi last.
function Conversation:escape_action(box)
  if self.picker then return function() self:close_picker() end
  elseif self.popover then return function() self.popover = nil end
  -- One caret is left first, as in each Editor.
  elseif box:has_selection() then return nil
  elseif self.selection.focus or self.selection:selected_text() then return function() self.selection:clear() end
  elseif self.copies then return function() self:stop_editing() end
  elseif self.suggestion and box:get_text() == "" then
    return function() self.dismissed_suggestion, self.suggestion = self.suggestion, nil end
  elseif self.owner then return function() self.owner:close_agent() end
  elseif self.aside then return function() self:close_agent() end
  elseif self.working and not self.stopping then return function() self:stop() end end
end

---Copies the messages that the user selected or clicked. Returns false without them.
function Conversation:copy_selection()
  local text = self.selection:copy_text()
  if not text then return false end
  system.set_clipboard(text)
  return true
end

require("plugins.pi_conversation.drawing")(Conversation)
require("plugins.pi_conversation.aside")(Conversation)

return Conversation
