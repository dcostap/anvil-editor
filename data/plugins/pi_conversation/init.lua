-- mod-version:3
-- A Terminal View with Pi can show Pi's Conversation (`plugins.pi_conversation.view`) in place of the Terminal. It is
-- the same View in the same Pane: Pi, its Tab and its Snooze do not change. One command switches between the two.
local core = require "core"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local panes = require "core.panes"
local external_agents = require "plugins.external_agents"
local terminal = require "plugins.terminal"
local Conversation = require "plugins.pi_conversation.view"

local M = {}
local TerminalView = terminal.TerminalView

local function runs_pi(view) return view.agent_app == "pi" or view:launching_pi() ~= nil end

local function new_conversation(view)
  local conversation
  conversation = Conversation {
    terminal = function() return view.session_id end,
    project = function() return view:record_project_path() end,
    client = function()
      local machine = view:shell_machine()
      if machine then return machine end
      return external_agents.own_client()
    end,
    cwd = function() return view:get_cwd() end,
    on_this_pc = function() return view:shell_machine() == nil end,
    add_box = function(box) panes.register_focus_target(view, box) end,
    remove_box = function(box) panes.unregister_focus_target(box) end,
    shown = function()
      if view.conversation_beside then return system.window_should_render(core.window) end
      local pane = view.conversation_shown and panes.pane_for_view(view)
      return pane and pane.current_view == view and panes.is_visible(pane) and system.window_should_render(core.window) or false
    end,
    open_terminal = function(text)
      M.show_terminal(view)
      if not text then return end
      core.add_thread(function()
        -- Pi's editor reads Enter in the same write as part of a paste.
        view:write_input(text)
        coroutine.yield(0.15)
        view:write_input("\r")
      end)
    end,
  }
  return conversation
end

---The Conversation that `view` shows, or nil.
local function shown(view) return view.conversation_shown and view.conversation or nil end

-- A Conversation has the focus through the box that takes its keys.
local function has_focus(conversation) return conversation ~= nil and core.active_view == conversation.focused end

---Shows Pi's Conversation in `view`, or its Terminal when `on` is false.
function M.show(view, on)
  view.conversation_chosen = true
  local focused = core.active_view == view or has_focus(view.conversation)
  if on and not view.conversation then view.conversation = new_conversation(view) end
  view.conversation_shown = on or nil
  -- The draft goes to the side that shows now, without a wait for the next read.
  if view.conversation then view.conversation.hurry = true end
  view:clear_point_hover()
  if on then panes.register_focus_target(view, view.conversation) end
  if focused then core.set_active_view(on and view.conversation.focused or view) end
  core.redraw = true
end

---Shows Pi's Terminal in its Pane, also from a Conversation that shows beside the Project Board.
function M.show_terminal(view)
  M.show(view, false)
  if view.conversation_beside then panes.focus(panes.pane_for_view(view)) end
end

---Gives the Conversation of `view` to a place other than its Pane, such as the Project Board. That place updates and
---draws it until `M.release(view)`, while the Pane does not show.
function M.borrow(view)
  view.conversation = view.conversation or new_conversation(view)
  view.conversation_beside, view.conversation.hurry = true, true
  panes.register_focus_target(view, view.conversation)
  return view.conversation
end

function M.release(view)
  view.conversation_beside = nil
  if view.conversation then view.conversation.hurry = true end
end

-- The Terminal View gives its place, its input and its focus to the Conversation while it shows one.
function TerminalView:get_focus_view()
  local conversation = shown(self)
  return conversation and conversation.focused
end

local get_surface_focus_targets = TerminalView.get_surface_focus_targets
function TerminalView:get_surface_focus_targets()
  local conversation = shown(self)
  if conversation then return {conversation.focused} end
  return get_surface_focus_targets(self)
end

local update = TerminalView.update
function TerminalView:update()
  -- The Terminal keeps its size and its output, so a switch back shows it at once.
  update(self)
  -- Wait for Pi's identity, not just a launch: the shell can still be asking for project trust.
  if self.agent_app == "pi" and self.conversation_chosen ~= true then
    local use_default = not self.conversation_chosen and config.plugins.terminal.open_pi_as_conversation
    self.conversation_chosen = true
    if use_default then M.show(self, true) end
  elseif self.conversation_chosen == true and self.state == "running" and not runs_pi(self) then
    if self.conversation_shown then M.show(self, false) end
    self.conversation_chosen = nil
  end
  local conversation = shown(self)
  if not conversation then return end
  if core.active_view == self then core.set_active_view(conversation.focused) end
  conversation.position.x, conversation.position.y = self.position.x, self.position.y
  conversation.size.x, conversation.size.y = self.size.x, self.size.y
  conversation:update()
end

local draw = TerminalView.draw
function TerminalView:draw()
  local conversation = shown(self)
  if not conversation then return draw(self) end
  conversation:draw()
end

for _, method in ipairs {"on_mouse_pressed", "on_mouse_moved", "on_mouse_released", "on_mouse_left", "on_mouse_wheel",
    "on_touch_moved", "on_drop"} do
  local original = TerminalView[method]
  TerminalView[method] = function(self, ...)
    local conversation = shown(self)
    if not conversation then return original(self, ...) end
    if method == "on_mouse_pressed" and not has_focus(conversation) then core.set_active_view(conversation.focused) end
    local result = conversation[method](conversation, ...)
    self.cursor = conversation.cursor
    return result
  end
end

local on_close = TerminalView.on_close
function TerminalView:on_close(...)
  if self.conversation then
    panes.unregister_focus_target(self.conversation)
    self.conversation:on_close()
    self.conversation, self.conversation_shown = nil, nil
  end
  return on_close(self, ...)
