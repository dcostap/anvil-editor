local common = require "core.common"
local process = require "core.process"
local test = require "core.test"
local unmerged = require "plugins.git.unmerged"

local function git(cwd, ...)
  local proc = assert(process.start({"git", "-c", "user.name=Test", "-c", "user.email=test@example.com", ...}, {cwd = cwd,
    stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_STDOUT}))
  local code = proc:wait(process.WAIT_INFINITE, 0.01)
  test.equal(code, 0, proc:read_stdout(65536))
end

local function write(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function load(folder)
  local done, overview
  unmerged.load(folder, function(result) done, overview = true, result end)
  local deadline = system.get_time() + 60
  while not done and system.get_time() < deadline do coroutine.yield(0.01) end
  test.ok(done, "Git did not answer")
  return overview
end

test.describe("Unmerged work", function()
  test.before_each(function(context)
    context.root = USERDIR .. PATHSEP .. "git-unmerged"
    context.repo = context.root .. PATHSEP .. "repo"
    test.ok(common.mkdirp(context.repo))
  end)
  test.after_each(function(context) test.ok(test.remove_tree(context.root, 30)) end)

  test.it("lists branches and worktrees with work that the main branch does not have", function(context)
    local repo = context.repo
    git(repo, "init", "-b", "main")
    write(repo .. PATHSEP .. "a.txt", "a\n")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "First")
    git(repo, "branch", "merged")
    for _, name in ipairs {"feature", "dirty", "clean"} do
      git(repo, "worktree", "add", "-b", name, context.root .. PATHSEP .. name)
    end
    git(repo, "worktree", "add", "--detach", context.root .. PATHSEP .. "loose")
    write(context.root .. PATHSEP .. "feature" .. PATHSEP .. "b.txt", "b\n")
    git(context.root .. PATHSEP .. "feature", "add", ".")
    git(context.root .. PATHSEP .. "feature", "commit", "-m", "Add b")
    git(repo, "branch", "unattached", "feature")
    write(context.root .. PATHSEP .. "dirty" .. PATHSEP .. "new.txt", "new\n")
    write(context.root .. PATHSEP .. "loose" .. PATHSEP .. "a.txt", "changed\n")

    local overview = load(repo)
    test.equal(overview.main, "main")
    local found = {}
    for _, item in ipairs(overview.items) do found[item.name] = item end
    test.equal(#overview.items, 4, "Merged and clean branches do not show")
    test.ok(found.unattached.head:match("^%x+$"), "Diff endpoints identify the exact tip")
    test.equal(found.unattached.head, found.feature.head)
    test.same({found.feature.ahead, found.feature.changes, found.feature.subject}, {1, 0, "Add b"})
    test.same({found.dirty.ahead, found.dirty.changes}, {0, 1})
    test.same({found.loose.detached, found.loose.changes, found.loose.subject}, {true, 1, "First"})
    test.ok(common.path_equals(common.normalize_path(found.dirty.path), context.root .. PATHSEP .. "dirty"))
  end)

  test.it("gives nothing outside a repository, or without a main branch", function(context)
    git(context.repo, "init", "-b", "trunk")
    test.is_nil(load(context.repo))
    test.is_nil(load(context.root .. PATHSEP .. "missing"))
  end)

  test.it("tells old branches apart, and how far the main branch is from its upstream", function()
    local now, sep = 100 * 86400, "\x1f"
    local function ref(name, ...) return table.concat({name, "abc123", ...}, sep) end
    local overview = unmerged.collect("main", table.concat({
      ref("main", now, "[ahead 2, behind 1]", "0 0", "Main"),
      ref("old", now - 40 * 86400, "", "3 1", "Old work"),
      ref("kept", now - 50 * 86400, "[gone]", "1 9", "Kept"),
      ref("new", now - 5, "", "2 0", "New" .. sep .. "work"),
      ref("merged", now, "", "0 4", "Merged"),
    }, "\n") .. "\n", {{path = "/w/kept", branch = "kept", changes = nil}}, now)
    test.same({overview.ahead, overview.behind}, {2, 1})
    test.equal(#overview.items, 3)
    test.same({overview.items[1].name, overview.items[1].subject, overview.items[1].old}, {"new", "New" .. sep .. "work"})
    test.same({overview.items[2].name, overview.items[2].old}, {"old", true})
    test.same({overview.items[3].name, overview.items[3].path, overview.items[3].changes, overview.items[3].old}, {"kept", "/w/kept"})
  end)
end)
