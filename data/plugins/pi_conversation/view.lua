-- The Conversation: Anvil's own view of a Pi session, with its messages, a message box and Pi's status. Pi keeps
-- running in its Terminal. The View reads and answers it through the Machine server, as the Companion does.
-- See docs/development/conversation.md.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.lsp.json"
local keymap = require "core.keymap"
local MessageText = require "core.markdown.message_text"
local net = require "net"
local style = require "core.style"
local ui = require "core.ui"
local Kbd = require "core.ui.kbd"
local List = require "core.ui.list"
local surface = require "core.ui.surface"
local TextArea = require "core.ui.text_area"
local View = require "core.view"
local transcript = require "plugins.pi_conversation.transcript"

local Conversation = View:extend()
Conversation.context = "workspace"

function Conversation:__tostring() return "Conversation" end

local EMPTY = {}
-- A page of entries, and the size of its text. Pi answers with at most 256 KiB.
local PAGE, PAGE_CHARS, TOOL_CHARS = 40, 32000, 400
-- A long session drops its oldest entries from memory while the end shows. They load again on a scroll up.
local MAX_ENTRIES, KEEP_ENTRIES = 600, 300
-- One entry loads in at most this many parts of PAGE_CHARS.
local MAX_PARTS = 16
-- Seconds between two reads: while Pi works, and while it is idle.
local WORKING_PAUSE, IDLE_PAUSE = 0.2, 1
-- The conversation and the message box are at most this wide, at scale 1, so that lines stay easy to read.
local MAX_WIDTH = 820
local COPIED_SECONDS = 1.5

local ICONS = {
  copy = "\u{F018F}", edit = "\u{F0CB6}", closed = "\u{F0142}", open = "\u{F0140}", stop = "\u{F04DB}",
  branch = "\u{F062C}", folder = "\u{F0256}", image = "\u{F0976}", agent = "\u{F06A9}", summary = "\u{F084C}",
  steps = "\u{F0572}", tool = "\u{F0BE0}",
}
local TOOL_ICONS = {
  bash = ui.icons.console, read = "\u{F09EE}", edit = "\u{F0CB6}", write = "\u{F0CB6}", apply_patch = "\u{F0CB6}",
  grep = ui.icons.search, find = ui.icons.search, ls = ui.icons.folder, fetch_url = ui.icons.web,
}
local function tool_icon(name)
  return TOOL_ICONS[name] or name:find("^bash") and ui.icons.console or name:find("search") and ui.icons.search
    or name:find("agent") and ICONS.agent or ICONS.tool
end

-- Commands that the Conversation runs itself. Pi runs its prompts and skills, and Pi's Terminal the rest.
local NATIVE = {
  {name = "model", description = "Choose the model"},
  {name = "thinking", description = "Choose the thinking level"},
  {name = "undo", description = "Go back to before your last message, and edit it"},
  {name = "tree", description = "Go back to one of your messages"},
  {name = "copy", description = "Copy Pi's last message"},
  {name = "copy-all", description = "Copy the whole conversation"},
  {name = "compact", description = "Compact the context"},
}
local NATIVE_NAMES = {}
for _, item in ipairs(NATIVE) do item.source = "native"; NATIVE_NAMES[item.name] = item end

local PHASES = {thinking = "Thinking", writing = "Writing", preparing_tool = "Preparing a tool call",
  compacting = "Compacting the context", waiting_model = "Waiting for the model"}

local function number(value) return type(value) == "number" and value or nil end
local function text_or_nil(value) return type(value) == "string" and value ~= "" and value or nil end

---`session` connects the View to one Pi:
---  terminal()        its Terminal Session ID, or nil before it has one
---  project()         the Project of that Terminal, as its Machine names it
---  client()          a Machine Client, or nil and an error
---  cwd()             Pi's folder
---  shown()           whether the user can see the View now
---  open_terminal(text)  shows Pi's Terminal, and types `text` there when given
function Conversation:new(session)
  Conversation.super.new(self)
  self.session = session
  self.scrollable = true
  self.field = TextArea {placeholder = "Message Pi", max_lines = 12}
  self.attachments, self.commands = {}, {}
  self.open, self.texts, self.fades, self.zones = {}, {}, {}, {}
  self.kbd = Kbd {keys = "tab"}
  self.stick, self.last_max, self.content_h = true, 0, 0
  self:reset()
  -- An unfocused window runs only background threads, and a visible conversation must still follow Pi.
  core.add_background_thread(function() self:follow() end)
end

function Conversation:get_name() return "Conversation" end
function Conversation:supports_text_input() return true end

function Conversation:on_close()
  self.closed = true
  for _, entry in pairs(self.texts) do entry.view:on_close() end
  self.texts = {}
end

-- Forgets the messages, for another conversation or another branch of this one.
function Conversation:reset()
  self.messages, self.blocks, self.items, self.outbox = {}, {}, {}, {}
  self.older, self.loaded, self.partial = nil, false, nil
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

-- Sends a request from a thread, and waits for its answer.
function Conversation:call(method, params)
  local done, err, result
  self:request(method, params, function(e, r) done, err, result = true, e, r end)
  local deadline = system.get_time() + 20
  while not done and not self.closed and system.get_time() < deadline do coroutine.yield(0.02) end
  if not done then return {code = "timeout", message = "Pi did not answer"} end
  return err, result
end

-- Changes this conversation: `on_done()` runs when Pi accepted it. A refusal shows at the message box.
function Conversation:act(method, params, on_done)
  params.instance = self.instance
  self:request(method, params, function(err)
    if err then
      local message = err.message or err.code
      if message == "Unknown Pi control operation" then message = "Reload Pi to use this here" end
      return self.field:set_error(message)
    end
    self.hurry = true
    if on_done then on_done() end
  end)
end

local function page_options(self)
  return {instance = self.instance, format = "json", include_tools = true, limit = PAGE, max_chars = PAGE_CHARS,
    tool_chars = TOOL_CHARS}
end

function Conversation:follow()
  while not self.closed do
    local shown = self.session.shown()
    if shown then
      local again = self:refresh()
      if again then goto continue end
    end
    do
      local pause = not shown and 0.25 or self.working and WORKING_PAUSE or IDLE_PAUSE
      local deadline = system.get_time() + pause
      while not self.closed and not self.hurry and system.get_time() < deadline do coroutine.yield(0.05) end
      self.hurry = false
      -- The dots of the working line move four times each second. A smooth animation would draw each frame for hours.
      if shown and self.working then core.redraw = true end
    end
    ::continue::
  end
end

