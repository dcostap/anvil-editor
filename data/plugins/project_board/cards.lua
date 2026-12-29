-- What the Project Board shows, without drawing: a card for each agent session of the Project, the columns of the Tab
-- Groups, and a reply's Markdown as short text.
local core = require "core"
local common = require "core.common"
local panes = require "core.panes"
local pending = require "core.pending_panes"
local tab = require "core.tab"
local wakeup = require "core.wakeup"
local ui = require "core.ui"

local M = {}

---The name of a session from its Terminal title. Pi's title is "π - name - folder", or "π - folder" without a name.
function M.title(title, app)
  title = title:gsub("^\xE2[\xA0-\xA3][\x80-\xBF]%s*", "")
  local rest = title:match("^\u{03C0} %- (.+)$")
  if not rest then return title ~= "" and title or "Terminal" end
  return rest:match("^(.+) %- .-$") or app == "pi" and "New Pi" or rest
end

-- The session records of this Project, which the Sidebar's model has.
local function records()
  local project = core.root_project()
  local key = project and common.path_compare_key(require("core.machine_project").root_key(project.path))
  local result = {}
  for _, item in ipairs(core.project_sidebar or {}) do
    if common.path_compare_key(item.path) == key then
      for _, record in ipairs(item.terminals or {}) do result[record.id] = record end
    end
  end
  return result
end

local function session_view(pane)
  local view = pane.current_view
  return view and view.terminal_view and ((view.state == "running" or view.state == "deferred") and view.agent_app
    or view.launching_pi and view:launching_pi()) and view or nil
end

---Whether the Project has a Pane with an agent.
function M.any()
  -- Input and drawing both ask. This check needs neither Tab order nor a copy of the layout.
  for _, pane in pairs(panes.panes_by_id) do if session_view(pane) then return true end end
  return false
end

