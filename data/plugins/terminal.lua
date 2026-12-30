-- mod-version:3
-- Integrated Windows Terminal View.
local agent_icons = require "core.agent_icons"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local core = require "core"
local perf = require "core.perf"
local file_context = require "core.file_context"
local fs = require "core.fs"
local ime = require "core.ime"
local image_formats = require "core.image_formats"
local keymap = require "core.keymap"
local machine_project = require "core.machine_project"
local panes = require "core.panes"
local blocks = require "plugins.terminal.blocks"
local TerminalFind = require "plugins.terminal.find"
local style = require "core.style"
local tab = require "core.tab"
local system_link = require "core.system_link"
local location_list = require "core.file_location_list"
local text_capture = require "core.text_capture"
local text_poi_locations = require "core.text_poi_locations"
local theme_edits = require "core.theme_edits"
local View = require "core.view"
local view_icons = require "core.view_icons"

local M = {}
local native_override
local next_log_id = 0
local take_prepared_session

local PADDING = 6
local PASTE_CONFIRM_CHARACTERS = 5000
local LINK_TOOLTIP_DELAY = 0.4
-- How long a reconnect lasts before the View and its Tab say so. A local attach at startup takes less.
local RECONNECT_NOTICE_DELAY = 1
-- Seconds that a Pi launch waits: for Pi's first status, for a command in the shell, for the title and model after
-- the first status, and before the Pane shows a shell in which Pi has not drawn yet.
local PI_LAUNCH_LIMIT, PI_LAUNCH_IDLE, PI_LAUNCH_SETTLE, PI_LAUNCH_COVER = 30, 5, 3, 10

function M.cleanup_records(id)
  if PLATFORM ~= "Windows" then return end
  return require("core.worker_pool").system():submit {
    kind = "core.workers.terminal_sessions", priority = "background",
    payload = { userdir = USERDIR, id = id },
    on_result = function(message)
      core.log_quiet("Terminal Session record cleanup: removed=%d", message.payload.removed or 0)
    end,
    on_error = function(message) core.log_quiet("Terminal Session record cleanup failed: %s", tostring(message.error)) end,
  }
end

---@class config.plugins.terminal
local terminal_config = config.plugins.terminal
terminal_config.config_spec = {
  name = "Terminal",
  {
    label = "Prepare a Terminal",
    description = "Keep a spare after first use, in up to four recent Projects. Uses extra memory and runs the shell profile early.",
    path = "prepare_session",
    type = "toggle",
    default = terminal_config.prepare_session,
  },
  {
    label = "Prepare Pi",
    description = "Keep a spare after first use, in up to four recent Projects. Uses extra memory and runs Pi startup early.",
    path = "prepare_pi",
    type = "toggle",
    default = terminal_config.prepare_pi,
  },
  {
    label = "Open Pi in Conversation View",
    description = "Show new Pi sessions in Anvil’s GUI instead of the Terminal.",
    path = "open_pi_as_conversation",
    type = "toggle",
    default = terminal_config.open_pi_as_conversation,
  },
  {
    label = "Shell Command",
    description = "Command that starts new terminal sessions. Empty uses PowerShell.",
    path = "shell",
    type = "string",
    default = "",
  },
  {
    label = "Starting Directory",
    description = "Directory used when a command does not specify one.",
    path = "cwd_mode",
    type = "selection",
    default = "project",
    values = {
      { "Project", "project" },
      { "Active Buffer", "buffer" },
    },
  },
  {
    label = "Scrollback Lines",
    description = "Target number of physical output rows retained by new terminal sessions.",
    path = "scrollback_lines",
    type = "number",
    default = 10000,
    min = 1000,
    max = 100000,
  },
  {
    label = "Minimum Text Contrast",
    description = "Set text contrast for the active theme. Set 1 to keep program colors unchanged.",
    type = "button",
    on_click = "terminal:set_minimum_text_contrast",
  },
  {
    label = "Color Vividness",
    description = "Set corrected color intensity for the active theme, without reducing contrast.",
    type = "button",
    on_click = "terminal:set_color_vividness",
  },
}

local function buffer_path()
  for _, view in ipairs({ core.active_view, core.last_active_view }) do
    local path = view and view.buffer and view.buffer.abs_filename
    if path then return common.dirname(path) end
  end
end

local function terminal_native()
  if native_override then return native_override end
  if PLATFORM ~= "Windows" then return nil, "The Terminal View requires Windows." end
  local ok, native = pcall(require, "terminal_native")
  if not ok then return nil, tostring(native) end
  return native
end

local function rgb(view, value, fallback, alpha)
  if type(value) ~= "number" then return fallback end
  alpha = alpha or 255
  local key = value * 256 + alpha
  local color = view.color_cache[key]
  if color then return color end
  color = {
    math.floor(value / 0x10000) % 0x100,
    math.floor(value / 0x100) % 0x100,
    value % 0x100,
    alpha,
  }
  view.color_cache[key] = color
  return color
end

local function packed_color(color)
  return color[1] * 0x10000 + color[2] * 0x100 + color[3]
end

local function session_colors()
  local palette = {}
  for index, color in ipairs(style.terminal_palette) do
    palette[index] = packed_color(color)
  end
  return {
    foreground = packed_color(style.terminal_foreground),
    background = packed_color(style.terminal_background),
    cursor_color = packed_color(style.terminal_cursor),
    palette = palette,
    minimum_contrast = style.terminal_minimum_contrast,
    color_vividness = style.terminal_color_vividness,
    selection_background = packed_color(style.selection),
    selection_alpha = style.selection[4] or 255,
  }
end

local perf_scope_begin = perf.scope_begin
local perf_scope_end = perf.scope_end
local perf_detail = perf.add_detail
local perf_is_recording = perf.is_recording

local function project_path(mode)
  if mode == "buffer" then
    local path = buffer_path()
    if path then return path end
  end
  local project = core.root_project and core.root_project()
  return project and project.path or system.getcwd()
end

-- A new Terminal's starting folder. The Scratch Project's folder holds no work, so its Terminals start at home.
local function start_directory(mode)
  local path = project_path(mode)
  if core.is_scratch_project(path) then return HOME or path end
  return path
end

-- A View's host is the Machine where its session runs, when that is not the Project's Machine. It runs Pi, which
-- works on the Project's Machine through Remote Tools. See docs/pi-from-another-machine.md. Two hosts are possible:
-- this PC for a Project on another Machine, and another Machine for a Project on this PC. Returns the host or nil.
local function valid_host(host)
  if not machine_project.valid_id(host) then return nil end
  local own = machine_project.own_id()
  if fs.machine then return host == own and host or nil end
  return own and host ~= own and host or nil
end

-- One Client for each other Machine that hosts Views of this process. It uses the paired record, never a Reverse
-- Dial file: `pi.start` needs Full control. The Client reads the file again at each connect, so a new pairing works.
local host_clients, host_users = {}, {}
local function host_client(host)
  local client = host_clients[host]
  if not client or client.state == "closed" then
    client = require("core.machine_client").new(USERDIR .. PATHSEP .. "machines" .. PATHSEP .. host .. ".json", nil,
      {pinned = true, machine = host})
    host_clients[host] = client
  end
  return client
end

-- Each connection to a host holds its Client. After the last one ends, the Client closes when the final detach
-- had time to go out, unless a new connection holds it again.
local function release_host(host)
  host_users[host] = host_users[host] - 1
  if host_users[host] > 0 then return end
  core.add_thread(function()
    coroutine.yield(5)
    local client = host_clients[host]
    if host_users[host] == 0 and client then
      client:close()
      host_clients[host] = nil
    end
  end)
end

-- A shell on a Machine has `remote` folders. This PC cannot check them.
local function validated_terminal_directory(path, remote)
  if type(path) ~= "string" or path == "" or path:find("[%z%c]") then return nil end
  local local_path = path:match("^[A-Za-z]:[\\/]") ~= nil
    or path:match("^\\\\[^\\]+\\[^\\]+") ~= nil
  if not local_path then return nil end
  if remote then return path end
  local info = system.get_file_info(path)
  return info and info.type == "dir" and path or nil
end

local function terminal_pwd(snapshot, remote)
  local pwd = snapshot and snapshot.pwd
  if type(pwd) ~= "string" or pwd == "" then return nil end
  if pwd:find("[%z%c]") then return nil end
  -- ConEmu OSC 9;9 can wrap its filesystem path in double quotes.
  if pwd:sub(1, 1) == '"' and pwd:sub(-1) == '"' then
    pwd = pwd:sub(2, -2)
  end
  if pwd:match("^file://") then
    local authority, path = pwd:match("^file://([^/]*)(/.*)$")
    if not path then return nil end
    if authority and authority ~= "" and authority:lower() ~= "localhost" then
      pwd = "\\\\" .. authority .. path:gsub("/", "\\")
    else
      pwd = path
      if pwd:match("^/[A-Za-z]:") then pwd = pwd:sub(2) end
    end
    pwd = pwd:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  end
  if pwd == "" or pwd:find("[%z%c]") then return nil end
  return validated_terminal_directory(pwd, remote)
end

---@class plugins.terminal.view : core.view
local TerminalView = View:extend()
-- Programs write to a Terminal while the Fuzzy Searcher covers it.
TerminalView.draws_while_covered = true
TerminalView.view_icon = view_icons.register("terminal", view_icons.ui("t"))

function TerminalView:__tostring() return "TerminalView" end

function TerminalView:refresh_cell_metrics()
  local font = style.terminal_font or style.code_font
  local cell_width = math.max(1, font:get_width("M"))
  local native_cell_width = math.max(1, math.ceil(cell_width))
  local cell_height = math.max(1, math.ceil(font:get_height()))
  local changed = self.font ~= font or self.cell_width ~= cell_width
    or self.native_cell_width ~= native_cell_width
    or self.cell_height ~= cell_height
  if changed and self.cell_width then
    core.log_quiet(
      "Terminal session %d cell geometry changed: %.2fx%d -> %.2fx%d",
      self.log_id or 0, self.cell_width, self.cell_height, cell_width, cell_height
    )
  end
  self.font = font
  self.cell_width = cell_width
  self.native_cell_width = native_cell_width
  self.cell_height = cell_height
  return changed
end

