-- How the Project Board looks: the header, a column for each Tab Group, and the unmerged work or the open Conversation
-- at the right. It records the zones that take a click, and the places of the cards for a drag.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local agent_icons = require "core.agent_icons"
local launcher = require "core.project_launcher"
local look = require "core.project_look"
local tab = require "core.tab"
local wakeup = require "core.wakeup"
local ui = require "core.ui"
local surface = require "core.ui.surface"
local cards = require "plugins.project_board.cards"

local ICONS = {branch = "\u{F062C}", clock = "\u{F0150}", worktree = "\u{F0645}", chevron = "\u{F0142}"}
local MOVE_RATE, SCROLL_RATE, PANEL_RATE = 20, 24, 18
local TONES = {blocked = "warning", unread = "info"}
local CHIPS = {{"blocked", "needs you", "need you", "warning"}, {"working", "working", "working", "success"},
  {"unread", "done", "done", "info"}}

local function px(value) return math.floor(value * SCALE + 0.5) end

local metrics_cache, metrics_key
local function metrics()
  local font = ui.font()
  if metrics_cache and metrics_key == font then return metrics_cache end
  metrics_key = font
  local body, code = ui.role_font("description"), style.get_scaled_font(style.code_font, ui.role_font("description"):get_size() * 0.94)
  metrics_cache = {
    pad = px(20), gap = px(12), header_h = px(64), badge = px(32), column_min = px(270), column_max = px(400), column_pad = px(10),
    column_head = px(44), card_pad = px(12), card_gap = px(8), icon = px(22), side = px(340), panel = px(720), ghost = px(120),
    radius = px(12), card_radius = px(9), snoozed_h = px(30), line = body:get_height() + px(3), code_pad = px(4),
    title_line = ui.role_font("strong"):get_height() + px(2), body = body, code = code,
    fonts = {plain = body, strong = style.get_scaled_font(body, body:get_size(), "bold"), code = code},
    title = style.get_scaled_font(style.prose_heading_font, px(24)),
    badge_font = style.get_scaled_font(style.view_text_font, px(16), "bold"),
  }
  return metrics_cache
end

local function text(font, color, value, x, y) renderer.draw_text(font, value, x, y, color) end
local function middle(font, y, h) return math.floor(y + (h - font:get_height()) / 2) end

