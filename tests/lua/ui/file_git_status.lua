local common = require "core.common"
local core = require "core"
local Project = require "core.project"
local process = require "core.process"
local test = require "core.test"
local path_tree = require "plugins.path_tree"

local function run(root, ...)
  local args = { "git", "-C", root, ... }
  local proc = process.start(args, {
    stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_DISCARD,
    stderr = process.REDIRECT_DISCARD,
  })
  test.equal(proc:wait(process.WAIT_INFINITE, 0.01), 0)
end

local function write(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

test.describe("File Git status", function()
  test.before_each(function(context)
    context.projects = core.projects
  end)
  test.after_each(function(context)
    core.projects = context.projects
  end)
  test.it("provides status and line counts without an open File Tree", function()
    local root = system.absolute_path("file-git-status-fixture")
    common.mkdirp(root)
    run(root, "init")
    core.projects = { Project(root) }
    local path = root .. PATHSEP .. "example.txt"
    write(path, "original\n")
    run(root, "add", ".")
    run(root, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "commit", "-m", "Initial file")
    write(path, "replacement\nsecond line\n")

    local info
    local deadline = system.get_time() + 10
    repeat
      info = path_tree.git_info_for_file(path)
      if info then break end
      coroutine.yield(0.01)
    until system.get_time() >= deadline
    test.not_nil(info, "Git status must not require an open File Tree")
    test.equal(info.kind, "modified")
    test.not_nil(info.stat)
    test.equal(info.stat.additions, 2)
    test.equal(info.stat.deletions, 1)
    local tree = assert(require("plugins.filetree").new(root))
    local tree_info = tree:get_git_info_for_entry({ abs = path, type = "file" })
    test.same(tree_info, info)
    tree:on_close()

    write(path, "original\n")
    require("plugins.file_git_status"):request(path, "save")
    deadline = system.get_time() + 10
    repeat
      info = path_tree.git_info_for_file(path)
      if not info then break end
      coroutine.yield(0.01)
    until system.get_time() >= deadline
    test.is_nil(info, "restoring the saved file must clear its Git status")
    local buffer = core.open_buffer(path)
    local editor = require("core.editor")(buffer)
    buffer:insert(1, 1, "unsaved change")
    local found
    for _, item in ipairs(editor:context_menu()) do
      if item.command == "git:commit_selected_files" then found = item end
    end
    test.not_nil(found, "The file menu must include unsaved changes")
    editor:on_close()
  end)

  test.it("reports line counts for staged files before the first commit", function()
    local root = system.absolute_path("file-git-status-unborn-fixture")
    common.mkdirp(root)
    run(root, "init")
    core.projects = { Project(root) }
    local path = root .. PATHSEP .. "staged.txt"
    write(path, "first\nsecond\n")
    run(root, "add", ".")

    local info
    local deadline = system.get_time() + 10
    repeat
      info = path_tree.git_info_for_file(path)
      if info then break end
      coroutine.yield(0.01)
    until system.get_time() >= deadline
    test.not_nil(info, "Git status must load an unborn repository")
    test.equal(info.kind, "added")
    test.not_nil(info.stat)
    test.equal(info.stat.additions, 2)
    test.equal(info.stat.deletions, 0)
  end)

  test.it("offers a commit for two selected File Tree rows in a new repository", function()
    local root = USERDIR .. PATHSEP .. "filetree-commit-selection"
    test.ok(common.mkdirp(root))
    run(root, "init")
    core.projects = { Project(root) }
    local a, b = root .. PATHSEP .. "a.txt", root .. PATHSEP .. "b.txt"
    write(a, "first\n")
    write(b, "second\n")
    local tree = assert(require("plugins.filetree").new(a))
    local deadline = system.get_time() + 10
    while not path_tree.git_info_for_file(b) and system.get_time() < deadline do coroutine.yield(0.01) end
    local _, _, entries = tree:build_entries(false)
    tree.buffer:set_selection(entries.by_abs[common.path_compare_key(a)].line, 1,
      entries.by_abs[common.path_compare_key(b)].line, 2)
    local selected
    for _, item in ipairs(tree:context_menu()) do
      if item.command == "git:commit_selected_files" then selected = item end
      test.not_equal(item.command, "git:commit_amend_selected_files")
    end
    test.not_nil(selected)
    test.ok(require("core.command").perform(selected.command, table.unpack(selected.args)))
    test.equal(core.global_prompt_bar:get_text(), "Add a.txt and b.txt")
    core.global_prompt_bar:exit()
    tree:on_close()
    test.ok(test.remove_tree(root))
  end)
end)