end

-- The Workspace keeps the choice and an unsent message.
local get_state = TerminalView.get_state
function TerminalView:get_state()
  local state = get_state(self)
  if self.conversation then
    state.conversation = {shown = self.conversation_shown, draft = self.conversation:get_draft()}
  end
  return state
end

local from_state = TerminalView.from_state
function TerminalView.from_state(state, ...)
  local view = from_state(state, ...)
  local saved = view and view.terminal_view and type(state.conversation) == "table" and state.conversation
  if saved then
    M.show(view, saved.shown == true)
    -- Revival can show a shell before the saved Pi reports its identity.
    view.conversation_chosen = "restoring"
    if type(saved.draft) == "string" then
      view.conversation = view.conversation or new_conversation(view)
      view.conversation:restore_draft(saved.draft)
    end
  end
  return view
end
terminal.from_state = TerminalView.from_state

-- The Terminal View of the active View, while it runs Pi or already shows a Conversation.
command.add(function()
  local view = panes.owner_for_view(core.active_view)
  return view and view.terminal_view == true and (shown(view) ~= nil or runs_pi(view)), view
end, {
  ["terminal:toggle_conversation"] = command.palette(function(view)
    if view.conversation_beside then M.show_terminal(view) else M.show(view, not shown(view)) end
  end,
    {keywords = {"pi", "agent", "chat", "messages", "view", "terminal", "switch"}}),
})

-- The same setting as Settings → Terminal → Open Pi in Conversation View.
command.add_toggle("terminal:toggle_conversation_by_default", {
  palette = true,
  metadata = {keywords = {"open pi in conversation view", "agent", "chat", "messages", "setting"}},
  get = function() return config.plugins.terminal.open_pi_as_conversation end,
  set = function(enabled)
    config.plugins.terminal.open_pi_as_conversation = enabled
    local settings = package.loaded["plugins.settings"]
    if settings then settings.set("plugins.terminal.open_pi_as_conversation", enabled) end
    core.log_quiet("Conversation by default: enabled=%s", tostring(enabled))
  end,
})

-- The commands of a box, before those of text editing with the same keys. Each applies only while it has something to do.
local function in_box(applies)
  return function()
    local box = core.active_view
    local conversation = box and box.in_conversation
    if not conversation then return false end
    if applies and not applies(conversation, box) then return false end
    return true, conversation, box
  end
end

command.add(in_box(function(conversation, box) return conversation:enter_applies(box) end), {
  ["conversation:send"] = function(conversation, box) conversation:submit(box) end,
})

command.add(in_box(function(conversation, box) return conversation:escape_action(box) ~= nil end), {
  ["conversation:cancel"] = function(conversation, box) conversation:escape_action(box)(); core.redraw = true end,
})

command.add(in_box(function(conversation) return conversation.picker ~= nil or conversation:ghost() ~= nil end), {
  ["conversation:complete"] = function(conversation) conversation:complete() end,
})

command.add(in_box(), {
  ["conversation:insert_new_line"] = function() return command.perform("core:newline") end,
  ["conversation:paste_image"] = function(conversation) return conversation:paste_image(conversation:text_box()) end,
  ["conversation:insert_model"] = command.palette(function(conversation) conversation:insert_model() end,
    {keywords = {"pi", "agent", "id", "thinking"}}),
  ["conversation:edit_messages"] = command.palette(function(conversation)
    if conversation.focused == conversation.box or not conversation:stop_editing() then conversation:edit_messages() end
  end, {keywords = {"pi", "agent", "text", "copy", "branch", "previous"}}),
  ["conversation:show_usage"] = command.palette(function(conversation) conversation:show_usage() end,
    {keywords = {"pi", "agent", "context", "tokens", "limits", "cost"}}),
})

command.add(in_box(function(conversation, box) return conversation:can_send(box) end), {
  ["conversation:send_edited"] = function(conversation, box) conversation:send(box) end,
  ["conversation:send_after_work"] = function(conversation, box) conversation:send(box, true) end,
})

command.add(in_box(function(conversation) return conversation.working end), {
  ["conversation:take_queue_back"] = function(conversation) conversation:take_queue() end,
})

command.add(in_box(function(conversation, box)
  -- Selected text goes before a message that the user only clicked.
  return conversation.selection:selected_text() ~= nil or conversation.selection:copy_text() ~= nil and not box:has_selection()
end), {
  ["conversation:copy_messages"] = function(conversation) conversation:copy_selection() end,
})

command.add(in_box(function(conversation, box) return box:caret_at_end() and conversation:ghost() ~= nil end), {
  ["conversation:accept_completion"] = function(conversation) conversation:accept_ghost() end,
})

keymap.add {
  ["alt+t"] = "terminal:toggle_conversation",
  ["return"] = "conversation:send",
  ["keypad enter"] = "conversation:send",
  ["shift+return"] = "conversation:insert_new_line",
  ["ctrl+return"] = "conversation:send_edited",
  -- Pi's own keys for the same.
  ["alt+q"] = "conversation:send_after_work",
  ["ctrl+q"] = "conversation:send_after_work",
  ["alt+up"] = "conversation:take_queue_back",
  ["ctrl+g"] = "conversation:insert_model",
  ["tab"] = "conversation:complete",
  ["right"] = "conversation:accept_completion",
  ["escape"] = "conversation:cancel",
  ["f2"] = "conversation:edit_messages",
  ["alt+v"] = "conversation:paste_image",
  ["ctrl+c"] = "conversation:copy_messages",
  ["ctrl+insert"] = "conversation:copy_messages",
}

return M
