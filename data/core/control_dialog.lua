local core = require "core"
local runtime = require "core.control_runtime"
local Dialog = require("core.ui.dialog").Dialog
local layout = require "core.ui.layout"
local Button = require "core.ui.button"
local StatusDot = require "core.ui.status_dot"

local Column, Row, Text = layout.Column, layout.Row, layout.Text
local ControlDialog = Dialog:extend()
local states = {
  ready = { "Ready", "success" },
  disabled = { "Disabled", "neutral" },
  unavailable = { "Unavailable", "danger" },
}

local function field(label, value)
  return Column { gap = 4, Text { text = label, role = "label" }, value }
end

-- Setup installs the stdio bridge, not a conversation identity. The bridge reads discovery for each request,
-- so the entry still works after a restart and holds no token. One entry serves all Projects.
local function copy_setup()
  local state = runtime.status()
  if state ~= "ready" then return end
  local server = {command = "node", args = {DATADIR .. PATHSEP .. "tools" .. PATHSEP .. "agent-sessions" .. PATHSEP .. "anvil-mcp.cjs",
    "--userdir", system.absolute_path(USERDIR) or USERDIR}}
  system.set_clipboard(table.concat({
    "Set up the Anvil MCP server on this computer. Do each step yourself.",
    "1. Open your MCP config file. In Antigravity, it is `~/.gemini/antigravity/mcp_config.json`. Create it if it "
      .. "does not exist. Add this `anvil` entry under `mcpServers`, or replace the `anvil` entry that is there. "
      .. "Keep all other entries:",
    require("core.json").encode {mcpServers = {anvil = server}},
    "If `node` is not on your PATH, replace it with the full path of Node.",
    "2. Load the MCP server. If you cannot load it, ask the user to refresh the MCP servers.",
    "3. Call Anvil's `workspace_state` to check the connection. Do not register an External Agent during setup.",
  }, "\n"))
  core.log_quiet("Copied MCP agent setup")
end

function ControlDialog:new()
  ControlDialog.super.new(self, { title = "MCP Server" })
  self.status = StatusDot {}
  self.reason = Text { role = "description" }
  self.url = Text { wrap = false }
  self.discovery = Text { wrap = false, cut = "start" }
  self.endpoint_fields = Column {
    field("MCP URL", self.url),
    field("Discovery File", self.discovery),
  }
  self.copy = Button { label = "Copy Agent Setup", kind = "primary", on_click = copy_setup }
  self:set_body(Column {
    Column { gap = 4, self.status, self.reason },
    self.endpoint_fields,
  })
  self.footer = Row { justify = "end", self.copy }
  self:on_update()
end

function ControlDialog:on_update()
  local state, url, path, reason = runtime.status()
  if state == self.state and path == self.path and reason == self.failure then return end
  self.state, self.path, self.failure = state, path, reason
  local appearance = states[state]
  self.status:set(appearance[2], appearance[1])
  self.reason:set_text(reason or "")
  self.reason.visible = reason ~= nil
  self.url:set_text(url and url .. "/mcp" or "")
  self.discovery:set_text(path or "")
  self.endpoint_fields.visible = state == "ready"
  self.copy.enabled = state == "ready"
  core.redraw = true
end

return ControlDialog