-- Reads what is new. Returns true when Pi has more.
function Conversation:refresh()
  local options = page_options(self)
  options.include_partial = true
  local last = self.messages[#self.messages]
  options.after = last and last.id
  local err, result = self:call("agent_transcript", options)
  if self.closed then return end
  if err then
    local message = tostring(err.message or err.code)
    if err.code == "replaced" then
      -- Pi started another conversation in this Terminal.
      self:reset()
      self.instance, self.setup, self.pi_context, self.rewound = nil, nil, nil, nil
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
  local more = self:receive(result)
  self:read_status()
  self:complete_messages()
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
    if failure and self.pi_context and failure.time ~= self.compaction_failure then self.field:set_error(failure.text) end
    self.compaction_failure = failure and failure.time
    self.pi_context = context
  end
  self.suggestion = not self.working and text_or_nil(result.prompt_suggestion) or nil
  if self.suggestion == self.dismissed_suggestion then self.suggestion = nil
  elseif self.suggestion then self.dismissed_suggestion = nil end
  local partial = type(result.partial_message) == "table" and text_or_nil(result.partial_message.text) or nil
  if partial ~= self.partial then
    self.partial = partial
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
  return text_or_nil(result.next_after) ~= nil
end

local function comparable(text)
  return (text:gsub("%[Image: original[^\n]*%]", ""):gsub("%[image%]", ""):gsub("%s+", ""))
end

function Conversation:add_messages(entries, before)
  local known = {}
  for _, message in ipairs(self.messages) do known[message.id] = true end
  local added = {}
  for _, message in ipairs(entries) do
    if not known[message.id] then added[#added + 1] = message end
  end
  if #added == 0 then return end
  if before then
    for i = #added, 1, -1 do table.insert(self.messages, 1, added[i]) end
  else
    for _, message in ipairs(added) do
      self.messages[#self.messages + 1] = message
      if message.role == "user" then
        for i, sent in ipairs(self.outbox) do
          -- Pi turns the path of an image into the image, and keeps the path of another file.
          local wanted = comparable(sent.shown)
          if comparable(message.text or ""):sub(1, #wanted) == wanted then table.remove(self.outbox, i); break end
        end
      elseif message.role == "toolResult" then
        self.git_due = true
      end
    end
    -- The live text goes on as the entry that it became.
    for _, message in ipairs(added) do
      local live = self.texts.partial
      if live and message.role == "assistant" and (message.text or ""):find("%S") then
        self.texts[message.id .. ":0"], self.texts.partial = live, nil
        self.partial = nil
      end
    end
    if self.stick and #self.messages > MAX_ENTRIES then
      local kept = {}
      for i = #self.messages - KEEP_ENTRIES + 1, #self.messages do kept[#kept + 1] = self.messages[i] end
      self.messages, self.older = kept, kept[1].id
    end
  end
  self:rebuild()
end

function Conversation:rebuild()
  self.blocks = transcript.blocks(self.messages, self.session.cwd())
  self:changed()
end

-- Reads one page of older entries when the top comes into view.
function Conversation:load_older()
  if self.loading_older or not self.older then return end
  self.loading_older = true
  local options = page_options(self)
  options.before = self.older
  self:request("agent_transcript", options, function(err, result)
    self.loading_older = false
    if err or not self.older or options.before ~= self.older then return end
    self.older = text_or_nil(result.next_before)
    self:add_messages(result.messages or EMPTY, true)
  end)
end

-- Pi's model, its thinking level and what it does now. The Machine knows them without a question to Pi.
function Conversation:read_status()
  local err, status = self:call("agent_read", {instance = self.instance})
  if err or self.closed then return end
  self.model = type(status.model) == "table" and status.model or nil
  self.thinking = text_or_nil(status.thinking)
  local activity = type(status.activity) == "table" and status.activity or EMPTY
  self.phase, self.phase_since = activity.phase, number(activity.since)
  self.tool = type(activity.tools) == "table" and activity.tools[#activity.tools] or nil
  local waiting = status.waiting_for_user == true
  if waiting ~= (self.waiting ~= nil) then self:changed() end
  self.waiting = waiting and (type(activity.prompt) == "table" and text_or_nil(activity.prompt.title) or "") or nil
  if not self.setup and self.instance then
    self.setup = {models = EMPTY}
    local failure, setup = self:call("pi.models", {})
    if not failure then self.setup = setup end
    local _, overview = self:call("agent_transcript", {instance = self.instance, format = "json", overview = true})
    self.commands = overview and type(overview.commands) == "table" and overview.commands or setup and setup.commands or EMPTY
  end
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
  return table.concat(parts) .. (offset and "\n…" or "")
end

local function complete(self, message)
  local text = self:read_entry(message)
  -- An entry that Pi cannot give in full stays as it is, without another try.
  if text then message.text, message.capped = text, nil end
  message.truncated = nil
end

-- Loads the rest of each message that Pi cut to fit its page. A tool call loads its rest when the user opens it.
function Conversation:complete_messages()
  local changed = false
  for i = #self.messages, 1, -1 do
    local message = self.messages[i]
    local cut = message.truncated and message.role ~= "toolResult"
      and (not message.capped or ((message.text or ""):ulen() or 0) < (number(message.total_chars) or 0))
    if cut and not self.closed then complete(self, message); changed = true end
  end
  if changed then self:rebuild() end
end

------------------------------------------------------------------------------------------------------------------
-- What the user does

---Sends `text` with the attached files. A command runs instead.
function Conversation:send()
  local draft = self.field:get_text()
  local text = draft:gsub("^%s*\n", ""):gsub("%s+$", "")
  if self:uploading() then return false end
  if #self.attachments == 0 then
    local name, args = text:match("^/([%w:._%-]+)%s*(.*)$")
    if name and self:run_command(name, args) then return true end
  end
  local lines = {text:find("%S") and text or nil}
  for _, file in ipairs(self.attachments) do lines[#lines + 1] = file.path end
  if #lines == 0 or not self.instance then return false end
  local message, files = table.concat(lines, "\n\n"), self.attachments
  local sent = {text = message, shown = text, files = #files, key = net.random_token()}
  self.outbox[#self.outbox + 1] = sent
  self.attachments, self.suggestion = {}, nil
  self:set_draft("")
  self.stick = true
  self:changed()
  self:request("chat.send", {recipient = {terminal = self.session.terminal(), instance = self.instance}, text = message},
    function(err)
      if not err then sent.accepted, self.hurry = system.get_time(), true; return end
      for i, item in ipairs(self.outbox) do if item == sent then table.remove(self.outbox, i); break end end
      if self.field:get_text() == "" and #self.attachments == 0 then
        self:set_draft(draft)
        self.attachments = files
      end
      self.field:set_error(err.message or err.code)
      self:changed()
    end)
  return true
end

---The unsent message, or nil. A list that filters with the box keeps the message aside.
function Conversation:get_draft()
  local picker = self.picker
  return text_or_nil(picker and picker.draft or self.field:get_text())
end

function Conversation:set_draft(text)
  self.field:set_text(text)
  self:field_changed()
end

function Conversation:stop()
  if not self.working or self.stopping then return false end
  self.stopping = true
  self:act("agent_interrupt", {request_id = net.random_token()})
  core.redraw = true
  return true
end

---Runs the command `name`. Returns false for a command that goes to Pi as a message, such as a prompt.
function Conversation:run_command(name, args)
  if NATIVE_NAMES[name] then
    self:set_draft("")
    if name == "model" then self:pick_model(args)
    elseif name == "thinking" then
      if args ~= "" then self:act("pi.configure", {thinking = args}) else self:pick_thinking() end
    elseif name == "undo" then self:undo(tonumber(args) or 1)
    elseif name == "tree" then self:pick_message()
    elseif name == "copy" then self:copy_last()
    elseif name == "copy-all" then self:copy_all()
    elseif name == "compact" then
      self:act("pi.compact", {instructions = args ~= "" and args or nil})
    end
    return true
  end
  for _, command in ipairs(self.commands) do
    if command.name == name and (command.source == "extension" or command.source == "builtin") then
      self:set_draft("")
      self.session.open_terminal("/" .. name .. (args ~= "" and " " .. args or ""))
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

---Goes back to before the user's `message`, and puts its text in the message box.
function Conversation:rewind(message)
  if not self.instance then return end
  self:act("pi.rewind", {entry = message.id}, function()
    self.rewound = {id = message.id, deadline = system.get_time() + 15}
    for i, item in ipairs(self.messages) do
      if item == message then
        for last = #self.messages, i, -1 do table.remove(self.messages, last) end
        break
      end
    end
    -- The user can take the old draft back with Undo.
    self.field:perform("select_all")
    self.field:on_text((message.text or ""):gsub("%[Image: original[^\n]*%]\n?", ""):gsub("\n*%[image%]", ""))
    self:field_changed()
    self.partial, self.stick = nil, true
    self:rebuild()
  end)
end

function Conversation:undo(count)
  local list = self:user_messages()
  local message = list[#list - count + 1]
  if message then self:rewind(message) else self.field:set_error("There is no message to go back to") end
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
      if err then return self.field:set_error(err.message or err.code) end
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
  self.hold = true
  if self.open[key] and step and #step.entries > 0 then
    core.add_thread(function()
      for _, message in ipairs(step.entries) do complete(self, message) end
      if not self.closed then self:rebuild() end
    end)
  end
  self:changed()
end

------------------------------------------------------------------------------------------------------------------
-- Attached files: a pasted image or a dropped file goes to Pi's Machine, and its path goes with the message.

function Conversation:uploading()
  for _, file in ipairs(self.attachments) do if not file.path then return true end end
  return false
end

function Conversation:attach(name, bytes)
  local file = {name = name}
  self.attachments[#self.attachments + 1] = file
  self:request("files.put_temp", {name = name}, function(err, result)
    if not err then file.path = result.path; return end
    for i, item in ipairs(self.attachments) do if item == file then table.remove(self.attachments, i); break end end
    self.field:set_error(name .. ": " .. tostring(err.message or err.code))
  end, bytes)
  core.redraw = true
end

---Attaches the image of the clipboard. Returns false without one.
function Conversation:paste_image()
  local data, format = require("core.clipboard_image")()
  if not data then return false end
  self:attach("clipboard-" .. os.date("%Y%m%d-%H%M%S") .. "." .. format.extension, data)
  return true
end

function Conversation:on_drop(drop)
  for _, path in ipairs(drop.files) do
    local info = system.get_file_info(path)
    local limit = require("core.machine_client").MAX_FILE
    local file = info and info.type == "file" and info.size <= limit and io.open(path, "rb")
    if file then
      self:attach(common.basename(path), file:read("*a"))
      file:close()
    else
      self.field:set_error(common.basename(path) .. ": only files up to 16 MiB can go to Pi")
    end
  end
  if #drop.files == 0 and drop.text ~= "" then self:type(drop.text) end
  return true
end

------------------------------------------------------------------------------------------------------------------
-- The message box: its popup, and the text that completes it

-- A saved prompt that continues the last words of the draft, as {typed = bytes, text = prompt}. The words must
-- start the prompt, from four letters or its whole first word.
local function prompt_completion(self)
  local input = self.field.input
  local text = input.text
  if input.caret ~= #text or input.anchor ~= input.caret or text == "" then return end
  local line = text:match("[^\n]*$")
  local lower, start = line:lower(), 1
  while start do
    local typed = lower:sub(start)
    for _, command in ipairs(self.commands) do
      local prompt = text_or_nil(command.text)
      if prompt and #prompt > #typed and #typed >= math.min(4, #prompt:match("^%S+"):gsub("%p+$", ""))
          and prompt:lower():sub(1, #typed) == typed then
        return {typed = #typed, text = prompt}
      end
    end
    local _, space = lower:find("%s+", start)
    start = space and space < #lower and space + 1 or nil
  end
end

---The text that Tab adds to the draft: Pi's predicted next prompt in an empty box, or the rest of a saved prompt.
function Conversation:ghost()
  if self.picker then return nil end
  if self.field:get_text() == "" then return #self.attachments == 0 and self.suggestion or nil end
  local match = self.completion
  return match and match.text:sub(match.typed + 1) or nil
end

function Conversation:accept_ghost()
  local ghost = self:ghost()
  if not ghost then return false end
  local match = self.field:get_text() ~= "" and self.completion
  if match then
    -- The saved prompt also gives its own capitals.
    local input = self.field.input
    input:set_caret(#input.text - match.typed, true)
    ghost = match.text
  end
  self:type(ghost)
  return true
end

function Conversation:type(text)
  self:focus_text(nil)
  self.field:on_text(text)
  self:field_changed()
end

-- Follows each change of the draft.
function Conversation:field_changed()
  local text = self.field:get_text()
  self.completion = prompt_completion(self)
  local picker = self.picker
  if picker and picker.kind ~= "command" then return self:filter_picker() end
  local query = text:match("^/([%w:._%-]*)$")
  if not query then self.command_dismissed = nil end
  if not query or self.command_dismissed then self.picker = nil; return end
  if not picker then
    local rows, names = {}, {}
    local function add(command)
      if names[command.name] then return end
      names[command.name] = true
      rows[#rows + 1] = {text = command.name, info = text_or_nil(command.description) or text_or_nil(command.text), command = command}
    end
    for _, command in ipairs(NATIVE) do add(command) end
    -- Prompts and skills first: Pi runs them here.
    for _, here in ipairs {true, false} do
      for _, command in ipairs(self.commands) do
        if (command.source ~= "extension" and command.source ~= "builtin") == here then add(command) end
      end
    end
    self:open_picker {kind = "command", rows = rows, choose = function(row, complete_only)
      local command = row.command
      if text_or_nil(command.text) then
        self:set_draft(command.text)
      elseif complete_only or command.source ~= "native" and command.source ~= "extension" and command.source ~= "builtin" then
        self:set_draft("/" .. command.name .. " ")
      else
        self:run_command(command.name, "")
      end
    end}
  end
  self:filter_picker()
end

---Shows a list above the message box. Its rows have `text` and `info`. The box filters them.
function Conversation:open_picker(picker)
  picker.list = List {row_height = math.floor(ui.metrics().control_sm_h), max_rows = 9, click_activates = true,
    empty = "No matches", draw_row = function(row, x, y, w, h, state) self:draw_picker_row(picker, row, x, y, w, h, state) end,
    on_activate = function(row) self:choose(row) end}
  self.picker = picker
  if picker.kind ~= "command" then
    picker.draft, picker.placeholder = self.field:get_text(), self.field.placeholder
    self.field:set_text(picker.query or "")
    self.field.placeholder = picker.title
    self:focus_text(nil)
    self:filter_picker()
    for i, row in ipairs(picker.list.rows) do if row.current then picker.list:select(i) end end
  end
  core.redraw = true
end

function Conversation:filter_picker()
  local picker = self.picker
  local query = self.field:get_text():gsub("^/", "")
  if picker.query_shown == query then return end
  picker.query_shown = query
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
  if picker.kind == "command" then
    self.command_dismissed = true
  else
    self.field.placeholder = picker.placeholder
    self.field:set_text(picker.draft)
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

function Conversation:pick_model(query)
  local rows, current = {}, self.model or EMPTY
  for _, model in ipairs(self.setup and self.setup.models or EMPTY) do
    rows[#rows + 1] = {text = model.name, info = model.provider, model = model,
      current = model.id == current.id and model.provider == current.provider}
  end
  if #rows == 0 then return self.field:set_error("Pi has no models to choose from here") end
  self:open_picker {kind = "model", title = "Model", rows = rows, query = query, choose = function(row)
    self:act("pi.configure", {provider = row.model.provider, model = row.model.id}, function() self.model = row.model end)
  end}
end

function Conversation:pick_thinking()
  local rows, current = {}, self.model or EMPTY
  for _, model in ipairs(self.setup and self.setup.models or EMPTY) do
    if model.id == current.id and model.provider == current.provider then
      for _, level in ipairs(model.levels or EMPTY) do rows[#rows + 1] = {text = level, current = level == self.thinking} end
    end
  end
  if #rows == 0 then return self.field:set_error("This model has no thinking levels") end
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
  if #rows == 0 then return self.field:set_error("There is no message to go back to") end
  self:open_picker {kind = "message", title = "Go back to before…", rows = rows,
    choose = function(row) self:rewind(row.message) end}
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
  backend.run_git(folder, {"status", "--porcelain=v2", "--branch", "-z"}, {low_priority = true}, function(result)
    if self.closed then return end
    if not result then self.git, self.git_job = nil, nil; return end
    git.branch = result.stdout:match("# branch%.head ([^%z]+)")
    if git.branch == "(detached)" then git.branch = (result.stdout:match("# branch%.oid (%x+)") or ""):sub(1, 8) end
    git.files = #backend.parse_status_v2_z(result.stdout)
    backend.run_git(folder, {"diff", "--numstat", "--no-renames", "-z", "HEAD", "--"}, {low_priority = true}, function(stats)
      self.git_job = nil
      git.added, git.removed = 0, 0
      for added, removed in (stats and stats.stdout or ""):gmatch("(%d+)\t(%d+)\t") do
        git.added, git.removed = git.added + tonumber(added), git.removed + tonumber(removed)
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
local function send_inset() return math.floor((ui.metrics().field_h - button_size()) / 2) end
local function footer_h() return ui.role_font("meta"):get_height() + 2 * ui.metrics().gap + 2 * ui.metrics().text_gap end

function Conversation:column()
  local w = math.max(1, math.min(self.size.x - 2 * ui.metrics().row_pad_x, math.floor(MAX_WIDTH * SCALE)))
  return self.position.x + math.floor((self.size.x - w) / 2), w
end

function Conversation:text_for(key, text)
  local entry = self.texts[key]
  if not entry then
    entry = {view = MessageText(text, function() self:changed() end)}
    self.texts[key] = entry
  else
    entry.view:set_text(text)
  end
  entry.used = true
  return entry.view
end

-- Places the blocks below each other. Each item has `y` from the top of the conversation and `h`.
function Conversation:layout(width)
  local m = ui.metrics()
  local size = ui.font():get_size()
  local key = self.laid_out
  if key and key.width == width and key.size == size then return end
  self.laid_out = {width = width, size = size}
  local items, y, line = {}, m.section_gap, row_h()
  for _, entry in pairs(self.texts) do entry.used = false end
  local function add(item, h, gap)
    item.y, item.h, item.id = y, h, item.kind .. ":" .. (item.key or item.block and item.block.key or "")
    items[#items + 1] = item
    y = y + h + (gap or 0)
    return item
  end
  local function add_text(item, text_key, text, x, w, pad, gap)
    item.key, item.text, item.x, item.w, item.pad = text_key, self:text_for(text_key, text), x, w, pad
    return add(item, item.text:measure(math.max(1, w)) + 2 * pad, gap)
  end
  -- Each message keeps room on its right for its buttons.
  local buttons = 2 * button_size() + m.gap
  local function add_card(item, text_key, text)
    local head = item.author and ui.role_font("strong"):get_height() + m.text_gap or 0
    add_text(item, text_key, text, m.pad_x, width - 2 * m.pad_x - buttons, m.gap, 0)
    item.head, item.h, y = head, item.h + head, y + head + m.section_gap
  end
  local function add_step(step, indent)
    local opened = self.open[step.key]
    add({kind = "step", key = step.key, step = step, x = indent}, line)
    if opened then
      local detail = transcript.detail(step)
      if detail ~= "" then
        local x = indent + line
        add_text({kind = "detail"}, step.key .. ":detail", detail, x, width - x - m.gap, m.text_gap, m.gap)
      end
    end
  end
  for index, block in ipairs(self.blocks) do
    if block.kind == "user" then
      add_card({kind = "user", block = block, author = block.author}, block.key, block.text)
    elseif block.kind == "assistant" then
      add_text({kind = "assistant", block = block}, block.key, block.text, 0, width - button_size() - m.gap, 0, m.section_gap)
    elseif block.kind == "line" then
      add({kind = "line", block = block}, ui.role_font("meta"):get_height(), m.section_gap)
    elseif block.kind == "summary" then
      add({kind = "summary", key = block.key, block = block, x = 0}, line)
      if self.open[block.key] then
        add_text({kind = "detail"}, block.key .. ":text", block.text, line, width - line - m.gap, m.text_gap, 0)
      end
      y = y + m.section_gap
    elseif #block.steps == 1 then
      add_step(block.steps[1], 0)
      y = y + m.section_gap
    else
      -- The run that Pi works on now also says its newest step.
      add({kind = "run", key = block.key, block = block, x = 0, live = self.working and index == #self.blocks}, line)
      if self.open[block.key] then
        for _, step in ipairs(block.steps) do add_step(step, line) end
      end
      y = y + m.section_gap
    end
  end
  if self.partial then
    add_text({kind = "assistant"}, "partial", self.partial, 0, width - button_size() - m.gap, 0, m.section_gap)
  end
  for _, sent in ipairs(self.outbox) do
    local text = sent.shown
    if sent.files > 0 then
      text = text .. (text == "" and "" or "\n\n") .. sent.files .. (sent.files == 1 and " file" or " files")
    end
    add_card({kind = "user", sent = sent}, sent.key, text)
  end
  if self.waiting then add({kind = "waiting"}, m.control_h + 2 * m.gap, m.section_gap) end
  for text_key, entry in pairs(self.texts) do
    if not entry.used then entry.view:on_close(); self.texts[text_key] = nil end
  end
  if self.text_focus and not self:owns_text(self.text_focus) then self.text_focus = nil end
  self.items, self.content_h = items, y
end

function Conversation:owns_text(text)
  for _, entry in pairs(self.texts) do if entry.view == text then return true end end
  return false
end

-- The height below the messages: Pi's status line, the attached files, the message box and the footer.
function Conversation:composer_h()
  local m = ui.metrics()
  local files = #self.attachments > 0 and m.control_xs_h + m.gap or 0
  return self.field.h + files + footer_h() + m.gap + row_h()
end

function Conversation:get_scrollable_size() return self.content_h + self:composer_h() end
function Conversation:max_scroll() return math.max(0, self:get_scrollable_size() - self.size.y) end

function Conversation:update()
  -- The View follows new messages while it shows its end. A click that opens something keeps the place.
  self.stick = not self.hold and (self.stick or self.scroll.to.y >= self.last_max - 1)
  self.hold = false
  local x, width = self:column()
  self.field.trail = button_size() + send_inset() + ui.metrics().text_gap
  local box_h = self.field:height_for(width)
  self.field:set_rect(x, self.position.y + self.size.y - footer_h() - box_h, width, box_h)
  -- What the user reads stays in place when something above it changes its height, such as an older page.
  local anchor
  if not self.stick then
    for _, item in ipairs(self.items) do
      if item.y + item.h > self.scroll.y then anchor = item; break end
    end
  end
  self:layout(width)
  if anchor then
    for _, item in ipairs(self.items) do
      if item.id == anchor.id then
        local moved = item.y - anchor.y
        self.scroll.y, self.scroll.to.y = self.scroll.y + moved, self.scroll.to.y + moved
        break
      end
    end
  end
  local top = self.position.y - self.scroll.y
  for _, item in ipairs(self.items) do
    if item.text and top + item.y + item.h > self.position.y and top + item.y < self.position.y + self.size.y then
      item.text:update()
    end
  end
  self.last_max = self:max_scroll()
  if self.stick then self.scroll.to.y = self.last_max end
  self.stick = false
  Conversation.super.update(self)
  if self.loaded and self.older and self.scroll.y < self.size.y then self:load_older() end
  if self.session.shown() then self:update_git() end
end

------------------------------------------------------------------------------------------------------------------
-- Input. Drawing records a zone for each thing that takes a click. The newest zone under the pointer wins.

function Conversation:zone(id, x, y, w, h, action)
  local zones = self.zones
  zones.count = zones.count + 1
  local zone = zones[zones.count] or {}
  zones[zones.count] = zone
  zone.id, zone.x, zone.y, zone.w, zone.h, zone.action = id, x, y, w, h, action
  return self.hovered_zone == id
end

local function contains(zone, x, y) return x >= zone.x and x < zone.x + zone.w and y >= zone.y and y < zone.y + zone.h end

function Conversation:zone_at(x, y)
  for i = self.zones.count or 0, 1, -1 do
    if contains(self.zones[i], x, y) then return self.zones[i] end
  end
end

-- The messages end where the message box starts.
function Conversation:in_messages(y) return y < self.position.y + self.size.y - self:composer_h() end

function Conversation:item_at(x, y)
  if not self:in_messages(y) then return end
  local left, width = self:column()
  if x < left or x >= left + width then return end
  local offset = y - self.position.y + self.scroll.y
  for _, item in ipairs(self.items) do
    if offset >= item.y and offset < item.y + item.h then return item end
  end
end

function Conversation:text_at(x, y)
  local item = self:item_at(x, y)
  return item and item.text and item.text:contains(x, y) and item.text or nil, item
end

---Gives Copy and Select All to a message's text, or to the message box when `text` is nil.
function Conversation:focus_text(text)
  if self.text_focus and self.text_focus ~= text then self.text_focus:clear_selection() end
  self.text_focus = text
  core.redraw = true
end

function Conversation:over_picker(x, y)
  local box = self.picker and self.picker.box
  return box and contains(box, x, y)
end

function Conversation:on_mouse_pressed(button, x, y, clicks)
  if self:over_picker(x, y) then
    if button == "left" then self.picker.list:on_mouse_pressed(x, y, clicks or 1) end
    return true
  end
  if Conversation.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  if button ~= "left" then return true end
  local zone = self:zone_at(x, y)
  if self.picker and not self.field:contains(x, y) then self:close_picker() end
  if zone then
    self.pressed_zone = zone.id
    core.redraw = true
    return true
  end
  if self.field:contains(x, y) then
    self:focus_text(nil)
    return self.field:on_mouse_pressed(x, y, clicks or 1)
  end
  local text = self:text_at(x, y)
  self:focus_text(text)
  if text then
    self.pressed_text = text
    text:press(button, x, y, clicks or 1)
  end
  return true
end

function Conversation:on_mouse_moved(x, y, dx, dy)
  if self:over_picker(x, y) then
    self.picker.list.hovered, self.cursor, self.hovered_zone = true, "hand", nil
    self.picker.list:on_mouse_moved(x, y)
    return true
  elseif self.picker then
    self.picker.list.hovered = false
  end
  if Conversation.super.on_mouse_moved(self, x, y, dx, dy) then return true end
  if self.pressed_text then
    self.pressed_text:on_mouse_moved(x, y, dx, dy)
    self.cursor = "ibeam"
    return true
  end
  if self.field:on_mouse_moved(x, y) then return true end
  local zone = self:zone_at(x, y)
  local text, item
  if not self.field:contains(x, y) then text, item = self:text_at(x, y) end
  if zone then text = nil end
  if text ~= self.hovered_text then
    if self.hovered_text then self.hovered_text:on_mouse_left() end
    self.hovered_text = text
  end
  -- The text shows its own pointer looks, such as a link's hand.
  if text then text:on_mouse_moved(x, y, dx, dy) end
  local id = zone and zone.id
  if id ~= self.hovered_zone or item ~= self.hovered_item then core.redraw = true end
  self.hovered_zone, self.hovered_item = id, item
  self.cursor = zone and "hand" or self.field:contains(x, y) and "ibeam" or text and text.cursor or "arrow"
end

function Conversation:on_mouse_left()
  Conversation.super.on_mouse_left(self)
  if self.hovered_text then self.hovered_text:on_mouse_left() end
  if self.picker then self.picker.list.hovered = false end
  self.hovered_zone, self.hovered_item, self.hovered_text = nil, nil, nil
  core.redraw = true
end

function Conversation:on_mouse_released(button, x, y)
  Conversation.super.on_mouse_released(self, button, x, y)
  self.field:on_mouse_released()
  if self.pressed_text then
    self.pressed_text:on_mouse_released(button, x, y)
    self.pressed_text = nil
  end
  local pressed, zone = self.pressed_zone, self:zone_at(x, y)
  self.pressed_zone = nil
  if pressed and zone and zone.id == pressed then
    core.redraw = true
    zone.action()
  end
  return true
end

function Conversation:on_mouse_wheel(y)
  local mx, my = core.root_panel.mouse.x, core.root_panel.mouse.y
  if self:over_picker(mx, my) then self.picker.list:on_mouse_wheel(y); return true end
  if self.field:contains(mx, my) and self.field:scroll_lines(y) then return true end
  self.stick = false
end

function Conversation:on_text_input(text)
  -- Typing always goes to the message box.
  self:type(text)
  return true
end

---Performs an editor line command, without its "core:" prefix.
function Conversation:perform(name)
  local text = self.text_focus
  if text and name == "copy" then
    system.set_clipboard(text:get_selected_text() or text:get_text())
    return true
  elseif text and name == "select_all" then
    text.buffer:set_selection(1, 1, math.huge, math.huge)
    core.redraw = true
    return true
  end
  local picker = self.picker
  if picker and (name:find("^move_to_%a+_line$") or name:find("^move_to_%a+_page$")) then return picker.list:perform(name) end
  if name == "paste" then
    local clipboard = system.get_clipboard()
    if (not clipboard or clipboard == "") and self:paste_image() then return true end
  end
  self:focus_text(nil)
  if not self.field:perform(name) then return false end
  self:field_changed()
  return true
end

function Conversation:on_key_pressed(key, event)
  if keymap.is_modifier_key(key) then return false end
  local mods, picker = keymap.modkeys, self.picker
  local plain = not (mods.ctrl or mods.alt or mods.shift)
  if key == "return" or key == "keypad enter" then
    if mods.alt or mods.ctrl then return false end
    if mods.shift then self:type("\n")
    elseif picker and picker.list:selected_row() then self:choose(picker.list:selected_row())
    elseif not picker or picker.kind == "command" then self:send() end
    return true
  elseif key == "tab" and plain then
    if picker then self:choose(picker.list:selected_row(), picker.kind == "command") else self:accept_ghost() end
    return true
  elseif key == "right" and plain and self:ghost() and self.field.input.caret == #self.field:get_text() then
    return self:accept_ghost()
  elseif key == "escape" and plain then
    if picker then self:close_picker()
    elseif self.text_focus then self:focus_text(nil)
    elseif self.field:get_text() == "" and self.suggestion then self.dismissed_suggestion, self.suggestion = self.suggestion, nil
    elseif not self:stop() then return false end
    core.redraw = true
    return true
  elseif (key == "pageup" or key == "pagedown") and not picker then
    local page = math.max(1, self.size.y - self:composer_h()) * 0.9
    self.scroll.to.y = self.scroll.to.y + (key == "pageup" and -page or page)
    self.stick = false
    return true
  end
  for _, name in ipairs(keymap.map[keymap.stroke_for_event(key, event)] or EMPTY) do
    local line_command = type(name) == "string" and name:match("^core:(.+)$")
    if line_command and self:perform(line_command) then return true end
  end
  return false
end

------------------------------------------------------------------------------------------------------------------
-- Drawing

-- The hover look of `id`, which fades. Returns its amount from 0 to 1.
function Conversation:fade(id, on)
  local state = self.fades[id]
  if not state then
    if not on then return 0 end
    state = {amount = 0, amount_time = system.get_time()}
    self.fades[id] = state
  end
  local amount = ui.approach(state, "amount", on and 1 or 0, 24)
  if amount == 0 and not on then self.fades[id] = nil end
  return amount
end

local function draw_faded(name, amount, x, y, w, h, radius)
  if amount <= 0 then return end
  local pushed = ui.push_look(x, y, w, h, 1, amount)
  surface.draw(name, x, y, w, h, radius)
  ui.pop_look(pushed)
end

local function draw_icon(glyph, color, x, y, w, h)
  common.draw_text(ui.small_icon_font(), color, glyph, "center", x, y, w, h)
end

local function centered(font, h) return math.floor((h - font:get_height()) / 2) end

function Conversation:draw_icon_button(id, glyph, x, y, action, color)
  local size = button_size()
  local hovered = self:zone(id, x, y, size, size, action)
  draw_faded("ghost_hover", self:fade(id, hovered), x, y, size, size, ui.metrics().small_radius)
  draw_icon(glyph, color or hovered and style.dialog_text_strong or style.dialog_text_muted, x, y, size, size)
end

-- The buttons of the message under the pointer, at its top right.
function Conversation:draw_message_buttons(item, x, y, width)
  local block = item.block
  if not block or self.hovered_item ~= item then return end
  local m, size = ui.metrics(), button_size()
  local bx = x + width - size - (item.kind == "user" and m.gap or 0)
  local copied = self.copied == block.key and system.get_time() - self.copied_time < COPIED_SECONDS
  if copied then core.redraw = true end
  self:draw_icon_button("copy:" .. block.key, copied and ui.icons.check or ICONS.copy, bx, y,
    function() self:copy(block.text, block.key) end, copied and ui.tone_color("success") or nil)
  if item.kind == "user" and not block.author then
    self:draw_icon_button("edit:" .. block.key, ICONS.edit, bx - size - m.text_gap, y, function() self:rewind(block.message) end)
  end
end

-- One line that opens: a run of steps, a step, or a summary.
function Conversation:draw_row(item, x, y, width, glyph, title, summary, trail, tone, trail_tone)
  local m, h = ui.metrics(), item.h
  local left = x + item.x
  local w = x + width - left
  local opened = self.open[item.key]
  local hovered = self:zone(item.key, left, y, w, h, function() self:toggle(item.key, item.step) end)
  draw_faded("ghost_hover", self:fade(item.key, hovered), left, y, w, h, m.small_radius)
  local font, meta = ui.role_font("description"), ui.role_font("meta")
  local color = tone or hovered and style.dialog_text or style.dialog_text_muted
  draw_icon(hovered and (opened and ICONS.open or ICONS.closed) or opened and ICONS.open or glyph, color, left, y, h, h)
  local right = left + w - m.gap
  if trail then
    right = right - meta:get_width(trail)
    renderer.draw_text(meta, trail, right, y + centered(meta, h), trail_tone or style.dialog_text_muted)
    right = right - m.gap
  end
  local tx = left + h + m.text_gap
  tx = renderer.draw_text(font, ui.fit_text(font, title, right - tx), tx, y + centered(font, h), tone or style.dialog_text) + m.gap
  if summary and summary ~= "" and tx < right then
    renderer.draw_text(font, ui.fit_text(font, summary, right - tx), tx, y + centered(font, h), style.dialog_text_muted)
  end
end

function Conversation:draw_item(item, x, top, width)
  local m, y = ui.metrics(), top + item.y
  if item.kind == "user" then
    local pushed = item.sent and ui.push_look(x, y, width, item.h, 1, 0.6)
    surface.draw("group", x, y, width, item.h, m.group_radius)
    if item.author then
      renderer.draw_text(ui.role_font("strong"), item.author, x + item.x, y + item.pad, ui.tone_color("info"))
    end
    item.text:place(x + item.x, y + item.pad + item.head, item.w)
    item.text:draw()
    ui.pop_look(pushed)
    self:draw_message_buttons(item, x, y + m.text_gap, width)
  elseif item.kind == "assistant" then
    item.text:place(x, y, item.w)
    item.text:draw()
    self:draw_message_buttons(item, x, y, width)
  elseif item.kind == "detail" then
    -- A line at the left joins the details to their step.
    renderer.draw_rect(x + item.x - m.gap - m.border, y, m.border, item.h - m.text_gap, ui.tint(style.dialog_text_muted, 0.35))
    item.text:place(x + item.x, y + item.pad, item.w)
    item.text:draw()
  elseif item.kind == "line" then
    local font = ui.role_font("meta")
    common.draw_text(font, item.block.tone and ui.tone_color(item.block.tone) or style.dialog_text_muted,
      ui.fit_text(font, item.block.text, width), "left", x, y, width, item.h)
  elseif item.kind == "summary" then
    self:draw_row(item, x, y, width, ICONS.summary, item.block.title, transcript.summary_preview(item.block.text))
  elseif item.kind == "step" then
    local step = item.step
    self:draw_row(item, x, y, width, tool_icon(step.name), step.name, step.summary,
      step.seconds and step.seconds >= 0.1 and transcript.duration(step.seconds) or nil, step.failed and ui.tone_color("danger") or nil)
  elseif item.kind == "run" then
    local steps = item.block.steps
    local summary, failures = transcript.run_summary(item.block)
    local last = steps[#steps]
    if item.live then summary = last.name .. "  " .. last.summary end
    self:draw_row(item, x, y, width, ICONS.steps, #steps .. " steps", summary, failures > 0 and failures .. " failed" or nil, nil,
      ui.tone_color("danger"))
  elseif item.kind == "waiting" then
    local color = ui.tone_color("warning")
    local hovered = self:zone("waiting", x, y, width, item.h, function() self.session.open_terminal() end)
    renderer.draw_rounded_rect(x, y, width, item.h, m.group_radius, ui.tint(color, hovered and 0.24 or 0.16))
    local font, action = ui.role_font("strong"), "Answer in Terminal"
    local right = x + width - m.pad_x - font:get_width(action)
    renderer.draw_text(font, action, right, y + centered(font, item.h), color)
    renderer.draw_text(font, ui.fit_text(font, self.waiting ~= "" and self.waiting or "Pi has a question", right - x - 2 * m.pad_x),
      x + m.pad_x, y + centered(font, item.h), style.dialog_text_strong)
  end
end

function Conversation:draw_picker_row(picker, row, x, y, w, h, state)
  local m, font, meta = ui.metrics(), ui.font(), ui.role_font("description")
  local left, right = x + m.pad_x, x + w - m.pad_x
  if row.current then
    right = right - button_size()
    draw_icon(ui.icons.check, ui.tone_color("success"), right, y, button_size(), h)
  end
  local name = (picker.kind == "command" and "/" or "") .. row.text
  local end_x = renderer.draw_text(font, ui.fit_text(font, name, right - left), left, y + centered(font, h),
    state.selected and style.dialog_text_strong or style.dialog_text)
  -- Descriptions line up, unless a long name needs the room.
  local info_x = math.max(end_x + m.gap, left + (picker.kind == "message" and 0 or math.floor(w * 0.34)))
  if row.info and info_x < right then
    renderer.draw_text(meta, ui.fit_text(meta, row.info, right - info_x), info_x, y + centered(meta, h), style.dialog_text_muted)
  end
end

function Conversation:draw_picker()
  local picker = self.picker
  if not picker then return end
  local m, field, list = ui.metrics(), self.field, picker.list
  local bottom = field.y - m.gap - (#self.attachments > 0 and m.control_xs_h + m.gap or 0)
  local _, h = list:measure()
  h = math.min(h, math.max(list.row_height, bottom - self.position.y - 4 * m.gap))
  local pad = m.text_gap
  local box = picker.box or {}
  picker.box = box
  box.x, box.w, box.h = field.x, field.w, h + 2 * pad
  box.y = bottom - box.h
  surface.draw("popover", box.x, box.y, box.w, box.h, m.group_radius)
  list:set_rect(box.x + pad, box.y + pad, box.w - 2 * pad, h)
  list:draw(true)
end

function Conversation:draw_files(x, y)
  local m, h, font = ui.metrics(), ui.metrics().control_xs_h, ui.role_font("meta")
  for index, file in ipairs(self.attachments) do
    local w = math.ceil(font:get_width(file.name)) + 2 * h
    local pushed = ui.push_look(x, y, w, h, 1, file.path and 1 or 0.6)
    surface.draw("raised", x, y, w, h, m.small_radius)
    draw_icon(ICONS.image, style.dialog_text_muted, x, y, h, h)
    renderer.draw_text(font, file.name, x + h, y + centered(font, h), style.dialog_text)
    ui.pop_look(pushed)
    self:draw_icon_button("file:" .. index, ui.icons.close, x + w - h, y, function() table.remove(self.attachments, index) end)
    x = x + w + m.gap
  end
end

-- What Pi does now, just above the message box.
function Conversation:draw_status_line(x, y, width)
  local font, label, color = ui.role_font("description"), nil, style.dialog_text_muted
  if self.field.error then
    label, color = self.field.error, style.dialog_danger
  elseif self.failure and self.loaded then
    label, color = self.failure, ui.tone_color("warning")
  elseif self.copied == "all" and system.get_time() - self.copied_time < 2 then
    label, color = "Copied the conversation", ui.tone_color("success")
    core.redraw = true
  elseif self.stopping then
    label = "Stopping"
  elseif self.working and not self.waiting then
    local tool = self.phase == "running_tools" and self.tool
    label = tool and "Running " .. tostring(tool.name):gsub("^mcp__.-__", "") or PHASES[self.phase] or "Working"
    label = label .. ("."):rep(config.transitions and math.floor(system.get_time() * 4) % 4 or 3)
    local seconds = self.phase_since and os.time() - self.phase_since / 1000
    if seconds and seconds >= 10 then
      local time = transcript.duration(seconds)
      renderer.draw_text(font, time, x + width - font:get_width(time), y, style.dialog_text_muted)
    end
  end
  if label then renderer.draw_text(font, ui.fit_text(font, label, width * 0.85), x, y, color) end
end

function Conversation:draw_ghost()
  local ghost, field = self:ghost(), self.field
  if not ghost then return end
  local m, font = ui.metrics(), ui.font()
  local lines = field:lines()
  local line = lines[#lines]
  local pad_y = math.floor((m.field_h - font:get_height()) / 2)
  local x = field.x + m.pad_x + font:get_width(field:get_text():sub(line[1] + 1, line[2]))
  local y = field.y + field.h - pad_y - font:get_height()
  local kbd_w = self.kbd:content_width()
  local room = field.x + field.w - field.trail - kbd_w - m.gap - x
  if room <= 0 then return end
  local shown = ui.fit_text(font, ghost, room)
  x = renderer.draw_text(font, shown, x, y, style.dialog_placeholder)
  self.kbd:place(x + m.gap, y, kbd_w, font:get_height())
  self.kbd:draw_node()
end

function Conversation:draw_send()
  local field, size, inset = self.field, button_size(), send_inset()
  local x, y = field.x + field.w - inset - size, field.y + field.h - inset - size
  local has_text = field:get_text():find("%S") ~= nil or #self.attachments > 0
  local stop = self.working and not has_text
  local ready = stop and not self.stopping or has_text and self.instance ~= nil and not self:uploading()
  local hovered = self:zone("send", x, y, size, size, function() if stop then self:stop() else self:send() end end)
  local pushed = ui.push_look(x, y, size, size, 1, ready and 1 or ui.DISABLED_OPACITY)
  local base = ready and "lit" or "raised"
  surface.draw_faded(base, base .. "_hover", self:fade("send", ready and hovered), x, y, size, size, size / 2)
  draw_icon(stop and ICONS.stop or ui.icons.arrow_up, surface.get(base).text, x, y, size, size)
  ui.pop_look(pushed)
end

-- The use of the context, with the same limits as Pi's footer. It is quiet at first, and stands out when it fills up.
function Conversation:context_look()
  local context = self.pi_context
  if not context then return end
  local percent, window = number(context.percent), number(context.window) or 0
  local label = (percent and ("%.1f%%"):format(percent) or "?") .. " / " .. transcript.tokens(window)
  if context.auto == true then label = label .. " (auto)" end
  local tone = percent and (percent > 90 and "danger" or percent > 70 and "warning") or nil
  return label, tone, percent or 0
end

local function home_path(path)
  local home = os.getenv("USERPROFILE") or os.getenv("HOME")
  if home and common.path_belongs_to(path, home) then return "~" .. path:sub(#home + 1) end
  return path
end

-- Pi's footer: the folder, the branch and its changes at the left; tokens, context, model and thinking at the right.
-- A narrow View drops the tokens first, then the folder and the changes. The context and the model always show.
function Conversation:draw_footer(x, width)
  local m, font, strong = ui.metrics(), ui.role_font("meta"), ui.role_font("strong")
  local h = font:get_height() + 2 * m.text_gap
  local y = self.position.y + self.size.y - footer_h() + m.gap
  local ty = y + m.text_gap
  local muted, right = style.dialog_text_muted, x + width
  local gap = m.pad_x

  -- A part that opens a list, from its right edge.
  local function choice(id, label, action)
    local w = math.ceil(font:get_width(label)) + 2 * m.text_gap
    right = right - w
    local hovered = self:zone(id, right, y, w, h, action)
    draw_faded("ghost_hover", self:fade(id, hovered), right, y, w, h, m.small_radius)
    renderer.draw_text(font, label, right + m.text_gap, ty, hovered and style.dialog_text_strong or style.dialog_text)
  end
  if self.model then
    if self.thinking then
      choice("thinking", self.thinking == "off" and "thinking off" or self.thinking, function() self:pick_thinking() end)
      right = right - m.text_gap
    end
    local name = tostring(self.model.id)
    choice("model", ui.fit_text(font, name, width * 0.4), function() self:pick_model("") end)
    right = right - gap
  end

  local label, tone, percent = self:context_look()
  if label then
    local label_font = tone and style.get_scaled_font(font, font:get_size(), "bold") or font
    local meter = math.floor(48 * SCALE)
    local w = meter + m.gap + math.ceil(label_font:get_width(label)) + 2 * m.gap
    right = right - w
    local color = tone and ui.tone_color(tone) or muted
    if tone then renderer.draw_rounded_rect(right, y, w, h, m.small_radius, ui.tint(color, tone == "danger" and 0.26 or 0.16)) end
    local bar_h = math.max(2, math.floor(4 * SCALE))
    local bx, by = right + m.gap, y + math.floor((h - bar_h) / 2)
    renderer.draw_rounded_rect(bx, by, meter, bar_h, bar_h / 2, ui.tint(color, 0.3))
    local fill = math.min(meter, meter * percent / 100)
    if fill >= bar_h then renderer.draw_rounded_rect(bx, by, fill, bar_h, bar_h / 2, color) end
    renderer.draw_text(label_font, label, bx + meter + m.gap, ty, color)
    right = right - gap
  end

  -- The rest shows as far as it fits, the most useful parts first.
  local parts, git = {}, self.git
  if git and git.branch then
    parts[#parts + 1] = {{ICONS.branch, muted, icon = true}, {git.branch, style.dialog_text}}
    if git.files > 0 then
      local changes = {{git.files .. (git.files == 1 and " file" or " files"), muted}}
      if git.added > 0 then changes[#changes + 1] = {"+" .. git.added, ui.tone_color("success")} end
      if git.removed > 0 then changes[#changes + 1] = {"-" .. git.removed, ui.tone_color("danger")} end
      parts[#parts + 1] = changes
    end
  end
  local folder = self.session.cwd()
  if folder then parts[#parts + 1] = {{home_path(folder), muted}} end
  for _, part in ipairs(parts) do
    local w = 0
    for i, piece in ipairs(part) do w = w + (piece.icon and ui.small_icon_font() or font):get_width(piece[1]) + (i > 1 and m.text_gap or 0) end
    if x + w > right then return end
    for i, piece in ipairs(part) do
      if i > 1 then x = x + m.text_gap end
      if piece.icon then
        local icon_w = ui.small_icon_font():get_width(piece[1])
        draw_icon(piece[1], piece[2], x, y, icon_w, h)
        x = x + icon_w
      else
        x = renderer.draw_text(font, piece[1], x, ty, piece[2])
      end
    end
    x = x + gap
  end
  local usage = self.pi_context and type(self.pi_context.usage) == "table" and self.pi_context.usage
  if usage then
    local totals = {}
    for _, item in ipairs {{"input", "↑"}, {"output", "↓"}, {"cache_read", "R"}, {"cache_write", "W"}} do
      local value = number(usage[item[1]])
      if value and value > 0 then totals[#totals + 1] = item[2] .. transcript.tokens(value) end
    end
    if number(usage.cache_hit) then totals[#totals + 1] = ("CH%.1f%%"):format(usage.cache_hit) end
    if number(usage.cost) and usage.cost > 0 then totals[#totals + 1] = ("$%.3f"):format(usage.cost) end
    local text = table.concat(totals, "  ")
    local w = font:get_width(text)
    if x + w <= right then renderer.draw_text(font, text, right - w, ty, muted) end
  end
end

function Conversation:draw()
  self:draw_background(style.background)
  self.zones.count = 0
  local m, x, width = ui.metrics(), self:column()
  local bottom = self.position.y + self.size.y - self:composer_h()
  core.push_clip_rect(self.position.x, self.position.y, self.size.x, math.max(0, bottom - self.position.y))
  local top = self.position.y - self.scroll.y
  for _, item in ipairs(self.items) do
    if top + item.y + item.h > self.position.y and top + item.y < bottom then self:draw_item(item, x, top, width) end
  end
  if #self.items == 0 then
    local label = self.loaded and "New conversation"
      or self.failing_since and system.get_time() - self.failing_since > 8 and self.failure or "Connecting to Pi"
    local font = ui.role_font("title")
    common.draw_text(font, style.dialog_text_muted, ui.fit_text(font, label, width), "center", x, self.position.y, width,
      bottom - self.position.y)
  end
  core.pop_clip_rect()

  -- The messages do not take clicks behind the message box.
  for i = 1, self.zones.count do
    local zone = self.zones[i]
    zone.h = math.min(zone.h, bottom - zone.y)
  end
  local field = self.field
  local files_h = #self.attachments > 0 and m.control_xs_h + m.gap or 0
  if files_h > 0 then self:draw_files(x, field.y - files_h) end
  local line_h = ui.role_font("description"):get_height()
  self:draw_status_line(x, field.y - files_h - line_h - m.gap, width)
  -- The predicted prompt takes the place of the placeholder.
  local placeholder = field.placeholder
  if self:ghost() then field.placeholder = nil end
  field:draw(core.active_view == self and not self.text_focus)
  field.placeholder = placeholder
  self:draw_ghost()
  self:draw_send()
  self:draw_footer(x, width)
  self:draw_scrollbar()
  self:draw_picker()
end

return Conversation
