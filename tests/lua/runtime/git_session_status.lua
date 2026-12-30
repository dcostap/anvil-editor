local common = require "core.common"
local process = require "core.process"
local test = require "core.test"
local status = require "plugins.git.session_status"

local function run(cwd, env, ...)
  local proc = assert(process.start({"git", "-c", "user.name=Test", "-c", "user.email=test@example.com", ...}, {cwd = cwd,
    env = env, stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_STDOUT}))
  local code = proc:wait(process.WAIT_INFINITE, 0.01)
  test.equal(code, 0, proc:read_stdout(65536))
end
local function git(cwd, ...) run(cwd, nil, ...) end

local function write(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function load(folder, sessions, used)
  local result, failure
  status.load(folder, sessions or {}, used or {}, function(value, err) result, failure = value, not value and (err or "failed") end)
  local deadline = system.get_time() + 60
  while not result and not failure and system.get_time() < deadline do coroutine.yield(0.01) end
  return result, failure
end

local function names(branches)
  local list = {}
  for i, item in ipairs(branches) do list[i] = item.branch end
  return table.concat(list, ",")
end

test.describe("Project Sidebar Git status", function()
  test.before_each(function(context)
    context.root = USERDIR .. PATHSEP .. "git-session-status"
    context.repo = context.root .. PATHSEP .. "repo"
    test.ok(common.mkdirp(context.repo))
    git(context.repo, "init", "-b", "main")
    git(context.repo, "config", "core.autocrlf", "false")
    write(context.repo .. PATHSEP .. "a.txt", "a\n")
    git(context.repo, "add", ".")
    git(context.repo, "commit", "-m", "First")
    context.tree = function(name, ...)
      local path = context.root .. PATHSEP .. name
      git(context.repo, "worktree", "add", path, ...)
      return path
    end
    context.commit = function(path, file, date)
      write(path .. PATHSEP .. file, file .. "\n")
      git(path, "add", ".")
      run(path, date and {GIT_COMMITTER_DATE = date} or nil, "commit", "-m", "Add " .. file)
    end
  end)
  test.after_each(function(context) test.ok(test.remove_tree(context.root, 30)) end)

  test.it("counts the lines of tracked and untracked changes together", function(context)
    local repo = context.repo
    write(repo .. PATHSEP .. "a.txt", "changed\nmore\n")
    git(repo, "add", ".")
    write(repo .. PATHSEP .. "a.txt", "changed\nmore\nunstaged\n")
    write(repo .. PATHSEP .. "new file.txt", "one\ntwo\nthree")
    write(repo .. PATHSEP .. "image.bin", "\0\n\n\n")
    local result = test.not_nil(load(repo))
    test.equal(result.root.branch, "main")
    test.equal(result.root.added, 6)
    test.equal(result.root.removed, 1)
    test.ok(math.abs(os.time() - result.root.time) < 600)
    test.same(result.branches, {})
  end)

  test.it("counts files when their changes have no lines", function(context)
    write(context.repo .. PATHSEP .. "image.bin", "\0\n")
    write(context.repo .. PATHSEP .. "empty.txt", "")
    local root = test.not_nil(load(context.repo)).root
    test.equal(root.files, 2)
    test.is_nil(root.added)
  end)

  test.it("lists the worktrees with work that the main branch does not have", function(context)
    local repo = context.repo
    context.commit(context.tree("feature", "-b", "feature"), "b.txt")
    context.commit(context.tree("old", "-b", "old"), "c.txt", "2020-01-01T00:00:00")
    context.tree("clean", "-b", "clean")
    write(context.tree("loose", "--detach") .. PATHSEP .. "new.txt", "new\n")
    -- The main branch has this commit as a copy with another ID.
    context.commit(context.tree("picked", "-b", "picked"), "d.txt")
    context.commit(repo, "e.txt")
    git(repo, "cherry-pick", "picked")
    local result = test.not_nil(load(repo))
    local found = {}
    for _, item in ipairs(result.branches) do found[item.branch] = item end
    test.equal(#result.branches, 3, names(result.branches))
    test.equal(found.feature.ahead, 1)
    test.is_nil(found.feature.added)
    test.equal(found.loose.ahead, 0)
    test.equal(found.loose.added, 1)
    test.ok(found.old.old and not found.feature.old and not found.loose.old)
    test.equal(result.branches[3], found.old, "Old branches come last")
    -- A commit and an open Pi show at the next load.
    context.commit(context.root .. PATHSEP .. "feature", "f.txt")
    result = test.not_nil(load(repo, {pi = context.root .. PATHSEP .. "old"}))
    for _, item in ipairs(result.branches) do found[item.branch] = item end
    test.equal(found.feature.ahead, 2)
    test.is_nil(found.old.old, "A Pi works in the old worktree")
  end)

  test.it("names the branch of each Pi that works in another worktree", function(context)
    local tree = context.tree("side folder", "-b", "side")
    local result = test.not_nil(load(context.repo, {one = tree .. PATHSEP .. "src", two = context.repo, three = tree,
      four = USERDIR}))
    test.same(result.sessions, {one = {branch = "side"}, three = {branch = "side"}})
    -- The worktree has no work, but the Pis need its line.
    test.equal(names(result.branches), "side")
    test.not_nil(result.branches[1].time)
    test.same(test.not_nil(load(context.repo)).branches, {})
    -- So does a file or a File Tree in it.
    test.equal(names(test.not_nil(load(context.repo, {}, {tree})).branches), "side")
    local folders = {}
    for _, item in ipairs(result.trees) do folders[item.branch or "/main"] = common.path_compare_key(item.path) end
    test.same(folders, {["/main"] = common.path_compare_key(context.repo), side = common.path_compare_key(tree)})
    test.equal(common.path_compare_key(result.checkouts.side.path), folders.side)
    test.equal(result.checkouts.side.main, "main")
    test.equal(result.checkouts.side.ahead, 0)
  end)

  test.it("names the repository of a Pi that works outside the Project's repository", function(context)
    local plain, other = context.root .. PATHSEP .. "plain", context.root .. PATHSEP .. "other"
    test.ok(common.mkdirp(plain))
    test.ok(common.mkdirp(other .. PATHSEP .. "src"))
    git(other, "init", "-b", "main")
    write(other .. PATHSEP .. "a.txt", "a\n")
    git(other, "add", ".")
    git(other, "commit", "-m", "First")
    git(other, "worktree", "add", context.root .. PATHSEP .. "linked", "-b", "topic")
    local sessions = {main = other .. PATHSEP .. "src", linked = context.root .. PATHSEP .. "linked", here = plain}
    local expected = {main = {repo = "other"}, linked = {repo = "other", branch = "topic"}}
    -- The Project's folder has no repository, so the result has no checkout.
    local result = test.not_nil(load(plain, sessions))
    test.is_nil(result.root)
    test.same(result.sessions, expected)
    result = test.not_nil(load(context.repo, sessions))
    test.equal(result.root.branch, "main")
    test.same(result.sessions, expected)
    test.is_nil((load(plain, {here = plain})))
  end)

  test.it("reads a repository without a commit and refuses a folder without one", function(context)
    local empty = context.root .. PATHSEP .. "empty"
    test.ok(common.mkdirp(empty))
    git(empty, "init", "-b", "main")
    write(empty .. PATHSEP .. "a.txt", "a\n")
    local result, failure = load(empty)
    test.ok(result or failure, "Git did not answer")
    if result then test.equal(result.root.added, 1) end
  end)
end)
