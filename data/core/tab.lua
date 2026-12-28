-- One Tab's content: its Pane number, View Icon or agent icon, name, and note. The Title Bar and the
-- Project Sidebar draw Tabs with this module, so both show the same thing.
-- A Tab item is plain data. The Project describes its Panes, and the Pane report sends the items to the Sidebar.
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local view_icons = require "core.view_icons"
local agent_icons = require "core.agent_icons"

local tab = {}

local DAY = 24 * 60 * 60
local WEEK, MONTH = 7 * DAY, 30 * DAY
-- Programs such as Pi lead their title with a braille spinner frame while they work. The title arrives at most a
-- few times a second, so the Tab turns a leading spinner itself.
local SPINNER = {"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}
local spinner_bytes = {}
for _, frame in ipairs(SPINNER) do spinner_bytes[frame:byte(3)] = true end
local SPINNER_FRAME = 0.08
local ELLIPSIS = "\u{2026}"

-- A short age such as "5m", "3h", "2d", "3w" or "4mo".
function tab.age_text(activity, now)
  if not activity or activity <= 0 then return nil end
  local age = math.max(0, now - activity)
  if age < 60 then return "now" end
  if age < 60 * 60 then return math.floor(age / 60) .. "m" end
  if age < DAY then return math.floor(age / (60 * 60)) .. "h" end
  if age < WEEK then return math.floor(age / DAY) .. "d" end
  if age < MONTH then return math.floor(age / WEEK) .. "w" end
  if age < 365 * DAY then return math.floor(age / MONTH) .. "mo" end
  return math.floor(age / (365 * DAY)) .. "y"
end

local function has_spinner(title)
  local a, b, c = title:byte(1, 3)
  return a == 0xE2 and b == 0xA0 and spinner_bytes[c]
end

function tab.stable_title(title)
  if title and has_spinner(title) then return SPINNER[1] .. title:sub(4) end
  return title
end

-- The title with its leading braille character swapped for the spinner frame at `clock`, or nil.
function tab.spinner_title(title, clock)
  if not has_spinner(title) then return nil end
  return SPINNER[math.floor(clock / SPINNER_FRAME) % #SPINNER + 1] .. title:sub(4)
end

-- Seconds until a drawn spinner shows its next frame.
function tab.spinner_delay(clock)
  return SPINNER_FRAME - clock % SPINNER_FRAME
end

-- Describes one Pane as a Tab item. `number` is the Pane's Pane number, if it has one.
function tab.describe(pane, number)
  local view = pane.current_view
  local item = {id = pane.id, number = number, name = view.get_name and view:get_name() or "View"}
  if view.terminal_view then
    -- Each spinner frame would otherwise change the item. The Tab turns the spinner itself.
    item.name = tab.stable_title(item.name)
    -- A Pi that Anvil starts shows as Pi from its first frame.
    local launch = view.launching_pi and view:launching_pi()
    item.terminal = {session = view.session_id, state = view.state, busy = view.busy, bell = view.bell_at,
      activity = view.get_activity and view:get_activity() or nil,
      app = launch and "pi" or (view.state == "running" or view.state == "deferred") and view.agent_app or nil,
      host = view.host, starting = launch and true or nil,
      status = view.state == "running" and view.agent_state or nil}
    if launch then
      item.terminal.model, item.terminal.status = launch.model, launch.blocked and "blocked" or nil
    else
      item.terminal.model = view.agent_model
      item.terminal.notice = view.connection_notice and view:connection_notice()
    end
    -- No process runs for an unloaded Terminal, so its row takes the last agent's result from the View.
    if view.state == "deferred" and view.agent_app then
      item.agent = {state = "unloaded", result = view.agent_state, app = view.agent_app, model = view.agent_model,
        since = view.agent_since or item.terminal.activity}
    end
    return item
  end
  local icon = view_icons.for_view(view)
  if icon then
    item.icon = icon.kind == "file" and {kind = "file", path = icon.path} or {kind = icon.kind, glyph = icon.glyph}
  end
  local path_tree = require "plugins.path_tree"
  local path = require("core.file_context").view_file_path(view)
  -- The file's path as File Search shows it, or its absolute path outside the Project Paths. The Sidebar copies it.
  local display = path and require("core.project_paths").display_path(path, {home_encode = false})
  item.path = display and display.text
  -- The file's folder, with a separator at its end. A file at the Project root has none.
  local shown = display and (display.root_label and display.text or common.home_encode(display.text))
  item.dir = shown and shown:match("^(.*[/\\])[^/\\]*$") or nil
  local git = path and path_tree.git_info_for_file(path)
  local color = path_tree.git_text_color(git and git.kind)
  if color then item.color = {color[1], color[2], color[3], color[4]} end
  if view.buffer and view.buffer.file_missing then item.missing = true end
  return item
end

-- Describes a Terminal Session that no Pane shows, from its Project Sidebar record.
function tab.describe_session(terminal)
  local name = terminal.title ~= "" and terminal.title or "Terminal"
  if terminal.state ~= "running" then name = name .. " (" .. terminal.state .. ")" end
  local busy
  if terminal.busy == 1 then busy = true elseif terminal.busy == 0 then busy = false end
  return {name = name, terminal = {session = terminal.id, state = terminal.state, busy = busy,
    activity = terminal.activity,
    app = terminal.state == "running" and terminal.agent_app or nil, model = terminal.agent_model},
    agent = terminal.state == "running" and tab.agent(terminal) or nil}
end

-- A short duration such as "8s", "3m 05s" or "1h 20m".
function tab.duration_text(seconds)
  seconds = math.max(0, math.floor(seconds))
  if seconds < 60 then return seconds .. "s" end
  if seconds < 60 * 60 then return string.format("%dm %02ds", math.floor(seconds / 60), seconds % 60) end
  return string.format("%dh %02dm", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

-- The agent status of a Terminal Session record, or nil when no agent reports one. An agent such as Pi reports
-- its state (idle, working, blocked, done or error) with a message, and Anvil's Pi extension reports its step,
-- such as "Thinking" or "bash: npm test". Without an agent, show the shell command's status.
function tab.agent(record)
  local state, step = record.agent_state, record.agent_step
  if (type(state) ~= "string" or state == "") and (type(step) ~= "string" or step == "") then
    if not record.command_started or record.command_started <= 0 then return nil end
    local finished = record.command_finished and record.command_finished > 0 and record.command_finished or nil
    return { state = finished and (record.command_exit == 0 and "done" or "error") or "working",
      message = "", command = true, since = record.command_started, finished = finished }
  end
  return {state = state ~= "" and state or "working", kind = record.agent_kind, app = record.agent_app, model = record.agent_model,
    message = record.agent_message or "",
    since = record.agent_since, step = step ~= "" and step or nil, step_since = record.agent_step_since}
end

-- The agent status of a Pane's Tab item. `record` is its Terminal Session's record, if any.
function tab.pane_agent(item, record)
  local terminal = item.terminal
  if terminal and terminal.starting and not terminal.status then
    return {state = "starting", app = terminal.app, model = terminal.model, message = ""}
  end
  if item.agent then return item.agent end
  local agent = record and record.state == "running" and tab.agent(record) or nil
  -- The record arrives later than the Pane's report, so it can still name the shell command that started Pi.
  if terminal and terminal.state == "running" and terminal.app == "pi" and terminal.status
      and (not agent or agent.command) then
    return {state = terminal.status, app = terminal.app, model = terminal.model, message = "",
      since = terminal.activity}
  end
  return agent
end

-- Whether a Terminal Session works on something now: its agent works, or without an agent its shell runs a
-- command. An agent that waits at its prompt or for an answer does not work.
function tab.working(terminal, agent)
  if agent and agent.state == "starting" then return true end
  if terminal.state ~= "running" then return false end
  if agent then return agent.state ~= "blocked" and (agent.state == "working" or agent.step ~= nil) end
  return terminal.busy == true
end

-- What a running or unloaded Terminal needs the user for: "blocked" while its agent waits for an answer, or an Unread Result:
-- "done" or "error" when its agent finished, or "bell" when it rang, after `seen`, the time the user last looked
-- at it. A shell command's result is not an Unread Result, nor is a result while the agent still reports a step, such
-- as Pi that waits for its subagents. Returns nil when it needs nothing.
-- A Snooze until the time `snooze` holds all of these until then. After that time, a Terminal that needs nothing
-- else needs the user for its ended "snooze" until the user looks at it. That is a reminder, so it shows in each state,
-- also when the shell ended or its Machine does not answer.
function tab.attention(item, seen, snooze)
  local terminal, agent = item.terminal, item.agent
  if not terminal then return nil end
  if snooze and snooze > os.time() then return nil end
  seen = seen or 0
  if terminal.state ~= "running" and terminal.state ~= "deferred" then
    return snooze and snooze > seen and "snooze" or nil
  end
  if agent and not agent.command then
    if agent.state == "blocked" then return "blocked" end
    local result = agent.state == "unloaded" and agent.result or agent.state
    if (result == "done" or result == "error") and not agent.step and (agent.since or 0) > seen then return result end
  end
  if (terminal.bell or 0) > seen then return "bell" end
  if snooze and snooze > seen then return "snooze" end
end

-- The colour of an attention state's dot.
function tab.attention_color(attention)
  if attention == "done" or attention == "snooze" then return style.accent end
  if attention == "error" then return style.error end
  return style.warn
end

-- The right-aligned note: a Terminal's age since its last activity. An agent's own line shows its times instead.
function tab.note(item, now)
  return item.terminal and not item.agent and tab.age_text(item.terminal.activity, now) or nil
end

-- The agent's line shows its current step but counts time from the start of its working state.
-- Its tone is "warn", "error" or "result" for an Unread Result.
-- A time under an hour counts seconds, so `ticking` tells the caller to draw again each second.
function tab.agent_line(agent, now, unread)
  if agent.failure then return agent.failure, nil, "error", false end
  if agent.command then
    local elapsed = math.max(0, (agent.finished or now) - agent.since)
    local text = agent.finished and (agent.state == "error" and "Failed" or "Done") or "Running"
    local tone = agent.state == "error" and "error" or nil
    return text, tab.duration_text(elapsed), tone, not agent.finished and elapsed < 60 * 60
  end
  local text, since, tone = nil, agent.since, nil
  if agent.state == "reconnecting" then
    return agent.message, nil, nil, false
  elseif agent.state == "starting" then
    return "Starting", nil, nil, false
  elseif agent.state == "unloaded" then
    text = unread and (agent.result == "error" and "Error" or "Done") or "Asleep"
    tone = unread and (agent.result == "error" and "error" or "result") or nil
  elseif agent.step and agent.state ~= "blocked" then
    text = agent.step
  elseif agent.state == "blocked" then
    text, tone = agent.message ~= "" and "Needs you: " .. agent.message or "Needs you", "warn"
  elseif agent.state == "error" then
    text, tone = agent.message ~= "" and "Error: " .. agent.message or "Error", "error"
  elseif agent.state == "done" then
    text, tone = "Done", unread and "result" or nil
  elseif agent.state == "idle" then
    text = "Idle"
  else
    text = "Working"
  end
  if not since or since <= 0 then return text, nil, tone, false end
  if agent.state == "done" or agent.state == "error" or agent.state == "idle" or agent.state == "unloaded" then
    local age = tab.age_text(since, now)
    return text, age ~= "now" and age .. " ago" or age, tone, false
  end
  local elapsed = now - since
  return text, tab.duration_text(elapsed), tone, elapsed < 60 * 60
end

-- Shortens text with an ellipsis until it fits in `width`.
function tab.fit(font, text, width)
  if font:get_width(text) <= width + 0.5 then return text end
  if width <= 0 or font:get_width(ELLIPSIS) > width + 0.5 then return "" end
  local ends = {}
  for stop in text:gmatch("[%z\1-\127\194-\244][\128-\191]*()") do ends[#ends + 1] = stop - 1 end
  local low, high = 0, #ends
  while low < high do
    local middle = math.ceil((low + high) / 2)
    if font:get_width(text:sub(1, ends[middle]) .. ELLIPSIS) <= width + 0.5 then low = middle else high = middle - 1 end
  end
  return text:sub(1, ends[low] or 0) .. ELLIPSIS
end

-- Splits text into at most `max_lines` lines of `width`. A line breaks after a word, or between letters when a word
-- does not fit. The last line shortens with an ellipsis. Returns the lines, and true when the ellipsis cut the text.
function tab.wrap(font, text, width, max_lines)
  local lines = {}
  if max_lines > 1 and font:get_width(text) > width + 0.5 then
    local starts = font:text_layout(text):wrap(width, "word")
    for index = 1, math.min(max_lines - 1, #starts - 1) do
      lines[index] = (text:sub(starts[index] + 1, starts[index + 1]):gsub("%s+$", ""))
    end
    text = text:sub(starts[#lines + 1] + 1)
  end
  lines[#lines + 1] = tab.fit(font, text, width)
  return lines, lines[#lines] ~= text
end

-- Shortens a folder path from its start, one folder at a time, until it fits in `width`. Nil when no folder fits.
local function fit_dir(font, dir, width)
  if font:get_width(dir) <= width + 0.5 then return dir end
  local start = dir:find("[/\\]")
  while start and start < #dir do
    local text = ELLIPSIS .. dir:sub(start)
    if font:get_width(text) <= width + 0.5 then return text end
    start = dir:find("[/\\]", start + 1)
  end
end

-- Draws text with a soft light that passes through its letters from left to right. `phase` runs from 0 to 1 over
-- one pass. Each letter brightens from `color` to `peak` while the light is on it.
function tab.draw_shimmer(font, text, x, y, color, peak, phase)
  local width = font:get_width(text)
  local band = math.max(28 * SCALE, font:get_width("nnnn"))
  local center = x - band + phase * (width + band * 2)
  for start, stop in text:gmatch("()[%z\1-\127\194-\244][\128-\191]*()") do
    local char = text:sub(start, stop - 1)
    local cx = x + font:get_width(text:sub(1, start - 1))
    local distance = math.abs(cx + font:get_width(char) / 2 - center) / band
    local strength = distance < 1 and math.cos(distance * math.pi / 2) ^ 2 or 0
    local mixed = {}
    for i = 1, 4 do mixed[i] = color[i] + ((peak[i] or 255) - color[i]) * strength end
    renderer.draw_text(font, char, cx, y, mixed)
  end
end

local function gap() return math.max(4 * SCALE, style.padding.x / 2) end
local function number_gap() return math.max(3 * SCALE, style.padding.x / 3) end
-- An unloaded Terminal has a faint icon with two rising z letters at its top right corner, and a softer name.
tab.UNLOADED_ICON = "\u{F04B2}"
local UNLOADED_ICON_OPACITY, UNLOADED_NAME_OPACITY = 0.4, 0.62
local z_fonts = setmetatable({}, {__mode = "k"})
local function draw_z(x, y, h, icon)
  local base = style.font
  local fonts = z_fonts[base]
  if not fonts then
    local size = base:get_size()
    fonts = {base:copy(size * 0.78, {bold = true}), base:copy(size * 0.6, {bold = true})}
    z_fonts[base] = fonts
  end
  local top = y + math.floor((h - icon) / 2)
  renderer.draw_text(fonts[1], "z", x + icon - 5 * SCALE, top - 5 * SCALE, style.accent)
  renderer.draw_text(fonts[2], "z", x + icon + SCALE, top - 8 * SCALE, style.accent)
end
local soft_name = {}
local function unloaded_name_color(color)
  for i = 1, 3 do soft_name[i] = color[i] end
  soft_name[4] = (color[4] or 255) * UNLOADED_NAME_OPACITY
  return soft_name
end
-- A Terminal without an agent icon shows the Terminal View's icon.
local TERMINAL_ICON = {kind = "ui", glyph = "t"}

local function program_identity(item)
  local state = item.terminal and item.terminal.state
  if state ~= "running" and state ~= "deferred" and not (item.terminal and item.terminal.starting) then return nil end
  return item.agent and item.agent.app or item.terminal.app, item.agent and item.agent.model or item.terminal.model
end

-- The Tab's name as text to copy: a file's path, or else its shown name without a spinner frame.
function tab.copy_text(item)
  if item.path then return item.path end
  local name = tab.display_name(item)
  return has_spinner(name) and (name:sub(4):gsub("^%s+", "")) or name
end

-- Remove executable-path noise only for Terminal Tabs. Keep the original name for hover and persistence.
function tab.display_name(item)
  local title = item.name
  if not item.terminal then return title end
  local source = title:gsub("^&%s+", "")
  local executable, arguments
  local quote = source:sub(1, 1)
  if quote == '"' or quote == "'" then
    local ending = source:find(quote, 2, true)
    if not ending then return title end
    executable, arguments = source:sub(2, ending - 1), source:sub(ending + 1)
  elseif source:match("^%a:[/\\]") or source:match("^\\\\") then
    -- Windows can use an unquoted executable path, including spaces, as the entire window title.
    executable, arguments = source:match("^(.-%.[%a]+)(%s.*)$")
    if not executable then executable, arguments = source, "" end
  else
    executable, arguments = source:match("^(%S+)(.*)$")
  end
  if not executable then return title end
  local name = executable:match("([^/\\]+)$")
  if not name then return title end
  local stem, extension = name:match("^(.+)%.([^.]+)$")
  extension = extension and extension:lower()
  local is_executable = extension == "exe" or extension == "cmd" or extension == "bat"
  if is_executable then name = stem end
  local lower = name:lower()
  if lower == "pwsh" or lower == "powershell" then name = "PowerShell"
  elseif not is_executable and lower ~= "gradlew" then return title end
  return name .. arguments
end

-- The space for the Pane number. A number in a gutter takes none.
local function number_width(item, opts)
  if opts.number_gutter or not item.number then return 0 end
  return (opts.number_font or style.font):get_width(tostring(item.number)) + number_gap()
end

-- The width of the Tab's icon: its agent's, the Terminal View's, or its View's. 0 without an icon.
function tab.icon_width(item, row_height)
  if item.terminal then
    local size = agent_icons.width(program_identity(item), row_height)
    return size > 0 and size or view_icons.width(TERMINAL_ICON, row_height)
  end
  return item.icon and view_icons.width(item.icon, row_height) or 0
end

-- Draws the Tab's icon and returns its width. `color` colours an icon that has no colours of its own.
function tab.draw_icon(item, x, y, h, color)
  if item.terminal then
    local app, model = program_identity(item)
    local size = agent_icons.width(app, h)
    if size > 0 then
      agent_icons.draw(app, x, y, h, model)
      return size
    end
    return view_icons.draw(TERMINAL_ICON, x, y, h, color)
  end
  if item.icon then
    view_icons.draw(item.icon, x, y, h, color)
    return view_icons.width(item.icon, h)
  end
  return 0
end

local function prefix_width(item, row_height, opts)
  local icon = tab.icon_width(item, row_height)
  return number_width(item, opts) + (icon > 0 and icon + gap() or 0)
end

-- The width the Tab's content needs at its full display name.
---@param opts {number_font: renderer.font?, number_gutter: number?, name_font: renderer.font?, now: number?}?
function tab.width(item, row_height, opts)
  opts = opts or {}
  local width = prefix_width(item, row_height, opts) + (opts.name_font or style.font):get_width(tab.display_name(item))
  local note = tab.note(item, opts.now or os.time())
  if note then width = width + gap() * 2 + style.font:get_width(note) end
  return width
end

-- The space for the name, and the note that fits beside it. `note = false` leaves the note out.
function tab.name_width(item, width, row_height, opts)
  opts = opts or {}
  local available = width - prefix_width(item, row_height, opts)
  local note = opts.note ~= false and tab.note(item, opts.now or os.time())
  local note_w = note and style.font:get_width(note) + gap() * 2 or 0
  if note_w > available / 2 then note, note_w = nil, 0 end
  return math.max(0, available - note_w), note
end

-- Draws the Tab's content in the rectangle. `name_color` colours a name without a Git or missing-file colour.
-- Returns true when it drew a spinner frame, so the caller can draw the next one, and the name's left edge.
-- `shimmer` is the phase of a shimmer through the name, from 0 to 1. `number_gutter` is the right edge of a gutter
-- left of the Tab. The number draws there, so Tabs with and without a number align. `dir` draws the file's folder
-- dim before its name, in the space that the name leaves. `lines` lets a long name wrap onto up to that many lines
-- below the first. Only the name wraps; the icon and the note stay on the first line, which is `h` tall.
---@param opts {name_color: renderer.color, number_font: renderer.font?, number_gutter: number?, name_font: renderer.font?, now: number?, clock: number?, shimmer: number?, note: boolean?, dir: boolean?, lines: integer?}
function tab.draw(item, x, y, w, h, opts)
  local number_font, name_font = opts.number_font or style.font, opts.name_font or style.font
  local right = x + w
  local function middle(font) return y + math.floor((h - font:get_height()) / 2) end
  if item.number then
    local text = tostring(item.number)
    local number_x = opts.number_gutter and opts.number_gutter - number_font:get_width(text) or x
    renderer.draw_text(number_font, text, number_x, middle(number_font), style.titlebar_pane_number)
  end
  x = x + number_width(item, opts)
  local color = opts.name_color
  local unloaded = item.terminal and item.terminal.state == "deferred"
  if item.terminal and not unloaded and not item.terminal.starting and item.terminal.state ~= "running"
      and item.terminal.state ~= "reconnecting" then
    color = style.dim
  end
  if unloaded then renderer.push_transform(0, 0, 1, UNLOADED_ICON_OPACITY) end
  local icon = tab.draw_icon(item, x, y, h, color)
  if unloaded then
    renderer.pop_transform()
    draw_z(x, y, h, icon)
    color = unloaded_name_color(color)
  end
  if icon > 0 then x = x + icon + gap() end
  color = item.missing and style.tab_file_missing or item.color or color
  local name_width, note = tab.name_width(item, w, h, opts)
  local name, spinning = tab.display_name(item), false
  local spun = item.terminal and item.terminal.state == "running" and tab.spinner_title(name, opts.clock or 0)
  if spun then name, spinning = spun, true end
  local wrapped = (opts.lines or 1) > 1 and name_font:get_width(name) > name_width + 0.5
    and tab.wrap(name_font, name, name_width, opts.lines)
  if not wrapped then name = tab.fit(name_font, name, name_width) end
  local name_y = middle(name_font)
  local dir = not wrapped and opts.dir and item.dir
    and fit_dir(name_font, item.dir, name_width - name_font:get_width(name))
  if dir then x = renderer.draw_text(name_font, dir, x, name_y, style.dim) end
  for index = 1, wrapped and #wrapped or 1 do
    local line = wrapped and wrapped[index] or name
    local line_y = name_y + (index - 1) * name_font:get_height()
    if opts.shimmer then
      tab.draw_shimmer(name_font, line, x, line_y, color, style.accent, opts.shimmer)
    else
      renderer.draw_text(name_font, line, x, line_y, color)
    end
    if item.missing and line ~= "" then
      renderer.draw_rect(x, line_y + math.floor(name_font:get_height() / 2), name_font:get_width(line),
        math.max(1, SCALE), color)
    end
  end
  if note then renderer.draw_text(style.font, note, right - style.font:get_width(note), middle(style.font), style.dim) end
  return spinning, x
end

-- A Tab in a bar, such as the Title Bar, sits on a tile: a rounded card whose top corners show. The tile runs
-- past the bottom of `h`, so the bar's clip cuts its lower corners.
tab.SIDE_INSET = math.floor(3 * SCALE)
tab.TOP_INSET = math.floor(4 * SCALE)
local TILE_RADIUS = math.floor(8 * SCALE)
function tab.draw_tile(x, y, w, h, color)
  local side_inset = math.min(tab.SIDE_INSET, math.max(0, w / 2 - 1))
  local top_inset = math.min(tab.TOP_INSET, math.max(0, h - 1))
  local tile_width = math.max(1, w - side_inset * 2)
  local radius = math.min(TILE_RADIUS, tile_width / 2)
  renderer.draw_rounded_rect(x + side_inset, y + top_inset, tile_width,
    math.max(1, h - top_inset + radius), radius, color)
end

-- Tabs in a bar draw the number in the interface font and the name in the View text font.
local bar_fonts = {}
function tab.bar_fonts()
  bar_fonts.number_font, bar_fonts.name_font = style.font, style.view_text_font
  return bar_fonts
end

-- The width of a Tab in a bar: its content and padding, within the Title Bar's Tab width limits.
function tab.bar_width(item, row_height)
  local min_width = config.integrated_titlebar_tab_min_width or 80 * SCALE
  local max_width = config.integrated_titlebar_tab_max_width or style.tab_width
  local width = math.ceil(tab.width(item, row_height, tab.bar_fonts()) + style.padding.x * 2)
  return common.clamp(width, min_width, math.max(min_width, max_width))
end

-- Draws the agent's line at the left edge of the Tab's name. Returns true when the time counts seconds.
-- `shimmer` is the phase of a shimmer through the line's text, from 0 to 1.
---@param opts {now: number, unread: boolean?, shimmer: number?}
function tab.draw_agent(agent, x, y, w, h, opts)
  local text, time, tone, ticking = tab.agent_line(agent, opts.now, opts.unread)
  local font, right = style.font, x + w
  local ty = y + math.floor((h - font:get_height()) / 2)
  local time_w = time and font:get_width(time) + gap() * 2 or 0
  if time_w > w / 2 then time, time_w = nil, 0 end
  local color = tone == "warn" and style.warn or tone == "error" and style.error or tone == "result" and style.accent
    or style.dim
  text = tab.fit(font, text, math.max(0, w - time_w))
  if opts.shimmer then
    tab.draw_shimmer(font, text, x, ty, color, style.text, opts.shimmer)
  else
    renderer.draw_text(font, text, x, ty, color)
  end
  if time then renderer.draw_text(font, time, right - font:get_width(time), ty, style.dim) end
  return ticking and time ~= nil
end

return tab
