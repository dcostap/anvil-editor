local test = require "core.test"

-- Seam: the Sidebar View's model input, pointer handlers, emitted actions and renderer output.
local SidebarView = require "core.sidebar_view"

local function row_y(view, kind, nth, predicate)
  local seen = 0
  for index, row in ipairs(view.rows) do
    if row.kind == kind and (not predicate or predicate(row)) then
      seen = seen + 1
      if seen == (nth or 1) then return view:row_y(index) + 2 end
    end
  end
  error("no " .. kind .. " row " .. tostring(nth or 1))
end

-- A left press and its release at the same point.
local function click(view, x, y, height)
  view:on_mouse_pressed("left", x, y, height)
  view:on_mouse_released("left", x, y)
end

local function count(view, kind)
  local n = 0
  for _, row in ipairs(view.rows) do if row.kind == kind then n = n + 1 end end
  return n
end

local function recorder()
  local actions = {}
  return actions, function(...) actions[#actions + 1] = {...} end
end

local function row_index(view, predicate)
  for index, row in ipairs(view.rows) do
    if predicate(row) then return index, row end
  end
  error("no matching row")
end

-- The labels of Context Menu items, with "-" for a separator.
local function menu_labels(items)
  local labels = {}
  for _, item in ipairs(items) do labels[#labels + 1] = item == "-" and "-" or item.label end
  return table.concat(labels, "|")
end

-- Runs the menu item at the label path, such as "Snooze", "2 Hours", as the Context Menu does when it is chosen.
local function choose(items, ...)
  local item
  for _, label in ipairs({...}) do
    item = nil
    for _, candidate in ipairs(items) do
      if candidate ~= "-" and candidate.label == label then item = candidate end
    end
    if not item then error("no menu label " .. label .. " in " .. menu_labels(items)) end
    items = item.items
  end
  local command = require "core.command"
  test.ok(command.is_valid(item.command, table.unpack(item.args)), item.command .. " is not valid")
  command.perform(item.command, table.unpack(item.args))
end

-- Runs `fn` with the renderer's draw calls replaced. `calls` records the ones that a test reads; the others do
-- nothing, because tests draw outside a frame.
local DRAW_CALLS = {"draw_rect", "draw_rounded_rect", "draw_text", "draw_canvas", "draw_poly", "set_clip_rect", "push_transform",
  "pop_transform"}
local function with_renderer(calls, fn)
  local saved = {}
  for _, name in ipairs(DRAW_CALLS) do
    saved[name] = renderer[name]
    renderer[name] = calls[name] or function() end
  end
  local ok, err = pcall(fn)
  for _, name in ipairs(DRAW_CALLS) do renderer[name] = saved[name] end
  if not ok then error(err, 0) end
end

-- Records each text's position, colour and effective opacity at `width` x `height`.
local function drawn_texts(view, width, height)
  local texts, stack, opacity = {}, {}, 1
  local clip_bottom
  with_renderer({
    set_clip_rect = function(_, y, _, h) clip_bottom = y + h end,
    push_transform = function(x, y, scale, alpha)
      stack[#stack + 1] = opacity
      opacity = opacity * (alpha or 1)
    end,
    pop_transform = function() opacity = table.remove(stack) end,
    draw_text = function(font, text, x, y, color)
      texts[#texts + 1] = {text = text, x = x, y = y, color = color, right = x + font:get_width(text),
        opacity = opacity * (color[4] or 255) / 255, clip_bottom = clip_bottom}
    end,
  }, function() view:draw(width or 400, height or 800) end)
  return texts
end

local function joined(texts)
  local parts = {}
  for _, item in ipairs(texts) do parts[#parts + 1] = item.text end
  return table.concat(parts, " | ")
end

local function find_text(texts, text)
  for _, item in ipairs(texts) do if item.text == text then return item end end
end

-- A click on the fold button of the Project whose row is at `y`: the place of its badge.
local function click_fold(view, y)
  local m = view:metrics()
  click(view, m.pad + 6 * SCALE + m.badge / 2, y)
end

-- The names of the rows that carry the selection highlight.
local function highlighted(view)
  local names = {}
  for _, row in ipairs(view.rows) do
    if row.selected then
      names[#names + 1] = row.tab and row.tab.name or row.project.path:match("[^/]+$")
    end
  end
  return table.concat(names, ",")
end

test.describe("Sidebar title tooltips", function()
  local function sidebar(name, width)
    local view = SidebarView(function() end)
    view:set_size(width or 500, 800)
    view:set_model({{row_id=1,path="C:/A",state="ready",terminals={
      {id="detached",title=name,state="running"}},panes={
      {id="pane-1",name=name,terminal={session="shown",state="running"}}}}})
    return view
  end

  test.it("does not repeat a fully visible Terminal title", function()
    local view = sidebar("π - .pi")
    for _, kind in ipairs({"tab", "terminal"}) do
      view:on_mouse_moved(100, row_y(view, kind))
      test.equal(view:get_tooltip(), nil, "A visible title has a redundant tooltip")
    end
  end)

  test.it("keeps the full title available when the Tab hides part of it", function()
    local original = [[C:\Program Files\PowerShell\7\pwsh.exe]]
    local view = sidebar(original)
    view:on_mouse_moved(100, row_y(view, "tab"))
    test.equal(view:get_tooltip(), original)
    local long = "a terminal command with arguments that do not fit in this narrow Sidebar"
    view = sidebar(long, 180)
    view:on_mouse_moved(100, row_y(view, "terminal"))
    test.equal(view:get_tooltip(), long)
    view:set_size(1200, 800)
    test.equal(view:get_tooltip(), nil, "Resizing leaves a redundant tooltip")
  end)

  test.it("places the tooltip near the pointer and keeps it inside the Sidebar", function()
    local view = sidebar([[C:\tools\tool.exe]])
    local boxes = {}
    local function draw_at(x, y)
      view:on_mouse_moved(x, y)
      view.clock = system.get_time() + 10
      boxes = {}
      view:draw_tooltip(view.width, view.view_h)
      return test.not_nil(boxes[2], "The hidden title has no tooltip")
    end
    with_renderer({draw_rounded_rect = function(x, y, w, h) boxes[#boxes + 1] = {x=x,y=y,w=w,h=h} end}, function()
      local y = row_y(view, "tab")
      local box = draw_at(180, y)
      test.ok(box.x >= 180, "The tooltip does not follow the pointer")
      test.ok(box.y > y, "The tooltip covers the pointer")
      test.ok(view:on_mouse_moved(200, y), "Tooltip motion does not request a redraw")
      box = draw_at(view.width - 1, y)
      test.ok(box.x >= 0 and box.x + box.w <= view.width, "The tooltip leaves the Sidebar")
    end)
  end)

  test.it("dismisses a title tooltip when its Context Menu opens", function()
    local view = sidebar([[C:\tools\tool.exe]])
    local y = row_y(view, "tab")
    local function tooltip_text()
      local texts = {}
      view.clock = system.get_time() + 10
      with_renderer({draw_text = function(_, text) texts[#texts + 1] = text end}, function()
        view:draw_tooltip(view.width, view.view_h)
      end)
      return table.concat(texts)
    end
    view:on_mouse_moved(100, y)
    test.not_equal(tooltip_text(), "", "The title tooltip did not appear")
    view:on_mouse_pressed("right", 100, y)
    test.equal(tooltip_text(), "", "The tooltip stayed behind the Context Menu")
    -- A model refresh must not restore the old hover while the menu takes pointer input.
    view:rebuild_rows()
    test.equal(tooltip_text(), "")
    view:on_mouse_moved(100, y)
    test.not_equal(tooltip_text(), "", "A new hover did not restore the tooltip")
  end)
end)

test.describe("Unloaded Terminals in the Sidebar", function()
  local function model()
    return {{row_id=7,id=31,path="C:/P",state="ready",exists=true,window_id=1,terminals={},panes={active=1,visible=1,
      {id="live",group=1,name="Live",terminal={session="live",state="running",app="pi"}},
      {id="gone",group=2,name="Gone",terminal={session="gone",state="deferred",app="pi"},
        agent={state="unloaded",result="idle",app="pi",model="Claude Opus",since=os.time() - 7200}},
      {id="file",group=3,name="note.md"}}},windows={{id=1,selected_project=1}}}
  end

  test.it("keep their agent's line and age, and say that they are asleep", function()
    local agent_icons = require "core.agent_icons"
    local view, draw_icon, texts = SidebarView(function() end), agent_icons.draw, nil
    view:set_model(model(), 1)
    -- Icon images need a window.
    agent_icons.draw = function() end
    local ok, err = pcall(function() texts = drawn_texts(view) end)
    agent_icons.draw = draw_icon
    test.ok(ok, err)
    test.ok(find_text(texts, "Asleep"), "The row does not say that it is unloaded: " .. joined(texts))
    test.ok(find_text(texts, "2h ago"), "The row lost its age: " .. joined(texts))
    test.ok(find_text(texts, "z"), "The icon has no sleep mark: " .. joined(texts))
  end)

  test.it("unload from the menu of a running Terminal and of its Project, without selecting them", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model(model(), 1)
    local function tab_menu(id)
      local _, row = row_index(view, function(row) return row.kind == "tab" and row.tab.id == id end)
      return view:context_menu(row)
    end
    choose(tab_menu("live"), "Unload")
    test.same(actions[1], {"request", "direct", "C:/P", {action="unload_terminals", pane="live"}})
    for _, id in ipairs {"gone", "file"} do
      test.not_ok(menu_labels(tab_menu(id)):find("Unload", 1, true), id .. " offers Unload")
    end
    local _, project_row = row_index(view, function(row) return row.kind == "project" end)
    choose(view:context_menu(project_row), "Unload All Terminals")
    test.same(actions[2], {"request", "direct", "C:/P", {action="unload_terminals"}})
  end)
end)

test.describe("Sidebar list actions", function()
  test.it("copies a Pi Tab's agent address without selecting its Project or Pane", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,id=31,path="C:/Other Project",state="ready",panes={
      {id="pi-pane",name="Pi",terminal={session="pi-terminal",state="running",app="pi"}},
      {id="shell-pane",name="Pi",terminal={session="shell-terminal",state="running"}},
      {id="ended-pane",name="Pi",terminal={session="ended-terminal",state="ended",app="pi"}},
      {id="file-pane",name="note.md"}}}})
    local copied, set = nil, system.set_clipboard
    system.set_clipboard = function(text) copied = text end
    local ok, err = pcall(function()
      view:on_mouse_pressed("right", 100, row_y(view, "tab", 1))
      choose(actions[1][2], "Copy Agent Address")
      test.same(require("core.json").decode(copied),
        {type="anvil-agent-address",project="C:/Other Project",pane="pi-pane",terminal="pi-terminal",
          name=require("core.agent_name").for_terminal("pi-terminal")})
      test.equal(#actions, 1, "Copy selected a Project or Pane")
      for _, id in ipairs({"shell-pane", "ended-pane", "file-pane"}) do
        local _, row = row_index(view, function(row) return row.kind == "tab" and row.tab.id == id end)
        test.not_ok(menu_labels(view:context_menu(row)):find("Copy Agent Address", 1, true))
        test.equal(menu_labels(view:context_menu(row)):find("Copy Terminal Address", 1, true) ~= nil, id == "shell-pane")
      end
      local _, shell = row_index(view, function(row) return row.kind == "tab" and row.tab.id == "shell-pane" end)
      choose(view:context_menu(shell), "Copy Terminal Address")
      test.same(require("core.json").decode(copied), {type="anvil-terminal-address",project="C:/Other Project",
        pane="shell-pane",terminal="shell-terminal",title="Pi"})
      test.equal(#actions, 1, "Copy selected a Project or Pane")
    end)
    system.set_clipboard = set
    if not ok then error(err, 0) end
  end)

  test.it("opens a Project's Context Menu at a right-click, and its items move or unload the Project", function()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false})
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",exists=true,window_id=5,terminals={}},
      {row_id=9,path="C:/B",state="dormant",exists=true,activity=os.time(),terminals={}},
      windows={{id=5,selected_project=31},{id=8,selected_project=0}}}, 8)
    local y = row_y(view, "project", 1)
    view:on_mouse_pressed("right", 20, y, 240)
    view:on_mouse_released("right", 21, y)
    test.equal(#actions, 1)
    local menu = actions[1]
    test.same({menu[1], menu[3], menu[4], menu[5], menu[6]}, {"menu", 20, y, "right", 7})
    -- The menu opens beside the Sidebar, level with its row.
    local place = menu[7]
    test.equal(place.side, "right")
    test.same({place.anchor.x + place.anchor.w, place.anchor.y}, {view.width, y - 2})
    -- Open Windows show their numbers in creation order, not their IDs.
    choose(menu[2], "Move to Window 2")
    choose(menu[2], "Move to New Window")
    choose(menu[2], "Unload")
    test.same({actions[2], actions[3], actions[4]}, {{"move", 7, 8}, {"move", 7, 0}, {"unload", 7}})
    -- The new Pane and the reopened Pane show in their Project.
    choose(menu[2], "New Terminal")
    choose(menu[2], "New Pi")
    choose(menu[2], "New Empty Text Editor")
    choose(menu[2], "New File Tree")
    choose(menu[2], "Reopen Closed Pane")
    test.same({actions[5], actions[6], actions[7], actions[8], actions[9]}, {
      {"request", "select", "C:/A", {action = "perform", command = "terminal:open_at_project_root"}},
      {"request", "select", "C:/A", {action = "perform", command = "terminal:open_pi"}},
      {"request", "select", "C:/A", {action = "perform", command = "editor:open"}},
      {"request", "select", "C:/A", {action = "perform", command = "filetree:open_at_project_root"}},
      {"request", "select", "C:/A", {action = "perform", command = "core:reopen_last_closed_pane"}}})
    -- A Dormant Project opens in a new Window instead, and the right-click neither selects nor starts it.
    local dormant_y = row_y(view, "project", 2)
    view:on_mouse_pressed("right", 230, dormant_y, 240)
    view:on_mouse_released("right", 230, dormant_y)
    test.equal(#actions, 10)
    local dormant_menu = actions[10][2]
    choose(dormant_menu, "Open in New Window")
    choose(dormant_menu, "Copy Path")
    choose(dormant_menu, "New Empty Text Editor")
    choose(dormant_menu, "New File Tree")
    test.same({actions[11], actions[12], actions[13], actions[14]}, {
      {"open_window", 9}, {"copy_path", 9},
      {"request", "select", "C:/B", {action = "perform", command = "editor:open"}},
      {"request", "select", "C:/B", {action = "perform", command = "filetree:open_at_project_root"}}})
  end)

  test.it("marks the row of an open Context Menu, without selecting it, until the menu closes", function()
    local context_menu = require "core.context_menu"
    local view
    local selected = {}
    view = SidebarView(function(action, items, x, y, button, _, place)
      if action ~= "menu" then selected[#selected + 1] = action; return end
      context_menu.open(x, y, items, {button = button, anchor = place.anchor, side = place.side, target = place.target})
    end)
    local other = SidebarView(function() end)
    local model = {{row_id=7,id=31,path="C:/A",state="ready",exists=true,window_id=5,terminals={}},
      {row_id=8,id=32,path="C:/B",state="ready",exists=true,window_id=5,terminals={}},
      windows={{id=5,selected_project=31}}}
    view:set_model(model, 5)
    other:set_model(model, 5)
    local root = require("core").root_panel
    local size = {root.size.x, root.size.y}
    root.size.x, root.size.y = 900, 700
    local ok, err = pcall(function()
      test.is_nil(view:menu_row())
      view:on_mouse_pressed("right", 20, row_y(view, "project", 2))
      test.ok(context_menu.is_open())
      test.equal(test.not_nil(view:menu_row()).project.id, 32)
      test.is_nil(other:menu_row(), "Another Window's Sidebar marks the row")
      -- A model update makes new rows. The mark stays on the same Project.
      view:set_model(model, 5)
      test.equal(test.not_nil(view:menu_row()).project.id, 32)
      test.same(selected, {})
      context_menu.close()
      test.is_nil(view:menu_row())
    end)
    context_menu.close()
    root.size.x, root.size.y = size[1], size[2]
    if not ok then error(err, 0) end
  end)

  test.it("opens the cursor row's Context Menu level with the row from the keyboard", function()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false})
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",exists=true,window_id=5,terminals={}},
      {row_id=9,path="C:/B",state="dormant",exists=true,activity=os.time(),terminals={}},
      windows={{id=5,selected_project=31}}}, 5)
    test.not_ok(view:open_cursor_menu(), "An unfocused Sidebar opened a menu")
    view:on_focus(true)
    view.cursor = row_index(view, function(row) return row.kind == "project" and row.project.row_id == 9 end)
    test.ok(view:open_cursor_menu())
    local menu = test.not_nil(actions[1])
    test.equal(menu[1], "menu")
    test.equal(menu[7].anchor.y, row_y(view, "project", 2) - 2, "The menu is not level with the cursor's row")
    -- An age group has no menu, so the key goes on to the Project.
    view.cursor = row_index(view, function(row) return row.kind == "group" end)
    test.not_ok(view:open_cursor_menu())
    test.equal(#actions, 1)
  end)

  test.it("copies the cursor row's name: a file's path, a Terminal's shown title, or a Project's path", function()
    local view = SidebarView(function() end, {["group:week"]=false})
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={
      {id="detached",title="\u{2819} Thinking",state="running"}},panes={
      {id="pane-1",name="doc.odin*",dir="src\\",path="src\\doc.odin"},
      {id="pane-2",name=[[C:\Program Files\PowerShell\7\pwsh.exe]],terminal={session="shown",state="running"}}}},
      windows={{id=5,selected_project=31}}}, 5)
    local copied
    local set = system.set_clipboard
    system.set_clipboard = function(text) copied = text end
    local function copy(predicate)
      copied = nil
      view.cursor = row_index(view, predicate)
      view:copy_cursor_name()
      return copied
    end
    local ok, err = pcall(function()
      test.equal(copy(function(row) return row.kind == "project" end), nil, "An unfocused Sidebar copied")
      view:on_focus(true)
      test.equal(copy(function(row) return row.kind == "project" end), "C:" .. PATHSEP .. "A")
      test.equal(copy(function(row) return row.kind == "tab" and row.tab.id == "pane-1" end), "src\\doc.odin")
      test.equal(copy(function(row) return row.kind == "tab" and row.tab.id == "pane-2" end), "PowerShell")
      test.equal(copy(function(row) return row.kind == "terminal" end), "Thinking")
    end)
    system.set_clipboard = set
    if not ok then error(err, 0) end
  end)

  test.it("unloads a Project when a middle-click releases on it", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={}},
      {row_id=9,id=32,path="C:/B",state="ready",window_id=5,terminals={}}}, 5)
    local y = row_y(view, "project", 1)
    view:on_mouse_pressed("middle", 20, y, 240)
    test.same(actions, {})
    view:on_mouse_released("middle", 20, y)
    test.same(actions, {{"unload", 7}})
    -- A middle-click that moves to another row does nothing.
    view:on_mouse_pressed("middle", 20, y, 240)
    view:on_mouse_released("middle", 20, row_y(view, "project", 2))
    test.equal(#actions, 1)
  end)

  test.it("keeps the replacement Project collapsed after a middle-click unload", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    local a = {row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={},
      panes={active=1,{id="a",name="A.lua"}}}
    local b = {row_id=9,id=32,path="C:/B",state="ready",window_id=5,terminals={},
      panes={active=1,{id="b",name="B.lua"}}}
    view:set_model({a, b, windows={{id=5,selected_project=31}}}, 5)
    click_fold(view, row_y(view, "project", 2))
    test.equal(highlighted(view), "A.lua")
    test.equal(count(view, "tab"), 1)
    local y = row_y(view, "project", 1)
    view:on_mouse_pressed("middle", 100, y, 240)
    view:on_mouse_released("middle", 100, y)
    -- Replay the shell model after it selects the next loaded Project.
    view:set_model({b, windows={{id=5,selected_project=32}}}, 5)
    test.equal(count(view, "tab"), 0, "Automatic selection showed the replacement Project's Tab")
    test.equal(highlighted(view), "B")
    test.same(actions, {{"collapsed", "project:C:/B", true}, {"unload", 7}})
  end)

  test.it("highlights each Window's Selected Project and names Projects shown in other Windows", function()
    local model = {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=7,terminals={}},
      {row_id=2,id=22,path="C:/B",state="ready",window_id=9,terminals={}},
      windows={{id=7,selected_project=11},{id=9,selected_project=22}},
    }
    local a, b = SidebarView(function() end), SidebarView(function() end)
    a:set_model(model, 7); b:set_model(model, 9)
    test.equal(highlighted(a), "A")
    local labels = joined(drawn_texts(a, 600, 1000))
    test.ok(labels:find("Window 2", 1, true), "A's Sidebar does not name B's Window")
    test.ok(not labels:find("Window 1", 1, true), "A's Sidebar names its own Window")
    test.equal(highlighted(b), "B")
    test.ok(joined(drawn_texts(b, 600, 1000)):find("Window 1", 1, true))
    test.equal(highlighted(a), "A", "Drawing B changed A's selection")
  end)

  test.it("dims another Window's Project and its children, but not Dormant Projects", function()
    local model = {
      {row_id=1,id=11,path="C:/Alpha",state="ready",window_id=7,panes={
        {id="pane-1",group=1,name="notes.lua"}},terminals={
        {id="recent",title="recent shell",state="running"},
        {id="old",title="old shell",state="running",activity=os.time() - 15 * 86400}}},
      {row_id=2,path="C:/Dormant",state="dormant",window_id=0,exists=true,activity=os.time()},
      windows={{id=7,selected_project=11},{id=9,selected_project=0}},
    }
    local a, b = SidebarView(function() end), SidebarView(function() end)
    for _, view in ipairs {a, b} do
      view:toggle("terminals:month:C:/Alpha", true)
      view:toggle("group:week", true)
    end
    a:set_model(model, 7); b:set_model(model, 9)
    local function check(labels)
      local local_texts, remote_texts = drawn_texts(a, 600, 1000), drawn_texts(b, 600, 1000)
      for _, label in ipairs(labels) do
        local normal = test.not_nil(find_text(local_texts, label), label .. " is missing locally")
        local dimmed = test.not_nil(find_text(remote_texts, label), label .. " is missing remotely")
        test.ok(dimmed.opacity > 0 and dimmed.opacity < normal.opacity, label .. " is not dimmed remotely")
      end
      return local_texts, remote_texts
    end
    local local_texts, remote_texts = check {"Alpha"}
    test.equal(find_text(remote_texts, "Dormant").opacity, find_text(local_texts, "Dormant").opacity)
    -- The remote Project stays collapsed. A search lists its children.
    for _, view in ipairs {a, b} do
      view:on_focus(true)
      view:on_text_input("e")
    end
    check {"notes.lua", "recent shell", "old shell"}
    -- Moving the Project changes which Sidebar dims it.
    model[1].window_id = 9
    model.windows = {{id=7,selected_project=0},{id=9,selected_project=11}}
    a:set_model(model, 7); b:set_model(model, 9)
    test.ok(find_text(drawn_texts(a, 600, 1000), "notes.lua").opacity
      < find_text(drawn_texts(b, 600, 1000), "notes.lua").opacity)
  end)

  test.it("opens a Dormant Project clicked anywhere on its row", function()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false})
    view:set_model({{row_id=7,path="C:/B",state="dormant",exists=true,activity=os.time(),terminals={}},
                    {row_id=9,path="C:/A",state="dormant",exists=true,activity=os.time(),terminals={}}})
    click(view, 20, row_y(view, "project", 2), 240)
    view:on_mouse_moved(230, row_y(view, "project", 1), 240)
    click(view, 230, row_y(view, "project", 1), 240)
    test.same(actions, {{"select", 9}, {"select", 7}})
  end)

  test.it("shows a loaded Project's Launcher when its row is clicked and folds it only from its badge", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    local model = {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=5,
        panes={active=1,{id="a",name="A.lua"}}},
      {row_id=2,id=22,path="C:/B",state="ready",window_id=5,
        panes={active=1,{id="b",name="B.lua"}}},
      windows={{id=5,selected_project=11}},
    }
    view:set_model(model, 5)
    local open = {"request", "select", "C:/B", {action="open_project"}}
    -- The edge left of the badge is not on the fold button.
    for _, x in ipairs {2, 60, 230} do
      click(view, x, row_y(view, "project", 2))
      test.equal(count(view, "tab"), 2, "A click on the row folds the Project")
    end
    test.same(actions, {open, open, open})
    click_fold(view, row_y(view, "project", 2))
    test.equal(count(view, "tab"), 1, "The fold button does not fold the Project")
    click(view, 60, row_y(view, "project", 2))
    -- The Project row keeps the selection while its Launcher shows.
    model[2].panes.active, model.windows[1].selected_project = nil, 22
    view:set_model(model, 5)
    test.equal(highlighted(view), "B")
    test.equal(count(view, "tab"), 1, "Selecting the Project opened its fold")
    click_fold(view, row_y(view, "project", 2))
    test.equal(count(view, "tab"), 2, "The fold button does not expand the Project")
    test.same(actions, {open, open, open, {"collapsed", "project:C:/B", true}, open,
      {"collapsed", "project:C:/B", false}})
    view:on_mouse_pressed("left", 20, row_y(view, "tab", 2))
    test.same(actions[#actions], {"request", "select", "C:/B", {action="focus", pane="b"}})
  end)

  test.it("selects an empty loaded Project and requests its initial Pane when clicked", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,path="C:/A",state="ready",panes={},terminals={}}})
    click(view, 60, row_y(view, "project"))
    test.same(actions, {{"request", "select", "C:/A", {action="open_project"}}})
  end)

  test.it("toggles the Selected Project's children when its chevron is clicked", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    local model = {{row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={},
      panes={active=1,{id="pane",name="A.lua"}}}, windows={{id=5,selected_project=31}}}
    view:set_model(model, 5)
    test.equal(count(view, "tab"), 1)
    click_fold(view, row_y(view, "project"))
    test.equal(count(view, "tab"), 0, "The chevron does not collapse the Selected Project's children")
    view:set_model(model, 5)
    test.equal(count(view, "tab"), 0, "A model refresh expands the collapsed Project")
    click_fold(view, row_y(view, "project"))
    test.equal(count(view, "tab"), 1, "The chevron does not expand the collapsed Project's children")
    test.same(actions, {{"collapsed", "project:C:/A", true}, {"collapsed", "project:C:/A", false}})
  end)

  test.it("selects another Window's Selected Project when its row is clicked", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={},
      panes={active=1,{id="pane",name="A.lua"}}},
      windows={{id=5,selected_project=31},{id=8,selected_project=0}}}, 8)
    click(view, 60, row_y(view, "project"))
    test.same(actions, {{"select", 7}})
  end)

  test.it("asks to focus a clicked Terminal Session without giving it Project actions", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,path="C:/B",state="closing",close_choice=true,deferred_dialog=true,
      terminals={{id="session",title="shell",cwd="C:/B",busy=1,state="running",attached=false}}}})
    test.equal(count(view, "project"), 1)
    test.equal(count(view, "terminal"), 1)
    view:on_mouse_pressed("left", 230, row_y(view, "terminal"), 240)
    test.same(actions, {{"select_terminal", 7, "session"}})
    -- Right-click has no Terminal Session action yet.
    view:on_mouse_pressed("right", 20, row_y(view, "terminal"), 240)
    test.equal(#actions, 1)
    test.ok(view:on_mouse_moved(20, row_y(view, "terminal"), 240), "A Terminal Session row is not a hover target")
    test.equal(view.hover.terminal.id, "session")
  end)

  test.it("highlights the active Tab of the Window's Selected Project instead of the Project", function()
    local function model(active)
      return {
        {row_id=1,id=11,path="C:/A",state="ready",window_id=7,terminals={},panes={active=active,visible=1,
          {id="pane-1",group=1,name="first.lua"},{id="pane-2",group=1,name="second.lua"}}},
        windows={{id=7,selected_project=11},{id=9,selected_project=0}},
      }
    end
    local view = SidebarView(function() end)
    view:set_model(model(2), 7)
    test.equal(highlighted(view), "second.lua")
    -- No active Tab: the Project row shows the selection.
    view:set_model(model(nil), 7)
    test.equal(highlighted(view), "A")
    -- Another Window's Sidebar highlights neither.
    local other = SidebarView(function() end)
    other:set_model(model(2), 9)
    test.equal(highlighted(other), "")
  end)

  -- The shell keeps the Window's old selection until a chosen Pane renders. The Sidebar shows the user's choice.
  local function two_projects(selected, b_active, b_panes)
    return {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=7,terminals={},panes={active=1,visible=1,
        {id="pane-1",group=1,name="a.lua"}}},
      {row_id=2,id=12,path="C:/B",state="ready",window_id=7,activity=os.time(),panes=b_panes or {active=b_active,
        visible=1,{id="pane-2",group=1,name="b1.lua"},{id="pane-3",group=1,name="b2.lua"}},
        terminals={{id="server",title="server",cwd="C:/B",state="running",busy=1,activity=os.time()}}},
      windows={{id=7,selected_project=selected}},
    }
  end

  test.it("keeps the highlight on a chosen Tab while its Project opens it", function()
    local view = SidebarView(function() end)
    view:set_model(two_projects(11, 1), 7)
    test.equal(highlighted(view), "a.lua")
    view:on_mouse_pressed("left", 20, row_y(view, "tab", 3), 240)
    view:on_mouse_released("left", 20, row_y(view, "tab", 3))
    -- The shell reports other changes while it holds the old selection.
    view:set_model(two_projects(11, 1), 7)
    test.equal(highlighted(view), "b2.lua")
    view:set_model(two_projects(12, 2), 7)
    test.equal(highlighted(view), "b2.lua")
    -- After that, the model's selection shows again.
    view:set_model(two_projects(12, 1), 7)
    test.equal(highlighted(view), "b1.lua")
  end)

  test.it("keeps the highlight on a chosen Terminal Session until its Tab is active", function()
    local view = SidebarView(function() end)
    view:set_model(two_projects(11, 1), 7)
    view:on_mouse_pressed("left", 20, row_y(view, "terminal"), 240)
    -- The Project is selected before its Pane for the Terminal Session opens.
    view:set_model(two_projects(12, 1), 7)
    test.equal(highlighted(view), "server")
    view:set_model(two_projects(12, nil, {active=3,visible=1,{id="pane-2",group=1,name="b1.lua"},
      {id="pane-3",group=1,name="b2.lua"},{id="pane-4",group=1,name="server",
      terminal={session="server",state="running",busy=true}}}), 7)
    test.equal(highlighted(view), "server")
    test.equal(count(view, "terminal"), 0)
  end)

  test.it("shows the model's selection when a chosen Tab closes before it opens", function()
    local view = SidebarView(function() end)
    view:set_model(two_projects(11, 1), 7)
    view:on_mouse_pressed("left", 20, row_y(view, "tab", 3), 240)
    view:set_model(two_projects(12, nil, {active=1,visible=1,{id="pane-2",group=1,name="b1.lua"}}), 7)
    test.equal(highlighted(view), "b1.lua")
  end)

  test.it("lists a loaded Project's Tabs in Pane order and acts on a clicked Tab", function()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
      {id="pane-4",group=1,name="init.lua"},{id="pane-9",group=2,name="notes.md"}}}}, 5)
    local names = {}
    for _, row in ipairs(view.rows) do
      if row.kind == "tab" then names[#names + 1] = row.tab.name end
    end
    test.same(names, {"init.lua", "notes.md"})
    view:on_mouse_pressed("left", 20, row_y(view, "tab", 2), 240)
    test.same(actions, {{"request", "select", "C:/A", {action = "focus", pane = "pane-9"}}})
    -- A middle-click closes the Tab at its release over the same Tab.
    local y = row_y(view, "tab", 1)
    view:on_mouse_pressed("middle", 20, y, 240)
    test.equal(#actions, 1)
    view:on_mouse_released("middle", 20, y)
    test.same(actions[2], {"request", "select", "C:/A", {action = "close", pane = "pane-4"}})
    view:on_mouse_pressed("middle", 20, y, 240)
    view:on_mouse_released("middle", 20, row_y(view, "tab", 2))
    test.equal(#actions, 2)
  end)

  test.it("shows a Terminal Session that a Tab shows only as that Tab", function()
    local view = SidebarView(function() end)
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,activity=os.time(),terminals={
      {id="shown",title="pwsh",cwd="C:/A",state="running",busy=0,activity=os.time()},
      {id="detached",title="server",cwd="C:/A",state="running",busy=1,activity=os.time()}},
      panes={active=1,visible=1,{id="pane-1",group=1,name="pwsh",
        terminal={session="shown",state="running",busy=false,activity=os.time()}}}}}, 5)
    test.equal(count(view, "tab"), 1)
    test.equal(count(view, "terminal"), 1)
    for _, row in ipairs(view.rows) do
      if row.kind == "terminal" then test.equal(row.terminal.id, "detached") end
    end
  end)

  test.it("hides a Terminal Session in a Pane's history unless it needs the user", function()
    local view = SidebarView(function() end)
    view:set_model({{row_id=7,id=31,path="C:/A",state="ready",window_id=5,activity=os.time(),terminals={
      {id="idle",title="ls",cwd="C:/A",state="running",busy=0,activity=os.time()},
      {id="asks",title="pi",cwd="C:/A",state="running",busy=1,activity=os.time(),
        agent_state="blocked",agent_since=os.time() - 60},
      {id="detached",title="server",cwd="C:/A",state="running",busy=1,activity=os.time()}},
      panes={active=1,visible=1,held={"idle","asks"},{id="pane-1",group=1,name="init.lua"}}}}, 5)
    local ids = {}
    for _, row in ipairs(view.rows) do
      if row.kind == "terminal" then ids[#ids + 1] = row.terminal.id end
    end
    test.same(ids, {"asks", "detached"})
  end)

  test.it("tracks the hovered row and clears it when the pointer leaves", function()
    local view = SidebarView(function() end)
    view:set_model({{row_id=7,path="C:/B",state="ready",terminals={}}})
    test.ok(view:on_mouse_moved(20, row_y(view, "project"), 240), "Hover change did not request a redraw")
    test.equal(view.hover.project.row_id, 7)
    test.ok(not view:on_mouse_moved(21, row_y(view, "project"), 240), "Same-row motion requested a redraw")
    test.ok(view:on_mouse_left())
    test.is_nil(view.hover)
  end)
end)