return function(board)
  local function clip(x, y, w, h, draw)
    local old = board.clip
    board.clip = {x = x, y = y, w = math.max(0, w), h = math.max(0, h)}
    core.push_clip_rect(x, y, board.clip.w, board.clip.h)
    draw()
    core.pop_clip_rect()
    board.clip = old
  end

  local function hover_look(id, hovered, x, y, w, h, radius)
    local amount = board.fade(id, hovered)
    if amount == 0 then return end
    local pushed = ui.push_look(x, y, w, h, 1, amount)
    surface.draw("ghost_hover", x, y, w, h, radius)
    ui.pop_look(pushed)
  end

  -- A small button of an icon, a label or both. `right` puts its right edge at x. Returns its width.
  local function button(id, icon, label, x, y, h, action, opts)
    opts = opts or {}
    local m, font = ui.metrics(), ui.font()
    local icon_w = icon and px(18) or 0
    local w = icon_w + (label and font:get_width(label) + (icon and m.icon_gap or 0) or 0) + 2 * (label and px(10) or px(5))
    if opts.right then x = x - w end
    local hovered = board.zone(id, x, y, w, h, action, opts)
    hover_look(id, hovered, x, y, w, h, m.small_radius)
    local color = opts.color or hovered and style.dialog_text_strong or style.dialog_text_muted
    local left = x + (label and px(10) or px(5))
    if type(icon) == "function" then icon(left, y, h)
    elseif icon then common.draw_text(ui.small_icon_font(), color, icon, "center", left, y, icon_w, h) end
    if label then text(font, color, label, left + icon_w + (icon and m.icon_gap or 0), middle(font, y, h)) end
    return w
  end

  -- What a card says below its title: the agent's question, its newest steps, or its last reply.
  local layouts = setmetatable({}, {__mode = "k"})
  local function layout_card(card, width)
    local m, reply = metrics(), card.session and board.replies[card.session]
    local source = card.question or card.state == "working" and (card.step or "") .. table.concat(reply and reply.steps or {}, "\n")
      or reply and reply.text or ""
    local key = table.concat({card.title, card.state, card.time or "", width, m.body:get_size(), source}, "\1")
    local cache = layouts[card.view]
    if cache and cache.key == key then return cache end
    cache = {key = key}
    layouts[card.view] = cache
    local inner = width - 2 * m.card_pad
    local title_font = ui.role_font("strong")
    cache.time_w = card.time and ui.role_font("meta"):get_width(card.time) or 0
    cache.title = tab.wrap(title_font, card.title, inner - m.icon - cache.time_w - px(10), 2)
    if card.state == "working" and not card.question then
      cache.steps = {}
      local steps = {}
      if card.step then steps[1] = card.step end
      for _, step in ipairs(reply and reply.steps or {}) do
        if #steps < 3 and step ~= steps[1] then steps[#steps + 1] = step end
      end
      for i, step in ipairs(steps) do cache.steps[i] = tab.fit(m.code, step, inner) end
    elseif source ~= "" then
      cache.lines = cards.wrap(card.question and {{source, "strong"}} or cards.spans(source), inner,
        (card.question or card.state == "unread") and 4 or 2, m.fonts, m.code_pad)
      if #cache.lines[1] == 0 then cache.lines = nil end
    end
    local rows = #(cache.lines or cache.steps or {})
    cache.h = 2 * m.card_pad + #cache.title * m.title_line + (rows > 0 and px(5) + rows * m.line or 0)
    return cache
  end

  local function draw_card(card, x, y, w, held)
    local m, shape = metrics(), layout_card(card, w)
    local h, r, base = shape.h, m.card_radius, surface.get("group")
    local tone = card.failed and ui.tone_color("danger") or TONES[card.state] and ui.tone_color(TONES[card.state])
    local id = "card:" .. card.id
    local hovered = not held and board.zone(id, x, y, w, h, function()
      if board.panel and board.panel.id == card.id then board.close_panel() else board.open(card) end
    end, {card = card, drag = true, menu = function() return board.card_items(card) end})
    if held then
      surface.draw("popover", x, y, w, h, r)
    else
      surface.draw({fill = tone and ui.mix(base.fill, tone, 0.17) or base.fill,
        fill_bottom = tone and ui.mix(base.fill_bottom or base.fill, tone, 0.05) or base.fill_bottom, rim = base.rim,
        rim_bottom = base.rim_bottom}, x, y, w, h, r, tone and ui.mix(base.fill, tone, 0.55) or nil)
      hover_look(id, hovered, x, y, w, h, r)
    end
    local open = board.panel and board.panel.id == card.id
    local ring = board.fade("ring:" .. card.id, open or board.selected == card.id and launcher.has_keyboard())
    if ring > 0 and not held then
      ui.draw_rounded_outline(x, y, w, h, r, math.max(1, px(1.5)), ui.fade(style.dialog_focus_ring, ring * (open and 1 or 0.7)))
    end
    local pushed = card.unloaded and card.state == "idle" and ui.push_look(x, y, w, h, 1, 0.72)
    local left, top, right = x + m.card_pad, y + m.card_pad, x + w - m.card_pad
    agent_icons.draw(card.app, left - px(2), top - px(1), m.title_line, card.model)
    local title_font, meta = ui.role_font("strong"), ui.role_font("meta")
    for i, line in ipairs(shape.title) do text(title_font, style.dialog_text_strong, line, left + m.icon, top + (i - 1) * m.title_line) end
    if card.time then
      text(meta, tone or card.state == "working" and ui.tone_color("success") or style.dialog_text_muted, card.time,
        right - shape.time_w, middle(meta, top, m.title_line))
    end
    top = top + #shape.title * m.title_line + px(5)
    for i, step in ipairs(shape.steps or {}) do
      text(m.code, i == 1 and style.dialog_text or style.dialog_text_dim, step, left, middle(m.code, top + (i - 1) * m.line, m.line))
    end
    local plain = card.question and tone or card.state == "unread" and style.dialog_text or style.dialog_text_muted
    local colors = {plain = plain, strong = card.question and tone or card.state == "unread" and style.dialog_text_strong or style.dialog_text,
      code = card.state == "unread" and style.dialog_text_strong or style.dialog_text}
    for i, line in ipairs(shape.lines or {}) do
      local ly = top + (i - 1) * m.line
      for _, run in ipairs(line) do
        local font, inset = m.fonts[run.style], 0
        if run.style == "code" then
          inset = m.code_pad
          renderer.draw_rounded_rect(left + run.x, ly + px(1), run.w, m.line - px(3), px(4), ui.tint(style.dialog_text_strong, 0.09))
        end
        text(font, colors[run.style], run.text, left + run.x + inset, middle(font, ly, m.line - px(1)))
      end
    end
    ui.pop_look(pushed)
    return h
  end

  local function draw_snoozed_row(card, x, y, w)
    local m, font, meta = metrics(), ui.font(), ui.role_font("meta")
    local id = "card:" .. card.id
    local tone = card.state == "blocked" and ui.tone_color("warning")
    local hovered = board.zone(id, x, y, w, m.snoozed_h, function() board.open(card) end,
      {card = card, menu = function() return board.card_items(card) end})
    hover_look(id, hovered, x, y, w, m.snoozed_h, m.card_radius)
    if board.selected == card.id and launcher.has_keyboard() or board.panel and board.panel.id == card.id then
      ui.draw_rounded_outline(x, y, w, m.snoozed_h, m.card_radius, math.max(1, px(1.5)), style.dialog_focus_ring)
    end
    local time_w = card.time and meta:get_width(card.time) or 0
    local pushed = ui.push_look(x, y, w, m.snoozed_h, 1, hovered and 1 or 0.75)
    agent_icons.draw(card.app, x + px(8), y, m.snoozed_h, card.model)
    text(font, tone or style.dialog_text_muted, tab.fit(font, card.title, w - m.icon - time_w - px(28)), x + px(10) + m.icon, middle(font, y, m.snoozed_h))
    if card.time then text(meta, style.dialog_text_dim, card.time, x + w - px(8) - time_w, middle(meta, y, m.snoozed_h)) end
    ui.pop_look(pushed)
  end

  -- Places the cards of a column below each other, with an empty slot for a held card. Returns the height of its content.
  local function place_cards(column, x, w)
    local m, drag, y = metrics(), board.drag, 0
    local target = drag and drag.moved and drag.target
    local slot_here = target and not target.new and target.column == column.id
    column.slot = nil
    local function slot()
      column.slot = y
      y = y + drag.h + m.card_gap
      slot_here = false
    end
    for _, card in ipairs(column.cards) do
      if not (drag and drag.moved and drag.id == card.id) then
        if slot_here and target.before == card.id then slot() end
        local h = layout_card(card, w).h
        local place = board.places[card.id]
        if not place then
          place = {x = x, y = y}
          board.places[card.id] = place
        end
        place.w, place.h, place.seen = w, h, board.frame
        ui.approach(place, "x", x, MOVE_RATE)
        ui.approach(place, "y", y, MOVE_RATE)
        y = y + h + m.card_gap
      end
    end
    if slot_here then slot() end
    if #column.snoozed > 0 then y = y + px(28) + #column.snoozed * m.snoozed_h end
    return y
  end

  local function group_color(group) return group and style.tab_group_colors[group.color] or style.dialog_text_muted end

  local function draw_column_head(column, x, y, w)
    local m, font, meta, group = metrics(), ui.font(), ui.role_font("meta"), column.group
    local h, color, right = px(26), group_color(group), x + w - m.column_pad
    local top = y + math.floor((m.column_head - h) / 2)
    right = right - button("add:" .. tostring(column.id), ui.icons.add, nil, right, top, h, function() board.new_pi(column.id) end, {right = true})
    local wake = group and group.wake
    if wake then
      local label = wakeup.text(wake)
      if font:get_width(group.name) + meta:get_width(label) > w - px(120) then label = wakeup.time_text(wake.minute) end
      right = right - meta:get_width(label) - px(6)
      text(meta, style.dialog_text_muted, label, right, middle(meta, top, h))
      common.draw_text(ui.small_icon_font(), style.dialog_text_muted, ICONS.clock, "center", right - px(18), top, px(16), h)
      right = right - px(20)
    end
    local count = tostring(#column.cards + #column.snoozed)
    local left, pad = x + m.column_pad + px(2), group and px(9) or 0
    local name = tab.fit(font, group and group.name or #require("core.panes").tab_groups > 0 and "No group" or "Sessions",
      right - left - 2 * pad - meta:get_width(count) - px(14))
    local name_w = font:get_width(name) + 2 * pad
    if group then
      local id = "group:" .. group.id
      local function customize() require("core.tab_group_dialog").open(group.id) end
      local hovered = board.zone(id, left, top, name_w, h, customize, {group = group.id})
      renderer.draw_rounded_rect(left, top, name_w, h, px(6), ui.fade(color, 0.2 + 0.1 * board.fade(id, hovered)))
    end
    text(font, group and color or style.dialog_text_muted, name, left + pad, middle(font, top, h))
    text(meta, style.dialog_text_dim, count, left + name_w + px(8), middle(meta, top, h))
  end

  local function draw_column(column, area)
    local m = metrics()
    local x, y, w, h = column.x, column.y, column.w, column.h
    local group = column.group
    local target = board.drag and board.drag.target
    if target and target.anchor == column.id then
      local edge = target.side == "before" and x - m.gap / 2 or x + w + m.gap / 2
      renderer.draw_rounded_rect(edge - px(2), y, px(4), h, px(2), style.dialog_focus_ring)
    end
    renderer.draw_rounded_rect(x, y, w, h, m.radius, ui.fade(style.background, 0.72))
    renderer.draw_rounded_rect(x, y, w, h, m.radius, ui.fade(group and group_color(group) or style.dialog_text_strong, group and 0.07 or 0.035))
    draw_column_head(column, x, y, w)
    local body_y, body_h = y + m.column_head, h - m.column_head - px(6)
    local scroll = board.scroll_state(column.id)
    scroll.max = math.max(0, column.content_h - body_h)
    scroll.to = common.clamp(scroll.to, 0, scroll.max)
    ui.approach(scroll, "y", scroll.to, SCROLL_RATE)
    column.body_y, column.scroll = body_y, scroll
    clip(math.max(x, area.x), body_y, math.min(x + w, area.x + area.w) - math.max(x, area.x), body_h, function()
      if column.slot then
        renderer.draw_rounded_rect(x + m.column_pad, body_y + column.slot - scroll.y, w - 2 * m.column_pad, board.drag.h, m.card_radius,
          ui.tint(group and group_color(group) or style.dialog_text_strong, 0.1))
      end
      if #column.snoozed > 0 then
        local top = body_y + column.content_h - #column.snoozed * m.snoozed_h - px(28) - scroll.y
        local meta = ui.role_font("meta")
        common.draw_text(ui.small_icon_font(), style.dialog_text_dim, ICONS.clock, "center", x + m.column_pad + px(8), top, px(16), px(28))
        text(meta, style.dialog_text_dim, "Snoozed", x + m.column_pad + px(10) + m.icon, middle(meta, top, px(28)))
        for i, card in ipairs(column.snoozed) do
          draw_snoozed_row(card, x + m.column_pad, top + px(28) + (i - 1) * m.snoozed_h, w - 2 * m.column_pad)
        end
      end
    end)
  end

  -- The cards draw after all columns, so one that moves to another column passes over the space between them.
  local function draw_cards(area)
    for _, column in ipairs(board.columns) do
      clip(area.x, column.body_y, area.w, column.y + column.h - px(6) - column.body_y, function()
        for _, card in ipairs(column.cards) do
          local place = board.places[card.id]
          if place and place.seen == board.frame then
            place.screen_y = column.body_y + place.y - column.scroll.y
            if place.screen_y < column.y + column.h and place.screen_y + place.h > column.body_y then
              draw_card(card, math.floor(place.x - board.scroll.x), math.floor(place.screen_y), place.w)
            end
          end
        end
      end)
    end
    for id, place in pairs(board.places) do
      if place.seen ~= board.frame and not (board.drag and board.drag.id == id) then board.places[id] = nil end
    end
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The work that is not in the main branch

  local function draw_work_item(item, x, y, w, h, now)
    local m, meta, font = metrics(), ui.role_font("meta"), ui.role_font("strong")
    local id = "work:" .. (item.path or "") .. item.name
    local hovered = board.zone(id, x, y, w, h, function() require("core.command").perform("project_board:open_work", item) end,
      {menu = function() return board.work_items(item) end})
    hover_look(id, hovered, x, y, w, h, m.card_radius)
    local left, right, top = x + px(10), x + w - px(10), y + px(8)
    common.draw_text(ui.small_icon_font(), style.dialog_text_muted, item.path and ICONS.worktree or ICONS.branch, "center",
      left, top, px(16), m.title_line)
    left = left + px(24)
    local age = item.time > 0 and tab.age_text(item.time, now)
    if age then
      right = right - meta:get_width(age)
      text(meta, style.dialog_text_muted, age, right, middle(meta, top, m.title_line))
      right = right - px(8)
    end
    -- The sessions that work there. Work without one may be forgotten.
    if item.path then
      for _, card in ipairs(board.sessions_in(item)) do
        if right - left < px(120) then break end
        right = right - m.icon
        local icon_id = "at:" .. item.name .. card.id
        local over = board.zone(icon_id, right, top, m.icon, m.title_line, function() board.select(card); board.open(card) end)
        hover_look(icon_id, over, right - px(2), top - px(2), m.icon, m.title_line + px(4), px(5))
        agent_icons.draw(card.app, right, top, m.title_line, card.model)
        right = right - px(4)
      end
    end
    text(font, style.dialog_text_strong, tab.fit(font, item.name, right - left), left, top)
    top = top + m.title_line + px(1)
    local cx, body = left, m.body
    local function part(value, color)
      value = tab.fit(body, value, x + w - px(10) - cx)
      text(body, color, value, cx, top)
      cx = cx + body:get_width(value) + px(10)
    end
    if item.ahead > 0 then part(item.ahead .. (item.ahead == 1 and " commit" or " commits"), ui.tone_color("success")) end
    if item.changes == nil then part("status failed", ui.tone_color("danger"))
    elseif item.changes > 0 then part(item.changes .. " uncommitted", ui.tone_color("warning")) end
    -- Without commits of its own, the last commit is from the main branch and says nothing about this work.
    if item.ahead > 0 and x + w - cx > px(60) then part(item.subject, style.dialog_text_muted) end
  end

  local function draw_work(rect)
    local m, git, now = metrics(), board.git, os.time()
    board.work_rect = rect
    renderer.draw_rounded_rect(rect.x, rect.y, rect.w, rect.h, m.radius, ui.fade(style.background, 0.72))
    renderer.draw_rounded_rect(rect.x, rect.y, rect.w, rect.h, m.radius, ui.fade(style.dialog_text_strong, 0.035))
    local font, meta = ui.font(), ui.role_font("meta")
    local recent, old = {}, {}
    for _, item in ipairs(git.items) do table.insert(item.old and old or recent, item) end
    text(font, style.dialog_text_muted, "Not merged", rect.x + px(14), middle(font, rect.y, m.column_head))
    text(meta, style.dialog_text_dim, tostring(#git.items), rect.x + px(22) + font:get_width("Not merged"), middle(meta, rect.y, m.column_head))
    local item_h, fold_h = px(17) + m.title_line + m.line, px(32)
    local top, height = rect.y + m.column_head, rect.h - m.column_head - px(6)
    local scroll = board.scroll_state("work")
    scroll.max = math.max(0, #recent * item_h + (#old > 0 and fold_h + (board.show_old and #old * item_h or 0) or 0) - height)
    scroll.to = common.clamp(scroll.to, 0, scroll.max)
    ui.approach(scroll, "y", scroll.to, SCROLL_RATE)
    clip(rect.x, top, rect.w, height, function()
      local x, y, w = rect.x + px(6), top - scroll.y, rect.w - px(12)
      local function draw_list(list)
        for _, item in ipairs(list) do
          if y + item_h > top and y < top + height then draw_work_item(item, x, y, w, item_h, now) end
          y = y + item_h
        end
      end
      draw_list(recent)
      if #old == 0 then return end
      button("old", board.show_old and ui.icons.chevron_down or ICONS.chevron, #old .. (#old == 1 and " older branch" or " older branches"),
        x, y + px(2), fold_h - px(4), function() board.show_old = not board.show_old; core.redraw = true end)
      y = y + fold_h
      if board.show_old then draw_list(old) end
    end)
  end

  ----------------------------------------------------------------------------------------------------------------
  -- The open Conversation, and the header

  local function draw_panel(area)
    local panel, m = board.panel, metrics()
    local amount = ui.approach(panel, "amount", 1, PANEL_RATE)
    local card = board.find(panel.id)
    board.read_open_card(card)
    local w = math.min(area.w, math.max(m.side, math.min(m.panel, math.floor(area.w * 0.5))))
    local x = area.x + area.w - w + math.floor((1 - amount) * px(60))
    local pushed = ui.push_look(x, area.y, w, area.h, 1, amount)
    surface.draw("dialog", x, area.y, w, area.h, m.radius)
    local head = m.column_head
    local h, top, right = px(28), area.y + px(8), x + w - px(10)
    -- The panel takes the clicks of what is behind it.
    board.zone("panel", x, area.y, w, area.h)
    right = right - button("panel:close", ui.icons.close, nil, right, top, h, board.close_panel, {right = true}) - px(4)
    if card then
      right = right - button("panel:open", ui.icons.open_in_new, "Open Pane", right, top, h, function() board.show_pane(card) end, {right = true}) - px(8)
      agent_icons.draw(card.app, x + px(14), area.y, head, card.model)
      local font = ui.role_font("strong")
      text(font, style.dialog_text_strong, tab.fit(font, card.title, right - x - px(18) - m.icon), x + px(16) + m.icon, middle(font, area.y, head))
    end
    local rect = {x = x + px(2), y = area.y + head, w = w - px(4), h = area.h - head - px(4)}
    panel.rect = rect
    local conversation = panel.conversation
    if conversation.size.x == rect.w and conversation.position.x == rect.x and conversation.size.y == rect.h then
      core.push_clip_rect(rect.x, rect.y, rect.w, rect.h)
      conversation:draw()
      core.pop_clip_rect()
    else core.redraw = true end
    ui.pop_look(pushed)
    return w
  end

  local function draw_header(rect)
    local m, project = metrics(), launcher.project_record()
    local x, y, h = rect.x + m.pad, rect.y, m.header_h
    if not project.scratch then
      look.draw_badge(project, x, y + (h - m.badge) / 2, m.badge, m.badge_font, style.background)
      x = x + m.badge + px(12)
    end
    local button_h = px(30)
    local top, right = y + math.floor((h - button_h) / 2), rect.x + rect.w - m.pad + px(8)
    local items = launcher.actions()
    local wide = rect.w > px(1100)
    for i = #items, 1, -1 do
      local item = items[i]
      local icon = item.agent and function(ix, iy, ih)
        local size = px(14)
        agent_icons.draw_mark(item.agent, ix + px(2), iy + (ih - size) / 2, size)
      end or item.icon
      right = right - button("action:" .. item.label, icon, wide and item.label or nil, right, top, button_h, function() launcher.activate(item) end, {right = true})
    end
    local name = ui.fit_text(m.title, look.name(project), math.max(0, right - x - px(20)))
    text(m.title, style.text, name, x, middle(m.title, y, h))
    x = x + m.title:get_width(name) + px(16)
    local font = ui.font()
    -- A click on a count goes to the next session of that kind.
    for _, chip in ipairs(CHIPS) do
      local state, one, many, tone = chip[1], chip[2], chip[3], chip[4]
      local count = 0
      for _, card in ipairs(board.cards) do if card.state == state and not card.snoozed then count = count + 1 end end
      local label = count .. " " .. (count == 1 and one or many)
      local w = font:get_width(label) + px(32)
      if count > 0 and x + w < right then
        local id = "chip:" .. state
        local hovered = board.zone(id, x, top, w, button_h, function() board.select_next(state) end)
        renderer.draw_rounded_rect(x, top, w, button_h, button_h / 2, ui.fade(style.dialog_text_strong, 0.07 + 0.06 * board.fade(id, hovered)))
        renderer.draw_rounded_rect(x + px(12), y + h / 2 - px(3), px(6), px(6), px(3), ui.tone_color(tone))
        text(font, style.dialog_text, label, x + px(23), middle(font, top, button_h))
        x = x + w + px(6)
      end
    end
    local git = board.git
    if git then
      local label = git.main .. (git.ahead > 0 and " \u{2191}" .. git.ahead or "") .. (git.behind > 0 and " \u{2193}" .. git.behind or "")
      if x + font:get_width(label) + px(50) < right then
        button("main", ICONS.branch, label, x + px(4), top, button_h, function() require("core.command").perform("git:open_log") end)
      end
    end
  end

  function board.draw()
    board.frame = (board.frame or 0) + 1
    board.zones.count, board.clip, board.work_rect, board.ghost = 0, nil, nil, nil
    -- Hover, scrolling and text editing redraw much faster than the agent reports change.
    if not board.collected or system.get_time() - board.collected >= 0.25 then board.collect() end
    local m, rect = metrics(), core.root_panel.content_rect
    draw_header(rect)
    local area = {x = rect.x + m.pad, y = rect.y + m.header_h, w = rect.w - 2 * m.pad, h = rect.h - m.header_h - m.pad}
    if area.w <= 0 or area.h <= m.column_head then return end
    -- The unmerged work stays in view at the right. In a narrow area it is the last column. The open Conversation covers it.
    local has_work = board.git and #board.git.items > 0
    local fixed = has_work and area.w >= px(1000)
    local side = fixed and m.side + m.gap or 0
    if board.panel then side = math.max(side, math.min(area.w, math.max(m.side, math.min(m.panel, math.floor(area.w * 0.5)))) + m.gap) end
    board.side = board.side or {w = side}
    ui.approach(board.side, "w", side, PANEL_RATE)
    local view = {x = area.x, y = area.y, w = math.max(0, area.w - math.floor(board.side.w)), h = area.h}
    local count = #board.columns + (has_work and not fixed and 1 or 0)
    local w = common.clamp(math.floor((view.w - count * m.gap - m.ghost) / count), m.column_min, m.column_max)
    local x = 0
    for _, column in ipairs(board.columns) do
      column.left, column.w, column.y, column.h = x, w, area.y, area.h
      column.content_h = place_cards(column, area.x + x + m.column_pad, w - 2 * m.column_pad)
      x = x + w + m.gap
    end
    local scroll = board.scroll
    scroll.max = math.max(0, x + (has_work and not fixed and w + m.gap or 0) + m.ghost - view.w)
    scroll.to = common.clamp(scroll.to, 0, scroll.max)
    if board.reveal then
      for _, column in ipairs(board.columns) do
        local place = board.places[board.reveal]
        local card = board.find(board.reveal)
        if card and card.group == column.id then
          scroll.to = common.clamp(scroll.to, column.left + w - view.w, column.left)
          local own, room = board.scroll_state(column.id), area.h - m.column_head - px(6)
          if card.snoozed then
            for i, row in ipairs(column.snoozed) do
              if row == card then
                local bottom = column.content_h - (#column.snoozed - i) * m.snoozed_h
                own.to = common.clamp(own.to, bottom - room, bottom - m.snoozed_h)
              end
            end
          elseif place then own.to = common.clamp(own.to, place.y + place.h - room, place.y) end
          break
        end
      end
      scroll.to = common.clamp(scroll.to, 0, scroll.max)
      board.reveal = nil
    end
    -- A held card near an edge scrolls the columns.
    if board.drag and board.drag.moved and config.transitions then
      local edge = px(60)
      local step = board.drag.x < view.x + edge and -px(14) or board.drag.x > view.x + view.w - edge and px(14) or 0
      if step ~= 0 then scroll.to = common.clamp(scroll.to + step, 0, scroll.max); core.redraw = true end
    end
    ui.approach(scroll, "x", scroll.to, SCROLL_RATE)
    clip(view.x, view.y, view.w, view.h, function()
      for _, column in ipairs(board.columns) do
        column.x = math.floor(area.x + column.left - scroll.x)
        draw_column(column, view)
      end
      draw_cards(view)
      local left = math.floor(area.x + x - scroll.x)
      if has_work and not fixed then
        draw_work {x = left, y = area.y, w = w, h = area.h}
        left = left + w + m.gap
      end
      local ghost = {x = left, y = area.y, w = m.ghost, h = area.h}
      board.ghost = ghost
      local over = board.drag and board.drag.target and board.drag.target.new
      local hovered = board.zone("new_group", ghost.x, ghost.y, ghost.w, ghost.h, function() require("core.command").perform("project_board:new_group") end)
      local amount = board.fade("new_group", hovered or over)
      ui.draw_rounded_outline(ghost.x, ghost.y, ghost.w, ghost.h, m.radius, ui.metrics().border, ui.fade(style.dialog_text_strong, 0.08 + 0.14 * amount))
      common.draw_text(ui.font(), ui.mix(style.dialog_text_dim, style.dialog_text, amount), "New group", "center", ghost.x, ghost.y, ghost.w, ghost.h)
    end)
    if fixed then draw_work {x = area.x + area.w - m.side, y = area.y, w = m.side, h = area.h} end
    if board.panel then draw_panel(area) end
    local drag = board.drag
    local card = drag and drag.moved and board.find(drag.id)
    if card then draw_card(card, drag.x - drag.dx, drag.y - drag.dy, drag.w, true) end
  end
end
