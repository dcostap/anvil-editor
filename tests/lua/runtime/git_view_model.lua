local test = require "core.test"
local config = require "core.config"
local core = require "core"
local common = require "core.common"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local process = require "core.process"

local Model = require "plugins.git.model"

local real_backend = require "plugins.git.backend"

local function run_command(args, cwd)
  local proc = process.start(args, {
    cwd = cwd,
    stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_PIPE,
  })
  if not proc then return nil end
  local code = proc:wait(process.WAIT_INFINITE, 0.01)
  return code, proc:read_stdout(16 * 1024 * 1024) or "", proc:read_stderr(1024 * 1024) or ""
end

local function wait_until(predicate, timeout, message)
  local deadline = system.get_time() + (timeout or 5)
  while system.get_time() < deadline do
    if predicate() then return end
    coroutine.yield(0.01)
  end
  test.fail(message or "timed out waiting", 2)
end

local function fake_backend(status_output, log_output)
  return {
    repo_for_path = function(path) return { root = path } end,
    build_log_args = function(opts) return { "log", tostring(opts and opts.offset or "") } end,
    parse_status_z = real_backend.parse_status_z,
    parse_status_v2_z = function(output)
      return output:match("^[12u?!] ")
        and real_backend.parse_status_v2_z(output)
        or real_backend.parse_status_z(output)
    end,
    parse_log_page = real_backend.parse_log_page,
    WORKING_TREE = real_backend.WORKING_TREE,
    INDEX = real_backend.INDEX,
    EMPTY_TREE = real_backend.EMPTY_TREE,
    diff_endpoint_for_commit = real_backend.diff_endpoint_for_commit,
    changed_files = function(repo, left, right, opts, callback)
      callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end,
    file_at = function(repo, rev, relpath, opts, callback)
      callback(tostring(rev) .. ":" .. relpath, nil)
      return { cancel = function() end }
    end,
    file_history = function(repo, relpath, opts, callback)
      local stdout = table.concat({
        table.concat({"def456", "", "Ada", "ada@example.test", "1710000000", "HEAD", "History", ""}, "\0"),
        "",
      }, "\30")
      callback(real_backend.parse_log_page(stdout, { limit = opts and opts.limit or 500 }), nil)
      return { cancel = function() end }
    end,
    selection_history = function(repo, relpath, start_line, end_line, opts, callback)
      local stdout = table.concat({
        table.concat({"sel789", "", "Ada", "ada@example.test", "1710000000", "HEAD", "Selection", ""}, "\0"),
        "",
      }, "\30")
      callback(real_backend.parse_log_page(stdout, { limit = opts and opts.limit or 500 }), nil)
      return { cancel = function() end }
    end,
    run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = status_output or "" }, nil)
      else
        callback({ code = 0, stdout = log_output or "" }, nil)
      end
      return { cancel = function() end }
    end,
  }
end

local function one_record(hash, subject)
  return table.concat({hash, "", "Ada", "ada@example.test", "1710000000", "HEAD", subject, ""}, "\0")
end

