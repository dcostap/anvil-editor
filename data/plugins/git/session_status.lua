-- A Project and its Pi Sessions share checkouts. Read each checkout once, never a diff per agent.
local common = require "core.common"
local backend = require "plugins.git.backend"
local unmerged = require "plugins.git.unmerged"
local M = {}

local function git(path, args, done)
  backend.run_git(path, args, {low_priority = true, max_output = 1024 * 1024}, function(result, err)
    done(result and result.stdout, err)
  end)
end

local function label(text)
  local n = 120
  if #text > n then
    while common.is_utf8_cont(text, n + 1) do n = n - 1 end
    text = text:sub(1, n) .. "…"
  end
  return text:gsub("%c", " ")
end

local function read(tree, item, done)
  git(tree.path, {"status", "--porcelain", "-z", "--untracked-files=all"}, function(status)
    if not status then item.failed = true; return done() end
    if status == "" then
      return git(tree.path, {"log", "-1", "--format=%s", tree.head}, function(log)
        if log then item.subject = label(log:match("^[^\r\n]*")) end
        done()
      end)
    end
    local records = backend.parse_status_z(status)
    item.changed = #records
    for _, record in ipairs(records) do
      if record.kind == "untracked" then item.untracked = (item.untracked or 0) + 1 end
    end
    if item.untracked == item.changed then return done() end
    git(tree.path, {"diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", tree.head, "--"}, function(diff)
      if diff then
        local added, removed = 0, 0
        for _, stat in pairs(backend.parse_numstat_z(diff)) do
          added, removed = added + (stat.additions or 0), removed + (stat.deletions or 0)
        end
        if added + removed > 0 then item.added, item.removed = added, removed end
      end
      done()
    end)
  end)
end

function M.load(folder, sessions, done)
  git(folder, {"-c", "core.quotepath=false", "worktree", "list", "--porcelain"}, function(text, err)
    local trees = unmerged.parse_worktrees(text or "")
    local used, result = {}, {sessions = {}}
    local function checkout(path)
      local best
      for _, tree in ipairs(trees) do
        if (not best or #tree.path > #best.path) and
            (common.path_equals(path, tree.path) or common.path_belongs_to(path, tree.path)) then best = tree end
      end
      if not best then return end
      if not used[best] then
        used[best] = {branch = label(best.branch or best.head:sub(1, 8)), linked = best ~= trees[1] or nil}
      end
      return used[best]
    end
    result.root = checkout(folder)
    if not result.root then return done(nil, err and err.message or "Project checkout not found") end
    for id, path in pairs(sessions) do
      local item = checkout(path)
      if item ~= result.root then result.sessions[id] = item end
    end
    local pending = 0
    for _ in pairs(used) do pending = pending + 1 end
    local function finish()
      pending = pending - 1
      if pending == 0 then done(result) end
    end
    for tree, item in pairs(used) do read(tree, item, finish) end
  end)
end

return M
