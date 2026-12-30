-- How a Conversation looks: its messages, the message box, the lists and details above it, and Pi's status. Drawing also
-- records the zones that take a click. `view.lua` places the messages and handles the input.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local agent_icons = require "core.agent_icons"
local ui = require "core.ui"
local Button = require "core.ui.button"
local Kbd = require "core.ui.kbd"
local surface = require "core.ui.surface"
local live_fonts = require "core.markdown.live_fonts"
local transcript = require "plugins.pi_conversation.transcript"

local ICONS = {
  copy = "\u{F018F}", edit = "\u{F0CB6}", closed = "\u{F0142}", open = "\u{F0140}", stop = "\u{F04DB}",
  branch = "\u{F062C}", agent = "\u{F06A9}", summary = "\u{F084C}", steps = "\u{F0572}", tool = "\u{F0BE0}",
}
local TOOL_ICONS = {
  bash = ui.icons.console, read = "\u{F09EE}", edit = "\u{F0CB6}", write = "\u{F0CB6}", apply_patch = "\u{F0CB6}",
  grep = ui.icons.search, find = ui.icons.search, ls = ui.icons.folder, fetch_url = ui.icons.web,
}
local PHASES = {thinking = "Thinking", writing = "Writing", preparing_tool = "Preparing a tool call",
  compacting = "Compacting the context", waiting_model = "Waiting for the model"}
local COPIED_SECONDS = 1.5
local PREVIEW_DELAY = 0.25

local function tool_icon(name)
  return TOOL_ICONS[name] or name:find("^bash") and ui.icons.console or name:find("search") and ui.icons.search
    or name:find("agent") and ICONS.agent or ICONS.tool
end

local function number(value) return type(value) == "number" and value or nil end
local function centered(font, h) return math.floor((h - font:get_height()) / 2) end

local function draw_faded(name, amount, x, y, w, h, radius)
  if amount <= 0 then return end
  local pushed = ui.push_look(x, y, w, h, 1, amount)
  surface.draw(name, x, y, w, h, radius)
  ui.pop_look(pushed)
end

local function draw_icon(glyph, color, x, y, w, h)
  common.draw_text(ui.small_icon_font(), color, glyph, "center", x, y, w, h)
end

-- A triangle that turns down as its fold opens, as in the Sidebar.
local function draw_chevron(openness, color, x, y, size)
  local angle, r = openness * math.pi / 2, 3.5 * SCALE
  local c, s, cx, cy = math.cos(angle), math.sin(angle), x + size / 2, y + size / 2
  local function point(px, py) return {cx + px * c - py * s, cy + px * s + py * c} end
  renderer.draw_poly({point(-0.6 * r, -r), point(0.9 * r, 0), point(-0.6 * r, r)}, color)
end

-- Dots in a circle, with one that leads. The Conversation redraws it a few times each second.
local DOTS = 8
local function draw_spinner(color, x, y, w, h)
  local lead = config.transitions and math.floor(system.get_time() * 10) % DOTS or 0
  local radius, dot = 4.5 * SCALE, math.max(1, math.floor(2 * SCALE + 0.5))
  local cx, cy = x + w / 2, y + h / 2
  for i = 0, DOTS - 1 do
    local angle, age = i / DOTS * 2 * math.pi, (lead - i) % DOTS
    renderer.draw_rounded_rect(cx + math.cos(angle) * radius - dot / 2, cy + math.sin(angle) * radius - dot / 2, dot, dot,
      dot / 2, ui.tint(color, 1 - age / DOTS * 0.85))
  end
end

-- `pace` is where an even use would be now, in percent. The bar has a mark there: the part before it that is still free
-- is lighter, and the part after it that is already used has the failure color.
local function draw_meter(x, y, w, h, percent, color, pace)
  local function bar(part, tone)
    local fill = math.min(w, w * part / 100)
    if fill >= h then renderer.draw_rounded_rect(x, y, fill, h, h / 2, tone) end
  end
  bar(100, ui.tint(color, 0.22))
  if pace and percent < pace then bar(pace, ui.tint(color, 0.3)) end
  bar(percent, pace and percent > pace and ui.tone_color("danger") or color)
  if not pace then return end
  if percent > pace then bar(pace, color) end
  local mark, over = math.max(1, common.round(2 * SCALE)), common.round(3 * SCALE)
  renderer.draw_rounded_rect(common.clamp(common.round(x + w * pace / 100 - mark / 2), x, x + w - mark), y - over, mark,
    h + 2 * over, mark / 2, style.dialog_text_strong)
end

