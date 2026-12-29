-- Connect to a Machine, share this PC, or help on another person's PC with an invite. Pairing and Project selection
-- stay inside the Dialog.

local core = require "core"
local machine_project = require "core.machine_project"
local common = require "core.common"
local json = require "core.json"
local style = require "core.style"
local ui = require "core.ui"
local layout = require "core.ui.layout"
local Dialog = require("core.ui.dialog").Dialog
local Button = require "core.ui.button"
local List = require "core.ui.list"
local Segmented = require "core.ui.segmented"
local Switch = require "core.ui.switch"
local TextField = require "core.ui.text_field"
local StatusDot = require "core.ui.status_dot"
local MachineClient = require "core.machine_client"
local access = require "core.machine_access"
local invites = require "core.machine_invite"

local MachineDialog = Dialog:extend()

function MachineDialog:__tostring() return "MachineDialog" end

-- The rows that each list shows before it scrolls.
local VISIBLE_ROWS = 4

-- The port of a Machine address without one. The Machine server uses it unless it starts with `--port`.
local DEFAULT_PORT = 7690
-- How often the open Dialog asks this PC's server for its devices, in seconds.
local DEVICES_INTERVAL = 2

local LEVELS = { full = "Full control", view = "View only" }
-- The side of the pairing QR code, in pixels at scale 1.
local QR_SIZE = 168

local function server_file()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "server.json"
end

-- The port of this PC's Machine server, from its discovery file.
local function server_port()
  local file = io.open(server_file(), "rb")
  if not file then return nil end
  local ok, found = pcall(json.decode, file:read("*a") or "")
  file:close()
  return ok and type(found) == "table" and type(found.port) == "number" and found.port or nil
end

-- "host" or "host:port". Returns the host and the port, or nil.
local function parse_address(text)
  text = text:match("^%s*(.-)%s*$")
  local host, port = text:match("^([^%s:/]+):(%d+)$")
  if host then
    port = tonumber(port)
    if port >= 1 and port <= 65535 then return host, port end
    return
  end
  if text:match("^[^%s:/]+$") then return text, DEFAULT_PORT end
end

-- An absolute path that the user typed, or nil. File Explorer copies a path with quotes.
local function typed_folder(text)
  text = text:match('^%s*"?(.-)"?%s*$')
  if text:match("^%a:[/\\]") or text:match("^[/\\]") then return text end
end

local function machine_label(record)
  if not record.port or record.port == DEFAULT_PORT then return record.host end
  return record.host .. ":" .. tostring(record.port)
end

