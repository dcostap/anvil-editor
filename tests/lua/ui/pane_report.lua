local core = require "core"
local common = require "core.common"
local panes = require "core.panes"
local pane_report = require "core.pane_report"
local View = require "core.view"
local test = require "core.test"

-- Seam: the Pane report a hosted Project sends to the shell, and the Pane actions the shell sends back.
local NamedView = View:extend()
function NamedView:new(name)
  NamedView.super.new(self)
  self.name = name
end
function NamedView:get_name() return self.name end

local function factory(name)
  return function() return NamedView(name) end
end

-- Panes in the order of their creation. A new Pane comes first without this.
local function append(opts)
  opts.after_group = panes.groups[#panes.groups]
  return panes.create(opts)
end

test.describe("Pane report", function()
  local saved, reports
  test.before_each(function()
    panes.reset_for_tests()
    pane_report.reset_for_tests()
    saved = {hosted = system.is_hosted_surface, send = system.set_project_panes, set_active_view = core.set_active_view}
    reports = {}
    system.is_hosted_surface = function() return true end
    system.set_project_panes = function(text) reports[#reports + 1] = text; return true end
    core.set_active_view = function(view) core.active_view = view end
  end)
  test.after_each(function()
    panes.reset_for_tests()
    pane_report.reset_for_tests()
    system.is_hosted_surface, system.set_project_panes, core.set_active_view =
      saved.hosted, saved.send, saved.set_active_view
  end)

  local function last_report()
    return assert(load("return " .. reports[#reports], "=Pane report", "t", {}))()
  end

  test.it("wakes the Sidebar with a report that differs each time", function()
    pane_report.publish()
    pane_report.publish()
    test.equal(#reports, 1)
    pane_report.wake_sidebar()
    pane_report.wake_sidebar()
    test.equal(#reports, 3)
    test.not_equal(reports[2], reports[1])
    test.not_equal(reports[3], reports[2])
  end)

  test.it("reports Tabs in Pane order with their groups, the active Pane, and the visible group", function()
    local one = append { factory = factory("one.lua") }
    panes.split(one, "right", { factory = factory("two.lua") })
    local three = append { factory = factory("three.lua") }
    panes.focus(three)
    pane_report.publish()
    local report = last_report()
    test.equal(#report, 3)
    test.same({report[1].name, report[2].name, report[3].name}, {"one.lua", "two.lua", "three.lua"})
    test.same({report[1].group, report[2].group, report[3].group}, {1, 1, 2})
    test.equal(report[3].id, three.id)
    test.equal(report.active, 3)
    test.equal(report.visible, 2)
  end)

  test.it("puts each Pi with the Tabs of its branch and names another repository", function()
    local function pi(session)
      return append {factory = function()
        local view = NamedView(session)
        view.terminal_view, view.session_id, view.state = true, session, "running"
        return view
      end}
    end
    for _, session in ipairs {"side", "tool", "main"} do pi(session) end
    local function listed()
      local names = {}
      for index, item in ipairs(pane_report.build()) do names[index] = item.name .. "=" .. (item.branch or "") end
      return table.concat(names, " ")
    end
    local folders = {side = "C:/side", tool = "C:/tool", main = "C:/p"}
    local places = {side = {branch = "topic"}, tool = {repo = "tool", branch = "fix"}}
    pane_report.arrange(folders, {root = {branch = "main"}, branches = {}, sessions = places})
    test.equal(listed(), "main= side=topic tool=tool/fix")
    -- Without the Project's repository, the Tabs have no branches.
    pane_report.arrange(folders, {branches = {}, sessions = places})
    test.equal(listed(), "main= side= tool=")
  end)

  test.it("sends a report only when it changes", function()
    local one = panes.create { factory = factory("one.lua") }
    pane_report.publish()
    pane_report.publish()
    test.equal(#reports, 1)
    one.current_view.name = "renamed.lua"
    pane_report.publish()
    test.equal(#reports, 2)
    test.equal(last_report()[1].name, "renamed.lua")
  end)

  test.it("lists the Terminal Sessions that a Pane holds in its history", function()
    local function terminal(session)
      return function()
        local view = NamedView(session)
        view.terminal_view, view.session_id, view.state = true, session, "running"
        return view
      end
    end
    local one = panes.create { factory = terminal("history") }
    panes.present(NamedView("file.lua"), { pane = one })
    panes.create { factory = terminal("shown") }
    pane_report.publish()
    test.same(last_report().held, {"history"})
  end)

  test.it("focuses and closes the Pane that a Pane action names", function()
    local one = panes.create { factory = factory("one.lua") }
    local two = panes.create { factory = factory("two.lua") }
    panes.focus(one)
    core.on_event("panerequest", common.serialize({action = "focus", pane = two.id}, {escape = true}), -1, -1, 0)
    test.equal(panes.active(), two)
    core.on_event("panerequest", common.serialize({action = "close", pane = one.id}, {escape = true}), -1, -1, 0)
    test.equal(panes.count(), 1)
    test.is_nil(panes.find(one.id))
    -- A Pane that no longer exists changes nothing.
    core.on_event("panerequest", common.serialize({action = "focus", pane = one.id}, {escape = true}), -1, -1, 0)
    test.equal(panes.active(), two)
  end)
end)
