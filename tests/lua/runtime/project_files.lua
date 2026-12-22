local common = require "core.common"
local test = require "core.test"

local function join(...)
  return table.concat({...}, PATHSEP)
end

local function write(path, text)
  local fp = assert(io.open(path, "wb"))
  fp:write(text or "")
  fp:close()
end

local function names(files)
  local out = {}
  for _, file in ipairs(files) do out[file.relative:gsub("\\", "/")] = true end
  return out
end

local function directory_names(root, directories)
  root = common.normalize_path(root)
  local out = {}
  for _, path in ipairs(directories or {}) do
    local relative = common.relative_path(root, path):gsub("\\", "/")
    out[relative] = true
  end
  return out
end

local function windows_extended_file(path, create)
  local ffi = require "ffi"
  ffi.cdef[[
    typedef void *HANDLE;
    HANDLE CreateFileW(const wchar_t *name, unsigned long access,
      unsigned long share, void *security, unsigned long creation,
      unsigned long attributes, HANDLE template_file);
    int CloseHandle(HANDLE handle);
    int DeleteFileW(const wchar_t *name);
    int MultiByteToWideChar(unsigned int code_page, unsigned long flags,
      const char *input, int input_size, wchar_t *output, int output_size);
  ]]
  local kernel32 = ffi.load("kernel32")
  local extended = [[\\?\]] .. common.normalize_path(path):gsub("/", "\\")
  local length = kernel32.MultiByteToWideChar(65001, 0, extended, #extended, nil, 0)
  local wide = ffi.new("wchar_t[?]", length + 1)
  assert(kernel32.MultiByteToWideChar(65001, 0, extended, #extended, wide, length) == length)
  if create then
    local handle = kernel32.CreateFileW(wide, 0, 7, nil, 2, 0x80, nil)
    assert(handle ~= ffi.cast("HANDLE", -1))
    assert(kernel32.CloseHandle(handle) ~= 0)
  else
    assert(kernel32.DeleteFileW(wide) ~= 0)
  end
end

test.describe("Project files", function()
  test.it("finishes a listing while its first caller is suspended", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-suspended-" .. system.get_process_id())
    assert(common.mkdirp(root))
    write(join(root, "visible.lua"), "return true\n")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    local result
    local caller = coroutine.create(function() result = assert(project_files.list(root)) end)
    test.ok(coroutine.resume(caller))
    local deadline = system.get_time() + 3
    while not project_files.cached(root) and system.get_time() < deadline do coroutine.yield(0.01) end

    test.not_nil(project_files.cached(root), "The shared scan stopped with its first caller")
    while coroutine.status(caller) ~= "dead" do
      test.ok(coroutine.resume(caller))
      coroutine.yield(0)
    end
    test.same(names(result), { ["visible.lua"] = true })
  end)

  for _, scope in ipairs { "root", "all", "refresh" } do
    test.it("keeps a shared scan through " .. scope .. " cache invalidation", function(context)
      local project_files = require "core.project_files"
      local process_stream = require "core.process_stream"
      local root = join(USERDIR, "project-files-shared-" .. scope .. "-" .. system.get_process_id())
      assert(common.mkdirp(join(root, "empty")))
      write(join(root, "visible.lua"), "return true\n")
      if scope == "refresh" then
        assert(project_files.list(root))
        write(join(root, "added.lua"), "return false\n")
      end
      local start = process_stream.start
      local started, release = false, false
      local first, second
      context.cleanup = function()
        release = true
        process_stream.start = start
        project_files.invalidate(root)
        common.rm(root, true)
      end
      process_stream.start = function(args, opts)
        if opts and common.path_equals(opts.cwd, root) then
          started = true
          while not release do coroutine.yield(0) end
        end
        return start(args, opts)
      end
      core.add_thread(function() first = { project_files.list(root, { refresh = true }) } end)
      local deadline = system.get_time() + 5
      while not started and system.get_time() < deadline do coroutine.yield(0) end
      test.ok(started, "Project listing did not start")
      project_files.invalidate(scope ~= "all" and root or nil)
      core.add_thread(function() second = { project_files.list(root) } end)
      release = true
      while (not first or not second) and system.get_time() < deadline do coroutine.yield(0) end
      test.not_nil(first)
      test.not_nil(second)
      local expected = { ["visible.lua"] = true }
      if scope == "refresh" then expected["added.lua"] = true end
      test.same(names(assert(first[1], first[2])), expected)
      test.same(directory_names(root, first[3]), { ["."] = true, empty = true })
      test.same(names(second[1]), expected)
      test.same(directory_names(root, second[3]), { ["."] = true, empty = true })
    end)
  end

  test.it("skips Windows device-name files that normal filesystem APIs cannot open", function(context)
    test.skip_if(PLATFORM ~= "Windows", "Windows device names are platform-specific")
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-device-name-" .. system.get_process_id())
    assert(common.mkdirp(root))
    write(join(root, "visible.lua"), "return true\n")
    local reserved = join(root, "NUL")
    windows_extended_file(reserved, true)
    context.cleanup = function()
      project_files.invalidate(root)
      windows_extended_file(reserved, false)
      common.rm(root, true)
    end

    local listed, err = project_files.list(root, { refresh = true })
    local found = names(assert(listed, err))
    test.ok(found["visible.lua"])
    test.not_ok(found["NUL"])
  end)

  test.it("uses ripgrep defaults and can include ignored files", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-" .. system.get_process_id())
    assert(common.mkdirp(join(root, ".git")))
    assert(common.mkdirp(join(root, "build")))
    assert(common.mkdirp(join(root, "build", "deep")))
    assert(common.mkdirp(join(root, "empty", "nested")))
    assert(common.mkdirp(join(root, "from-ignore")))
    assert(common.mkdirp(join(root, "from-rgignore")))
    assert(common.mkdirp(join(root, ".hidden-folder", "nested")))
    write(join(root, ".gitignore"), "build/\n")
    write(join(root, ".ignore"), "from-ignore/\n")
    write(join(root, ".rgignore"), "from-rgignore/\n")
    write(join(root, "visible.txt"), "visible")
    write(join(root, "build", "deep", "ignored.txt"), "ignored")
    write(join(root, "from-ignore", "ignored.txt"), "ignored")
    write(join(root, "from-rgignore", "ignored.txt"), "ignored")
    write(join(root, ".hidden.txt"), "hidden")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end

    local listed, _, listed_directories = project_files.list(root, { refresh = true })
    local default = names(assert(listed))
    test.ok(default["visible.txt"], "default files: " .. table.concat((function()
      local out = {}; for name in pairs(default) do out[#out + 1] = name end; return out
    end)(), ", "))
    test.not_ok(default["build/deep/ignored.txt"])
    test.not_ok(default["from-ignore/ignored.txt"])
    test.not_ok(default["from-rgignore/ignored.txt"])
    test.not_ok(default[".hidden.txt"])

    local directories = directory_names(root, listed_directories)
    test.ok(directories["empty"])
    test.ok(directories["empty/nested"])
    test.ok(directories["build"])
    test.not_ok(directories["build/deep"])
    test.ok(directories["from-ignore"])
    test.ok(directories["from-rgignore"])
    test.not_ok(directories[".hidden-folder"])

    local unrestricted = names(assert(project_files.list(root, {
      refresh = true,
      include_ignored = true,
    })))
    test.ok(unrestricted["visible.txt"])
    test.ok(unrestricted["build/deep/ignored.txt"])
    test.ok(unrestricted["from-ignore/ignored.txt"])
    test.ok(unrestricted["from-rgignore/ignored.txt"])
    test.not_ok(unrestricted[".hidden.txt"])
    local unrestricted_directories = directory_names(root, project_files.directories(root, {
      include_ignored = true,
    }))
    test.ok(unrestricted_directories["build/deep"])
  end)

  test.it("lists a directory junction without traversing its target", function(context)
    test.skip_if(PLATFORM ~= "Windows", "This fixture uses a Windows junction")
    local project_files = require "core.project_files"
    local process = require "core.process"
    local root = common.normalize_path(join(USERDIR, "project-files-junction-" .. system.get_process_id()))
    local target = root .. "-target"
    local link = join(root, "linked")
    assert(common.mkdirp(root))
    assert(common.mkdirp(join(target, "nested")))
    write(join(target, "nested", "outside.lua"), "return true\n")
    context.cleanup = function()
      project_files.invalidate(root)
      if system.get_file_info(link) then assert(system.rmdir(link)) end
      common.rm(root, true)
      common.rm(target, true)
    end
    local proc = assert(process.start({ "cmd.exe", "/d", "/c", "mklink", "/J", link, target }, {
      stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD,
    }))
    while proc:running() do coroutine.yield(0.01) end
    test.equal(proc:wait(process.WAIT_DEADLINE), 0)

    local files, err, directories = project_files.list(root)

    test.not_nil(files, err)
    test.same(names(files), {})
    test.same(directory_names(root, directories), { ["."] = true, linked = true })
    test.not_ok(project_files.contains(root, link, "dir"))
  end)

  test.it("reconciles content changes without rebuilding Project membership", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-reconcile-" .. system.get_process_id())
    assert(common.mkdirp(join(root, ".git")))
    assert(common.mkdirp(join(root, "build")))
    write(join(root, ".gitignore"), "build/\n")
    local existing = join(root, "existing.lua")
    write(existing, "return 1\n")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end

    local before = assert(project_files.list(root, { refresh = true }))
    write(existing, "return 2\n")
    local reconciled, reconcile_error, refreshed = project_files.reconcile(root, {
      [existing] = { precise = true },
    })

    test.ok(reconciled, reconcile_error)
    test.not_ok(refreshed)
    test.ok(project_files.contains(root, existing, "file"))
    test.equal(names(before)["existing.lua"], true)

    local ignored = join(root, "build", "generated.lua")
    write(ignored, "return 3\n")
    reconciled, reconcile_error, refreshed = project_files.reconcile(root, {
      [ignored] = { precise = true },
    })
    test.ok(reconciled, reconcile_error)
    test.not_ok(refreshed)
    test.equal(project_files.contains(root, ignored, "file"), false)
  end)

  test.it("refreshes membership once for a new file in a searchable directory", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-new-file-" .. system.get_process_id())
    assert(common.mkdirp(root))
    write(join(root, "existing.lua"), "return 1\n")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    assert(project_files.list(root, { refresh = true }))
    local added = join(root, "added.lua")
    write(added, "return 2\n")

    local reconciled, reconcile_error, refreshed = project_files.reconcile(root, {
      [added] = { precise = true },
    })

    test.ok(reconciled, reconcile_error)
    test.ok(refreshed)
    test.equal(project_files.contains(root, added, "file"), true)
  end)

  test.it("refreshes folder results for a new empty folder", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-folders-new-empty-" .. system.get_process_id())
    assert(common.mkdirp(root))
    write(join(root, "existing.lua"), "return 1\n")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    assert(project_files.list(root, { refresh = true }))
    local added = join(root, "empty")
    assert(common.mkdirp(added))

    local reconciled, reconcile_error, refreshed = project_files.reconcile(root, {
      [added] = { precise = true },
    })

    test.ok(reconciled, reconcile_error)
    test.ok(refreshed)
    local directories = directory_names(root, project_files.directories(root))
    test.ok(directories.empty)
  end)

  test.it("updates membership for changed paths without another Project scan", function(context)
    local project_files = require "core.project_files"
    local root = common.normalize_path(join(USERDIR, "project-files-scoped-" .. system.get_process_id()))
    assert(common.mkdirp(join(root, ".git")))
    assert(common.mkdirp(join(root, "old", "nested")))
    write(join(root, ".gitignore"), "*.log\n/new/skip/\n")
    write(join(root, "keep.lua"))
    write(join(root, "gone.lua"))
    write(join(root, "old", "nested", "deep.c"))
    local running, scans = true, 0
    context.cleanup = function()
      running = false
      project_files.invalidate(root)
      common.rm(root, true)
    end
    assert(project_files.list(root, { refresh = true }))
    core.add_thread(function()
      while running do
        local phase = project_files.watch_status(root).phase
        if phase == "scanning" or phase == "indexing" then scans = scans + 1 end
        coroutine.yield(0)
      end
    end)
    local function reconcile(...)
      local paths = {}
      for _, path in ipairs { ... } do paths[join(root, path)] = { precise = true } end
      local ok, err, refreshed = project_files.reconcile(root, paths)
      test.ok(ok, err)
      return refreshed
    end

    write(join(root, "trace.log"))
    test.not_ok(reconcile("trace.log"), "an ignored file changed the membership")

    local before = project_files.cached(root)
    assert(os.remove(join(root, "gone.lua")))
    assert(os.rename(join(root, "old"), join(root, "new")))
    assert(common.mkdirp(join(root, "new", "skip")))
    write(join(root, "new", "skip", "ignored.c"))
    write(join(root, "added.py"))
    test.ok(reconcile("gone.lua", "old", "new", "added.py"))

    test.equal(#before, 3, "a published list changed")
    test.same(names(project_files.cached(root)), {
      ["added.py"] = true, ["keep.lua"] = true, ["new/nested/deep.c"] = true,
    })
    test.same(directory_names(root, project_files.directories(root)), {
      ["."] = true, new = true, ["new/nested"] = true, ["new/skip"] = true,
    })
    test.ok(project_files.contains(root, join(root, "new", "nested"), "dir"))
    test.not_ok(project_files.contains(root, join(root, "new", "skip"), "dir"))
    test.not_ok(project_files.contains(root, join(root, "old"), "dir"))
    test.not_ok(project_files.contains(root, join(root, "gone.lua")))
    test.same(project_files.extensions(root), { py = true, lua = true, c = true })
    test.equal(scans, 0, "changed paths scanned the whole Project")
  end)

  test.it("applies new ignore rules when a folder becomes a repository", function(context)
    local project_files = require "core.project_files"
    local root = common.normalize_path(join(USERDIR, "project-files-new-git-" .. system.get_process_id()))
    assert(common.mkdirp(root))
    write(join(root, ".gitignore"), "*.log\n")
    write(join(root, "trace.log"))
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    assert(project_files.list(root, { refresh = true }))
    test.ok(project_files.contains(root, join(root, "trace.log")))
    assert(common.mkdirp(join(root, ".git")))
    test.ok(project_files.reconcile(root, { [join(root, ".git")] = { precise = true } }))
    test.not_ok(project_files.contains(root, join(root, "trace.log")))
  end)

  test.it("gives the same membership as a full scan after random changes", function(context)
    local project_files = require "core.project_files"
    local root = common.normalize_path(join(USERDIR, "project-files-random-" .. system.get_process_id()))
    assert(common.mkdirp(join(root, ".git")))
    write(join(root, ".gitignore"), "*.log\n!keep.log\nbuild/\n/a/b/only.c\na/**/skip.c\n")
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    local seed = tonumber(os.getenv("ANVIL_PROJECT_FILES_SEED")) or 7
    local rounds = tonumber(os.getenv("ANVIL_PROJECT_FILES_RUNS")) or 25
    -- The test owns its random numbers, so a seed gives the same changes with each Lua.
    local value = seed
    local function pick(list)
      value = (value * 16807) % 2147483647
      return list[value % #list + 1]
    end
    local folders = { "a", "b", "build", "Z z", ".hid", "ünï" }
    local files = { "only.c", "skip.c", "x.log", "keep.log", "M.lua", "m2.lua", ".dot", "no-ext", "-dash.h" }
    local function folder()
      local path = root
      for _ = 1, pick { 0, 1, 1, 2, 2, 3 } do path = join(path, pick(folders)) end
      return path
    end
    local function state()
      local list, folder_list, extensions = {}, {}, {}
      for i, file in ipairs(project_files.cached(root)) do
        list[i] = file.relative .. (project_files.contains(root, file.path) and "" or " (not contained)")
      end
      for i, path in ipairs(project_files.directories(root)) do
        folder_list[i] = path .. (project_files.contains(root, path, "dir") and "" or " (not searchable)")
      end
      for extension in pairs(project_files.extensions(root)) do extensions[#extensions + 1] = extension end
      table.sort(extensions)
      return table.concat(list, "\n") .. "\n--\n" .. table.concat(folder_list, "\n") .. "\n--\n"
        .. table.concat(extensions, " ")
    end
    assert(project_files.list(root, { refresh = true }))
    for round = 1, rounds do
      local history = {}
      for _ = 1, 3 do
        local changed, log = {}, {}
        local function note(action, path)
          changed[path] = { precise = true, kind = "unknown" }
          log[#log + 1] = action .. " " .. path:sub(#root + 2)
        end
        for _ = 1, pick { 1, 2, 4, 8 } do
          local target = folder()
          local action = pick { "write", "write", "write", "remove", "mkdir", "rmtree", "rename" }
          if action == "write" then
            -- A watcher also reports each new parent folder.
            local parent = target
            while not system.get_file_info(parent) do note("new", parent); parent = common.dirname(parent) end
            assert(system.get_file_info(target) or common.mkdirp(target))
            local path = join(target, pick(files))
            if not system.get_file_info(path) then write(path); note("write", path) end
          elseif action == "remove" then
            local path = join(target, pick(files))
            if os.remove(path) then note("remove", path) end
          elseif target ~= root then
            local info = system.get_file_info(target)
            if action == "mkdir" and not info and system.get_file_info(common.dirname(target)) then
              assert(system.mkdir(target)); note("mkdir", target)
            elseif action == "rmtree" and info then
              assert(common.rm(target, true)); note("rmtree", target)
            elseif action == "rename" and info then
              local to = join(common.dirname(target), pick(folders))
              if not system.get_file_info(to) and os.rename(target, to) then
                note("rename", target); note("to", to)
              end
            end
          end
        end
        local ok, err = project_files.reconcile(root, changed)
        test.ok(ok, err)
        history[#history + 1] = table.concat(log, ", ")
      end
      local updated = state()
      assert(project_files.list(root, { refresh = true }))
      test.equal(updated, state(), string.format("seed %d round %d: %s", seed, round, table.concat(history, " | ")))
    end
  end)

  test.it("shares one watcher between Project consumers", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-watchers-" .. system.get_process_id())
    assert(common.mkdirp(root))
    local first, second = {}, {}
    context.cleanup = function()
      project_files.unsubscribe(root, first)
      project_files.unsubscribe(root, second)
      project_files.invalidate(root)
      common.rm(root, true)
    end

    project_files.subscribe(root, first, function() end)
    project_files.subscribe(root, second, function() end)
    local status = project_files.watch_status(root)
    test.ok(status.running)
    test.equal(status.subscribers, 2)

    project_files.unsubscribe(root, first)
    status = project_files.watch_status(root)
    test.ok(status.running)
    test.equal(status.subscribers, 1)
    project_files.invalidate()
    status = project_files.watch_status(root)
    test.not_ok(status.running, "Global invalidation must release watches for removed roots")
    test.equal(status.subscribers, 1)
    test.not_nil(project_files.list(root))
    test.ok(project_files.watch_status(root).running, "Listing must restore the retained subscription")
    project_files.unsubscribe(root, second)
    test.not_ok(project_files.watch_status(root).running)
  end)

  test.it("yields while building membership for a large Project", function(context)
    local project_files = require "core.project_files"
    local root = join(USERDIR, "project-files-cooperative-" .. system.get_process_id())
    assert(common.mkdirp(root))
    for i = 1, 2000 do write(join(root, string.format("file-%04d.lua", i)), "return 1\n") end
    context.cleanup = function()
      project_files.invalidate(root)
      common.rm(root, true)
    end
    local indexing_beats = 0
    local partial_snapshot = false
    local running = true
    core.add_thread(function()
      while running do
        if project_files.watch_status(root).phase == "indexing" then
          indexing_beats = indexing_beats + 1
          partial_snapshot = partial_snapshot or project_files.cached(root) ~= nil
        end
        coroutine.yield(0)
      end
    end)

    local listed = assert(project_files.list(root, { refresh = true }))
    running = false

    test.equal(#listed, 2000)
    test.ok(indexing_beats > 0, "Project membership build blocked the scheduler")
    test.not_ok(partial_snapshot, "Project listing must not publish incomplete membership")
  end)
end)