---One card for each Pane with an agent, in Pane order. `state` is "blocked", "working", "unread" or "idle". `read` has
---the times when the user read a session here, until the Sidebar saves them.
function M.collect(read, now)
  local list, by_id, times = {}, records(), pending.times()
  for _, pane in ipairs(panes.ordered()) do
    local view = session_view(pane)
    local item = view and tab.describe(pane)
    local app = item and (item.terminal.app or item.agent and item.agent.app)
    if app then
      local session = item.terminal.session
      local agent = tab.pane_agent(item, by_id[session]) or {}
      local snooze = session and times.snoozes[session]
      local seen = session and math.max(times.seen[session] or 0, read[session] or 0)
      local attention = tab.attention({terminal = item.terminal, agent = agent}, seen, snooze)
      local working = tab.working(item.terminal, agent)
      local card = {id = pane.id, pane = pane, view = view, session = session, app = app,
        model = item.agent and item.agent.model or item.terminal.model, title = M.title(item.name, app),
        group = pane.group.tab_group or false, snoozed = pane.group.snoozed == true, snooze = snooze,
        attention = attention, unloaded = item.terminal.state == "deferred", step = agent.step,
        since = agent.since or item.terminal.activity}
      card.state = agent.state == "blocked" and "blocked" or working and "working" or attention and "unread" or "idle"
      card.failed = attention == "error"
      if card.state == "blocked" then card.question = agent.message ~= "" and agent.message or "Pi waits for you" end
      card.time = card.snoozed and snooze and M.wake_text(snooze, now)
        or working and card.since and tab.duration_text(now - card.since) or tab.age_text(card.since, now)
      list[#list + 1] = card
    end
  end
  return list
end

---A coming time, such as "15:00", "Tomorrow 09:00" or "Jan 13".
function M.wake_text(time, now)
  return time - now < 6 * 86400 and wakeup.when_text(time, now) or (os.date("%b %d", time):gsub(" 0", " "))
end

---The columns: the sessions without a Tab Group, then each Tab Group in its order. A column has `cards` and `snoozed`.
function M.columns(cards, always_ungrouped)
  local columns, by_id = {{id = false, cards = {}, snoozed = {}}}, {}
  by_id[false] = columns[1]
  for _, group in ipairs(panes.tab_groups) do
    local column = {id = group.id, group = group, cards = {}, snoozed = {}}
    columns[#columns + 1], by_id[group.id] = column, column
  end
  for _, card in ipairs(cards) do
    local column = by_id[card.group] or columns[1]
    local list = card.snoozed and column.snoozed or column.cards
    list[#list + 1] = card
  end
  for _, column in ipairs(columns) do
    table.sort(column.snoozed, function(a, b) return (a.snooze or math.huge) < (b.snooze or math.huge) end)
  end
  local first = columns[1]
  if not always_ungrouped and #columns > 1 and #first.cards + #first.snoozed == 0 then table.remove(columns, 1) end
  return columns
end

---Markdown as one paragraph of spans: `{text, style}` with the style "plain", "strong" or "code". Code blocks, tables
---and headings do not fit in a card, so they go.
function M.spans(markdown)
  local parts, fence = {}, nil
  for line in (markdown .. "\n"):gmatch("(.-)\r?\n") do
    local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if fence then
      if mark and mark:sub(1, #fence) == fence then fence = nil end
    elseif mark then fence = mark
    elseif not line:find("^%s*|") and not line:find("^%s*#+%s") and not line:find("^%s*[%-%*_][%-%*_%s]+$") then
      line = line:gsub("^%s*>%s?", ""):gsub("^%s*[%-%*%+]%s+", ""):gsub("^%s*%d+[%.%)]%s+", "")
      if line:find("%S") then parts[#parts + 1] = line end
    end
  end
  local text = table.concat(parts, " "):gsub("!?%[([^%[%]]*)%]%([^%(%)]*%)", "%1")
  local spans, from = {}, 1
  local function add(value, style) if value ~= "" then spans[#spans + 1] = {value, style} end end
  while from <= #text do
    local code, strong = text:find("`[^`]+`", from), text:find("%*%*[^%*]+%*%*", from)
    local start = math.min(code or math.huge, strong or math.huge)
    if start == math.huge then add(text:sub(from), "plain"); break end
    add(text:sub(from, start - 1), "plain")
    local mark = start == code and 1 or 2
    local stop = text:find(start == code and "`" or "**", start + mark, true)
    add(text:sub(start + mark, stop - 1), start == code and "code" or "strong")
    from = stop + mark
  end
  return spans
end

---Wraps spans to `width` in at most `max_lines` lines of runs `{text, style, x, w}`. The last line ends with "…" when more
---text follows. `fonts` has a font for each style, and code has `pad` on both sides.
function M.wrap(spans, width, max_lines, fonts, pad)
  local lines, line, spaced = {{w = 0}}, nil, false
  line = lines[1]
  local space = fonts.plain:get_width(" ")
  for _, span in ipairs(spans) do
    local style, font = span[2], fonts[span[2]]
    local inset, run = style == "code" and pad or 0, nil
    for lead, word in span[1]:gmatch("(%s*)(%S*)") do
      if lead ~= "" then spaced = true end
      if word ~= "" then
        local gap = spaced and #line > 0 and (run and font:get_width(" ") or space) or 0
        local w = font:get_width(word) + (run and 0 or 2 * inset)
        if #line > 0 and line.w + gap + w > width then
          if #lines == max_lines then
            local last = line[#line]
            local room = width - last.x - (last.style == "code" and 2 * pad or 0)
            last.text = ui.fit_text(fonts[last.style], last.text .. "…", room)
            last.w = fonts[last.style]:get_width(last.text) + (last.style == "code" and 2 * pad or 0)
            return lines
          end
          line, run, gap = {w = 0}, nil, 0
          lines[#lines + 1] = line
        end
        if run then
          run.text = run.text .. (gap > 0 and " " or "") .. word
          run.w = font:get_width(run.text) + 2 * inset
        else
          word = ui.fit_text(font, word, width - 2 * inset)
          run = {text = word, style = style, x = line.w + gap, w = font:get_width(word) + 2 * inset}
          line[#line + 1] = run
        end
        line.w = run.x + run.w
        spaced = false
      end
    end
  end
  return lines
end

return M
