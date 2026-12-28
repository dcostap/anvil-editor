local core = require "core"
local common = require "core.common"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local test = require "core.test"

local function copy(value)
  local result = {}
  for key, item in pairs(value) do result[key] = item end
  return result
end

local function restore(target, saved)
  for key in pairs(target) do target[key] = nil end
  for key, value in pairs(saved) do target[key] = value end
end

-- Seam: real Sidebar startup and keyboard events. Only the native Window and shell are replaced.
local function with_sidebar(custom, run, display, prepare)
  local saved = {core = copy(core), system = copy(system), renwindow = copy(renwindow),
    style = copy(style), commands = copy(command.map), keymap = copy(keymap), userdir = USERDIR, scale = SCALE,
    font_group = renderer.font.group}
  local folder = USERDIR .. "/sidebar-app-" .. tostring(system.get_time()):gsub("%.", "-")
  local focus, requests = {}, {}
  local ok, err = xpcall(function()
    test.ok(common.mkdirp(folder))
    USERDIR = folder
    local file = assert(io.open(folder .. "/user_settings.lua", "w"))
    file:write("return ", common.serialize({config = {custom_keybindings = custom}}, {escape = true}))
    file:close()
    if prepare then prepare() end
    system.get_anvil_window_id = function() return 7 end
    system.activate_sidebar_surface = function() return true end
    system.sidebar_surfaces = function() return {{id = 7}} end
    system.is_surface_transparent = function() return false end
    system.set_shell_colors = function() return true end
    system.publish_project_sidebar = function() return true end
    system.focus_project_sidebar = function(value) focus[#focus + 1] = value; return true end
    system.pane_request = function(route, path, text)
      requests[#requests + 1] = {route = route, path = path, request = assert(loadstring("return " .. text))()}
      return true
    end
    if display then system.get_scale = function() return display.scale end end
    system.poll_event = function() end
    system.wait_event = function() end
    system.window_should_render = function() return false end
    renwindow.create = function() return saved.core.window end
    -- Headless UI fonts can be Lua wrappers. No drawing is needed for these input checks.
    renderer.font.group = function(fonts) return fonts[1] end
    core.request_project_sidebar = function() return false end
    dofile(DATADIR .. "/core/sidebar_app.lua")
    core.init()
    core.project_sidebar = {
      {id = 1, row_id = 1, path = "C:/Alpha", state = "ready", terminals = {
        {id = string.rep("a", 32), title = "ls", state = "running", activity = os.time()}}, panes = {active = 1,
        {id = "a", name = "main.lua"}, {id = "b", name = "notes.md"}}},
      windows = {{id = 7, selected_project = 1}}, revision = 1,
    }
    core.run_step()
    core.on_event("focusgained")
    core.on_event("keypressed", "down")
    run(focus, requests)
  end, debug.traceback)
  if core.session_log and core.session_log ~= saved.core.session_log then core.session_log:close() end
  restore(core, saved.core)
  restore(system, saved.system)
  restore(renwindow, saved.renwindow)
  restore(style, saved.style)
  restore(command.map, saved.commands)
  restore(keymap, saved.keymap)
  renderer.font.group = saved.font_group
  USERDIR, SCALE = saved.userdir, saved.scale
  test.ok(test.remove_tree(folder))
  assert(ok, err)
end

test.describe("Sidebar application display scale", function()
  test.it("sizes its fonts by the display scale also when it starts at a scale other than 1", function()
    -- The editor's interface fonts at scale 1.
    local editor = {text = style.font:get_size() / SCALE, icon = style.icon_font:get_size() / SCALE}
    local display, sizes = {scale = 2.25}, {}
    with_sidebar(nil, function()
      sizes.large = {text = style.font:get_size(), icon = style.icon_font:get_size()}
      display.scale = 1
      core.run_step()
      sizes.normal = {text = style.font:get_size(), icon = style.icon_font:get_size()}
    end, display)
    for _, kind in ipairs {"text", "icon"} do
      test.ok(math.abs(sizes.large[kind] - 2.25 * editor[kind]) < 0.01 and math.abs(sizes.normal[kind] - editor[kind]) < 0.01,
        ("%s size %g at scale 2.25 and %g at scale 1, editor %g"):format(kind, sizes.large[kind], sizes.normal[kind],
          editor[kind]))
    end
  end)
end)

test.describe("Sidebar result storage", function()
  test.it("keeps the due Snooze of a session that the model does not list", function()
    with_sidebar({}, function()
      local storage, json = require "core.storage", require "core.json"
      local function set(session, time)
        core.on_event("panerequest", json.encode {action = "snooze", path = "C:/Alpha", pane = "a", session = session,
          until_time = time})
      end
      local due, listed = os.time() - 5, string.rep("a", 32)
      -- Its Project is not loaded, or the shell has not read its Terminal Sessions yet.
      set("unlisted", due)
      set(listed, os.time() + 3600)
      test.equal(storage.load("sidebar", "snoozes").unlisted, due, "another Snooze removed a due one")
      core.project_sidebar = nil
      set(listed, nil)
      test.equal(storage.load("sidebar", "snoozes").unlisted, due)
    end)
  end)

  test.it("keeps a copy of the saved Snoozes before it changes them", function()
    local storage = require "core.storage"
    with_sidebar({}, function()
      test.equal(#storage.snapshots("sidebar", "snoozes"), 1, "damage to the only file would lose each Snooze")
    end, nil, function() storage.save("sidebar", "snoozes", {saved = os.time() + 3600}) end)
  end)

  test.it("passes the user's answer to a failed prompt back to the Machine server", function()
    local storage, prompts = require "core.storage", require "core.wakeup_prompts"
    local session = string.rep("a", 32)
    local entry = {id = "wake-daily-5", terminal = session, project = "C:/Alpha", group = "Daily", text = "Go", time = 5,
      attempt = 2, failed = 6, error = "It broke"}
    -- The Sidebar keeps its Views private.
    local SidebarView, view = require "core.sidebar_view", nil
    local set_model = SidebarView.set_model
    SidebarView.set_model = function(self, ...) view = self; return set_model(self, ...) end
    local ok, err = pcall(with_sidebar, {}, function()
      -- The other side of the two files: the server's own module reads them.
      local sent
      local server = prompts.new {log = function() end, start = function() end,
        terminal = function() return {project = "C:/Alpha", pi = true, live = true} end,
        send = function(_, command) sent = command; return {status = "accepted"} end}
      server:deliver(10, 1)
      test.equal(sent, nil, "A failed prompt waits for the user")
      test.ok(view.action("failed_prompt", session, "retry"))
      server:deliver(11, 2)
      test.equal(sent and sent.attempt, 3)
      test.equal(#storage.load("wakeups", "state").pending, 0)
    end, nil, function() storage.save("wakeups", "state", {done = {}, pending = {entry}}) end)
    SidebarView.set_model = set_model
    assert(ok, err)
  end)

  test.it("waits for events after a Snooze comes due in a Window that does not show", function()
    with_sidebar({}, function()
      local json = require "core.json"
      core.on_event("panerequest", json.encode {action = "snooze", path = "C:/Alpha", pane = "a",
        session = string.rep("a", 32), until_time = os.time() + 1})
      local start = os.time()
      while os.time() < start + 2 do system.sleep(0.05) end
      local waits = {}
      core.project_sidebar_request = nil
      system.wait_event = function(seconds) waits[#waits + 1] = seconds end
      core.run_step()
      core.run_step()
      test.ok(waits[#waits] > 0 or os.time() % 60 == 0, "the Sidebar runs without a pause")
      local journal
      for _, name in ipairs(system.list_dir(USERDIR .. "/journal") or {}) do
        local file = assert(io.open(USERDIR .. "/journal/" .. name)); journal = (journal or "") .. file:read("*a"); file:close()
      end
      test.ok(journal and journal:find("snoozed session=" .. string.rep("a", 32), 1, true), "no record of the Snooze")
      test.ok(journal:find("due session=" .. string.rep("a", 32), 1, true), "no record of the Snooze's end")
    end)
  end)

  test.it("keeps a Machine session read while its Project is absent", function()
    with_sidebar(nil, function()
      local storage = require "core.storage"
      local function read_result(path, session)
        local model = core.project_sidebar
        local project = model[1]
        project.path = path
        project.terminals = {{id = session, state = "running", agent_state = "done", agent_since = os.time() - 3600}}
        project.panes = {active = 1, {id = session, name = "Pi", terminal = {session = session, state = "running"}}}
        model.revision = model.revision + 1
        core.run_step()
        return assert(storage.load("sidebar", "seen"))
      end
      local remote, other = string.rep("b", 32), string.rep("c", 32)
      local first = test.not_nil(read_result("anvil-machine://" .. string.rep("d", 32) .. "/C:/Remote", remote)[remote])
      local saved = read_result("C:/Alpha", other)
      test.not_nil(saved[other])
      test.equal(saved[remote], first, "Saving another result lost the Machine session's read time")
    end)
  end)
end)

test.describe("Sidebar application keyboard routing", function()
  for _, source in ipairs {"default", "custom"} do
    test.it("keeps Sidebar focus for close and reopen keys from " .. source .. " bindings", function()
      local bindings = {
        ["pane:close"] = {"ctrl+alt+f10"},
        ["pane:close_others"] = {"ctrl+alt+f11"},
        ["core:reopen_last_closed_pane"] = {"ctrl+alt+f12"},
      }
      local saved_map, saved_reverse = keymap.map, keymap.reverse_map
      keymap.map, keymap.reverse_map = {}, {}
      if source == "default" then
        for name, strokes in pairs(bindings) do keymap.add {[strokes[1]] = name} end
      end
      local ok, err = pcall(with_sidebar, source == "custom" and bindings or nil, function(focus, requests)
        for index, key in ipairs {"f10", "f11", "f12"} do
          core.on_event("keypressed", key, {modifiers = 0, ctrl = true, alt = true})
          test.same(focus, {}, "Closing or reopening from the Sidebar must not give away the keyboard")
          test.same(requests[index], {route = "select", path = "C:/Alpha", request = {
            action = "key", pane = "b", stroke = "ctrl+alt+" .. key, keep_sidebar = true,
          }})
        end
        core.on_event("keyreleased", "left ctrl")
        core.on_event("keyreleased", "left alt")
        core.on_event("keypressed", "down", {modifiers = 0, ctrl = false, alt = false}) -- Standalone session row.
        for _, key in ipairs {"f10", "f11"} do
          core.on_event("keypressed", key, {modifiers = 0, ctrl = true, alt = true})
          test.equal(#requests, 3, "Unexpected Sidebar request: " .. common.serialize(requests[4]))
        end
      end)
      keymap.map, keymap.reverse_map = saved_map, saved_reverse
      assert(ok, err)
    end)
  end

  test.it("leaves the Sidebar for the keys that move focus inside a Pane, and sends them to no Pane", function()
    local function check(custom, strokes)
      with_sidebar(custom, function(focus, requests)
        for index, stroke in ipairs(strokes) do
          core.on_event("keypressed", stroke.key, {modifiers = 0, alt = true, shift = stroke.shift, ctrl = stroke.ctrl})
          test.equal(#focus, index, stroke.key .. " kept the keyboard in the Sidebar")
          test.equal(focus[index], false)
        end
        test.same(requests, {}, "A Pane got the key")
      end)
    end
    check(nil, {{key = "`"}, {key = "`", shift = true}})
    check({["pane:focus_local_next"] = {"ctrl+alt+f10"}, ["pane:focus_local_previous"] = {"ctrl+alt+f11"}},
      {{key = "f10", ctrl = true}, {key = "f11", ctrl = true}})
  end)
end)
