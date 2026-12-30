local command = require "core.command"
local core = require "core"
local panes = require "core.panes"
local style = require "core.style"
local tab = require "core.tab"
local test = require "core.test"
local SidebarView = require "core.sidebar_view"
local View = require "core.view"
local terminal = require "plugins.terminal"

-- Seam: Terminal Views on a fake native session, and what the Tabs, the Sidebar and the Pane show for them.
local PI_TITLE = "\u{03C0} - demo"

local function fake_native()
  local sessions = {}
  return {new = function(options)
    local session = {options = options, writes = {}, status = {kind = "running", revision = 1},
      title = "PowerShell", cursor = {visible = true, x = 0, y = 0, style = "block"}}
    function session:update() return true, self.status end
    function session:snapshot()
      return {rows = {{text_runs = {{col = 0, columns = 9, text = "PS> pi raw", fg = 0xffffff}}}}, cols = 80,
        row_count = 24, foreground = 0xffffff, background = 0, cursor = self.cursor, events = {}, title = self.title}
    end
    function session:write(text) self.writes[#self.writes + 1] = text; return true end
    function session:stats() return {session_id = "launch-" .. #sessions, attach_count = 1, host_pid = 0, shell_pid = 0, replay_bytes = 0} end
    -- The host's next report.
    function session:report(fields, title)
      local revision = self.status.revision + 1
      self.status = {kind = "running", revision = revision}
      for key, value in pairs(fields) do self.status[key] = value end
      self.title = title or self.title
    end
    setmetatable(session, {__index = function() return function() return true end end})
    sessions[#sessions + 1] = session
    return session
  end}, sessions
end

test.describe("Pi launch", function()
  local sessions, native, clock, get_time, previous_active

  test.before_each(function()
    panes.reset_for_tests()
    previous_active = core.active_view
    native, sessions = fake_native()
    terminal._set_native_for_tests(native)
    get_time, clock = system.get_time, system.get_time()
    system.get_time = function() return clock end
  end)

  test.after_each(function()
    system.get_time = get_time
    for _, view in ipairs(terminal.open_views()) do
      local pane = panes.pane_for_view(view)
      if pane then panes.close(pane, {force = true}) else view:on_close() end
    end
    panes.reset_for_tests()
    terminal._set_native_for_tests(nil)
    if previous_active then core.set_active_view(previous_active) end
  end)

  local function open_pi()
    local view = terminal.open {pi = true, cwd = "C:/work/demo", focus = true, placement = "new"}
    return view, sessions[#sessions], panes.pane_for_view(view)
  end

  -- What a Pi reports from its shell's start until it is ready.
  local PHASES = {
    {{}, "PowerShell"},
    {{busy = false}, "C:\\work\\demo"},
    {{busy = true}, "pi"},
    {{busy = true, agent_app = "pi", agent_state = "idle"}, "pi"},
  }
  local READY = {busy = true, agent_app = "pi", agent_state = "idle", agent_model = "Claude Test"}

  local function sidebar_row(view, record)
    local sidebar = SidebarView(function() end)
    local pane = tab.describe(panes.pane_for_view(view))
    pane.group = 1
    sidebar:set_size(300, 600)
    sidebar:set_model {{id = 1, row_id = 1, path = "C:/work/demo", state = "ready", terminals = {record},
      panes = {active = 1, visible = 1, pane}}}
    for _, row in ipairs(sidebar.rows) do if row.kind == "tab" then return row end end
  end

  test.it("keeps one Sidebar row and Tab from the first frame until Pi is ready", function()
    local view, session = open_pi()
    local record = {id = view.session_id, title = "pi", state = "running", busy = 1, activity = os.time(),
      command_started = os.time()}
    local height
    local function check()
      local item = tab.describe(panes.pane_for_view(view))
      test.equal(item.name, PI_TITLE)
      local row = sidebar_row(view, record)
      test.equal(tab.agent_line(row.agent, os.time()), "Starting")
      height = height or row.h
      test.equal(row.h, height)
      local images, draw_canvas, draw_text = 0, renderer.draw_canvas, renderer.draw_text
      renderer.draw_canvas, renderer.draw_text = function() images = images + 1 end, function() return 0 end
      local ok, err = pcall(tab.draw, item, 0, 0, 400, 28 * SCALE, {name_color = style.text})
      renderer.draw_canvas, renderer.draw_text = draw_canvas, draw_text
      test.ok(ok, err)
      test.equal(images, 1, "the Tab does not show Pi's icon")
    end
    check()
    for _, phase in ipairs(PHASES) do
      session:report(phase[1], phase[2])
      view:service_session(true)
      check()
    end
    session:report(READY, PI_TITLE)
    view:service_session(true)
    -- The Sidebar's record still names the shell command. The row must not show it.
    local row = sidebar_row(view, record)
    test.equal(tab.agent_line(row.agent, os.time()), "Idle")
    test.equal(row.tab.name, PI_TITLE)
    test.equal(row.tab.terminal.model, "Claude Test")
    test.ok(row.h < height, "a Pi that waits for its first prompt keeps the status line")
    test.equal(#session.writes, 1)
  end)

  test.it("opens each new Pi in its own Pane and lets another View take the Pane", function()
    local view, session, pane = open_pi()
    PHASES[#PHASES + 1] = {READY, PI_TITLE}
    for index, phase in ipairs(PHASES) do
      session:report(phase[1], phase[2])
      view:service_session(true)
      panes.focus(pane)
      test.ok(command.perform("terminal:open_pi"))
      test.equal(pane.current_view, view, "phase " .. index .. " replaced the first Pi")
      test.not_equal(panes.active(), pane)
      local other, destination = panes.place(function() return View() end, {pane = pane})
      test.equal(destination, pane, "phase " .. index .. " kept its Pane from another View")
      test.equal(pane.current_view, other)
      test.equal(panes.back(pane), view)
    end
    PHASES[#PHASES] = nil
    test.not_ok(session.closed == true)
    test.ok(panes.validate())
  end)

  test.it("shows the shell again when Pi does not start", function()
    local view, session = open_pi()
    session:report({busy = false}, "PowerShell")
    view:service_session(true)
    test.equal(view:get_name(), PI_TITLE)
    clock = clock + 6
    view:service_session(true)
    test.equal(view:get_name(), "PowerShell")
    test.is_nil(tab.describe(panes.pane_for_view(view)).terminal.app)
  end)

  test.it("settles for a Pi that reports no model and has another title", function()
    local view, session = open_pi()
    session:report({busy = true, agent_app = "pi", agent_state = "idle"}, "custom")
    view:service_session(true)
    test.equal(view:get_name(), PI_TITLE)
    clock = clock + 4
    view:service_session(true)
    test.equal(view:get_name(), "custom")
    test.equal(tab.describe(panes.pane_for_view(view)).terminal.app, "pi")
  end)

  local function draws_shell(view)
    view.position.x, view.position.y, view.size.x, view.size.y = 0, 0, 800, 600
    local names = {"draw_text", "draw_text_known_bounds", "draw_text_cells", "draw_rect", "draw_rounded_rect",
      "draw_canvas", "push_transform", "pop_transform"}
    local saved, drawn = {}, false
    for _, name in ipairs(names) do
      saved[name] = renderer[name]
      renderer[name] = function() drawn = drawn or name:find("^draw_text") ~= nil; return 0 end
    end
    local ok, err = pcall(view.draw, view)
    for _, name in ipairs(names) do renderer[name] = saved[name] end
    test.ok(ok, err)
    return drawn
  end

  test.it("covers the shell until Pi draws", function()
    local view, session = open_pi()
    for _, phase in ipairs {PHASES[1], PHASES[2], PHASES[3]} do
      session:report(phase[1], phase[2])
      view:service_session(true)
      test.not_ok(draws_shell(view), "the Pane showed the shell")
    end
    -- Pi draws and hides the terminal cursor before it has its title. The host's busy report can come later still.
    session:report({busy = false, agent_app = "pi", agent_state = "idle"}, "pi")
    session.cursor = {visible = false}
    view:service_session(true)
    test.ok(draws_shell(view))
    test.equal(view:get_name(), PI_TITLE)
  end)

  test.it("shows a question that Pi asks while it starts", function()
    local view, session = open_pi()
    session:report({busy = false, agent_app = "pi", agent_state = "blocked"}, "pi")
    view:service_session(true)
    test.ok(draws_shell(view), "the question stayed hidden")
    local record = {id = view.session_id, title = "pi", state = "running", busy = 1, command_started = os.time()}
    local row = sidebar_row(view, record)
    test.equal(tab.agent_line(row.agent, os.time()), "Needs you")
    test.equal(row.attention, "blocked")
    -- The user can take any time to answer.
    clock = clock + 100
    view:service_session(true)
    test.equal(view:get_name(), PI_TITLE)
    session:report({busy = true, agent_app = "pi", agent_state = "idle"}, "pi")
    view:service_session(true)
    test.equal(tab.agent_line(sidebar_row(view, record).agent, os.time()), "Starting")
    session:report(READY, PI_TITLE)
    view:service_session(true)
    test.equal(tab.agent_line(sidebar_row(view, record).agent, os.time()), "Idle")
  end)

  test.it("uncovers the shell for input and for a slow start", function()
    local view, session = open_pi()
    session:report({busy = true}, "pi")
    view:service_session(true)
    test.not_ok(draws_shell(view))
    test.ok(view:on_text_input("x"))
    test.ok(draws_shell(view), "typed text stayed hidden")

    view, session = open_pi()
    session:report({busy = true}, "pi")
    view:service_session(true)
    clock = clock + 11
    view:service_session(true)
    test.ok(draws_shell(view), "a slow start stayed hidden")
    test.equal(view:get_name(), PI_TITLE)
  end)

  test.it("closes a starting Pi without a question", function()
    local view, session = open_pi()
    session:report({busy = true}, "pi")
    view:service_session(true)
    local approved = false
    view:can_close(function() approved = true end)
    test.ok(approved)
  end)

  test.it("shows a normal Terminal as before", function()
    local view = terminal.open {cwd = "C:/work/demo", placement = "new"}
    sessions[#sessions]:report({busy = true}, "npm test")
    view:service_session(true)
    test.equal(view:get_name(), "npm test")
    test.ok(draws_shell(view))
  end)
end)
