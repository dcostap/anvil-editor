local common = require "core.common"
local core = require "core"
local panes = require "core.panes"
local process = require "core.process"
local test = require "core.test"
local Conversation = require "plugins.pi_conversation.view"

test.describe("The changed files of a Pi Conversation", function()
  local root, active, conversation

  local function wait_until(predicate, message)
    local deadline = system.get_time() + 60
    while system.get_time() < deadline do
      if predicate() then return end
      coroutine.yield(0.02)
    end
    test.fail(message)
  end

  test.before_each(function()
    panes.reset_for_tests()
    active = core.active_view
    root = USERDIR .. PATHSEP .. "conversation-git"
    test.ok(common.mkdirp(root .. PATHSEP .. "repo"))
  end)

  test.after_each(function()
    if conversation then conversation:on_close() end
    conversation = nil
    panes.reset_for_tests()
    if active then core.set_active_view(active) end
    test.ok(test.remove_tree(root, 30))
  end)

  test.it("open in the repository of Pi's folder, not in the Project's", function()
    local repo = root .. PATHSEP .. "repo"
    local function git(...)
      local proc = assert(process.start({"git", "-c", "user.name=Test", "-c", "user.email=test@example.com", ...}, {cwd = repo,
        stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_STDOUT}))
      test.equal(proc:wait(process.WAIT_INFINITE, 0.01), 0)
    end
    local function write(name, text)
      local file = assert(io.open(repo .. PATHSEP .. name, "wb"))
      file:write(text)
      file:close()
    end
    git("init", "-b", "main")
    write("a.txt", "a\n")
    write("b.txt", "b\n")
    git("add", ".")
    git("commit", "-m", "First")
    write("a.txt", "changed\n")
    write("b.txt", "changed\n")

    conversation = Conversation {
      terminal = function() end, project = function() end, client = function() end,
      cwd = function() return repo end, on_this_pc = function() return true end, shown = function() return false end,
      add_box = function() end, remove_box = function() end, open_terminal = function() end,
    }
    conversation:update_git()
    wait_until(function() return conversation.git end, "The Conversation did not read its changed files")
    conversation:pick_change()
    local chosen
    for _, row in ipairs(conversation.picker.list.rows) do if row.path == "b.txt" then chosen = row end end
    conversation:choose(chosen)

    local tab, model
    wait_until(function()
      local pane = panes.active()
      local view = pane and pane.current_view
      tab = view and view.model_tab and view:model_tab()
      model = view and view.model
      return tab and tab.kind == "commit_diff" and #tab.changed_files > 0
    end, "The Local Changes Diff did not open")
    test.ok(common.path_equals(model.repo.root, repo), "The diff is of " .. model.repo.root)
    test.equal(#tab.changed_files, 2)
    local selected = tab.changed_files[tab.selected_file]
    test.equal(selected.new_path or selected.old_path, "b.txt")
  end)
end)
