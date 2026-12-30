-- The Git information of a Project in the Project Sidebar: the checkout of its folder, the worktrees with work that
-- the main branch does not have or with a Pi, and the place of each Pi that works elsewhere.
local core = require "core"
local common = require "core.common"
local worker_pool = require "core.worker_pool"
local backend = require "plugins.git.backend"
local sidebar_git = require "core.sidebar_git"
local M = {}

-- A branch whose last commit is older than this is old, in seconds.
local OLD = 30 * 24 * 60 * 60
-- A worktree that no Pi uses rarely changes. Its files are read again only after this time.
M.IDLE_INTERVAL = 60

-- What is known of each Project folder's repository. A commit never changes, so its time and the commits that it has
-- more than the main branch are read once.
local states = {}

local function git(path, args, done)
  backend.run_git(path, args, {low_priority = true, max_output = 8 * 1024 * 1024}, function(result, err)
    done(result and result.stdout, err)
  end)
end

local function label(text)
  local n = 120
  if #text > n then
    while common.is_utf8_cont(text, n + 1) do n = n - 1 end
    text = text:sub(1, n) .. "…"
  end
  return (text:gsub("%c", " "))
end

-- Runs `step(item, next)` for one item after another, then `done`. Other Git work can start in between.
local function each(items, step, done)
  local index = 0
  local function next_item()
    index = index + 1
    if items[index] == nil then return done() end
    step(items[index], next_item)
  end
  next_item()
end