local DAY = 24 * 60 * 60

local function paths(view, area)
  local list = {}
  for _, row in ipairs(view.rows) do
    if row.kind == "project" and row.area == area then list[#list + 1] = row.project.path end
  end
  return list
end

local function titles(view)
  local list = {}
  for _, row in ipairs(view.rows) do
    if row.kind == "terminal" then list[#list + 1] = row.terminal.title end
  end
  return list
end

test.describe("Sidebar Window folding", function()
  test.it("keeps another Window's Project collapsed until it comes back", function()
    local function model(owner)
      return {
        {row_id=1,id=11,path="C:/A",state="ready",window_id=owner,
          panes={active=1,{id="a",name="a.lua"},{id="t",name="pwsh",terminal={session="t",state="running",bell=1}}}},
        {row_id=2,id=22,path="C:/B",state="ready",window_id=7,
          panes={active=1,{id="b",name="b.lua"}}},
        windows={{id=7,selected_project=owner == 7 and 11 or 22},
          {id=9,selected_project=owner == 9 and 11 or 0}},
      }
    end
    local function tabs(view)
      local names = {}
      for _, row in ipairs(view.rows) do
        if row.kind == "tab" and row.project.id == 11 then names[#names + 1] = row.tab.name end
      end
      return table.concat(names, ",")
    end
    local actions, action = recorder()
    -- This Window saved A expanded. Another Window's ownership overrides it.
    local saved = {["project:C:/A"]=false}
    local a = SidebarView(action, saved)
    a:set_model(model(9), 7)
    test.equal(tabs(a), "pwsh", "Only the Terminal that needs the user shows")

    -- Neither the keyboard nor a click expands it.
    a:on_focus(true)
    a.cursor = row_index(a, function(row) return row.kind == "project" and row.project.id == 11 end)
    a:on_key_pressed("right")
    local y = a:row_y(a.cursor) + 2
    a:on_mouse_pressed("left", a.width - 16, y)
    a:on_mouse_released("left", a.width - 16, y)
    test.equal(tabs(a), "pwsh")
    for _, item in ipairs(actions) do test.not_equal(item[1], "collapsed", "A fold was saved") end

    -- A search still lists its Tabs.
    a:on_text_input("a.lua")
    test.equal(tabs(a), "a.lua")
    a:on_focus(false)

    -- Back in this Window, the saved fold applies again.
    a:set_model(model(7), 7)
    test.equal(tabs(a), "a.lua,pwsh")
    test.equal(saved["project:C:/A"], false)
  end)

  test.it("keeps Project age groups and Terminal age groups separate between Windows", function()
    local model = {
      {row_id=1,id=1,path="C:/A",state="ready",window_id=7,terminals={
        {id="old",title="old shell",state="running",activity=os.time() - 15 * 86400}}},
      {row_id=2,path="C:/Old",state="dormant",activity=os.time() - 60 * 86400},
    }
    local saved_a, saved_b = {["project:C:/A"]=false, ["group:older"]=false},
      {["project:C:/A"]=false, ["group:older"]=false}
    local a, b = SidebarView(function() end, saved_a), SidebarView(function() end, saved_b)
    a:set_model(model, 7); b:set_model(model, 9)
    a:toggle("terminals:month:C:/A", true)
    b:toggle("group:older", false)
    for _ = 1, 2 do
      test.equal(count(a, "terminal"), 1)
      test.equal(count(b, "terminal"), 0)
      test.equal(count(a, "project"), 2)
      test.equal(count(b, "project"), 1)
      a = SidebarView(function() end, saved_a)
      b = SidebarView(function() end, saved_b)
      a:set_model(model, 7); b:set_model(model, 9)
    end
  end)

  test.it("keeps each Window's manual folds on restore and selection changes", function()
    local model = {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=7,panes={{id="a",name="a.lua"}}},
      {row_id=2,id=22,path="C:/B",state="ready",window_id=9,panes={{id="b",name="b.lua"}}},
      {row_id=3,id=33,path="C:/C",state="ready",window_id=7,panes={{id="c",name="c.lua"}}},
      windows={{id=7,selected_project=11},{id=9,selected_project=22}},
    }
    local saved_a, saved_b = {}, {}
    local a, b = SidebarView(function() end, saved_a), SidebarView(function() end, saved_b)
    local function tabs(view)
      local names = {}
      for _, row in ipairs(view.rows) do if row.kind == "tab" then names[#names + 1] = row.tab.name end end
      return table.concat(names, ",")
    end
    a:set_model(model, 7); b:set_model(model, 9)
    test.equal(tabs(a), "a.lua,c.lua")
    test.equal(tabs(b), "b.lua")
    -- Collapse A in A's Window and B in B's Window.
    b:toggle("project:C:/B", false)
    a:toggle("project:C:/A", false)
    test.equal(tabs(a), "c.lua")
    test.equal(tabs(b), "")
    a:set_model(model, 7); b:set_model(model, 9)
    test.equal(tabs(a), "c.lua")
    test.equal(tabs(b), "")
    -- A fresh frontend restores the manual folds, including the Selected Project's fold.
    a = SidebarView(function() end, saved_a)
    b = SidebarView(function() end, saved_b)
    a:set_model(model, 7); b:set_model(model, 9)
    test.equal(tabs(a), "c.lua")
    test.equal(tabs(b), "")
    model.windows[1].selected_project = 33
    a:set_model(model, 7)
    test.equal(tabs(a), "c.lua", "Changing selection folded another Project")
    model.windows[1].selected_project = 11
    a:set_model(model, 7)
    test.equal(tabs(a), "c.lua", "Selecting the folded Project again expanded it")
  end)
end)

test.describe("Sidebar age groups", function()
  local now = os.time()
  local function project(id, path, age, state, terminals)
    return {row_id=id,id=id,path=path,state=state or "dormant",exists=true,
      activity=age and now - age or 0,terminals=terminals or {}}
  end

  test.it("keeps loaded Projects on top and groups unloaded Projects by age at the bottom", function()
    local view = SidebarView(function() end, {["group:week"]=false, ["group:month"]=false, ["group:older"]=false})
    view:set_size(240, 800)
    view:set_model({project(1, "C:/Week", DAY), project(2, "C:/Month", 10 * DAY), project(3, "C:/Old", 60 * DAY),
      project(4, "C:/Loaded", 90 * DAY, "ready"), project(5, "C:/Unknown")})
    test.same(paths(view, "main"), {"C:/Loaded"})
    -- Saved choices keep these groups open.
    test.same(paths(view, "bottom"), {"C:/Week", "C:/Month", "C:/Old", "C:/Unknown"})
    local index = row_index(view, function(row) return row.kind == "group" and row.bucket == "older" end)
    view:on_mouse_pressed("left", 20, view:row_y(index) + 2, 240)
    test.same(paths(view, "bottom"), {"C:/Week", "C:/Month"})
  end)

  test.it("lists the Scratch Project first by its name, even when it is unloaded", function()
    local actions, action = recorder()
    local scratch = project(9, "C:/User/scratch", 60 * DAY)
    scratch.scratch = true
    local view = SidebarView(action, {["group:week"]=false})
    view:set_size(240, 800)
    view:set_model({project(4, "C:/Loaded", DAY, "ready"), project(1, "C:/Week", DAY), scratch})
    test.same(paths(view, "main"), {"C:/User/scratch", "C:/Loaded"})
    test.same(paths(view, "bottom"), {"C:/Week"})
    local named
    for _, item in ipairs(drawn_texts(view, 240, 800)) do named = named or item.text:lower() == "scratch" end
    test.ok(named, "The Scratch Project does not show its name")
    -- Its folder holds no work, and it follows the user, so it has no folder or Window actions.
    local _, row = row_index(view, function(row) return row.project == scratch end)
    test.equal(menu_labels(view:context_menu(row)), "New Terminal|New Pi|New Empty Text Editor")
    scratch.state, scratch.window_id = "ready", 7
    view:set_model({scratch}, 7)
    _, row = row_index(view, function(row) return row.project == scratch end)
    test.equal(menu_labels(view:context_menu(row)), "New Terminal|New Pi|New Empty Text Editor|New Group…|Reopen Closed Pane")
    view:on_focus(true)
    view.cursor = row_index(view, function(row) return row.project == scratch end)
    view:on_key_pressed("left")
    view:on_key_pressed("left")
    for _, recorded in ipairs(actions) do test.not_equal(recorded[1], "unload", "Left unloaded the Scratch Project") end
    view:set_model({project(4, "C:/Loaded", DAY, "ready"), project(1, "C:/Week", DAY), scratch}, 7)
    view:on_text_input("scr")
    test.same(paths(view, "main"), {"C:/User/scratch"})
  end)

  test.it("places other Windows' Projects above the age groups and returns moved Projects to the main list", function()
    local actions, action = recorder()
    local scratch = project(1, "C:/User/scratch", DAY, "ready")
    scratch.scratch, scratch.window_id = true, 9
    local remote = project(2, "C:/Remote", DAY, "ready")
    remote.window_id = 9
    local local_project = project(3, "C:/Local", DAY, "ready")
    local_project.window_id = 7
    local model = {scratch, remote, local_project, project(4, "C:/Week", DAY)}
    local view = SidebarView(action, {["group:week"]=false})
    view:set_size(400, 1000)
    view:set_model(model, 7)
    -- The Scratch Project follows the user, so it stays first in every Window.
    test.same(paths(view, "main"), {"C:/User/scratch", "C:/Local"})
    test.same(paths(view, "bottom"), {"C:/Remote", "C:/Week"})
    local remote_index = row_index(view, function(row) return row.project == remote end)
    local group_index = row_index(view, function(row) return row.kind == "group" end)
    test.ok(view:row_y(remote_index) + view.rows[remote_index].h <= view:row_y(group_index))
    click(view, 20, view:row_y(remote_index) + 2, 400)
    test.same(actions[#actions], {"select", 2})
    remote.window_id = 7
    view:set_model(model, 7)
    test.same(paths(view, "main"), {"C:/User/scratch", "C:/Remote", "C:/Local"})
    test.same(paths(view, "bottom"), {"C:/Week"})
  end)

  test.it("aligns the groups to the bottom, below a gap after the main list", function()
    local view = SidebarView(function() end)
    view:set_size(240, 800)
    view:set_model({project(1, "C:/Loaded", DAY, "ready"), project(2, "C:/Month", 10 * DAY)})
    local main_index = row_index(view, function(row) return row.area == "main" end)
    local last_main = view:row_y(main_index) + view.rows[main_index].h
    local first_bottom, last_bottom = math.huge, 0
    for index, row in ipairs(view.rows) do
      if row.area == "bottom" then
        first_bottom = math.min(first_bottom, view:row_y(index))
        last_bottom = math.max(last_bottom, view:row_y(index) + row.h)
      end
    end
    test.ok(first_bottom - last_main > 800 - last_bottom, "The groups are not aligned to the bottom")
  end)

  test.it("gives the groups at most part of the height and scrolls them on their own", function()
    local view = SidebarView(function() end, {["group:month"]=false})
    view:set_size(240, 600)
    local model = {project(100, "C:/Loaded", DAY, "ready")}
    for i = 1, 40 do model[#model + 1] = project(i, "C:/Month" .. i, 10 * DAY) end
    view:set_model(model)
    local main_index = row_index(view, function(row) return row.area == "main" end)
    local main_y = view:row_y(main_index)
    local month_index = row_index(view, function(row) return row.kind == "project" and row.project.path == "C:/Month1" end)
    local month_y = view:row_y(month_index)
    view:on_mouse_wheel(-3, 600, 590)
    test.ok(view:row_y(month_index) < month_y, "The groups did not scroll")
    test.equal(view:row_y(main_index), main_y, "Scrolling the groups moved the main list")
  end)

  test.it("limits the groups to a few rows in a tall Sidebar and scrolls the rest", function()
    local view = SidebarView(function() end, {["group:older"]=false})
    view:set_size(240, 3000)
    local model = {}
    for i = 1, 60 do model[#model + 1] = project(i, "C:/Old" .. i, 60 * DAY) end
    view:set_model(model)
    local top, height = view:bottom_area()
    local last = row_index(view, function(row) return row.kind == "project" and row.project.path == "C:/Old60" end)
    test.ok(view:row_y(last) >= top + height, "The last older Project fits without scrolling")
    view:on_mouse_wheel(-1000, 3000, 2990)
    test.ok(view:row_y(last) + view.rows[last].h <= 3000, "Scrolling did not reach the last older Project")
  end)

  test.it("scrolls the groups by dragging their scrollbar without selecting a Project", function()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:older"]=false})
    view:set_size(240, 600)
    local model = {}
    for i = 1, 40 do model[#model + 1] = project(i, "C:/Old" .. i, 60 * DAY) end
    view:set_model(model)
    local top = view:bottom_area()
    local first = row_index(view, function(row) return row.kind == "project" and row.project.path == "C:/Old1" end)
    local first_y = view:row_y(first)
    view:on_mouse_pressed("left", 237, top + 2, 240)
    view:on_mouse_moved(237, top + 60)
    view:on_mouse_released("left", 237, top + 60)
    test.ok(view:row_y(first) < first_y, "Dragging the scrollbar did not scroll the groups")
    test.same(actions, {})
    -- The drag ended at the release.
    local dragged_y = view:row_y(first)
    view:on_mouse_moved(237, top + 120)
    test.equal(view:row_y(first), dragged_y)
  end)

  test.it("moves an older Project to the main list when it loads", function()
    local view = SidebarView(function() end)
    view:set_size(240, 800)
    view:set_model({project(1, "C:/Old", 10 * DAY)})
    test.same(paths(view, "main"), {})
    view:set_model({project(1, "C:/Old", 10 * DAY, "starting")})
    test.same(paths(view, "main"), {"C:/Old"})
  end)

  test.it("folds a Project's older Terminal Sessions into collapsed groups", function()
    local view = SidebarView(function() end)
    view:set_size(240, 800)
    local function terminal(title, age, asks)
      return {id=title,title=title,cwd="C:/P",state="running",busy=0,activity=now - age,
        agent_state=asks and "blocked" or nil,agent_since=asks and now - age or nil}
    end
    view:set_model({project(1, "C:/P", 60, "ready", {terminal("recent", 20 * 60), terminal("days", 3 * DAY),
      terminal("week", 10 * DAY), terminal("month", 40 * DAY), terminal("asks", 40 * DAY, true)})})
    -- A Terminal Session that needs the user stays visible however old it is.
    test.same(titles(view), {"recent", "days", "asks"})
    local index = row_index(view, function(row) return row.kind == "terminal_group" and row.bucket == "older" end)
    view:on_mouse_pressed("left", 20, view:row_y(index) + 2, 240)
    test.same(titles(view), {"recent", "days", "asks", "month"})
  end)

  test.it("shows an unloaded Project's running Terminal Sessions as a hint on its row", function()
    local view = SidebarView(function() end, {["group:week"]=false})
    view:set_size(400, 800)
    local function terminal(id, state, busy)
      return {id=id,title=id,cwd="C:/P",state=state,busy=busy,activity=now}
    end
    view:set_model({project(1, "C:/P", DAY, "dormant", {terminal("a", "running", 1), terminal("b", "running", 0),
      terminal("c", "exited", 0)})})
    test.equal(count(view, "terminal"), 0, "An unloaded Project lists its Terminal Sessions")
    local text = joined(drawn_texts(view, 400, 800))
    test.ok(text:find("2 terminals, 1 busy", 1, true), "The hint is missing: " .. text)
  end)

  test.it("restores collapsed groups and reports changes for the next Sidebar", function()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:older"] = true})
    view:set_size(240, 800)
    view:set_model({project(1, "C:/Old", 60 * DAY)})
    test.same(paths(view, "bottom"), {})
    local index = row_index(view, function(row) return row.kind == "group" and row.bucket == "older" end)
    view:on_mouse_pressed("left", 20, view:row_y(index) + 2, 240)
    test.same(paths(view, "bottom"), {"C:/Old"})
    test.same(actions, {{"collapsed", "group:older", false}})
  end)

  test.it("shows each Terminal Session's live title", function()
    local view = SidebarView(function() end)
    view:set_size(240, 800)
    view:set_model({project(1, "C:/P", 60, "ready",
      {{id="a",title="[40 s] \u{03C0} - GLP4",cwd="C:/P",state="running",busy=1,activity=now},
       {id="b",title="",cwd="C:/P",state="running",busy=0,activity=now}})})
    local text = joined(drawn_texts(view, 240, 800))
    test.ok(text:find("[40 s] \u{03C0} - GLP4", 1, true), "The live title is missing")
    test.ok(text:find("Terminal", 1, true), "An untitled Terminal Session has no label")
  end)

  test.it("shortens a long Project name with an ellipsis inside a narrow Sidebar", function()
    local view = SidebarView(function() end)
    view:set_model({project(1, "C:/Israel Mallo Mart\u{00ED}nez - ManualSistemas", 60, "ready", {})})
    local label
    for _, item in ipairs(drawn_texts(view, 170, 800)) do if item.text:find("^Israel") then label = item end end
    test.not_nil(label, "The Project name is missing")
    test.ok(label.text:find("\u{2026}$"), "The long name is not shortened: " .. label.text)
    test.ok(label.right <= 170, "The shortened name runs past the Sidebar's edge")
  end)
end)

test.describe("Sidebar Terminal spinners", function()
  local now = os.time()

  local function view_with(title)
    local view = SidebarView(function() end)
    view:set_model({{row_id=1,id=1,path="C:/P",state="ready",exists=true,activity=now,terminals={
      {id="t",title=title,cwd="C:/P",state="running",busy=1,activity=now}}}})
    return view
  end

  -- The Terminal title the view draws at the clock time `time`.
  local function title_at(view, time)
    local old_time = system.get_time
    system.get_time = function() return time end
    local ok, texts = pcall(drawn_texts, view, 400, 800)
    system.get_time = old_time
    if not ok then error(texts, 0) end
    local title
    for _, item in ipairs(texts) do if item.text:find("GLP4") then title = item.text end end
    return test.not_nil(title, "The Terminal title is missing")
  end

  test.it("turns a working Terminal's braille spinner between title reports", function()
    local view = view_with("\u{280B} [17 s] \u{03C0} - GLP4")
    local first = title_at(view, 100)
    local delay = test.not_nil(view:animation_delay(100), "The Sidebar does not ask for the spinner's next frame")
    local second = title_at(view, 100 + delay)
    test.ok(first ~= second, "The spinner did not turn: " .. first)
    test.equal(first:sub(4), " [17 s] \u{03C0} - GLP4")
    test.equal(second:sub(4), " [17 s] \u{03C0} - GLP4")
  end)

  test.it("turns the spinner at most four times each second while another app is in front", function()
    local view = view_with("\u{280B} [17 s] \u{03C0} - GLP4")
    title_at(view, 100)
    local front = test.not_nil(view:animation_delay(100))
    local background = test.not_nil(view:animation_delay(100, true), "The spinner stops in the background")
    test.ok(background >= 0.25, "The background spinner turns too often: " .. background)
    test.ok(front < background, "The spinner is slow while Anvil is in front")
  end)

  test.it("leaves a Terminal title without a spinner still", function()
    local view = view_with("\u{03C0} - GLP4")
    test.equal(title_at(view, 100), "\u{03C0} - GLP4")
    test.equal(view:animation_delay(100), nil)
  end)
end)

test.describe("Sidebar agent status", function()
  local style = require "core.style"
  local now = os.time()

  local drawn, find = drawn_texts, find_text

  -- A loaded Project whose second Pane shows the Terminal Session "a". The first Pane is active.
  local function model(agent, active)
    local session = {id="a",title="\u{03C0} - GLP4",cwd="C:/P",state="running",busy=1,activity=now}
    for key, value in pairs(agent) do session[key] = value end
    return {{row_id=1,id=1,path="C:/P",state="ready",window_id=1,exists=true,activity=now,terminals={session},
      panes={active=active or 1,visible=1,
        {id="pane-1",group=1,name="init.lua"},
        {id="pane-2",group=2,name="\u{03C0} - GLP4",terminal={session="a",state="running",busy=true}}}},
      windows={{id=1,selected_project=1}}}
  end

  test.it("shows an Agent Name only after messaging", function()
    local view = SidebarView(function() end)
    local name = "@" .. require("core.agent_name").for_terminal("a")
    local data = model({agent_state="idle",agent_app="pi",agent_since=now})
    view:set_model(data, 1)
    test.is_nil(find(drawn(view), name))
    data = model({agent_state="working",agent_app="pi",agent_since=now,agent_messaged=true})
    view:set_model(data, 1)
    local texts = drawn(view, 440, 800)
    test.ok(find(texts, "Working").right <= test.not_nil(find(texts, name)).x)
    -- A waiting Pi has one line, so the name is on it.
    data = model({agent_state="idle",agent_app="pi",agent_since=now-300,agent_messaged=true})
    view:set_model(data, 1)
    texts = drawn(view, 440, 800)
    local tag, title = test.not_nil(find(texts, name)), find(texts, "\u{03C0} - GLP4")
    test.ok(title.right <= tag.x and tag.right <= find(texts, "5m").x)
    for _, item in ipairs(drawn(view, 220, 800)) do test.ok(item.right <= 220, item.text) end
  end)

  test.it("keeps the active working agent at normal opacity", function()
    for _, active in ipairs {1, 2} do
      local view = SidebarView(function() end)
      view:set_model(model({agent_state="working",agent_since=now}, active), 1)
      local texts = drawn(view)
      local agent = test.not_nil(find(texts, "\u{03C0} - GLP4"))
      local normal = test.not_nil(find(texts, "init.lua"))
      if active == 2 then
        test.equal(agent.opacity, normal.opacity, "The active working agent is dimmed")
      else
        test.ok(agent.opacity < normal.opacity, "An inactive working agent is not dimmed")
      end
    end
  end)

  test.it("wraps a long Tab name onto a second line and shortens it there", function()
    local medium = "\u{03C0} - Pending software tasks report for Dario"
    local long = "\u{03C0} - Viabilidad de la eliminaci\u{00F3}n de R imputada en el informe mensual de todas las sucursales"
    local function session(id, title)
      return {id=id,title=title,cwd="C:/P",state="running",busy=0,activity=now,agent_state="working",agent_since=now}
    end
    local view = SidebarView(function() end)
    view:set_size(300, 800)
    view:set_model({{row_id=1,id=1,path="C:/P",state="ready",window_id=1,exists=true,activity=now,terminals={
      session("a", medium), session("b", long), session("c", "short")},
      panes={active=1,visible=1,{id="pane-1",group=1,name="init.lua"}}},
      windows={{id=1,selected_project=1}}}, 1)
    local heights = {}
    for _, row in ipairs(view.rows) do
      if row.kind == "terminal" then heights[row.terminal.id] = row.h end
    end
    test.ok(heights.a > heights.c, "A wrapped name does not make its row taller")
    test.equal(heights.b, heights.a, "A name grows past two lines")
    local texts = drawn(view, 300, 800)
    local function lines_after(prefix)
      for index, item in ipairs(texts) do
        if item.text:sub(1, #prefix) == prefix then return item, texts[index + 1], texts[index + 2] end
      end
      error("no text " .. prefix .. " in " .. joined(texts))
    end
    local first, second, status = lines_after("\u{03C0} - Pending")
    test.equal(first.text .. " " .. second.text, medium)
    test.equal(second.x, first.x, "The second line does not start below the first")
    test.ok(second.y > first.y and status.y > second.y, "The lines do not stack: " .. joined(texts))
    test.equal(status.text, "Working")
    first, second, status = lines_after("\u{03C0} - Viabilidad")
    test.ok(second.text:find("\u{2026}$"), "The second line is not shortened: " .. second.text)
    test.equal(status.text, "Working", "The name draws more than two lines")
    test.ok(first.right <= 300 and second.right <= 300, "The name runs past the Sidebar's edge")
  end)

  test.it("keeps the agent's run timer counting when its current step changes", function()
    local view = SidebarView(function() end)
    local clock = now
    local old_time = os.time
    os.time = function(date) return date and old_time(date) or clock end
    local ok, err = pcall(function()
      view:set_model(model({agent_state="working",agent_message="GLP4",agent_since=now-300,
        agent_step="Thinking",agent_step_since=now-42}), 1)
      local texts = drawn(view)
      test.ok(find(texts, "Thinking"), "The step is missing: " .. joined(texts))
      test.ok(find(texts, "5m 00s"), "The run time is missing: " .. joined(texts))

      clock = now + 10
      view:set_model(model({agent_state="working",agent_message="GLP4",agent_since=now-300,
        agent_step="bash: npm test",agent_step_since=clock}), 1)
      texts = drawn(view)
      test.ok(find(texts, "bash: npm test"), "The new step is missing: " .. joined(texts))
      test.ok(find(texts, "5m 10s"), "The step change reset the run timer: " .. joined(texts))
      test.not_nil(view:animation_delay(0), "The run timer does not count on")
    end)
    os.time = old_time
    if not ok then error(err, 0) end
  end)

  test.it("shows what a waiting agent asks for", function()
    local view = SidebarView(function() end)
    view:set_model(model({agent_state="blocked",agent_kind="permission",agent_message="Allow write?",agent_since=now}), 1)
    local item = find(drawn(view), "Needs you: Allow write?")
    test.not_nil(item, "The question is missing")
    test.same(item.color, style.warn)
  end)

  test.it("says that a Terminal reconnects instead of its last agent status", function()
    local view = SidebarView(function() end)
    local projects = model({agent_state="done",agent_message="GLP4",agent_since=now-300})
    local terminal = projects[1].panes[2].terminal
    terminal.state, terminal.notice = "reconnecting", "Reconnecting to Machine b71feffb"
    view:set_model(projects, 1)
    local texts = drawn(view)
    test.not_nil(find(texts, "Reconnecting to Machine b71feffb"), "The notice is missing: " .. joined(texts))
    test.is_nil(find(texts, "Done"), "The last agent status still shows")
  end)

  test.it("says nothing about an agent that only waits, except since when", function()
    local view = SidebarView(function() end)
    local function shown(agent, active)
      view:set_model(model(agent, active or 1), 1)
      local texts = drawn(view)
      local index = row_index(view, function(row) return row.tab and row.tab.terminal end)
      return texts, view.rows[index].h, find(texts, "\u{03C0} - GLP4")
    end
    local _, tall = shown({agent_state="working",agent_since=now})
    for _, state in ipairs {"idle", "done"} do
      -- The active Tab is read.
      local texts, height, title = shown({agent_state=state,agent_since=now-2*60*60}, 2)
      test.ok(height < tall, "A waiting agent keeps the second line")
      test.is_nil(find(texts, state == "idle" and "Idle" or "Done"))
      local age = test.not_nil(find(texts, "2h"), joined(texts))
      test.ok(age.y == title.y and age.x > title.right, "The age is not on the title's line")
    end
    for _, agent in ipairs {{agent_state="error",agent_message="No connection"}, {agent_state="blocked"},
      {agent_state="idle",agent_step="Waiting for subagents"}} do
      agent.agent_since = now - 60
      local _, height = shown(agent, 2)
      test.equal(height, tall, "An agent with something to say has no second line")
    end
  end)

  test.it("marks an agent's result until its Tab was active", function()
    local view = SidebarView(function() end)
    local result = {agent_state="done",agent_message="GLP4",agent_since=now-120}
    view:set_model(model(result, 1), 1)
    test.not_nil(find(drawn(view), "Done"), "The result is missing")
    view:set_model(model(result, 2), 1)
    view:set_model(model(result, 1), 1)
    test.is_nil(find(drawn(view), "Done"), "The result still shows after its Tab was active")
  end)

  test.it("counts agents that need an answer in an unloaded Project's hint", function()
    local view = SidebarView(function() end, {["group:week"]=false})
    local function terminal(id, fields)
      local item = {id=id,title=id,cwd="C:/P",state="running",busy=1,activity=now}
      for key, value in pairs(fields) do item[key] = value end
      return item
    end
    view:set_model({{row_id=1,path="C:/P",state="dormant",exists=true,activity=now,terminals={
      terminal("a", {agent_state="blocked",agent_since=now}),
      terminal("b", {agent_state="working",agent_since=now}),
      terminal("c", {agent_state="idle",agent_since=now})}}})
    local texts = drawn(view)
    test.ok(joined(texts):find(", 1 needs you", 1, true), "The hint is wrong: " .. joined(texts))
  end)
end)

test.describe("Sidebar unread results", function()
  local now = os.time()

  local function session(id, fields)
    local item = {id=id,title=id,cwd="C:/P",state="running",busy=1,activity=now}
    for key, value in pairs(fields or {}) do item[key] = value end
    return item
  end

  -- Project P shows a file and one Terminal Tab for each session that is not detached. Project Q is the Window's
  -- Selected Project unless `opts.selected` is set. `opts.active` is P's active Pane.
  local function model(sessions, opts)
    opts = opts or {}
    local panes = {active=opts.active or 1,visible=1,{id="file",group=1,name="init.lua"}}
    local records = {}
    for index, item in ipairs(sessions) do
      local record = {}
      for key, value in pairs(item) do record[key] = value end
      record.detached, record.bell = nil, nil
      records[#records + 1] = record
      if not item.detached then
        panes[#panes + 1] = {id=item.id,group=index + 1,name=item.id,
          terminal={session=item.id,state="running",busy=true,bell=item.bell}}
      end
    end
    return {{row_id=1,id=1,path="C:/P",state="ready",window_id=1,terminals=records,panes=panes},
      {row_id=2,id=2,path="C:/Q",state="ready",window_id=1,terminals={},panes={active=1,visible=1,
        {id="q",group=1,name="q.lua"}}},
      windows={{id=1,selected_project=opts.selected and 1 or 2}}}
  end

  local function shown(view)
    local names = {}
    for _, row in ipairs(view.rows) do
      if (row.kind == "tab" or row.kind == "terminal") and row.project.path == "C:/P" then
        names[#names + 1] = row.tab.name
      end
    end
    return table.concat(names, ",")
  end

  -- The colours of the small round dots that a draw shows.
  local function dots(view)
    local colors = {}
    with_renderer({draw_rounded_rect = function(_, _, w, h, _, color)
      if w == h and w <= 10 * SCALE then colors[#colors + 1] = color end
    end}, function() view:draw(400, 800) end)
    return colors
  end

  test.it("keeps a collapsed Project's Terminals with unread results or questions visible", function()
    local view = SidebarView(function() end, {["project:C:/P"]=true}, {})
    view:set_model(model({
      session("done", {agent_state="done",agent_since=now - 60}),
      session("failed", {agent_state="error",agent_since=now - 60}),
      session("asks", {agent_state="blocked",agent_since=now - 60}),
      session("works", {agent_state="working",agent_since=now - 60}),
      session("waits", {agent_state="idle",agent_since=now - 60}),
      -- Pi ended its turn, but its subagents will wake it: no result yet.
      session("parked", {agent_state="done",agent_since=now - 60,agent_step="Waiting for 2 subagents"}),
      session("rang", {bell=now - 30}),
      session("command", {command_started=now - 60,command_finished=now - 50,command_exit=0}),
      session("detached", {detached=true,agent_state="done",agent_since=now - 60}),
    }), 1)
    test.equal(shown(view), "done,failed,asks,rang,detached")
    test.equal(#dots(view), 5, "Each shown Terminal does not have one dot")
  end)

  test.it("draws no dot for a Terminal that does not need the user", function()
    local view = SidebarView(function() end, {}, {})
    view:set_model(model({session("works", {agent_state="working",agent_since=now - 60}),
      session("idle", {busy=0}), session("waits", {agent_state="idle",agent_since=now - 60})}), 1)
    test.equal(shown(view), "init.lua,works,idle,waits")
    test.same(dots(view), {})
  end)

  test.it("marks a result read once its Tab was active, for every Window and the next Sidebar", function()
    local actions = {}
    local seen = {}
    local done = session("done", {agent_state="done",agent_since=now - 60})
    local view = SidebarView(function(name, ...)
      if name == "seen" then actions[#actions + 1] = {name, ...} end
    end, {["project:C:/P"]=true}, seen)
    view:set_model(model({done}, {selected=true, active=2}), 1)
    test.same(actions, {{"seen", "done"}})
    -- Another Window's Sidebar, or the next Sidebar process, starts from the same table.
    local other = SidebarView(function() end, {["project:C:/P"]=true}, seen)
    other:set_model(model({done}), 1)
    test.equal(shown(other), "", "A read result stays under the collapsed Project")
    -- A later result is unread again.
    other:set_model(model({session("done", {agent_state="done",agent_since=now + 3600})}), 1)
    test.equal(shown(other), "done")
  end)

  test.it("clears remote read marks even when the Terminal's Window has no visible Sidebar", function()
    local actions, action = recorder()
    local seen = {}
    -- Only the other Window has a Sidebar View. The owner's selection comes from the shared model.
    local view = SidebarView(action, {["project:C:/P"]=true}, seen)
    local function show(active)
      local projects = model({
        session("rang", {agent_state="working",agent_step="Preparing a tool call",bell=now - 30}),
        session("done", {agent_state="done",agent_since=now - 20}),
        session("asks", {agent_state="blocked",agent_since=now - 10}),
      }, {selected=true,active=active})
      projects.windows[2] = {id=9,selected_project=0}
      view:set_model(projects, 9)
    end
    show(1)
    test.equal(shown(view), "rang,done,asks")
    test.equal(#dots(view), 3)
    show(2)
    test.equal(shown(view), "done,asks", "The remote active Terminal kept its bell mark")
    test.equal(#dots(view), 2, "The read Terminal kept its attention dot")
    show(3)
    test.equal(shown(view), "asks", "The remote active Terminal kept its unread result")
    test.equal(#dots(view), 1)
    test.same(actions, {{"seen", "rang"}, {"seen", "done"}})
    -- Looking at an agent's question does not answer it.
    show(4)
    test.equal(shown(view), "asks")
    test.equal(#actions, 2)
  end)
end)

test.describe("Sidebar Snoozes", function()
  -- A whole minute plus 10 seconds, so a Snooze can come due inside the minute that the rows were built in.
  local start = (math.floor(os.time() / 60) + 1) * 60 + 10

  -- Runs `fn` with os.time returning `clock`, which `fn` can change through the setter it receives.
  local function with_clock(fn)
    local saved, clock = os.time, start
    local app_focus, idle = system.app_has_focus, system.get_idle_time
    -- The user works in Anvil, unless `away` names the time when they left.
    local away
    system.app_has_focus = function() return true end
    system.get_idle_time = function() return away and clock - away or 0 end
    os.time = function(date) return date and saved(date) or clock end
    local ok, err = pcall(fn, function(time) clock = time end, function(time) away = time end)
    os.time, system.app_has_focus, system.get_idle_time = saved, app_focus, idle
    if not ok then error(err, 0) end
  end

  -- Project P shows a file and the Terminal Tabs "done", "asks" and "works". Project Q is the Window's Selected
  -- Project unless `active` selects P with that Pane active. `snoozed` names P's Snoozed Panes.
  local function model(active, snoozed)
    local records = {
      {id="done",title="done",state="running",activity=start,agent_state="done",agent_since=start - 60},
      {id="asks",title="asks",state="running",activity=start,agent_state="blocked",agent_since=start - 60},
      {id="works",title="works",state="running",activity=start,agent_state="working",agent_since=start - 60},
    }
    local panes = {active=active or 1,visible=1,{id="file",group=1,name="init.lua"}}
    for index, record in ipairs(records) do
      panes[#panes + 1] = {id=record.id,group=index + 1,name=record.id,terminal={session=record.id,state="running"},
        snoozed=snoozed and snoozed[record.id] or nil}
    end
    return {{row_id=1,id=1,path="C:/P",state="ready",window_id=1,terminals=records,panes=panes},
      {row_id=2,id=2,path="C:/Q",state="ready",window_id=1,terminals={},panes={active=1,visible=1,
        {id="q",group=1,name="q.lua"}}},
      windows={{id=1,selected_project=active and 1 or 2}}}
  end

  -- P's Terminal Tabs that need the user, with what they need.
  local function attention(view)
    local names = {}
    for _, row in ipairs(view.rows) do
      if row.kind == "tab" and row.project.path == "C:/P" and row.attention then
        names[#names + 1] = row.tab.name .. "=" .. row.attention
      end
    end
    return table.concat(names, ",")
  end

  test.it("holds a Terminal's result and question until its Snooze time, then shows them", function()
    with_clock(function(set_clock)
      local snoozes = {done=start + 20, asks=start + 20, works=start + 20}
      local view = SidebarView(function() end, {}, {}, snoozes)
      view:set_model(model(), 1)
      test.equal(attention(view), "")
      set_clock(start + 19)
      test.not_ok(view:refresh_ages())
      set_clock(start + 20)
      test.ok(view:refresh_ages(), "The Sidebar does not show a Snooze that came due inside a minute")
      test.equal(attention(view), "done=done,asks=blocked,works=snooze")
    end)
  end)

  test.it("shows an ended Snooze on a Terminal in any state, also in a Dormant Project", function()
    local tab = require "core.tab"
    local past = os.time() - 60
    for _, state in ipairs {"running", "deferred", "reconnecting", "failed", "exited", "lost"} do
      test.equal(tab.attention({terminal = {session = "s", state = state}}, 0, past), "snooze", state)
    end
    local view = SidebarView(function() end, {}, {}, {gone = past})
    view:set_size(300, 600)
    view:set_model({{id = 0, row_id = 1, path = "C:/D", state = "dormant", activity = os.time(), terminals = {
      {id = "gone", title = "Pi", state = "lost", activity = os.time()}}}}, 1)
    local pending
    for _, row in ipairs(view.rows) do pending = pending or row.pending end
    test.equal(pending and pending.kind, "snooze")
  end)

  test.it("dims a Terminal with a Snooze and shows the time left", function()
    with_clock(function()
      local view = SidebarView(function() end, {}, {}, {done=start + 2 * 3600 + 30 * 60})
      view:set_model(model(), 1)
      local texts = drawn_texts(view)
      local done = test.not_nil(find_text(texts, "done"), "The Terminal is missing: " .. joined(texts))
      local file = test.not_nil(find_text(texts, "init.lua"))
      test.ok(done.opacity < file.opacity, "The Terminal with a Snooze is not dimmed")
      test.ok(find_text(texts, "2h 30m"), "The time left is missing: " .. joined(texts))
    end)
  end)

  test.it("shows the Snooze time left and the woken note on a Terminal that waits for revival", function()
    with_clock(function(set_clock)
      local projects = model(nil, {done=true})
      for _, pane in ipairs(projects[1].panes) do
        if pane.terminal then pane.terminal.state = "deferred" end
      end
      local view = SidebarView(function() end, {}, {},
        {done=start + 2 * 3600 + 42 * 60, works=start}, {works={from=start - 12 * 3600, to=start}})
      set_clock(start + 12 * 60)
      view:set_model(projects, 1)
      view:on_mouse_pressed("left", 100, row_y(view, "terminal_group", 1, function(row) return row.label == "Snoozed" end))
      local texts = drawn_texts(view)
      test.ok(find_text(texts, "2h 30m"), "The time left is missing: " .. joined(texts))
      test.ok(find_text(texts, "12h · 12m ago"), "The woken note is missing: " .. joined(texts))
    end)
  end)

  test.it("keeps a Snooze when the user looks early, and ends it when the user looks after its time", function()
    with_clock(function(set_clock)
      local actions, action = recorder()
      local seen, snoozes = {}, {done=start + 600}
      local view = SidebarView(action, {}, seen, snoozes)
      view:set_model(model(2), 1)
      test.same(actions, {})
      test.equal(snoozes.done, start + 600)
      set_clock(start + 600)
      view:refresh_ages()
      test.same(actions, {{"seen", "done"}, {"snooze", "done"}})
      test.is_nil(snoozes.done)
      test.equal(seen.done, start + 600)
    end)
  end)

  test.it("keeps an ended Snooze on the shown Terminal until the user is back", function()
    with_clock(function(set_clock, set_away)
      local actions, action = recorder()
      local snoozes = {done=start + 600}
      local view = SidebarView(action, {}, {}, snoozes)
      view:set_model(model(2), 1)
      -- The Terminal stays on screen when the user leaves the PC.
      set_away(start + 60)
      set_clock(start + 600)
      view:refresh_ages()
      set_clock(start + 8 * 3600)
      view:refresh_ages()
      test.equal(snoozes.done, start + 600, "the Snooze ended while nobody looked")
      test.ok(attention(view):find("done=", 1, true), "the ended Snooze shows no mark")
      -- The user works in another application.
      set_away(nil)
      system.app_has_focus = function() return false end
      set_clock(start + 9 * 3600)
      view:refresh_ages()
      test.equal(snoozes.done, start + 600, "the Snooze ended behind another application")
      system.app_has_focus = function() return true end
      set_clock(start + 9 * 3600 + 60)
      view:refresh_ages()
      test.is_nil(snoozes.done, "the Snooze stayed after the user looked")
    end)
  end)

  test.it("shows a woken Terminal's Snooze length and time since the wake until it gets new work", function()
    with_clock(function(set_clock)
      local actions, action = recorder()
      local snoozes, spans = {works=start}, {works={from=start - 12 * 3600, to=start}}
      local view = SidebarView(action, {}, {}, snoozes, spans)
      set_clock(start + 12 * 60)
      view:set_model(model(), 1)
      test.ok(find_text(drawn_texts(view), "12h · 12m ago"), "The woken Terminal has no Snooze note")
      view:on_mouse_moved(view.width - 20 * SCALE, row_y(view, "tab", 1, function(row) return row.tab.name == "works" end))
      test.equal(view:get_tooltip(), "Back from a 12h Snooze 12m ago")
      -- The user looks at it, but gives it no new work.
      view:set_model(model(4), 1)
      test.equal(attention(view), "done=done,asks=blocked")
      test.ok(find_text(drawn_texts(view), "12h · 12m ago"), "Looking at the Terminal removed its Snooze note")
      -- Its agent was working at the wake, so this turn is not new work.
      local finished = model(4)
      finished[1].terminals[3].agent_state, finished[1].terminals[3].agent_since = "done", start + 13 * 60
      view:set_model(finished, 1)
      test.not_nil(spans.works, "The end of the turn that ran at the wake removed the Snooze note")
      local turn = model(4)
      turn[1].terminals[3].agent_since = start + 14 * 60
      view:set_model(turn, 1)
      test.is_nil(spans.works, "A new turn kept the Snooze note")
      test.same(actions[#actions], {"snooze", "works"})
      test.is_nil(find_text(drawn_texts(view), "12h · 12m ago"), "A new turn did not remove the Snooze note")
    end)
  end)

  -- Right-clicks the Terminal Tab `name` and returns the Context Menu items that the view opens.
  local function open_menu(view, actions, name)
    local y = row_y(view, "tab", 1, function(row) return row.tab.name == name end)
    view:on_mouse_pressed("right", 100, y)
    local last = test.not_nil(actions[#actions], "The right-click did nothing")
    test.same({last[1], last[3], last[4]}, {"menu", 100, y})
    return last[2]
  end

  test.it("offers Snooze times on a Terminal's right-click and sets or removes the chosen one", function()
    with_clock(function()
      local actions, action = recorder()
      local snoozes, spans = {}, {}
      local view = SidebarView(action, {}, {}, snoozes, spans)
      view:set_model(model(), 1)
      local items = open_menu(view, actions, "done")
      local times
      for _, item in ipairs(items) do
        if item.items then times = item.items; break end
      end
      local two_hours
      for _, item in ipairs(times or {}) do
        if item.command == "sidebar:snooze" and item.args[3] == 2 then
          two_hours = item
          break
        end
      end
      test.not_nil(two_hours, "The menu has no two-hour Snooze action")
      local command = require "core.command"
      test.ok(command.is_valid(two_hours.command, table.unpack(two_hours.args)))
      command.perform(two_hours.command, table.unpack(two_hours.args))
      test.equal(snoozes.done, start + 2 * 3600)
      test.same(spans.done, {from = start, to = start + 2 * 3600})
      test.same(actions[#actions - 1], {"snooze", "done"})
      test.same(actions[#actions], {"request", "direct", "C:/P", {action = "snooze", pane = "done"}})
      test.equal(attention(view), "asks=blocked")
      items = open_menu(view, actions, "done")
      local remove_snooze
      for _, item in ipairs(items) do
        if item.command == "sidebar:remove_snooze" then remove_snooze = item; break end
      end
      test.not_nil(remove_snooze, "The menu has no Remove Snooze action")
      test.ok(command.is_valid(remove_snooze.command, table.unpack(remove_snooze.args)))
      command.perform(remove_snooze.command, table.unpack(remove_snooze.args))
      test.is_nil(snoozes.done)
      test.is_nil(spans.done)
      test.same(actions[#actions - 1], {"snooze", "done"})
      test.same(actions[#actions], {"request", "direct", "C:/P", {action = "unsnooze", pane = "done"}})
      test.equal(attention(view), "done=done,asks=blocked")
    end)
  end)

  test.it("marks a result read from the Project Board without ending a later Snooze", function()
    with_clock(function()
      local actions, action = recorder()
      local seen, snoozes = {}, {works = start + 3600}
      local view = SidebarView(action, {}, seen, snoozes, {})
      view:set_model(model(), 1)
      local function read(session)
        return view:on_request(require("core.json").encode {action = "read", path = "C:/P", session = session})
      end
      test.not_ok(read(""))
      test.ok(read("done"))
      test.equal(seen.done, start)
      test.same(actions[#actions], {"seen", "done"})
      test.equal(attention(view), "asks=blocked")
      test.ok(read("works"))
      test.equal(snoozes.works, start + 3600)
    end)
  end)

  test.it("offers a Snooze until the Tab Group wakes and moves it with the Wakeup", function()
    with_clock(function()
      local actions, action = recorder()
      local snoozes, spans = {}, {}
      local view = SidebarView(action, {}, {}, snoozes, spans)
      local projects, wakeup = model(), require "core.wakeup"
      local at = os.date("*t", start + 3600)
      local wake = {minute = at.hour * 60 + at.min}
      projects[1].panes[2].tab_group, projects[1].panes[3].tab_group = "work", "plain"
      projects[1].panes.tab_groups = {{id="work",name="Work",wake=wake},{id="plain",name="Plain"}}
      view:set_model(projects, 1)
      local first = wakeup.next(wake, start)
      test.ok(not menu_labels(open_menu(view, actions, "asks")):find("Snooze until", 1, true))
      local items = open_menu(view, actions, "done")
      local label = "Snooze until group's scheduled wake up"
      for _, item in ipairs(items) do
        if item.label == label then test.equal(item.detail, wakeup.when_text(first, start)) end
      end
      choose(items, label)
      test.equal(snoozes.done, first)
      test.same(actions[#actions], {"request", "direct", "C:/P", {action = "snooze", pane = "done"}})
      -- An own timer of another member does not follow the Wakeup.
      snoozes.works = start + 3 * 86400
      local function move(to)
        return view:on_request(require("core.json").encode {action = "move_snoozes", path = "C:/P",
          sessions = {"done", "works"}, from = first, to = to})
      end
      test.ok(move(first + 60))
      test.equal(snoozes.done, first + 60); test.equal(spans.done.to, first + 60)
      test.equal(snoozes.works, start + 3 * 86400)
      test.not_ok(move("soon"))
      test.equal(snoozes.done, first + 60)
    end)
  end)

  test.it("shows a Tab Group prompt that did not go out until the user answers", function()
    with_clock(function()
      local actions, action = recorder()
      local failed = {works = {error = "No API key"}, done = {error = "It broke"}}
      local view = SidebarView(action, {}, {done = start + 5}, {}, {}, failed)
      view:set_model(model(), 1)
      test.equal(attention(view), "done=error,asks=blocked,works=error")
      local texts = drawn_texts(view)
      test.ok(find_text(texts, "Prompt not sent"), joined(texts))
      local index = row_index(view, function(row) return row.tab and row.tab.name == "works" end)
      view:on_mouse_moved(60, view:row_y(index) + 4)
      test.equal(view:get_tooltip(), "No API key")
      -- A look does not answer it.
      view:look(view.rows[index].tab, "works", start + 10); view:rebuild_rows()
      test.equal(attention(view), "done=error,asks=blocked,works=error")
      choose(open_menu(view, actions, "works"), "Retry Prompt")
      test.same(actions[#actions], {"failed_prompt", "works", "retry"})
      choose(open_menu(view, actions, "done"), "Discard Prompt")
      test.same(actions[#actions], {"failed_prompt", "done", "discard"})
      test.equal(attention(view), "asks=blocked")
      test.ok(not menu_labels(open_menu(view, actions, "works")):find("Prompt", 1, true))
    end)
  end)

  test.it("keeps the previous Snooze and sends no Pane change when saving fails", function()
    with_clock(function()
      local snoozes, requests = {}, {}
      local view = SidebarView(function(action, ...)
        if action == "snooze" then return false, "Access denied" end
        if action == "request" then requests[#requests + 1] = {...} end
      end, {}, {}, snoozes)
      view:set_model(model(), 1)
      local target = {session = "done", pane = "done", path = "C:/P"}
      test.equal(view:set_snooze_until(target, start + 3600), false)
      test.is_nil(snoozes.done, "a failed save changed the Snooze")
      snoozes.done = start + 600
      test.equal(view:set_snooze_until(target, nil), false)
      test.equal(snoozes.done, start + 600, "a failed save removed the Snooze")
      test.same(requests, {}, "a failed save changed the Pane")
    end)
  end)

  test.it("marks a Terminal's result read, and duplicates or closes a Tab's Pane in its Project", function()
    with_clock(function()
      local actions, action = recorder()
      local seen = {}
      local view = SidebarView(action, {}, seen, {})
      view:set_model(model(), 1)
      choose(open_menu(view, actions, "done"), "Mark as Read")
      test.equal(seen.done, start)
      test.same(actions[#actions], {"seen", "done"})
      test.equal(attention(view), "asks=blocked")
      -- A question needs an answer, and a file has no result.
      test.equal(menu_labels(open_menu(view, actions, "asks")), "Copy Terminal Address|Snooze|Unload|-|New Group…|-|Duplicate|Close")
      local items = open_menu(view, actions, "init.lua")
      test.equal(menu_labels(items), "New Group…|-|Duplicate|Close")
      choose(items, "Duplicate")
      test.same(actions[#actions],
        {"request", "select", "C:/P", {action = "perform", command = "pane:copy_view_to_new_group", pane = "file"}})
      choose(items, "Close")
      test.same(actions[#actions], {"request", "select", "C:/P", {action = "close", pane = "file"}})
    end)
  end)

  -- The kinds and names of P's rows after its Project row, as "kind:name".
  local function project_rows(view)
    local names = {}
    for _, row in ipairs(view.rows) do
      if row.project and row.project.path == "C:/P" and row.kind ~= "project" then
        names[#names + 1] = row.kind .. ":" .. (row.tab and row.tab.name or row.label or "")
      end
    end
    return table.concat(names, ",")
  end
  local function snoozed_fold(row) return row.label == "Snoozed" end

  test.it("lists Snoozed Panes in a collapsed Snoozed fold at the end of their Project", function()
    with_clock(function()
      local view = SidebarView(function() end, {}, {}, {done=start + 3600})
      view:set_model(model(nil, {done=true}), 1)
      test.equal(project_rows(view), "tab:init.lua,tab:asks,tab:works,terminal_group:Snoozed")
      view:on_mouse_pressed("left", 100, row_y(view, "terminal_group", 1, snoozed_fold))
      test.equal(project_rows(view), "tab:init.lua,tab:asks,tab:works,terminal_group:Snoozed,tab:done")
    end)
  end)

  test.it("goes up one level for each Left: from a Tab to its fold, then to the Project", function()
    with_clock(function()
      -- "done" is a Snoozed Pane's Tab, then a Terminal in the fold of older ones.
      for label, projects in pairs({Snoozed = model(nil, {done=true}), older = model()}) do
        if label == "older" then
          projects[1].panes = {active=1, visible=1, {id="pane-1", group=1, name="init.lua"}}
          projects[1].terminals = {{id="done", title="done", state="exited", activity=start - 20 * 24 * 60 * 60}}
        end
        -- P is the last Project, so End goes to its last row.
        table.remove(projects, 2)
        local view = SidebarView(function() end, {}, {}, label == "Snoozed" and {done=start + 3600} or {})
        view:set_model(projects, 1)
        view:on_focus(true)
        view:on_key_pressed("end")
        test.equal(view:get_cursor().kind, "terminal_group", label)
        view:on_key_pressed("right")
        view:on_key_pressed("end")
        test.not_equal(view:get_cursor().kind, "terminal_group", label)
        view:on_key_pressed("left")
        test.equal(view:get_cursor().kind, "terminal_group", label .. ": the Tab's fold")
        test.not_ok(view:get_cursor().collapsed, label .. ": the first Left collapsed the fold")
        view:on_key_pressed("left")
        test.equal(view:get_cursor().kind, "terminal_group", label .. ": the collapse moved the cursor")
        test.ok(view:get_cursor().collapsed, label .. ": the second Left did not collapse the fold")
        view:on_key_pressed("left")
        test.equal(view:get_cursor().kind, "project", label .. ": the collapsed fold's Project")
        test.not_ok(view:get_cursor().collapsed, label .. ": Left on the fold collapsed the Project")
      end
    end)
  end)

  test.it("shows a question from a Snoozed Pi on the Snoozed fold, also in a collapsed Project", function()
    with_clock(function()
      local view = SidebarView(function() end, {["project:C:/P"] = true}, {}, {asks=start + 3600})
      view:set_model(model(nil, {asks=true}), 1)
      test.equal(project_rows(view), "tab:done,terminal_group:Snoozed")
      for _, row in ipairs(view.rows) do
        if snoozed_fold(row) then test.equal(row.attention, "blocked") end
      end
    end)
  end)

  -- The first row of `kind` that `predicate` accepts.
  local function find_row(view, kind, predicate)
    for _, row in ipairs(view.rows) do
      if row.kind == kind and (not predicate or predicate(row)) then return row end
    end
  end
  local function is_p(row) return row.project and row.project.path == "C:/P" end

  test.it("counts the Terminals that need the user on a collapsed Project, also a Snoozed Pi's question", function()
    with_clock(function()
      local view = SidebarView(function() end, {["project:C:/P"] = true}, {}, {asks=start + 3600})
      view:set_model(model(nil, {asks=true}), 1)
      local project = test.not_nil(find_row(view, "project", is_p))
      test.same(project.pending, {count = 2, kind = "blocked"})
      test.ok(find_text(drawn_texts(view), "2"), "The collapsed Project does not show its count")
      -- Clicking the Project's chevron expands it.
      click_fold(view, row_y(view, "project", 1, is_p))
      test.not_ok(find_row(view, "project", is_p).collapsed)
      test.is_nil(find_text(drawn_texts(view), "2"), "The expanded Project still shows its count")
    end)
  end)

  test.it("counts the Terminals that need the user on a Dormant Project and its collapsed group", function()
    with_clock(function()
      local records = {
        {id="done",title="done",state="running",activity=start,agent_state="done",agent_since=start - 60},
        {id="asks",title="asks",state="running",activity=start,agent_state="blocked",agent_since=start - 60},
        {id="later",title="later",state="running",activity=start,agent_state="done",agent_since=start - 60},
        {id="works",title="works",state="running",activity=start,agent_state="working",agent_since=start - 60},
      }
      local projects = {{row_id=1,path="C:/P",state="dormant",exists=true,activity=start,terminals=records},
        windows={{id=1,selected_project=0}}}
      local view = SidebarView(function() end, {}, {}, {asks=start + 3600, later=start + 3600})
      view:set_model(projects, 1)
      local group = test.not_nil(find_row(view, "group"))
      test.ok(group.collapsed)
      test.same(group.pending, {count = 2, kind = "blocked"})
      test.ok(find_text(drawn_texts(view), "2"), "The collapsed group does not show its count")
      view:on_mouse_pressed("left", 100, row_y(view, "group"))
      test.same(test.not_nil(find_row(view, "project", is_p)).pending, {count = 2, kind = "blocked"})
    end)
  end)

  test.it("sets a Snooze in a typed number of hours, and Escape cancels it", function()
    with_clock(function()
      local actions, action = recorder()
      local snoozes = {}
      local view = SidebarView(action, {}, {}, snoozes)
      view:set_model(model(), 1)
      choose(open_menu(view, actions, "done"), "Snooze", "Custom…")
      test.same(actions[#actions], {"focus"})
      view:on_focus(true)
      view:on_text_input("1x2")
      test.ok(find_text(drawn_texts(view), "12"), "The hours field does not show the typed hours")
      test.ok(view:edit("backspace"))
      view:on_key_pressed("return")
      test.equal(snoozes.done, start + 3600)
      test.same(actions[#actions - 1], {"request", "direct", "C:/P", {action = "snooze", pane = "done"}})
      test.same(actions[#actions], {"return_focus"})

      view:on_focus(false)
      choose(open_menu(view, actions, "asks"), "Snooze", "Custom…")
      view:on_focus(true)
      view:on_text_input("5")
      view:on_key_pressed("escape")
      test.is_nil(snoozes.asks)
      test.same(actions[#actions], {"return_focus"})
      view:on_text_input("5")
      test.equal(view.query, "5", "Typing after Escape does not search")
    end)
  end)

  test.it("keeps the keyboard after a Snooze time when the Sidebar had it before", function()
    with_clock(function()
      local actions, action = recorder()
      local snoozes = {}
      local view = SidebarView(action, {}, {}, snoozes)
      view:set_model(model(), 1)
      view:on_focus(true)
      choose(open_menu(view, actions, "done"), "Snooze", "Custom…")
      view:on_text_input("2")
      view:on_key_pressed("return")
      test.equal(snoozes.done, start + 2 * 3600)
      choose(open_menu(view, actions, "asks"), "Snooze", "Custom…")
      view:on_key_pressed("escape")
      for _, item in ipairs(actions) do test.not_equal(item[1], "return_focus") end
      test.ok(view.focused)
    end)
  end)
end)

test.describe("Sidebar Peek", function()
  local config, enabled = require "core.config"
  test.before_each(function() enabled = config.sidebar_peek; config.sidebar_peek = true end)
  test.after_each(function() config.sidebar_peek = enabled end)
  local function sidebar()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false})
    view:set_model({
      {row_id=1,id=31,path="C:/A",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
        {id="pane-1",name="shown.lua",group=1},{id="pane-2",name="hidden.lua",group=2}}},
      {row_id=2,id=32,path="C:/B",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
        {id="pane-3",name="other.lua",group=1}}},
      {row_id=3,path="C:/C",state="dormant",activity=os.time(),terminals={}},
      windows={{id=5,selected_project=31}}}, 5)
    view:on_focus(true)
    return view, actions
  end
  -- Moves the cursor to the row, then returns the Peeks that the Sidebar asks for at `now`.
  local function move(view, actions, now, predicate)
    if predicate then view.cursor = row_index(view, predicate) end
    local first = #actions + 1
    view:update_peek(now)
    local peeks = {}
    for index = first, #actions do
      if actions[index][1] == "peek" then peeks[#peeks + 1] = {actions[index][2], actions[index][3]} end
    end
    return peeks
  end
  local function tab(id) return function(row) return row.kind == "tab" and row.tab.id == id end end
  local function project(path) return function(row) return row.kind == "project" and row.project.path == path end end

  test.it("shows the cursor row's Project and Pane, and nothing for what the Selected Project shows", function()
    local view, actions = sidebar()
    test.same(move(view, actions, 10, project("C:/A")), {})
    test.same(move(view, actions, 11, tab("pane-1")), {})
    test.same(move(view, actions, 12, tab("pane-2")), {{31, 2}})
    test.same(move(view, actions, 13, project("C:/B")), {{32, 0}})
    test.same(move(view, actions, 14, tab("pane-3")), {{32, 3}})
    test.same(move(view, actions, 15, project("C:/C")), {{0xffffffff, 0}}, "A Dormant Project shows content")
    test.same(move(view, actions, 16, tab("pane-1")), {{0, 0}})
    view:on_focus(false)
    test.same(move(view, actions, 17, tab("pane-3")), {}, "A Sidebar without the keyboard asks for a Peek")
  end)

  test.it("shows only the row where fast cursor moves stop", function()
    local view, actions = sidebar()
    test.same(move(view, actions, 10, project("C:/B")), {{32, 0}})
    test.same(move(view, actions, 10.02, tab("pane-3")), {})
    test.same(move(view, actions, 10.04, project("C:/C")), {})
    test.same(move(view, actions, 10.5), {{0xffffffff, 0}})
  end)

  test.it("peeks at one Pane on request without selecting it or enabling automatic Peek", function()
    config.sidebar_peek = false
    local view, actions = sidebar()
    test.same(move(view, actions, 10, tab("pane-2")), {})
    view:on_key_pressed("peek")
    test.same(move(view, actions, 11), {{31, 2}})
    test.ok(view.focused)
    test.same(move(view, actions, 12, tab("pane-3")), {{0, 0}})
    test.same(move(view, actions, 13, tab("pane-2")), {})
  end)

  test.it("keeps the Peek for the selection that Enter starts, also while the cursor's highlight glides", function()
    local config = require "core.config"
    local get_time, transitions, time = system.get_time, config.transitions, 100
    system.get_time, config.transitions = function() return time end, true
    local ok, err = pcall(function()
      local view, actions = sidebar()
      local function frame(seconds)
        time = time + seconds
        with_renderer({}, function() view:draw(400, 800) end)
      end
      frame(0); frame(1)
      test.same(move(view, actions, time, tab("pane-3")), {{32, 3}})
      frame(1 / 60)
      test.same(move(view, actions, time), {{32, 3}}, "The bead does not follow the gliding highlight")
      local first = #actions + 1
      view:on_key_pressed("return")
      test.same(actions[first], {"peek_commit"})
      test.same(actions[first + 1], {"request", "select", "C:/B", {action = "focus", pane = "pane-3"}})
      frame(1 / 60)
      test.same(move(view, actions, time), {}, "A new Peek message would end the kept Peek")
    end)
    system.get_time, config.transitions = get_time, transitions
    if not ok then error(err, 0) end
  end)
end)

test.describe("Sidebar search field", function()
  local style = require "core.style"
  test.it("shows the search field only while a query is typed", function()
    local view = SidebarView(function() end)
    view:set_model({{row_id=1,path="C:/Alpha",state="ready",terminals={}},
      {row_id=2,path="C:/Beta",state="ready",terminals={}}})
    local function search_icon(texts)
      for _, item in ipairs(texts) do
        if item.text == "L" and item.color == style.accent then return item end
      end
    end
    local idle = drawn_texts(view)
    test.is_nil(search_icon(idle), "An unfocused Sidebar shows the search field")
    local alpha_y = test.not_nil(find_text(idle, "Alpha")).y
    view:on_focus(true)
    test.is_nil(search_icon(drawn_texts(view)), "A focused Sidebar without a query shows the search field")
    view:on_text_input("al")
    local searching = drawn_texts(view)
    test.not_nil(search_icon(searching), "The search field does not show while a query is typed")
    test.not_nil(find_text(searching, "al"), "The query is not drawn")
    test.ok(test.not_nil(find_text(searching, "Alpha")).y > alpha_y, "The list does not make room for the field")
    view:edit("backspace")
    view:edit("backspace")
    local cleared = drawn_texts(view)
    test.is_nil(search_icon(cleared), "The search field stays after the query is erased")
    test.equal(test.not_nil(find_text(cleared, "Alpha")).y, alpha_y)
  end)
end)

test.describe("Sidebar search editing", function()
  local style = require "core.style"

  local function searching(text)
    local view = SidebarView(function() end)
    view:set_model({{row_id=1,id=1,path="C:/Alpha",state="ready",terminals={}}})
    view:on_focus(true)
    if text then view:on_text_input(text) end
    return view
  end

  -- Runs `fn` with a fake system clipboard, and returns what it holds afterwards.
  local function with_clipboard(content, fn)
    local get, set = system.get_clipboard, system.set_clipboard
    system.get_clipboard = function() return content end
    system.set_clipboard = function(text) content = text end
    local ok, err = pcall(fn)
    system.get_clipboard, system.set_clipboard = get, set
    if not ok then error(err, 0) end
    return content
  end

  test.it("replaces the selected part of the query with typed text", function()
    local view = searching("alpha beta")
    test.ok(view:edit("select_to_previous_word_start"))
    view:on_text_input("gamma")
    test.equal(view.query, "alpha gamma")
    view:edit("move_to_start_of_indentation")
    view:edit("select_to_next_word_end")
    view:on_text_input("x")
    test.equal(view.query, "x gamma")
    view:edit("move_to_end_of_line")
    view:edit("select_to_start_of_indentation")
    view:on_text_input("y")
    test.equal(view.query, "y")
    view:edit("select_all")
    view:edit("backspace")
    test.equal(view.query, "")
    test.not_ok(view:search_open(), "Erasing the selected query leaves the search field open")
  end)

  test.it("moves the caret and deletes around it a whole UTF-8 character at a time", function()
    local view = searching("a\u{00E9}b")
    view:edit("move_to_previous_char")
    view:edit("backspace")
    test.equal(view.query, "ab")
    view:edit("delete")
    test.equal(view.query, "a")
    -- A caret move ends a selection at the selection's edge.
    view = searching("abc")
    view:edit("select_all")
    view:edit("move_to_previous_char")
    view:on_text_input("x")
    test.equal(view.query, "xabc")
  end)

  test.it("deletes words with the editor's word rule", function()
    local view = searching("foo.bar baz")
    local steps = {}
    for _ = 1, 4 do
      view:edit("delete_to_previous_word_start")
      steps[#steps + 1] = view.query
    end
    test.same(steps, {"foo.bar ", "foo.", "foo", ""})
  end)

  test.it("copies, cuts and pastes one line through the clipboard", function()
    local clipboard = with_clipboard("", function()
      local view = searching("alpha beta")
      view:edit("select_to_previous_word_start")
      view:edit("cut")
      test.equal(view.query, "alpha ")
      view:edit("move_to_start_of_indentation")
      view:edit("paste")
      test.equal(view.query, "betaalpha ")
    end)
    test.equal(clipboard, "beta")
    with_clipboard("one\r\ntwo", function()
      local view = searching("x")
      view:edit("select_all")
      view:edit("paste")
      test.equal(view.query, "one two")
    end)
  end)

  test.it("leaves caret keys to the list while no query is typed, and pastes to start a search", function()
    local view = searching()
    test.not_ok(view:edit("move_to_previous_char"))
    test.not_ok(view:edit("move_to_start_of_indentation"))
    test.not_ok(view:edit("backspace"))
    with_clipboard("alp", function() test.ok(view:edit("paste")) end)
    test.equal(view.query, "alp")
  end)

  test.it("places the caret and selects with the pointer in the search field", function()
    local view = searching("alpha")
    view:set_size(300, 600)
    local m = view:metrics()
    local y = m.search_y + m.search / 2
    view:on_mouse_pressed("left", m.pad + 2, y)
    view:on_text_input("x")
    test.equal(view.query, "xalpha")
    view:on_mouse_pressed("left", 300 - m.pad - 2, y)
    view:on_mouse_moved(m.pad + 2, y)
    view:on_mouse_released("left", m.pad + 2, y)
    view:on_text_input("z")
    test.equal(view.query, "z")
  end)

  test.it("scrolls a long query to keep the caret in the field", function()
    local view = searching(string.rep("long query ", 8))
    local function caret_x()
      local x
      with_renderer({draw_rect = function(left, y, w, h, color)
        if color == style.accent and w < 4 * SCALE then x = left end
      end}, function() view:draw(240, 600) end)
      return x
    end
    local left, _, width = view:search_box()
    local at_end = test.not_nil(caret_x())
    test.ok(at_end >= left and at_end <= left + width, "The caret at the end is outside the field")
    view:edit("move_to_start_of_indentation")
    local at_start = test.not_nil(caret_x())
    test.ok(at_start >= left and at_start < at_end, "The caret at the start is outside the field")
  end)

  test.it("highlights the selected text", function()
    local view = searching("alpha")
    local function highlights()
      local found = 0
      with_renderer({draw_rect = function(x, y, w, h, color)
        if color == style.selection then found = found + 1 end
      end}, function() view:draw(300, 600) end)
      return found
    end
    test.equal(highlights(), 0)
    view:edit("select_all")
    test.equal(highlights(), 1)
  end)
end)

test.describe("Sidebar pending Pane numbers", function()
  local numbered = require "core.numbered_panes"
  local hold = numbered.HOLD
  test.before_each(function() numbered.HOLD = 0 end)
  test.after_each(function() numbered.HOLD = hold end)
  -- Two Projects in two Windows. `stamped` gives the Panes pending results.
  local function model(stamped)
    local function at(time) return stamped and time or nil end
    return {
      {row_id=1,id=1,path="C:/A",state="ready",window_id=1,terminals={},panes={active=1,visible=1,
        {id="a1",group=1,name="current.lua",focused=at(30)},{id="a2",group=2,name="never.lua"}}},
      {row_id=2,id=2,path="C:/B",state="ready",window_id=2,terminals={},panes={visible=1,
        {id="b1",group=1,name="older.lua",terminal={session="old",state="running",bell=at(10)}},
        {id="b2",group=2,name="previous.lua",terminal={session="new",state="running",bell=at(20)}}}},
      windows={{id=1,selected_project=1},{id=2,selected_project=2}}}
  end

  test.it("shows only this Window's Pane numbers, including during a search", function()
    local view = SidebarView(function() end)
    local projects = model(true)
    projects[1].panes[2].focused = 25
    view:set_model(projects, 1)
    view:on_focus(true)
    view:on_text_input(".lua")
    local function numbers()
      local result = {}
      for _, row in ipairs(view.rows) do
        if row.kind == "tab" then result[row.tab.id] = row.tab.number end
      end
      return result
    end
    test.same(numbers(), {a2 = 1})
    view:set_model(projects, 2)
    test.same(numbers(), {b2 = 1, b1 = 2})
  end)

  test.it("draws the numbers beside the Tabs, so they move no row content", function()
    -- B shows its Tabs in this Window only while it is this Window's Project.
    local function here(stamped)
      local projects = model(stamped)
      projects[2].window_id = 1
      return projects
    end
    local view = SidebarView(function() end)
    view:set_model(here(false), 1)
    local plain = drawn_texts(view, 400, 800)
    view:set_model(here(true), 1)
    local numbered = drawn_texts(view, 400, 800)
    for _, name in ipairs {"current.lua", "never.lua", "older.lua", "previous.lua"} do
      test.equal(find_text(numbered, name).x, find_text(plain, name).x, name .. " moved for the numbers")
    end
    test.ok(find_text(numbered, "1").right <= view:metrics().tab_left, "The number is inside its Tab's row")
  end)
end)

test.describe("Sidebar motion", function()
  local config = require "core.config"
  local style = require "core.style"

  local function project(id, name)
    return {row_id=id,id=id,path="C:/" .. name,state="ready",terminals={}}
  end

  -- Runs `fn` with transitions on or off and a clock that only `advance` moves, so each draw is one frame. Lua
  -- tests run with transitions off.
  local function with_clock(transitions, fn)
    local old_time, old_transitions, time = system.get_time, config.transitions, 100
    system.get_time = function() return time end
    config.transitions = transitions
    local ok, err = pcall(fn, function(seconds) time = time + seconds; return time end)
    system.get_time, config.transitions = old_time, old_transitions
    if not ok then error(err, 0) end
  end

  local function text_y(view, label)
    return test.not_nil(find_text(drawn_texts(view), label), label .. " is not drawn").y
  end

  test.it("hides a closed Tab before the next Tab slides into its place", function()
    with_clock(true, function(advance)
      local alpha = project(1, "Alpha")
      alpha.panes = {{id="a1",group=1,name="first.lua"}, {id="a2",group=2,name="closed.lua"},
        {id="a3",group=3,name="last.lua"}}
      local view = SidebarView(function() end)
      view:set_model({alpha})
      local start = text_y(view, "last.lua")
      local target = text_y(view, "closed.lua")
      table.remove(alpha.panes, 2)
      view:set_model({alpha})
      advance(1 / 60)
      local texts = drawn_texts(view)
      test.is_nil(find_text(texts, "closed.lua"), "The closed Tab still draws over the gap")
      local y = test.not_nil(find_text(texts, "last.lua")).y
      test.ok(y < start and y > target, "The next Tab did not slide into the gap")
    end)
  end)

  test.it("slides a row to its new place when a Project above it loads", function()
    with_clock(true, function(advance)
      local view = SidebarView(function() end)
      view:set_model({project(2, "Beta")})
      local start = text_y(view, "Beta")
      local fresh = SidebarView(function() end)
      fresh:set_model({project(1, "Alpha"), project(2, "Beta")})
      local target = text_y(fresh, "Beta")
      test.ok(target > start, "The new Project does not take the place above")
      view:set_model({project(1, "Alpha"), project(2, "Beta")})
      local now = advance(1 / 60)
      local moving = text_y(view, "Beta")
      test.ok(moving > start and moving < target, ("The row did not slide: %s to %s, at %s"):format(start, target, moving))
      test.not_nil(view:animation_delay(now), "The Sidebar does not ask for the next frame")
      for _ = 1, 60 do advance(1 / 30); drawn_texts(view) end
      test.equal(text_y(view, "Beta"), target)
      test.is_nil(view:animation_delay(advance(0)), "The Sidebar keeps drawing after the row arrived")
    end)
  end)

  test.it("grows the age groups upward when one expands, so the groups below it stay in place", function()
    with_clock(true, function(advance)
      local now = os.time()
      local function dormant(id, age)
        return {row_id=id,id=id,path="C:/Old" .. id,state="dormant",exists=true,activity=now - age,terminals={}}
      end
      local view = SidebarView(function() end)
      -- The y of both group labels in one frame.
      local function labels()
        local texts = drawn_texts(view)
        local function y(label) return test.not_nil(find_text(texts, label), label .. " is not drawn").y end
        local first, second = find_text(texts, "Old2"), find_text(texts, "Old3")
        if first and second then
          test.ok(second.y >= first.y + style.font:get_height(), "The expanded Project labels overlap")
          if second.y + style.font:get_height() > y("OLDER") then
            test.ok(second.clip_bottom <= y("OLDER"), "The expanded Projects draw over the next group")
          end
        end
        return y("LAST MONTH"), y("OLDER")
      end
      view:set_model({project(1, "Alpha"), dormant(2, 10 * DAY), dormant(3, 12 * DAY), dormant(4, 60 * DAY)})
      for _ = 1, 60 do advance(1 / 30); drawn_texts(view) end
      local header_y, below_y = labels()
      local index = row_index(view, function(row) return row.kind == "group" and row.bucket == "month" end)
      view:on_mouse_pressed("left", 20, view:row_y(index) + 2, 400)
      advance(1 / 60)
      local moving, below = labels()
      test.near(below, below_y, 0.01, "The group below the expanded group moved")
      local target
      for _ = 1, 60 do
        advance(1 / 30)
        target, below = labels()
        test.near(below, below_y, 0.01, "The group below the expanded group moved")
      end
      test.ok(target < header_y, "The expanded group did not move up")
      test.ok(moving < header_y and moving > target,
        ("The expanded group did not slide: %s to %s, at %s"):format(header_y, target, moving))
    end)
  end)

  test.it("reveals children below their header without overlapping each other or the next Project", function()
    with_clock(true, function(advance)
      local alpha = project(1, "Alpha")
      alpha.panes = {{id="a1",group=1,name="first.lua"}, {id="a2",group=2,name="second.lua"},
        {id="a3",group=3,name="third.lua"}}
      local view = SidebarView(function() end, {["project:C:/Alpha"] = true})
      view:set_model({alpha, project(2, "Beta")})
      drawn_texts(view)
      local header = text_y(view, "Alpha")
      click_fold(view, view:row_y(1) + 2)
      for _ = 1, 30 do
        advance(1 / 120)
        local texts = drawn_texts(view)
        test.equal(find_text(texts, "Alpha").y, header, "The header moved during expansion")
        local first = test.not_nil(find_text(texts, "first.lua"))
        local second = test.not_nil(find_text(texts, "second.lua"))
        local third = test.not_nil(find_text(texts, "third.lua"))
        test.ok(second.y >= first.y + style.font:get_height(), "The first two child labels overlap")
        test.ok(third.y >= second.y + style.font:get_height(), "The last two child labels overlap")
        local below = find_text(texts, "Beta").y
        if third.y + style.font:get_height() > below then
          test.ok(third.clip_bottom <= below, "Children draw over the next Project")
        end
      end
      for _ = 1, 60 do advance(1 / 30); drawn_texts(view) end
      test.is_nil(view:animation_delay(advance(0)), "The reveal did not finish")
    end)
  end)

  test.it("shimmers the status line of a working Terminal only", function()
    with_clock(true, function(advance)
      local function sidebar(agent_state, step)
        local view = SidebarView(function() end)
        view:set_model({{row_id=1,id=1,path="C:/A",state="ready",window_id=1,
          terminals={{id="s",title="pwsh",state="running",busy=1,agent_state=agent_state,agent_step=step}},
          panes={active=1,visible=1,{id="p",name="pwsh",group=1,
            terminal={session="s",state="running",busy=true}}}}, windows={{id=1,selected_project=1}}}, 1)
        -- Let the rows arrive.
        for _ = 1, 90 do advance(1 / 30); drawn_texts(view) end
        return view
      end
      -- Watches five seconds of frames. Returns the colours of the drawn parts of `line`, and the shortest frame delay.
      local function watch(view, line)
        local colors, shortest = {}, nil
        for _ = 1, 150 do
          with_renderer({draw_text = function(_, text, _, _, color)
            if text ~= "" and line:find(text, 1, true) then
              colors[table.concat(color, ",")] = true
            end
          end}, function() view:draw(400, 800) end)
          local delay = view:animation_delay(advance(0))
          if delay then shortest = math.min(shortest or delay, delay) end
          advance(1 / 30)
        end
        local count = 0
        for _ in pairs(colors) do count = count + 1 end
        return count, shortest
      end
      local count, delay = watch(sidebar("working", "Thinking"), "Thinking")
      test.ok(count > 1, "A working agent's step does not shimmer")
      test.ok(delay and delay <= 1 / 30, "A working agent does not ask for the next frame")
      -- An agent waiting at its prompt keeps its shell busy, but it does not work.
      count, delay = watch(sidebar("idle"), "PowerShell")
      test.equal(count, 1, "An agent at its prompt shimmers")
      test.is_nil(delay, "An agent at its prompt keeps the Sidebar drawing")
    end)
  end)

  test.it("places rows at once when transitions are off", function()
    with_clock(false, function(advance)
      local view = SidebarView(function() end)
      view:set_model({project(2, "Beta")})
      drawn_texts(view)
      local fresh = SidebarView(function() end)
      fresh:set_model({project(1, "Alpha"), project(2, "Beta")})
      local target = text_y(fresh, "Beta")
      view:set_model({project(1, "Alpha"), project(2, "Beta")})
      advance(1 / 60)
      test.equal(text_y(view, "Beta"), target)
    end)
  end)

  test.it("glides the keyboard cursor's highlight to the next row", function()
    with_clock(true, function(advance)
      local view = SidebarView(function() end)
      view:set_model({project(1, "Alpha"), project(2, "Beta")})
      view:on_focus(true)
      -- The cursor's highlight is the only box in the cursor colour while the Sidebar has focus.
      local function highlight_y()
        local y
        with_renderer({draw_rounded_rect = function(_, top, _, _, _, color)
          if color == style.sidebar_cursor then y = top end
        end}, function() view:draw(400, 800) end)
        return test.not_nil(y, "The cursor has no highlight")
      end
      local first = highlight_y()
      view:on_key_pressed("down")
      test.equal(view:get_cursor().project.row_id, 2)
      advance(1 / 60)
      local moving = highlight_y()
      for _ = 1, 60 do advance(1 / 30); highlight_y() end
      local last = highlight_y()
      test.ok(moving > first and moving < last, ("The highlight did not glide: %s to %s, at %s"):format(first, last, moving))
      test.equal(last - first, view:row_y(2) - view:row_y(1))
    end)
  end)
end)

test.describe("Sidebar Project reorder", function()
  local function sidebar()
    local actions, action = recorder()
    local view = SidebarView(action)
    view:set_size(300, 800)
    local function loaded(row_id, name)
      return {row_id=row_id,id=row_id*11,path="C:/" .. name,state="ready",window_id=5,terminals={},
        panes={active=1,{id=name,name=name .. ".lua"}}}
    end
    local model = {{row_id=9,path="C:/User/scratch",scratch=true,state="dormant",terminals={}},
      loaded(1, "A"), loaded(2, "B"), loaded(3, "C"), windows={{id=5,selected_project=11}}}
    view:set_model(model, 5)
    return view, actions, model
  end

  local function order(view)
    local paths = {}
    for _, row in ipairs(view.rows) do
      if row.kind == "project" and row.area == "main" then paths[#paths + 1] = row.project.path end
    end
    return table.concat(paths, ",")
  end

  local function project_y(view, path)
    for index, row in ipairs(view.rows) do
      if row.kind == "project" and row.project.path == path then return view:row_y(index) + row.h / 2 end
    end
    error("no Project " .. path)
  end

  -- Presses on a Project and moves the pointer by `distance`, through the drag threshold first.
  local function drag(view, path, distance)
    local start = project_y(view, path)
    view:on_mouse_pressed("left", 60, start)
    view:on_mouse_moved(60, start + (distance < 0 and -10 or 10))
    view:on_mouse_moved(60, start + distance)
    return start + distance
  end

  test.it("acts on a Project click at its release", function()
    local view, actions = sidebar()
    local y = project_y(view, "C:/B")
    view:on_mouse_pressed("left", 60, y)
    test.same(actions, {}, "The press acted before its release")
    view:on_mouse_released("left", 60, y)
    test.same(actions, {{"request", "select", "C:/B", {action="open_project"}}})
    view:on_mouse_pressed("left", 60, project_y(view, "C:/C"))
    view:on_mouse_released("left", 60, project_y(view, "C:/A"))
    test.equal(#actions, 1, "A release on another row acted")
  end)

  test.it("moves the other Projects out of the way during a drag and asks the shell for the new place", function()
    local view, actions, model = sidebar()
    local step = project_y(view, "C:/B") - project_y(view, "C:/A")
    local y = drag(view, "C:/A", 2 * step)
    test.equal(order(view), "C:/User/scratch,C:/B,C:/C,C:/A", "The other Projects did not make room")
    view:on_mouse_released("left", 60, y)
    test.same(actions, {{"reorder", 1, 3, true}})
    -- The list keeps the new order until the shell reports it.
    view:set_model(model, 5)
    test.equal(order(view), "C:/User/scratch,C:/B,C:/C,C:/A")
    model[2], model[3], model[4] = model[3], model[4], model[2]
    view:set_model(model, 5)
    y = drag(view, "C:/A", -2 * step)
    test.equal(order(view), "C:/User/scratch,C:/A,C:/B,C:/C")
    view:on_mouse_released("left", 60, y)
    test.same(actions[2], {"reorder", 1, 2, false})
  end)

  test.it("sends nothing for a drag that ends at its own place or leaves the Window", function()
    local view, actions = sidebar()
    local step = project_y(view, "C:/B") - project_y(view, "C:/A")
    view:on_mouse_released("left", 60, drag(view, "C:/B", step / 4))
    drag(view, "C:/A", 2 * step)
    view:on_mouse_left()
    test.equal(order(view), "C:/User/scratch,C:/A,C:/B,C:/C")
    test.same(actions, {})
  end)
end)

test.describe("Sidebar Tab Groups", function()
  -- Project A has a Tab, a group with a split and a Terminal, another Tab, and an empty group at the end.
  local function model()
    return {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=5,terminals={{id="s1",title="pwsh",state="running"}},
        panes={active=1,visible=1,
          {id="pane-1",group=1,name="one.lua"},
          {id="pane-2",group=2,name="two.lua",tab_group="work"},
          {id="pane-3",group=2,name="three.lua",tab_group="work"},
          {id="pane-4",group=3,name="pwsh",tab_group="work",terminal={session="s1",state="running"}},
          {id="pane-5",group=4,name="five.lua"},
          tab_groups={{id="work",name="Work",color="green"},{id="idle",name="Idle"}}}},
      {row_id=2,id=12,path="C:/B",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
        {id="pane-8",group=1,name="b.lua"}}},
      windows={{id=5,selected_project=11}},
    }
  end

  local function sidebar(projects, folds)
    local actions, action = recorder()
    local view = SidebarView(action, folds or {})
    view:set_size(300, 800)
    view:set_model(projects or model(), 5)
    return view, actions
  end

  local function listed(view)
    local names = {}
    for _, row in ipairs(view.rows) do
      if row.project and row.project.path == "C:/A" and row.kind ~= "project" then
        names[#names + 1] = string.rep(">", (row.depth or 1) - 1)
          .. (row.tab and row.tab.id or row.tab_group and row.tab_group.name or row.label)
      end
    end
    return table.concat(names, " ")
  end

  local function point(view, name, part)
    for index, row in ipairs(view.rows) do
      if row.tab and row.tab.id == name or row.tab_group and row.tab_group.name == name or row.label == name then
        return view:row_y(index) + row.h * part
      end
    end
    error("no row " .. name)
  end

  -- Drags the row `name` from its middle to `y`. Returns the requests that the drop sent.
  local function drag(view, actions, name, y)
    local first, start = #actions + 1, point(view, name, 0.5)
    view:on_mouse_pressed("left", 60, start)
    view:on_mouse_moved(60, start + 10 * SCALE)
    view:on_mouse_moved(60, y)
    view:on_mouse_released("left", 60, y)
    local sent = {}
    for index = first, #actions do
      local item = actions[index]
      if item[1] == "request" and item[4].action ~= "focus" then sent[#sent + 1] = item[4] end
    end
    return sent
  end

  local function move(id, target) return {{action = "move", pane = id, target = target}} end

  test.it("lists a group's Tabs below its name, and an empty group too", function()
    local view = sidebar()
    test.equal(listed(view), "pane-1 Work >pane-2 >pane-3 >pane-4 pane-5 Idle")
    test.ok(find_text(drawn_texts(view), "Work"))
    -- An empty group keeps its place before the Tab that follows it.
    local projects = model()
    projects[1].panes.tab_groups[2].before = "pane-5"
    test.equal(listed(sidebar(projects)), "pane-1 Work >pane-2 >pane-3 >pane-4 Idle pane-5")
  end)

  test.it("folds on a click and still shows a Tab that needs the user", function()
    local view, actions = sidebar()
    click(view, 60, point(view, "Work", 0.5))
    test.equal(listed(view), "pane-1 Work pane-5 Idle")
    test.same(actions[#actions], {"collapsed", "tab_group:C:/A:work", true})
    local texts = drawn_texts(view)
    test.ok(find_text(texts, "3"), joined(texts))
    local projects = model()
    projects[1].terminals[1].agent_state, projects[1].terminals[1].agent_since = "blocked", os.time() - 60
    view:set_model(projects, 5)
    test.equal(listed(view), "pane-1 Work >pane-4 pane-5 Idle")
  end)

  test.it("highlights a folded group that hides the active Tab", function()
    local projects = model()
    projects[1].panes.active = 3
    local view = sidebar(projects, {["tab_group:C:/A:work"] = true})
    local _, row = row_index(view, function(row) return row.selected end)
    test.equal(row.kind, "tab_group")
  end)

  test.it("keeps a group's Snoozed Tabs in a fold inside the group", function()
    local projects = model()
    projects[1].panes[4].snoozed = true
    local view, actions = sidebar(projects)
    test.equal(listed(view), "pane-1 Work >pane-2 >pane-3 >Snoozed pane-5 Idle")
    click(view, 60, point(view, "Snoozed", 0.5))
    test.equal(listed(view), "pane-1 Work >pane-2 >pane-3 >Snoozed >>pane-4 pane-5 Idle")
    test.same(drag(view, actions, "pane-1", point(view, "Snoozed", 0.5)), move("pane-1", {mode="group", tab_group="work"}))
  end)

  test.it("treats Snoozed Tabs inside a group like its other Tabs, also in a split", function()
    local projects = model()
    for index = 2, 4 do projects[1].panes[index].snoozed = true end
    local view, actions = sidebar(projects, {["snoozed:C:/A:work"] = false})
    test.equal(listed(view), "pane-1 Work >Snoozed >>pane-2 >>pane-3 >>pane-4 pane-5 Idle")
    test.same(drag(view, actions, "pane-4", point(view, "pane-2", 0.5)),
      move("pane-4", {mode="join", anchor="pane-2", side="after"}))
    test.same(drag(view, actions, "pane-3", point(view, "pane-4", 0.95)),
      move("pane-3", {mode="group", anchor="pane-4", side="after"}))
    -- A Tab that is not Snoozed goes into the group, not into the split.
    test.same(drag(view, actions, "pane-1", point(view, "pane-2", 0.5)), move("pane-1", {mode="group", tab_group="work"}))
  end)

  test.it("takes a dragged Tab into a group and out of it", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-1", point(view, "Work", 0.5)), move("pane-1", {mode="group", tab_group="work"}))
    test.same(drag(view, actions, "pane-1", point(view, "Idle", 0.5)), move("pane-1", {mode="group", tab_group="idle"}))
    test.same(drag(view, actions, "pane-1", point(view, "pane-4", 0.2)),
      move("pane-1", {mode="group", anchor="pane-4", side="before"}))
    test.same(drag(view, actions, "pane-4", point(view, "Work", 0.1)),
      move("pane-4", {mode="group", anchor="pane-2", side="before", tab_group=false}))
    -- The gap below a group is outside it.
    test.same(drag(view, actions, "pane-4", point(view, "pane-4", 1) + view:metrics().tab_group_gap / 2),
      move("pane-4", {mode="group", anchor="pane-5", side="before"}))
    test.same(drag(view, actions, "pane-1", point(view, "pane-5", 0.2)),
      move("pane-1", {mode="group", anchor="pane-5", side="before"}))
  end)

  test.it("drags a group as one block between the other Tabs", function()
    local view, actions = sidebar()
    local function moved(anchor, side) return {{action="tab_group", op="move", id="work", anchor=anchor, side=side}} end
    test.same(drag(view, actions, "Work", point(view, "pane-1", 0.2)), moved("pane-1", "before"))
    test.same(drag(view, actions, "Work", point(view, "pane-5", 0.8)), moved("idle", "before"))
    test.same(drag(view, actions, "Work", point(view, "Idle", 0.9)), moved("idle", "after"))
    -- Its own place, and another Project.
    test.same(drag(view, actions, "Work", point(view, "pane-3", 0.5)), {})
    test.same(drag(view, actions, "Work", point(view, "pane-8", 0.5)), {})
    drawn_texts(view)
  end)

  test.it("offers its commands in the Context Menu", function()
    local view, actions = sidebar()
    local function menu(name)
      view:on_mouse_pressed("right", 60, point(view, name, 0.5))
      return actions[#actions][2]
    end
    test.equal(menu_labels(menu("Work")), "Customize Group…|-|New Terminal|New Pi|-|Ungroup")
    test.equal(menu_labels(menu("Idle")), "Customize Group…|-|New Terminal|New Pi|-|Remove Group")
    choose(menu("Work"), "New Pi")
    test.same(actions[#actions][4], {action="perform", command="terminal:open_pi", tab_group="work"})
    choose(menu("pane-1"), "Add to Group", "Work")
    test.same(actions[#actions], {"request", "direct", "C:/A", {action="tab_group", op="add", id="work", tab="pane-1"}})
    choose(menu("pane-1"), "Add to Group", "New Group…")
    test.same(actions[#actions], {"request", "select", "C:/A", {action="tab_group", op="create", tab="pane-1"}})
    choose(menu("pane-2"), "Remove from Group")
    test.same(actions[#actions], {"request", "direct", "C:/A", {action="tab_group", op="leave", tab="pane-2"}})
  end)

  test.it("finds a group by its name", function()
    local view = sidebar()
    view:on_focus(true)
    view:on_text_input("wor")
    test.equal(listed(view), "Work >pane-2 >pane-3 >pane-4")
    view:edit("select_all"); view:on_text_input("three")
    test.equal(listed(view), "Work >pane-3")
  end)

  test.it("folds and leaves a group with the arrow keys", function()
    local view = sidebar()
    view:on_focus(true)
    for _ = 1, 3 do view:on_key_pressed("down") end
    test.equal(view:get_cursor().tab.id, "pane-3")
    view:on_key_pressed("left")
    test.equal(view:get_cursor().kind, "tab_group")
    view:on_key_pressed("left")
    test.equal(listed(view), "pane-1 Work pane-5 Idle")
    view:on_key_pressed("right")
    test.equal(listed(view), "pane-1 Work >pane-2 >pane-3 >pane-4 pane-5 Idle")
  end)
end)

test.describe("Sidebar drag and drop", function()
  -- Project A has a one-Pane group, a two-Pane group, another one-Pane group and a Terminal's group.
  local function model()
    return {
      {row_id=1,id=11,path="C:/A",state="ready",window_id=5,terminals={{id="s1",title="pwsh",state="running"}},
        panes={active=1,visible=1,
          {id="pane-1",group=1,name="one.lua"},
          {id="pane-2",group=2,name="two.lua"},
          {id="pane-3",group=2,name="three.lua"},
          {id="pane-4",group=3,name="four.lua"},
          {id="pane-5",group=4,name="pwsh",terminal={session="s1",state="running"}}}},
      {row_id=2,id=12,path="C:/B",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
        {id="pane-8",group=1,name="b.lua"}}},
      {row_id=3,path="C:/C",state="dormant",exists=true,activity=os.time(),terminals={}},
      windows={{id=5,selected_project=11}},
    }
  end

  local function sidebar(projects)
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false, ["snoozed:C:/A"]=false})
    view:set_size(300, 800)
    view:set_model(projects or model(), 5)
    return view, actions
  end

  -- The model with the Terminal's Pane Snoozed.
  local function snoozed_model()
    local projects = model()
    projects[1].panes[5].snoozed = true
    return projects
  end

  -- A point at `part` of a row's height, from its top.
  local function tab_y(view, id, part)
    for index, row in ipairs(view.rows) do
      if row.kind == "tab" and row.tab.id == id then return view:row_y(index) + row.h * part end
    end
    error("no Tab " .. id)
  end

  local function project_y(view, path)
    for index, row in ipairs(view.rows) do
      if row.kind == "project" and row.project.path == path then return view:row_y(index) + row.h / 2 end
    end
    error("no Project " .. path)
  end

  -- Drags a Tab from its middle and releases it at (x, y). Returns the actions after the press's focus request.
  local function drag(view, actions, id, y, x)
    local first = #actions + 2
    local start = tab_y(view, id, 0.5)
    view:on_mouse_pressed("left", 60, start)
    view:on_mouse_moved(60, start + 10 * SCALE)
    view:on_mouse_moved(x or 60, y)
    view:on_mouse_released("left", x or 60, y)
    return {table.unpack(actions, first)}
  end

  local function move(id, target)
    return {"request", "direct", "C:/A", {action = "move", pane = id, target = target}}
  end

  test.it("moves a Tab dropped between two Tabs into a new Pane Group there", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-4", 0.25)),
      {move("pane-1", {mode = "group", anchor = "pane-4", side = "before"})})
  end)

  test.it("adds a Tab dropped between a Pane Group's Tabs to that group", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-4", tab_y(view, "pane-2", 0.75)),
      {move("pane-4", {mode = "join", anchor = "pane-2", side = "after"})})
  end)

  test.it("places a new Pane Group beside a group at the group's outer edge", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-3", 0.75)),
      {move("pane-1", {mode = "join", anchor = "pane-3", side = "after"})})
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-3", 0.95)),
      {move("pane-1", {mode = "group", anchor = "pane-3", side = "after"})})
  end)

  test.it("places a Tab dropped below a Project's last Tab after it", function()
    local view, actions = sidebar()
    local gap_y = tab_y(view, "pane-5", 1) + view:metrics().project_gap / 2
    test.same(drag(view, actions, "pane-1", gap_y),
      {move("pane-1", {mode = "group", anchor = "pane-5", side = "after"})})
  end)

  test.it("moves a Tab out of its Pane Group into a group of its own", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-3", tab_y(view, "pane-3", 0.95)),
      {move("pane-3", {mode = "group", anchor = "pane-3", side = "after"})})
  end)

  test.it("adds a Tab dropped on another Tab's middle to that Tab's Pane Group", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-4", 0.5)),
      {move("pane-1", {mode = "join", anchor = "pane-4", side = "after"})})
  end)

  test.it("sends nothing for a drop that leaves the layout as it is", function()
    local view, actions = sidebar()
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-1", 0.5)), {}, "Its own row")
    test.same(drag(view, actions, "pane-4", tab_y(view, "pane-3", 0.95)), {}, "After the group before its own")
    test.same(drag(view, actions, "pane-3", tab_y(view, "pane-2", 0.75)), {}, "Its own place in its group")
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-4", 0.5), -20), {}, "A release left of the Sidebar")
  end)

  test.it("keeps a short press a click", function()
    local view, actions = sidebar()
    local y = tab_y(view, "pane-2", 0.5)
    view:on_mouse_pressed("left", 60, y)
    view:on_mouse_moved(62, y + 2)
    view:on_mouse_released("left", 62, y + 2)
    test.same(actions, {{"request", "select", "C:/A", {action = "focus", pane = "pane-2"}}})
  end)

  test.it("continues a drag right of the Sidebar in the Selected Project's work area", function()
    local view, actions = sidebar()
    local function work(phase, x, y)
      return {"request", "pointer", nil, {action = "drag", phase = phase, source = "C:/A", pane = "pane-2"}, x, y}
    end
    local start = tab_y(view, "pane-2", 0.5)
    view:on_mouse_pressed("left", 60, start)
    view:on_mouse_moved(60, start + 10)
    view:on_mouse_moved(400, 200)
    view:on_mouse_moved(60, 210)
    view:on_mouse_moved(450, 220)
    view:on_mouse_released("left", 450, 220)
    test.same({table.unpack(actions, 2)},
      {work("move", 400, 200), work("leave", 60, 210), work("move", 450, 220), work("drop", 450, 220)})
  end)

  test.it("ends a work-area drag when the pointer leaves the Window", function()
    local view, actions = sidebar()
    local start = tab_y(view, "pane-2", 0.5)
    view:on_mouse_pressed("left", 60, start)
    view:on_mouse_moved(60, start + 10)
    view:on_mouse_moved(400, 200)
    view:on_mouse_left()
    test.same(actions[#actions][4], {action = "drag", phase = "leave", source = "C:/A", pane = "pane-2"})
  end)

  test.it("asks the source Project to move a Tab dropped on another Project", function()
    local view, actions = sidebar()
    for _, path in ipairs({"C:/B", "C:/C"}) do
      local sent = drag(view, actions, "pane-1", project_y(view, path))
      test.equal(#sent, 1)
      local route, from, request = sent[1][2], sent[1][3], sent[1][4]
      test.same({route, from, request.action, request.pane, request.to}, {"direct", "C:/A", "export", "pane-1", path})
      test.same(request.target, {mode = "group"})
      test.equal(type(request.transfer), "string")
    end
  end)

  test.it("places a Tab moved to another Project beside that Project's Tabs", function()
    local view, actions = sidebar()
    local sent = drag(view, actions, "pane-1", tab_y(view, "pane-8", 0.5))
    test.equal(sent[1][4].to, "C:/B")
    test.same(sent[1][4].target, {mode = "join", anchor = "pane-8", side = "after"})
  end)

  test.it("asks the source Project to move a Terminal's Tab dropped on another Project", function()
    local view, actions = sidebar()
    local sent = drag(view, actions, "pane-5", project_y(view, "C:/B"))
    test.equal(#sent, 1)
    test.same({sent[1][3], sent[1][4].action, sent[1][4].pane, sent[1][4].to}, {"C:/A", "export", "pane-5", "C:/B"})
    test.same(drag(view, actions, "pane-5", tab_y(view, "pane-1", 0.25)),
      {move("pane-5", {mode = "group", anchor = "pane-1", side = "before"})})
  end)

  test.it("places a Tab dropped on the Snoozed fold after the Project's other Tabs", function()
    local view, actions = sidebar(snoozed_model())
    local fold_y
    for index, row in ipairs(view.rows) do
      if row.label == "Snoozed" then fold_y = view:row_y(index) + row.h / 2 end
    end
    local after_last = {move("pane-1", {mode = "group", anchor = "pane-4", side = "after"})}
    test.same(drag(view, actions, "pane-1", fold_y), after_last, "The fold's header")
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-5", 0.1)), after_last, "Above a Snoozed Tab")
    test.same(drag(view, actions, "pane-1", tab_y(view, "pane-5", 0.5)), after_last, "A Snoozed Tab's middle")
    local gap_y = tab_y(view, "pane-5", 1) + view:metrics().project_gap / 2
    test.same(drag(view, actions, "pane-1", gap_y), after_last, "Below the fold")
  end)

  test.it("reorders Snoozed Tabs inside their fold and keeps their Snoozes", function()
    local projects = snoozed_model()
    local panes = projects[1].panes
    -- The fold skips the Tab between its first two Tabs.
    panes[6] = {id="pane-6",group=5,name="six.lua"}
    panes[7] = {id="pane-7",group=6,name="pwsh",snoozed=true,terminal={session="s7",state="running"}}
    panes[8] = {id="pane-9",group=7,name="pwsh",snoozed=true,terminal={session="s9",state="running"}}
    local view, actions = sidebar(projects)
    local before_first = {move("pane-9", {mode = "group", anchor = "pane-5", side = "before"})}
    test.same(drag(view, actions, "pane-9", tab_y(view, "pane-5", 0.1)), before_first, "Above the first")
    test.same(drag(view, actions, "pane-9", tab_y(view, "pane-5", 0.9)),
      {move("pane-9", {mode = "group", anchor = "pane-5", side = "after"})}, "Below the first")
    test.same(drag(view, actions, "pane-9", tab_y(view, "pane-5", 0.5)),
      {move("pane-9", {mode = "join", anchor = "pane-5", side = "after"})}, "The first's middle")
    local gap_y = tab_y(view, "pane-9", 1) + view:metrics().project_gap / 2
    test.same(drag(view, actions, "pane-5", gap_y),
      {move("pane-5", {mode = "group", anchor = "pane-9", side = "after"})}, "Below the fold")
    test.same(drag(view, actions, "pane-5", tab_y(view, "pane-5", 0.9)), {}, "Its own row")
    test.same(drag(view, actions, "pane-5", tab_y(view, "pane-7", 0.2)), {}, "Before the Tab after its own")
    test.same(drag(view, actions, "pane-7", tab_y(view, "pane-5", 0.8)), {}, "After the Tab before its own")
  end)

  test.it("treats Tabs in a Snoozed Pane Group like Tabs in any other Pane Group", function()
    local projects = snoozed_model()
    local panes = projects[1].panes
    panes[6] = {id="pane-6",group=4,name="pwsh",snoozed=true,terminal={session="s6",state="running"}}
    panes[7] = {id="pane-7",group=5,name="pwsh",snoozed=true,terminal={session="s7",state="running"}}
    local view, actions = sidebar(projects)
    test.same(drag(view, actions, "pane-7", tab_y(view, "pane-5", 0.9)),
      {move("pane-7", {mode = "join", anchor = "pane-5", side = "after"})}, "Between the group's Tabs")
    test.same(drag(view, actions, "pane-7", tab_y(view, "pane-5", 0.05)),
      {move("pane-7", {mode = "group", anchor = "pane-5", side = "before"})}, "The group's outer edge")
    test.same(drag(view, actions, "pane-6", tab_y(view, "pane-6", 0.95)),
      {move("pane-6", {mode = "group", anchor = "pane-6", side = "after"})}, "Out of its group")
    test.same(drag(view, actions, "pane-6", tab_y(view, "pane-5", 0.9)), {}, "Its own place in its group")
    test.same(drag(view, actions, "pane-7", tab_y(view, "pane-6", 0.95)), {}, "After the group before its own")
  end)

  test.it("ends the Snooze of a Snoozed Tab dropped among the other Tabs", function()
    local view, actions = sidebar(snoozed_model())
    test.same(drag(view, actions, "pane-5", tab_y(view, "pane-4", 0.95)), {
      {"snooze", "s1"},
      {"request", "direct", "C:/A", {action = "unsnooze", pane = "pane-5"}},
      move("pane-5", {mode = "group", anchor = "pane-4", side = "after"}),
    })
  end)

  test.it("ends the Snooze of a Snoozed Tab dropped on the work area before the drop", function()
    local view, actions = sidebar(snoozed_model())
    test.same(drag(view, actions, "pane-5", 220, 450), {
      {"request", "pointer", nil, {action = "drag", phase = "move", source = "C:/A", pane = "pane-5"}, 450, 220},
      {"snooze", "s1"},
      {"request", "direct", "C:/A", {action = "unsnooze", pane = "pane-5"}},
      {"request", "pointer", nil, {action = "drag", phase = "drop", source = "C:/A", pane = "pane-5"}, 450, 220},
    })
  end)

  test.it("scrolls the list while a dragged Tab waits near its edge", function()
    local panes = {active=1,visible=1}
    for i = 1, 60 do panes[i] = {id="pane-" .. i,group=i,name="file" .. i .. ".lua"} end
    local view, actions = sidebar({{row_id=1,id=11,path="C:/A",state="ready",terminals={},panes=panes},
      windows={{id=5,selected_project=11}}})
    view:set_size(300, 400)
    local old_time, time = system.get_time, 100
    system.get_time = function() return time end
    local ok, err = pcall(function()
      with_renderer({}, function() view:draw(300, 400) end)
      local edge = 398
      local _, before = view:row_at(edge)
      local start = tab_y(view, "pane-1", 0.5)
      view:on_mouse_pressed("left", 60, start)
      view:on_mouse_moved(60, start + 10 * SCALE)
      view:on_mouse_moved(60, edge)
      for _ = 1, 10 do
        time = time + 1 / 30
        with_renderer({}, function() view:draw(300, 400) end)
      end
      local row, after = view:row_at(edge)
      test.ok(after > before, "The list did not scroll")
      view:on_mouse_released("left", 60, edge)
      test.equal(actions[#actions][4].target.anchor, row.tab.id)
    end)
    system.get_time = old_time
    if not ok then error(err, 0) end
  end)
end)

test.describe("Sidebar drops from other applications", function()
  local function sidebar()
    local actions, action = recorder()
    local view = SidebarView(action, {["group:week"]=false})
    view:set_size(300, 800)
    view:set_model({{row_id=1,id=11,path="C:/A",state="ready",window_id=5,terminals={},panes={active=1,visible=1,
      {id="pane-1",group=1,name="one.lua"},{id="pane-2",group=2,name="two.lua"}}},
      {row_id=3,path="C:/C",state="dormant",exists=true,activity=os.time(),terminals={}},
      windows={{id=5,selected_project=11}}}, 5)
    return view, actions
  end

  local function point(view, kind, id, part)
    for index, row in ipairs(view.rows) do
      if row.kind == kind and (row.tab and row.tab.id or row.project.path) == id then
        return view:row_y(index) + row.h * part
      end
    end
    error("no row " .. id)
  end

  test.it("opens files dropped between Tabs in a new Pane Group there", function()
    local view, actions = sidebar()
    view:on_drop_begin()
    local y = point(view, "tab", "pane-2", 0.25)
    view:on_file_dropped("C:/notes/a.md", 60, y)
    view:on_file_dropped("C:/notes/b.png", 60, y)
    test.ok(view:on_drop_complete())
    test.same(actions, {{"request", "select", "C:/A", {action = "open", files = {"C:/notes/a.md", "C:/notes/b.png"},
      target = {mode = "group", anchor = "pane-2", side = "before"}}}})
  end)

  test.it("gives text dropped on a Tab's middle to its Pane", function()
    local view, actions = sidebar()
    view:on_drop_begin()
    view:on_text_dropped("one\r\ntwo", 60, point(view, "tab", "pane-1", 0.5))
    view:on_drop_complete()
    test.same(actions, {{"request", "select", "C:/A", {action = "drop", pane = "pane-1", text = "one\ntwo"}}})
  end)

  test.it("opens a drop on a Project's row in that Project, also when it is unloaded", function()
    local view, actions = sidebar()
    view:on_drop_begin()
    view:on_file_dropped("C:/notes/a.md", 60, point(view, "project", "C:/C", 0.5))
    view:on_drop_complete()
    test.same(actions, {{"request", "select", "C:/C", {action = "open", files = {"C:/notes/a.md"},
      target = {mode = "group"}}}})
  end)

  test.it("ignores a drop that moved out of the Sidebar", function()
    local view, actions = sidebar()
    view:on_drop_begin()
    view:on_drop_moved(60, point(view, "tab", "pane-1", 0.5))
    view:on_drop_moved(-1, -1)
    test.ok(not view:on_drop_complete())
    test.same(actions, {})
  end)
end)

test.describe("Sidebar scrolling", function()
  local config = require "core.config"
  local style = require "core.style"
  local now = os.time()

  -- Project P in Window 7: the Terminal "asks" waits for an answer, then 40 files, then the Terminal "done" has an
  -- Unread Result. `active` is the active Pane's index.
  local function model(active)
    local records = {
      {id="asks",title="asks",state="running",activity=now,agent_state="blocked",agent_since=now - 60},
      {id="done",title="done",state="running",activity=now,agent_state="done",agent_since=now - 60},
    }
    local panes = {active=active or 2,{id="asks",name="asks",terminal={session="asks",state="running"}}}
    for index = 1, 40 do panes[#panes + 1] = {id="file-" .. index,name="file " .. index .. ".lua"} end
    panes[#panes + 1] = {id="done",name="done",terminal={session="done",state="running"}}
    -- Project Q is collapsed, and its agent asks a question.
    local question = {id="q-asks",title="q-asks",state="running",activity=now,agent_state="blocked",
      agent_since=now - 60}
    return {{id=1,row_id=1,path="C:/P",state="ready",window_id=7,terminals=records,panes=panes},
      {id=2,row_id=2,path="C:/Q",state="ready",window_id=7,terminals={question},panes={active=1,
        {id="q-asks",name="q-asks",terminal={session="q-asks",state="running"}}}},
      windows={{id=7,selected_project=1}}}
  end

  local function sidebar(active)
    local view = SidebarView(function() end, {["project:C:/Q"]=true}, {})
    view:set_size(300, 400)
    view:set_model(model(active), 7)
    return view
  end

  local function tab_index(view, id)
    return row_index(view, function(row) return row.kind == "tab" and row.tab.id == id end)
  end

  local function visible(view, index)
    local y = view:row_y(index)
    return y >= view:list_top() and y + view.rows[index].h <= view:main_bottom()
  end

  test.it("keeps the user's scroll when the model refreshes, also while the Sidebar has the keyboard", function()
    local view = sidebar()
    view:on_focus(true)
    view:on_mouse_wheel(-10, 400, 200)
    local first = tab_index(view, "file-1")
    local y = view:row_y(first)
    test.ok(not visible(view, first), "The wheel did not scroll the list")
    view:set_model(model(), 7)
    test.equal(view:row_y(first), y, "A model refresh scrolled back to the cursor")
  end)

  test.it("scrolls several rows for each wheel notch", function()
    local view = sidebar()
    local first = tab_index(view, "file-1")
    local y = view:row_y(first)
    view:on_mouse_wheel(-1, 400, 200)
    test.ok(y - view:row_y(first) > 2 * view.rows[first].h, "One notch scrolled two rows or less")
  end)

  -- Project P with 60 Terminals, so the list scrolls far.
  local function long_sidebar()
    local records, panes = {}, {active=1}
    for index = 1, 60 do
      local id = "t-" .. index
      records[index] = {id=id,title=id,state="running",activity=now}
      panes[index] = {id=id,name=id,terminal={session=id,state="running"}}
    end
    local view = SidebarView(function() end, {}, {})
    view:set_size(300, 400)
    view:set_model({{id=1,row_id=1,path="C:/P",state="ready",window_id=7,terminals=records,panes=panes},
      windows={{id=7,selected_project=1}}}, 7)
    return view
  end

  -- Draws the view at each wheel event and at 120 frames per second, and returns the drawn scroll after each frame.
  -- `events` lists {seconds, notches}. The view was idle for a long time before the first event.
  local function wheel_frames(view, events, seconds)
    local get_time, transitions, time = system.get_time, config.transitions, 100
    system.get_time, config.transitions = function() return time end, true
    local shown = {}
    local ok, err = pcall(function()
      with_renderer({}, function() view:draw(300, 400) end)
      time = time + 10
      local next_event, clock = 1, 0
      while clock < seconds do
        local event = events[next_event]
        if event and event[1] <= clock + 1 / 120 then
          clock, next_event = event[1], next_event + 1
          view:on_mouse_wheel(event[2], 400, 200)
        else
          clock = clock + 1 / 120
        end
        time = 110 + clock
        with_renderer({}, function() view:draw(300, 400) end)
        shown[#shown + 1] = view.shown.scroll
      end
    end)
    system.get_time, config.transitions = get_time, transitions
    if not ok then error(err, 0) end
    return shown
  end

  test.it("starts a wheel scroll gently after the Sidebar was idle", function()
    local shown = wheel_frames(long_sidebar(), {{0.001, -1}}, 0.05)
    test.ok(shown[1] - 0 <= shown[2] - shown[1],
      string.format("The first frame moved %.1f px, more than the next frame's %.1f px", shown[1], shown[2] - shown[1]))
  end)

  test.it("slows down before it turns when fast wheel notches change direction", function()
    local events = {}
    for index = 1, 4 do events[#events + 1] = {index * 0.01, -1} end
    for index = 5, 8 do events[#events + 1] = {index * 0.01, 1} end
    local view = long_sidebar()
    local shown = wheel_frames(view, events, 1)
    local steps, fastest, turned = {}, 0, false
    for index = 2, #shown do
      steps[#steps + 1] = shown[index] - shown[index - 1]
      fastest = math.max(fastest, math.abs(steps[#steps]))
    end
    for index = 2, #steps do
      local before, step = steps[index - 1], steps[index]
      if before > 0 and step < 0 then
        turned = true
        test.ok(before <= fastest / 4 and -step <= fastest / 4,
          string.format("Frame %d turned at speed: %.1f px after %.1f px, fastest %.1f px", index, step, before, fastest))
      end
    end
    test.ok(turned, "The list did not turn")
    test.equal(view.shown.scroll, view.scroll, "The list did not settle at the wheel's target")
  end)

  test.it("turns from the drawn position when a notch goes against fast notches", function()
    local events = {}
    for index = 1, 4 do events[#events + 1] = {index * 0.01, -1} end
    events[#events + 1] = {0.05, 1}
    local view = long_sidebar()
    local furthest = 0
    for _, y in ipairs(wheel_frames(view, events, 1)) do furthest = math.max(furthest, y) end
    test.ok(view.scroll < furthest, string.format("The list rests at %.1f px, not above its furthest drawn %.1f px",
      view.scroll, furthest))
  end)

  test.it("scrolls a newly selected Tab into view once", function()
    local view = sidebar()
    view:set_model(model(30), 7)
    local selected = tab_index(view, "file-29")
    test.ok(visible(view, selected), "The newly selected Tab is not visible")
    view:on_mouse_wheel(20, 400, 200)
    local y = view:row_y(selected)
    view:set_model(model(30), 7)
    test.equal(view:row_y(selected), y, "The same selection scrolled the list again")
  end)

  test.it("keeps the hover highlight under the pointer while the list scrolls", function()
    local saved = config.transitions
    config.transitions = true
    local ok, err = pcall(function()
      local function scrolled()
        local view = sidebar()
        view:on_mouse_wheel(-10, 400, 200)
        with_renderer({}, function() view:draw(300, 400) end)
        for _ = 1, 60 do view:step(1 / 60) end
        return view
      end
      -- The pointer rests on a row before and after the focus scroll, not in the space between rows.
      local view, focused = scrolled(), scrolled()
      focused:on_focus(true)
      local pointer
      for y = 150, 300 do
        if not pointer and view:row_at(y) and focused:row_at(y) then pointer = y end
      end
      test.not_nil(pointer, "No row under the middle of the list")
      view:on_mouse_moved(100, pointer)
      for _ = 1, 60 do view:step(1 / 60) end
      -- The keyboard focus scrolls to the current Tab.
      view:on_focus(true)
      for frame = 1, 20 do
        local hover
        with_renderer({draw_rounded_rect = function(_, y, _, h, _, color)
          if color[1] == style.sidebar_hover[1] and color[4] == style.sidebar_hover[4] then hover = {y, h} end
        end}, function() view:draw(300, 400) end)
        view:step(1 / 60)
        test.not_nil(hover, "No hover highlight in frame " .. frame)
        test.ok(hover[1] <= pointer and pointer < hover[1] + hover[2] + 2,
          string.format("Frame %d drew the hover highlight at %d, away from the pointer", frame, hover[1]))
      end
    end)
    config.transitions = saved
    if not ok then error(err, 0) end
  end)

  test.it("shows off-view Terminals that need the user at the list's edge, and scrolls to them on a click", function()
    local view = sidebar()
    local function pill(edge)
      for _, item in ipairs(view:offscreen_attention()) do
        if item.area == "main" and item.edge == edge then return item end
      end
    end
    test.is_nil(pill("top"))
    -- The collapsed Project's question counts once, and it gives the pill its colour.
    local below = test.not_nil(pill("bottom"))
    test.equal(below.count, 2)
    test.equal(below.kind, "blocked")
    view:on_mouse_left()
    test.ok(view:on_mouse_moved(below.x + below.w / 2, below.y + below.h / 2, view.view_h),
      "Entering an Attention Pill did not request a redraw")
    test.equal(view:pointer_cursor(), "hand")
    test.ok(view:on_mouse_left(), "Leaving an Attention Pill did not request a redraw")
    click(view, below.x + below.w / 2, below.y + below.h / 2)
    test.ok(visible(view, tab_index(view, "done")), "The click did not scroll to the nearest Terminal")
    local above = test.not_nil(pill("top"))
    test.equal(above.count, 1)
    test.equal(above.kind, "blocked")
  end)
end)

test.describe("Sidebar notice of a controlled PC", function()
  test.it("shows above the Projects, opens the invites, and leaves with the access", function()
    local actions = {}
    local view = SidebarView(function(...) actions[#actions + 1] = {...} end)
    view:set_size(240, 600)
    view:set_model({{row_id = 1, id = 11, path = "C:/work", window_id = 1, exists = true, state = "loaded",
      activity = os.time(), terminals = {}}, windows = {{id = 1, selected_project = 11}}}, 1)
    local plain = view:list_top()
    test.ok(view:set_helper("PC-035"))
    test.not_ok(view:set_helper("PC-035"))
    local m = view:metrics()
    test.ok(view:list_top() > plain)
    view:on_mouse_pressed("left", 40, m.notice_y + 2)
    local action = test.not_nil(actions[#actions])
    test.same(action, {"request", "select", "C:/work", {action = "perform", command = "machine:invites"}})
    test.ok(require("core.command").map["machine:invites"])
    local texts = {}
    with_renderer({draw_text = function(_, label, x) texts[#texts + 1] = label; return x + 10 end},
      function() view:draw(240, 600) end)
    test.contains(table.concat(texts, "\n"), "PC-035 controls this PC")
    test.ok(view:set_helper(nil))
    test.equal(view:list_top(), plain)
    test.not_ok(view:in_notice(40, m.notice_y + 2))
  end)
end)

test.describe("Sidebar Git information", function()
  local now = os.time()
  local HOUR = 60 * 60

  -- Two loaded Projects. The first has a Pi in a worktree, and branches with commits, with lines and with only files.
  local function model(state)
    local pi = {id="a",title="wt:side \u{03C0} - Fix export",cwd="C:/P",state="running",busy=0,activity=now,
      agent_state="idle",agent_app="pi",agent_since=now}
    return {
      {row_id=1,id=1,path="C:/Shop",state=state or "ready",window_id=1,exists=true,activity=now,terminals={pi},
        panes={active=1,visible=1,
          {id="pane-1",group=1,name="init.lua"},
          {id="pane-2",group=2,name=pi.title,branch="side",terminal={session="a",state="running",busy=false}},
          git={root={branch="master",added=276,removed=5,time=now-16*HOUR},sessions={a={branch="side"}},branches={
            {branch="side",ahead=2,time=now-2*DAY},
            {branch="fix/ledger-totals",ahead=0,added=670,removed=1,time=now-9*DAY},
            {branch="icons",ahead=0,files=3,time=now-3*DAY},
            {branch="first-try",ahead=1,time=now-60*DAY,old=true},
            {branch="second-try",ahead=1,time=now-90*DAY,old=true}}}}},
      {row_id=2,id=2,path="C:/Notes",state="ready",window_id=1,exists=true,activity=now,terminals={},
        panes={active=1,visible=1,{id="pane-1",group=1,name="notes.md"},
          git={root={branch="main",time=now-14*DAY},branches={},sessions={}}}},
      windows={{id=1,selected_project=1}}}
  end

  local function sidebar(width, state, collapsed, change)
    local actions, action = recorder()
    local view = SidebarView(action, collapsed)
    local data = model(state)
    if change then change(data[1].panes) end
    view:set_size(width, 900)
    view:set_model(data, 1)
    return view, actions
  end

  local function one(texts, label)
    return test.not_nil(find_text(texts, label), "No " .. label .. " in " .. joined(texts))
  end

  -- The rows below the first Project: "master: pane-1", with ">" before an indented row.
  local function listed(view)
    local names = {}
    for _, row in ipairs(view.rows) do
      if row.project and row.project.path == "C:/Shop" and row.kind ~= "project" then
        names[#names + 1] = string.rep(">", (row.depth or 1) - 1) .. (row.tab and row.tab.id
          or row.tab_group and "[" .. row.tab_group.name .. "]" or row.line and row.line.label or row.label)
      end
    end
    return table.concat(names, " ")
  end

  test.it("shows each branch above the Tabs that work on it, and then the branches without Tabs", function()
    test.equal(listed(sidebar(460)), "master >pane-1 side >pane-2 fix/ledger-totals icons Older")
    local view = sidebar(460)
    local texts = drawn_texts(view, 460, 900)
    local name, master, side = one(texts, "Shop"), one(texts, "master"), one(texts, "side")
    test.ok(master.y > name.y + 8, "The branch is not inside the Project")
    test.ok(master.y < one(texts, "init.lua").y and one(texts, "init.lua").y < side.y)
    test.equal(side.x, master.x)
    test.ok(one(texts, "init.lua").x > one(drawn_texts(sidebar(460, nil, nil, function(panes) panes.git = nil end),
      460, 900), "init.lua").x, "The Tab is not inside its branch")
    local edge
    for branch, labels in pairs {master = {"+276", "−5", "16h"}, side = {"↑2", "2d"}, icons = {"3 files", "3d"},
      ["fix/ledger-totals"] = {"+670", "−1", "1w"}} do
      local previous = one(texts, branch)
      for _, label in ipairs(labels) do
        local item = one(texts, label)
        test.equal(item.y, previous.y, label .. " is not on the line of " .. branch)
        test.ok(item.x > previous.right, label .. " covers the text before it")
        previous = item
      end
      edge = edge or previous.right
      test.ok(math.abs(previous.right - edge) < 1, "The ages do not end at one edge")
    end
    test.is_nil(find_text(texts, "↑0"))
    test.is_nil(find_text(texts, "first-try"), "An old branch shows")
    one(texts, "2w")
  end)

  -- The position of the branch row `name`.
  local function branch_y(view, name)
    return view:row_y(test.not_nil(row_index(view, function(row) return row.line and row.line.label == name end), name))
      + 4
  end

  test.it("nests the old branches in a group of their own", function()
    local view, actions = sidebar(460)
    -- A branch without Tabs has nothing to fold. It opens its work.
    view:on_mouse_moved(200, branch_y(view, "icons"))
    test.equal(view:pointer_cursor(), "hand")
    click(view, 200, branch_y(view, "icons"))
    test.same(actions, {{"request", "select", "C:/Shop", {action="perform", command="git:open_checkout_diff", branch="icons"}}})
    test.is_nil(find_text(drawn_texts(view, 460, 900), "first-try"))
    view:on_mouse_moved(200, branch_y(view, "Older"))
    test.equal(view:pointer_cursor(), "hand")
    click(view, 200, branch_y(view, "Older"))
    test.equal(actions[#actions][1], "collapsed")
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older >first-try >second-try")
    local texts = drawn_texts(view, 460, 900)
    test.ok(one(texts, "first-try").x > one(texts, "icons").x, "An old branch is not inside its group")
    click(view, 200, branch_y(view, "Older"))
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older")
  end)

  test.it("folds a branch and still shows a Tab that needs the user and the active Tab's place", function()
    local view = sidebar(460)
    click(view, 200, branch_y(view, "master"))
    test.equal(listed(view), "master side >pane-2 fix/ledger-totals icons Older")
    local row = view.rows[row_index(view, function(row) return row.selected end)]
    test.equal(row.line.label, "master")
    one(drawn_texts(view, 460, 900), "1")
    click(view, 200, branch_y(view, "side"))
    test.equal(listed(view), "master side fix/ledger-totals icons Older")
    local data = model()
    data[1].terminals[1].agent_state, data[1].terminals[1].agent_message = "blocked", "Continue?"
    view:set_model(data, 1)
    test.equal(listed(view), "master side >pane-2 fix/ledger-totals icons Older")
    click(view, 200, branch_y(view, "side"))
    click(view, 200, branch_y(view, "master"))
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older")
  end)

  test.it("folds and leaves the groups with the keyboard and stops on each branch", function()
    local view = sidebar(460)
    local function at() local row = view:get_cursor(); return row.line and row.line.label or row.tab and row.tab.id or row.kind end
    local function press(...) for _, key in ipairs {...} do view:on_key_pressed(key) end; return at() end
    view:on_focus(true)
    test.equal(press("home", "down"), "master")
    test.equal(press("down"), "pane-1")
    test.equal(press("left"), "master")
    test.equal(press("left"), "master")
    test.equal(listed(view), "master side >pane-2 fix/ledger-totals icons Older")
    test.equal(press("left"), "project")
    test.equal(press("down", "right", "right"), "pane-1")
    test.equal(press("down", "down", "down"), "fix/ledger-totals")
    test.equal(press("left"), "project")
    test.equal(press("home", "down", "down", "down", "down", "down", "down", "down"), "Older")
    test.equal(press("return"), "Older")
    test.equal(press("down", "down"), "second-try")
    test.equal(press("left"), "Older")
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older >first-try >second-try")
  end)

  test.it("takes a drag of each row over the whole list", function()
    local function build()
      local open = {["branch:C:/Shop:/older"] = false, ["snoozed:C:/Shop"] = false, ["snoozed:C:/Shop:work"] = false}
      return sidebar(460, nil, open, function(panes)
        panes[1].group, panes[2].group = 1, 1
        panes[#panes + 1] = {id="pane-3",group=2,name="split.lua",branch="side"}
        panes[#panes + 1] = {id="pane-4",group=3,name="old.lua",branch="first-try"}
        panes[#panes + 1] = {id="pane-5",group=4,name="grouped.lua",tab_group="work"}
        panes[#panes + 1] = {id="pane-6",group=5,name="hidden.lua",tab_group="work",snoozed=true}
        panes[#panes + 1] = {id="pane-7",group=6,name="later.lua",snoozed=true}
        panes.tab_groups = {{id="work",name="work"},{id="none",name="none"}}
      end)
    end
    local rows = {}
    for index, row in ipairs(build().rows) do rows[index] = row.id_key end
    test.ok(listed(build()):find("Older >second-try", 1, true), listed(build()))
    test.ok(listed(build()):find("pane-7", 1, true), listed(build()))
    for _, key in ipairs(rows) do
      local view = build()
      local row, index = view:row_by_key(key)
      local x, start = 200, view:row_y(index) + row.h / 2
      view:on_mouse_pressed("left", x, start)
      for y = 0, 900, 3 do view:on_mouse_moved(x, y) end
      view:on_mouse_released("left", -10, -10)
    end
    -- A drop from another application.
    local view = build()
    for y = 0, 900, 3 do view:drop_target_at(200, y) end
    -- Old branches take a Tab to its own branch.
    local target = test.not_nil(view:drop_target_at(200, branch_y(view, "Older"), (view:row_by_key("tab:C:/Shop:pane-5"))))
    test.equal(target.place.mode, "group")
  end)

  test.it("shows the Snoozed Tabs as a group like the others", function()
    local view = sidebar(460, nil, nil, function(panes)
      panes[#panes + 1] = {id="pane-9",group=9,name="later.md",snoozed=true}
    end)
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older Snoozed")
    local texts = drawn_texts(view, 460, 900)
    local older, snoozed = one(texts, "Older"), one(texts, "Snoozed")
    test.equal(snoozed.x, older.x)
    test.ok(math.abs(snoozed.y - older.y - (older.y - one(texts, "icons").y)) < 1, "Snoozed is apart from the groups")
    click(view, 200, branch_y(view, "Snoozed"))
    test.equal(listed(view), "master >pane-1 side >pane-2 fix/ledger-totals icons Older Snoozed >pane-9")
    view:on_focus(true)
    while view:get_cursor().tab == nil or view:get_cursor().tab.id ~= "pane-9" do view:on_key_pressed("down") end
    view:on_key_pressed("left")
    test.equal(view:get_cursor().label, "Snoozed")
  end)

  test.it("offers the Project's folder commands on each branch", function()
    local view, actions = sidebar(460)
    local function menu(name)
      view:on_mouse_pressed("right", 60, branch_y(view, name))
      local action = actions[#actions]
      return action and action[1] == "menu" and action[2] or nil
    end
    test.equal(menu_labels(menu("side")),
      "New Terminal|New Pi|New File Tree|Unload All Terminals|-|Open Diff|-|Copy Path|Show in File Explorer")
    test.equal(menu_labels(menu("icons")), "New Terminal|New Pi|New File Tree|-|Open Diff|-|Copy Path|Show in File Explorer")
    test.equal(menu_labels(menu("master")),
      "New Terminal|New Pi|New Empty Text Editor|New File Tree|-|Local Changes|-|Copy Path|Show in File Explorer")
    choose(menu("side"), "New Pi")
    test.same(actions[#actions], {"request", "select", "C:/Shop", {action="perform", command="terminal:open_pi", branch="side"}})
    choose(menu("side"), "Unload All Terminals")
    test.same(actions[#actions], {"request", "direct", "C:/Shop", {action="unload_terminals", branch="side"}})
    choose(menu("icons"), "Copy Path")
    test.same(actions[#actions], {"request", "direct", "C:/Shop", {action="perform", command="git:copy_checkout_path", branch="icons"}})
    choose(menu("master"), "Local Changes")
    test.same(actions[#actions],
      {"request", "select", "C:/Shop", {action="perform", command="git:open_checkout_diff", branch="/main"}})
    -- The group of old branches has no folder.
    local before = #actions
    view:on_mouse_pressed("right", 60, branch_y(view, "Older"))
    test.equal(#actions, before)
  end)

  test.it("stays inside a narrow Sidebar", function()
    for _, width in ipairs {460, 380, 330, 270, 220} do
      local texts = drawn_texts(sidebar(width), width, 900)
      for _, item in ipairs(texts) do test.ok(item.right <= width, width .. ": " .. item.text) end
      one(texts, "master")
      one(texts, "+276")
    end
  end)

  test.it("puts Tab Groups after the branches, and a split under the branch of its first Tab", function()
    local data = model()
    local panes = data[1].panes
    panes[1].branch, panes[1].terminal = nil, nil
    table.insert(panes, 3, {id="pane-3",group=2,name="notes.md"})
    table.insert(panes, 1, {id="pane-4",group=4,name="plan.md",tab_group="work"})
    panes.tab_groups = {{id="empty",name="Empty",before="pane-1"},{id="work",name="Work"}}
    panes.git.sessions = {}
    local view = SidebarView(function() end)
    view:set_size(460, 900)
    view:set_model(data, 1)
    test.equal(listed(view),
      "master >pane-1 side >pane-2 >pane-3 fix/ledger-totals icons Older [Work] >pane-4 [Empty]")
    drawn_texts(view, 460, 900)
  end)

  test.it("names a Pi's branch only where its row is not under that branch", function()
    local function tag(change)
      local data = model()
      change(data[1].panes)
      local view = SidebarView(function() end)
      view:set_size(460, 900)
      view:set_model(data, 1)
      drawn_texts(view, 460, 900)
      local row = view.rows[row_index(view, function(row) return row.tab and row.tab.id == "pane-2" end)]
      return row.branch and row.branch.branch
    end
    test.is_nil(tag(function() end))
    test.equal(tag(function(panes) panes[2].group = 1 end), "side")
    test.equal(tag(function(panes) panes[2].tab_group, panes.tab_groups = "work", {{id="work",name="Work"}} end), "side")
    -- A Pi on the main branch in a split below another branch.
    test.equal(tag(function(panes)
      panes[1].branch, panes[1].group, panes[2].branch, panes.git.sessions = "side", 2, nil, {}
    end), "master")
  end)

  test.it("puts a dragged Tab only in its own branch", function()
    local data = model()
    local panes = data[1].panes
    table.insert(panes, 2, {id="pane-3",group=3,name="notes.md"})
    panes[#panes + 1] = {id="pane-4",group=4,name="plan.md",tab_group="work"}
    panes[#panes + 1] = {id="pane-5",group=5,name="pi",branch="side",tab_group="work"}
    panes[#panes].terminal = {session="b",state="running"}
    panes.tab_groups = {{id="work",name="Work"}}
    local function drop(source, name, part)
      local actions, action = recorder()
      local view = SidebarView(action)
      view:set_size(460, 900)
      view:set_model(data, 1)
      local function point(label, at)
        local index = test.not_nil(row_index(view, function(row)
          return row.tab and row.tab.id == label or row.name == label or row.line and row.line.label == label end), label)
        return view:row_y(index) + view.rows[index].h * at
      end
      local start = point(source, 0.5)
      view:on_mouse_pressed("left", 60, start)
      view:on_mouse_moved(60, start + 10 * SCALE)
      view:on_mouse_moved(60, point(name, part))
      drawn_texts(view, 460, 900)
      view:on_mouse_released("left", 60, point(name, part))
      local sent = actions[#actions]
      return sent and sent[1] == "request" and sent[4].action ~= "focus" and (sent[4].target or sent[4]) or nil
    end
    local before = {mode="group", anchor="pane-1", side="before"}
    test.same(drop("pane-3", "pane-1", 0.1), before)
    test.same(drop("pane-3", "master", 0.5), before)
    -- Another branch does not take it.
    test.is_nil(drop("pane-3", "side", 0.5))
    test.is_nil(drop("pane-3", "pane-2", 0.9))
    test.is_nil(drop("pane-3", "icons", 0.5))
    test.is_nil(drop("pane-2", "pane-1", 0.1))
    -- A Tab that leaves its Tab Group goes to its own branch.
    test.same(drop("pane-4", "pane-2", 0.1), {mode="group", anchor="pane-3", side="after"})
    test.same(drop("pane-5", "master", 0.5), {mode="group", anchor="pane-2", side="after"})
    test.same(drop("pane-5", "pane-3", 0.5), {mode="join", anchor="pane-3", side="after"})
    test.same(drop("pane-3", "pane-4", 0.9), {mode="group", anchor="pane-4", side="after"})
    -- A branch moves with its Tabs between the other branches with Tabs.
    panes[2].branch, panes[2].terminal = "icons", {session="c",state="running"}
    test.same(drop("side", "icons", 0.1), {action="branch", pane="pane-2", anchor="pane-3", side="before"})
    test.is_nil(drop("side", "master", 0.1))
    test.is_nil(drop("master", "side", 0.9))
  end)

  test.it("names a Pi's worktree on its title line without the worktree in the title", function()
    local texts = drawn_texts(sidebar(460, nil, {["project:C:/Notes"] = true}, function(panes)
      panes[2].tab_group, panes.tab_groups = "work", {{id="work",name="Work"}}
    end), 460, 900)
    local title, branch = one(texts, "\u{03C0} - Fix export"), nil
    for _, item in ipairs(texts) do if item.text == "side" then branch = item end end
    test.ok(branch.x > title.right and branch.y == title.y, "The Pi's branch is not at the end of its title line")
    local age = one(texts, "now")
    test.ok(branch.right < age.x and age.y == title.y, "The time does not end the line")
    test.equal(age.right, one(texts, "16h").right)
  end)

  test.it("names the repository of a Pi that works outside a Project without one", function()
    local function texts(width, place)
      local data = model()
      data[1].panes.git = {branches={},sessions={a=place}}
      local view = SidebarView(function() end)
      view:set_size(width, 900)
      view:set_model(data, 1)
      test.is_nil(listed(view):find("master"))
      return drawn_texts(view, width, 900)
    end
    local drawn = texts(460, {repo="other-tool"})
    test.equal(one(drawn, "other-tool").y, one(drawn, "\u{03C0} - Fix export").y)
    one(texts(460, {repo="other-tool",branch="topic"}), "other-tool/topic")
    -- The branch alone would look like a branch of the Project, so the repository stays.
    one(texts(350, {repo="other-tool",branch="a-long-topic-name"}), "other-tool")
  end)

  test.it("leaves the folder out of a Pi's title when the Sidebar shows it elsewhere", function()
    local function title(name, place)
      local data = model()
      data[1].panes[2].name = name
      data[1].panes.git.sessions, data[1].panes[2].branch = {a=place}, nil
      local view = SidebarView(function() end)
      view:set_size(460, 900)
      view:set_model(data, 1)
      return view.rows[row_index(view, function(row) return row.tab and row.tab.terminal end)].tab.name
    end
    test.equal(title("\u{03C0} - Fix - it - other-tool", {repo="other-tool"}), "\u{03C0} - Fix - it")
    test.equal(title("\u{280B} [2 min] \u{03C0} - Fix - Shop"), "\u{280B} [2 min] \u{03C0} - Fix")
    test.equal(title("\u{03C0} - Fix - A - B", {repo="A - B"}), "\u{03C0} - Fix")
    -- A Pi without a session name has only the folder.
    test.equal(title("\u{03C0} - Shop"), "\u{03C0} - Shop")
    test.equal(title("\u{03C0} - Fix - src"), "\u{03C0} - Fix - src")
  end)

  test.it("keeps only the Project's branch when the Project is collapsed or searched", function()
    local view = sidebar(460, nil, {["project:C:/Shop"] = true})
    test.equal(listed(view), "")
    one(drawn_texts(view, 460, 900), "master")
    view = sidebar(460)
    view:on_focus(true)
    view:on_text_input("init")
    test.equal(count(view, "git"), 0)
  end)

  test.it("keeps a Project's state readable beside its branch", function()
    for _, width in ipairs {460, 200} do
      local texts = drawn_texts(sidebar(width, "closing", {["project:C:/Shop"] = true}), width, 900)
      local note, name = one(texts, "closing"), one(texts, "Shop")
      test.ok(note.x >= name.right)
      local master = find_text(texts, "master")
      test.ok(not master or master.y ~= note.y or master.x > note.right, "The state covers the branch")
    end
  end)
end)