return function(Conversation)
  local sizes = Conversation.sizes
  Conversation.parts = {icon = draw_icon, spinner = draw_spinner, faded = draw_faded, centered = centered}

  -- The hover look of `id`, which fades. Returns its amount from 0 to 1.
  function Conversation:fade(id, on)
    self.fades = self.fades or {}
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

  function Conversation:draw_icon_button(id, glyph, x, y, action, color, item)
    local size = sizes.button()
    local hovered = self:zone(id, x, y, size, size, action, item)
    draw_faded("ghost_hover", self:fade(id, hovered), x, y, size, size, ui.metrics().small_radius)
    draw_icon(glyph, color or hovered and style.dialog_text_strong or style.dialog_text_muted, x, y, size, size)
  end

  -- The time and the buttons of the message under the pointer. They sit on its top edge, so they cover little text.
  function Conversation:draw_toolbar(item, x, y, width)
    local block = item.block
    local copy = item.copy or block and block.text
    if not copy or self.copies and self.focused == item.text then return end
    local amount = self:fade("toolbar:" .. item.id, self.hovered_item == item)
    if amount == 0 then return end
    local m, size, font = ui.metrics(), sizes.button(), ui.role_font("meta")
    local time = block and transcript.clock(block.time)
    local w = size + (item.editable and size or 0) + (time and math.ceil(font:get_width(time)) + 2 * m.gap or 0)
    local left, top = x + width - w - m.gap, math.max(self.position.y + m.text_gap, y - math.floor(size * 0.6))
    local pushed = ui.push_look(left, top, w, size, 1, amount)
    self:zone("toolbar:" .. item.id, left, top, w, size, nil, item)
    surface.draw("popover", left, top, w, size, m.small_radius)
    if time then renderer.draw_text(font, time, left + m.gap, top + centered(font, size), style.dialog_text_muted) end
    local copied = self.copied == item.id and system.get_time() - self.copied_time < COPIED_SECONDS
    if copied then core.redraw = true end
    self:draw_icon_button("copy:" .. item.id, copied and ui.icons.check or ICONS.copy, left + w - size, top,
      function() self:copy(copy, item.id) end, copied and ui.tone_color("success") or nil, item)
    if item.editable then
      self:draw_icon_button("edit:" .. item.key, ICONS.edit, left + w - 2 * size, top, function() self:edit_message(item.key) end, nil, item)
    end
    ui.pop_look(pushed)
  end

  -- One line that opens: a run of steps, a step, or a summary. `look` has `icon`, `title`, `summary`, `trail`, `time`,
  -- `tone` for a failure, `trail_tone` and `busy`.
  function Conversation:draw_row(item, x, y, width, look)
    local m, h = ui.metrics(), item.h
    local left = x + item.x
    local w = x + width - left
    local fold = self.folds[item.key]
    local openness = fold and fold.amount or 0
    local hovered = self:zone(item.key, left, y, w, h, function() self:toggle(item.key, item.step) end)
    draw_faded("ghost_hover", self:fade(item.key, hovered), left, y, w, h, m.small_radius)
    local font, meta = ui.role_font("description"), ui.role_font("meta")
    local color = look.tone or hovered and style.dialog_text or style.dialog_text_muted
    if look.busy and not hovered then draw_spinner(ui.tone_color("info"), left, y, h, h)
    elseif hovered or openness > 0 then draw_chevron(openness, color, left, y, h)
    else draw_icon(look.icon, color, left, y, h, h) end
    local right = left + w - m.gap
    local time = hovered and transcript.clock(look.time)
    for _, part in ipairs {{look.trail, look.trail_tone}, {time or nil}} do
      if part[1] then
        right = right - meta:get_width(part[1])
        renderer.draw_text(meta, part[1], right, y + centered(meta, h), part[2] or style.dialog_text_muted)
        right = right - m.gap
      end
    end
    local tx = left + h + m.text_gap
    tx = renderer.draw_text(font, ui.fit_text(font, look.title, right - tx), tx, y + centered(font, h),
      look.tone or look.busy and style.dialog_text_strong or style.dialog_text) + m.gap
    if look.summary and look.summary ~= "" and tx < right then
      renderer.draw_text(font, ui.fit_text(font, look.summary, right - tx), tx, y + centered(font, h),
        look.busy and style.dialog_text or style.dialog_text_muted)
    end
  end

  -- The frame of a text that the user can send, with its send button: the draft, and a message that the user edits.
  function Conversation:draw_frame(box, x, y, w, h)
    local m = ui.metrics()
    local focused = self:text_box() == box and core.active_view and core.active_view.in_conversation == self
    surface.draw("well", x, y, w, h, m.group_radius, box == self.box and self.error and style.dialog_danger
      or focused and style.dialog_focus_ring or nil)
  end

  function Conversation:draw_send(box, x, y, w, h)
    local size, inset = sizes.button(), math.floor((ui.metrics().gap * 2 + box:get_line_height() - sizes.button()) / 2)
    local bx, by = x + w - math.max(2, inset) - size, y + h - math.max(2, inset) - size
    local ready = self:can_send(box)
    local stop = box == self.box and self.working and box:is_blank()
    if box ~= self.box and not ready then return end
    if stop then ready = not self.stopping end
    local id = "send" .. (box == self.box and "" or ":" .. box.block.key)
    local hovered = self:zone(id, bx, by, size, size, function() if stop then self:stop() else self:send(box) end end)
    local pushed = ui.push_look(bx, by, size, size, 1, ready and 1 or ui.DISABLED_OPACITY)
    local base = ready and "lit" or "raised"
    surface.draw_faded(base, base .. "_hover", self:fade(id, ready and hovered), bx, by, size, size, size / 2)
    draw_icon(stop and ICONS.stop or ui.icons.arrow_up, surface.get(base).text, bx, by, size, size)
    ui.pop_look(pushed)
  end

  -- Text that Tab adds, after the caret of `box`.
  function Conversation:draw_ghost(box)
    local ghost = box == self.focused and self:ghost()
    if not ghost then return end
    local font, line = live_fonts.body(box), #box.buffer.lines
    local x, y = box:get_caret_screen_position(line, #box.buffer.lines[line])
    y = y + centered(font, live_fonts.body_line_height(box))
    self.kbd = self.kbd or Kbd {keys = "tab"}
    local kbd_w = self.kbd:content_width()
    local room = box.position.x + box.size.x - kbd_w - ui.metrics().gap - x
    if room <= 0 then return end
    x = renderer.draw_text(font, ui.fit_text(font, ghost, room), x, y, style.dialog_placeholder)
    self.kbd:place(x + ui.metrics().gap, y, kbd_w, font:get_height())
    self.kbd:draw_node()
  end

  local function draw_step(self, item, x, y, width)
    local step = item.step
    local busy = step.running and self.working
    local started = busy and self.running[step.id or ""]
    local since = started and started.since
    -- A call without a start waits for the ones before it.
    self:draw_row(item, x, y, width, {icon = tool_icon(step.name), title = step.name,
      summary = step.agents and step.name ~= "subagent_start" and self:agent_titles(step.agents) or item.summary or step.summary, time = step.time,
      busy = started ~= nil and started ~= false, tone = step.failed and ui.tone_color("danger") or nil,
      trail = since and transcript.elapsed(os.time() - since / 1000)
        or step.seconds and step.seconds >= 0.1 and transcript.duration(step.seconds) or nil})
  end

  local function draw_item(self, item, x, top, width)
    local m, y = ui.metrics(), top + item.y
    if item.kind == "user" then
      -- A message that the user just sent glides from the box to its place.
      local move = self.moves[item.key]
      if move then
        if move.from then move.offset, move.offset_time, move.from = config.transitions and move.from - y or 0, system.get_time(), nil end
        y = y + ui.approach(move, "offset", 0, 16)
        if move.offset == 0 then self.moves[item.key] = nil end
      end
      local editing = self.copies and self.copies[item.key] == item.text
      local pushed = item.sent and ui.push_look(x, y, width, item.h, 1, 0.6)
      if editing and self:text_box() == item.text then self:draw_frame(item.text, x, y, width, item.h)
      else surface.draw("group", x, y, width, item.h, m.group_radius) end
      if item.author then
        renderer.draw_text(ui.role_font("strong"), item.author, x + item.x, y + item.pad, ui.tone_color("info"))
      end
      item.text:place(x + item.x, y + item.pad + item.head, item.w)
      item.text:draw()
      ui.pop_look(pushed)
      if item.sent and item.sent.queue then
        local font = ui.role_font("meta")
        renderer.draw_text(font, "Queued", x + width - m.pad_x - font:get_width("Queued"), y + centered(font, item.h), style.dialog_text_muted)
      end
      if editing then
        self:draw_ghost(item.text)
        self:draw_send(item.text, x, y, width, item.h)
      else self:draw_toolbar(item, x, y, width) end
    elseif item.kind == "assistant" then
      local editing = self.copies and self.copies[item.key] == item.text
      if editing and self:text_box() == item.text then
        self:draw_frame(item.text, x - m.pad_x, y - m.gap, width + 2 * m.pad_x, item.h + 2 * m.gap)
      end
      item.text:place(x, y, item.w)
      item.text:draw()
      -- The button sits on the lower edge of the frame, so it covers no text.
      if editing then self:draw_send(item.text, x, y, width + m.pad_x, item.h + m.gap + sizes.button())
      else self:draw_toolbar(item, x, y, width) end
    elseif item.kind == "detail" then
      -- A line at the left joins the details to their step.
      renderer.draw_rect(x + item.x - m.gap - m.border, y, m.border, item.h - m.text_gap, ui.tint(style.dialog_text_muted, 0.35))
      item.text:place(x + item.x, y + item.pad, item.w)
      item.text:draw()
      self:draw_toolbar(item, x, y + m.gap, width)
    elseif item.kind == "call" then
      local font = ui.role_font("description")
      for i, line in ipairs(item.lines) do
        renderer.draw_text(font, ui.fit_text(font, line, width - item.x - m.gap), x + item.x + m.text_gap, y + (i - 1) * font:get_height(),
          style.dialog_text_muted)
      end
    elseif item.kind == "line" then
      local font = ui.role_font("meta")
      common.draw_text(font, item.block.tone and ui.tone_color(item.block.tone) or style.dialog_text_muted,
        ui.fit_text(font, item.block.text, width), "left", x, y, width, item.h)
    elseif item.kind == "summary" then
      self:draw_row(item, x, y, width, {icon = ICONS.summary, title = item.block.title, time = item.block.time,
        summary = transcript.summary_preview(item.block.text)})
    elseif item.kind == "step" then draw_step(self, item, x, y, width)
    elseif item.kind == "agents" then self:draw_agent_rows(item.rows, x, y, width, item.h, item.key, item)
    elseif item.kind == "run" then
      local summary, failures = transcript.run_summary(item.block, item.count)
      self:draw_row(item, x, y, width, {icon = ICONS.steps, title = item.count .. (item.count == 1 and " step" or " steps"), summary = summary,
        time = item.block.steps[1].time, trail = failures > 0 and failures .. " failed" or nil, trail_tone = ui.tone_color("danger")})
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

  -- Draws one item with what changes now: its fold, and the fade of something new.
  function Conversation:draw_item(item, x, top, width)
    local birth = item.key and self.births[item.key]
    local pushed
    if birth then
      pushed = ui.push_look(x, top + item.y, width, item.h, 1, ui.approach(birth, "amount", 1, 12))
      if birth.amount == 1 then self.births[item.key] = nil end
    end
    if item.clip then core.push_clip_rect(self.position.x, self.position.y, self.size.x, math.max(0, top + item.clip - self.position.y)) end
    draw_item(self, item, x, top, width)
    if item.clip then core.pop_clip_rect() end
    ui.pop_look(pushed)
  end

  --------------------------------------------------------------------------------------------------------------
  -- Above the message box: the lists, the details, and what Pi does now

  function Conversation:draw_picker_row(picker, row, x, y, w, h, state)
    if picker.kind == "agents" then return self:draw_agent_row(row, x, y, w, h) end
    local m, font, meta = ui.metrics(), ui.font(), ui.role_font("description")
    local left, right = x + m.pad_x, x + w - m.pad_x
    if row.current then
      right = right - sizes.button()
      draw_icon(ui.icons.check, ui.tone_color("success"), right, y, sizes.button(), h)
    end
    if picker.kind == "git" then
      for _, part in ipairs {{row.removed, "-", "danger"}, {row.added, "+", "success"}, {not row.added and row.state, "", "neutral"}} do
        local value = part[1]
        if value and value ~= 0 then
          local text = part[2] .. value
          right = right - meta:get_width(text)
          renderer.draw_text(meta, text, right, y + centered(meta, h), ui.tone_color(part[3]))
          right = right - m.gap
        end
      end
    end
    local name = (picker.kind == "command" and "/" or "") .. row.text
    local end_x = renderer.draw_text(font, ui.fit_text(font, name, right - left, picker.kind == "git"), left, y + centered(font, h),
      state.selected and style.dialog_text_strong or style.dialog_text)
    -- Descriptions line up, unless a long name needs the room.
    local info_x = math.max(end_x + m.gap, left + (picker.kind == "message" and 0 or math.floor(w * 0.34)))
    if row.info and info_x < right then
      renderer.draw_text(meta, ui.fit_text(meta, row.info, right - info_x), info_x, y + centered(meta, h), style.dialog_text_muted)
    end
  end

  local function draw_picker(self)
    local picker = self.picker
    if not picker then return end
    local m, list, input = ui.metrics(), picker.list, picker.input
    local pad = m.text_gap
    local input_h = input and input:get_line_height() + 2 * m.gap or 0
    local bottom = self.box_y - m.gap
    local _, h = list:measure()
    h = math.min(h, math.max(list.row_height, bottom - self.position.y - 4 * m.gap - input_h))
    local box = picker.box or {amount = 0, amount_time = system.get_time()}
    picker.box = box
    box.x, box.w, box.h = self.box_x, self.box_w, h + input_h + 2 * pad
    box.y = bottom - box.h
    local pushed = ui.push_look(box.x, box.y, box.w, box.h, 1, ui.approach(box, "amount", 1, 30))
    surface.draw("popover", box.x, box.y, box.w, box.h, m.group_radius)
    list:set_rect(box.x + pad, box.y + pad, box.w - 2 * pad, h)
    list:draw(true)
    if input then
      -- The filter stays in place at the lower edge while the list changes its height.
      local y = box.y + box.h - input_h
      renderer.draw_rect(box.x, y - m.border, box.w, m.border, ui.tint(style.dialog_text_muted, 0.2))
      input:place(box.x + pad + m.pad_x, y + m.gap, box.w - 2 * (pad + m.pad_x), input:get_line_height())
      if input:is_blank() then
        renderer.draw_text(input:get_font(), picker.title or "", input.position.x, y + m.gap, style.dialog_placeholder)
      end
      input:draw()
    end
    ui.pop_look(pushed)
  end

  -- The lines of the context details, from the top. Each has a height and a function that draws it.
  local function usage_lines(self)
    local m, context = ui.metrics(), self.pi_context or {}
    local font, meta, strong = ui.font(), ui.role_font("description"), ui.role_font("strong")
    local lines = {}
    local function line(h, draw) lines[#lines + 1] = {h = h, draw = draw} end
    local function text(left, right, left_font, color)
      local h = math.max(left_font:get_height(), meta:get_height()) + m.text_gap
      line(h, function(x, y, w)
        renderer.draw_text(left_font, left, x, y, color)
        if right then renderer.draw_text(meta, right, x + w - meta:get_width(right), y + left_font:get_height() - meta:get_height(), style.dialog_text_muted) end
      end)
    end
    local function meter(percent, color, pace)
      line(math.floor(5 * SCALE) + m.gap, function(x, y, w) draw_meter(x, y, w, math.floor(5 * SCALE), percent, color, pace) end)
    end
    local function gap() line(m.gap, function() end) end

    local percent, tokens, window = number(context.percent), number(context.tokens), number(context.window) or 0
    local _, tone = self:context_look()
    local color = tone and ui.tone_color(tone) or style.dialog_text_strong
    text(percent and ("%.1f%%"):format(percent) or "?",
      (tokens and transcript.tokens(tokens) or "?") .. " of " .. transcript.tokens(window) .. " tokens", ui.role_font("title"), color)
    meter(percent or 0, tone and color or ui.tone_color("info"))
    text(context.compacting and "Compacting" or context.auto == true and "Automatic compaction is on" or "Automatic compaction is off",
      nil, meta, style.dialog_text_muted)
    local usage = type(context.usage) == "table" and context.usage or {}
    gap()
    for _, item in ipairs {{"input", "Input"}, {"output", "Output"}, {"cache_read", "Cache read"}, {"cache_write", "Cache write"}} do
      local value = number(usage[item[1]])
      if value and value > 0 then text(item[2], transcript.tokens(value), meta, style.dialog_text) end
    end
    if number(usage.cache_hit) then text("Cached part of the last prompt", ("%.1f%%"):format(usage.cache_hit), meta, style.dialog_text) end
    if number(usage.cost) and usage.cost > 0 then text("Cost", ("$%.3f"):format(usage.cost), meta, style.dialog_text) end

    -- The limits come from an extension of Pi that tracks the account.
    local limits, now = type(context.limits) == "table" and context.limits or nil, os.time()
    if limits and (number(limits.session) or number(limits.weekly)) then
      gap()
      local age = now - (number(limits.checkedAt) or now * 1000) / 1000
      text(type(limits.name) == "string" and limits.name or "Usage", age >= 600 and "Checked " .. transcript.span(age) .. " ago" or nil,
        strong, style.dialog_text_strong)
      for _, item in ipairs {{"session", "5-hour"}, {"weekly", "Weekly"}} do
        local used, reset = number(limits[item[1]]), (number(limits[item[1] .. "ResetAt"]) or 0) / 1000
        if used then
          -- A limit that has reset no longer tells its use.
          local current = reset == 0 or reset > now
          local limit_tone = current and (used >= 95 and "danger" or used > 80 and "warning") or nil
          local left = reset - now
          text(item[2] .. (current and (" %d%%"):format(used) or ""), reset > 0 and (not current and "Reset" or "Resets "
            .. (left < 86400 and "in " .. transcript.span(left) or os.date("%a %H:%M", reset))) or nil,
            font, limit_tone and ui.tone_color(limit_tone) or style.dialog_text)
          meter(current and used or 0, ui.tone_color(limit_tone or "info"), transcript.pace(limits, item[1], now))
        end
      end
    end
    return lines
  end

  local function draw_usage(self)
    local popover = self.popover
    if not popover then return end
    local m = ui.metrics()
    local pad, w = m.row_pad_x, math.min(self.box_w, math.floor(340 * SCALE))
    local lines, h = usage_lines(self), 0
    for _, line in ipairs(lines) do h = h + line.h end
    local compacts = not self.subagent
    popover.button = popover.button or Button {label = "Compact", size = "small"}
    popover.model_button = popover.model_button or Button {label = "Compact with model", size = "small"}
    local model_w, button_h = popover.model_button:measure()
    if not compacts then button_h = -m.gap end
    local box = popover.box or {}
    popover.box = box
    box.w, box.h = w, h + button_h + m.gap + 2 * pad
    box.x, box.y = self.box_x + self.box_w - w, self.box_y + self.box_h - box.h
    local amount = ui.approach(popover, "amount", 1, 26)
    local pushed = ui.push_look(box.x, box.y, box.w, box.h, 0.98 + 0.02 * amount, amount)
    surface.draw("popover", box.x, box.y, box.w, box.h, m.group_radius)
    local y = box.y + pad
    for _, line in ipairs(lines) do
      line.draw(box.x + pad, y, w - 2 * pad)
      y = y + line.h
    end
    local enabled = not self.working and not (self.pi_context and self.pi_context.compacting) and self.instance ~= nil
    local function draw_button(button, id, left, button_w, action)
      button.enabled = enabled
      button:set_rect(left, y + m.gap, button_w, button_h)
      button.hovered = self:zone(id, left, y + m.gap, button_w, button_h, enabled and function()
        self.popover = nil
        action()
      end or nil)
      button:draw(false)
    end
    local room = w - 2 * pad
    if not compacts then ui.pop_look(pushed); return end
    if self:compacts_with_model() then
      room = room - model_w - m.gap
      draw_button(popover.model_button, "compact_model", box.x + pad + room + m.gap, model_w, function() self:pick_compact_model() end)
    end
    draw_button(popover.button, "compact", box.x + pad, room, function() self:compact() end)
    ui.pop_look(pushed)
  end

  -- What the path under the pointer names: a small view of an image, and the whole path.
  local function draw_path_preview(self)
    local path = self.hovered_path
    if not path then self.preview = nil; return end
    if system.get_time() < self.hovered_path_time + PREVIEW_DELAY then core.redraw = true; return end
    local preview = self.preview
    if not preview or preview.path ~= path then
      preview = {path = path, amount = 0, amount_time = system.get_time()}
      self.preview = preview
      local file = self:local_file(path)
      local image = file and require("core.image_formats").is_supported(file) and canvas.load_image(file) or nil
      if image then
        local iw, ih = image:get_size()
        local scale = math.min(1, 320 * SCALE / iw, 200 * SCALE / ih)
        preview.w, preview.h = math.max(1, math.floor(iw * scale)), math.max(1, math.floor(ih * scale))
        preview.image = scale < 1 and image:scaled(preview.w, preview.h, "linear") or image
      end
    end
    local m, font = ui.metrics(), ui.role_font("meta")
    local label = ui.fit_text(font, path, math.min(self.size.x - 4 * m.gap, 480 * SCALE), true)
    local w = math.max(preview.w or 0, math.ceil(font:get_width(label))) + 2 * m.gap
    local h = (preview.h and preview.h + m.gap or 0) + font:get_height() + 2 * m.gap
    local x = common.clamp(self.pointer_x - m.gap, self.position.x + m.gap, math.max(self.position.x + m.gap, self.position.x + self.size.x - w - m.gap))
    local y = self.pointer_y - h - 2 * m.gap
    if y < self.position.y then y = self.pointer_y + 3 * m.gap end
    local pushed = ui.push_look(x, y, w, h, 1, ui.approach(preview, "amount", 1, 26))
    surface.draw("popover", x, y, w, h, m.small_radius)
    if preview.image then renderer.draw_canvas(preview.image, x + m.gap, y + m.gap) end
    renderer.draw_text(font, label, x + m.gap, y + h - m.gap - font:get_height(), style.dialog_text_muted)
    ui.pop_look(pushed)
  end

  -- What Pi does now, just above the message box, as Pi's own working line says it. The commands that Pi left in the
  -- background are at the right.
  local function draw_status_line(self, x, y, width)
    local font, label, color = ui.role_font("description"), nil, style.dialog_text_muted
    local h = font:get_height()
    local right = self:draw_agent_count(x + width, y)
    local jobs = self.jobs
    if jobs and #jobs > 0 then
      local job = jobs[1]
      local text = tostring(job.title) .. (number(job.elapsed_ms) and "  " .. transcript.elapsed(job.elapsed_ms / 1000) or "")
        .. (#jobs > 1 and "  +" .. #jobs - 1 or "")
      text = ui.fit_text(font, text, width * 0.45)
      right = right - font:get_width(text)
      renderer.draw_text(font, text, right, y, style.dialog_text_muted)
      right = right - h - ui.metrics().text_gap
      draw_icon(ui.icons.console, ui.tone_color("info"), right, y, h, h)
    end
    if self.error then
      label, color = self.error, style.dialog_danger
    elseif self.failure and self.loaded then
      label, color = self.failure, ui.tone_color("warning")
    elseif self.uploads > 0 then label = "Uploading"
    elseif self.copied == "all" and system.get_time() - self.copied_time < 2 then
      label, color = "Copied the conversation", ui.tone_color("success")
      core.redraw = true
    elseif self.stopping then
      label = "Stopping"
    elseif self.working and not self.waiting then
      local count, name = 0, nil
      for _, tool in pairs(self.running) do count, name = count + 1, tool.name end
      label = self.phase == "running_tools" and count > 0
        and (count == 1 and "Running " .. tostring(name):gsub("^mcp__.-__", "") or "Running " .. count .. " tools")
        or PHASES[self.phase] or "Working"
      draw_spinner(ui.tone_color("info"), x, y, h, h)
      x = x + h + ui.metrics().text_gap
      local since = self.pi_context and number(self.pi_context.turn_since) or self.phase_since
      local time = since and transcript.elapsed(os.time() - since / 1000)
      local tx = renderer.draw_text(font, label, x, y, style.dialog_text)
      if time then renderer.draw_text(font, time, tx + ui.metrics().gap, y, style.dialog_text_muted) end
      return
    elseif self:cold_for() then
      label, color = "The cache is probably cold · idle " .. transcript.span(self:cold_for()), ui.tone_color("warning")
    end
    if label then renderer.draw_text(font, ui.fit_text(font, label, right - x - ui.metrics().gap), x, y, color) end
  end

  -- The use of the context, with the same limits as Pi's footer. Only its color changes when it fills up.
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

  -- Pi's footer: the branch, its changes and the folder at the left; tokens, context, model and thinking at the right.
  -- A narrow View drops the tokens first, then the folder and the changes. The context and the model always show. A
  -- click on a part shows more about it.
  local function draw_footer(self, x, width)
    local m, font = ui.metrics(), ui.role_font("meta")
    local h = font:get_height() + 2 * m.text_gap
    local y = self.position.y + self.size.y - sizes.footer() + m.gap
    local ty = y + m.text_gap
    local muted, right = style.dialog_text_muted, x + width
    local gap = m.gap

    -- Records the zone of a part and draws its hover look. Returns whether the pointer is over it.
    local function part_zone(id, left, w, action)
      local hovered = action and self:zone(id, left, y, w, h, action)
      draw_faded("ghost_hover", self:fade(id, hovered), left, y, w, h, m.small_radius)
      return hovered
    end
    local changes = not self.subagent
    -- `model` puts the mark of the model's maker before the label, as in the Project Sidebar.
    local function choice(id, label, action, model)
      local mark = agent_icons.provider(model) and agent_icons.width("pi", h) or 0
      local label_x = m.text_gap + (mark > 0 and mark + m.text_gap or 0)
      local w = math.ceil(font:get_width(label)) + label_x + m.text_gap
      right = right - w
      local hovered = part_zone(id, right, w, action)
      if mark > 0 then agent_icons.draw("pi", right + m.text_gap, y, h, model) end
      renderer.draw_text(font, label, right + label_x, ty, hovered and style.dialog_text_strong or style.dialog_text)
    end
    if self.model then
      if self.thinking then
        choice("thinking", self.thinking == "off" and "thinking off" or self.thinking, changes and function() self:pick_thinking() end)
      end
      local model = tostring(self.model.id)
      choice("model", ui.fit_text(font, model, width * 0.4), changes and function() self:pick_model("") end, model)
      right = right - gap
    end

    local label, tone, percent = self:context_look()
    if label then
      local meter = math.floor(48 * SCALE)
      local w = meter + m.gap + math.ceil(font:get_width(label)) + 2 * m.gap
      right = right - w
      local color = tone and ui.tone_color(tone) or muted
      local hovered = part_zone("usage", right, w, function() self:show_usage() end)
      local bar_h = math.max(2, math.floor(4 * SCALE))
      draw_meter(right + m.gap, y + math.floor((h - bar_h) / 2), meter, bar_h, percent, color)
      renderer.draw_text(font, label, right + 2 * m.gap + meter, ty, not tone and hovered and style.dialog_text_strong or color)
      right = right - gap
    end

    -- The rest shows as far as it fits, the most useful parts first.
    local parts, git = {}, self.git
    if git and git.branch then
      local pieces = {{ICONS.branch, muted, icon = true}, {git.branch, style.dialog_text}}
      if git.files > 0 then
        pieces[#pieces + 1] = {" " .. git.files .. (git.files == 1 and " file" or " files"), muted}
        if git.added > 0 then pieces[#pieces + 1] = {"+" .. git.added, ui.tone_color("success")} end
        if git.removed > 0 then pieces[#pieces + 1] = {"-" .. git.removed, ui.tone_color("danger")} end
      end
      parts[#parts + 1] = {id = "git", action = function() self:pick_change() end, pieces = pieces}
    end
    local folder = self.session.cwd()
    if folder then
      parts[#parts + 1] = {id = "folder", pieces = {{home_path(folder), muted}}, action = self.session.on_this_pc() and function()
        local items = require("core.file_link_menu").items(folder)
        if items then require("core.context_menu").open(self.pointer_x or x, y, items) end
      end or nil}
    end
    x = x - m.text_gap
    for _, part in ipairs(parts) do
      local w = 2 * m.text_gap
      for i, piece in ipairs(part.pieces) do
        w = w + (piece.icon and ui.small_icon_font() or font):get_width(piece[1]) + (i > 1 and m.text_gap or 0)
      end
      if x + w > right then return end
      part_zone(part.id, x, w, part.action)
      local px = x + m.text_gap
      for i, piece in ipairs(part.pieces) do
        if i > 1 then px = px + m.text_gap end
        if piece.icon then
          local icon_w = ui.small_icon_font():get_width(piece[1])
          draw_icon(piece[1], piece[2], px, y, icon_w, h)
          px = px + icon_w
        else
          px = renderer.draw_text(font, piece[1], px, ty, piece[2])
        end
      end
      x = x + w + m.text_gap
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

  local function draw_box(self)
    local box = self.box
    self:draw_frame(box, self.box_x, self.box_y, self.box_w, self.box_h)
    if box:get_text() == "" and not self:ghost() then
      -- A space in an empty box moves only the caret.
      local font, x, y = live_fonts.body(box), box:get_caret_screen_position(1, 1)
      local label = "Message " .. (self.agent and tostring(self.agent.title) or "Pi")
      renderer.draw_text(font, ui.fit_text(font, label, box.position.x + box.size.x - x), x, y + centered(font, live_fonts.body_line_height(box)),
        style.dialog_placeholder)
    end
    box:draw()
    self:draw_ghost(box)
    self:draw_send(box, self.box_x, self.box_y, self.box_w, self.box_h)
  end

  function Conversation:draw()
    self:draw_background(style.background)
    self.zones.count = 0
    local m, x, width = ui.metrics(), self:column()
    local bottom = self:messages_bottom()
    core.push_clip_rect(self.position.x, self.position.y, self.size.x, math.max(0, bottom - self.position.y))
    local top = self.position.y - self.scroll.y
    for _, item in ipairs(self.items) do
      if top + item.y + item.h > self.position.y and top + item.y < bottom and not self.moves[item.key or ""] then
        self:draw_item(item, x, top, width)
      end
    end
    if #self.items == 0 then
      local label = self.loaded and (self.working and "Starting" or "New conversation")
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
    self:draw_live(x, width)
    draw_status_line(self, x, self.box_y - ui.role_font("description"):get_height() - m.gap, width)
    if not self.read_only then draw_box(self) end
    draw_footer(self, x, width)
    -- A message on its way from the box draws over the box.
    for _, item in ipairs(self.items) do
      if self.moves[item.key or ""] then self:draw_item(item, x, top, width) end
    end
    self:draw_scrollbar()
    draw_picker(self)
    draw_usage(self)
    draw_path_preview(self)
  end
end
