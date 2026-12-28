local core = require "core"
local panes = require "core.panes"
local test = require "core.test"
local terminal = require "plugins.terminal"

-- Runs `act` in a program that uses the given mouse modes. Returns the input that the program got.
local function program_input(modes, act)
  test.skip_if(PLATFORM ~= "Windows", "ConPTY is Windows-specific")
  panes.reset_for_tests()
  terminal._set_native_for_tests(nil)
  local view = terminal.open({
    cwd = system.getcwd(),
    shell = "powershell.exe -NoLogo -NoProfile -File tests/fixtures/terminal_mouse_leave.ps1 -Modes " .. modes,
  })
  test.ok(view)
  local function wait_for(text, seconds)
    local deadline = system.get_time() + seconds
    local capture
    repeat
      core.root_panel:update()
      view:update()
      capture = view.session:text_capture().text
      if capture:find(text, 1, true) then return capture end
      coroutine.yield(0.005)
    until system.get_time() > deadline
    error("Missing " .. text .. " in: " .. capture)
  end
  local ok, result = pcall(function()
    wait_for("LEAVE_READY", 30)
    test.ok(view.snapshot.mouse_tracking, "Application mouse tracking is not active")
    panes.present(view, { pane = panes.pane_for_view(view), focus = true })
    core.root_panel:update()
    act(view, function(col, row)
      core.on_event("mousemoved", view.position.x + 6 + view.cell_width * (col - 0.5),
        view.position.y + 6 + view.cell_height * (row - 0.5), 0, 0)
    end)
    view.session:write("Q")
    return wait_for("Q", 10):match("LEAVE_READY%s*(.-)%s*Q"):gsub("%s+", " ")
  end)
  local outside = string.format("[<35;%d;%dM", view.cols + 1, view.rows + 1)
  view.session:close()
  panes.close(panes.pane_for_view(view), { force = true })
  panes.reset_for_tests()
  if not ok then error(result) end
  return result, outside
end

local function move_and_leave(_, move)
  move(3, 2)
  core.on_event("mouseleft")
  core.on_event("mouseleft")
end

test.describe("Terminal View mouse leave", function()
  test.it("moves the program's mouse outside its screen once when the pointer leaves", function()
    local input, outside = program_input("1000+1002+1003+1006", move_and_leave)
    test.equal(input, "[<35;3;2M " .. outside)
  end)

  test.it("reports a leave at the edge of the grid, and the return", function()
    local input, outside = program_input("1003+1006", function(view, move)
      move(3, 2)
      core.on_event("mousemoved", view.position.x + 1, view.position.y + 6 + view.cell_height, 0, 0)
      core.on_event("mousemoved", view.position.x + 2, view.position.y + 6 + view.cell_height, 0, 0)
      move(3, 2)
    end)
    test.equal(input, "[<35;3;2M " .. outside .. " [<35;3;2M")
  end)

  test.it("sends nothing to a program that did not ask for all motion", function()
    test.equal((program_input("1000+1006", move_and_leave)), "")
  end)
end)
