-- mod-version:3
-- A Terminal View with Pi can show Pi's Conversation (`plugins.pi_conversation.view`) in place of the Terminal. It is
-- the same View in the same Pane: Pi, its Tab and its Snooze do not change. One command switches between the two.
local core = require "core"
local command = require "core.command"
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
      if view.host then return view:shell_machine(), "The Machine is not connected" end
      return external_agents.client()
    end,
    cwd = function() return view:get_cwd() end,
    shown = function()
      local pane = view.conversation_shown and panes.pane_for_view(view)
      return pane and pane.current_view == view and panes.is_visible(pane) and system.window_should_render(core.window) or false
    end,
    open_terminal = function(text)
      M.show(view, false)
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

---Shows Pi's Conversation in `view`, or its Terminal when `on` is false.
function M.show(view, on)
  local focused = core.active_view == view or view.conversation ~= nil and core.active_view == view.conversation
  if on and not view.conversation then view.conversation = new_conversation(view) end
  view.conversation_shown = on or nil
  if view.conversation then view.conversation.hurry = on end
  view:clear_point_hover()
  if on then panes.register_focus_target(view, view.conversation) end
  if focused then core.set_active_view(on and view.conversation or view) end
  core.redraw = true
end

---The Conversation that `view` shows, or nil.
local function shown(view) return view.conversation_shown and view.conversation or nil end

-- The Terminal View gives its place, its input and its focus to the Conversation while it shows one.
function TerminalView:get_focus_view() return shown(self) end

local get_surface_focus_targets = TerminalView.get_surface_focus_targets
function TerminalView:get_surface_focus_targets()
  local conversation = shown(self)
  if conversation then return {conversation} end
  return get_surface_focus_targets(self)
end

local update = TerminalView.update
function TerminalView:update()
  -- The Terminal keeps its size and its output, so a switch back shows it at once.
  update(self)
  local conversation = shown(self)
  if not conversation then return end
  if runs_pi(self) then conversation.had_pi = true
  elseif conversation.had_pi and self.state == "running" then
    -- Pi ended. The shell that is left has no conversation.
    conversation.had_pi = nil
    return M.show(self, false)
  end
  if core.active_view == self then core.set_active_view(conversation) end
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
    if method == "on_mouse_pressed" and core.active_view ~= conversation then core.set_active_view(conversation) end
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
    if type(saved.draft) == "string" then
      view.conversation = view.conversation or new_conversation(view)
      view.conversation:set_draft(saved.draft)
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
  ["terminal:toggle_conversation"] = command.palette(function(view) M.show(view, not shown(view)) end,
    {keywords = {"pi", "agent", "chat", "messages", "view", "terminal", "switch"}}),
})

command.add(function()
  local owner = panes.owner_for_view(core.active_view)
  local conversation = owner and owner.terminal_view and shown(owner)
  return conversation ~= nil and conversation == core.active_view, conversation
end, {
  ["terminal:paste_image_in_conversation"] = function(conversation) return conversation:paste_image() end,
})

keymap.add {["alt+t"] = "terminal:toggle_conversation", ["alt+v"] = "terminal:paste_image_in_conversation"}

return M