-- The changes of a checkout against its commit: `added` and `removed` lines, with the lines of untracked files, or
-- the number of changed `files` when Git counts no lines in them. `unknown` when Git cannot read them.
local function read_changes(tree, done)
  git(tree.path, {"status", "--porcelain", "-z", "--untracked-files=all"}, function(status)
    if not status then return done({unknown = true}) end
    if status == "" then return done({}) end
    local records, untracked = backend.parse_status_z(status), {}
    for _, record in ipairs(records) do
      if record.kind == "untracked" then untracked[#untracked + 1] = tree.path .. PATHSEP .. record.path end
    end
    local added, removed = 0, 0
    local function finish(lines)
      added = added + (lines or 0)
      if added + removed > 0 then return done({added = added, removed = removed}) end
      done({files = #records})
    end
    local function count_untracked()
      if #untracked == 0 then return finish() end
      local job = worker_pool.system():submit {kind = "line_counts", payload = {paths = untracked},
        on_result = function(message) finish(message.payload.lines) end,
        on_error = function() finish() end}
      if not job then finish() end
    end
    if #untracked == #records then return count_untracked() end
    git(tree.path, {"diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", tree.head, "--"}, function(diff)
      for _, stat in pairs(backend.parse_numstat_z(diff or "")) do
        added, removed = added + (stat.additions or 0), removed + (stat.deletions or 0)
      end
      count_untracked()
    end)
  end)
end

-- The commits of each tree that `main` does not have. A commit that `main` has as a copy, such as after a
-- cherry-pick, does not count.
local function read_ahead(folder, main, trees, state, done)
  local known = {}
  each(trees, function(tree, next_tree)
    local key = main .. tree.head
    known[key] = state.ahead[key] or tree.head == main and 0 or nil
    if known[key] then return next_tree() end
    git(folder, {"rev-list", "--count", "--right-only", "--cherry-pick", "--no-merges", main .. "..." .. tree.head},
      function(count)
        known[key] = tonumber(count and count:match("%d+"))
        next_tree()
      end)
  end, function()
    state.ahead = known
    for _, tree in ipairs(trees) do tree.ahead = known[main .. tree.head] or 0 end
    done()
  end)
end

local function read_times(folder, trees, state, done)
  local args = {"log", "--no-walk=unsorted", "--format=%H %ct"}
  local known, asked = {}, {}
  for _, tree in ipairs(trees) do
    known[tree.head] = state.times[tree.head]
    -- A repository without a commit has a head of zeros.
    if not known[tree.head] and not asked[tree.head] and tree.head:find("[^0]") then
      args[#args + 1], asked[tree.head] = tree.head, true
    end
  end
  state.times = known
  if not next(asked) then return done() end
  git(folder, args, function(text)
    for head, time in (text or ""):gmatch("(%x+) (%d+)") do known[head] = tonumber(time) end
    done()
  end)
end

-- The worktree of `trees` that contains `path`.
local function checkout(trees, path)
  local best
  for _, tree in ipairs(trees) do
    if (not best or #tree.path > #best.path) and
        (common.path_equals(path, tree.path) or common.path_belongs_to(path, tree.path)) then best = tree end
  end
  return best
end

local function folder_name(path) return path:match("[^/\\]+$") or path end

-- The worktrees of `git worktree list --porcelain`, without bare repositories and deleted folders.
local function parse_worktrees(text)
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

local function list_worktrees(folder, done)
  git(folder, {"-c", "core.quotepath=false", "worktree", "list", "--porcelain"}, function(text, err)
    done(parse_worktrees(text or ""), err)
  end)
end

-- Names the repository of each Pi in `sessions` that works outside the Project's repository, and its branch when
-- that is not the main branch, and adds its checkout. A Pi outside every repository gets no name.
local function read_places(sessions, result, done)
  local paths, seen = {}, {}
  for _, path in pairs(sessions) do
    if not seen[path] then seen[path], paths[#paths + 1] = true, path end
  end
  each(paths, function(path, next_path)
    list_worktrees(path, function(trees)
      local tree = checkout(trees, path)
      if tree then
        local branch = tree.branch or tree ~= trees[1] and folder_name(tree.path) or nil
        if branch == "main" or branch == "master" then branch = nil end
        local place = {repo = label(folder_name(trees[1].path)), branch = branch and label(branch)}
        for id, other in pairs(sessions) do if other == path then result.sessions[id] = place end end
        local name = sidebar_git.place_name(place)
        if not result.checkouts[name] then
          result.checkouts[name] = {path = tree.path}
          result.trees[#result.trees + 1] = {path = tree.path, branch = name}
        end
      end
      next_path()
    end)
  end, done)
end

---Reads the repository of the Project `folder`. `sessions` has the directory of each Pi, by its Terminal Session ID,
---and `used` lists other folders that Tabs show.
---`done` gets the `root` checkout, the `branches` of the other worktrees with work or a Tab, newest first and `old`
---ones last, in `sessions` the `branch` of each Pi in another worktree, or the `repo` of a Pi in another repository.
---`trees` lists all these checkouts for `panes.set_trees`, and `checkouts` has their details by branch, or "/main".
---Without a repository there is no `root`, and without anything to show `done` gets nil.
function M.load(folder, sessions, used, done)
  local state = states[folder] or {ahead = {}, times = {}, changes = {}, checked = -math.huge}
  states[folder] = state
  list_worktrees(folder, function(trees, err)
    local root = checkout(trees, folder)
    -- The Project's name already tells its folder. Another detached worktree has only the folder's name.
    for _, tree in ipairs(trees) do
      tree.name = label(tree.branch or tree == root and tree.head:sub(1, 8) or folder_name(tree.path))
    end
    local result, open, elsewhere = {branches = {}, sessions = {}, trees = {}, checkouts = {}}, {}, {}
    for _, path in ipairs(used) do
      local tree = checkout(trees, path)
      if tree then open[tree] = true end
    end
    if root then open[root] = true end
    for id, path in pairs(sessions) do
      local tree = checkout(trees, path)
      if tree and tree ~= root then result.sessions[id], open[tree] = {branch = tree.name}, true
      elseif not tree and not common.path_equals(path, folder) then elsewhere[id] = path end
    end
    local now = system.get_time()
    local all = now - state.checked >= M.IDLE_INTERVAL and (not core.window or system.app_has_focus(core.window))
    if all then state.checked = now end
    local function describe(tree)
      local changes = state.changes[tree.path]
      return {branch = tree.name, time = state.times[tree.head], added = changes.added, removed = changes.removed,
        files = changes.files, unknown = changes.unknown}
    end
    local main_name
    local function finish()
      result.root = describe(root)
      for _, tree in ipairs(trees) do
        result.trees[#result.trees + 1] = {path = tree.path, branch = tree ~= root and tree.name or nil}
        result.checkouts[tree == root and "/main" or tree.name] = {path = tree.path, name = tree.name, head = tree.head,
          ahead = tree ~= root and tree.ahead or 0, main = main_name}
        local changes = state.changes[tree.path]
        if tree ~= root and (open[tree] or tree.ahead > 0 or changes.added or changes.files or changes.unknown) then
          local item = describe(tree)
          item.ahead = tree.ahead
          item.old = not open[tree] and os.time() - (item.time or 0) >= OLD or nil
          result.branches[#result.branches + 1] = item
        end
      end
      table.sort(result.branches, function(a, b)
        if a.old ~= b.old then return b.old == true end
        if a.time ~= b.time then return (a.time or 0) > (b.time or 0) end
        return a.branch < b.branch
      end)
      done(result)
    end
    read_places(elsewhere, result, function()
      if not root then
        return done(next(result.sessions) and result or nil, err and err.message or "Project checkout not found")
      end
      git(folder, {"for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/heads/main", "refs/heads/master"}, function(refs)
        local main
        main, main_name = (refs or ""):match("(%x+) ([^\r\n]+)")
        read_ahead(folder, main or root.head, trees, state, function()
          read_times(folder, trees, state, function()
            local known = {}
            each(trees, function(tree, next_tree)
              local old = state.changes[tree.path]
              known[tree.path] = old
              if old and old.head == tree.head and not open[tree] and not all then return next_tree() end
              read_changes(tree, function(changes)
                changes.head, known[tree.path] = tree.head, changes
                next_tree()
              end)
            end, function()
              state.changes = known
              finish()
            end)
          end)
        end)
      end)
    end)
  end)
end

return M