local function sanitize_title(title)
  if type(title) ~= "string" then return nil end
  title = title:gsub("%c+", " "):gsub("%s+", " ")
    :gsub("^%s+", ""):gsub("%s+$", "")
  if title == "" then return nil end
  local parts, bytes = {}, 0
  for char in common.utf8_chars(title) do
    if bytes + #char > 200 then break end
    parts[#parts + 1] = char
    bytes = bytes + #char
  end
  return table.concat(parts)
end

local function session_record(id)
  if type(id) ~= "string" or #id ~= 32 or id:find("[^0-9a-f]") then
    return nil, "invalid session ID"
  end
  local path = USERDIR .. PATHSEP .. "terminal-sessions" .. PATHSEP .. id .. ".lua"
  local text, error = terminal_native().read_session_record(id)
  if not text then
    if error == 2 or error == 3 then return nil, "Saved Terminal Session record not found" end
    return nil, "Cannot read session record: " .. tostring(error)
  end
  if #text > 1024 * 1024 then return nil, "record exceeds the size limit" end
  local chunk, parse_error = load(text, "@" .. path, "t", {})
  if not chunk then return nil, parse_error end
  local ok, record = pcall(chunk)
  if not ok or type(record) ~= "table" or record.version ~= 1 or record.session_id ~= id
      or type(record.host_pid) ~= "number" or record.host_pid % 1 ~= 0
      or record.host_pid <= 0 or record.host_pid > 0xffffffff
      or type(record.host_creation_time) ~= "string" or #record.host_creation_time ~= 16
      or record.host_creation_time:find("[^0-9a-f]")
      or record.pipe_name ~= "\\\\.\\pipe\\anvil-terminal-" .. id
      or type(record.project_path) ~= "string" or type(record.cwd) ~= "string"
      or type(record.shell) ~= "string" or (record.status ~= "running" and record.status ~= "exited") then
    return nil, "invalid session record"
  end
  return record
end

-- The host owns its record. A separate marker keeps a closed Pane out of session discovery while
-- the normal End and revival paths keep its screen and Pi report, including on existing hosts.
local function closed_session_path(id)
  return USERDIR .. "/terminal-sessions/" .. id .. ".closed"
end

-- Anvil's agent preload reports the session file that a terminal's Pi writes.
-- A report counts only when the busy child wrote it, or that child's own child,
-- such as the Node process that an npm shim starts.
-- An older host could save a running Pi without its process. Its record still shows Pi's status, which ends
-- with Pi, so the report then counts without the process check.
local function agent_resume_report(record)
  local pid = record.interrupted_pid
  local identified = type(pid) == "number" and pid > 0
  if not identified and not (record.busy == true and record.agent_app == "pi") then return nil end
  local text = record.recovery_agent
  if text == nil or (not identified and text == "") then
    local file = io.open(USERDIR .. PATHSEP .. "terminal-sessions" .. PATHSEP .. record.session_id .. ".agent", "rb")
    if not file then return nil end
    text = file:read(65536) or ""
    file:close()
  end
  if type(text) ~= "string" then return nil end
  local report = {}
  for key, value in text:gmatch("([%w_]+)=([^\r\n]*)") do report[key] = value end
  if identified and tonumber(report.pid) ~= pid and tonumber(report.ppid) ~= pid then
    core.log_quiet("Terminal Session %s agent report is from another process: pid=%s ppid=%s child=%d",
      record.session_id, tostring(report.pid), tostring(report.ppid), pid)
    return nil
  end
  local session = report.session
  if not session or not (session:find("^[%x%-]+$") or session:find("%.jsonl$")) or not report.exe
      or session:find('[%z\r\n"]') or report.exe:find('[%z\r\n"]') or report.script and report.script:find('[%z\r\n"]') then
    core.log_quiet("Terminal Session %s agent report rejected", record.session_id)
    return nil
  end
  if not identified then
    core.log_quiet("Terminal Session %s record has no Pi process; resume from its report", record.session_id)
  end
  return report, session
end

function TerminalView:new(options, wait_for_pane)
  TerminalView.super.new(self)
  self.terminal_capture_owner = {}
  options = options or {}
  -- An attached session can contain work. A new Pi must stay until its command starts.
  self.input_used = options.session_id ~= nil or options.pi == true
  self.start_pi = options.pi == true and not options.session_id
  self.context = "workspace"
  self.terminal_view = true
  self.find = TerminalFind(self)
  self.scrollable = true
  self.cursor = "arrow"
  if fs.machine then
    -- The pointer or the output can move while a folder listing loads. Check the current cell again.
    self.link_lookup = { on_ready = function()
      local cell = self.hover_cell
      if self.session and cell then self:hover_point_at(cell.col, cell.row) end
    end }
  end
  self:refresh_cell_metrics()
  self.cols, self.rows = 80, 24
  self.color_cache = {}
  -- The Machine ID where the session runs. Without it, the session runs on the Project's Machine.
  self.host = valid_host(options.host)
  self.host_unavailable = options.host ~= nil and not self.host
  -- A host on another Machine runs the session there. Both hosts name the Project by its key.
  self.project_key = self.host and (machine_project.current
    or machine_project.key(machine_project.own_id(), project_path("project")))
  self.launch_options = {
    cwd = self.host and fs.machine and machine_project.work_folder(self.project_key)
      or options.cwd or start_directory(options.cwd_mode or terminal_config.cwd_mode),
    shell = options.shell or (not self.host and common.posix_machine and "") or terminal_config.shell,
  }
  self.session_id = options.session_id
  self.shared_id = options.shared_id
  self.minimum_contrast = style.terminal_minimum_contrast
  self.color_vividness = style.terminal_color_vividness
  next_log_id = next_log_id + 1
  self.log_id = next_log_id
  if self.host_unavailable then
    self.host = options.host
    self.state, self.running, self.launch_error = "failed", false, "Saved Terminal host is unavailable"
    return
  end
  if self.start_pi then self:begin_pi_launch() end
  -- Placement can wait for a Close decision. Cancel must not start a shell or take a prepared session.
  if wait_for_pane then self.pending_launch = options else self:start_session(options) end
end

function TerminalView:on_pane_claimed()
  local options = self.pending_launch
  if not options then return end
  self.pending_launch = nil
  self:start_session(options)
end

function TerminalView:start_session(options)
  self.host_client = self.host and not fs.machine and host_client(self.host) or nil
  -- A new session counts its attachments from the start.
  self.state, self.attach_count = "new", nil
  core.log_quiet("Terminal session %d start requested: shell=%s cwd=%s",
    self.log_id, self.launch_options.shell ~= "" and "custom" or "default",
    self.launch_options.cwd)

  local native, load_error = terminal_native()
  if not native then
    self.state = "failed"
    self.running = false
    self.launch_error = tostring(load_error or "The native terminal is unavailable.")
    core.log_quiet("Terminal session %d start failed: %s", self.log_id, self.launch_error)
    return
  end
  local native_options = session_colors()
  native_options.cols, native_options.rows = self.cols, self.rows
  native_options.cell_width, native_options.cell_height = self.native_cell_width, self.cell_height
  native_options.cwd, native_options.shell = self.launch_options.cwd, self.launch_options.shell
  native_options.scrollback_lines = terminal_config.scrollback_lines
  native_options.project_path = self:record_project_path()
  local record, record_error
  if options.session_id and not self:shell_machine() then
    record, record_error = session_record(options.session_id)
    -- A new shell would replace the saved identity and lose its Snooze.
    if not record then
      self.state, self.running, self.launch_error = "failed", false, record_error
      core.log_quiet("Terminal Session %s restore failed: %s", tostring(options.session_id), record_error)
      return
    end
    if options.snooze_until and options.snooze_until > os.time() then
      self.restore_snooze = options.snooze_until
    end
    local closed_path = closed_session_path(record.session_id)
    -- An unloaded session can come back while its old host still stops.
    if self.unloading then self.unloading, native_options.wait_for_exit = nil, true end
    if system.get_file_info(closed_path) then
      -- End runs on a worker. Reopen must not attach to the shell that it is still stopping.
      native_options.wait_for_exit = true
      os.remove(closed_path)
      require("core.pane_report").set_session_closed(record.session_id, false)
      core.log_quiet("Terminal Session %s restore waits for its ended host", record.session_id)
    end
    -- Only hosts that write `movable` accept a new Project. Others drop the connection.
    self.record_project = record.movable and record.project_path or nil
    native_options.cols, native_options.rows = nil, nil
    native_options.session_id = record.session_id
    native_options.resume_pending = record.resume_pending
    native_options.pane_attach = record.pane_attach
    if record.pane_identity then native_options.shared_id = self.shared_id end
    native_options.host_pid = record.host_pid
    native_options.host_creation_time = record.host_creation_time
    native_options.pipe_name = record.pipe_name
  end
  local session, pi_command_sent
  self.pane_identity = not record or record.pane_identity
  if not options.session_id and not fs.machine and not self.host then
    session, pi_command_sent = take_prepared_session(native_options, options.pi)
  end
  if pi_command_sent then self.start_pi = nil end
  local start_error, transport_error
  if self:shell_machine() then
    session, start_error = self:new_remote_session(native_options, options.session_id, options.restore)
  elseif not session then
    session, start_error, transport_error = native.new(native_options)
    if session and record and record.resume_pending then self:restore_interrupted_command(record) end
  end
  -- Only a proven host exit permits revival under the saved ID.
  if record and not session and transport_error == 1067 then
    -- A Workspace Terminal whose host ended revives when its Pane shows, so a start does not run every saved shell.
    if self.restore_snooze or options.restore == "workspace" then
      self:defer_session(record)
      return
    end
    core.log_quiet("Terminal Session %s attach rejected: %s", record.session_id, tostring(start_error))
    native_options.session_id, native_options.host_pid = nil, nil
    native_options.host_creation_time, native_options.pipe_name = nil, nil
    -- A View whose host is this PC starts again in its work folder, not in the shell's last folder.
    native_options.cwd = not self.host and validated_terminal_directory(record.cwd) or self.launch_options.cwd
    self.launch_options.cwd = native_options.cwd
    native_options.revive_session_id = record.session_id
    native_options.cols, native_options.rows = self.cols, self.rows
    native_options.project_path = record.project_path
    self.record_project = record.project_path
    self:restore_interrupted_command(record)
    core.log_quiet("Terminal Session %s revival requested from disk", record.session_id)
    session, start_error = native.new(native_options)
  end
  if not session then
    self.state = "failed"
    self.running = false
    self.launch_error = tostring(start_error or "Could not start the terminal.")
    self.theme_generation = core.color_theme_generation or 0
    core.log_quiet("Terminal session %d start failed: %s", self.log_id, self.launch_error)
    return
  end
  -- A View with a host runs Pi. A new shell, also one that replaces its session on this PC, starts Pi again.
  local attached = native_options.session_id or self.host_client and options.session_id
  if self.host and not attached and not native_options.revive_session_id then
    self.start_pi = true
    if not self.pi_launch then self:begin_pi_launch() end
  end
  self.session = session
  self.existing_host = native_options.session_id ~= nil or (self:shell_machine() ~= nil and options.session_id ~= nil)
  -- A revived session keeps the activity time its host recorded.
  self.activity = record and tonumber(record.activity) or os.time()
  local attaching = session:stats().attach_count == 0
  if not attaching then self:log_session_attach() end
  self.snapshot = session:snapshot()
  self.theme_generation = core.color_theme_generation or 0
  self.state = attaching and "reconnecting" or "running"
  self.running = self.state == "running"
  core.log_quiet("Terminal session %d started: cwd=%s cols=%d rows=%d minimum contrast=%g vividness=%g",
    self.log_id, self.launch_options.cwd, self.cols, self.rows,
    self.minimum_contrast, self.color_vividness)
  core.log_quiet("Terminal session %d renders Block Elements from cell geometry", self.log_id)
end

-- The Machine Client that runs this View's shell, or nil when the shell runs on this PC.
function TerminalView:shell_machine()
  if not self.host then return fs.machine end
  return self.host_client
end

-- The Project in the session record. A View whose host is not the Project's Machine names it by its key, so the
-- record and Pi keep the Project's Machine.
function TerminalView:record_project_path()
  return self.project_key or project_path("project")
end

-- Anvil shows a Pi that it starts as one starting Pi until Pi is ready. The shell, the command and Pi's first
-- reports arrive one by one, and each would change the Tab. `title` and `model` are what Pi is expected to report.
-- `resume` keeps the restored screen in view and marks a Pi that has a conversation.
function TerminalView:begin_pi_launch(title, model, resume)
  title = sanitize_title(title)
  if not title or title == "" then
    -- Pi's own title for a new conversation.
    local folder = (self.project_key or self.launch_options.cwd):match("[^/\\]+$")
    title = folder and "\u{03C0} - " .. folder or "\u{03C0}"
  end
  local launch = {title = title, model = model, fresh = not resume, covered = not resume, began = system.get_time()}
  self.pi_launch = launch
  -- A launch can end without output from the shell, or while its Pane is hidden.
  core.add_thread(function()
    while self.pi_launch == launch do
      self:update_pi_launch()
      coroutine.yield(0.1)
    end
  end)
  core.redraw = true
end

function TerminalView:end_pi_launch(reason)
  if not self.pi_launch then return end
  self.pi_launch = nil
  core.log_quiet("Terminal session %d Pi launch ended: %s", self.log_id, reason)
  core.redraw = true
end

-- The Pi launch that this View waits for, or nil.
function TerminalView:launching_pi()
  local state = self.state
  if state == nil or state == "new" or state == "reconnecting" or state == "running" then return self.pi_launch end
end

function TerminalView:uncover_pi_launch()
  if not self.pi_launch or not self.pi_launch.covered then return end
  self.pi_launch.covered = false
  core.redraw = true
end

function TerminalView:update_pi_launch()
  if not self.pi_launch then return end
  local launch, now = self:launching_pi(), system.get_time()
  if not launch then return self:end_pi_launch(self.state) end
  if self.state ~= "running" then return end
  launch.running = launch.running or now
  -- The ownership check decides first whether Pi resumes here.
  local waiting = self.agent_resume_command or self.agent_resume_session
  if self.agent_app == "pi" and self.agent_state and (self.busy == true or not waiting) then
    -- Pi can ask a question before it starts, such as whether to trust the Project.
    launch.blocked = self.agent_state == "blocked"
    if launch.blocked then
      launch.running, launch.reported = now, nil
      return self:uncover_pi_launch()
    end
    launch.reported = launch.reported or now
    local title = self.snapshot and self.snapshot.title or ""
    -- Without Anvil's Pi extension no model arrives, and an extension can set any title.
    if self.agent_model and title:find("\u{03C0}", 1, true) or now - launch.reported >= PI_LAUNCH_SETTLE then
      return self:end_pi_launch("ready")
    end
  end
  launch.idle = self.busy == false and not waiting and not launch.reported and (launch.idle or now) or nil
  if launch.idle and now - launch.idle >= PI_LAUNCH_IDLE then return self:end_pi_launch("the shell is idle") end
  if now - launch.running >= PI_LAUNCH_LIMIT then return self:end_pi_launch("Pi reported no status") end
  -- Pi hides the terminal cursor when it draws. It sets its title later.
  local cursor = self.snapshot and self.snapshot.cursor
  if (self.busy or launch.reported) and cursor and cursor.visible == false
      or now - launch.running >= PI_LAUNCH_COVER then
    self:uncover_pi_launch()
  end
end

-- Covers the shell with Pi's mark, which fades in and pulses slowly. A Pi that starts at once shows no mark.
function TerminalView:draw_pi_launch(launch)
  local opacity = 0.7
  if config.transitions then
    local age = system.get_time() - launch.began - 0.15
    if age <= 0 then return end
    opacity = math.min(1, age / 0.25) * (0.55 + 0.15 * math.cos(age * math.pi * 2 / 1.8))
  end
  local size = math.floor(math.min(48 * SCALE, self.size.x / 3, self.size.y / 3))
  if size < 1 then return end
  renderer.push_transform(0, 0, 1, opacity)
  agent_icons.draw_mark("pi", self.position.x + (self.size.x - size) / 2,
    self.position.y + (self.size.y - size) / 2, size)
  renderer.pop_transform()
end

local function terminal_title(self)
  local launch = self:launching_pi()
  if launch then return launch.title end
  local title = self.deferred_title or sanitize_title(self.snapshot and self.snapshot.title)
  if self.state == "failed" then
    return title and title ~= "" and string.format("%s (failed)", title)
      or "Terminal (failed)"
  elseif self.state == "exited" then
    local status = self.exit_code ~= nil and string.format("exit %d", self.exit_code) or "exited"
    return title and title ~= "" and string.format("%s (%s)", title, status)
      or string.format("Terminal (%s)", status)
  end
  return title and title ~= "" and title or "Terminal"
end

function TerminalView:get_name()
  local title = terminal_title(self)
  if self.host_unavailable then return title end
  if not self.host then return title end
  if self.host_client then return title .. " · Runs on " .. machine_project.tag(self.host) end
  -- This Pi can reach both PCs.
  return title .. " · My PC → " .. machine_project.tag(machine_project.parse(self:record_project_path()))
end

---@class plugins.terminal.text_capture_view : core.textview
local TerminalTextCaptureView = text_capture.View:extend()

TerminalView.remote_poi_source_capable = true
TerminalTextCaptureView.remote_poi_source_capable = true

function TerminalTextCaptureView:__tostring() return "TerminalTextCaptureView" end

local function terminal_capture_font(view, span)
  if span.bold and span.italic then
    return style.terminal_bold_italic_font or view:get_font()
  end
  if span.bold then return style.terminal_bold_font or view:get_font() end
  if span.italic then return style.terminal_italic_font or view:get_font() end
  return view:get_font()
end

local terminal_capture_style_provider = {}

local function terminal_capture_fragment(view, span, text, col1, col2, link)
  return {
    source_col1 = col1,
    source_col2 = col2,
    text = text:sub(col1, col2 - 1),
    color = rgb(
      view, span.fg, view.terminal_foreground or style.text,
      span.alpha or (span.faint and 140 or 255)
    ),
    background = span.background and rgb(
      view, span.background, view.terminal_background or style.background
    ) or nil,
    background_full_height = span.background ~= nil,
    font = terminal_capture_font(view, span),
    underline = span.underline and span.underline ~= 0,
    strikethrough = span.strikethrough == true,
    -- A link gets the hand cursor and the hover background of other clickable text.
    cursor = link and "hand" or nil,
    hover_group = link and link.hover_group or nil,
    capture_link = link,
  }
end

function terminal_capture_style_provider:render_line(view, line, context)
  local text = context.source_text
  local spans = view.terminal_capture_styles[line]
  local links = view:line_links(line)
  if type(spans) ~= "table" or #spans == 0 then
    if #links == 0 then return nil end
    spans = { { col1 = 1, col2 = #text + 1 } }
  end
  local fragments = {}
  local link_index = 1
  for _, span in ipairs(spans) do
    local col1 = common.clamp(math.floor(span.col1 or 1), 1, #text + 1)
    local col2 = common.clamp(math.floor(span.col2 or col1), col1, #text + 1)
    -- Links split the style runs, so each fragment is all link or no link.
    while col1 < col2 do
      while links[link_index] and links[link_index].col2 <= col1 do link_index = link_index + 1 end
      local link = links[link_index]
      local stop, current = col2, nil
      if link and link.col <= col1 then
        stop, current = math.min(col2, link.col2), link
      elseif link and link.col < col2 then
        stop = link.col
      end
      fragments[#fragments + 1] = terminal_capture_fragment(view, span, text, col1, stop, current)
      col1 = stop
    end
  end
  return #fragments > 0 and { fragments = fragments } or nil
end

function TerminalTextCaptureView:new(source, capture)
  local terminal_title = sanitize_title(capture.title)
    or source and source.get_name and source:get_name()
    or "Terminal"
  capture = {
    text = tostring(capture.text or ""),
    cursor_line = capture.cursor_line,
    cursor_col = capture.cursor_col,
    viewport_line = capture.viewport_line,
    foreground = capture.foreground,
    background = capture.background,
    styles = capture.styles or {},
    links = capture.links or {},
    title = terminal_title,
    root = capture.root or source and source:get_cwd(),
    -- Links of a Terminal on this PC name this PC's files, which a Project on another Machine cannot open.
    host = capture.host or source and source.host,
  }
  self.host = capture.host
  TerminalTextCaptureView.super.new(self, {
    text = capture.text,
    title = terminal_title,
    display_name = "Terminal Text",
    cursor_line = capture.cursor_line,
    cursor_col = capture.cursor_col,
    viewport_line = capture.viewport_line,
    font = "terminal_font",
    show_line_numbers = false,
    wrapping = false,
    read_only_reason = "Terminal text captures are read-only",
  })
  self.terminal_text_capture = true
  self.terminal_capture_owner = source and source.terminal_capture_owner
  self.terminal_title = terminal_title
  self.terminal_capture = capture
  self.color_cache = {}
  self.terminal_foreground = rgb(self, capture.foreground, style.text)
  self.terminal_background = rgb(self, capture.background, style.background)
  self.terminal_capture_styles = capture.styles or {}
  self.capture_links = {}
  self.gutter_padding = PADDING
  self:add_line_render_provider(
    "terminal-text-capture-styles", terminal_capture_style_provider
  )
  local line, col = self.buffer:get_selection()
  self.last_line1, self.last_col1 = line, col
  self.last_line2, self.last_col2 = line, col
  local viewport_line = common.clamp(
    math.floor(tonumber(capture.viewport_line) or 1), 1, #self.buffer.lines
  )
  self.scroll.y = (viewport_line - 1) * self:get_line_height()
  self.scroll.to.y = self.scroll.y
  core.log_quiet(
    "Terminal text capture opened: lines=%d cursor=%d:%d viewport=%d",
    #self.buffer.lines, line, col, viewport_line
  )
  -- File locations are links too, so find them at once.
  self:prepare_points_of_interest()
end

function TerminalTextCaptureView:use_remote_poi_source()
  return require("core.poi").set_remote_source(self)
end

-- Without `on_ready`, the scan only makes the file locations into links, so a failure is quiet.
function TerminalTextCaptureView:prepare_points_of_interest(on_ready)
  -- The files of a hosted Terminal are on its host, not in this Project.
  if self.host then self.text_capture_data.file_locations = self.text_capture_data.file_locations or {} end
  if self.text_capture_data.file_locations then
    if on_ready then on_ready(true) end
    return
  end
  if self.poi_scan then self.poi_scan.on_ready = on_ready or self.poi_scan.on_ready return end
  local request = { on_ready = on_ready, pool = require("core.worker_pool").system() }
  self.poi_scan = request
  local function failed(reason)
    if self.poi_scan ~= request then return end
    self.poi_scan = nil
    if not request.on_ready then
      core.log_quiet("Terminal file location scan failed: %s", tostring(reason))
      return
    end
    core.warn("Could not read Terminal file locations: %s", tostring(reason))
    request.on_ready(false)
  end
  local handle, err = require("core.command_locations").submit(request.pool, {
    text = self.terminal_capture.text,
    root = self.terminal_capture.root,
    is_stale = function() return self.textview_closed or self.poi_scan ~= request end,
    on_done = function(_, points)
      if self.poi_scan ~= request or self.textview_closed then return end
      self.poi_scan = nil
      self:set_file_locations(points)
      core.log_quiet("Terminal file locations ready: lines=%d locations=%d",
        #self.buffer.lines, location_list.count(points))
      if request.on_ready then request.on_ready(true) end
    end,
    on_failed = failed,
    on_cancelled = function() if self.poi_scan == request then self.poi_scan = nil end end,
    on_stale = function() if self.poi_scan == request then self.poi_scan = nil end end,
  })
  request.handle = handle
  if not handle then failed(err) end
end

function TerminalTextCaptureView:on_close()
  if self.link_client then release_host(self.host); self.link_client = nil end
  local request = self.poi_scan
  self.poi_scan = nil
  if request and request.handle then request.pool:cancel(request.handle) end
  TerminalTextCaptureView.super.on_close(self)
end

function TerminalTextCaptureView:draw_background(color)
  return View.draw_background(self, self.terminal_background or color)
end

function TerminalTextCaptureView:get_name()
  return string.format("Terminal Text — %s", self.terminal_title or "Terminal")
end

function TerminalTextCaptureView:get_line_height()
  return math.max(1, math.ceil(self:get_font():get_height()))
end

function TerminalTextCaptureView:get_content_offset()
  local x, y = TerminalTextCaptureView.super.get_content_offset(self)
  return x, y + PADDING - style.padding.y
end

function TerminalTextCaptureView:scroll_to_make_visible(line, col, instant, opts)
  local opening_context = not self.normal_scroll_context
  local previous_y = self.scroll.to.y
  if opening_context then
    -- Keep the captured screen until navigation scrolls through its top margin.
    -- The caret still scrolls into view when it crosses the bottom edge.
    opts = common.merge({}, opts or {})
    opts.bottom_context_lines = 0
  end
  TerminalTextCaptureView.super.scroll_to_make_visible(self, line, col, instant, opts)
  if opening_context and self.scroll.to.y < previous_y then
    self.normal_scroll_context = true
    core.log_quiet("Terminal text capture enabled normal scroll context after upward navigation")
  end
end

function TerminalTextCaptureView:duplicate()
  local line, col = self.buffer:get_selection()
  local capture = {
    text = self.terminal_capture.text,
    cursor_line = line,
    cursor_col = col,
    viewport_line = math.floor(self.scroll.y / self:get_line_height()) + 1,
    foreground = self.terminal_capture.foreground,
    background = self.terminal_capture.background,
    styles = self.terminal_capture.styles,
    links = self.terminal_capture.links,
    title = self.terminal_title,
    root = self.terminal_capture.root,
    host = self.terminal_capture.host,
  }
  local duplicate = TerminalTextCaptureView(nil, capture)
  duplicate.normal_scroll_context = self.normal_scroll_context
  duplicate.scroll.x, duplicate.scroll.y = self.scroll.x, self.scroll.y
  duplicate.scroll.to.x, duplicate.scroll.to.y = self.scroll.to.x, self.scroll.to.y
  return duplicate
end

---A local directory for display or comparison only. Do not stat a Terminal's path during drawing.
function TerminalView:reported_local_directory()
  if not self:shell_machine() then return terminal_pwd(self.snapshot, true) or self.launch_options.cwd end
end

function TerminalView:get_cwd()
  -- This PC's folders can have the spelling of the other Machine's folders, which this process guards.
  if self.host then return self.launch_options.cwd end
  local remote = self:shell_machine() ~= nil
  local validated = terminal_pwd(self.snapshot, remote)
  local reported = self.snapshot and self.snapshot.pwd
  if not validated and reported and reported ~= "" and reported ~= self.invalid_reported_directory then
    self.invalid_reported_directory = reported
    core.log_quiet("Terminal session %d ignored an unusable reported directory", self.log_id)
  end
  return validated
    or validated_terminal_directory(self.launch_options.cwd, remote)
    or validated_terminal_directory(project_path("project"), remote)
    or system.getcwd()
end

-- A blank Pi waits at its prompt with no conversation. Pi gets a conversation when it runs a turn or Anvil resumes a
-- saved one, and loses it when its process ends. Anvil cannot see what a Pi on an existing host did before, so that Pi
-- counts as one with a conversation until it ends.
function TerminalView:has_blank_pi()
  local launch = self:launching_pi()
  if launch then return launch.fresh end
  return self.agent_app == "pi" and self.agent_state == "idle"
    and (self.pi_conversation == false or self.pi_conversation == nil and not self.existing_host)
end

-- A busy Terminal keeps its Pane; a blank Pi does not. An existing host can run a command, such as Pi, before its
-- first busy report, so until then it counts as busy, as for a close. Another new Pi is a second Pi, not a
-- replacement, so it never takes the Pane of a blank Pi.
function TerminalView:can_open_view(view)
  local blank = self:has_blank_pi()
  if blank and view.pi_launch then return false end
  local busy = (self.busy == true or self:launching_pi() ~= nil) and not blank
    or self.busy == nil and self.existing_host
  return not busy or view.terminal_capture_owner == self.terminal_capture_owner
end

function TerminalView:is_disposable(next_view)
  return self.busy ~= true and not self.input_used
    and (not next_view or next_view.terminal_capture_owner ~= self.terminal_capture_owner)
    and (self.state == "new" or self.state == "reconnecting"
    or self.state == "running")
end

function TerminalView:mark_input_used()
  if self.input_used then return end
  self.input_used = true
  core.log_quiet("Terminal session %d retained after input", self.log_id)
end

function TerminalView:write_input(text, resume_agent)
  if not self.session or not text or text == "" then return false end
  local sent
  if resume_agent then sent = self.session:resume_agent(text) else sent = self.session:write(text) end
  if sent then self:mark_input_used() end
  return sent
end

function TerminalView:send_mouse(...)
  local sent, encoded = self.session:mouse(...)
  if sent and encoded then
    self:mark_input_used()
    self.mouse_reported = true
  end
  return sent, encoded
end

local NO_MODIFIERS = {}

-- A program keeps its hover until it gets a mouse report from elsewhere. Tell it once that the pointer left its
-- screen. While a button is down, the program still gets the drag and the release.
function TerminalView:report_mouse_left()
  if not self.mouse_reported or self.mouse_button or not self.session then return end
  self.mouse_reported = nil
  self.session:mouse("leave", "", 0, 0, NO_MODIFIERS)
end

function TerminalView:get_state()
  return {
    cwd = self:get_cwd(),
    shell = self.launch_options.shell,
    session_id = self.session_id,
    host = self.host,
  }
end

function TerminalView:duplicate()
  return TerminalView({
    cwd = self:get_cwd(),
    shell = self.launch_options.shell,
    host = self.host,
  }, true)
end

function TerminalTextCaptureView:get_module() return "plugins.terminal" end

function TerminalTextCaptureView:get_state()
  local capture = common.merge({}, self.terminal_capture)
  capture.cursor_line, capture.cursor_col = self.buffer:get_selection()
  capture.viewport_line = math.floor(self.scroll.y / self:get_line_height()) + 1
  return { kind = "text_capture", capture = capture }
end

function TerminalView.from_state(state, snooze_until, source, shared_id)
  if type(state) ~= "table" then return nil end
  if state.kind == "text_capture" then return TerminalTextCaptureView(nil, state.capture) end
  local view = TerminalView { cwd = state.cwd, shell = state.shell, session_id = state.session_id, host = state.host,
    restore = type(snooze_until) == "table" and snooze_until.transfer and "transfer" or source or true,
    shared_id = shared_id, snooze_until = type(snooze_until) == "number" and snooze_until or nil }
  view.input_used = true
  return view
end

function TerminalView:defer_session(record)
  self.state, self.running, self.pi_launch = "deferred", false, nil
  self.activity = tonumber(record.activity)
  self.deferred_title = sanitize_title(record.title)
  -- The Tab keeps the ended agent's icon and result.
  local function text(value) return type(value) == "string" and value ~= "" and value or nil end
  self.agent_app, self.agent_state = text(record.agent_app), text(record.agent_state)
  self.agent_model, self.agent_since = text(record.agent_model), tonumber(record.agent_since)
  core.log_quiet("Terminal Session %s waits for its Pane to show before revival", self.session_id)
end

function TerminalView:resume_deferred_session()
  self.restore_snooze, self.unloaded_in_view, self.pi_stopped = nil, nil, nil
  if self.state ~= "deferred" then return end
  self.deferred_title, self.agent_since = nil, nil
  self:start_session {session_id = self.session_id, restore = true}
end

function TerminalView:can_discard_from_history()
  return (self.session == nil and self.state ~= "deferred") or self.state == "exited" or self.state == "failed"
end

function TerminalView:create_session()
  if self.host_unavailable then return false, self.launch_error end
  local native, load_error = terminal_native()
  if not native then return false, load_error end
  local native_options = session_colors()
  native_options.cols, native_options.rows = self.cols, self.rows
  native_options.cell_width, native_options.cell_height = self.native_cell_width, self.cell_height
  native_options.cwd, native_options.shell = self.launch_options.cwd, self.launch_options.shell
  native_options.scrollback_lines = terminal_config.scrollback_lines
  native_options.project_path = self:record_project_path()
  local session, start_error
  if self:shell_machine() then
    session, start_error = self:new_remote_session(native_options)
  else
    session, start_error = native.new(native_options)
  end
  if not session then return false, start_error or "Could not start the terminal." end
  return session
end

-- A Project on a Machine runs its shells there (`core.machine_terminal`). Its sessions have no record on this PC.
-- A nil `id` starts a new shell in `options.cwd`. With `restore`, an `id` that the Machine no longer has does too.
function TerminalView:new_remote_session(options, id, restore)
  local start = (not id or restore and restore ~= "transfer") and {project = options.project_path, cwd = options.cwd,
    shell = options.shell or "", scrollback_lines = options.scrollback_lines} or nil
  -- A host on another Machine starts Pi's shell in its work folder. A lost session does not start again there,
  -- because the new shell would have no Pi.
  if self.host_client then
    start = not id and start or nil
    if start then start.method, start.cwd = "pi.start", nil end
  end
  -- The paths name the Machine's folders. Only the Machine uses them.
  if id then options.cols, options.rows = nil, nil end
  options.remote, options.project_path, options.cwd, options.shell = true, nil, nil, nil
  local session, err = terminal_native().new(options)
  if not session then return nil, err end
  self.machine = true
  local host = self.host_client and self.host
  if host then
    self.host_client = host_client(host)
    host_users[host] = (host_users[host] or 0) + 1
  end
  self.remote = require("core.machine_terminal").connect(self:shell_machine(), session, id, start,
    restore == "workspace", self.shared_id)
  if host then self.remote.on_finish = function() release_host(host) end end
  core.log_quiet("Terminal session %d connects through its Machine: id=%s", self.log_id, tostring(id))
  return session
end

-- What the View says while it waits for its host or Machine, or nil. The session drops input until it attaches
-- again, so the View must not look live.
function TerminalView:connection_notice()
  local since = self.reconnecting_since
  if self.state ~= "reconnecting" or not since or system.get_time() - since < RECONNECT_NOTICE_DELAY then
    return nil
  end
  local client = self.remote and self.remote.client
  if not client then return "Reconnecting" end
  local tag = machine_project.tag(client.machine or self.host or machine_project.parse(machine_project.current))
  -- The View draws the notice in each frame. Keep one string for each Machine name.
  if self.notice_tag ~= tag then self.notice_tag, self.notice_text = tag, "Reconnecting to " .. tag end
  return self.notice_text
end

-- Dims the last screen and shows the notice in its middle.
function TerminalView:draw_connection_notice(notice, background)
  local x, y, w, h = self.position.x, self.position.y, self.size.x, self.size.y
  local veil = self.notice_veil or {}
  self.notice_veil = veil
  veil[1], veil[2], veil[3], veil[4] = background[1], background[2], background[3], 210
  renderer.draw_rect(x, y, w, h, veil)
  local font = style.font
  renderer.draw_text(font, notice, x + math.floor((w - font:get_width(notice)) / 2),
    y + math.floor((h - font:get_height()) / 2), style.text)
end

-- The Machine has no such session, or it did not start the shell.
function TerminalView:end_remote_session(status)
  local err, gone = self.remote.error, self.remote.gone
  core.log_quiet("Terminal Session %s ended on its Machine: %s", tostring(self.session_id), err)
  self.session:close()
  self.session, self.remote, self.running = nil, nil, false
  core.redraw = true
  if not gone then
    self.state, self.launch_error, self.snapshot = "failed", err, nil
    return
  end
  -- The shell ended while this PC was away. A live View leaves its Pane, as after an exit. A View from the
  -- Workspace that never attached also closes an otherwise empty Pane.
  self.state = "exited"
  local pane = panes.pane_for_view(self)
  if pane then
    panes.close_view(pane, { view = self, force = true, keep_pane = (status.attach_count or 0) > 0,
      focus = core.active_view == self })
  end
end

function TerminalView:log_session_attach()
  local stats = self.session:stats()
  -- WELCOME reports the host grid. This View has not sent its layout on the new connection yet.
  self.session_cell_width = nil
  self.session_id = stats.session_id
  self.attach_count = stats.attach_count
  if core.request_workspace_save then core.request_workspace_save("terminal attach") end
  core.log_quiet("Terminal session %d attached: host=%d shell=%d replay=%d bytes",
    self.log_id, stats.host_pid, stats.shell_pid, stats.replay_bytes)
  self:claim_session()
  -- Programs in a Machine's shell reach the Machine's Anvil, not this one.
  if not self.machine then require("core.control_runtime").observe(self) end
end

-- A View that attaches to a session of another Project claims the session for its own Project. A Pane that
-- moves to another Project does this.
function TerminalView:claim_session()
  local owner, project = self.record_project, self:record_project_path()
  self.record_project = nil
  if not owner or common.path_equals(owner, project) then return end
  local sent = self.session:set_project(project)
  core.log_quiet("Terminal Session %s claimed for %s from %s: %s",
    tostring(self.session_id), project, owner, sent and "sent" or "failed")
end

function TerminalView:adopt_session(session)
  self.session = session
  self.existing_host = false
  self.pi_conversation = nil
  self.activity = self.activity or os.time()
  local attaching = session:stats().attach_count == 0
  if not attaching then self:log_session_attach() end
  self.snapshot = session:snapshot()
  self.theme_generation = core.color_theme_generation or 0
  self.minimum_contrast = style.terminal_minimum_contrast
  self.color_vividness = style.terminal_color_vividness
  self.state = attaching and "reconnecting" or "running"
  self.running = not attaching
  self.exit_code = nil
  self.reported_error = nil
  self.launch_error = nil
  self.status_revision = nil
  self.key_owners = {}
  self.text_owner = nil
  self.pending_key_releases = {}
  self.composition = nil
  self.focused = nil
  self:sync_focus()
  core.redraw = true
end

-- Runs a process command line, such as an agent resume command, in the shell.
function TerminalView:run_command_line(text, resume_agent)
  if self.state ~= "running" or not self.session or type(text) ~= "string" or
      text == "" or #text > 16384 or text:find("[%z\r\n]") then return false end
  local shell = (self.launch_options.shell or ""):lower()
  if shell == "" or shell:find("powershell", 1, true) or shell:find("pwsh", 1, true) then
    local exe, args = text:match('^%s*"([^"]+)"%s*(.*)$')
    if not exe then exe, args = text:match('^%s*([^%s"]+)%s*(.*)$') end
    if not exe then return false end
    local function quote(value) return "'" .. value:gsub("'", "''") .. "'" end
    -- Pass the original argument string to CreateProcess, not PowerShell's parser.
    -- Unlike --%, this also preserves literal %ENVIRONMENT_VARIABLE% arguments.
    text = "Start-Process -FilePath " .. quote(exe)
      .. (args ~= "" and " -ArgumentList " .. quote(args) or "") .. " -NoNewWindow -Wait"
  elseif resume_agent then
    local name = common.basename(shell:match('^%s*"([^"]+)"') or shell:match("^%s*(%S+)") or "")
    if name == "cmd" or name == "cmd.exe" then text = text .. " & echo %ANVIL_PI_RESUME_END%" end
  end
  return self:write_input(text .. "\r", resume_agent)
end

function TerminalView:restore_interrupted_command(record)
  self.interrupted_input = record.interrupted_input or ""
  self.agent_resume_command, self.agent_resume_session = agent_resume_report(record)
  -- A View whose host is this PC runs Pi. Without a conversation to resume, it starts a new Pi.
  if self.host and not self.agent_resume_command then
    self.start_pi, self.interrupted_input = true, nil
    self:begin_pi_launch()
  elseif self.agent_resume_command then
    -- A Pi that worked when it ended can leave a spinner frame in its title.
    local title = type(record.title) == "string" and record.title:gsub("^\xE2\xA0[\x80-\xBF]%s*", "") or nil
    self:begin_pi_launch(title, record.agent_model, true)
  end
end

-- Resuming an Agent Session runs nothing new: the agent waits for its next prompt.
-- Any other interrupted command returns to the new prompt as typed input. Enter runs it again.
function TerminalView:return_interrupted_command()
  local resume, conversation, text = self.agent_resume_command, self.agent_resume_session, self.interrupted_input
  -- Keep the conversation pending until the host publishes the outcome, not just
  -- until the Client queues its decision. Devices use this for revival readiness.
  self.agent_resume_command, self.interrupted_input = nil, nil
  if resume then
    -- Another Terminal can have the conversation open, such as after /resume or a host restore.
    -- Two Pi processes must not write one session file.
    local session, deadline = self.session, system.get_time() + 10
    local sent_on, fresh
    local function failed(reason)
      session:defer_agent()
      self.agent_resume_session = nil
      self:end_pi_launch("resume failed")
      core.error("Terminal Session %s could not resume Pi: %s. Kept the saved conversation.", self.session_id, reason)
    end
    local check
    local function retry()
      core.add_thread(function() coroutine.yield(0.25); check() end)
    end
    local function finish(result)
      if self.session ~= session then return end
      if self.state ~= "running" or system.is_session_ending() then return check() end
      if result.updated then
        resume, conversation = agent_resume_report(result.updated)
        if not resume then return failed("Invalid updated Pi report") end
        self.agent_resume_session = conversation
        return check()
      end
      if result.error or result.pending then
        if system.get_time() >= deadline then return failed(result.error or "Waiting for Pi to open its conversation") end
        return retry()
      end
      if result.done then
        self.agent_resume_session = nil
        if result.opened then self.pi_conversation = not fresh end
        return
      end
      -- A write can be lost with the pipe. Only a new attachment may retry it,
      -- and only if the host still has not accepted a decision.
      sent_on, fresh = self.attach_count, result.fresh
      deadline = system.get_time() + 30
      if result.owner then
        if not session:resume_agent() then return failed("Could not notify the shell") end
        core.log_quiet("Terminal Session %s did not resume its Pi session: Terminal Session %s has it open",
          self.session_id, result.owner)
        self:end_pi_launch("another Terminal has the conversation")
        return retry()
      end
      -- A new Pi has no file until its first reply. Never replay the original arguments:
      -- they may name another conversation, continue one or submit a prompt.
      local option = result.fresh and "--session-dir" or "--session"
      local command = '"' .. resume.exe .. '"' .. (resume.script and ' "' .. resume.script .. '"' or "")
        .. ' ' .. option .. ' "' .. (result.fresh or conversation) .. '"'
      if not self:run_command_line(command, true) then return failed("Could not send the command") end
      core.log_quiet("Terminal Session %s %s", self.session_id,
        result.fresh and "requested a fresh Pi" or "requested Pi resume")
      retry()
    end
    function check()
      if self.session ~= session then return end
      if self.state == "reconnecting" or system.is_session_ending() then return retry() end
      if self.state ~= "running" then return end
      local job, err = require("core.worker_pool").system():submit {
        kind = "core.workers.terminal_sessions", priority = "interactive",
        payload = {userdir = USERDIR, agent_session = conversation, except = self.session_id,
          exe = resume.exe, script = resume.script, sent = sent_on ~= nil and sent_on == self.attach_count},
        on_result = function(message) finish(message.payload) end,
        on_error = function(message) finish({error = tostring(message.error)}) end,
      }
      if not job then finish({error = tostring(err)}) end
    end
    check()
    return
  end
  if not self.session:resume_agent() then return end
  -- A control character, such as a line break or Tab, would act as a key at the prompt.
  if type(text) ~= "string" or text == "" or text:find("%c") then return end
  local ok = self:write_input(text)
  core.log_quiet("Terminal Session %s interrupted command returned to the prompt: %s",
    tostring(self.session_id), ok and "typed" or "write failed")
end

function TerminalView:revive_lost_host()
  local generation = system.session_end_generation()
  if self.revival_attempted == generation then return false end
  local record = session_record(self.session_id)
  if record and self.restore_snooze and self.restore_snooze > os.time() and self.session:stats().attach_count == 0 then
    self.session:detach()
    self.session, self.snapshot = nil, nil
    self:defer_session(record)
    return true
  end
  if not record then return false end
  self.revival_attempted = generation
  local native = terminal_native()
  if not native then return false end
  local options = session_colors()
  options.cols, options.rows = self.cols, self.rows
  options.cell_width, options.cell_height = self.native_cell_width, self.cell_height
  options.shell = record.shell
  options.cwd = not self.host and validated_terminal_directory(record.cwd) or self.launch_options.cwd
  options.project_path, options.scrollback_lines = record.project_path, terminal_config.scrollback_lines
  options.revive_session_id = record.session_id
  local session, err = native.new(options)
  if not session then
    core.log_quiet("Terminal Session %s revival rejected: %s", record.session_id, tostring(err))
    return false
  end
  self.record_project = record.project_path
  self.launch_options.cwd, self.launch_options.shell = options.cwd, options.shell
  self:restore_interrupted_command(record)
  local previous = self.session
  if previous then previous:detach() end
  self:adopt_session(session)
  core.log_quiet("Terminal Session %s lost its host; revive from disk", record.session_id)
  return true
end

function TerminalView:restart()
  if self.state ~= "exited" and self.state ~= "failed" then return false end
  local replacement, err = self:create_session()
  if not replacement then
    core.log_quiet("Terminal session %d restart failed", self.log_id)
    core.error("Could not restart terminal: %s", tostring(err))
    return false
  end
  local previous = self.session
  if self.vt_trace_path then self:stop_vt_trace() end
  self:adopt_session(replacement)
  if previous then previous:close() end
  -- A View whose host is this PC runs Pi in its new shell.
  if self.host then self.start_pi = true; self:begin_pi_launch() end
  core.log_quiet("Terminal session %d restarted", self.log_id)
  return true
end

function TerminalView:supports_text_input()
  return true
end

function TerminalView:get_surface_focus_targets()
  if self.find.visible then return { self, self.find.input } end
end

function TerminalView:cell_geometry()
  local width = math.max(1, self.size.x - PADDING * 2)
  local height = math.max(1, self.size.y - PADDING * 2)
  return math.max(2, math.floor(width / self.cell_width)),
    math.max(1, math.floor(height / self.cell_height))
end

function TerminalView:sync_geometry()
  if not self.session then return false end
  -- Keep the current native grid until this View has a real layout.
  if self.size.x <= 0 or self.size.y <= 0 then return false end
  self:refresh_cell_metrics()
  local cols, rows = self:cell_geometry()
  if cols == self.cols and rows == self.rows
    and self.session_cell_width == self.native_cell_width
    and self.session_cell_height == self.cell_height
  then
    return false
  end
  -- A Peek only looks: the session keeps its size until the user shows its Pane.
  local pane = panes.pane_for_view(self)
  if pane and not panes.is_visible(pane) then return false end
  if not self.session:resize(
      cols, rows, self.native_cell_width, self.cell_height
    )
  then
    return false
  end
  self.cols, self.rows = cols, rows
  self.session_cell_width = self.native_cell_width
  self.session_cell_height = self.cell_height
  core.log_quiet("Terminal session %d resized: cols=%d rows=%d",
    self.log_id, cols, rows)
  self:clear_point_hover()
  local include_rows = pane ~= nil and pane.current_view == self and panes.is_shown(pane)
  self.snapshot = self.session:snapshot(self.snapshot, include_rows)
  if include_rows then core.redraw = true else self.rows_dirty = true end
  return true
end

function TerminalView:get_scrollable_size()
  local scrollbar = self.snapshot and self.snapshot.scrollbar
  return scrollbar and math.max(self.size.y, scrollbar.total * self.cell_height)
    or self.size.y
end

function TerminalView:autoscroll(dy)
  if not self.session then return 0 end
  local scrollbar = self.snapshot and self.snapshot.scrollbar
  if scrollbar and scrollbar.total <= scrollbar.len then
    -- No history on the active screen. Use wheel input, not a failed scroll at a history boundary.
    local step = self.cell_height * 3
    local ticks = math.floor(math.abs(dy) / step)
    if ticks == 0 then return dy end
    local direction = dy < 0 and 1 or -1
    local state = core.root_panel.autoscroll_state
    local x, y
    if state and state.view == self then x, y = state.x, state.y end
    -- Discard excess whole ticks instead of building an input backlog.
    for _ = 1, math.min(ticks, 8) do
      if not self:scroll_wheel(direction, x, y) then break end
    end
    return dy + direction * ticks * step
  end
  local rows = dy / self.cell_height
  rows = rows < 0 and math.ceil(rows) or math.floor(rows)
  if rows == 0 then return dy end
  if self.session:scroll("delta", rows) then self:refresh_snapshot() end
  return dy - rows * self.cell_height
end

function TerminalView:on_touch_moved(x, y, dx, dy)
  if not self.session or dy == 0 then return false end
  local rows = math.max(1, math.floor(math.abs(dy) / self.cell_height + 0.5))
  if not self.session:scroll("delta", dy > 0 and -rows or rows) then return false end
  self:refresh_snapshot()
  return true
end

function TerminalView:update_scrollbar()
  local scrollbar = self.snapshot and self.snapshot.scrollbar
  local total = scrollbar and scrollbar.total or self.rows
  local visible = scrollbar and scrollbar.len or self.rows
  local offset = scrollbar and scrollbar.offset or 0
  self.v_scrollbar:set_size(
    self.position.x, self.position.y, self.size.x, self.size.y,
    math.max(self.size.y, total * self.cell_height)
  )
  local range = math.max(0, total - visible)
  self.v_scrollbar:set_percent(range > 0 and offset / range or 1)
  self.v_scrollbar:update()
end

function TerminalView:scroll_to_percent(percent)
  local scrollbar = self.snapshot and self.snapshot.scrollbar
  if not (scrollbar and self.session) then return false end
  local range = math.max(0, scrollbar.total - scrollbar.len)
  local row = math.floor(math.max(0, math.min(1, percent)) * range + 0.5)
  if not self.session:scroll("row", row) then return false end
  self:refresh_snapshot()
  return true
end

function TerminalView:apply_status(status)
  if type(status) ~= "table" then return false end
  -- A command started or ended.
  if status.busy ~= self.busy then self.activity = os.time() end
  -- A result can outlive its Pi, so only a new state means a turn.
  local state = status.agent_state
  if self.busy == true and status.busy == false then self.pi_conversation = false
  elseif status.agent_app == "pi" and state ~= self.agent_state
      and (state == "working" or state == "done" or state == "error") then
    self.pi_conversation = true
  end
  -- nil while the host has not reported whether the shell runs a command.
  self.busy = status.busy
  if self.agent_app ~= status.agent_app then
    core.log_quiet("Terminal Session %s program identity: %s", tostring(self.session_id), status.agent_app or "none")
    -- The save also writes the start or the end of a Pi to the Journal.
    if core.request_workspace_save then core.request_workspace_save("terminal program") end
  end
  self.agent_app = status.agent_app
  self.agent_state = state
  if self.agent_model ~= status.agent_model then
    core.log_quiet("Terminal Session %s selected model: %s", tostring(self.session_id), status.agent_model or "none")
  end
  self.agent_model = status.agent_model
  local revision = tonumber(status.revision)
  local kind = type(status.kind) == "string" and status.kind or self.state
  local changed = kind ~= self.state or revision ~= self.status_revision
  if not changed then return false end
  local previous = self.state
  self.state = kind
  self.status_revision = revision
  self.running = kind == "running"
  if kind == "exited" then self.exit_code = status.exit_code end
  if status.error and status.error ~= self.reported_error then
    core.log_quiet("Terminal session %d transport failure: %s (Windows error %s)",
      self.log_id, status.error, tostring(status.transport_error))
    self.reported_error = status.error
    if kind == "failed" then self.launch_error = status.error end
    core.error(status.error)
  end
  core.log_quiet("Terminal session %d state: %s -> %s",
    self.log_id, tostring(previous), tostring(kind))
  return true
end

function TerminalView:service_session(include_rows)
  if not self.session then return false end
  self:retry_pending_key_releases()
  local record_perf = include_rows and perf_is_recording()
  local update_started = record_perf and system.get_time()
  local changed, status = self.session:update()
  if status.kind == "failed" and status.host_gone and not system.is_session_ending()
      and self:revive_lost_host() then return true end
  if (status.attach_count or 0) > 0 and status.attach_count ~= self.attach_count then self:log_session_attach() end
  if record_perf then
    perf_detail("terminal_native_update_ms", (system.get_time() - update_started) * 1000)
  end
  local state_changed = self:apply_status(status)
  if self:unload_stopped_pi(status) then return true end
  self.reconnecting_since = self.state == "reconnecting" and (self.reconnecting_since or system.get_time()) or nil
  if self.remote and self.remote.error and status.kind == "reconnecting" then
    self:end_remote_session(status)
    return true
  end
  if self.start_pi and status.kind == "running" and not status.replaying and not system.is_session_ending() then
    self.start_pi = nil
    -- Use the shell's Pi command, including its normal PATH and profile setup.
    local sent = self:write_input("pi\r")
    core.log_quiet("Terminal Session %s fresh Pi launch: %s", tostring(self.session_id), sent and "sent" or "failed")
    if not sent then core.error("Could not start Pi in the new Terminal.") end
  end
  if status.revived and (self.agent_resume_command or self.interrupted_input) and status.kind == "running"
      and not status.replaying and not system.is_session_ending() then self:return_interrupted_command() end
  -- The native session may hold a screen update briefly (cursor repaint,
  -- synchronized output). Keep stepping so the held update is published even
  -- when no more output arrives.
  if status and status.render_pending then core.redraw = true end
  if changed then
    -- Output can move or replace the link under a still pointer.
    local cell = self.hover_cell
    if cell then self:hover_point_at(cell.col, cell.row) end
    if not include_rows then self.rows_dirty = true end
  end
  local needs_snapshot = changed or state_changed or (include_rows and self.rows_dirty)
  if needs_snapshot then
    local snapshot_started = record_perf and system.get_time()
    self.snapshot = self.session:snapshot(self.snapshot, include_rows)
    self:handle_events()
    if include_rows then
      local image_count = self.snapshot and self.snapshot.images and #self.snapshot.images or 0
      if image_count ~= (self.visible_image_count or 0) then
        core.log_quiet("Terminal Session %s visible images: %d", tostring(self.session_id), image_count)
        self.visible_image_count = image_count
      end
    end
    if include_rows then self.rows_dirty = nil end
    if record_perf then
      perf_detail("terminal_snapshot_ms", (system.get_time() - snapshot_started) * 1000)
      perf_detail("terminal_snapshot_calls", 1)
    end
    if include_rows then core.redraw = true end
  end
  self:update_pi_launch()
  if self.state == "exited" and not system.is_session_ending() then
    local pane = panes.pane_for_view(self)
    if pane then
      core.log_quiet("Terminal session %d exited: removing View from %s (exit %s)",
        self.log_id, pane.id, tostring(self.exit_code))
      local closed, err = panes.close_view(pane, {
        view = self, force = true, keep_pane = true, focus = core.active_view == self,
      })
      if not closed then
        core.log_quiet("Terminal session %d View removal failed: %s", self.log_id, tostring(err))
      end
    end
  end
  local request = self.editor_request
  if request and (request.session ~= self.session or status.kind ~= "running"
      or status.editor_ready == request.token) then
    self.editor_request = nil
    local pane = request.pane
    if request.session == self.session and status.kind == "running" and status.busy == false
        and panes.active() == pane and pane.current_view == self and core.active_view == self then
      if #request.paths == 0 then
        core.log_quiet("Terminal Session %s runs editor:open from %s", self.session_id, pane.id)
        command.perform_with_context("editor:open", { source_pane = pane, placement = "current" })
      else
        -- Each new Pane comes first, so the last file opens first to keep the files in order.
        for index = #request.paths, 1, -1 do
          local path = request.paths[index]
          core.log_quiet("Terminal Session %s opens file: %s", self.session_id, path)
          local opened, err = core.open_file(path, { pane = pane, placement = "new", reason = "terminal-open" })
          if opened == nil then core.error("Cannot open %s: %s", path, tostring(err)) end
        end
      end
    else
      core.log_quiet("Terminal Session %s editor request canceled: focus or session changed", self.session_id)
    end
  end
  return needs_snapshot
end

function TerminalView:sync_focus()
  if not self.session then return false end
  local pane = panes.pane_for_view(self)
  local window_focused = not system.window_has_focus or system.window_has_focus(core.window)
  local focused = pane ~= nil and pane.current_view == self and panes.is_visible(pane)
    and core.active_view == self and window_focused
  local focus_changed = focused ~= self.focused
  self.focused = focused
  if not focused then
    self.composition = nil
    for _, owned in pairs(self.key_owners or {}) do
      if type(owned) == "table" and owned.owner == "ghostty" then
        self:send_key_release(owned)
      end
    end
    self.key_owners = {}
    self.text_owner = nil
  end
  if not focus_changed then return false end
  self.session:focus(focused, not self.remote or self.remote.client.level == "full")
  return true
end

function TerminalView:sync_colors()
  if not self.session then return false end
  local theme_generation = core.color_theme_generation or 0
  if theme_generation ~= self.theme_generation or
      self.minimum_contrast ~= style.terminal_minimum_contrast or
      self.color_vividness ~= style.terminal_color_vividness then
    if self.session:set_colors(session_colors()) then
      self.theme_generation = theme_generation
      self.minimum_contrast = style.terminal_minimum_contrast
      self.color_vividness = style.terminal_color_vividness
      self.snapshot = self.session:snapshot(self.snapshot)
      core.log_quiet("Terminal session %d colors updated: minimum contrast=%g vividness=%g",
        self.log_id, self.minimum_contrast, self.color_vividness)
      core.redraw = true
      return true
    end
  end
  return false
end

function TerminalView:apply_selection_drag()
  local drag = self.pending_selection_drag
  if not drag then return end
  self.pending_selection_drag = nil
  local col, row, pixel_x, pixel_y = self:mouse_position(drag.x, drag.y)
  local _, autoscroll = self.session:selection_gesture(
    "drag", col, row, pixel_x, pixel_y, 1, drag.rectangle
  )
  self.selection_autoscroll = autoscroll ~= "none" and autoscroll or nil
  self:refresh_snapshot()
end

-- A link's target shows after the pointer rests on the link.
local function update_link_tooltip(view)
  local tooltip = view.link_tooltip
  if tooltip and not tooltip.visible and system.get_time() - tooltip.started >= LINK_TOOLTIP_DELAY then
    tooltip.visible = true
    core.redraw = true
  end
end

-- The text of a link's target: its URI, or its path and line.
local function link_target_text(point)
  if point and point.heading then return point.path .. "#" .. point.heading end
  if point and point.target_end_line then
    return string.format("%s:%d-%d", point.path, point.target_line, point.target_end_line)
  end
  return point and not point.image and (point.uri or (point.target_line
    and string.format("%s:%d", point.path, point.target_line) or point.path))
end

local function set_link_tooltip(view, point)
  local target = link_target_text(point)
  if not target then
    view.link_tooltip = nil
  elseif not view.link_tooltip or view.link_tooltip.text ~= target then
    view.link_tooltip = { text = target, started = system.get_time() }
  end
end

function TerminalView:update()
  TerminalView.super.update(self)
  if not self.session then
    -- A Peek shows the Pane but changes nothing, so only the visible Pane Group revives it.
    local pane = self.state == "deferred" and panes.pane_for_view(self)
    if pane and pane.current_view == self and panes.is_visible(pane) and not self.unloaded_in_view then
      self:resume_deferred_session()
    end
    return
  end
  self:sync_colors()
  if self.selection_start then self:apply_selection_drag() end

  local blink_phase = math.floor((system.get_time() - core.blink_start) /
    math.max(0.1, config.blink_period / 2))
  if not config.disable_blink and self.has_blinking_content and blink_phase ~= self.blink_phase then
    self.blink_phase = blink_phase
    core.redraw = true
  end

  if self.selection_start and self.selection_autoscroll then
    local x, y = core.root_panel.mouse.x, core.root_panel.mouse.y
    local col, row, pixel_x, pixel_y = self:mouse_position(x, y)
    if self.session:scroll("delta", self.selection_autoscroll == "up" and -1 or 1) then
      local _, autoscroll = self.session:selection_gesture(
        "drag", col, row, pixel_x, pixel_y, 1, keymap.modkeys.alt == true
      )
      self.selection_autoscroll = autoscroll ~= "none" and autoscroll or nil
      self:refresh_snapshot()
    end
  end

  self:sync_focus()

  self:sync_geometry()

  self:service_session(true)
  if not self.session then return end
  if self.pi_launch and self.pi_launch.covered and config.transitions then core.redraw = true end

  update_link_tooltip(self)

  if self.find.visible then self.find:update() end
end

function TerminalView:use_remote_poi_source()
  return self:open_text_capture({ remote_poi_source = true })
end

function TerminalView:open_text_capture(opts)
  if not self.session then return false end
  local capture, err = self.session:text_capture()
  if not capture then
    core.error("Could not capture terminal text: %s", tostring(err or "unknown error"))
    return false
  end
  local pane = panes.pane_for_view(self)
  if not pane then return false end
  local view, place_error = panes.place(function()
    return TerminalTextCaptureView(self, capture)
  end, {
    pane = pane,
    placement = "current",
    focus = true,
    reason = "terminal-text-capture",
  })
  if not view then
    core.error("Could not open terminal text: %s", tostring(place_error or "unknown error"))
    return false
  end
  if opts and opts.remote_poi_source then return view:use_remote_poi_source() end
  return true
end

local function trace_temp_directory()
  return os.getenv("TEMP") or os.getenv("TMP") or USERDIR
end

local function write_trace_model(path, text)
  local file, open_error = io.open(path, "wb")
  if not file then return false, open_error end
  local written, write_error = file:write(text)
  local closed, close_error = file:close()
  if not written then return false, write_error end
  if not closed then return false, close_error end
  return true
end

function TerminalView:start_vt_trace()
  if not self.session or not self.session.trace then return false end
  if self.vt_trace_path then
    core.error("Terminal VT trace is already active: %s", self.vt_trace_path)
    return false
  end
  local path = core.temp_filename(".terminal.vt", trace_temp_directory())
  local started, trace_error = self.session:trace(path)
  if not started then
    core.error("Could not start terminal VT trace: %s", tostring(trace_error or "unknown error"))
    return false
  end
  self.vt_trace_path = path
  core.log("Terminal VT trace started. It can contain private text: %s", path)
  return true
end

function TerminalView:stop_vt_trace()
  if not self.session or not self.session.trace or not self.vt_trace_path then return false end
  local path = self.vt_trace_path
  self.vt_trace_path = nil
  local stopped, bytes, trace_error = self.session:trace()
  local capture, capture_error = self.session:text_capture()
  local model_path = path .. ".model.txt"
  local model_written, model_error = false, capture_error
  if capture then
    model_written, model_error = write_trace_model(model_path, capture.text or "")
  end
  if not stopped then
    core.error("Terminal VT trace stopped with an error: %s", tostring(trace_error or "unknown error"))
  end
  if not model_written then
    core.error("Could not save terminal trace model: %s", tostring(model_error or "unknown error"))
  end
  if not stopped or not model_written then return false end
  core.log(
    "Terminal VT trace stopped: %d bytes\nRaw: %s\nModel: %s",
    bytes or 0, path, model_path
  )
  return true
end

function TerminalView:update_suspended()
  -- The user left the unloaded Terminal, so it loads when its Pane shows again.
  self.unloaded_in_view = nil
  if not self.session then return end
  self:sync_colors()
  self:sync_focus()
  self:sync_geometry()
  self:service_session(false)
end

function TerminalView:handle_events()
  for _, event in ipairs((self.snapshot and self.snapshot.events) or {}) do
    if event.type == "bell" then
      -- The Tab reports when it last rang. The Project Sidebar shows a bell after the user's last look as unread.
      self.bell_at = os.time()
    elseif event.type == "clipboard" and event.text ~= nil then
      -- Pi on this PC writes the clipboard itself before it sends OSC 52. A second write adds a history entry.
      if event.text == "" or system.get_clipboard() ~= event.text then system.set_clipboard(event.text) end
      core.log_quiet(
        "Terminal session %d wrote %d clipboard bytes", self.log_id, #event.text
      )
    elseif event.type == "notification" then
      self.notification_count = (self.notification_count or 0) + (event.count or 1)
      core.log_quiet(
        "Terminal session %d received %d notification(s)",
        self.log_id, event.count or 1
      )
      if system.flash_window and (core.active_view ~= self or
          not system.window_has_focus(core.window)) then
        system.flash_window(core.window, "until_focused")
      end
    end
    ::continue::
  end
  if self.snapshot then self.snapshot.events = {} end
end

local function cell_font(view, cell)
  if cell.bold and cell.italic then return style.terminal_bold_italic_font or view.font end
  if cell.bold then return style.terminal_bold_font or view.font end
  if cell.italic then return style.terminal_italic_font or view.font end
  return view.font
end

local function draw_text_run(view, run, origin_x, y, blink_on, foreground)
  if run.blink and not blink_on then return end
  local x = origin_x + run.col * view.cell_width
  local width = run.columns * view.cell_width
  local color = rgb(view, run.fg, style.text, run.alpha or (run.faint and 140 or 255))
  if foreground and color[4] ~= 0 then color = foreground end
  local font = cell_font(view, run)
  if run.block then
    blocks.draw(run.block, origin_x, y, view.cell_width, view.cell_height,
      run.col, run.columns, color)
  else
    -- Cell text keeps every grapheme on its grid cell, whatever its font's advance.
    renderer.draw_text_cells(font, run.text, run.cells, x, y, view.cell_width, color)
  end
  if run.underline and run.underline ~= 0 then
    local underline_color = foreground and color[4] ~= 0 and foreground
      or rgb(view, run.underline_color, color)
    local thickness = math.max(1, common.round(SCALE))
    local underline_y = y + view.cell_height - thickness
    if run.underline == 3 then
      local step = math.max(2, common.round(2 * SCALE))
      for offset = 0, width - 1, step do
        renderer.draw_rect(x + offset, underline_y - ((offset / step) % 2) * thickness,
          math.min(step, width - offset), thickness, underline_color)
      end
    elseif run.underline == 4 or run.underline == 5 then
      local mark = run.underline == 4 and thickness or math.max(3, common.round(3 * SCALE))
      local gap = math.max(2, common.round(2 * SCALE))
      for offset = 0, width - 1, mark + gap do
        renderer.draw_rect(x + offset, underline_y, math.min(mark, width - offset),
          thickness, underline_color)
      end
    else
      renderer.draw_rect(x, underline_y, width, thickness, underline_color)
    end
    if run.underline == 2 then
      renderer.draw_rect(x, underline_y - 2 * thickness, width, thickness, underline_color)
    end
  end
  if run.strikethrough then
    renderer.draw_rect(
      x, y + math.floor(view.cell_height / 2),
      width, math.max(1, common.round(SCALE)), color
    )
  end
  if run.overline then
    renderer.draw_rect(x, y, width, math.max(1, common.round(SCALE)), color)
  end
end

-- A hovered link gets the hover background of other clickable text. An underline would not show on a
-- link that its program already underlines.
local function draw_hover_background(view, origin_x, origin_y)
  local hover = view.hover_point
  if not (hover and hover.row ~= nil and hover.col ~= nil) then return end
  local end_row = hover.end_row or hover.row
  for row = hover.row, end_row do
    local first = row == hover.row and hover.col or 0
    local last = row == end_row and (hover.end_col or hover.col) or view.cols - 1
    renderer.draw_rect(
      origin_x + first * view.cell_width, origin_y + row * view.cell_height,
      (last - first + 1) * view.cell_width, view.cell_height,
      style.interactive_hover_background
    )
  end
end

local function cursor_foreground(color)
  local function linear(channel)
    channel = channel / 255
    if channel <= 0.04045 then return channel / 12.92 end
    return ((channel + 0.055) / 1.055) ^ 2.4
  end
  -- Use relative luminance to choose the greater black or white contrast ratio.
  local luminance = 0.2126 * linear(color[1]) + 0.7152 * linear(color[2]) + 0.0722 * linear(color[3])
  local black = (luminance + 0.05) / 0.05
  local white = 1.05 / (luminance + 0.05)
  return black >= white and {0, 0, 0, 255} or {255, 255, 255, 255}
end

local function draw_composition_foreground(view, x, y, foreground)
  local composition = view.composition
  renderer.draw_text(view.font, composition.text, x, y, foreground or style.text)
  local before = composition.text:sub(1, composition.start)
  local selected = composition.text:sub(composition.start + 1, composition.start + composition.length)
  renderer.draw_rect(
    x + view.font:get_width(before), y + view.cell_height - math.max(1, common.round(SCALE)),
    math.max(1, view.font:get_width(selected)), math.max(1, common.round(SCALE)),
    foreground or style.caret
  )
end

function TerminalView:draw_block_cursor(x, y, width, height, color, blink_on)
  local snapshot = self.snapshot
  local rows = snapshot.rows or {}
  local fill = {color[1], color[2], color[3], 255}
  local foreground = cursor_foreground(fill)
  local origin_x, origin_y = self.position.x + PADDING, self.position.y + PADDING
  local first = math.max(1, math.floor((y - origin_y) / self.cell_height) + 1)
  local last = math.min(#rows, math.ceil((y + height - origin_y) / self.cell_height))
  core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
  core.push_clip_rect(x, y, width, height)
  -- A solid fill gives cursor text a known background in every theme.
  local left, top = math.floor(x), math.floor(y)
  renderer.draw_rect(left, top, math.ceil(x + width) - left, math.ceil(y + height) - top, fill)
  local function draw_grid_foreground()
    for row_index = first, last do
      local row_y = origin_y + (row_index - 1) * self.cell_height
      for _, run in ipairs(rows[row_index].text_runs or {}) do
        draw_text_run(self, run, origin_x, row_y, blink_on, foreground)
      end
    end
  end
  if self.composition and self.composition.text ~= "" then
    -- Composition replaces grid text in the input row, including during movement.
    local cx = origin_x + (snapshot.cursor.x or 0) * self.cell_width
    local cy = origin_y + (snapshot.cursor.y or 0) * self.cell_height
    local cw = math.max(self.cell_width, self.font:get_width(self.composition.text))
    core.push_clip_rect(self.position.x, self.position.y, math.max(0, cx - self.position.x), self.size.y)
    draw_grid_foreground()
    core.pop_clip_rect()
    core.push_clip_rect(cx + cw, self.position.y,
      math.max(0, self.position.x + self.size.x - cx - cw), self.size.y)
    draw_grid_foreground()
    core.pop_clip_rect()
    core.push_clip_rect(cx, cy, cw, self.cell_height)
    draw_composition_foreground(self, cx, cy, foreground)
    core.pop_clip_rect()
  else
    draw_grid_foreground()
  end
  core.pop_clip_rect()
  core.pop_clip_rect()
end

local function image_order(a, b)
  if a.z ~= b.z then return a.z < b.z end
  if a.id ~= b.id then return a.id < b.id end
  return a.placement_id < b.placement_id
end

function TerminalView:draw_images(layer, origin_x, origin_y)
  local images = self.snapshot.images or {}
  if #images == 0 then return end
  if layer == 1 then table.sort(images, image_order) end
  core.push_clip_rect(origin_x, origin_y,
    self.snapshot.cols * self.cell_width, self.snapshot.row_count * self.cell_height)
  for _, image in ipairs(images) do
    local image_layer = image.z < -1073741824 and 1 or image.z < 0 and 2 or 3
    if image_layer == layer then
      local grid_scale = self.cell_width / self.native_cell_width
      local x, y = origin_x + image.x * grid_scale, origin_y + image.y
      renderer.draw_canvas_scaled(image.canvas, x, y, image.width * grid_scale, image.height)
      if self.hover_point and self.hover_point.image == image.canvas
          and self.hover_point.id == image.id and self.hover_point.placement_id == image.placement_id then
        local w, h = image.width * grid_scale, image.height
        renderer.draw_rect(x, y, w, 1, style.text)
        renderer.draw_rect(x, y + h - 1, w, 1, style.text)
        renderer.draw_rect(x, y, 1, h, style.text)
        renderer.draw_rect(x + w - 1, y, 1, h, style.text)
      end
    end
  end
  core.pop_clip_rect()
end

function TerminalView:draw()
  local draw_scope = perf_scope_begin("terminal", true)
  local snapshot = self.snapshot
  local background = rgb(self, snapshot and snapshot.background, style.background)
  self:draw_background(background)
  local launch = self:launching_pi()
  if launch and launch.covered then
    self:draw_pi_launch(launch)
    perf_scope_end(draw_scope)
    return
  end
  if not snapshot then
    if self.state == "failed" then
      local x = self.position.x + PADDING
      local y = self.position.y + PADDING
      local line_height = self.cell_height
      local shell = self.launch_options.shell ~= "" and "custom shell" or "default shell"
      renderer.draw_text(self.font, "Terminal start failed", x, y, style.text)
      renderer.draw_text(self.font, string.format("Directory: %s", self.launch_options.cwd),
        x, y + line_height, style.dim or style.text)
      renderer.draw_text(self.font, string.format("Shell: %s", shell),
        x, y + line_height * 2, style.dim or style.text)
      renderer.draw_text(self.font, tostring(self.launch_error or "Unknown terminal error"),
        x, y + line_height * 3, style.text)
    end
    perf_scope_end(draw_scope)
    return
  end

  local origin_x = self.position.x + PADDING
  local origin_y = self.position.y + PADDING
  self:draw_images(1, origin_x, origin_y)
  local phase_scope = perf_scope_begin("backgrounds")
  for row_index, row in ipairs(snapshot.rows or {}) do
    local y = origin_y + (row_index - 1) * self.cell_height
    if y >= self.position.y + self.size.y then break end
    for _, span in ipairs(row.backgrounds or {}) do
      local color = span.color and rgb(self, span.color, background)
        or (span.selected and style.selection or background)
      renderer.draw_rect(
        origin_x + span.col * self.cell_width,
        y,
        span.columns * self.cell_width,
        self.cell_height,
        color
      )
    end
  end
  draw_hover_background(self, origin_x, origin_y)
  self.find:draw_matches(origin_x, origin_y)
  perf_scope_end(phase_scope)

  self:draw_images(2, origin_x, origin_y)
  phase_scope = perf_scope_begin("text_runs")
  self.has_blinking_content = snapshot.cursor and snapshot.cursor.blinking or false
  local blink_on = config.disable_blink or
    (system.get_time() - core.blink_start) % config.blink_period < config.blink_period / 2
  for row_index, row in ipairs(snapshot.rows or {}) do
    local y = origin_y + (row_index - 1) * self.cell_height
    if y >= self.position.y + self.size.y then break end
    for _, run in ipairs(row.text_runs or {}) do
      if run.blink then self.has_blinking_content = true end
      draw_text_run(self, run, origin_x, y, blink_on)
    end
  end
  self.find:draw_current_outline(origin_x, origin_y)
  perf_scope_end(phase_scope)

  self:draw_images(3, origin_x, origin_y)
  phase_scope = perf_scope_begin("cursor")
  local cursor = snapshot.cursor
  local cursor_on = not (cursor and cursor.blinking) or blink_on
  if cursor and cursor.visible and cursor_on and self.running ~= false then
    local x = origin_x + (cursor.x or 0) * self.cell_width
    local y = origin_y + (cursor.y or 0) * self.cell_height
    local value = cursor.color or snapshot.foreground
    local color = rgb(self, value, style.caret)
    local cursor_style = self.focused and cursor.style or "hollow"
    local function draw_cursor_rect(cx, cy, cw, ch, cursor_color, draw)
      local root = core.root_panel
      if config.animated_caret and self.focused
        and root and root.submit_keyboard_caret
      then
        root:submit_keyboard_caret {
          x = cx,
          y = cy,
          width = cw,
          height = ch,
          color = cursor_color,
          draw_rect = draw,
          owner = self,
          line = cursor.y or 0,
          col = cursor.x or 0,
          cell_width = self.cell_width,
          cell_height = self.cell_height,
        }
      else
        (draw or renderer.draw_rect)(cx, cy, cw, ch, cursor_color)
      end
    end
    if cursor_style == "bar" then
      draw_cursor_rect(
        x, y, math.max(1, common.round(style.caret_width or SCALE)),
        self.cell_height, color
      )
    elseif cursor_style == "underline" then
      local thickness = math.max(2, common.round(2 * SCALE))
      draw_cursor_rect(
        x, y + self.cell_height - thickness,
        self.cell_width, thickness, color
      )
    elseif cursor_style == "hollow" then
      local thickness = math.max(1, common.round(SCALE))
      renderer.draw_rect(x, y, self.cell_width, thickness, color)
      renderer.draw_rect(x, y + self.cell_height - thickness, self.cell_width, thickness, color)
      renderer.draw_rect(x, y, thickness, self.cell_height, color)
      renderer.draw_rect(x + self.cell_width - thickness, y, thickness, self.cell_height, color)
    else
      draw_cursor_rect(
        x, y, self.cell_width, self.cell_height,
        color,
        function(cx, cy, cw, ch, cursor_color)
          self:draw_block_cursor(cx, cy, cw, ch, cursor_color, blink_on)
        end
      )
    end
  end
  perf_scope_end(phase_scope)

  if self.composition and self.composition.text ~= "" and
      snapshot.cursor and snapshot.cursor.visible then
    local cursor = snapshot.cursor or {}
    local x = origin_x + (cursor.x or 0) * self.cell_width
    local y = origin_y + (cursor.y or 0) * self.cell_height
    local text = self.composition.text
    local width = math.max(self.cell_width, self.font:get_width(text))
    renderer.draw_rect(x, y, width, self.cell_height, style.background2 or background)
    draw_composition_foreground(self, x, y)
    ime.set_location(x, y, width, self.cell_height)
  end
  local notice = self.state == "deferred" and (self.pi_stopped and "Pi stopped \u{B7} Enter to resume"
    or "Unloaded \u{B7} Enter to load") or self:connection_notice()
  if notice then self:draw_connection_notice(notice, background) end
  self:draw_scrollbar()
  self.find:draw_marks()
  self.find:draw_card()
  if self.link_tooltip and self.link_tooltip.visible then
    core.root_panel:defer_draw(self.draw_link_tooltip, self)
  end
  perf_scope_end(draw_scope)
end

function TerminalView:draw_link_tooltip()
  local tooltip = self.link_tooltip
  if not tooltip or not tooltip.visible or not self.hover_x or not self.hover_y then return end
  local root, font = core.root_panel, style.font
  local padding, margin = style.padding.x, 4 * SCALE + 1
  local available = math.min(600 * SCALE, root.size.x - 2 * (padding + margin))
  local line_height = font:get_height()
  local max_lines = math.floor((root.size.y - 2 * (padding + margin)) / line_height)
  if available <= 0 or max_lines < 1 then return end
  local label = tooltip.text
  local starts = font:text_layout(label):wrap(available, "word")
  local lines, text_width = {}, 0
  for index = 1, math.min(#starts, max_lines) do
    local line = label:sub(starts[index] + 1, starts[index + 1] or #label)
    if index == max_lines and #starts > max_lines then
      local ends = font:text_layout(line):wrap(math.max(1, available - font:get_width("…")), "char")
      line = line:sub(1, ends[2] or #line) .. "…"
    end
    lines[#lines + 1] = line
    text_width = math.max(text_width, font:get_width(line))
  end
  local w, h = text_width + padding * 2, #lines * line_height + padding * 2
  local x = common.clamp(self.hover_x + margin,
    root.position.x + margin, root.position.x + root.size.x - w - margin)
  local y = self.hover_y + line_height
  if y + h > root.position.y + root.size.y - margin then y = self.hover_y - h - margin end
  y = math.max(root.position.y + margin, y)
  renderer.draw_rounded_rect(x - 1, y - 1, w + 2, h + 2, 4 * SCALE + 1, style.divider)
  renderer.draw_rounded_rect(x, y, w, h, 4 * SCALE, style.background3)
  for index, line in ipairs(lines) do
    renderer.draw_text(font, line, common.round(x + padding),
      common.round(y + padding + (index - 1) * line_height), style.text)
  end
end

-- The OS sends the text of a key press before the next key event.
-- `text_owner` is the key that owns that text:
-- - A waiting text key has no Ctrl, Alt, or Super. Its text completes it, so the
--   terminal encodes the text that the OS typed, not SDL's cached keymap text.
-- - Any other owner is a key that the terminal already encoded. Its text is dropped.
-- The next key event or IME composition ends the ownership. A waiting key that
-- typed no text, such as a dead key, sends nothing.
-- The last time the user typed into it, a command started or ended, or its title changed, in Unix seconds. The
-- host keeps the same time for its Terminal Session record.
function TerminalView:get_activity()
  local title = self.snapshot and self.snapshot.title
  if title ~= self.last_raw_title then
    self.last_raw_title = title
    local stable = tab.stable_title(title)
    if self.activity_title ~= nil and self.activity_title ~= stable then self.activity = os.time() end
    self.activity_title = stable
  end
  return self.activity
end

function TerminalView:on_text_input(text)
  if not self.session or self.running == false then return false end
  self:uncover_pi_launch()
  self.activity = os.time()
  self.composition = nil
  core.blink_reset()
  self.session:scroll("bottom")
  local owner = self.text_owner
  if owner and not owner.waiting then return true end
  self.text_owner = nil
  if owner then
    local event = common.merge(owner.event, { text = text })
    local encoded, reason = self.session:key(owner.key, owner.modifiers, owner.action, event)
    if encoded then
      self:mark_input_used()
      self.key_owners[owner.key_id] = {
        owner = "ghostty", key = owner.key, modifiers = owner.modifiers, event = event,
      }
      return true
    end
    if reason == "queue_full" then
      core.log_quiet("Terminal session %d input queue is full", self.log_id)
      return false
    end
  end
  return self:write_input(text) == true
end

function TerminalView:on_ime_text_editing(text, start, length)
  self:uncover_pi_launch()
  self.text_owner = nil
  if not text or text == "" then
    self.composition = nil
  else
    self.composition = { text = text, start = start or 0, length = length or 0 }
  end
  core.redraw = true
  return true
end

function TerminalView:paste(text, confirmed)
  if not self.session or self.running == false or not text or text == "" then return false end
  self.activity = os.time()
  if not confirmed and text:ulen(nil, nil, true) > PASTE_CONFIRM_CHARACTERS then
    core.log_quiet("Terminal session %d requested large paste confirmation", self.log_id)
    core.nag_view:show(
      "Paste Large Text Into Terminal",
      "This text contains more than 5,000 characters. Paste it?",
      {
        { text = "Paste", default_yes = true },
        { text = "Cancel", default_no = true },
      },
      function(item)
        if item.text == "Paste" then self:paste(text, true) end
      end
    )
    return true
  end

  local ok, reason = self.session:paste(text, true)
  if ok then self:mark_input_used(); self:uncover_pi_launch(); return true end
  if reason == "queue_full" then
    core.error("The terminal input queue is full. Try the paste again.")
  end
  return false
end

-- cmd.exe lists these characters as the ones that need quotes in a path.
local function shell_path(path)
  if path:find("[%s&()%[%]{}^=;!'+,`~]") then return '"' .. path .. '"' end
  return path
end

-- A Terminal on a Machine runs its program there, so this PC's files and clipboard image do not reach it. The
-- Machine keeps a copy of each file in its temporary folder, and the Terminal types those paths in order, as Pi does
-- for a pasted image. Each file is {name, bytes}.
function TerminalView:paste_on_machine(files)
  local machine, paths, waiting = self:shell_machine(), {}, #files
  local function sent(index, err, result)
    if err then
      local supported = false
      for _, name in ipairs(machine.features or {}) do supported = supported or name == "files.put_temp" end
      core.warn("Terminal: %s did not reach the Machine: %s", files[index].name,
        supported and (err.message or err.code) or "Update Anvil on the Machine to paste files")
    else
      paths[index] = shell_path(result.path)
    end
    waiting = waiting - 1
    if waiting > 0 then return end
    local typed = {}
    for i = 1, #files do typed[#typed + 1] = paths[i] end
    core.log_quiet("Terminal session %s Machine paste: files=%d sent=%d", tostring(self.log_id), #files, #typed)
    if #typed > 0 then self:paste(table.concat(typed, " ")) end
  end
  for index, file in ipairs(files) do
    machine:request("files.put_temp", {name = file.name}, file.bytes, function(err, result) sent(index, err, result) end)
  end
  return true
end

-- Sends the clipboard image to the Machine and types its path. Returns false when the clipboard has no image.
function TerminalView:paste_image_on_machine()
  local data, format = require("core.clipboard_image")()
  if not data then return false end
  return self:paste_on_machine({{name = "clipboard-" .. os.date("%Y%m%d-%H%M%S") .. "." .. format.extension, bytes = data}})
end

-- A drop types its paths, or else its text, at the prompt. It never opens a file here. A Terminal on a Machine
-- gets copies of the dropped files there.
function TerminalView:on_drop(drop)
  local text = drop.text
  if #drop.files > 0 and self:shell_machine() then
    local files = {}
    for _, path in ipairs(drop.files) do
      local info = system.get_file_info(path)
      local file = info and info.type == "file" and info.size <= require("core.machine_client").MAX_FILE and io.open(path, "rb")
      if file then
        files[#files + 1] = {name = common.basename(path), bytes = file:read("*a")}
        file:close()
      elseif info and info.type == "dir" then
        core.warn("Terminal: a folder cannot go to the Machine: %s", path)
      else
        core.warn("Terminal: only files up to 16 MiB can go to the Machine: %s", path)
      end
    end
    core.log_quiet("Terminal session %s drop on a Machine: files=%d sent=%d", tostring(self.log_id), #drop.files, #files)
    return #files == 0 or self:paste_on_machine(files)
  end
  if #drop.files > 0 then
    local paths = {}
    for i, path in ipairs(drop.files) do paths[i] = shell_path(path) end
    text = table.concat(paths, " ")
  end
  local pasted = text ~= "" and self:paste(text)
  core.log_quiet("Terminal session %s drop: files=%d text_bytes=%d pasted=%s",
    tostring(self.log_id), #drop.files, #drop.text, tostring(pasted))
  return true
end

local function key_modifiers(event)
  if event and event.modifiers then return { raw = event.modifiers } end
  return {
    shift = keymap.modkeys.shift == true,
    ctrl = keymap.modkeys.ctrl == true,
    alt = keymap.modkeys.alt == true or keymap.modkeys.altgr == true,
    super = keymap.modkeys.super == true,
  }
end

local function physical_key_id(key, event)
  if event and event.scancode ~= nil then return "scan:" .. tostring(event.scancode) end
  return "key:" .. tostring(key)
end

function TerminalView:send_key_release(owned)
  local ok, reason = self.session:key(
    owned.key, owned.modifiers, "release", owned.event
  )
  if not ok and reason == "queue_full" then
    self.pending_key_releases = self.pending_key_releases or {}
    self.pending_key_releases[#self.pending_key_releases + 1] = owned
  end
  return ok == true
end

function TerminalView:retry_pending_key_releases()
  if not self.session or self.running == false or not self.pending_key_releases
      or #self.pending_key_releases == 0 then return false end
  local pending = self.pending_key_releases
  self.pending_key_releases = {}
  local sent = false
  for _, owned in ipairs(pending) do
    sent = self:send_key_release(owned) or sent
  end
  return sent
end

function TerminalView:on_key_pressed(key, event)
  if self.state == "deferred" and (key == "return" or key == "keypad enter") then
    self:resume_deferred_session()
    return true
  end
  if not self.session or self.running == false then return false end
  self.activity = os.time()
  self:sync_focus()
  self:retry_pending_key_releases()
  self.key_owners = self.key_owners or {}
  self.text_owner = nil
  local key_id = physical_key_id(key, event)
  if event and event.altgr and (#key == 1 or key == "space") then
    self.key_owners[key_id] = { owner = "text" }
    return false
  end
  local function scroll(kind, value)
    if not self.session:scroll(kind, value) then return false end
    self:refresh_snapshot()
    self.key_owners[key_id] = { owner = "anvil" }
    return true
  end
  if key == "pageup" and event and event.shift then
    return scroll("delta", -math.max(1, self.rows - 1))
  elseif key == "pagedown" and event and event.shift then
    return scroll("delta", math.max(1, self.rows - 1))
  elseif key == "home" and event and event.ctrl and event.shift then
    return scroll("top")
  elseif key == "end" and event and event.ctrl and event.shift then
    return scroll("bottom")
  end
  core.blink_reset()
  if not ({ lshift = true, rshift = true, lctrl = true, rctrl = true,
    lalt = true, ralt = true, lgui = true, rgui = true })[key] then
    self.session:scroll("bottom")
  end
  local action = event and event["repeat"] and "repeat" or "press"
  local modifiers = key_modifiers(event)
  local text_key = event and type(event.text) == "string" and event.text ~= ""
  if text_key and not (event.ctrl or event.alt or event.super) then
    self.key_owners[key_id] = { owner = "text" }
    self.text_owner = {
      waiting = true, key_id = key_id, key = key, modifiers = modifiers,
      action = action, event = event,
    }
    return false
  end
  local encoded, reason = self.session:key(key, modifiers, action, event)
  encoded = encoded == true
  if encoded then self:mark_input_used(); self:uncover_pi_launch() end
  if reason == "queue_full" then
    core.log_quiet("Terminal session %d input queue is full", self.log_id)
  end
  self.key_owners[key_id] = {
    owner = encoded and "ghostty" or "text",
    key = key,
    modifiers = modifiers,
    event = event,
  }
  if encoded and text_key then self.text_owner = { waiting = false } end
  return encoded
end

function TerminalView:on_key_released(key, event)
  if not self.session or self.running == false then return false end
  self.key_owners = self.key_owners or {}
  local key_id = physical_key_id(key, event)
  local owned = self.key_owners[key_id]
  self.key_owners[key_id] = nil
  self.text_owner = nil
  local owner = type(owned) == "table" and owned.owner or owned
  if key == "left ctrl" or key == "right ctrl" then
    local cell = self.hover_cell
    if cell then self:hover_point_at(cell.col, cell.row) end
  end
  if owner ~= "ghostty" then return true end
  self:send_key_release(owned)
  return true
end

local function mouse_modifiers(mods)
  mods = mods or {}
  mods.shift = keymap.modkeys.shift == true
  mods.ctrl = keymap.modkeys.ctrl == true
  mods.alt = keymap.modkeys.alt == true or keymap.modkeys.altgr == true
  mods.super = keymap.modkeys.super == true
  return mods
end

function TerminalView:mouse_position(x, y)
  local local_x = x - self.position.x - PADDING
  local local_y = y - self.position.y - PADDING
  local col = math.max(0, math.min(self.cols - 1, math.floor(local_x / self.cell_width)))
  local row = math.max(0, math.min(self.rows - 1, math.floor(local_y / self.cell_height)))
  local native_x = math.max(0, local_x) * self.native_cell_width / self.cell_width
  return col, row, native_x, math.max(0, local_y)
end

local function unescape_link_byte(hex)
  return string.char(tonumber(hex, 16))
end

local function unescape_link_path(path)
  path = path:gsub("%%(%x%x)", unescape_link_byte)
  if not path:find("[%z%c]") then return path end
end

local function local_path_from_uri(uri)
  local authority, path = uri:match("^[Ff][Ii][Ll][Ee]://([^/]*)(/.*)$")
  if not path then return nil end
  path = unescape_link_path(path)
  if not path then return nil end
  if authority ~= "" and authority:lower() ~= "localhost" then
    path = "\\\\" .. authority .. path:gsub("/", "\\")
  elseif path:match("^/[A-Za-z]:") then
    path = path:sub(2)
  end
  return path
end

local supported_uri_scheme = system_link.scheme

local function open_terminal_uri(view, uri)
  if not view.host or not require("core.machine_ports").parse(uri) then return system_link.open(uri) end
  if not valid_host(view.host) then return false end
  if fs.machine then return system_link.open(uri, nil, false) end
  local client = view.host_client
  if not client and not view.terminal_view then
    if not view.link_client then
      view.link_client = host_client(view.host)
      host_users[view.host] = (host_users[view.host] or 0) + 1
    end
    client = view.link_client
  end
  if not client then return false end
  if client == view.link_client and client.state ~= "ready" then
    local request = {}
    view.pending_uri = request
    core.add_thread(function()
      local deadline = system.get_time() + 10
      while view.link_client == client and view.pending_uri == request and client.state == "connecting"
          and system.get_time() < deadline do coroutine.yield(.05) end
      if view.link_client == client and view.pending_uri == request then
        view.pending_uri = nil
        system_link.open(uri, nil, client)
      end
    end)
    return true
  end
  return system_link.open(uri, nil, client)
end

-- The target of an OSC 8 link: a URI to open, or a local file or folder. `cwd(view)` gives the
-- folder for a link without a URI scheme. Only such a link reads it.
local function hyperlink_point(view, uri, cwd)
  local scheme = supported_uri_scheme(uri)
  if scheme and scheme ~= "file" then
    return { kind = "uri", uri = uri }
  end
  if view.host then return end
  if type(uri) ~= "string" or uri == "" or #uri > 32768 or uri:find("[%z%c]") then return end
  -- Split before decoding: %23 belongs to the file name, not the line range or heading.
  local base, fragment = uri:match("^([^#]+)#(.*)$")
  local first, last, heading
  if fragment then
    first, last = fragment:match("^L([1-9]%d*)%-L([1-9]%d*)$")
    first = tonumber(first or fragment:match("^L([1-9]%d*)$"))
    last = tonumber(last)
    if first then
      if first > 2147483647 or last and (last < first or last > 2147483647) then return end
    elseif require("core.markdown.vault_index").is_markdown(base) then
      heading = unescape_link_path(fragment)
      if not heading then return end
    else
      base = uri
    end
  else
    base = uri
  end
  local path
  if scheme == "file" then
    path = local_path_from_uri(base)
  else
    local target = unescape_link_path(base)
    path = target and text_poi_locations.candidate_path(target, cwd(view))
  end
  local info, pending = text_poi_locations.file_info(path, view.link_lookup)
  if pending or info and (info.type == "file" or info.type == "dir") then
    return { kind = "terminal-location", path = path, target_line = first, target_end_line = last,
      heading = heading ~= "" and heading or nil, pending_folder = pending }
  end
end

function TerminalView:activate_uri(uri)
  local scheme = supported_uri_scheme(uri)
  if not scheme then return false end
  if scheme ~= "file" then return open_terminal_uri(self, uri) end
  return self:activate_point_of_interest(hyperlink_point(self, uri, self.get_cwd))
end

local PLAIN_URI_PATTERNS = {
  "[Hh][Tt][Tt][Pp]://[^%s<>]+",
  "[Hh][Tt][Tt][Pp][Ss]://[^%s<>]+",
  "[Mm][Aa][Ii][Ll][Tt][Oo]:[^%s<>]+",
}

-- Calls `fn(first, last, uri)` for each URI in plain text. `last` is the byte after the match;
-- the URI leaves out punctuation that ends a sentence.
local function each_plain_uri(text, fn)
  for _, pattern in ipairs(PLAIN_URI_PATTERNS) do
    for first, value, last in text:gmatch("()(" .. pattern .. ")()") do
      local result = fn(first, last, (value:gsub("[%),%.%;]+$", "")))
      if result ~= nil then return result end
    end
  end
end

-- An OSC 8 link is the run of cells around a cell that have its URI, in reading order.
-- A label that wraps continues on the next row. A program that wraps the label itself, such as Pi,
-- ends the link at each row end and starts it again on the next row. Blank cells, such as box
-- padding, can be between the two parts.
function TerminalView:hyperlink_extent(col, row, uri)
  local cols, session = self.cols, self.session
  local function linked(index)
    return session:hyperlink(index % cols, math.floor(index / cols)) == uri
  end
  local filled = {}
  local function blank(index)
    local cell_row = math.floor(index / cols)
    if filled[cell_row] == nil then
      local data = session.row_text and session:row_text(cell_row)
      -- Without the row text, no cell counts as blank.
      filled[cell_row] = false
      if type(data) == "table" and type(data.text) == "string" then
        filled[cell_row] = {}
        for position, char_col in pairs(data.columns or {}) do
          if data.text:sub(position, position) ~= " " then filled[cell_row][char_col] = true end
        end
      end
    end
    return filled[cell_row] and not filled[cell_row][index % cols] or false
  end
  -- The next linked cell in one direction, over blank cells into the adjacent row only.
  local function next_linked(index, step)
    local limit = (math.floor(index / cols) + step) * cols + (step > 0 and cols - 1 or 0)
    limit = math.max(0, math.min(limit, self.rows * cols - 1))
    for probe = index + step, limit, step do
      if linked(probe) then
        return (probe == index + step or math.floor(probe / cols) ~= math.floor(index / cols))
          and probe or nil
      end
      if not blank(probe) then return nil end
    end
  end
  local first = row * cols + col
  local last = first
  while true do
    local previous = next_linked(first, -1)
    if not previous then break end
    first = previous
  end
  while true do
    local following = next_linked(last, 1)
    if not following then break end
    last = following
  end
  return {
    col = first % cols, row = math.floor(first / cols),
    end_col = last % cols, end_row = math.floor(last / cols),
  }
end

function TerminalView:point_of_interest_at(col, row, explicit_only)
  local uri = self.session:hyperlink(col, row)
  local point = hyperlink_point(self, uri, self.get_cwd)
  if point then return common.merge(point, self:hyperlink_extent(col, row, uri)) end
  if explicit_only then return nil end
  if not self.session.row_text then return nil end
  local data = self.session:row_text(row)
  if type(data) ~= "table" or type(data.text) ~= "string" then return nil end
  local function covers(first, last)
    local columns = data.columns or {}
    local first_col = columns[first]
    local last_col = columns[math.max(first, last - 1)]
    return first_col and last_col and col >= first_col and col <= last_col,
      first_col, last_col
  end
  local uri_point = each_plain_uri(data.text, function(first, last, value)
    local hit, first_col, last_col = covers(first, last)
    if hit then
      return {
        kind = "uri", uri = value,
        col = first_col, end_col = last_col, row = row, generation = data.generation,
      }
    end
  end)
  if uri_point then return uri_point end
  if self.host then return nil end
  for _, candidate in ipairs(text_poi_locations.extract_candidates(data.text, 128)) do
    local hit, first_col, last_col = covers(candidate.col, candidate.col2)
    if hit then
      local point = text_poi_locations.resolve_candidate(
        candidate, self:get_cwd(), "terminal-location", self.link_lookup
      )
      if point then
        point.col, point.end_col, point.row = first_col, last_col, row
        point.generation = data.generation
        return point
      end
    end
  end
  -- An absolute path without a line number, such as Pi's inline code. A path with spaces needs a link.
  for first, value in data.text:gmatch("%f[%a]()([A-Za-z]:[/\\][^%s:\"'<>|*?]*)") do
    value = value:gsub("[%.,;%)]+$", "")
    local hit, first_col, last_col = covers(first, first + #value)
    if hit then
      local info = text_poi_locations.file_info(value, self.link_lookup)
      if not info or (info.type ~= "file" and info.type ~= "dir") then return nil end
      return {
        kind = "terminal-location", path = common.normalize_path(value),
        col = first_col, end_col = last_col, row = row, generation = data.generation,
      }
    end
  end
end


local function same_point(a, b)
  if a and b and (a.image or b.image) then
    return a.image == b.image and a.id == b.id and a.placement_id == b.placement_id
      and a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height
  end
  return a and b and a.kind == b.kind and a.uri == b.uri and a.path == b.path
    and a.target_line == b.target_line and a.target_end_line == b.target_end_line
    and a.target_col == b.target_col and a.heading == b.heading
    and a.generation == b.generation and a.col == b.col and a.row == b.row
end

-- Use pixel bounds, including placement offsets and the terminal's fractional grid scale.
function TerminalView:mouse_point_at(x, y)
  if not self:contains_terminal_cell(x, y) then return nil end
  local col, row = self:mouse_position(x, y)
  local point = self:point_of_interest_at(col, row, not keymap.modkeys.ctrl)
  if point then return point end
  -- Images own their clicks, like explicit links, even when the program tracks the mouse.
  local scale = self.cell_width / self.native_cell_width
  local px = x - self.position.x - PADDING
  local py = y - self.position.y - PADDING
  local hit
  for _, image in ipairs(self.snapshot.images or {}) do
    if px >= image.x * scale and px < (image.x + image.width) * scale
        and py >= image.y and py < image.y + image.height
        and (not hit or image_order(hit, image)) then
      hit = image
    end
  end
  if hit then
    return { kind = "image", image = hit.canvas, id = hit.id, placement_id = hit.placement_id,
      x = hit.x, y = hit.y, width = hit.width, height = hit.height }
  end
end

-- Explicit links show their targets on hover. Ctrl also enables plain-text detection. Images show only the hand cursor.
function TerminalView:hover_point_at(col, row)
  self.hover_cell = { col = col, row = row, ctrl = keymap.modkeys.ctrl == true }
  self.hover_point = self.hover_x and self:mouse_point_at(self.hover_x, self.hover_y)
    or self:point_of_interest_at(col, row, not keymap.modkeys.ctrl)
  -- An explicit link owns its click immediately. Show the target only after the Machine confirms it.
  if self.hover_point and self.hover_point.pending_folder then self.hover_point = nil end
  self.cursor = self.hover_point and "hand" or "arrow"
  set_link_tooltip(self, self.hover_point)
  core.redraw = true
end

function TerminalView:clear_point_hover()
  self.link_tooltip = nil
  if not self.hover_point and not self.hover_cell and self.cursor == "arrow" then return false end
  self.hover_point = nil
  self.hover_cell = nil
  self.cursor = "arrow"
  core.redraw = true
  return true
end

function TerminalView:on_mouse_left()
  TerminalView.super.on_mouse_left(self)
  if self.uri_gesture then self.uri_gesture.cancelled = true end
  self:clear_point_hover()
  self:report_mouse_left()
  self.find:on_mouse_left()
end

function TerminalView:contains_terminal_cell(x, y)
  local left = self.position.x + PADDING
  local top = self.position.y + PADDING
  return x >= left and y >= top
    and x < left + self.cols * self.cell_width
    and y < top + self.rows * self.cell_height
end

-- Opens a folder in a File Tree, an image in the Image Overlay, or a file at its line.
local function open_location(view, point, opts)
  if not point.path or view.host then return false end
  opts = opts or {}
  local pane = opts.pane or panes.pane_for_view(view)
  if point.pending_folder then
    -- Keep only the last click. A late reply must not replace another View or take focus back.
    local owner, active = panes.pane_for_view(view), core.active_view
    local function ready()
      if view.pending_location ~= ready then return end
      view.pending_location = nil
      if core.active_view == active and owner and owner.current_view == view and panes.pane_for_view(view) == owner then
        open_location(view, point, opts)
      end
    end
    if not require("core.machine_folders").list(point.pending_folder, ready) then
      view.pending_location = ready
      return true
    end
  end
  local info = text_poi_locations.file_info(point.path)
  if point.pending_folder and not info then
    core.warn("Could not open the link: %s", point.path)
    return false
  end
  if info and info.type == "dir" then
    core.log_quiet("Terminal folder link: opening a File Tree at %s", point.path)
    return require("plugins.filetree").open_path(point.path, {
      source_pane = pane,
      placement = opts.placement or "current",
      reason = "terminal-folder-link",
    }) ~= nil
  end
  -- Machine images open in an Image View, which reads through the Machine instead of the local canvas loader.
  if image_formats.is_supported(point.path) and not fs.on_machine(point.path) then
    core.log_quiet("Terminal image link: opening Image Overlay for %s", point.path)
    return require("core.image_overlay").open(point.path)
  end
  local editor = core.open_file(point.path, {
    pane = pane,
    placement = opts.placement or "current",
    focus = opts.preserve_focus ~= true,
    line = point.target_line or 1,
    col = point.target_col or 1,
    line2 = point.target_end_line,
    col2 = point.target_end_line and math.huge,
  })
  if editor then editor.__markdown_link_waiting = nil end
  if editor and point.heading and not fs.on_machine(point.path) then
    local index = require("core.markdown.vault_index").index_for_path(point.path)
    local buffer, active = editor.buffer, core.active_view
    local revision = not buffer:is_loading() and buffer.text_revision
    local selection = table.concat(editor:get_selection_state().selections, ":")
    local scroll, request = editor.scroll.to.y, {}
    editor.__markdown_link_waiting = request
    local function current()
      local owner = panes.pane_for_view(editor)
      return owner and owner.current_view == editor and editor.buffer == buffer and core.active_view == active
        and editor.__markdown_link_waiting == request and editor.scroll.to.y == scroll
        and (not revision or buffer.text_revision == revision)
        and table.concat(editor:get_selection_state().selections, ":") == selection
    end
    index:resolve_buffer_subtarget(buffer, { type = "heading", text = point.heading }, current,
      function(target, reason)
        editor.__markdown_link_waiting = nil
        if not target then
          core.warn("Markdown heading not found: %s#%s (%s)", point.path, point.heading, reason)
          return
        end
        editor:with_selection_state(function()
          buffer:set_selection(target.line, 1)
          editor:scroll_to_line(target.line, false, false)
        end)
      end)
  end
  return editor ~= nil
end

function TerminalView:activate_point_of_interest(point, opts)
  if not point then return false end
  self.pending_location = nil
  if point.image then
    -- The drawn canvas holds only the placement's crop, such as the rows that Pi shows.
    local image = self.session and self.session:image(point.id)
    core.log_quiet("Terminal image %s: opening Image Overlay with the %s image",
      tostring(point.id), image and "complete" or "drawn")
    return require("core.image_overlay").open_image(image or point.image, {
      label = "Terminal image",
    })
  end
  if point.uri then return self:activate_uri(point.uri) end
  return open_location(self, point, opts)
end

local link_menu = require "core.context_menu"
local file_link_menu = require "core.file_link_menu"

command.add(function(view, point)
  return view and point and point.path and not fs.machine
end, {
  ["terminal:open_link_in_anvil"] = function(view, point) open_location(view, point) end,
})

-- Build actions from the resolved target, not the label printed by the program.
local function file_link_items(view, point, right_click)
  if fs.machine or view.host or not point or not point.path then return end
  return file_link_menu.items(point.path, {
    open = { command = "terminal:open_link_in_anvil", args = { view, point } },
    text = point.heading ~= nil,
    target_line = point.target_line,
    right_click = right_click,
  })
end

local function click_link(view, point, x, y)
  local items = file_link_items(view, point, false)
  if items then return link_menu.open(x, y, items) end
  return view:activate_point_of_interest(point)
end

require("core.poi").add_activation_provider("terminal-cursor", {
  point_at_caret = function(_, view)
    if not view:is(TerminalView) or not view.session then return nil end
    local cursor = view.snapshot and view.snapshot.cursor
    if not cursor or not cursor.visible then return nil end
    local point = view:point_of_interest_at(cursor.x, cursor.y)
    if point then point.alternate_placement = "new" end
    return point
  end,
})

-- Terminal Text Capture links: the capture's OSC 8 links, then the plain URIs and file locations
-- outside them. Each link is a Point of Interest.

local function capture_root(view)
  return view.terminal_capture.root
end

local function blank(text)
  return not text:find("%S")
end

-- The links of one line, in column order. Links do not overlap.
function TerminalTextCaptureView:line_links(line)
  local links = self.capture_links[line]
  if links then return links end
  links = {}
  local text = (self.buffer.lines[line] or ""):gsub("\n$", "")
  local function add(col1, col2, point)
    if col2 <= col1 then return end
    for _, link in ipairs(links) do
      if col1 < link.col2 and col2 > link.col then return end
    end
    point.line, point.col, point.line2, point.col2 = line, col1, line, col2
    point.text_bounds = true
    point.hover_group = {}
    links[#links + 1] = point
  end
  for _, link in ipairs(self.terminal_capture.links[line] or {}) do
    add(link.col1, link.col2, { kind = "uri", uri = link.uri, hyperlink = true })
  end
  each_plain_uri(text, function(first, _, uri)
    add(first, first + #uri, { kind = "uri", uri = uri })
  end)
  for _, point in ipairs(location_list.points_on_line(self.text_capture_data.file_locations, line)) do
    if point.line2 == line then add(point.col, point.col2, point) end
  end
  table.sort(links, function(a, b) return a.col < b.col end)
  -- A program that wraps a link label itself, such as Pi, ends the link at the row end and starts
  -- it again on the next row. The two parts are one link.
  local first = links[1]
  if first and first.hyperlink and line > 1 and blank(text:sub(1, first.col - 1)) then
    local above = self:line_links(line - 1)
    local previous = above[#above]
    if previous and previous.hyperlink and previous.uri == first.uri
        and blank(self.buffer.lines[line - 1]:sub(previous.col2)) then
      first.hover_group = previous.hover_group
    end
  end
  self.capture_links[line] = links
  return links
end

function TerminalTextCaptureView:set_file_locations(data)
  self.text_capture_data.file_locations = data
  self.capture_links = {}
  self:invalidate_line_render("terminal-text-capture-styles")
end

-- Remote navigation goes through file locations only. Local navigation goes through all links.
function TerminalTextCaptureView:first_point_of_interest(direction)
  local data = self.text_capture_data.file_locations
  local point = location_list.point(data, direction > 0 and 1 or location_list.count(data))
  return point, not point and "empty" or nil
end

function TerminalTextCaptureView:next_point_of_interest(direction, opts)
  local line, col = self.buffer:get_selection()
  if opts and opts.remote then
    return location_list.next(self.text_capture_data.file_locations, direction, line, col)
  end
  local last = direction > 0 and #self.buffer.lines or 1
  for row = line, last, direction do
    local links = self:line_links(row)
    local first, stop = 1, #links
    if direction < 0 then first, stop = #links, 1 end
    for index = first, stop, direction do
      local link = links[index]
      if row ~= line or (direction > 0 and link.col > col) or (direction < 0 and link.col < col) then
        return link
      end
    end
  end
  -- Tell "no more links" from "no links".
  for row = 1, #self.buffer.lines do
    if #self:line_links(row) > 0 then return nil, "boundary" end
  end
  return nil, "empty"
end

function TerminalTextCaptureView:get_point_of_interest_at(line, col)
  local trailing
  for _, link in ipairs(self:line_links(line)) do
    if col >= link.col and col < link.col2 then return link, true end
    if col == link.col2 then trailing = link end
  end
  -- The caret can sit just after a link. A link starting there still takes priority.
  return trailing, true
end

function TerminalTextCaptureView:activate_point_of_interest(point, opts, x, y)
  self.pending_location = nil
  if point.uri then
    local target = hyperlink_point(self, point.uri, capture_root)
    if not target then
      core.warn("Could not open the link: %s", point.uri)
      return false
    end
    if target.uri then return open_terminal_uri(self, target.uri) end
    point = target
  end
  if x then
    local items = file_link_items(self, point, false)
    if items then return link_menu.open(x, y, items) end
  end
  return open_location(self, point, opts)
end

function TerminalTextCaptureView:link_at_position(x, y)
  local hit = self:get_render_fragment_at_position(x, y)
  return hit and hit.fragment.capture_link
end

function TerminalTextCaptureView:context_menu(x, y)
  local link = x and self:link_at_position(x, y)
  if link and link.uri then link = hyperlink_point(self, link.uri, capture_root) end
  return file_link_items(self, link, true)
    or TerminalTextCaptureView.super.context_menu(self, x, y)
end

function TerminalTextCaptureView:on_mouse_moved(x, y, ...)
  local handled = TerminalTextCaptureView.super.on_mouse_moved(self, x, y, ...)
  local fragment = self.hovered_render_fragment
  self.hover_x, self.hover_y = x, y
  set_link_tooltip(self, fragment and fragment.capture_link)
  return handled
end

function TerminalTextCaptureView:on_mouse_left()
  self.link_tooltip = nil
  return TerminalTextCaptureView.super.on_mouse_left(self)
end

-- A click opens a link. A drag from a link selects text, as in the Terminal View.
function TerminalTextCaptureView:on_mouse_pressed(button, x, y, clicks)
  local mods = keymap.modkeys
  self.link_press = button == "left" and clicks == 1 and not (mods.ctrl or mods.shift or mods.alt)
    and self:link_at_position(x, y) or nil
  return TerminalTextCaptureView.super.on_mouse_pressed(self, button, x, y, clicks)
end

function TerminalTextCaptureView:on_mouse_released(button, x, y, ...)
  local link = self.link_press
  self.link_press = nil
  local handled = TerminalTextCaptureView.super.on_mouse_released(self, button, x, y, ...)
  if link and button == "left" and not self.buffer:has_selection()
      and self:link_at_position(x, y) == link then
    local opened = self:activate_point_of_interest(link, nil, x, y)
    core.log_quiet("Terminal Text Capture link %s: %s", opened and "opened" or "failed",
      link_target_text(link))
  end
  return handled
end

function TerminalTextCaptureView:update()
  TerminalTextCaptureView.super.update(self)
  update_link_tooltip(self)
end

function TerminalTextCaptureView:draw()
  TerminalTextCaptureView.super.draw(self)
  if self.link_tooltip and self.link_tooltip.visible then
    core.root_panel:defer_draw(TerminalView.draw_link_tooltip, self)
  end
end

function TerminalView:refresh_snapshot()
  if not self.session then return end
  self:clear_point_hover()
  self.snapshot = self.session:snapshot(self.snapshot)
  core.redraw = true
end

function TerminalView:on_mouse_pressed(button, x, y, clicks)
  if self.state == "deferred" and button == "left" then
    core.set_active_view(self)
    self:resume_deferred_session()
    return true
  end
  if not self.session then return false end
  self:uncover_pi_launch()
  if self.find:on_mouse_pressed(button, x, y, clicks) then return true end
  local scrollbar = self.v_scrollbar:on_mouse_pressed(button, x, y, clicks)
  if scrollbar then
    self:clear_point_hover()
    if scrollbar ~= true then self:scroll_to_percent(scrollbar) end
    return true
  end
  core.set_active_view(self)
  -- A right-click copies the selection and clears it, as in Windows Terminal. A program that tracks the mouse
  -- does not see that click. Without a selection, a right-click pastes. A program that tracks the mouse gets
  -- that click instead, unless Shift is held.
  if button == "right" then
    local text = self.session:selected_text()
    if text and text ~= "" then
      system.set_clipboard(text)
      self.session:clear_selection()
      self.right_click_handled = true
      core.log_quiet("Terminal right-click copied %d byte(s)", #text)
      self:refresh_snapshot()
      return true
    end
    local items = file_link_items(self, self:mouse_point_at(x, y), true)
    if items then return link_menu.open(x, y, items, { button = "right" }) end
    if not (self.snapshot and self.snapshot.mouse_tracking) or keymap.modkeys.shift then
      local pasted = self:paste(system.get_clipboard())
      self.right_click_handled = true
      core.log_quiet("Terminal right-click paste: %s", tostring(pasted))
      return true
    end
    -- A program that gets the click can paste from the clipboard of the computer that it runs on, as Pi does. On a
    -- Machine, the click waits until the Machine has this PC's clipboard text, so the paste matches Ctrl+V.
    local machine, supported = self:shell_machine(), false
    for _, name in ipairs(machine and machine.features or {}) do supported = supported or name == "clipboard.set" end
    if supported then
      local _, _, pixel_x, pixel_y = self:mouse_position(x, y)
      local modifiers, session = mouse_modifiers(), self.session
      self.right_click_handled = true
      machine:request("clipboard.set", {}, system.get_clipboard() or "", function(err)
        if err then core.log_quiet("Terminal right-click: the Machine kept its clipboard: %s", err.message or err.code) end
        if self.session ~= session then return end
        self:send_mouse("press", "right", pixel_x, pixel_y, modifiers)
        self:send_mouse("release", "right", pixel_x, pixel_y, modifiers)
      end)
      return true
    end
  end
  local col, row, pixel_x, pixel_y = self:mouse_position(x, y)
  self.pending_selection_drag = nil
  -- Explicit links open on click. Plain-text targets still need Ctrl.
  if button == "left" and self:contains_terminal_cell(x, y) then
    local point = self:mouse_point_at(x, y)
    if point then
      self.uri_gesture = { point = point, col = col, row = row, cancelled = false }
      if keymap.modkeys.ctrl then return true end
    end
  end
  local tracking = self.snapshot and self.snapshot.mouse_tracking
  if tracking and not keymap.modkeys.shift and not self.uri_gesture then
    self.selection_start = nil
    self.selection_autoscroll = nil
    self.session:reset_selection_gesture()
    self.mouse_button = button
    self.session:clear_selection()
    self:send_mouse("press", button, pixel_x, pixel_y, mouse_modifiers())
  elseif button == "left" then
    self.selection_start = true
    self.session:selection_gesture(
      "press", col, row, pixel_x, pixel_y, clicks or 1,
      keymap.modkeys.alt == true
    )
    self:refresh_snapshot()
  end
  return true
end

function TerminalView:on_mouse_moved(x, y, dx, dy)
  if not self.session then return false end
  if self.uri_gesture then
    if not self:contains_terminal_cell(x, y) then
      self.uri_gesture.cancelled = true
    else
      local col, row = self:mouse_position(x, y)
      local point = self:mouse_point_at(x, y)
      local target = self.uri_gesture.point
      if col ~= self.uri_gesture.col or row ~= self.uri_gesture.row
          or not same_point(point, target) then
        self.uri_gesture.cancelled = true
      end
    end
    -- A normal link press also starts selection, so dragging keeps selecting text.
    if not self.selection_start then return true end
  end
  local scrollbar = self.v_scrollbar:on_mouse_moved(x, y, dx or 0, dy or 0)
  if scrollbar then
    self:clear_point_hover()
    self:report_mouse_left()
    if scrollbar ~= true then self:scroll_to_percent(scrollbar) end
    return true
  end
  local col, row, pixel_x, pixel_y = self:mouse_position(x, y)
  local find_cursor = not self.selection_start and self.find:on_mouse_moved(x, y)
  if find_cursor then
    self:clear_point_hover()
    self:report_mouse_left()
    self.cursor = find_cursor
    return true
  end
  if self:contains_terminal_cell(x, y) and not self.selection_start then
    self.hover_x, self.hover_y = x, y
    local cell = self.hover_cell
    if #(self.snapshot.images or {}) > 0
        or not (cell and cell.col == col and cell.row == row and cell.ctrl == (keymap.modkeys.ctrl == true)) then
      self:hover_point_at(col, row)
    end
  else
    self:clear_point_hover()
  end
  if keymap.modkeys.ctrl then return self.hover_point ~= nil end
  if self.selection_start then
    -- Each drag step refreshes the whole snapshot. A busy machine can queue hundreds of motions before a frame,
    -- so only the latest one is applied, once per frame.
    self.pending_selection_drag = { x = x, y = y, rectangle = keymap.modkeys.alt == true }
    core.redraw = true
    return true
  end
  if self.snapshot and self.snapshot.mouse_tracking then
    if self.mouse_button or self:contains_terminal_cell(x, y) then
      self:send_mouse("motion", self.mouse_button, pixel_x, pixel_y, mouse_modifiers())
    else
      self:report_mouse_left()
    end
    return true
  end
  return false
end

function TerminalView:on_mouse_released(button, x, y)
  if not self.session then return false end
  local selected = self.selection_start and button == "left"
  if selected then
    self:apply_selection_drag()
    local col, row = self:mouse_position(x, y)
    self.session:selection_gesture("release", col, row, 0, 0, 1, false)
    self.selection_start = nil
    self.selection_autoscroll = nil
  end
  if self.uri_gesture and button == "left" then
    local gesture = self.uri_gesture
    self.uri_gesture = nil
    local inside = self:contains_terminal_cell(x, y)
    local col, row = self:mouse_position(x, y)
    local point = self:mouse_point_at(x, y)
    local target = gesture.point
    if inside and not gesture.cancelled and col == gesture.col and row == gesture.row
        and same_point(point, target) then
      local opened = click_link(self, target, x, y)
      core.log_quiet("Terminal target %s: %s", opened and "opened" or "failed",
        target.image and "image" or target.uri or target.path)
    end
    return true
  end
  if button == "right" and self.right_click_handled then
    self.right_click_handled = nil
    return true
  end
  local _, _, pixel_x, pixel_y = self:mouse_position(x, y)
  if selected then return true end
  if self.v_scrollbar.dragging then
    self.v_scrollbar:on_mouse_released(button, x, y)
    return true
  end
  if self.snapshot and self.snapshot.mouse_tracking then
    self:send_mouse("release", button, pixel_x, pixel_y, mouse_modifiers())
    self.mouse_button = nil
    return true
  end
  return false
end

function TerminalView:on_mouse_wheel(delta_y)
  return self:scroll_wheel(delta_y)
end

function TerminalView:scroll_wheel(delta_y, x, y)
  if not self.session then return false end
  if not keymap.modkeys.shift then
    x, y = x or core.root_panel.mouse.x, y or core.root_panel.mouse.y
    local _, _, pixel_x, pixel_y = self:mouse_position(x, y)
    local button = delta_y > 0 and "four" or "five"
    -- Input follows live terminal modes, not the last display snapshot.
    self.wheel_modifiers = self.wheel_modifiers or {}
    local sent, encoded = self:send_mouse("press", button, pixel_x, pixel_y, mouse_modifiers(self.wheel_modifiers))
    core.log_quiet(
      "Terminal session %d wheel: delta=%s position=%.1f,%.1f sent=%s encoded=%s snapshot_tracking=%s",
      self.log_id, tostring(delta_y), pixel_x, pixel_y, tostring(sent), tostring(encoded),
      tostring(self.snapshot and self.snapshot.mouse_tracking)
    )
    if encoded then return true end
  end
  local delta = delta_y > 0 and -3 or 3
  core.log_quiet("Terminal session %d wheel: route=history delta=%d shift=%s",
    self.log_id, delta, tostring(keymap.modkeys.shift == true))
  if self.session:scroll("delta", delta) then
    self:clear_point_hover()
    self.snapshot = self.session:snapshot(self.snapshot)
    core.redraw = true
    return true
  end
  return false
end

-- The session status for a close or quit decision. An existing host can run a command before its first busy report.
-- A new shell runs none until its host reports, so it counts as starting.
function TerminalView:close_status()
  if not self.session then return { kind = self.state, error = self.launch_error } end
  local _, status = self.session:update()
  local attachments = status.attach_count or 0
  if not self.existing_host and status.busy == nil and
      (status.kind == "reconnecting" and attachments == 0 or status.kind == "running" and attachments <= 1) then
    return { kind = "starting" }
  end
  return status
end

function TerminalView:bind_shared_pane(id)
  self.shared_id = id
  if self.remote then self.remote.pane = id end
  if self.session and self.session.bind_pane and
      (self.remote and self.remote.pane_identity or not self.remote and self.pane_identity) then
    self.session:bind_pane(id)
  end
end

local function needs_close_confirmation(status, self_close)
  local idle_pi = status.agent_app == "pi"
    and (status.agent_state == "idle" or status.agent_state == "done")
  return status.kind == "reconnecting"
    or (status.kind == "running" and status.busy ~= false and not idle_pi and not self_close)
end

function TerminalView:can_close(approve, caller)
  self.detach_on_close = nil
  if not self.session then approve(); return end
  local status = self:close_status()
  -- The control server supplies this identity, not the tool's arguments. Approve only this session's busy check.
  local self_close = caller ~= nil and caller ~= "local" and caller == self.session_id
  -- A new Pi that still starts has no conversation to lose.
  local launch = self:launching_pi()
  local needs_end = not (launch and launch.fresh) and needs_close_confirmation(status, self_close)
  if needs_end and status.kind == "running" and (status.views or status.clients or 0) > 1 then
    self.detach_on_close = self.session
  end
  if not needs_end or self.detach_on_close then
    core.log_quiet("Terminal session %d closed without confirmation: busy=%s app=%s agent=%s self_close=%s",
      self.log_id, tostring(status.busy), tostring(status.agent_app), tostring(status.agent_state), tostring(self_close))
    approve()
    return
  end
  core.log_quiet("Terminal session %d requested close confirmation: state=%s busy=%s",
    self.log_id, tostring(status.kind), tostring(status.busy))
  core.nag_view:show("Running Terminal", "End this Terminal Session and its running command?", {
    { text = "End", action = "end" },
    { text = "Cancel", action = "cancel", default_yes = true, default_no = true },
  }, function(item)
    core.log_quiet("Terminal session %d close decision: %s", self.log_id, item.action)
    if item.action == "end" then approve() end
  end)
end

function TerminalView:detach_session()
  self:clear_point_hover()
  require("core.control_runtime").release(self)
  if not self.session then return end
  if self.vt_trace_path then self:stop_vt_trace() end
  self.session:detach()
  self.session = nil
  self.agent_resume_command, self.agent_resume_session, self.interrupted_input = nil, nil, nil
  self.running, self.state = false, "detached"
  if core.request_workspace_save then core.request_workspace_save("terminal detach") end
  core.log_quiet("Terminal session %d detached: id=%s", self.log_id, tostring(self.session_id))
end

-- Why the View cannot move to another Project, or nil when it can. Its host must accept a new Project.
function TerminalView:move_refusal()
  -- Pi reads its Project once, at its start.
  if self.host then return "This Terminal works on the Project's Machine. It cannot move to another Project" end
  if self.state ~= "running" or not self.session or not self.session_id then
    return "Only a running Terminal Session can move to another Project"
  end
  if self.machine then
    if not self.remote.carrying or not self.remote.movable then return "The Machine cannot move this Terminal Session" end
    return nil
  end
  local record = session_record(self.session_id)
  if not record or not record.movable then
    return "This Terminal Session started before Terminals could move. Open a new Terminal Session"
  end
end

-- Gives the session up after another Project attached it. Closing the View then leaves the session running.
function TerminalView:release_session()
  core.log_quiet("Terminal session %d released: id=%s", self.log_id, tostring(self.session_id))
  self.session_id = nil
end

-- Attaches the View again to its session after a move to another Project failed.
function TerminalView:reattach_session()
  if self.session or not self.session_id then return false end
  if self.machine then
    self:start_session {session_id = self.session_id, restore = "transfer"}
    return self.session ~= nil
  end
  local record, record_error = session_record(self.session_id)
  local native = record and terminal_native()
  local session, start_error
  if native then
    local options = session_colors()
    options.cell_width, options.cell_height = self.native_cell_width, self.cell_height
    options.cwd, options.shell = self.launch_options.cwd, self.launch_options.shell
    options.scrollback_lines = terminal_config.scrollback_lines
    options.project_path = self:record_project_path()
    options.session_id, options.host_pid = record.session_id, record.host_pid
    options.resume_pending = record.resume_pending
    options.pane_attach = record.pane_attach
    if record.pane_identity then options.shared_id = self.shared_id end
    options.host_creation_time, options.pipe_name = record.host_creation_time, record.pipe_name
    session, start_error = native.new(options)
  end
  if not session then
    core.log_quiet("Terminal Session %s reattach failed: %s", tostring(self.session_id),
      tostring(start_error or record_error))
    return false
  end
  self.record_project = record.movable and record.project_path or nil
  if record.resume_pending then self:restore_interrupted_command(record) end
  self:adopt_session(session)
  self.existing_host = true
  core.log_quiet("Terminal Session %s reattached", tostring(self.session_id))
  return true
end

function TerminalView:on_workspace_close()
  if core.terminal_quit_actions and core.terminal_quit_actions[self] == "end" then self:end_session()
  else self:detach_session() end
end

-- Ends the shell, but its host keeps the session record and screen. The next start revives the session
-- in this Pane with the same ID, so its Snooze, seen time and Pi session stay.
function TerminalView:end_session()
  self:clear_point_hover()
  require("core.control_runtime").release(self)
  if not self.session then return end
  if self.vt_trace_path then self:stop_vt_trace() end
  self.session:stop()
  self.session = nil
  self.running, self.state = false, "ended"
  core.log_quiet("Terminal session %d ended for revival: id=%s", self.log_id, tostring(self.session_id))
end

-- Whether Anvil can end the shell and revive it later. A Machine keeps no ended sessions, and another View or
-- device keeps a shared shell running.
function TerminalView:can_unload()
  if self.state ~= "running" or not self.session or not self.session_id or self.machine or self.host then return false end
  local status = self:close_status()
  return (status.views or status.clients or 0) <= 1
end

-- What an unload would interrupt, as a short text, or nil when the shell or its Pi is idle. Pi's Agent Status alone is
-- not enough: an idle Pi can own background commands or an SSH connection. Pi reports these to this Project
-- (`core.control`). A Pi that does not report them counts as not idle.
function TerminalView:unload_blocker()
  local status = self:close_status()
  if status.kind ~= "running" or status.busy == nil then return "starting" end
  if status.busy == false then return nil end
  if status.agent_app ~= "pi" then return "running a command" end
  local state = status.agent_state
  if state == "blocked" then return "waiting for you" end
  if state ~= "idle" and state ~= "done" and state ~= "error" or status.agent_step then return "working" end
  local peer = require("core.control_runtime").peer(self.session_id)
  if not peer or not peer.hold then return "background work unknown" end
  if peer.busy then return "working" end
  if #peer.hold > 0 then return table.concat(peer.hold, ", ") end
end

-- Ends the shell to free its memory. The View keeps its Pane and revives the session as after a restart: when its
-- Pane shows, or on Enter or a click when the user unloaded it in view.
function TerminalView:unload()
  local record, err = session_record(self.session_id)
  if not record then return nil, err end
  self.unloaded_in_view = panes.is_visible(panes.pane_for_view(self)) and system.window_should_render(core.window) or nil
  self.find:close(true)
  self:end_session()
  self.unloading, self.revival_attempted = true, nil
  self:defer_session(record)
  core.redraw = true
  return true
end

-- Pi ended without a quit, for example because Windows ran out of memory. The host keeps such a Pi's status after its
-- process ended. Only the user ends a Pi, so the View unloads: its Pane keeps the title and the conversation, and
-- resumes Pi when the user shows the Pane or presses Enter. Pi does not start again by itself while memory is short.
function TerminalView:unload_stopped_pi(status)
  if status.kind ~= "running" or status.replaying or status.busy ~= false or status.agent_app ~= "pi"
      or status.agent_state ~= "error" or self.agent_resume_command or not self:can_unload() then return false end
  local record = session_record(self.session_id)
  if not record or not record.resume_pending or not self:unload() then return false end
  self.pi_stopped, self.agent_app, self.agent_state = true, "pi", "error"
  core.log_quiet("Terminal Session %s: Pi stopped; keep its conversation until the Pane shows", self.session_id)
  if core.request_workspace_save then core.request_workspace_save("Pi stopped") end
  return true
end

function TerminalView:on_close(reopen)
  self.pi_launch = nil
  require("core.control_runtime").release(self)
  -- Approval to leave a shared shell is not approval to end it if the count changes.
  if self.session and self.detach_on_close == self.session then self:detach_session() end
  self.detach_on_close = nil
  local retained = false
  -- A detached session belongs to its host or another Workspace. Only a live session ends for Reopen.
  -- The Machine keeps no closed sessions. Reopen starts a new shell there in the same folder.
  -- An independent View keeps the shell running. Reopen attaches it again without a closed record.
  local status = self.session and select(2, self.session:update()) or {}
  local shared = (status.views or status.clients or 0) > 1
  if self.remote and self.session then
    core.log_quiet("Closing Machine Terminal View: id=%s clients=%s views=%s access=%s", tostring(self.remote.id),
      tostring(status.clients), tostring(status.views), tostring(self.remote.client.level))
  end
  if reopen and (self.session or self.state == "deferred") and self.session_id and not self.machine and not shared then
    local file, err = io.open(closed_session_path(self.session_id), "wb")
    if file then retained, err = file:close() end
    if retained then
      require("core.pane_report").set_session_closed(self.session_id, true)
      self:end_session()
      core.log_quiet("Terminal Session %s retained for Reopen Closed Pane", self.session_id)
    else
      core.error("Could not keep Terminal Session for Reopen: %s", tostring(err))
    end
  end
  self:clear_point_hover()
  self.find:close(true)
  self.running, self.state = false, "closed"
  if self.session then
    if self.vt_trace_path then self:stop_vt_trace() end
    local stats = self.session.stats and self.session:stats() or {}
    if self.remote and not shared then require("core.machine_terminal").closing(self.remote) end
    self.session:close()
    self.session = nil
    core.log_quiet(
      "Terminal session %d closed: read=%d parsed=%d queued=%d rejected=%d",
      self.log_id, stats.output_bytes_read or 0, stats.output_bytes_parsed or 0,
      stats.input_bytes_queued or 0, stats.rejected_writes or 0
    )
  end
  TerminalView.super.on_close(self)
  if self.session_id and not retained and not self.machine then M.cleanup_records(self.session_id) end
end

function M.open(options)
  options = options or {}
  return panes.place(function() return TerminalView(options, true) end, {
    pane = options.pane,
    placement = options.placement or "current",
    direction = options.direction,
    focus = options.focus,
    preserve_focus = options.preserve_focus,
    reason = options.reason or "terminal-open",
  })
end

function M.open_views()
  local open = {}
  for _, pane in ipairs(panes.ordered()) do
    for _, view in ipairs(panes.views(pane)) do
      if view.terminal_view then open[#open + 1] = view end
    end
  end
  return open
end

local prepared_shell = { name = "Terminal" }
local prepared_pi = { name = "Pi", pi = true }
local preparation_visible = false

local function same_launch(a, b)
  return (a.shell or "") == (b.shell or "")
    and common.path_equals(a.cwd, b.cwd)
    and common.path_equals(a.project_path, b.project_path)
    and a.scrollback_lines == b.scrollback_lines
end

local function discard_prepared(slot)
  if slot.session then
    slot.session:close()
    core.log_quiet("Prepared %s discarded", slot.name)
  end
  slot.session, slot.options, slot.after, slot.failed, slot.started, slot.command_sent = nil, nil, nil, nil, nil, nil
  slot.ready = nil
end

function M.discard_prepared_session()
  discard_prepared(prepared_shell)
  discard_prepared(prepared_pi)
end

local function prepared_ready(slot, status)
  return status.kind == "running" and not status.replaying
    and (not slot.pi or (status.agent_app == "pi" and status.agent_state == "idle"))
end

local function prepare(slot, options, visible)
  if slot.options and not same_launch(slot.options, options) then discard_prepared(slot) end
  if not slot.session and not visible then return false end
  if not slot.options then slot.options, slot.after = options, system.get_time() + 1 end
  if slot.failed or system.get_time() < slot.after then return false end
  if not slot.session then
    local native, err = terminal_native()
    if native then
      local launch = common.merge(session_colors(), options)
      launch.cols, launch.rows = 80, 24
      launch.cell_width = math.max(1, math.ceil(style.terminal_font:get_width("M")))
      launch.cell_height = math.max(1, math.ceil(style.terminal_font:get_height()))
      launch.prepared = true
      slot.session, err = native.new(launch)
      slot.started = system.get_time()
    end
    if not slot.session then
      slot.failed = true
      core.log_quiet("%s preparation failed: %s", slot.name, tostring(err))
      return false
    end
    core.log_quiet("%s preparation started: cwd=%s", slot.name, options.cwd)
  end
  local _, status = slot.session:update()
  if slot.pi and not slot.command_sent and status.kind == "running" and not status.replaying then
    slot.command_sent = slot.session:write("pi\r")
  end
  if prepared_ready(slot, status) then slot.ready = true; return true end
  if status.kind == "failed" or status.kind == "exited" or status.kind == "closed"
      or (slot.pi and slot.ready and status.agent_app ~= "pi")
      or (slot.pi and system.get_time() - slot.started >= 30) then
    slot.session:close()
    slot.session, slot.failed = nil, true
    core.log_quiet("%s preparation ended: %s", slot.name,
      status.error or (status.kind == "running" and "Pi did not remain idle" or status.kind))
    return false
  end
  return false
end

local function preparation_permissions()
  local enabled = PLATFORM == "Windows" and not fs.machine
  return system.terminal_preparation(
    enabled and prepared_shell.opened and terminal_config.prepare_session or false,
    enabled and prepared_pi.opened and terminal_config.prepare_pi or false)
end

local function prepare_slot(slot, allowed, visible)
  if system.is_session_ending() then return false end
  if not allowed then
    discard_prepared(slot)
    return false
  end
  return prepare(slot, {
    shell = terminal_config.shell,
    cwd = start_directory(slot.pi and "project" or terminal_config.cwd_mode),
    project_path = project_path("project"),
    scrollback_lines = terminal_config.scrollback_lines,
  }, visible)
end

function M.prepare_session()
  local allowed = preparation_permissions()
  return prepare_slot(prepared_shell, allowed, true)
end

function M.prepare_pi_session()
  local _, allowed = preparation_permissions()
  return prepare_slot(prepared_pi, allowed, true)
end

function M.update_prepared_sessions(visible)
  if visible and not preparation_visible then
    if prepared_shell.failed then discard_prepared(prepared_shell) end
    if prepared_pi.failed then discard_prepared(prepared_pi) end
  end
  preparation_visible = visible
  local shell_allowed, pi_allowed = preparation_permissions()
  prepare_slot(prepared_shell, shell_allowed, visible)
  prepare_slot(prepared_pi, pi_allowed, visible)
end

local function take_prepared(slot, options)
  if not slot.session or not same_launch(slot.options, options) then return end
  local session = slot.session
  local _, status = session:update()
  if (status.kind ~= "running" and status.kind ~= "reconnecting")
      or (slot.pi and slot.ready and status.agent_app ~= "pi") then
    discard_prepared(slot)
    return
  end
  -- Geometry follows normal View startup once the transport is ready.
  if not session:set_colors(options) or not session:activate() then
    discard_prepared(slot)
    core.log_quiet("Prepared %s rejected; start normally", slot.name)
    return
  end
  local command_sent = slot.command_sent
  slot.session = nil
  discard_prepared(slot)
  core.log_quiet("Prepared %s used: id=%s", slot.name, session:stats().session_id)
  return session, command_sent
end

take_prepared_session = function(options, pi)
  local slot = pi and prepared_pi or prepared_shell
  slot.opened = true
  if pi and terminal_config.prepare_pi or not pi and terminal_config.prepare_session then
    return take_prepared(slot, options)
  end
  discard_prepared(slot)
end

function M._set_native_for_tests(native)
  M.discard_prepared_session()
  prepared_shell.opened, prepared_pi.opened, preparation_visible = nil, nil, false
  native_override = native
end

M.TerminalView = TerminalView
M.TerminalTextCaptureView = TerminalTextCaptureView
M.from_state = TerminalView.from_state
TerminalView._module_name = "plugins.terminal"

local function active_theme_name()
  local name = core.color_theme_module:sub(8)
  return name == "default" and "dark" or name
end

local function prompt_color_setting(label, key, minimum, maximum)
  local theme = active_theme_name()
  local style_key = "terminal_" .. key
  core.global_prompt_bar:enter(label, {
    text = tostring(style[style_key]),
    select_text = true,
    show_suggestions = false,
    validate = function(text)
      local value = tonumber(text)
      return value ~= nil and value >= minimum and value <= maximum
    end,
    submit = function(text)
      local value = tonumber(text)
      local draft, load_error = theme_edits.load(theme)
      if not draft then core.error("%s", load_error); return end
      draft.terminal = draft.terminal or {}
      draft.terminal[key] = value
      local path, save_error = theme_edits.save(theme, draft, false)
      if not path then core.error("Could not save terminal colors: %s", save_error); return end
      if active_theme_name() == theme then style[style_key] = value end
      core.log_quiet("Terminal color setting saved for theme %s: %s=%g", theme, key, value)
      core.redraw = true
    end,
  })
end

command.add(nil, {
  ["terminal:set_minimum_text_contrast"] = command.palette(function()
    prompt_color_setting("Terminal Minimum Text Contrast (1-21; 1 = off)", "minimum_contrast", 1, 21)
  end, {
    keywords = { "terminal", "color", "correction", "strength", "readability" },
  }),
  ["terminal:set_color_vividness"] = command.palette(function()
    prompt_color_setting("Terminal Color Vividness (0-100%)", "color_vividness", 0, 100)
  end, {
    keywords = { "terminal", "color", "saturation", "chroma", "intensity" },
  }),
  ["terminal:copy_color_settings"] = command.palette(function()
    local module = core.color_theme_module
    local filename = module:sub(8) .. ".lua"
    local path = package.searchpath(module, package.path)
    local lines = {
      "Make these tested terminal color values the defaults for this theme.",
      "Keep other themes unchanged.",
      "Theme: " .. active_theme_name(),
      "Source module: " .. module,
      "Loaded source file: " .. tostring(path),
    }
    if path and common.path_equals(path, DATADIR .. "/colors/" .. filename) then
      lines[#lines + 1] = "Repository file: data/colors/" .. filename
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("style.terminal_minimum_contrast = %.17g", style.terminal_minimum_contrast)
    lines[#lines + 1] = string.format("style.terminal_color_vividness = %.17g", style.terminal_color_vividness)
    system.set_clipboard(table.concat(lines, "\n"))
    core.log_quiet("Terminal color settings copied for theme %s", active_theme_name())
    return true
  end, {
    keywords = { "terminal", "theme", "color", "defaults", "clipboard", "export" },
  }),
  ["terminal:unload_all"] = command.palette(function() return M.unload() end, {
    keywords = { "terminal", "session", "pi", "memory", "ram", "sleep", "unload" },
  }),
  ["terminal:focus_next"] = command.palette(function()
    local terminals = M.open_views()
    if #terminals == 0 then return false end
    local current = 0
    for index, view in ipairs(terminals) do
      if view == core.active_view then current = index break end
    end
    for offset = 1, #terminals do
      local view = terminals[(current + offset - 1) % #terminals + 1]
      local pane = panes.pane_for_view(view)
      if pane and panes.present(view, { pane = pane, focus = true, reuse = true }) then return true end
    end
    return false
  end, {
    keywords = { "terminal", "focus", "next", "session" },
    opens_view = true,
  }),
  ["terminal:open_at_current_path"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    local pane = panes.find(context.source_pane or panes.active())
    local source_view = context.source_view or (pane and pane.current_view)
    return M.open {
      pane = pane,
      placement = context.placement or "current",
      direction = context.direction,
      focus = true,
      cwd = context.project_row and start_directory("project")
        or source_view and source_view.selected_directory and source_view:selected_directory()
        or file_context.source_directory(source_view) or start_directory("project"),
      reason = "terminal-open-here",
    } ~= nil
  end, {
    keywords = { "shell", "command", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  ["terminal:open_at_project_root"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    return M.open {
      pane = context.source_pane,
      placement = context.placement or "current",
      direction = context.direction,
      focus = true,
      cwd = context.directory or start_directory("project"),
      reason = "terminal-open-project-root",
    } ~= nil
  end, {
    keywords = { "shell", "command", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  ["terminal:open_pi"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    local host = fs.machine and machine_project.pi_host(machine_project.current)
    return M.open {
      pane = context.source_pane,
      placement = context.placement or "current",
      direction = context.direction,
      focus = true,
      cwd = context.directory or not host and start_directory("project") or nil,
      host = host,
      pi = true,
      reason = "terminal-open-pi",
    } ~= nil
  end, {
    keywords = { "agent", "shell", "view" },
    supports_placement = true,
    opens_view = true,
  }),
  -- Open in a new Pane to the right of the current Pane.
  ["terminal:open_at_project_root_in_split"] = command.palette(function()
    return command.perform_with_context("terminal:open_at_project_root", {placement = "split", direction = "right"})
  end, {
    keywords = { "shell", "command", "view", "right" },
    opens_view = true,
  }),
  ["terminal:open_pi_in_split"] = command.palette(function()
    return command.perform_with_context("terminal:open_pi", {placement = "split", direction = "right"})
  end, {
    keywords = { "agent", "shell", "view", "right" },
    opens_view = true,
  }),
  ["terminal:open_at_choose_path"] = command.palette(function()
    local context = command.get_invocation_context() or {}
    local pane = panes.find(context.source_pane or panes.active())
    local source_view = context.source_view or (pane and pane.current_view)
    require("plugins.file_picker").open {
      select = "folder",
      source_pane = pane,
      source_view = source_view,
      submit = function(path, selection_context)
        M.open {
          pane = selection_context.source_pane,
          placement = selection_context.placement,
          direction = selection_context.direction,
          focus = true,
          cwd = path,
          reason = "terminal-open-path",
        }
      end,
    }
    return true
  end, {
    keywords = { "shell", "command", "folder", "external", "view" },
    supports_placement = true,
    opens_view = true,
  }),
})

command.add(function()
  local view = core.active_view
  return view and view.terminal_text_capture == true, view
end, {
  ["terminal:close_text_capture"] = function(view)
    local closed = panes.close_view(panes.pane_for_view(view), { view = view })
    core.log_quiet("Terminal text capture closed: accepted=%s", tostring(closed))
    return closed
  end,
})

-- A Project on this PC can run Pi on a Machine that has its Work Permission. Pi keeps that Machine's tools and works
-- on this PC through Remote Tools. The Sidebar names the Machine. A key or palette command opens the picker.
command.add(function(wanted)
  -- As in the Sidebar, the Scratch Project has no such command.
  if fs.machine or core.is_scratch_project(project_path("project")) then return false end
  local machines = machine_project.work_machines()
  for _, work in ipairs(machines) do
    if work.machine == wanted then return true, work.machine end
  end
  return wanted == nil and #machines > 0, nil, machines
end, {
  ["terminal:open_pi_on_machine"] = command.palette(function(machine, machines)
    local context = command.get_invocation_context() or {}
    local pane = context.source_pane or panes.active()
    local function launch(host)
      return M.open { pane = pane, placement = context.placement or "current", direction = context.direction,
        focus = true, host = host, pi = true, reason = "terminal-open-pi-on-machine" }
    end
    if machine then return launch(machine) end
    local entries = {}
    for _, work in ipairs(machines) do entries[#entries + 1] = {text = work.name, machine = work.machine} end
    core.global_prompt_bar:enter("Pi Machine", {
      suggest = function(query) return common.fuzzy_match(entries, query) end,
      validate = function(_, item) return item ~= nil end,
      submit = function(_, item) launch(item.machine) end,
    })
  end, {
    keywords = { "agent", "shell", "view", "machine" },
    supports_placement = true,
    opens_view = true,
  }),
})

-- Alt+V pastes an image in Pi. On a Machine, Pi would read the Machine's clipboard, so Anvil sends this PC's image.
-- Without an image, the key goes on to the program.
command.add(function()
  local view = core.active_view
  return view and view.terminal_view == true and view:shell_machine() ~= nil, view
end, {
  ["terminal:paste_image"] = function(view) return view:paste_image_on_machine() end,
})

command.add(function()
  local view = core.active_view
  return view and view.terminal_view == true, view
end, {
  ["terminal:paste"] = function(view)
    local text = system.get_clipboard()
    -- Without text, a local program reads the clipboard image itself. A program on a Machine cannot.
    if (not text or text == "") and view:shell_machine() then return view:paste_image_on_machine() end
    return view:paste(text)
  end,
  ["terminal:copy"] = function(view)
    if not view.session then return false end
    local text = view.session:selected_text()
    if not text or text == "" then return false end
    system.set_clipboard(text)
    return true
  end,
  ["terminal:restart"] = command.palette(function(view) return view:restart() end),
  ["terminal:clear"] = command.palette(function(view)
    if not view.session then return false end
    if not view.session:clear() then return false end
    view:refresh_snapshot()
    return true
  end),
  ["terminal:start_vt_trace"] = command.palette(function(view)
    return view:start_vt_trace()
  end, {
    keywords = { "terminal", "diagnostic", "record", "raw", "output" },
  }),
  ["terminal:stop_vt_trace"] = command.palette(function(view)
    return view:stop_vt_trace()
  end, {
    keywords = { "terminal", "diagnostic", "record", "raw", "output" },
  }),
})

-- The Terminal View while it or its find field has focus.
local function find_owner()
  local view = core.active_view
  if view and view.terminal_find then return true, view.terminal_find.view end
  return view and view.terminal_view == true, view
end

command.add(find_owner, {
  ["terminal:find"] = command.palette(function(view) view.find:open() end),
})

command.add(function()
  local ok, view = find_owner()
  return ok and view.find.visible, view
end, {
  ["terminal:find_next"] = function(view) return view.find:navigate(false) end,
  ["terminal:find_previous"] = function(view) return view.find:navigate(true) end,
})

-- Keys that the shell needs, such as Enter and Escape, act on the card only while its field has focus.
command.add(function()
  local view = core.active_view
  local find = view and view.terminal_find
  return find ~= nil and find.visible, find
end, {
  ["terminal:find_field_next"] = function(find) find:navigate(false) end,
  ["terminal:find_field_previous"] = function(find) find:navigate(true) end,
  ["terminal:find_toggle_case"] = function(find) find:toggle_case() end,
  ["terminal:find_close"] = function(find) find:close() end,
})

keymap.add({
  ["escape"] = { "terminal:find_close", "editor:find_close", "terminal:close_text_capture" },
  ["ctrl+shift+c"] = "terminal:copy",
  ["ctrl+v"] = "terminal:paste",
  ["ctrl+shift+v"] = "terminal:paste",
  ["alt+v"] = "terminal:paste_image",
  ["ctrl+alt+f"] = "terminal:find",
  ["f3"] = "terminal:find_next",
  ["shift+f3"] = "terminal:find_previous",
  ["return"] = "terminal:find_field_next",
  ["keypad enter"] = "terminal:find_field_next",
  ["shift+return"] = "terminal:find_field_previous",
  ["down"] = "terminal:find_field_next",
  ["up"] = "terminal:find_field_previous",
  ["ctrl+i"] = "terminal:find_toggle_case",
  ["ctrl+shift+k"] = "terminal:clear",
  ["alt+d"] = "terminal:open_at_current_path",
  ["alt+shift+d"] = "terminal:open_at_project_root_in_split",
  ["alt+f"] = "terminal:open_pi",
  ["alt+shift+f"] = "terminal:open_pi_in_split",
})

-- Unloads `views`, or all Terminal Sessions of the Project. When some are not idle, it asks first. `reroute` shows this
-- Project before a question.
function M.unload(views, reroute)
  local idle, busy = {}, {}
  for _, view in ipairs(views or M.open_views()) do
    if view.can_unload and view:can_unload() then
      local reason = view:unload_blocker()
      if reason then busy[#busy + 1] = {view = view, reason = reason} else idle[#idle + 1] = view end
    end
  end
  -- A turn can start while the question shows.
  local function unload(view, force)
    if not view:can_unload() or not force and view:unload_blocker() then return end
    local ok, err = view:unload()
    if not ok then core.error("Cannot unload Terminal Session %s: %s", tostring(view.session_id), tostring(err)) end
  end
  core.log_quiet("Terminal unload: idle=%d not idle=%d", #idle, #busy)
  if #busy == 0 then
    for _, view in ipairs(idle) do unload(view) end
    return true
  end
  if reroute then return reroute() end
  local names = {}
  for index, item in ipairs(busy) do
    if index > 4 then names[#names + 1] = string.format("%d more", #busy - 4); break end
    names[#names + 1] = string.format("%s (%s)", item.view:get_name(), item.reason)
  end
  local options = {{text = #busy + #idle > 1 and "Unload all" or "Unload", action = "all"},
    {text = "Cancel", action = "cancel", default_yes = #idle == 0, default_no = true}}
  if #idle > 0 then table.insert(options, 1, {text = "Unload idle", action = "idle", default_yes = true}) end
  if system.is_hosted_surface() then system.focus_project_sidebar(false) end
  core.nag_view:show("Unload Terminal Sessions", "Not idle: " .. table.concat(names, ", "), options, function(item)
    core.log_quiet("Terminal unload decision: %s", item.action)
    if item.action == "cancel" then return end
    for _, view in ipairs(idle) do unload(view) end
    if item.action == "all" then for _, entry in ipairs(busy) do unload(entry.view, true) end end
  end)
  return true
end

-- Project unload uses the Pane Close busy check. Window Close and direct mode offer a choice for every live session.
-- An ended session revives on the next start.
function M.quit_decision(statuses, answer, scope)
  local live = {}
  local detach = {}
  local count = 0
  local ask = false
  for i, status in ipairs(statuses) do
    live[i] = status.kind == "reconnecting" or status.kind == "running" or status.kind == "starting"
    if live[i] then
      count = count + 1
      -- Project unload releases this PC's connection. It does not close the shared Pane.
      detach[i] = scope == "project" and status.kind == "running" and (status.clients or 0) > 1
      ask = ask or scope ~= "project" or (not detach[i] and needs_close_confirmation(status))
    end
  end
  if count > 0 then
    if answer == "cancel" then return nil, "cancel", count end
    if ask and answer ~= "keep" and answer ~= "end" then return nil, "ask", count end
  end
  local actions = {}
  for i in ipairs(statuses) do
    actions[i] = (live[i] and answer == "keep" or detach[i] and answer ~= "end") and "detach" or "end"
  end
  return actions, nil, count
end

-- An idle shell that only Navigation History keeps is not worth a choice. Quit closes it and removes its history.
local function idle_history_shell(pane, view)
  if view == pane.current_view then return false end
  local status = view:close_status()
  return status.kind == "running" and status.busy == false and (status.clients or 0) <= 1
end

local pending_quit
function M.confirm_quit(accept, cancel)
  local views, statuses, history_shells = {}, {}, {}
  for _, pane in ipairs(panes.ordered()) do
    for _, view in ipairs(panes.views(pane)) do
      if view:is(TerminalView) and view.context == "workspace" and view.session then
        if idle_history_shell(pane, view) then
          history_shells[#history_shells + 1] = view
        else
          views[#views + 1], statuses[#statuses + 1] = view, view:close_status()
        end
      end
    end
  end
  local window_close = false
  local quit_scope = "direct"
  local function apply(answer)
    for i, view in ipairs(views) do
      statuses[i] = view.session and view:close_status() or { kind = "closed" }
    end
    local actions, reason = M.quit_decision(statuses, answer, quit_scope)
    core.log_quiet("Terminal quit decision: answer=%s result=%s sessions=%d", tostring(answer), tostring(reason or "accepted"), #views)
    if not actions then
      if cancel then cancel() end
      return
    end
    -- A shell that became busy meanwhile has no action, so the Workspace close detaches it.
    for _, view in ipairs(history_shells) do
      local pane = view.session and panes.pane_for_view(view)
      if pane and idle_history_shell(pane, view) then
        core.log_quiet("Terminal session %d closed from Navigation History at quit", view.log_id)
        panes.close_view(pane, { view = view, focus = false, force = true })
      end
    end
    if window_close and (answer == "keep" or answer == "end") then system.terminal_quit_choice(answer) end
    local by_view = {}
    for i, view in ipairs(views) do by_view[view] = actions[i] end
    accept(by_view)
  end
  local function choose(scope)
    quit_scope = scope
    window_close = scope ~= "project" and scope ~= "direct"
    core.log_quiet("Terminal quit scope: scope=%s sessions=%d", scope, #views)
    local actions, _, count = M.quit_decision(statuses, scope, quit_scope)
    if actions then apply(scope); return end
    core.wait_for_quit_choice()
    local options = {
      { text = "Keep running", action = "keep", default_yes = true },
      { text = "End all", action = "end" },
      { text = "Cancel", action = "cancel", default_no = true },
    }
    local message = scope == "ask_all" and "Keep the Terminal Sessions of all Windows running in the background?"
      or window_close and "Keep this Window's Terminal Sessions running in the background?"
      or string.format("Keep %d Terminal Sessions running in the background?", count)
    core.nag_view:show("Running Terminals", message, options, function(item)
      apply(item.action)
    end)
  end
  local _, _, count = M.quit_decision(statuses)
  if count > 0 and system.is_hosted_surface() then
    pending_quit = choose
    if system.request_terminal_quit() then return end
    pending_quit = nil
  end
  choose(system.is_hosted_surface() and "project" or "direct")
end

local quit = core.quit
function core.quit(force, exit_code)
  if not force then
    if not core.begin_quit() then return end
    core.confirm_close_buffers(core.buffers, core.quit, core.cancel_quit, true, exit_code)
    return
  end
  if not core.quit_pending then core.begin_quit() end
  M.confirm_quit(function(actions)
    core.terminal_quit_actions = actions
    local ok, err = pcall(quit, true, exit_code)
    core.terminal_quit_actions = nil
    if not ok then
      core.cancel_quit()
      error(err, 0)
    end
  end, core.cancel_quit)
end

-- The record of a session on this PC for this process's Project on another Machine, or nil. The record names the
-- Project by its key.
local function hosted_record(id)
  local key = fs.machine and machine_project.current
  local record = key and session_record(id)
  return record and common.path_equals(record.project_path, key) and record or nil
end

-- Closed Panes restore only through Reopen, not session discovery.
function M.session_available(id, project)
  local record = hosted_record(id)
  if fs.machine and not record then return require("core.machine_terminal").listed(id) end
  record = record or session_record(id)
  return record ~= nil and (not project or record.status == "running" and common.path_equals(project, record.project_path)
    and require("terminal_link").host_alive(record.host_pid, record.host_creation_time)) and not system.get_file_info(closed_session_path(id))
end

-- Opens a Terminal Session that the Project Sidebar lists. A session that cannot reattach or
-- revive opens nothing, because a new shell under that row would hide the lost session.
-- `options` can change the placement and focus.
function M.open_session(id, options)
  local record, err = hosted_record(id)
  local open = common.merge({ focus = true, placement = "current", reason = "sidebar-terminal-focus" }, options or {})
  open.session_id, open.host = id, record and machine_project.own_id() or nil
  if fs.machine and not record then
    if not require("core.machine_terminal").listed(id) then return nil, "The Machine has no such Terminal Session" end
    return M.open(open)
  end
  if not record then record, err = session_record(id) end
  if not record then return nil, err end
  if open.project and not common.path_equals(open.project, record.project_path) then
    return nil, "Terminal Session belongs to another Project"
  end
  if system.get_file_info(closed_session_path(id)) then return nil, "Terminal Pane is closed" end
  return M.open(open)
end

-- Focuses the open view of a Terminal Session. Returns false when no view shows it.
function M.focus_session(id)
  for _, view in ipairs(M.open_views()) do
    if view.session_id == id then
      local pane = panes.pane_for_view(view)
      if pane and panes.present(view, { pane = pane, focus = true, reuse = true }) then return true end
    end
  end
  return false
end

-- Shows a Terminal Session with its find card on `query`, at the first match at or after `row`. Text Search
-- opens its Terminal matches this way.
function M.show_match(id, query, case_sensitive, row)
  if not M.focus_session(id) then
    local view, err = M.open_session(id)
    if not view then return nil, err end
  end
  for _, view in ipairs(M.open_views()) do
    if view.session_id == id then
      view.find:show(query, case_sensitive, row)
      return true
    end
  end
  return nil, "the Terminal Session has no View"
end

local editor_request_token = 0

-- A launch identifies its Session. The host checks idle again after it receives this request.
function M.request_editor(id, paths)
  local pane = panes.active()
  local view = pane and pane.current_view
  if not view or not view:is(TerminalView) or view.session_id ~= id or core.active_view ~= view
      or not view.session or view.state ~= "running" then
    core.log_quiet("Terminal Session %s editor request ignored: source is not focused", tostring(id))
    return false
  end
  if view.editor_request then return true end
  editor_request_token = editor_request_token % 0xffffffff + 1
  if not view.session:request_editor(editor_request_token) then
    core.log_quiet("Terminal Session %s editor request failed: host request was not queued", id)
    return false
  end
  view.editor_request = { token = editor_request_token, pane = pane, session = view.session, paths = paths or {} }
  core.log_quiet("Terminal Session %s editor request queued for %s", id, pane.id)
  return true
end

-- Native shell launches target a Terminal Session, not the current directory.
do
  local on_event = core.on_event
  function core.on_event(type, ...)
    if type == "terminalquit" then
      local choose = pending_quit
      pending_quit = nil
      if choose and core.quit_pending then choose(...) end
      return true
    end
    if type == "terminaleditor" then return M.request_editor(...) end
    return on_event(type, ...)
  end
end

local exit = core.exit
function core.exit(quit_fn, force)
  return exit(function()
    M.discard_prepared_session()
    quit_fn()
  end, force)
end

core.add_background_thread(function()
  while true do
    local mode = require("core.cli").last_command
    if not system.is_sidebar_surface() and (mode == "default" or mode == "edit") then
      M.update_prepared_sessions(system.window_should_render(core.window))
    end
    coroutine.yield(0.25)
  end
end)

M.cleanup_records()
return M