function MachineDialog:new()
  MachineDialog.super.new(self, { title = "Machines", width = 640 })
  self.page_control = Segmented({
    options = { { value = "others", label = "Connect to a Machine" }, { value = "this", label = "Share this PC" },
      { value = "invites", label = "Invites" } },
    value = "others",
    on_change = function(page)
      self:show_page(page)
      return true
    end,
  })
  local row_h = ui.metrics().control_h

  -- This PC
  -- The switches show the sharing state from update_buttons, so they never flip themselves.
  self.access_switch = Switch({ on_change = function() self:toggle_access(); return false end })
  self.copy_address_button = Button({ label = "Copy Address", size = "small", visible = false,
    on_click = function()
      local address = self:shared_address()
      if address then system.set_clipboard(address) end
    end })
  self.lan_switch = Switch({ on_change = function() self:toggle_lan(); return false end })
  self.copy_lan_button = Button({ label = "Copy Address", size = "small", visible = false,
    on_click = function()
      local address = self:lan_address()
      if address then system.set_clipboard(address) end
    end })
  self.level_control = Segmented({
    options = { { value = "full", label = LEVELS.full }, { value = "view", label = LEVELS.view } },
    value = "full",
  })
  self.code_button = Button({ label = "Create Pairing Code", kind = "primary", on_click = function() self:make_code() end })
  self.copy_code_button = Button({ label = "Copy Code", size = "small", visible = false,
    on_click = function()
      local code = self:active_code()
      if code and code.code then system.set_clipboard(code.code) end
    end })
  self.device_list = List({
    row_height = row_h,
    max_rows = VISIBLE_ROWS,
    empty = "No paired devices",
    draw_row = function(...) self:draw_device(...) end,
    on_select = function() self:update_buttons() end,
  })
  self.revoke_button = Button({
    label = "Revoke", icon = ui.icons.remove, kind = "danger", size = "small",
    on_click = function() self:revoke() end,
  })

  -- Other Machines
  self.machine_list = List({
    row_height = row_h,
    max_rows = VISIBLE_ROWS,
    empty = "No paired Machines",
    draw_row = function(...) self:draw_machine(...) end,
    on_select = function() self:update_buttons() end,
    on_activate = function() self:open_project() end,
  })
  self.open_button = Button({
    label = "Browse Projects", kind = "primary",
    on_click = function() self:open_project() end,
  })
  self.forget_button = Button({
    label = "Forget", icon = ui.icons.remove, kind = "danger", size = "small",
    on_click = function() self:forget() end,
  })
  local function pair_input_changed()
    self.pair_error = nil
    self:update_buttons()
  end
  self.address_field = TextField({ grow = 1, placeholder = "Hostname or host:port", on_change = pair_input_changed,
    on_submit = function(text) return parse_address(text) ~= nil, "Enter a hostname, optionally followed by :port." end })
  self.code_field = TextField({ width = 140, placeholder = "6-digit code", on_change = pair_input_changed,
    on_submit = function() return self:valid_code(), "Enter the six-digit code from the other Machine." end })
  self.pair_button = Button({ label = "Pair Machine", kind = "primary", on_click = function() self:pair() end })

  self.access_row = layout.Field { title = "Tailnet", description = "",
    control = layout.Row { self.copy_address_button, self.access_switch } }
  self.lan_row = layout.Field { title = "Local network", description = "",
    control = layout.Row { self.copy_lan_button, self.lan_switch } }
  self.code_text = layout.Text { role = "title", wrap = false }
  self.code_timer = layout.Text { role = "meta", wrap = false }
  self.qr = require("core.ui.control") {visible = false}
  function self.qr:measure()
    local side = math.floor(QR_SIZE * SCALE + 0.5)
    return side, side
  end
  function self.qr:draw()
    if not self.image then return end
    local side = math.min(self.w, self.h, self.side)
    renderer.draw_canvas_scaled(self.image, math.floor(self.x + (self.w - side) / 2), self.y, side, side)
  end
  self.code_row = layout.Row { visible = false, self.code_text, layout.Spacer { grow = 1 }, self.code_timer,
    self.copy_code_button }
  self.pair_status = layout.Text {}
  self.devices_group = layout.Group { title = "Devices with access to this PC", self.device_list,
    layout.Row { justify = "end", self.revoke_button } }
  self.this_page = layout.Column {
    layout.Group { layout.Row { gap = 20, align = "start", self.qr, layout.Column { gap = 10, grow = 1,
      self.access_row,
      self.lan_row,
      layout.Separator {},
      self.code_row,
      layout.Row { self.level_control, layout.Spacer {grow=1}, self.code_button },
    } } },
    self.devices_group,
  }
  self.add_button = Button { label = "Pair another Machine", on_click = function() self:show_page("pair") end }
  self.work_button = Button {label = "Allow", on_click = function() self:toggle_work() end}
  self.work_row = layout.Field {title = "Work Permission", description = "Allow this Machine to change files and run commands on this PC.",
    control = self.work_button}
  self.others_page = layout.Column {
    layout.Group {
      title = "Paired Machines",
      self.machine_list,
      self.work_row,
      layout.Row { self.forget_button, layout.Spacer {grow=1}, self.open_button },
    },
    layout.Row { self.add_button },
  }
  self.pair_back = Button { label = "Back", on_click = function() self:show_page("others") end }

  -- Invites
  self.invite_button = Button { label = "Create Invite", kind = "primary", on_click = function() self:make_invite() end }
  self.copy_invite_button = Button { label = "Copy", size = "small", visible = false, on_click = function()
    if self.invite then system.set_clipboard(self.invite.text) end
  end }
  self.cancel_invite_button = Button { label = "Cancel", size = "small", visible = false,
    on_click = function() self:cancel_invite() end }
  self.funnel_button = Button { label = "Open Tailscale", size = "small", visible = false, on_click = function()
    if self.funnel_url then common.open_in_system(self.funnel_url) end
  end }
  self.invite_status = layout.Text { grow = 1 }
  self.invite_field = TextField { grow = 1, placeholder = "Paste invite", on_change = function()
    self.invite_error = nil
    self:update_buttons()
  end }
  self.invite_question = layout.Text { visible = false }
  self.allow_button = Button { label = "Allow", kind = "primary", on_click = function() self:accept_invite() end }
  self.session_list = List { row_height = row_h, max_rows = VISIBLE_ROWS,
    draw_row = function(...) self:draw_session(...) end, on_select = function() self:update_buttons() end }
  self.end_button = Button { label = "End", kind = "danger", size = "small", on_click = function() self:end_session() end }
  self.sessions_group = layout.Group { title = "Connected now", self.session_list, layout.Row { justify = "end", self.end_button } }
  self.invites_page = layout.Column {
    self.sessions_group,
    layout.Group { title = "Control another PC", layout.Row { self.invite_status, self.funnel_button,
      self.copy_invite_button, self.cancel_invite_button, self.invite_button } },
    layout.Group { title = "Let someone control this PC", layout.Row { self.invite_field, self.allow_button },
      self.invite_question },
  }
  self.peer_list = List { visible = false, row_height = row_h, max_rows = 4, click_activates = true,
    draw_row = function(peer, x, y, w, h)
      common.draw_text(ui.font(), style.dialog_text, ui.fit_text(ui.font(), peer.name, w), "left", x, y, w, h)
    end, on_activate = function(peer)
      self.address_field:set_text(peer.host)
      pair_input_changed()
      self:focus(self.code_field)
    end }
  self.pair_page = layout.Column {
    layout.Group { title = "Pair a Machine", self.peer_list, layout.Field { title = "Machine address", stacked = true, control = self.address_field },
      layout.Field { title = "Code from the other Machine", control = self.code_field } },
    self.pair_status, layout.Row { self.pair_back, layout.Spacer {grow=1}, self.pair_button },
  }
  self.project_list = List { row_height = row_h, max_rows = 8, draw_row = function(project, x, y, w, h)
    local font, pad = ui.font(), ui.metrics().pad_x
    local name = ui.fit_text(font, project.folder and "Open folder" or project.scratch and "Scratch"
      or common.basename(project.path), w - 2 * pad)
    common.draw_text(font, style.dialog_text, name, "left", x + pad, y, w - 2 * pad, h)
    local remaining = w - 3 * pad - font:get_width(name)
    if remaining > 0 then
      local small = ui.role_font("description")
      common.draw_text(small, style.dialog_text_muted, ui.fit_text(small, project.folder and project.path or common.dirname(project.path) or "", remaining),
        "right", x + w - pad - remaining, y, remaining, h)
    end
  end, on_activate = function() self:select_project() end }
  self.project_status = layout.Text { visible = false }
  self.project_status.color = style.dialog_danger
  self.project_filter = TextField { placeholder = "Find a Project or type a folder path", on_change = function(query)
    local rows = {}
    self:set_folder_error(nil)
    local folder = self.browsing and self.browsing.full and typed_folder(query)
    if folder then query = folder end
    for _, project in ipairs(self.browsing and self.browsing.rows or {}) do
      if query == "" or common.fuzzy_match(project.path, query, true) then rows[#rows + 1] = project end
    end
    for _, project in ipairs(rows) do
      if folder and common.path_equals(project.path, folder) then folder = nil break end
    end
    if folder then rows[#rows + 1] = { path = folder, folder = true } end
    self.project_list.empty = "No matching Projects"
    self.project_list:set_rows(rows)
    self.select_button.enabled = #rows > 0
  end }
  self.project_group = layout.Group { title = "Projects", self.project_filter, self.project_list, self.project_status }
  self.select_button = Button { label = "Open Project", kind = "primary", on_click = function() self:select_project() end }
  self.create_button = Button { label = "Create Folder and Open", visible = false, on_click = function()
    if self.missing_folder then self:open_folder(self.missing_folder, true) end
  end }
  self.projects_page = layout.Column { self.project_group, layout.Row {
    Button { label = "Back", on_click = function() self:show_page("others") end }, layout.Spacer {grow=1},
    self.create_button, self.select_button } }
  self.body = layout.Column {
    layout.Row { self.page_control },
    self.this_page, self.others_page, self.pair_page, self.projects_page, self.invites_page,
  }

  self.owner = MachineClient.new(server_file(), function()
    self:update_buttons()
    self:refresh_devices()
    self:check_lan()
  end)
  self.clients = {}
  self:refresh_machines()
  self:show_page("others")
  -- Clients report no changes, so the open Dialog looks again each second. It also asks for the devices, so a
  -- device that pairs with the code shows at once.
  core.add_thread(function()
    local next_devices = 0
    while self.owner do
      if self.owner.state == "ready" and (self.page ~= "projects") and system.get_time() >= next_devices then
        next_devices = system.get_time() + DEVICES_INTERVAL
        self:refresh_devices()
      end
      self:update_buttons()
      core.redraw = true
      coroutine.yield(1)
    end
  end)
end

function MachineDialog:show_page(page)
  if page == "others" and #self.machine_list.rows == 0 then page = "pair" end
  self.page = page
  self.browsing = nil
  local this = page == "this"
  self.page_control:set_value((this or page == "invites") and page or "others")
  self.invites_page.visible = page == "invites"
  self.this_page.visible, self.others_page.visible = this, page == "others"
  self.pair_page.visible, self.projects_page.visible = page == "pair", page == "projects"
  self.pair_back.visible = #self.machine_list.rows > 0
  if page == "pair" then
    access.peers(function(peers)
      if not self.owner or self.page ~= "pair" then return end
      self.peer_list:set_rows(peers)
      self.peer_list.visible = #peers > 0
    end)
  end
  if page == "invites" then self:refresh_devices() end
  if this then self:refresh_devices(); self:check_access(); self:check_lan() end
  self:update_buttons()
  if self.is_open then self:focus(self:page_focus()) end
end

function MachineDialog:page_focus()
  return self.page == "invites" and (self.invite_field:get_text() ~= "" and self.invite_field or self.invite_button)
    or self.page == "pair" and self.address_field or self.page == "others" and self.machine_list
    or self.page == "projects" and self.project_list or self.page_control
end

function MachineDialog:update_buttons()
  local ready = self.owner and self.owner.state == "ready"
  self.code_button.enabled = ready
  self.level_control.enabled = ready
  self.revoke_button.enabled = ready and self.device_list:selected_row() ~= nil
  local state = self.access and self.access.state
  self.access_row.control.visible = state == "off" or state == "on" or state == "error"
  self.access_switch.enabled = not self.changing_access
  -- While a change runs, a switch shows the value that the user chose.
  self.access_switch:set_value((state == "on") ~= (self.changing_access == true))
  self.copy_address_button.visible = self:shared_address() ~= nil
  self.lan_switch.enabled = ready and self.lan ~= nil and not self.changing_lan
  self.lan_switch:set_value((self.lan and self.lan.lan or false) ~= (self.changing_lan == true))
  self.copy_lan_button.visible = self:lan_address() ~= nil
  local machine = self.machine_list:selected_row()
  self.devices_group.visible = #self.device_list.rows > 0
  self.open_button.enabled = machine and self.clients[machine.machine].state == "ready" or false
  self.forget_button.enabled = ready and machine ~= nil and not machine.reverse
  local supported = false
  for _, feature in ipairs(self.owner and self.owner.features or {}) do supported = supported or feature == "work.set" end
  self.work_row.visible = supported and machine and machine.pinned or false
  self.work_button.enabled = self.work_row.visible and ready and self.have_devices and not self.changing_work or false
  self.work_button.label = self:work_granted(machine) and "Revoke" or "Allow"
  self.pair_button.enabled = not self.pairing and parse_address(self.address_field:get_text()) ~= nil
    and self:valid_code()
  self.pair_back.visible = #self.machine_list.rows > 0
  local left = self.invite_left and self.invite_left - system.get_time() or 0
  self.invite_button.enabled = ready and not self.making_invite
  self.invite_button.label = left > 0 and "New Invite" or "Create Invite"
  self.copy_invite_button.visible = left > 0 and self.invite ~= nil
  self.cancel_invite_button.visible = left > 0
  self.funnel_button.visible = self.funnel_url ~= nil
  local found = invites.parse(self.invite_field:get_text())
  self.allow_button.enabled = ready and found ~= nil and not self.accepting
  self.sessions_group.visible = #self.session_list.rows > 0
  self.end_button.enabled = ready and self.session_list:selected_row() ~= nil
  self:update_invites(left, found)
  self:update_status()
  core.redraw = true
end

------------------------------------------------------------------------------------------------------------------
-- This PC

function MachineDialog:shared_address()
  if self.owner and self.owner.state == "ready" and not self.changing_access then
    local status = self.access
    if status and status.state == "on" then return status.address end
  end
end

function MachineDialog:check_access()
  local port = server_port()
  if not port then
    self.access = nil
    return
  end
  access.status(port, function(status)
    self.access = status
    self:update_buttons()
  end)
end

function MachineDialog:toggle_access()
  local port = server_port()
  if not port or self.changing_access then return false end
  self.changing_access = true
  access.set(port, not (self.access and self.access.state == "on"), function(status)
    self.changing_access = false
    self.access = status
    self:update_buttons()
  end)
  self:update_buttons()
  return true
end

-- The address that devices on the local network pair with, while sharing is on.
function MachineDialog:lan_address()
  local lan = self.lan
  if not (lan and lan.lan) or self.changing_lan then return end
  local host = os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME")
  return host and (host:lower() .. ":" .. tostring(lan.port))
end

function MachineDialog:check_lan()
  if not (self.owner and self.owner.state == "ready") then return end
  self.owner:request("sharing.get", {}, nil, function(err, result)
    if not err then self.lan = result end
    self:update_buttons()
  end)
end

function MachineDialog:toggle_lan()
  if not (self.owner and self.owner.state == "ready" and self.lan) or self.changing_lan then return false end
  self.changing_lan = true
  self.owner:request("sharing.set", { lan = not self.lan.lan }, nil, function(err, result)
    self.changing_lan = false
    if err then
      self.lan = { lan = false, error = err.message or err.code }
    else
      self.lan = result
    end
    self:update_buttons()
  end)
  self:update_buttons()
  return true
end

function MachineDialog:make_code()
  local level = self.level_control.value
  self.owner:request("pairing.start", { level = level }, nil, function(err, result)
    if err then
      self.code = { error = err.message or err.code }
    else
      self.code = { code = result.code, pin = result.pin, level = level, expires = system.get_time() + result.expires_in,
        made = os.time() }
      core.log_quiet("Machines Dialog: made a pairing code for %s access", level)
    end
    self:update_buttons()
  end)
end

-- The pairing code while it works, or nil.
function MachineDialog:active_code()
  local code = self.code
  if code and code.code and system.get_time() >= code.expires then self.code, code = nil, nil end
  return code
end

function MachineDialog:refresh_devices()
  if not (self.owner and self.owner.state == "ready") or self.loading_devices then return end
  self.loading_devices = true
  local asked = system.get_time()
  self.owner:request("devices.list", {}, nil, function(err, result)
    self.loading_devices = false
    if err or type(result) ~= "table" or type(result.devices) ~= "table" then return end
    local devices, sessions = {}, {}
    for _, device in ipairs(result.devices) do
      local list = device.temporary and sessions or devices
      list[#list + 1] = device
    end
    self.have_devices = true
    -- An answer from before a new invite says nothing about it.
    if not self.making_invite and not (self.invite and self.invite.made > asked) then
      self.invite_left = result.invite_expires_in and system.get_time() + result.invite_expires_in or nil
      if not self.invite_left then self.invite = nil end
    end
    local session = self.session_list:selected_row()
    local session_index
    for i, device in ipairs(sessions) do
      if session and device.id == session.id then session_index = i end
    end
    self.session_list:set_rows(sessions, session_index)
    -- A PC that dials this one, or stops, changes the Machines without an action in this Dialog.
    local known = {}
    for _, record in ipairs(self.machine_list.rows) do known[#known + 1] = record.machine end
    local now = {}
    for _, record in ipairs(MachineClient.records()) do now[#now + 1] = record.machine end
    if table.concat(known, " ") ~= table.concat(now, " ") then self:refresh_machines() end
    table.sort(devices, function(a, b) return (a.paired or 0) > (b.paired or 0) end)
    local code = self:active_code()
    -- A code works one time. A device that paired after it was made used it.
    if code and code.code and devices[1] and (devices[1].paired or 0) >= code.made then self.code = nil end
    local selected = self.device_list:selected_row()
    local index
    for i, device in ipairs(devices) do
      if selected and device.id == selected.id then index = i end
    end
    self.device_list:set_rows(devices, index)
    self:update_buttons()
  end)
end

function MachineDialog:work_granted(record)
  for _, device in ipairs(self.device_list.rows) do
    if record and device.work == record.machine then return true end
  end
  return false
end

function MachineDialog:toggle_work()
  if not self.work_button.enabled then return end
  local record = self.machine_list:selected_row()
  self.changing_work = true
  self:update_buttons()
  self.owner:request("work.set", {machine = record.machine, on = not self:work_granted(record)}, nil, function(err)
    self.changing_work = false
    if not self.owner then return end
    if err then core.error("Cannot change Work Permission: %s", err.message or err.code) end
    self:refresh_devices()
  end)
end

function MachineDialog:revoke()
  local device = self.device_list:selected_row()
  if not device then return false end
  self.owner:request("devices.revoke", { device = device.id }, nil, function(err)
    if err then core.error("Cannot revoke %s: %s", tostring(device.name), err.message or err.code) end
    self:refresh_devices()
  end)
  return true
end

------------------------------------------------------------------------------------------------------------------
-- Invites

-- Makes an invite and puts it on the clipboard. Tailscale takes some seconds to open the public address.
function MachineDialog:make_invite()
  if not self.invite_button.enabled then return false end
  self.making_invite, self.make_error, self.funnel_url = true, nil, nil
  self.owner:request("guest.invite", {}, nil, function(err, made)
    self.making_invite = false
    if not self.owner then return end
    if err then
      self.make_error, self.funnel_url = err.message or err.code, err.url
      self.invite, self.invite_left = nil, nil
    else
      self.invite = { text = invites.format(made), made = system.get_time() }
      self.invite_left = system.get_time() + made.expires_in
      system.set_clipboard(self.invite.text)
    end
    self:update_buttons()
  end)
  self:update_buttons()
  return true
end

function MachineDialog:cancel_invite()
  self.owner:request("guest.cancel", {}, nil, function(err)
    if err then return core.error("Cannot cancel the invite: %s", err.message or err.code) end
    self.invite, self.invite_left = nil, nil
    if self.owner then self:refresh_devices(); self:update_buttons() end
  end)
end

function MachineDialog:accept_invite()
  local found = invites.parse(self.invite_field:get_text())
  if not (found and self.allow_button.enabled) then return false end
  self.accepting, self.invite_error = true, nil
  self.owner:request("guest.accept", found, nil, function(err)
    self.accepting = false
    if not self.owner then return end
    if err then
      self.invite_error = err.message or err.code
    else
      -- The Sidebar shows who controls this PC.
      require("core.pane_report").wake_sidebar()
      self.invite_field:set_text("")
      if self.is_open and self.page == "invites" then self:focus(self.session_list) end
    end
    self:refresh_devices()
    self:update_buttons()
  end)
  self:update_buttons()
  return true
end

function MachineDialog:end_session()
  local device = self.session_list:selected_row()
  if not device then return false end
  self.owner:request("devices.revoke", { device = device.id }, nil, function(err)
    if err then core.error("Cannot end the access: %s", err.message or err.code) end
    if self.owner then self:refresh_devices() end
  end)
  return true
end

function MachineDialog:update_invites(left, found)
  local status, color = "", style.dialog_text_muted
  if self.making_invite then
    status = "Opening a public address…"
  elseif self.make_error then
    status, color = self.make_error, style.dialog_danger
  elseif left > 0 then
    status = string.format("%s · %d:%02d", self.invite and "Copied" or "Waiting", math.floor(left / 60), math.floor(left % 60))
  end
  self.invite_status:set_text(status)
  self.invite_status.color = color
  local question = self.accepting and "Connecting…" or self.invite_error
    or found and invites.question(found)
  self.invite_question.visible = question ~= nil and question ~= false
  self.invite_question:set_text(question or "")
  self.invite_question.color = self.invite_error and not self.accepting and style.dialog_danger or nil
end

------------------------------------------------------------------------------------------------------------------
-- Other Machines

-- Read the paired Machines again, and connect to each while the Dialog is open. `select` is a Machine ID.
function MachineDialog:refresh_machines(select)
  local records = MachineClient.records()
  local clients = {}
  for _, record in ipairs(records) do
    clients[record.machine] = self.clients[record.machine] or MachineClient.new(record.path, function()
      if self.owner then self:update_buttons() end
    end)
  end
  for machine, client in pairs(self.clients) do
    if not clients[machine] then client:close() end
  end
  self.clients = clients
  local selected = self.machine_list:selected_row()
  local wanted = select or (selected and selected.machine)
  local index
  for i, record in ipairs(records) do
    if record.machine == wanted then index = i end
  end
  self.machine_list:set_rows(records, index)
  self:update_buttons()
end

function MachineDialog:open_project()
  local record = self.machine_list:selected_row()
  if not record then return false end
  local client = self.clients[record.machine]
  if not client then return false end
  self:show_page("projects")
  self.project_group.title:set_text("Projects @ " .. machine_label(record))
  self.project_filter:set_text("")
  self.project_filter.visible = false
  self:set_folder_error(nil)
  self.project_list.empty = "Loading Projects…"
  self.project_list:set_rows({})
  self.select_button.enabled = false
  local request = { machine = record.machine }
  self.browsing = request
  client:request("projects.list", {}, nil, function(err, result)
    if not self.owner or self.browsing ~= request then return end
    local rows = {}
    for _, project in ipairs(result and result.projects or {}) do
      if type(project.path) == "string" then rows[#rows + 1] = project end
    end
    self.project_list.empty = err and (err.message or err.code) or "No Projects on this Machine"
    request.rows = rows
    request.full = not err and client.level == "full"
    self.project_filter.visible = #rows > 1 or request.full
    self.project_list:set_rows(rows)
    self.select_button.enabled = #rows > 0
  end)
  return true
end

function MachineDialog:select_project()
  local project = self.project_list:selected_row()
  if not (self.browsing and project) then return false end
  if not system.is_hosted_surface() then return core.error("A Project on a Machine opens only in the Anvil shell") end
  if project.folder then return self:open_folder(project.path) end
  local key = machine_project.key(self.browsing.machine, project.path)
  if not core.open_project_in_same_window(key) then core.error("Cannot open %s", project.path); return false end
  self:close()
  return true
end

function MachineDialog:set_folder_error(message)
  self.missing_folder, self.create_button.visible = nil, false
  self.folder_error = message
  self.project_status.visible = message ~= nil
  self.project_status:set_text(message or "")
  core.redraw = true
end

-- Adds a folder of the Machine to its Projects and opens it. A folder that the Machine refuses keeps the Dialog open.
function MachineDialog:open_folder(path, create)
  local request = self.browsing
  local client = self.clients[request.machine]
  self:set_folder_error(nil)
  self.select_button.enabled = false
  client:request("projects.add", { path = path, create = create }, nil, function(err, result)
    if not self.owner or self.browsing ~= request then return end
    if typed_folder(self.project_filter:get_text()) ~= path then return end
    self.select_button.enabled = true
    if err then
      self:set_folder_error(err.message or err.code)
      if err.code == "not_a_folder" and not create then
        for _, feature in ipairs(client.features or {}) do
          if feature == "projects.add.create" then self.missing_folder, self.create_button.visible = path, true end
        end
      end
      return
    end
    if core.open_project_in_same_window(machine_project.key(request.machine, result.path)) then
      self:close()
    else
      self:set_folder_error("Cannot open " .. result.path)
    end
  end)
  return true
end

-- Forgets the selected Machine. With Full control, this PC also removes itself from the Machine's devices.
function MachineDialog:forget()
  local record = self.machine_list:selected_row()
  -- A Machine that dialed this PC has no record here. Its Work Permission ends on that Machine.
  if not record or record.reverse or not self.owner or self.owner.state ~= "ready" then return false end
  local client = self.clients[record.machine]
  local function done()
    MachineClient.forget(record.machine)
    self:refresh_machines()
    if self.page == "others" then self:show_page("others") end
  end
  self.owner:request("work.set", {machine = record.machine, on = false}, nil, function(err)
    if err then return core.error("Cannot forget Machine: %s", err.message or err.code) end
    if client and client.state == "ready" and client.level == "full" then
      client:request("devices.revoke", { device = record.device }, nil, done)
    else
      done()
    end
  end)
  return true
end

function MachineDialog:entered_code()
  return (self.code_field:get_text():gsub("%s", ""))
end

function MachineDialog:valid_code()
  return self:entered_code():match("^%d%d%d%d%d%d$") ~= nil
end

function MachineDialog:pair()
  local host, port = parse_address(self.address_field:get_text())
  local code = self:entered_code()
  if not self.pair_button.enabled or self.page ~= "pair" then return false end
  self.pairing, self.pair_error = true, nil
  local name = os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME") or "Anvil"
  core.log_quiet("Machines Dialog: pair with %s:%d", host, port)
  MachineClient.pair(host, port, code, name, function(err, path)
    self.pairing = false
    if not self.owner then return end
    if err then
      self.pair_error = err.message or err.code
    else
      self.address_field:set_text("")
      self.code_field:set_text("")
      self:refresh_machines(common.basename(path):match("^(%x+)%.json$"))
      if self.page == "pair" then self:show_page("others") end
    end
    self:update_buttons()
  end)
  self:update_buttons()
  return true
end

-- Enter in the address field moves to the code. Enter in the code field pairs. A focus change only keeps the text.
function MachineDialog:confirm()
  if self.focused == self.project_filter then return self:select_project() end
  -- Enter in the invite field moves to Allow, so a paste and Enter accepts nothing.
  if self.focused == self.invite_field then
    if self.allow_button.enabled then return self:focus(self.allow_button) end
    return false
  end
  if self.focused == self.address_field then
    if not self.address_field:submit() or not parse_address(self.address_field:get_text()) then return false end
    return self:focus(self.code_field)
  end
  if self.focused == self.code_field then
    if not self.code_field:submit() then return false end
    return self:pair()
  end
  return MachineDialog.super.confirm(self)
end

function MachineDialog:cancel()
  if self.page == "projects" or self.page == "pair" and self.pair_back.visible then
    self:show_page("others")
    return true
  end
  return MachineDialog.super.cancel(self)
end

function MachineDialog:perform(name)
  if name == "delete" then
    if self.focused == self.device_list then return self:revoke() end
    if self.focused == self.machine_list then return self:forget() end
    if self.focused == self.session_list then return self:end_session() end
  end
  return MachineDialog.super.perform(self, name)
end

function MachineDialog:on_close()
  if self.owner then self.owner:close() end
  self.owner = nil
  for _, client in pairs(self.clients) do client:close() end
  self.clients = {}
end

------------------------------------------------------------------------------------------------------------------
-- Drawing

-- One dot draws the state of each Machine row.
local row_dot = StatusDot {}

-- A row's name at the left, and `right_w` pixels kept free at the right.
local function draw_name(text, right_w, x, y, w, h)
  local font, m = ui.font(), ui.metrics()
  local name_w = w - 2 * m.pad_x - right_w - m.gap
  common.draw_text(font, style.dialog_text, ui.fit_text(font, text, name_w), "left", x + m.pad_x, y, name_w, h)
end

function MachineDialog:draw_session(device, x, y, w, h)
  local font, pad = ui.role_font("description"), ui.metrics().pad_x
  local text = device.work and "Controls this PC" or "You control it"
  local text_w = font:get_width(text)
  common.draw_text(font, style.dialog_text_muted, text, "right", x + w - pad - text_w, y, text_w, h)
  draw_name(device.work and invites.helper_name(tostring(device.name)) or tostring(device.name), text_w, x, y, w, h)
end

function MachineDialog:draw_device(device, x, y, w, h)
  local font, pad = ui.role_font("description"), ui.metrics().pad_x
  local level = device.work and "Work Permission" or device.level == "full" and LEVELS.full or LEVELS.view
  local level_w = font:get_width(level)
  common.draw_text(font, style.dialog_text_muted, level, "right", x + w - pad - level_w, y, level_w, h)
  draw_name(tostring(device.name or device.id), level_w, x, y, w, h)
end

function MachineDialog:draw_machine(record, x, y, w, h)
  local client = self.clients[record.machine]
  if client and client.state == "ready" then
    row_dot:set("success", "Online")
  elseif client and client.error then
    row_dot:set("neutral", "Offline")
  else
    row_dot:set("info", "Connecting")
  end
  local dot_w = row_dot:width()
  row_dot:place(x + w - ui.metrics().pad_x - dot_w, y, dot_w, h)
  row_dot:draw_node()
  draw_name(machine_label(record), dot_w, x, y, w, h)
end

-- The text of the Address row and its color.
function MachineDialog:access_text()
  local owner = self.owner
  if not (owner and owner.state == "ready") then
    if owner and owner.error then return owner.error, style.dialog_danger end
    return "Connecting to the Machine server", style.dialog_text_muted
  end
  if self.changing_access then return "Changing Tailscale", style.dialog_text_muted end
  local status = self.access
  if not status then return "Checking Tailscale", style.dialog_text_muted end
  if status.state == "on" then return self:shared_address() or "Shared on the tailnet", style.dialog_text end
  if status.state == "off" then return "Only this PC", style.dialog_text end
  if status.state == "missing" then
    return "Only this PC. Install Tailscale to reach it from other devices.", style.dialog_text_muted
  end
  if status.state == "disconnected" then return "Only this PC. Tailscale is not connected.", style.dialog_text_muted end
  return status.message or "Tailscale failed", style.dialog_danger
end

-- The text of the Local network row and its color.
function MachineDialog:lan_text()
  local lan = self.lan
  if self.changing_lan then return "Changing", style.dialog_text_muted end
  if not lan then return "", style.dialog_text_muted end
  if lan.error then return lan.error, style.dialog_danger end
  if lan.lan then return self:lan_address() or "Shared", style.dialog_text end
  return "Off", style.dialog_text
end

-- Update the address, the pairing code and its time, and the pairing state.
function MachineDialog:pairing_invite()
  local code = self:active_code()
  local tail, lan = self:shared_address(), self:lan_address()
  if not (code and code.pin and (tail or lan)) then return end
  local host, port = parse_address(tail or lan)
  if not host then return end
  return {anvil = 1, host = host, port = port, alternate = tail and lan and parse_address(lan), pin = code.pin, code = code.code}
end

function MachineDialog:update_status()
  if self.page == "pair" then
    local status = self.pairing and "Pairing…" or self.pair_error
    self.pair_status.visible = status ~= nil
    self.pair_status:set_text(status or "")
    self.pair_status.color = self.pair_error and style.dialog_danger or style.dialog_text_muted
  end
  if self.page ~= "this" then return end
  local text, color = self:access_text()
  local access = self.access_row.description
  access:set_text(text)
  access.color = color
  text, color = self:lan_text()
  self.lan_row.description:set_text(text)
  self.lan_row.description.color = color
  local code = self:active_code()
  local invite = self:pairing_invite()
  if not invite then
    self.qr.image, self.qr.key, self.qr.visible = nil, nil, false
  else
    local key = invite.host .. ":" .. invite.port .. "/" .. (invite.alternate or "") .. invite.pin .. invite.code
    if self.qr.key ~= key then
      local rows = require("machine").qr_rows(json.encode(invite))
      self.qr.image, self.qr.key, self.qr.visible = nil, key, rows ~= nil
      if rows then
        local side = (#rows + 8) * 4
        local image = require("canvas").new(side, side, {255,255,255,255}, true)
        for i, row in ipairs(rows) do
          for a, b in row:gmatch("()1+()") do image:draw_rect((a + 3) * 4, (i + 3) * 4, (b-a)*4, 4, {0,0,0,255}, true) end
        end
        image:render()
        self.qr.image, self.qr.side = image, side
      end
    end
  end
  self.code_row.visible = code ~= nil
  self.copy_code_button.visible = code ~= nil and code.code ~= nil
  self.code_button.label = code and code.code and "New Code" or "Create Pairing Code"
  if code and code.error then
    self.code_text.role = "body"
    self.code_text:set_text(code.error)
    self.code_text.color = style.dialog_danger
    self.code_timer:set_text("")
  elseif code then
    local left = math.max(0, math.ceil(code.expires - system.get_time()))
    self.code_text.role = "title"
    self.code_text:set_text(code.code:sub(1, 3) .. " " .. code.code:sub(4))
    self.code_text.color = nil
    self.code_timer:set_text(string.format("%s · %d:%02d", LEVELS[code.level] or "", math.floor(left / 60), left % 60))
  end
end

------------------------------------------------------------------------------------------------------------------
-- Module

local M = { Dialog = MachineDialog }

---Open the Dialog at the pairing form, the paired list, the invites, or the Projects of a known Machine.
---`invite` makes an invite at once. `accept` takes an invite from `text` or the clipboard into its field.
---@param options? { pair: boolean?, browse: boolean?, machine: string?, invites: boolean?, invite: boolean?, accept: boolean?, text: string? }
function M.open(options)
  options = options or {}
  local open = require("core.ui.dialog").current()
  local instance = (open and open:is(MachineDialog)) and open or MachineDialog()
  if options.pair then instance:show_page("pair") end
  if options.browse then instance:show_page("others") end
  if options.accept then
    local text = options.text or system.get_clipboard()
    local found = type(text) == "string" and invites.parse(text)
    if found then instance.invite_field:set_text(invites.format(found)) end
  end
  if options.invites or options.invite or options.accept then instance:show_page("invites") end
  local focus = options.accept and instance.invite_field or instance:page_focus()
  instance:open(focus)
  instance:focus(focus)
  if options.invite then
    -- The Dialog connects to this PC's server first.
    core.add_thread(function()
      while instance.owner and instance.owner.state ~= "ready" do coroutine.yield(0.05) end
      if not instance.owner then return end
      instance:update_buttons()
      instance:make_invite()
    end)
  end
  if options.machine then
    for index, record in ipairs(instance.machine_list.rows) do
      if record.machine == options.machine then instance.machine_list:select(index); instance:open_project(); break end
    end
  end
  return instance
end

return M
