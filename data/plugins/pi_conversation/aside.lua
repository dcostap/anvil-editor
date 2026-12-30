-- The subagents of a Conversation: their rows, the live ones above the message box, and the aside. The aside shows the
-- conversation of one subagent, which is a Conversation too. It is beside the messages, or over them in a narrow View.
local core = require "core"
local style = require "core.style"
local agent_icons = require "core.agent_icons"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local subagents = require "plugins.pi_conversation.subagents"
local transcript = require "plugins.pi_conversation.transcript"

local ICONS = {agent = "\u{F06A9}", batch = "\u{F0572}", back = "\u{F0141}", waiting = "\u{F051F}", stopped = "\u{F04DB}"}
-- The live subagents take at most this many rows above the message box. The list has all of them.
local MAX_LIVE = 6
-- Both sides of a split are at least this wide, at scale 1.
local MIN_SIDE = 440
-- A row shows its cost and its context from these widths on, at scale 1.
local COST_WIDTH, CONTEXT_WIDTH = 340, 460

return function(Conversation)
  local sizes, parts = Conversation.sizes, Conversation.parts

  -- The Conversation that owns the subagents: this one, or the one that shows this subagent.
  local function main(self) return self.owner or self end

  function Conversation:find_agent(id) return main(self).agents_by_id[id] end

  ---Takes the rows that changed. Returns true when Pi has more of them.
  function Conversation:receive_agents(update)
    if type(update) ~= "table" or type(update.agents) ~= "table" then return false end
    local added = false
    for _, row in ipairs(update.agents) do
      local agent = self.agents_by_id[row.id]
      if agent then
        -- Rows on the screen keep the table.
        for key in pairs(agent) do agent[key] = nil end
        for key, value in pairs(row) do agent[key] = value end
      else
        self.agents_by_id[row.id], added = row, true
        self.agents[#self.agents + 1] = row
      end
    end
    if added then
      table.sort(self.agents, function(a, b)
        local at, bt = a.created_at or 0, b.created_at or 0
        if at ~= bt then return at < bt end
        return a.id < b.id
      end)
      self:changed()
    end
    self.agents_revision = tonumber(update.revision) or 0
    self.live_due = 0
    if self.aside then self.aside.view.live_due = 0 end
    return update.more == true
  end

  function Conversation:forget_agents()
    self:close_agent()
    self.agents, self.agents_by_id, self.agents_revision, self.agent_drafts = {}, {}, nil, {}
    self.live_rows, self.live_count, self.live_due = {}, 0, 0
  end

  -- All subagents below this conversation, oldest first.
  local function own_agents(self)
    return self.owner and subagents.below(self.owner.agents, self.subagent) or self.agents
  end

  ---The rows of the known agents in `ids`, for the messages.
  function Conversation:agent_rows(ids)
    local wanted = {}
    for _, id in ipairs(ids) do wanted[id] = true end
    return subagents.tree(main(self).agents, wanted)
  end

  -- "Grid sizing, Resize forms" for the known agents in `ids`, or nil.
  function Conversation:agent_titles(ids)
    local titles = {}
    for _, id in ipairs(ids) do
      local agent = self:find_agent(id)
      if agent then titles[#titles + 1] = agent.title end
    end
    return #titles > 0 and table.concat(titles, ", ") or nil
  end

  -- Finds the live rows again after a change, and each second, because a finished one leaves after a while.
  function Conversation:update_live()
    local now = system.get_time()
    if now >= (self.live_due or 0) then
      self.live_due = now + 1
      local agents = own_agents(self)
      local wanted, count = subagents.live(agents, os.time(), MAX_LIVE)
      self.live_rows, self.live_count, self.agent_count = subagents.tree(agents, wanted), count, #agents
      for i = #self.live_rows, MAX_LIVE + 1, -1 do self.live_rows[i] = nil end
    end
    local rows = #self.live_rows
    self.live = self.live or {h = 0}
    local target = rows > 0 and rows * sizes.row() + 2 * ui.metrics().text_gap or 0
    self.live_h = math.floor(ui.approach(self.live, "h", target, 18) + 0.5)
  end

  --------------------------------------------------------------------------------------------------------------
  -- Rows

  local function draw_state(agent, x, y, h)
    local status = agent.status
    if status == "queued" or status == "parked" then parts.icon(ICONS.waiting, style.dialog_text_muted, x, y, h, h)
    elseif agent.active then parts.spinner(ui.tone_color("info"), x, y, h, h)
    elseif status == "failed" then parts.icon(ui.icons.warning, ui.tone_color("danger"), x, y, h, h)
    elseif status == "completed" then parts.icon(ui.icons.check, ui.tone_color("success"), x, y, h, h)
    else parts.icon(ICONS.stopped, style.dialog_text_muted, x, y, h, h) end
  end

  -- The columns at the right end, from the right. They line up over all rows. Returns their left edge.
  local function draw_columns(right, y, h, room, time, cost, context)
    local font, gap = ui.role_font("meta"), 2 * ui.metrics().gap
    local function column(widest, text, color)
      if text then renderer.draw_text(font, text, right - font:get_width(text), y + parts.centered(font, h), color or style.dialog_text_muted) end
      right = right - math.ceil(font:get_width(widest)) - gap
    end
    column("00m 00s", time and transcript.elapsed(time))
    if room >= COST_WIDTH * SCALE then column("$00.00", cost and cost >= 0.005 and ("$%.2f"):format(cost) or nil) end
    if room >= CONTEXT_WIDTH * SCALE then
      column("100%", context and ("%d%%"):format(context + 0.5),
        context and (context > 90 and ui.tone_color("danger") or context > 70 and ui.tone_color("warning")) or nil)
    end
    return right
  end

  ---Draws one row of `subagents.tree`. `place` makes the ID of its zone unique, and `item` is the message around it.
  ---Without `place`, a list draws its own hover and takes the click.
  function Conversation:draw_agent_row(row, x, y, w, h, place, item)
    local m, font, agent = ui.metrics(), ui.role_font("description"), row.agent
    local now, hovered = os.time(), false
    if agent and place then
      local id = "agent:" .. place .. ":" .. agent.id
      hovered = self:zone(id, x, y, w, h, function() self:open_agent(agent.id) end, item)
      local aside = main(self).aside
      if aside and aside.view.subagent == agent.id then surface.draw("selected", x, y, w, h, m.small_radius)
      else parts.faded("ghost_hover", self:fade(id, hovered), x, y, w, h, m.small_radius) end
    end
    local left, right = x + row.depth * math.floor(h * 0.8), x + w - m.gap
    local title, detail, color
    if agent then
      draw_state(agent, left, y, h)
      right = draw_columns(right, y, h, w, subagents.seconds(agent, now), agent.cost, subagents.context(agent))
      title, detail = tostring(agent.title), subagents.activity(agent)
      if agent.status == "failed" then color = ui.tone_color("danger") end
    else
      local seconds, cost, done = subagents.batch(row.members, now)
      parts.icon(ICONS.batch, style.dialog_text_muted, left, y, h, h)
      right = draw_columns(right, y, h, w, seconds, cost)
      title, detail = tostring(row.title), done .. "/" .. #row.members
    end
    left = left + h + m.text_gap
    local model = agent and type(agent.model) == "table" and agent.model.id
    if agent_icons.provider(model) then
      local mark = math.floor(font:get_height() * 0.8)
      agent_icons.draw("pi", left, y, h, model)
      left = left + math.max(mark, agent_icons.width("pi", h)) + m.gap
    end
    local ty = y + parts.centered(font, h)
    -- A long title leaves some room for what the agent does.
    local title_w = right - left
    if detail ~= "" then title_w = math.max(title_w * 0.55, title_w - font:get_width(detail) - m.gap) end
    left = renderer.draw_text(font, ui.fit_text(font, title, title_w), left, ty,
      (hovered or agent and agent.active) and style.dialog_text_strong or style.dialog_text) + m.gap
    if left < right then renderer.draw_text(font, ui.fit_text(font, detail, right - left), left, ty, color or style.dialog_text_muted) end
  end

  ---Draws `rows` in one frame.
  function Conversation:draw_agent_rows(rows, x, y, w, h, place, item)
    local m, line = ui.metrics(), sizes.row()
    surface.draw("group", x, y, w, h, m.group_radius)
    for i, row in ipairs(rows) do
      self:draw_agent_row(row, x + m.text_gap, y + m.text_gap + (i - 1) * line, w - 2 * m.text_gap, line, place, item)
    end
  end

  ---The live subagents, between the messages and the message box.
  function Conversation:draw_live(x, width)
    if self.live_h < 1 then return end
    local top, m = self:messages_bottom(), ui.metrics()
    local h = math.max(1, #self.live_rows) * sizes.row() + 2 * m.text_gap
    core.push_clip_rect(self.position.x, top, self.size.x, self.live_h)
    if #self.live_rows > 0 then self:draw_agent_rows(self.live_rows, x, top, width, h, "live") end
    core.pop_clip_rect()
  end

  ---The number of subagents, at the right end `right` of the status line. It opens the list. Returns its left edge.
  function Conversation:draw_agent_count(right, y)
    local count = self.agent_count or 0
    if count == 0 then return right end
    local m, font = ui.metrics(), ui.role_font("description")
    local h = font:get_height()
    local text = count .. (count == 1 and " agent" or " agents")
    if self.live_count > 0 then text = self.live_count .. " of " .. text end
    local w = h + m.text_gap + math.ceil(font:get_width(text))
    local left = right - w
    local hovered = self:zone("agents", left - m.text_gap, y - m.text_gap, w + 2 * m.text_gap, h + 2 * m.text_gap,
      function() self:pick_agent() end)
    parts.faded("ghost_hover", self:fade("agents", hovered), left - m.text_gap, y - m.text_gap / 2, w + 2 * m.text_gap, h + m.text_gap, m.small_radius)
    parts.icon(ICONS.agent, self.live_count > 0 and ui.tone_color("info") or style.dialog_text_muted, left, y, h, h)
    renderer.draw_text(font, text, left + h + m.text_gap, y, hovered and style.dialog_text_strong or style.dialog_text_muted)
    return left - 2 * m.gap
  end

  ---Lists every subagent, the newest first.
  function Conversation:pick_agent()
    local agents, rows = own_agents(self), {}
    for i = #agents, 1, -1 do rows[#rows + 1] = {text = tostring(agents[i].title), agent = agents[i], depth = 0} end
    if #rows == 0 then return self:set_error("There are no subagents") end
    self:open_picker {kind = "agents", title = "Subagents", rows = rows, choose = function(row) self:open_agent(row.agent.id) end}
  end

  --------------------------------------------------------------------------------------------------------------
  -- The aside

  local function has_keys(view) return core.active_view ~= nil and core.active_view.in_conversation == view end

  ---The box that takes the keys: one of this Conversation, or one of its aside.
  function Conversation:focus_box()
    local aside = self.aside
    return aside and aside.focused and aside.view.focused or self.focused
  end

  -- Gives the keys to the aside or to the messages, when this Conversation has them.
  local function focus_side(self, on)
    local aside = self.aside
    local had = has_keys(self) or aside and has_keys(aside.view)
    if aside then aside.focused = on end
    if had and core.active_view ~= self:focus_box() then core.set_active_view(self:focus_box()) end
    core.redraw = true
  end

  ---Shows the conversation of the subagent `id` in the aside.
  function Conversation:open_agent(id)
    if self.owner then return self.owner:open_agent(id) end
    local agent = self.agents_by_id[id]
    if not agent then return false end
    if self.aside and self.aside.view.subagent == id then focus_side(self, true); return true end
    local had = has_keys(self) or self.aside and has_keys(self.aside.view)
    self:close_agent()
    local view
    view = Conversation(setmetatable({subagent = agent, owner = self,
      cwd = function() return agent.cwd or self.session.cwd() end,
      shown = function() return self.aside ~= nil and self.aside.view == view and self.session.shown() end,
    }, {__index = self.session}))
    self.session.add_box(view)
    self.aside = {view = view, focused = true, amount = 0, amount_time = system.get_time()}
    if self.agent_drafts[id] then view.box:set_text(self.agent_drafts[id]) end
    if had then core.set_active_view(view.focused) end
    core.redraw = true
    return true
  end

  ---Closes the aside. An unsent message to its subagent comes back with it.
  function Conversation:close_agent()
    local aside = self.aside
    if not aside then return false end
    self.agent_drafts[aside.view.subagent] = aside.view:get_draft()
    focus_side(self, false)
    self.aside = nil
    self.session.remove_box(aside.view)
    aside.view:on_close()
    core.redraw = true
    return true
  end

  local function header_h() return ui.metrics().control_h + ui.metrics().gap end

  -- Gives the aside its place, and leaves the rest to the messages. The owner of the View sets the whole size again
  -- before each update.
  local function place_aside(self)
    local aside = self.aside
    if not aside then return end
    if has_keys(aside.view) then aside.focused = true elseif has_keys(self) then aside.focused = false end
    aside.split = self.size.x >= 2 * MIN_SIDE * SCALE
    local w = aside.split and math.floor(self.size.x / 2) or self.size.x
    aside.x, aside.y, aside.w, aside.h = self.position.x + self.size.x - w, self.position.y, w, self.size.y
    if aside.split then self.size.x = self.size.x - w end
    local view, head = aside.view, header_h()
    view.position.x, view.position.y = aside.x, aside.y + head
    view.size.x, view.size.y = w, math.max(1, aside.h - head)
  end

  local update = Conversation.update
  function Conversation:update()
    place_aside(self)
    self:update_live()
    update(self)
    if self.aside then self.aside.view:update() end
  end

  local function draw_aside(self)
    local aside, m = self.aside, ui.metrics()
    local x, y, w, head = aside.x, aside.y, aside.w, header_h()
    local pushed = ui.push_look(x, y, w, aside.h, 1, ui.approach(aside, "amount", 1, 22))
    core.push_clip_rect(x, y, w, aside.h)
    aside.view:draw()
    renderer.draw_rect(x, y, w, head, style.wallpaper_surface(style.background))
    renderer.draw_rect(x, y + head - m.border, w, m.border, style.dialog_line)
    if aside.split then renderer.draw_rect(x, y, m.border, aside.h, style.dialog_line) end
    local agent = self.agents_by_id[aside.view.subagent] or aside.view.agent
    local size, font = sizes.button(), ui.role_font("strong")
    local top, left, right = y + math.floor((head - size) / 2), x + m.gap, x + w - m.gap - size
    self:draw_icon_button("aside:close", ui.icons.close, right, top, function() self:close_agent() end)
    local parent = agent.parent and self.agents_by_id[agent.parent]
    if parent then
      self:draw_icon_button("aside:back", ICONS.back, left, top, function() self:open_agent(parent.id) end)
      left = left + size
    end
    draw_state(agent, left, top, size)
    left = left + size + m.text_gap
    local meta, seconds = ui.role_font("meta"), subagents.seconds(agent, os.time())
    if seconds then
      local text = transcript.elapsed(seconds)
      right = right - m.gap - meta:get_width(text)
      renderer.draw_text(meta, text, right, top + parts.centered(meta, size), style.dialog_text_muted)
    end
    renderer.draw_text(font, ui.fit_text(font, tostring(agent.title), right - left - m.gap), left, top + parts.centered(font, size),
      style.dialog_text_strong)
    core.pop_clip_rect()
    ui.pop_look(pushed)
  end

  local draw = Conversation.draw
  function Conversation:draw()
    local aside = self.aside
    if not aside or not aside.x then return draw(self) end
    -- An aside over the whole View hides the messages when it has faded in.
    if aside.split or aside.amount < 1 then draw(self) else self.zones.count = 0 end
    draw_aside(self)
  end

  -- The side at (x, y): the aside's Conversation, or this one. Its second result is true on the aside's header.
  local function side_at(self, x, y)
    local aside = self.aside
    if not aside or not aside.x or x < aside.x then return self end
    if y >= aside.view.position.y then return aside.view end
    return self, true
  end

  local pressed = Conversation.on_mouse_pressed
  function Conversation:on_mouse_pressed(button, x, y, clicks)
    local side, header = side_at(self, x, y)
    if self.aside then self.aside.captured = side end
    if side ~= self then
      focus_side(self, true)
      return side:on_mouse_pressed(button, x, y, clicks)
    elseif header and not self:zone_at(x, y) then return true end
    if self.aside and not header then focus_side(self, false) end
    return pressed(self, button, x, y, clicks)
  end

  local left = Conversation.on_mouse_left
  function Conversation:on_mouse_left()
    local aside = self.aside
    if aside and aside.hovered then aside.hovered:on_mouse_left(); aside.hovered = nil end
    left(self)
  end

  local moved = Conversation.on_mouse_moved
  function Conversation:on_mouse_moved(x, y, dx, dy)
    local aside = self.aside
    local side = aside and aside.captured or side_at(self, x, y)
    if aside and side ~= aside.hovered then
      if aside.hovered then aside.hovered:on_mouse_left() end
      aside.hovered = side ~= self and side or nil
      if side ~= self then left(self) end
    end
    if side == self then return moved(self, x, y, dx, dy) end
    local result = side:on_mouse_moved(x, y, dx, dy)
    self.cursor = side.cursor
    return result
  end

  local released = Conversation.on_mouse_released
  function Conversation:on_mouse_released(button, x, y)
    local aside = self.aside
    local side = aside and aside.captured or self
    if aside then aside.captured = nil end
    if side ~= self then return side:on_mouse_released(button, x, y) end
    return released(self, button, x, y)
  end

  local wheel = Conversation.on_mouse_wheel
  function Conversation:on_mouse_wheel(...)
    local mouse = core.root_panel.mouse
    local side, header = side_at(self, mouse.x, mouse.y)
    if side ~= self then return side:on_mouse_wheel(...) end
    return header or wheel(self, ...)
  end

  local drop = Conversation.on_drop
  function Conversation:on_drop(value)
    local side = value.x and side_at(self, value.x, value.y) or self
    if side ~= self then return side:on_drop(value) end
    return drop(self, value)
  end

  local touch = Conversation.on_touch_moved
  function Conversation:on_touch_moved(x, y, ...)
    local side = side_at(self, x, y)
    if side ~= self then return side:on_touch_moved(x, y, ...) end
    return touch(self, x, y, ...)
  end

  local close = Conversation.on_close
  function Conversation:on_close()
    self:close_agent()
    close(self)
  end
end