local function log_output(records)
  local out = {}
  for _, record in ipairs(records or { { "abc123", "Initial" } }) do
    out[#out + 1] = one_record(record[1], record[2])
  end
  out[#out + 1] = ""
  return table.concat(out, "\30")
end

test.describe("plugins.git.model", function()
  test.before_each(function(context)
    context.get_file_info = system.get_file_info
    system.get_file_info = function(path, ...)
      local fake_root = common.normalize_path("C:/repo")
      local normalized = common.normalize_path(path)
      if common.path_equals(normalized, fake_root)
          or common.path_belongs_to(normalized, fake_root) then
        return nil
      end
      return context.get_file_info(path, ...)
    end
  end)

  test.after_each(function(context)
    system.get_file_info = context.get_file_info
  end)

  test.test("creates a permanent Log tab", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", "") })
    local tab = model:log_tab()
    test.equal(tab.id, "log")
    test.equal(tab.kind, "log")
    test.equal(tab.closable, false)
  end)

  test.test("adds Local Unstaged Changes above HEAD when the repository has changes", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local backend = fake_backend(status, log_output())
    backend.changed_file_stats = function(repo, left, right, opts, callback)
      callback({ ["src/app.lua"] = { additions = 4, deletions = 2 } }, nil)
      return { cancel = function() end }
    end
    backend.changed_file_sizes = function(repo, records, left, right, opts, callback)
      callback({ [1] = 1536 }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    local done = false
    model:refresh_log(function() done = true end)

    test.equal(done, true)
    local commits = model:log_tab().commits
    test.equal(#commits, 2)
    test.equal(commits[1].kind, "working_tree")
    test.equal(commits[1].subject, "Local Unstaged Changes")
    test.equal(commits[1].hash, nil)
    test.equal(commits[1].parents[1], "abc123")
    test.equal(commits[1].changed_files[1].path, "src/app.lua")
    test.same(commits[1].changed_files[1].stat, { additions = 4, deletions = 2 })
    test.equal(commits[1].changed_files[1].size, 1536)
    test.equal(commits[2].hash, "abc123")
    test.equal(model:selected_commit(), commits[1])
    test.equal(model:get_state().tabs[1].selected_commit_hash, nil)

    model:refresh_log()
    test.equal(model:selected_commit().kind, "working_tree")

    local diff = model:open_selected_commit_diff()
    test.equal(diff.left, real_backend.INDEX)
    test.equal(diff.right, real_backend.WORKING_TREE)
  end)

  test.it("omits Local Changes when the repository and open Buffers are clean", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })

    model:refresh_log()

    local commits = model:log_tab().commits
    test.equal(#commits, 1)
    test.equal(commits[1].hash, "abc123")
  end)

  test.it("falls back to HEAD when selected Local Changes become clean", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local backend = fake_backend("", log_output())
    backend.run_git = function(repo, args, opts, callback)
      local stdout = args[1] == "status" and status or log_output()
      callback({ code = 0, stdout = stdout }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()
    test.equal(model:selected_commit().kind, "working_tree")
    status = ""
    model:refresh_log()

    test.equal(model:selected_commit().hash, "abc123")
  end)

  test.it("loads the repository commit total independently from Local Changes", function()
    local backend = fake_backend("", log_output())
    local status_calls = 0
    local run_git = backend.run_git
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then status_calls = status_calls + 1 end
      return run_git(repo, args, opts, callback)
    end
    backend.commit_count = function(repo, opts, callback)
      callback(1234, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()

    test.equal(model:log_tab().total_commits, 1234)
    test.equal(status_calls, 1)
  end)

  test.it("keeps a valid Git Log when commit counting fails", function()
    local backend = fake_backend("", log_output())
    backend.commit_count = function(repo, opts, callback)
      callback(nil, { kind = "output_too_large", message = "count failed" })
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()

    test.equal(model:log_tab().error, nil)
    test.equal(model:log_tab().commits[1].hash, "abc123")
  end)

  test.test("shows a Git Log error when status loading fails", function()
    local backend = fake_backend("", log_output())
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback(nil, { kind = "exit", message = "status failed" })
      else
        callback({ code = 0, stdout = log_output() }, nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()

    test.equal(model:log_tab().error.message, "status failed")
  end)

  test.test("refreshes for a completed shared Git status update once a view presents it", function()
    local status_callback
    local subscriptions, lookups, log_calls = 0, 0, 0
    local model
    local service = {
      subscribe = function(_, owner, callback)
        subscriptions = subscriptions + 1
        status_callback = callback
        test.equal(owner, model)
      end,
      unsubscribe = function() end,
      lookup = function() lookups = lookups + 1 end,
    }
    local backend = fake_backend("", log_output())
    local run_git = backend.run_git
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "log" then log_calls = log_calls + 1 end
      return run_git(repo, args, opts, callback)
    end
    model = Model.new({ path = "C:/repo" }, {
      backend = backend,
      status_service = service,
    })

    model:refresh_log()
    test.equal(subscriptions, 1)
    test.equal(lookups, 1)
    test.equal(log_calls, 1)

    status_callback("C:/repo", "filesystem", nil)
    test.equal(log_calls, 1, "a shared update waits for a presenting Git View")
    model:flush_shared_refresh()
    test.equal(log_calls, 2)
  end)

  test.test("surfaces shared Git status errors without refreshing", function()
    local status_callback
    local log_calls = 0
    local service = {
      subscribe = function(_, _, callback) status_callback = callback end,
      unsubscribe = function() end,
      lookup = function() end,
    }
    local backend = fake_backend("", log_output())
    local run_git = backend.run_git
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "log" then log_calls = log_calls + 1 end
      return run_git(repo, args, opts, callback)
    end
    local model = Model.new({ path = "C:/repo" }, {
      backend = backend,
      status_service = service,
    })

    model:refresh_log()
    local status_err = { kind = "exit", message = "shared status failed" }
    status_callback("C:/repo", "refresh", status_err)

    test.equal(log_calls, 1)
    test.equal(model:log_tab().error, status_err)
    status_callback("C:/repo", "refresh", nil)
    model:flush_shared_refresh()
    test.equal(log_calls, 2)
    test.equal(model:log_tab().error, nil)
  end)

  test.test("refresh loads changed files for initially selected log commit details", function()
    local backend = fake_backend("", log_output())
    local changed_file_calls = 0
    backend.changed_files = function(repo, left, right, opts, callback)
      changed_file_calls = changed_file_calls + 1
      callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()

    test.equal(changed_file_calls, 1)
    test.equal(model:selected_commit().changed_files[1].new_path, "src/app.lua")
  end)

  test.it("retains loaded commit details through a seamless Log refresh", function()
    local backend = fake_backend("", log_output())
    local changed_file_calls = 0
    backend.changed_files = function(repo, left, right, opts, callback)
      changed_file_calls = changed_file_calls + 1
      callback({ { status = "modified", path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()
    model:refresh_log()

    test.equal(changed_file_calls, 1)
    test.equal(model:selected_commit().changed_files[1].path, "src/app.lua")
  end)

  test.test("ignores stale refresh results and cancels older jobs", function()
    local callbacks = {}
    local cancelled = 0
    local backend = fake_backend("", "")
    backend.run_git = function(repo, args, opts, callback)
      callbacks[#callbacks + 1] = { args = args, callback = callback }
      return { cancel = function() cancelled = cancelled + 1 end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    model:refresh_log()
    test.equal(cancelled, 2)
    callbacks[1].callback({ code = 0, stdout = "" }, nil)
    callbacks[2].callback({ code = 0, stdout = "" }, nil)
    callbacks[3].callback({ code = 0, stdout = log_output() }, nil)
    callbacks[4].callback({ code = 0, stdout = "" }, nil)

    local commits = model:log_tab().commits
    test.equal(#commits, 1)
    test.equal(commits[1].hash, "abc123")
  end)

  test.test("opens and reuses commit diff tabs with loaded file content", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    local again = model:open_selected_commit_diff()

    test.equal(tab, again)
    test.equal(tab.kind, "commit_diff")
    test.equal(tab.closable, true)
    test.equal(#tab.changed_files, 1)
    test.equal(tab.left_text, real_backend.EMPTY_TREE .. ":src/app.lua")
    test.equal(tab.right_text, "abc123:src/app.lua")
  end)

  test.test("apply_state invalidates in-flight file history callbacks", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_history = function(repo, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    local queued = 0
    model:load_file_history(tab, function() queued = queued + 1 end)
    model:apply_state({ repo = { root = "C:/repo" }, tabs = { { id = "log", kind = "log" } } })
    callbacks[1](real_backend.parse_log_page(log_output(), { limit = 500 }), nil)
    test.equal(queued, 0)
    test.equal(model:log_tab().id, "log")
  end)

  test.test("queues callbacks for in-flight file history loads", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_history = function(repo, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    local queued = 0
    model:load_file_history(tab, function() queued = queued + 1 end)
    callbacks[1](real_backend.parse_log_page(log_output(), { limit = 500 }), nil)
    test.equal(queued, 1)
  end)

  test.test("refresh invalidates in-flight file history loads without cancelled errors", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_history = function(repo, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    test.equal(tab.loading, true)
    model:refresh_log()
    callbacks[1](nil, { kind = "cancelled", message = "cancelled" })
    test.equal(tab.loading, true)
    test.equal(tab.error, nil)
    callbacks[2](real_backend.parse_log_page(log_output(), { limit = 500 }), nil)
    test.equal(tab.loading, false)
    test.equal(tab.commits[1].hash, "abc123")
  end)

  test.it("ignores a File History result after its View is disposed", function()
    local history_callback
    local backend = fake_backend("", log_output())
    backend.file_history = function(repo, relpath, opts, callback)
      history_callback = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local presented = 0
    local tab = model:open_file_history("src/app.lua", function() presented = presented + 1 end)

    model:dispose_tab(tab)
    history_callback(real_backend.parse_log_page(log_output(), { limit = 500 }), nil)

    test.equal(presented, 0)
    test.equal(#tab.commits, 0)
  end)

  test.it("ignores cancelled File History preview callbacks after refresh invalidation", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model.repo = { root = "C:/repo" }
    local tab = {
      id = "history-preview-race",
      kind = "file_history",
      relpath = "src/app.lua",
      commits = { { hash = "abc123", parents = { "parent" } } },
      selected_commit = 1,
    }
    model.tabs[#model.tabs + 1] = tab
    model:load_history_preview(tab)

    model:invalidate_history_loads()
    for _, callback in ipairs(callbacks) do
      callback(nil, { kind = "cancelled", message = "cancelled" })
    end

    test.equal(tab.preview_error, nil)
  end)

  test.it("restarts an interrupted Commit Diff load after Log refresh", function()
    local file_callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      file_callbacks[#file_callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    test.equal(#file_callbacks, 2)

    model:refresh_log()

    test.equal(tab.loading_file, true)
    test.equal(#file_callbacks, 4)
  end)

  test.test("serializes and restores lightweight tab state", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local diff_tab = model:open_selected_commit_diff()
    model:open_file_history("src/app.lua")
    local selection_tab = model:open_selection_history("src/app.lua", 3, 7)
    selection_tab.selected_commit = 1
    diff_tab.left_text = "large content must not persist"
    diff_tab.right_text = "large content must not persist"
    diff_tab.file_tree_collapsed = { src = true }
    diff_tab.file_scroll = 55
    diff_tab.notes = { ["src/app.lua"] = { { side = 2, line = 4, end_line = 6, text = "Why this changed" } } }
    model.details_tree_collapsed = { abc123 = { src = true } }
    local state = model:get_state()
    local restored = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()), state = state })

    test.equal(#restored.tabs, 4)
    test.equal(restored:find_tab(diff_tab.id).left_text, nil)
    test.equal(restored:find_tab(diff_tab.id).right_text, nil)
    test.equal(restored:find_tab(diff_tab.id).file_tree_collapsed.src, true)
    test.equal(restored:find_tab(diff_tab.id).file_scroll, 55)
    test.same(restored:find_tab(diff_tab.id).notes,
      { ["src/app.lua"] = { { side = 2, line = 4, end_line = 6, text = "Why this changed" } } })
    test.equal(restored.details_tree_collapsed.abc123.src, true)
    test.equal(restored:find_tab(selection_tab.id).history_context.type, "selection")
    test.equal(restored:find_tab(selection_tab.id).history_context.start_line, 3)
    test.equal(restored:get_state().tabs[4].selected_commit_hash, "sel789")
  end)

  test.test("restored file history keeps saved scroll through first refresh", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    tab.scroll = 77
    local restored = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()), state = model:get_state() })
    local restored_tab = restored:find_tab(tab.id)

    restored:refresh_log()
    test.equal(restored_tab.scroll, 77)
  end)

  test.test("restored log selection anchor survives until later page loads", function()
    local old_page_size = config.plugins.git.log_page_size
    config.plugins.git.log_page_size = 1
    local backend = fake_backend("", "")
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = "" }, nil)
      elseif args[2] == "1" then
        callback({ code = 0, stdout = log_output({ { "bbb222", "Second" } }) }, nil)
      else
        callback({ code = 0, stdout = log_output({ { "aaa111", "First" }, { "bbb222", "Second" } }) }, nil)
      end
      return { cancel = function() end }
    end
    local restored = Model.new({ path = "C:/repo" }, {
      backend = backend,
      state = {
        repo = { root = "C:/repo" },
        tabs = { { id = "log", kind = "log", selected_commit = 1, selected_commit_hash = "bbb222" } },
      },
    })

    restored:refresh_log()
    test.equal(restored:log_tab().selected_commit_hash, "bbb222")
    test.equal(restored:get_state().tabs[1].selected_commit_hash, "bbb222")
    test.equal(restored:selected_commit(), nil)
    restored:load_more_log()
    test.equal(restored:selected_commit().hash, "bbb222")
    test.equal(restored:log_tab().selected_commit_hash, "bbb222")
    config.plugins.git.log_page_size = old_page_size
  end)

  test.test("resolved log selection anchor preserves selection when newer commits appear", function()
    local backend = fake_backend("", log_output({ { "bbb222", "Second" } }))
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    model:select_log_index(1)
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = "" }, nil)
      else
        callback({ code = 0, stdout = log_output({ { "aaa111", "New" }, { "bbb222", "Second" } }) }, nil)
      end
      return { cancel = function() end }
    end

    model:refresh_log()
    test.equal(model:selected_commit().hash, "bbb222")
  end)

  test.test("restored log selection anchor does not override later user selection", function()
    local backend = fake_backend("", log_output({ { "aaa111", "First" }, { "bbb222", "Second" } }))
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    model:select_log_index(1)
    local restored = Model.new({ path = "C:/repo" }, { backend = backend, state = model:get_state() })

    restored:refresh_log()
    test.equal(restored:selected_commit().hash, "aaa111")
    restored:select_log_index(2)
    restored:refresh_log()
    test.equal(restored:selected_commit().hash, "bbb222")
  end)

  test.test("restored diff tabs reselect files by path after lazy reload", function()
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
      }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local diff_tab = model:open_selected_commit_diff()
    model:select_diff_file(diff_tab, 2)

    backend.changed_files = function(repo, left, right, opts, callback)
      callback({
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
      }, nil)
      return { cancel = function() end }
    end
    local restored = Model.new({ path = "C:/repo" }, { backend = backend, state = model:get_state() })
    local restored_tab = restored:find_tab(diff_tab.id)
    restored:load_view(restored_tab)
    test.equal(restored_tab.selected_file, 1)
    test.equal(restored_tab.changed_files[1].new_path, "b.lua")
  end)

  test.test("loading a restored Commit Diff View reloads changed files", function()
    local changed_calls = 0
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      changed_calls = changed_calls + 1
      callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local diff_tab = model:open_selected_commit_diff()
    local state = model:get_state()
    local restored = Model.new({ path = "C:/repo" }, { backend = backend, state = state })

    changed_calls = 0
    restored:load_view(restored:find_tab(diff_tab.id))
    test.equal(changed_calls, 1)
    test.equal(#restored:find_tab(diff_tab.id).changed_files, 1)
  end)

  test.test("selection history loads a Diff preview for the selected revision", function()
    local backend = fake_backend("", log_output())
    local changed_file_calls = 0
    backend.changed_files = function(repo, left, right, opts, callback)
      changed_file_calls = changed_file_calls + 1
      callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    changed_file_calls = 0

    local tab = model:open_selection_history("src/app.lua", 1, 1)

    test.equal(changed_file_calls, 0)
    test.equal(tab.preview_right_text, "sel789:src/app.lua")
  end)

  test.it("uses Git-tracked block coordinates for historical Selection previews", function()
    local backend = fake_backend("", log_output())
    local file_at_calls = 0
    backend.file_at = function(repo, rev, relpath, opts, callback)
      file_at_calls = file_at_calls + 1
      callback("wrong fixed-line content", nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selection_history("src/app.lua", 20, 21)
    tab.commits = { {
      hash = "tracked", parents = { "parent" }, subject = "Move block",
      selection_diff = {
        left_text = "old block", right_text = "moved block",
        left_start_line = 20, right_start_line = 42,
      },
    } }
    tab.selected_commit = 1
    file_at_calls = 0

    model:load_history_preview(tab)

    test.equal(tab.preview_left_text, "old block")
    test.equal(tab.preview_right_text, "moved block")
    test.equal(tab.preview_source_line, 42)
    test.equal(file_at_calls, 0)
  end)

  test.test("opens and reuses selection history tabs distinct from file history", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local file_tab = model:open_file_history("src/app.lua")
    local sel_tab = model:open_selection_history("src/app.lua", 3, 7)
    local again = model:open_selection_history("src/app.lua", 3, 7)

    test.equal(sel_tab, again)
    test.ok(sel_tab.id ~= file_tab.id)
    test.equal(sel_tab.history_context.type, "selection")
    test.equal(sel_tab.history_context.start_line, 3)
    test.equal(sel_tab.history_context.end_line, 7)
    test.equal(sel_tab.commits[1].hash, "sel789")
  end)

  test.test("a File History View supplies its selected commit explicitly", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local history = model:open_file_history("src/app.lua")
    test.equal(model:selected_commit(history).hash, "def456")
    local tab = model:open_selected_commit_diff(history)
    test.equal(tab.commit.hash, "def456")
  end)

  test.test("failed refresh marks Git tabs instead of reloading with nil repo", function()
    local lookups = 0
    local history_calls = 0
    local changed_calls = 0
    local backend = fake_backend(table.concat({ " M src/app.lua", "" }, "\0"), log_output())
    backend.repo_for_path = function(path)
      lookups = lookups + 1
      if lookups == 1 then return { root = path } end
      return nil, { kind = "not_in_repository", message = "not in repo" }
    end
    backend.changed_files = function(repo, left, right, opts, callback)
      changed_calls = changed_calls + 1
      callback({ { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } }, nil)
      return { cancel = function() end }
    end
    backend.file_history = function(repo, relpath, opts, callback)
      history_calls = history_calls + 1
      callback(real_backend.parse_log_page(log_output(), { limit = 500 }), nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local history_tab = model:open_file_history("src/app.lua")
    local diff_tab = model:open_working_tree_diff()
    test.equal(history_calls, 1)
    test.equal(changed_calls, 1)
    model:refresh_log()
    test.equal(model.repo, nil)
    test.equal(history_calls, 1)
    test.equal(changed_calls, 1)
    test.equal(history_tab.error.kind, "not_in_repository")
    test.equal(diff_tab.error.kind, "not_in_repository")
  end)

  test.test("refresh replaces file history without resetting its scroll", function()
    local history_calls = 0
    local backend = fake_backend("", log_output())
    backend.file_history = function(repo, relpath, opts, callback)
      history_calls = history_calls + 1
      local hash = history_calls == 1 and "old111" or "new222"
      local stdout = table.concat({
        table.concat({hash, "", "Ada", "ada@example.test", "1710000000", "HEAD", "History", ""}, "\0"),
        "",
      }, "\30")
      callback(real_backend.parse_log_page(stdout, { limit = opts and opts.limit or 500 }), nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    tab.scroll = 999
    test.equal(tab.commits[1].hash, "old111")
    model:refresh_log()
    test.equal(tab.commits[1].hash, "new222")
    test.equal(tab.scroll, 999)
  end)

  test.test("opens and reuses file history tabs", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    local again = model:open_file_history("src/app.lua")

    test.equal(tab, again)
    test.equal(tab.kind, "file_history")
    test.equal(tab.closable, true)
    test.equal(tab.relpath, "src/app.lua")
    test.equal(#tab.commits, 1)
    test.equal(tab.commits[1].hash, "def456")
  end)

  test.it("reports an existing File History View while its preview loads", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")
    tab.preview_loading = true
    local ready

    local again = model:open_file_history("src/app.lua", function(_, _, candidate)
      ready = candidate
    end)

    test.equal(again, tab)
    test.equal(ready, tab)
  end)

  test.it("loads both historical paths across a File History rename", function()
    local requested = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      requested[#requested + 1] = rev .. ":" .. relpath
      callback(rev .. ":" .. relpath, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/new.lua")
    tab.commits = { {
      hash = "renamed", parents = { "parent" }, subject = "Rename",
      history_parent_path = "src/old.lua", history_path = "src/new.lua",
    } }
    tab.selected_commit = 1
    requested = {}

    model:load_history_preview(tab)

    test.same(requested, { "parent:src/old.lua", "renamed:src/new.lua" })
    test.equal(tab.preview_left_name, "parent:src/old.lua")
    test.equal(tab.preview_right_name, "renamed:src/new.lua")
  end)

  test.test("uses a merge commit first parent for renamed File History previews", function()
    local requested = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      requested[#requested + 1] = tostring(rev) .. ":" .. tostring(relpath)
      callback(tostring(rev), nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model.repo = { root = "C:/repo" }
    local tab = {
      kind = "file_history",
      relpath = "src/new.lua",
      selected_commit = 1,
      commits = {
        {
          hash = "merge",
          parents = { "first-parent", "side-parent" },
          history_parent_path = "src/old.lua",
          history_path = "src/new.lua",
        },
        {
          hash = "side-parent",
          parents = { "older" },
          history_parent_path = "src/old.lua",
          history_path = "src/old.lua",
        },
      },
    }

    model:load_history_preview(tab)

    test.same(requested, { "first-parent:src/old.lua", "merge:src/new.lua" })
  end)

  test.test("adds a live Local Changes Revision for an open changed Buffer", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(rev == "HEAD" and "committed\n" or tostring(rev) .. ":" .. relpath, nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/app.lua"
    local buffer = Buffer("src/app.lua", path, true)
    buffer:insert(1, 1, "edited")
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.commits[1].subject, "Local Changes")
    test.equal(tab.preview_left_text, "committed\n")
    test.equal(tab.preview_right_current_path, "src/app.lua")
    model:load_file_history(tab)
    local local_rows = 0
    for _, commit in ipairs(tab.commits) do
      if commit.kind == "local_changes" then local_rows = local_rows + 1 end
    end
    test.equal(local_rows, 1)
    model:dispose_tab(tab)
    buffer:on_close()
  end)

  test.test("shows a disk Local Changes Revision without an open Buffer", function()
    local root = USERDIR .. PATHSEP .. "git-history-disk-" .. system.get_process_id()
    local path = root .. PATHSEP .. "src" .. PATHSEP .. "app.lua"
    local ok, mkdir_err = common.mkdirp(root .. PATHSEP .. "src")
    test.ok(ok, mkdir_err)
    local file = assert(io.open(path, "wb"))
    file:write("edited\n")
    file:close()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" then
        callback("committed\n", nil)
      elseif rev == real_backend.WORKING_TREE then
        callback("edited\n", nil)
      else
        callback("historical\n", nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = root }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.preview_left_text, "committed\n")
    os.remove(path)
  end)

  test.test("shows Local Changes when a tracked disk file is deleted", function()
    local root = USERDIR .. PATHSEP .. "git-history-deleted-" .. system.get_process_id()
    local ok, mkdir_err = common.mkdirp(root .. PATHSEP .. "src")
    test.ok(ok, mkdir_err)
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" then
        callback("committed\n", nil)
      elseif rev == real_backend.WORKING_TREE then
        error("deleted file must compare against empty working-tree text")
      else
        callback("historical\n", nil)
      end
      return { cancel = function() end }
    end
    backend.path_status = function(repo, relpath, opts, callback)
      callback({ { kind = "deleted", path = relpath } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = root }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/app.lua")

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.preview_left_text, "committed\n")
  end)

  test.test("uses the staged rename source as the File History HEAD path", function()
    local root = USERDIR .. PATHSEP .. "git-history-rename-" .. system.get_process_id()
    local path = root .. PATHSEP .. "src" .. PATHSEP .. "new.lua"
    local ok, mkdir_err = common.mkdirp(root .. PATHSEP .. "src")
    test.ok(ok, mkdir_err)
    local file = assert(io.open(path, "wb"))
    file:write("working\n")
    file:close()
    local backend = fake_backend("", log_output())
    backend.is_missing_path_error = real_backend.is_missing_path_error
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" and relpath == "src/new.lua" then
        callback(nil, {
          kind = "exit",
          stderr = "fatal: path 'src/new.lua' exists on disk, but not in 'HEAD'",
        })
      elseif rev == "HEAD" and relpath == "src/old.lua" then
        callback("committed\n", nil)
      elseif rev == real_backend.WORKING_TREE then
        callback("working\n", nil)
      else
        callback("historical\n", nil)
      end
      return { cancel = function() end }
    end
    backend.path_status = function(repo, relpath, opts, callback)
      callback({ {
        kind = "renamed", path = "src/new.lua",
        old_path = "src/old.lua", new_path = "src/new.lua",
      } }, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = root }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/new.lua")

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.local_changes_head_path, "src/old.lua")
    test.equal(tab.preview_left_text, "committed\n")
    os.remove(path)
  end)

  test.test("uses a real Git rename source in File History", function()
    local code = run_command({ real_backend.git_path(), "--version" })
    test.skip_if(code ~= 0, "git executable is not available")

    local root = USERDIR .. PATHSEP .. "git-history-real-rename-"
      .. system.get_process_id() .. "-" .. math.floor(system.get_time() * 1000000)
    local ok, mkdir_err = common.mkdirp(root)
    test.ok(ok, mkdir_err)
    local git_root = root:gsub("\\", "/")
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "init" }), 0)
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "config", "user.email", "anvil@example.test" }), 0)
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "config", "user.name", "Anvil Test" }), 0)
    local plain = root .. PATHSEP .. "plain.txt"
    local file = assert(io.open(plain, "wb"))
    file:write("same content\n")
    file:close()
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "add", "plain.txt" }), 0)
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "commit", "-m", "first" }), 0)
    test.equal(run_command({ real_backend.git_path(), "-C", git_root, "mv", "plain.txt", "renamed.txt" }), 0)
    local renamed = root .. PATHSEP .. "renamed.txt"
    local renamed_file = assert(io.open(renamed, "wb"))
    renamed_file:write("working content\n")
    renamed_file:close()

    local head_code, head = run_command({ real_backend.git_path(), "-C", git_root, "rev-parse", "HEAD" })
    test.equal(head_code, 0)
    head = head:gsub("%s+$", "")
    local model = Model.new({ path = root }, { backend = real_backend, status_service = {} })
    model.repo = { root = root }
    local tab = {
      id = "real-rename-history",
      kind = "file_history",
      relpath = "renamed.txt",
      commits = { { kind = "commit", hash = head, parents = {} } },
      selected_commit = 1,
    }
    model.tabs[#model.tabs + 1] = tab
    local changes_done = false
    model:refresh_local_changes_revision(tab, function(err)
      test.equal(err, nil)
      changes_done = true
    end)
    wait_until(function() return changes_done end, 10, "real Git Local Changes refresh did not finish")

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.local_changes_head_path, "plain.txt")
    test.equal(tab.history_head_text, "same content\n")
    local preview_done = false
    model:load_history_preview(tab, function(_, err)
      test.equal(err, nil)
      preview_done = true
    end)
    wait_until(function() return preview_done end, 10, "real Git history preview did not finish")
    test.equal(tab.preview_left_text, "same content\n")
    test.ok(test.remove_tree(root))
  end)

  test.test("bounds staged rename fallback when the old HEAD path is missing", function()
    local root = USERDIR .. PATHSEP .. "git-history-rename-missing-" .. system.get_process_id()
    local path = root .. PATHSEP .. "src" .. PATHSEP .. "new.lua"
    local ok, mkdir_err = common.mkdirp(root .. PATHSEP .. "src")
    test.ok(ok, mkdir_err)
    local file = assert(io.open(path, "wb"))
    file:write("working\n")
    file:close()
    local backend = fake_backend("", log_output())
    backend.is_missing_path_error = real_backend.is_missing_path_error
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" then
        callback(nil, {
          kind = "exit",
          stderr = "fatal: path '" .. relpath .. "' exists on disk, but not in 'HEAD'",
        })
      elseif rev == real_backend.WORKING_TREE then
        callback("working\n", nil)
      end
      return { cancel = function() end }
    end
    local status_calls = 0
    backend.path_status = function(repo, relpath, opts, callback)
      status_calls = status_calls + 1
      callback(status_calls == 1 and { {
        kind = "renamed", old_path = "src/old.lua", new_path = "src/new.lua",
      } } or {}, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = root }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/new.lua")

    test.equal(status_calls, 1)
    test.equal(tab.commits[1].kind, "commit")
    test.equal(tab.local_changes_error.kind, "exit")
    os.remove(path)
  end)

  test.test("keeps a Local Changes Revision and exposes a HEAD read error", function()
    local head_reads = 0
    local finish_read
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" then
        head_reads = head_reads + 1
        if head_reads == 1 then
          callback("committed\n", nil)
        else
          finish_read = callback
        end
      else
        callback("historical\n", nil)
      end
      return { cancel = function() end }
    end
    local path = "C:/repo/src/history-error.lua"
    local buffer = Buffer("src/history-error.lua", path, true)
    buffer:insert(1, 1, "edited")
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/history-error.lua")
    test.equal(tab.commits[1].kind, "local_changes")

    model:refresh_log()
    test.equal(tab.commits[1].kind, "local_changes")
    finish_read(nil, { kind = "exit", message = "HEAD read failed" })

    local has_local_changes = false
    for _, commit in ipairs(tab.commits) do
      has_local_changes = has_local_changes or commit.kind == "local_changes"
    end
    test.ok(has_local_changes)
    test.equal(tab.local_changes_error.message, "HEAD read failed")
    buffer:on_close()
  end)

  test.it("ignores a Local Changes Revision result after View disposal", function()
    local head_callback
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "HEAD" then head_callback = callback else callback("", nil) end
      return { cancel = function() end }
    end
    local path = "C:/repo/src/disposed.lua"
    local buffer = Buffer("src/disposed.lua", path, true)
    buffer:insert(1, 1, "edited")
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/disposed.lua")

    model:dispose_tab(tab)
    head_callback("committed\n", nil)

    for _, commit in ipairs(tab.commits) do
      test.not_equal(commit.kind, "local_changes")
    end
    buffer:on_close()
  end)

  test.it("adds and removes Local Changes when an open Buffer changes", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback("committed\n", nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/live.lua"
    local buffer = Buffer("src/live.lua", path, true)
    buffer:insert(1, 1, "committed")
    buffer:clear_undo_redo()
    buffer.new_file = false
    buffer:clean()
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_file_history("src/live.lua")
    test.not_equal(tab.commits[1].kind, "local_changes")

    buffer:insert(1, 1, "edited ")
    test.equal(tab.commits[1].kind, "local_changes")
    buffer:undo()
    test.not_equal(tab.commits[1].kind, "local_changes")
    model:dispose_tab(tab)
    buffer:on_close()
  end)

  test.test("limits Selection History previews to the selected block", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback("one\nold\nthree\n", nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/selection.lua"
    local buffer = Buffer("src/selection.lua", path, true)
    buffer:insert(1, 1, "one\nedited\nthree")
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selection_history("src/selection.lua", 2, 2)

    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.preview_left_text, "old")
    test.equal(tab.preview_right_fragment.start_line, 2)
    test.equal(tab.preview_right_fragment.end_line, 2)
    buffer:on_close()
  end)

  test.it("queries committed selection lines after local insertions before the block", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback("before\nselected\nafter\n", nil)
      return { cancel = function() end }
    end
    local requested
    backend.selection_history = function(repo, relpath, first, last, opts, callback)
      requested = { first, last }
      callback({ commits = {}, has_more = false }, nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/shifted.lua"
    local buffer = Buffer("src/shifted.lua", path, true)
    buffer:insert(1, 1, "new line\nbefore\nselected\nafter")
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selection_history("src/shifted.lua", 3, 3)

    test.same(requested, { 2, 2 })
    test.equal(#tab.commits, 0)
    model:dispose_tab(tab)
    buffer:on_close()
  end)

  test.it("tracks a Selection History block when lines are inserted before it", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback("before\nselected\nafter\n", nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/tracked.lua"
    local buffer = Buffer("src/tracked.lua", path, true)
    buffer:insert(1, 1, "before\nselected\nafter")
    buffer:clear_undo_redo()
    buffer.new_file = false
    buffer:clean()
    core.buffer_registry:register(buffer, path)
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selection_history("src/tracked.lua", 2, 2)

    buffer:insert(1, 1, "new line\n")
    test.equal(tab.history_context.start_line, 3)
    test.not_equal(tab.commits[1].kind, "local_changes")
    buffer:remove(3, 1, 3, 9)
    buffer:insert(3, 1, "updated")
    test.equal(tab.commits[1].kind, "local_changes")
    test.equal(tab.preview_left_text, "selected")
    test.equal(tab.preview_right_text, "updated")
    model:dispose_tab(tab)
    buffer:on_close()
  end)

  test.it("shows an empty side when selected code was introduced with its file", function()
    local backend = fake_backend("", log_output())
    backend.is_missing_path_error = real_backend.is_missing_path_error
    backend.selection_history = function(repo, relpath, start_line, end_line, opts, callback)
      local stdout = table.concat({
        table.concat({"introduced", "parent", "Ada", "ada@example.test", "1710000000", "", "Add file", ""}, "\0"),
        "",
      }, "\30")
      callback(real_backend.parse_log_page(stdout, { limit = 500 }), nil)
      return { cancel = function() end }
    end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == "parent" then
        callback(nil, {
          kind = "exit",
          stderr = "fatal: path 'src/new.lua' exists on disk, but not in 'parent'",
        })
      else
        callback("one\nintroduced code\nthree\n", nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selection_history("src/new.lua", 2, 2)

    test.equal(tab.preview_error, nil)
    test.equal(tab.preview_left_text, "")
    test.equal(tab.preview_right_text, "introduced code")
    test.equal(tab.preview_left_name, "File did not exist")
  end)

  test.test("builds selected historical buffer request from a commit diff tab", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    local request = model:selected_historical_buffer(tab)
    test.equal(request.rev, "abc123")
    test.equal(request.relpath, "src/app.lua")
    test.equal(request.repo.root, "C:/repo")
  end)

  test.test("ignores stale selected-file content loads", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "b.lua", new_path = "b.lua" },
      }, nil)
      return { cancel = function() end }
    end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callbacks[#callbacks + 1] = { rev = rev, relpath = relpath, callback = callback }
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    model:select_diff_file(tab, 2)

    callbacks[3].callback("left b", nil)
    callbacks[4].callback("right b", nil)
    callbacks[1].callback("left a", nil)
    callbacks[2].callback("right a", nil)

    test.equal(tab.selected_file, 2)
    test.equal(tab.left_text, "left b")
    test.equal(tab.right_text, "right b")
    test.equal(tab.left_name, "b.lua")
  end)

  test.it("loads a selected index side through its immutable blob identity", function()
    local object_id = string.rep("a", 40)
    local requests = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      requests[#requests + 1] = { rev = rev, relpath = relpath, object_id = opts.object_id }
      callback(rev == backend.WORKING_TREE and "working\n" or "indexed\n", nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model.repo = { root = "C:/repo" }
    local tab = {
      kind = "commit_diff",
      left = backend.INDEX,
      right = backend.WORKING_TREE,
      changed_files = {{
        status = "modified", old_path = "src/app.lua", new_path = "src/app.lua",
        left_object_id = object_id,
      }},
      selected_file = 1,
      diff_generation = 0,
    }

    test.ok(model:load_selected_diff_file(tab))

    test.equal(requests[1].rev, backend.INDEX)
    test.equal(requests[1].object_id, object_id)
    test.equal(requests[2].rev, backend.WORKING_TREE)
    test.equal(requests[2].object_id, nil)
    test.equal(tab.left_text, "indexed\n")
    test.equal(tab.right_current_path, "src/app.lua")
  end)

  test.it("carries refreshed index identities into listed local comparisons", function()
    local head_id = string.rep("1", 40)
    local index_id = string.rep("2", 40)
    local status = table.concat({
      "1 .M N... 100644 100644 100644 " .. head_id .. " " .. index_id .. " src/app.lua",
      "",
    }, "\0")
    local backend = fake_backend(status, log_output())
    local requested_object_id
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == backend.INDEX then requested_object_id = opts.object_id end
      callback(rev == backend.WORKING_TREE and "working\n" or "indexed\n", nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })

    model:refresh_log()
    local revision = model:log_tab().commits[1]
    test.equal(revision.local_scope, "unstaged")
    test.equal(revision.changed_files[1].left_object_id, index_id)
    model:open_commit_diff(revision, nil, { selected_file_path = "src/app.lua" })

    test.equal(requested_object_id, index_id)
  end)

  test.it("keeps a binary selection after stale text loads complete", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({
        { status = "modified", old_path = "a.lua", new_path = "a.lua" },
        { status = "modified", old_path = "image.bin", new_path = "image.bin", binary = true },
      }, nil)
      return { cancel = function() end }
    end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()

    model:select_diff_file(tab, 2)
    test.equal(#callbacks, 2)
    callbacks[1]("old left", nil)
    callbacks[2]("old right", nil)

    test.equal(tab.non_text.kind, "binary")
    test.equal(tab.left_text, nil)
    test.equal(tab.right_text, nil)
  end)

  test.it("materializes image revisions without sending them to the text Diff View", function()
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({
        { status = "modified", old_path = "image.png", new_path = "image.png", binary = true },
      }, nil)
      return { cancel = function() end }
    end
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(tostring(rev) .. " image bytes", nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = {
      kind = "commit_diff",
      left = "old",
      right = "new",
      changed_files = {
        { status = "modified", old_path = "image.png", new_path = "image.png", binary = true },
      },
      selected_file = 1,
      non_text = { kind = "binary" },
    }
    local done = false

    test.ok(model:load_selected_binary_files(tab, function() done = true end))

    test.equal(done, true)
    test.equal(tab.non_text.kind, "binary")
    test.not_nil(tab.binary_paths.left)
    test.not_nil(tab.binary_paths.right)
    test.ok(tab.binary_paths.left:match("%.png$"))
    test.ok(tab.binary_paths.right:match("%.png$"))
    test.equal(tab.diff_view, nil)
    local left_path, right_path = tab.binary_paths.left, tab.binary_paths.right
    model:dispose_tab(tab)
    test.equal(system.get_file_info(left_path), nil)
    test.equal(system.get_file_info(right_path), nil)
  end)

  test.it("classifies an untracked image without Git binary statistics", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model.repo = { root = "C:/repo" }
    local tab = {
      kind = "commit_diff",
      left = model.backend.EMPTY_TREE,
      right = model.backend.WORKING_TREE,
      changed_files = {
        { status = "added", old_path = nil, new_path = "screenshots/new.png" },
      },
      selected_file = 1,
    }

    test.ok(model:load_selected_diff_file(tab))

    test.equal(test.not_nil(tab.non_text).kind, "binary")
    test.equal(tab.left_text, nil)
    test.equal(tab.right_text, nil)
    test.ok(model:load_selected_binary_files(tab))
    test.equal(tab.binary_paths.left, nil)
    test.ok(test.not_nil(tab.binary_paths.right):match("new%.png$"))
  end)

  test.test("detects an untracked arbitrary binary before opening its Diff Side", function()
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      if rev == backend.WORKING_TREE then
        callback("text\0binary", nil)
      else
        callback("", nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model.repo = { root = "C:/repo" }
    local tab = {
      kind = "commit_diff",
      left = model.backend.EMPTY_TREE,
      right = model.backend.WORKING_TREE,
      changed_files = {
        { status = "untracked", old_path = nil, new_path = "data/blob.dat" },
      },
      selected_file = 1,
    }

    test.ok(model:load_selected_diff_file(tab))

    test.equal(test.not_nil(tab.non_text).kind, "binary")
    test.equal(tab.left_text, nil)
    test.equal(tab.right_text, nil)
  end)

  test.it("keeps displayed diff content until its replacement finishes", function()
    local callbacks = {}
    local backend = fake_backend("", log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callbacks[#callbacks + 1] = callback
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    local tab = {
      kind = "commit_diff",
      left = "old-revision",
      right = "new-revision",
      changed_files = {
        { status = "modified", old_path = "new.lua", new_path = "new.lua" },
      },
      selected_file = 1,
      left_text = "displayed left",
      right_text = "displayed right",
      diff_generation = 4,
    }

    test.ok(model:load_selected_diff_file(tab))
    test.equal(tab.loading_file, true)
    test.equal(tab.left_text, "displayed left")
    test.equal(tab.right_text, "displayed right")
    test.equal(tab.diff_generation, 4)
    test.equal(type(tab.file_loading_started_at), "number")

    callbacks[1]("replacement left", nil)
    callbacks[2]("replacement right", nil)
    test.equal(tab.loading_file, false)
    test.equal(tab.left_text, "replacement left")
    test.equal(tab.right_text, "replacement right")
    test.equal(tab.diff_generation, 5)
    test.equal(tab.file_loading_started_at, nil)

    test.ok(model:load_selected_diff_file(tab))
    local load_error = { kind = "git", message = "load failed" }
    callbacks[3](nil, load_error)
    callbacks[4]("ignored replacement", nil)
    test.equal(tab.loading_file, false)
    test.equal(tab.file_error, load_error)
    test.equal(tab.left_text, "replacement left")
    test.equal(tab.right_text, "replacement right")
    test.equal(tab.diff_generation, 5)
  end)

  test.it("keeps loaded diff text when refreshed content is unchanged", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    local tab = {
      kind = "commit_diff",
      left = "old-revision",
      right = "new-revision",
      changed_files = {
        { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" },
      },
      selected_file = 1,
      diff_generation = 0,
    }

    test.ok(model:load_selected_diff_file(tab))
    test.equal(tab.left_text, "old-revision:src/app.lua")
    test.equal(tab.right_text, "new-revision:src/app.lua")
    test.ok(model:load_selected_diff_file(tab))

    test.equal(tab.left_text, "old-revision:src/app.lua")
    test.equal(tab.right_text, "new-revision:src/app.lua")
  end)

  test.test("normalizes CRLF before storing diff text", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local backend = fake_backend(status, log_output())
    backend.file_at = function(repo, rev, relpath, opts, callback)
      callback(rev == real_backend.WORKING_TREE and "one\r\ntwo\r\n" or "one\ntwo\n", nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(tab.left_text, "one\ntwo\n")
    test.equal(tab.right_text, "")
    test.equal(tab.right_current_path, "src/app.lua")
  end)

  test.test("historical request from working-tree diff resolves HEAD to commit hash", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend(status, log_output()) })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    local request = model:selected_historical_buffer(tab)
    test.equal(request.rev, "abc123")
    test.equal(request.relpath, "src/app.lua")
  end)

  test.test("keeps an explicit merge base on refresh of a worktree range", function()
    local model = Model.new({path = "C:/repo"}, {backend = fake_backend("", log_output())})
    model:refresh_log()
    local tab = model:open_commit_diff {kind = "commit_range", left = "merge-base", right = real_backend.WORKING_TREE, subject = "feature"}
    model:refresh_log()
    test.equal(tab.left, "merge-base")
    test.equal(tab.right, real_backend.WORKING_TREE)
  end)

  test.test("opens working tree diff independently from the commit log", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend(status, log_output()) })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(tab.left, "HEAD")
    test.equal(tab.right, real_backend.WORKING_TREE)
    test.equal(tab.changed_files[1].new_path, "src/app.lua")
    test.equal(tab.right_current_path, "src/app.lua")
  end)

  test.it("includes an open Buffer with unsaved-only working-tree changes", function()
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({}, nil)
      return { cancel = function() end }
    end
    local path = "C:/repo/src/unsaved.lua"
    local buffer = Buffer("src/unsaved.lua", path, true)
    buffer:insert(1, 1, "unsaved")
    buffer.new_file = false
    buffer:clean()
    core.buffer_registry:register(buffer, path)
    local editor = Editor(buffer)
    buffer:insert(1, 1, "edited ")
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()

    test.equal(model:selected_commit().kind, "working_tree")
    test.equal(model:selected_commit().changed_files[1].path, "src/unsaved.lua")

    local tab = model:open_working_tree_diff()

    test.equal(#tab.changed_files, 1)
    test.equal(tab.changed_files[1].new_path, "src/unsaved.lua")
    test.equal(tab.right_current_path, "src/unsaved.lua")
    editor:on_close()
    core.buffer_registry:remove(buffer, true)
  end)

  test.test("working tree fallback refreshes status so untracked files appear", function()
    local status_calls = 0
    local status_args
    local backend = fake_backend("", log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({}, nil)
      return { cancel = function() end }
    end
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        status_args = args
        status_calls = status_calls + 1
        local stdout = table.concat({ "?? new.lua", "" }, "\0")
        callback({ code = 0, stdout = stdout }, nil)
      else
        callback({ code = 0, stdout = log_output() }, nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(status_calls, 2)
    test.equal(#tab.changed_files, 1)
    test.ok(real_backend._contains_arg(status_args, "--untracked-files=all"), "diff-tab status should expand untracked directories")
    test.equal(tab.changed_files[1].kind, "untracked")
    test.equal(tab.changed_files[1].path, "new.lua")
  end)

  test.test("refresh invalidation replaces stale Commit Diff content", function()
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend("", log_output()) })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    tab.selected_file = 1
    tab.left_text = "old left"
    tab.right_text = "old right"
    tab.loading_file = true
    model:refresh_log()
    test.equal(tab.loading_file, false)
    test.equal(tab.left_text, real_backend.EMPTY_TREE .. ":src/app.lua")
    test.equal(tab.right_text, "abc123:src/app.lua")
  end)

  test.test("refresh callback runs once while active working-tree diff reloads", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend(status, log_output()) })
    model:refresh_log()
    model:open_working_tree_diff()
    local calls = 0
    model:refresh_log(function() calls = calls + 1 end)
    test.equal(calls, 1)
  end)

  test.test("loading a cleared Commit Diff View reloads its selected file", function()
    local status = table.concat({ " M src/app.lua", "" }, "\0")
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend(status, log_output()) })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    model:clear_diff_content(tab)
    test.equal(tab.left_text, nil)
    model:load_view(tab)
    test.equal(tab.left_text, "HEAD:src/app.lua")
    test.equal(tab.file_scroll or 0, 0)
  end)

  test.test("refresh synchronizes working tree diff tabs with clean status", function()
    local status_calls = 0
    local backend = fake_backend(table.concat({ " M src/app.lua", "" }, "\0"), log_output())
    local working_diff_calls = 0
    backend.changed_files = function(repo, left, right, opts, callback)
      if right == real_backend.WORKING_TREE then working_diff_calls = working_diff_calls + 1 end
      local files = right == real_backend.WORKING_TREE and working_diff_calls == 1
        and { { status = "modified", old_path = "src/app.lua", new_path = "src/app.lua" } } or {}
      callback(files, nil)
      return { cancel = function() end }
    end
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        status_calls = status_calls + 1
        local stdout = status_calls == 1 and table.concat({ " M src/app.lua", "" }, "\0") or ""
        callback({ code = 0, stdout = stdout }, nil)
      else
        callback({ code = 0, stdout = log_output() }, nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    tab.file_scroll = 999
    test.not_nil(tab.right_current_path)
    model:refresh_log()
    test.equal(#tab.changed_files, 0)
    test.equal(tab.left_text, nil)
    test.equal(tab.right_text, nil)
    test.equal(tab.loading, false)
    test.equal(tab.loading_file, false)
    test.equal(tab.file_scroll, 0)
  end)

  test.test("clears stale diff content when a changed-file reload becomes empty", function()
    local backend = fake_backend("", log_output())
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_selected_commit_diff()
    test.not_nil(tab.left_text)
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({}, nil)
      return { cancel = function() end }
    end
    model:load_changed_files(tab)
    test.equal(#tab.changed_files, 0)
    test.equal(tab.left_text, nil)
    test.equal(tab.right_text, nil)
  end)

  test.test("working tree diff tab base updates after first commit appears", function()
    local log_calls = 0
    local backend = fake_backend(table.concat({ " M src/app.lua", "" }, "\0"), "")
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = table.concat({ " M src/app.lua", "" }, "\0") }, nil)
      else
        log_calls = log_calls + 1
        local stdout = log_calls == 1 and "" or log_output()
        callback({ code = 0, stdout = stdout }, nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(tab.left, real_backend.EMPTY_TREE)
    model:refresh_log()
    test.equal(tab.left, "HEAD")
    test.equal(model:find_tab(tab.id), tab)
  end)

  test.test("working tree diff filters staged-add-then-deleted records", function()
    local status = table.concat({ "AD new.lua", "" }, "\0")
    local backend = fake_backend(status, log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({}, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(#tab.changed_files, 0)
    test.equal(tab.left_text, nil)
  end)

  test.test("working tree diff skips untracked directory summaries", function()
    local status = table.concat({ "?? generated/", "" }, "\0")
    local backend = fake_backend(status, log_output())
    backend.changed_files = function(repo, left, right, opts, callback)
      callback({}, nil)
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    for _, commit in ipairs(model:log_tab().commits) do
      test.ok(commit.kind ~= "working_tree", "directory summaries should not create an activatable Working Tree revision")
    end
    local tab = model:open_working_tree_diff()
    test.equal(#tab.changed_files, 0)
    test.equal(tab.left_text, nil)
    test.equal(tab.file_error, nil)
  end)

  test.test("uses empty tree for working tree diff in repositories without commits", function()
    local status = table.concat({ "?? new.lua", "" }, "\0")
    local model = Model.new({ path = "C:/repo" }, { backend = fake_backend(status, "") })
    model:refresh_log()
    local tab = model:open_working_tree_diff()
    test.equal(tab.left, real_backend.EMPTY_TREE)
    test.equal(tab.right, real_backend.WORKING_TREE)
  end)

  test.test("shows Local Changes in a repository without commits", function()
    local backend = fake_backend(table.concat({ "?? new.lua", "" }, "\0"), "")
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = table.concat({ "?? new.lua", "" }, "\0") }, nil)
      else
        callback(nil, { kind = "exit", stderr = "fatal: your current branch 'main' does not have any commits yet" })
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    test.equal(model:log_tab().error, nil)
    test.equal(#model:log_tab().commits, 1)
    test.equal(model:log_tab().commits[1].kind, "working_tree")
    test.same(model:log_tab().commits[1].parents, {})
  end)

  test.test("loads more commits from the next log page", function()
    local old_git = config.plugins.git
    config.plugins.git = { log_page_size = 1 }
    local backend = fake_backend("", "")
    backend.run_git = function(repo, args, opts, callback)
      if args[1] == "status" then
        callback({ code = 0, stdout = "" }, nil)
      elseif args[2] == "1" then
        callback({ code = 0, stdout = log_output({ { "def456", "Second" } }) }, nil)
      else
        callback({ code = 0, stdout = log_output({ { "abc123", "Initial" }, { "def456", "Second" } }) }, nil)
      end
      return { cancel = function() end }
    end
    local model = Model.new({ path = "C:/repo" }, { backend = backend })
    model:refresh_log()
    test.equal(#model:log_tab().commits, 1)
    test.equal(model:log_tab().has_more, true)
    test.equal(model:load_more_log(), true)
    test.equal(#model:log_tab().commits, 2)
    test.equal(model:log_tab().commits[2].hash, "def456")
    config.plugins.git = old_git
  end)
end)
