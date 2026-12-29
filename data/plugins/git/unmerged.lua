-- The work that the main branch does not have yet: branches with commits of their own, and worktrees with commits or
-- changed files. Work that an agent left in a worktree stays here until it is merged or dropped.
local backend = require "plugins.git.backend"

local M = {}

-- An unmerged branch without a worktree is old after this time.
M.OLD = 30 * 24 * 60 * 60

local SEP = "\x1f"
local REF_FORMAT = "--format=" .. table.concat({"%(refname:lstrip=2)", "%(objectname)", "%(committerdate:unix)", "%(upstream:track)",
  "%(ahead-behind:refs/heads/{main})", "%(subject)"}, SEP)

---The worktrees of `git worktree list --porcelain`, without bare repositories and deleted folders.
function M.parse_worktrees(text)
  local list = {}
  for block in (text:gsub("\r", "") .. "\n\n"):gmatch("(.-)\n\n") do
    block = "\n" .. block
    local path, head = block:match("\nworktree ([^\n]+)"), block:match("\nHEAD (%x+)")
    if path and head and not block:find("\nprunable") then
      list[#list + 1] = {path = backend.from_git_output_path(path), head = head, branch = block:match("\nbranch refs/heads/([^\n]+)")}
    end
  end
  return list
end

---The number of changed files in `git status --porcelain`.
function M.count_changes(text)
  local count = 0
  for line in text:gmatch("[^\r\n]+") do if line ~= "" then count = count + 1 end end
  return count
end

---Joins the branches of `refs` with their worktrees. A worktree has `changes`, or nil when Git could not read them, and
---without a branch also `ahead`, `time` and `subject`. The newest commit comes first.
function M.collect(main, refs, worktrees, now)
  local overview, by_branch = {main = main, ahead = 0, behind = 0, items = {}}, {}
  local function add(item)
    if item.ahead > 0 or item.changes ~= 0 then overview.items[#overview.items + 1] = item end
  end
  for _, worktree in ipairs(worktrees) do
    if worktree.branch then by_branch[worktree.branch] = worktree
    else
      add {name = worktree.path:match("([^/\\]+)[/\\]*$") or worktree.path, detached = true, head = worktree.head,
        path = worktree.path, changes = worktree.changes, ahead = worktree.ahead or 0, time = worktree.time or 0,
        subject = worktree.subject or ""}
    end
  end
  for line in refs:gmatch("[^\r\n]+") do
    local name, head, time, track, counts, subject = line:match("^(.-)" .. SEP .. "(%x+)" .. SEP .. "(.-)" .. SEP .. "(.-)" .. SEP .. "(.-)" .. SEP .. "(.*)$")
    if name == main then
      overview.ahead, overview.behind = tonumber(track:match("ahead (%d+)")) or 0, tonumber(track:match("behind (%d+)")) or 0
    elseif name then
      local worktree = by_branch[name]
      local item = {name = name, head = head, ahead = tonumber(counts:match("^(%d+)")) or 0, time = tonumber(time) or 0,
        subject = subject, path = worktree and worktree.path, changes = 0}
      if worktree then item.changes = worktree.changes end
      item.old = not worktree and now - item.time >= M.OLD or nil
      add(item)
    end
  end
  table.sort(overview.items, function(a, b)
    if a.time ~= b.time then return a.time > b.time end
    return a.name < b.name
  end)
  return overview
end

---Reads the work of the repository of `folder`. `done` gets it, or nil without a repository or a main branch.
function M.load(folder, done)
  local function git(cwd, args, reply)
    backend.run_git(cwd, args, {}, function(result, err) reply(not err and result and result.stdout or nil) end)
  end
  git(folder, {"for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/main", "refs/heads/master"}, function(names)
    local main = names and names:match("[^\r\n]+")
    if not main then return done(nil) end
    local refs, worktrees
    local waiting = 2
    local function finish()
      waiting = waiting - 1
      if waiting == 0 then done(refs and M.collect(main, refs, worktrees or {}, os.time()) or nil) end
    end
    git(folder, {"for-each-ref", (REF_FORMAT:gsub("{main}", function() return main end)), "refs/heads"}, function(text)
      refs = text
      finish()
    end)
    git(folder, {"worktree", "list", "--porcelain"}, function(text)
      worktrees = M.parse_worktrees(text or "")
      for index = #worktrees, 1, -1 do if worktrees[index].branch == main then table.remove(worktrees, index) end end
      for _, worktree in ipairs(worktrees) do
        waiting = waiting + 1
        git(worktree.path, {"status", "--porcelain", "--untracked-files=all"}, function(status)
          worktree.changes = status and M.count_changes(status)
          finish()
        end)
        if not worktree.branch then
          waiting = waiting + 2
          git(folder, {"rev-list", "--count", "refs/heads/" .. main .. ".." .. worktree.head}, function(count)
            worktree.ahead = tonumber(count and count:match("%d+"))
            finish()
          end)
          git(folder, {"log", "-1", "--format=%ct" .. SEP .. "%s", worktree.head}, function(log)
            local time, subject = (log or ""):match("^(%d+)" .. SEP .. "([^\r\n]*)")
            worktree.time, worktree.subject = tonumber(time), subject
            finish()
          end)
        end
      end
      finish()
    end)
  end)
end

---Opens the whole work of `item` in the Git View: its commits since it left the main branch, with the changed files of
---its worktree. Without commits, it opens the Local Changes Diff of the worktree.
function M.open(project, main, item)
  local git_view = require "plugins.git_view"
  local core = require "core"
  -- A worktree is another folder of the same repository, so it needs no Project of its own.
  local place = item.path and {path = require("core.common").normalize_path(item.path)} or project
  if item.ahead == 0 then return git_view.open_local_changes(place) end
  backend.run_git(project.path, {"merge-base", "refs/heads/" .. main, item.head}, {}, function(result, err)
    local base = not err and result and result.stdout:match("%x+")
    if not base then return core.warn("Git View: %s and %s have no common commit", item.name, main) end
    git_view.open_diff(place, {left = base, right = not item.path and item.head or nil, title = item.name,
      place = {placement = "new", focus = true}}, function(opened)
        if opened.error then core.warn("Git View: Cannot open %s: %s", item.name, opened.error) end
      end)
  end)
end

return M
