local core = require "core"
local common = require "core.common"
local DirWatch = require "core.dirwatch"
local fs = require "core.fs"
local process_stream = require "core.process_stream"
local worker_pool = require "core.worker_pool"

local project_files = {}
local cache = {}
local start_watcher

local WORK_SLICE_SECONDS = 0.002
local WATCH_POLL_SECONDS = 0.02
local WATCH_BACKGROUND_POLL_SECONDS = 0.25
local WATCH_BATCH_SECONDS = 0.05
local WATCH_BATCH_PATH_LIMIT = 512
local WATCH_RESCAN_QUIET_SECONDS = 0.5

local function run_file_worker(payload)
  local chunks, done, failure = {}, false, nil
  local handle, err = worker_pool.system():submit {
    kind = "core.workers.project_files",
    priority = "background",
    payload = payload,
    on_result = function(message) chunks[#chunks + 1] = message.payload end,
    on_complete = function() done = true end,
    on_error = function(message) failure, done = message.error, true end,
    on_cancelled = function() failure, done = "Project file worker cancelled", true end,
  }
  if not handle then return nil, err end
  while not done do coroutine.yield(0.001) end
  if failure then return nil, failure end
  return chunks
end

local function cooperative_state()
  return { deadline = system.get_time() + WORK_SLICE_SECONDS, checks = 0 }
end

local function yield_if_due(state)
  state.checks = state.checks + 1
  if state.checks < 16 then return end
  state.checks = 0
  if system.get_time() < state.deadline then return end
  local yieldable = coroutine.isyieldable and coroutine.isyieldable()
    or not coroutine.isyieldable and coroutine.running() ~= nil
  if not yieldable then
    state.deadline = system.get_time() + WORK_SLICE_SECONDS
    return
  end
  coroutine.yield(0)
  state.deadline = system.get_time() + WORK_SLICE_SECONDS
end

local function cooperative_sort(values, less)
  local count = #values
  if count < 2 then return values end
  local source, target = values, {}
  local width = 1
  local state = cooperative_state()
  while width < count do
    local start = 1
    while start <= count do
      local left = start
      local left_end = math.min(start + width - 1, count)
      local right = left_end + 1
      local right_end = math.min(start + width * 2 - 1, count)
      local output = start
      while left <= left_end or right <= right_end do
        if right > right_end or (left <= left_end and not less(source[right], source[left])) then
          target[output], left = source[left], left + 1
        else
          target[output], right = source[right], right + 1
        end
        output = output + 1
        yield_if_due(state)
      end
      start = start + width * 2
    end
    source, target = target, source
    width = width * 2
  end
  if source ~= values then
    for i = 1, count do
      values[i] = source[i]
      yield_if_due(state)
    end
  end
  return values
end

local function ripgrep_path()
  if PLATFORM ~= "Windows" then return "rg" end
  local bundled = DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "fuzzy_searcher" .. PATHSEP .. "rg.exe"
  if system.get_file_info(bundled) then return bundled end
  return "rg"
end

function project_files.add_filter_arguments(args, include_ignored)
  if include_ignored then args[#args + 1] = "-u" end
  return args
end

-- `folders` are relative to the Project, or nil for the whole Project. `depth` limits the levels below them.
function project_files.scan_command(include_ignored, folders, depth)
  local args = { ripgrep_path(), "--files", "--null", "--debug" }
  project_files.add_filter_arguments(args, include_ignored)
  if depth then
    args[#args + 1] = "--max-depth"
    args[#args + 1] = tostring(depth)
  end
  for _, folder in ipairs(folders or { "." }) do
    args[#args + 1] = folder == "." and folder or "." .. PATHSEP .. folder
  end
  return args
end

local function consume_ignore_debug(state, chunk, root)
  local text = state.pending .. tostring(chunk or "")
  local start = 1
  while true do
    local stop = text:find("\n", start, true)
    if not stop then break end
    local line = text:sub(start, stop - 1):gsub("\r$", "")
    local ignored = line:match("ignoring (.-): Ignore%(")
    if ignored then
      ignored = ignored:gsub("^%.[/\\]", "")
      local path = common.is_absolute_path(ignored)
        and common.normalize_path(ignored)
        or common.normalize_path(root .. PATHSEP .. ignored)
      local key = path and common.path_compare_key(path)
      if key then
        if line:find("IgnoreMatch(Hidden)", 1, true) then
          state.hidden_paths[key] = true
        else
          state.paths[key] = true
        end
      end
    end
    start = stop + 1
  end
  state.pending = text:sub(start)
end

local function scan_directories(root, ignored_paths, hidden_paths)
  local chunks, err = run_file_worker {
    operation = "directories", root = root,
    ignored_paths = ignored_paths, hidden_paths = hidden_paths,
  }
  if not chunks then error(err) end
  local directories = { root }
  local searchable = { [common.path_compare_key(root)] = root }
  local pruned_ignored = 0
  local state = cooperative_state()
  for _, chunk in ipairs(chunks) do
    for _, entry in ipairs(chunk) do
      directories[#directories + 1] = entry.path
      if entry.searchable then searchable[entry.key] = entry.path end
      if entry.ignored then pruned_ignored = pruned_ignored + 1 end
      yield_if_due(state)
    end
  end
  cooperative_sort(directories, function(a, b) return a < b end)
  return directories, searchable, pruned_ignored
end

-- A Project on a Machine gets the Machine's scan. Its folders are all searchable: the Machine watches them.
local function machine_scan(root, include_ignored)
  local err, names, folders, changes = fs.wait(fs.list, root, include_ignored)
  if err then return nil, err.message or err.code end
  local files = {}
  for i, relative in ipairs(names) do
    files[i] = {relative = relative, path = common.normalize_path(root .. PATHSEP .. relative)}
  end
  local directories, searchable = {root}, {[common.path_compare_key(root)] = root}
  for _, relative in ipairs(folders) do
    local path = common.normalize_path(root .. PATHSEP .. relative)
    directories[#directories + 1] = path
    searchable[common.path_compare_key(path)] = path
  end
  cooperative_sort(files, function(a, b) return a.relative < b.relative end)
  cooperative_sort(directories, function(a, b) return a < b end)
  return files, nil, directories, searchable, changes
end

-- Returns the files that ripgrep lists, unsorted, and the paths that its ignore rules hide.
local function list_files(root, include_ignored, folders, depth)
  local stream, start_error = process_stream.start(project_files.scan_command(include_ignored, folders, depth), {
    cwd = root,
    stderr = true,
  })
  if not stream then return nil, start_error or "could not start ripgrep" end

  local ignore_debug = { pending = "", paths = {}, hidden_paths = {} }
  local files = {}
  local invalid_windows_paths = 0
  local function add_file(relative)
    if PLATFORM == "Windows" and common.path_has_windows_reserved_filename(relative) then
      invalid_windows_paths = invalid_windows_paths + 1
      return
    end
    files[#files + 1] = {
      relative = relative,
      path = common.normalize_path(root .. PATHSEP .. relative),
    }
  end
  local state = cooperative_state()
  while true do
    local debug_text = stream:take_stderr()
    if debug_text then consume_ignore_debug(ignore_debug, debug_text, root) end
    local relative = stream:read_until("\0")
    if relative then
      relative = relative:gsub("^%.[/\\]", "")
      if relative ~= "" then add_file(relative) end
      yield_if_due(state)
    elseif stream.done then
      break
    elseif system.get_time() - stream.last_output_time >= 30 then
      stream:cancel()
      return nil, "ripgrep file scan timed out"
    else
      coroutine.yield(0.001)
      state.deadline = system.get_time() + WORK_SLICE_SECONDS
    end
  end
  consume_ignore_debug(ignore_debug, (stream:take_stderr() or "") .. "\n", root)
  if stream.error then return nil, stream.error end
  if stream.exit_code ~= 0 and stream.exit_code ~= 1 then
    return nil, "ripgrep exited with code " .. tostring(stream.exit_code)
  end
  if invalid_windows_paths > 0 then
    core.log_quiet("Project files: skipped %d path(s) with reserved Windows device names",
      invalid_windows_paths)
  end
  return files, ignore_debug
end

local function scan(root, include_ignored)
  if fs.machine then return machine_scan(root, include_ignored) end
  local files, ignore_debug = list_files(root, include_ignored)
  if not files then return nil, ignore_debug end
  cooperative_sort(files, function(a, b) return a.relative < b.relative end)
  local directories, searchable_directories, pruned_ignored = scan_directories(
    root, ignore_debug.paths, ignore_debug.hidden_paths
  )
  core.log_quiet("Project files: indexed %d folders and stopped at %d ignored folder roots",
    #directories, pruned_ignored)
  return files, nil, directories, searchable_directories
end

local function cache_key(root, include_ignored)
  return common.path_compare_key(common.normalize_path(root)) .. (include_ignored and "\1" or "\0")
end

local function get_entry(root, include_ignored)
  root = common.normalize_path(root)
  local key = cache_key(root, include_ignored)
  local entry = cache[key]
  if not entry then
    entry = {
      root = root,
      include_ignored = include_ignored == true,
      subscribers = {},
      watch_generation = 0,
    }
    cache[key] = entry
  end
  return entry
end

local function count_extension(entry, file, change)
  local extension = file.path:match("%.([^%.\\/]+)$")
  if not extension then return end
  extension = extension:lower()
  local count = (entry.extension_counts[extension] or 0) + change
  entry.extension_counts[extension] = count > 0 and count or nil
  entry.extensions[extension] = count > 0 or nil
end

-- `entry.paths` gives the record in `entry.files` for each path key.
local function index_paths(entry, scanned_directories, scanned_searchable_directories)
  local root = entry.root
  entry.paths, entry.directories, entry.extensions, entry.extension_counts = {}, {}, {}, {}
  entry.searchable_directories = scanned_searchable_directories or {}
  local root_key = common.path_compare_key(root)
  entry.directories[root_key] = root
  entry.searchable_directories[root_key] = root
  local state = cooperative_state()
  for _, directory in ipairs(scanned_directories or {}) do
    entry.directories[common.path_compare_key(directory)] = directory
    yield_if_due(state)
  end
  for _, file in ipairs(entry.files or {}) do
    entry.paths[common.path_compare_key(file.path)] = file
    count_extension(entry, file, 1)
    local directory = common.dirname(file.path)
    while directory and common.path_belongs_to(directory, root) do
      local key = common.path_compare_key(directory)
      if entry.directories[key] then break end
      entry.directories[key] = directory
      entry.searchable_directories[key] = directory
      if common.path_equals(directory, root) then break end
      directory = common.dirname(directory)
      yield_if_due(state)
    end
    yield_if_due(state)
  end
  entry.directory_list = {}
  for _, directory in pairs(entry.directories) do
    entry.directory_list[#entry.directory_list + 1] = directory
    yield_if_due(state)
  end
  cooperative_sort(entry.directory_list, function(a, b) return a < b end)
end

local function sync_watches(entry)
  local watcher = entry.watcher
  if not watcher or fs.machine then return end
  local mode = watcher.monitor and watcher.monitor.mode and watcher.monitor:mode()
  if mode == "single" then return end
  entry.watched_dirs = entry.watched_dirs or {}
  local wanted = entry.searchable_directories or {}
  local git_info = common.normalize_path(entry.root .. PATHSEP .. ".git" .. PATHSEP .. "info")
  local git_info_stat = system.get_file_info(git_info)
  local git_info_key = git_info_stat and git_info_stat.type == "dir"
    and common.path_compare_key(git_info) or nil
  local state = cooperative_state()
  for key, dir in pairs(wanted) do
    if entry.watcher ~= watcher then return end
    if not entry.watched_dirs[key] then
      watcher:watch(dir)
      entry.watched_dirs[key] = dir
    end
    yield_if_due(state)
  end
  if git_info_key and not entry.watched_dirs[git_info_key] then
    watcher:watch(git_info)
    entry.watched_dirs[git_info_key] = git_info
  end
  for key, dir in pairs(entry.watched_dirs) do
    if entry.watcher ~= watcher then return end
    if not wanted[key] and key ~= git_info_key then
      watcher:unwatch(dir)
      entry.watched_dirs[key] = nil
    end
    yield_if_due(state)
  end
end

local function scan_entry(entry)
  local root = entry.root
  entry.phase = "scanning"
  local files, err, directories, searchable_directories, changes = scan(root, entry.include_ignored)
  if files then
    entry.machine_changes = changes
    entry.phase = "indexing"
    local snapshot = { root = root, files = files }
    index_paths(snapshot, directories, searchable_directories)
    entry.files, entry.paths, entry.directories = files, snapshot.paths, snapshot.directories
    entry.extensions, entry.extension_counts = snapshot.extensions, snapshot.extension_counts
    entry.searchable_directories, entry.directory_list = snapshot.searchable_directories, snapshot.directory_list
    entry.error = nil
    entry.generation = (entry.generation or 0) + 1
    entry.phase = "watching"
    sync_watches(entry)
  else
    entry.error = err
  end
end

-- Copies a sorted list without the `gone` values and with the sorted `added` values.
local function merged(list, gone, added, less)
  local result, next_added, state = {}, 1, cooperative_state()
  for _, value in ipairs(list) do
    if not gone[value] then
      while added[next_added] and less(added[next_added], value) do
        result[#result + 1], next_added = added[next_added], next_added + 1
      end
      result[#result + 1] = value
    end
    yield_if_due(state)
  end
  for i = next_added, #added do result[#result + 1] = added[i] end
  return result
end

-- Publishes a change of the membership. `replaced` has the key of each removed path, and of each folder that was
-- read again. Paths at or below them stay only when `files` or `folders` have them.
-- Returns whether the membership changed, or nil when there is no list to change.
local function publish_changes(entry, replaced, files, folders)
  local root_key = common.path_compare_key(entry.root)
  local found_files, found_folders = {}, {}
  for _, file in ipairs(files) do found_files[common.path_compare_key(file.path)] = file end
  for _, folder in ipairs(folders) do found_folders[folder.key] = folder end
  while entry.files do
    local current, paths, directories = entry.files, entry.paths, entry.directories
    local state = cooperative_state()
    local gone_files, gone_folders, removed_files, removed_folders = {}, {}, {}, {}
    local prefixes, lengths = {}, {}
    for key in pairs(replaced) do
      if directories[key] then
        prefixes[key .. PATHSEP], lengths[#key + 1] = true, true
        if not found_folders[key] then
          gone_folders[key], removed_folders[directories[key]] = true, true
        end
      end
      if paths[key] and not found_files[key] then gone_files[key], removed_files[paths[key]] = true, true end
    end
    if next(prefixes) then
      local function below(key)
        for length in pairs(lengths) do
          if prefixes[key:sub(1, length)] then return true end
        end
      end
      for key, file in pairs(paths) do
        if not found_files[key] and below(key) then gone_files[key], removed_files[file] = true, true end
        yield_if_due(state)
      end
      for key, directory in pairs(directories) do
        if not found_folders[key] and below(key) then
          gone_folders[key], removed_folders[directory] = true, true
        end
        yield_if_due(state)
      end
    end

    local new_files, new_folders, added_folders = {}, {}, {}
    local function add_folder(key, path, searchable)
      if added_folders[key] or directories[key] and not gone_folders[key] then return false end
      added_folders[key] = { path = path, searchable = searchable }
      new_folders[#new_folders + 1] = path
      return true
    end
    for key, folder in pairs(found_folders) do add_folder(key, folder.path, folder.searchable) end
    for key, file in pairs(found_files) do
      if not paths[key] then new_files[#new_files + 1] = file end
      -- ripgrep can list files in a dotted folder that an ignore file allows. The folder scan omits it.
      local directory = common.dirname(file.path)
      while directory do
        local directory_key = common.path_compare_key(directory)
        if directory_key == root_key or not add_folder(directory_key, directory, true) then break end
        directory = common.dirname(directory)
      end
      yield_if_due(state)
    end

    local files_changed = #new_files > 0 or next(gone_files) ~= nil
    local folders_changed = #new_folders > 0 or next(gone_folders) ~= nil
    if not files_changed and not folders_changed then return false end
    local function by_relative(a, b) return a.relative < b.relative end
    local function by_path(a, b) return a < b end
    cooperative_sort(new_files, by_relative)
    cooperative_sort(new_folders, by_path)
    -- Consumers can still read the published lists, so a change gets new ones.
    local file_list = files_changed and merged(current, removed_files, new_files, by_relative) or current
    local directory_list = entry.directory_list
    if folders_changed then directory_list = merged(directory_list, removed_folders, new_folders, by_path) end

    -- A scan can publish a newer list while this one is built. Then apply the change to that list.
    if entry.files == current then
      for key in pairs(gone_files) do
        count_extension(entry, paths[key], -1)
        paths[key] = nil
      end
      for key in pairs(gone_folders) do directories[key], entry.searchable_directories[key] = nil, nil end
      for _, file in ipairs(new_files) do
        paths[common.path_compare_key(file.path)] = file
        count_extension(entry, file, 1)
      end
      for key, folder in pairs(added_folders) do
        directories[key] = folder.path
        if folder.searchable then entry.searchable_directories[key] = folder.path end
      end
      entry.files, entry.directory_list = file_list, directory_list
      entry.generation = (entry.generation or 0) + 1
      if folders_changed then sync_watches(entry) end
      return true
    end
  end
end

-- Windows limits a command line to 32,767 characters.
local MAX_FOLDER_ARGUMENTS = 16000

-- Updates the membership for changed paths. Only ripgrep knows the ignore rules, so it lists the folder of each
-- new path, then each new folder. `added` has {path, key, info}. `replaced` is for `publish_changes`.
-- Returns whether the membership changed, or nil and a reason when only a scan of the whole Project can tell.
local function update_membership(entry, replaced, added)
  local root = entry.root
  local prefix = #root + (root:sub(-1) == PATHSEP and 1 or 2)
  local files, folders = {}, {}
  local function read(paths, depth)
    local relative, size = {}, 0
    for i, path in ipairs(paths) do
      relative[i] = path == root and "." or path:sub(prefix)
      size = size + #relative[i] + 6
    end
    if size > MAX_FOLDER_ARGUMENTS then return nil, "too many changed folders" end
    return list_files(root, entry.include_ignored, relative, depth)
  end
  if #added > 0 then
    local parents, seen = {}, {}
    for _, item in ipairs(added) do
      local parent_key = common.path_compare_key(common.dirname(item.path))
      local parent = entry.searchable_directories[parent_key]
      if not parent then return nil, "a changed folder is not in the list" end
      -- ripgrep follows a link that is an argument, but not one that it finds.
      if item.info.type == "dir" and item.info.symlink then return nil, "a link was added" end
      if not seen[parent_key] then
        seen[parent_key], parents[#parents + 1] = true, parent
      end
    end
    local listed, rules = read(parents, 1)
    if not listed then return nil, rules end
    local visible = {}
    for _, file in ipairs(listed) do visible[common.path_compare_key(file.path)] = file end
    local listed_folders, open_folders = {}, {}
    for _, item in ipairs(added) do
      if item.info.type ~= "dir" then
        files[#files + 1] = visible[item.key]
      elseif not rules.hidden_paths[item.key] then
        listed_folders[#listed_folders + 1] = item.path
        if not rules.paths[item.key] then open_folders[#open_folders + 1] = item.path end
      end
    end
    if #open_folders > 0 then
      local inner, inner_rules = read(open_folders)
      if not inner then return nil, inner_rules end
      for _, file in ipairs(inner) do files[#files + 1] = file end
      for key in pairs(inner_rules.paths) do rules.paths[key] = true end
      for key in pairs(inner_rules.hidden_paths) do rules.hidden_paths[key] = true end
    end
    if #listed_folders > 0 then
      local chunks, err = run_file_worker {
        operation = "directories", root = root, folders = listed_folders,
        ignored_paths = rules.paths, hidden_paths = rules.hidden_paths,
      }
      if not chunks then return nil, err end
      for _, chunk in ipairs(chunks) do
        for _, folder in ipairs(chunk) do folders[#folders + 1] = folder end
      end
    end
  end
  return publish_changes(entry, replaced, files, folders)
end

function project_files.list(root, opts)
  opts = opts or {}
  root = common.normalize_path(root)
  local entry = get_entry(root, opts.include_ignored == true)
  if next(entry.subscribers) then start_watcher(entry) end
  if entry.files and not opts.refresh then return entry.files, nil, entry.directory_list end
  if entry.scanning then
    core.log_quiet("Project files: joining scan for %s", root)
  else
    entry.scanning = true
    core.add_background_thread(function()
      local ok, err = pcall(scan_entry, entry)
      if not ok then
        entry.error = tostring(err)
        core.log_quiet("Project files: scan failed for %s: %s", root, entry.error)
      end
      entry.phase = nil
      entry.scanning = false
    end, entry)
  end
  while entry.scanning do coroutine.yield(0.005) end
  if entry.error then return nil, entry.error end
  return entry.files, nil, entry.directory_list
end

function project_files.contains(root, path, kind)
  root = common.normalize_path(root)
  path = common.normalize_path(path)
  local entry = cache[cache_key(root, false)]
  if not entry or not entry.files then return nil end
  local key = common.path_compare_key(path)
  if kind == "dir" then return entry.searchable_directories[key] ~= nil end
  return entry.paths[key] ~= nil
end

-- Returns `system.get_file_info(path)`. For a file of a Project on a Machine, it returns `{type = ...}` from
-- the Project's file list, or nil when the list does not have the path. It does not wait for the Machine.
function project_files.info(path)
  if not fs.on_machine(path) then return system.get_file_info(path) end
  path = common.normalize_path(path)
  for _, root in ipairs(fs.roots) do
    if common.path_equals(path, root) then return { type = "dir" } end
  end
  local key = common.path_compare_key(path)
  for entry_key, entry in pairs(cache) do
    if entry.files and entry_key:sub(-1) == "\0" then
      if entry.paths[key] then return { type = "file" } end
      if entry.searchable_directories[key] then return { type = "dir" } end
    end
  end
  -- The file list leaves out ignored files. The File Tree's folder listings have them.
  local folders = package.loaded["core.machine_folders"]
  local listed = folders and folders.entry(path)
  if listed then return { type = listed.type } end
end

function project_files.directories(root, opts)
  opts = opts or {}
  local entry = cache[cache_key(root, opts.include_ignored == true)]
  return entry and entry.directory_list or nil
end

local function is_ignore_rule(root, path)
  local name = common.basename(path)
  if name == ".gitignore" or name == ".ignore" or name == ".rgignore" then return true end
  local parent = common.dirname(path)
  return name == "exclude" and common.basename(parent) == "info"
    and common.basename(common.dirname(parent)) == ".git"
    and common.path_belongs_to(path, root)
end

---Read changed-path metadata on workers. False means the path is absent.
---Include parents so subscribers do not need synchronous filesystem checks.
---Call from a coroutine. Result keys use normalized paths.
function project_files.stat_paths(paths)
  local result, batch, seen = {}, {}, {}
  local state = cooperative_state()
  local function flush()
    if #batch == 0 then return true end
    local chunks, err
    if fs.machine then
      local found
      err, found = fs.wait(fs.stat, batch)
      if found then
        chunks = {{}}
        for i, path in ipairs(batch) do chunks[1][path] = found[i] end
      end
    else
      chunks, err = run_file_worker { operation = "stat", paths = batch }
    end
    if not chunks then return nil, err end
    for _, chunk in ipairs(chunks) do
      for path, info in pairs(chunk) do result[path] = info end
    end
    batch = {}
    return true
  end
  for key, value in pairs(paths or {}) do
    local path = common.normalize_path(type(key) == "number" and value or key)
    for _, candidate in ipairs { path, path and common.dirname(path) } do
      if not seen[candidate] then
        seen[candidate] = true
        batch[#batch + 1] = candidate
        if #batch >= 64 then
          local ok, err = flush()
          if not ok then return nil, err end
        end
      end
    end
    yield_if_due(state)
  end
  local ok, err = flush()
  if not ok then return nil, err end
  return result
end

function project_files.reconcile(root, paths, opts)
  opts = opts or {}
  root = common.normalize_path(root)
  local entry = get_entry(root, false)
  local file_info, stat_error = project_files.stat_paths(paths)
  if not file_info then return false, stat_error, false end
  -- A scan or an update that runs now can miss these changes. Apply them to its result.
  while entry.scanning or entry.updating do coroutine.yield(0.005) end
  if not entry.files then
    local files, err = project_files.list(root, { refresh = true })
    return files ~= nil, err, true, file_info
  end

  local refresh = opts.force == true
  local old_paths, old_directories = entry.paths, entry.directories
  local searchable_directories = entry.searchable_directories
  local replaced, added = {}, {}
  local state = cooperative_state()
  for key, value in pairs(paths or {}) do
    local path = type(key) == "number" and value or key
    path = path and common.normalize_path(path)
    if path and (common.path_equals(path, root) or common.path_belongs_to(path, root)) then
      local precise = type(value) ~= "table" or value.precise ~= false
      local info = file_info[path]
      local key = common.path_compare_key(path)
      local old_file, old_dir = old_paths[key] ~= nil, old_directories[key] ~= nil
      -- Git's ignore files start to apply when a folder becomes a repository.
      if is_ignore_rule(root, path) or not precise or common.basename(path) == ".git" then
        refresh = true
      elseif old_file or old_dir then
        local same = info and info.type == (old_file and "file" or "dir")
        -- A folder can be removed or renamed, then created again, before the watcher reports it.
        local recreated = same and old_dir and not fs.machine and searchable_directories[key]
          and key ~= common.path_compare_key(root)
          and type(value) == "table" and value.kind and value.kind ~= "content"
        if not same or recreated then
          replaced[key] = true
          if info then added[#added + 1] = { path = path, key = key, info = info } end
        end
      elseif info and searchable_directories[common.path_compare_key(common.dirname(path))] then
        added[#added + 1] = { path = path, key = key, info = info }
      end
    end
    yield_if_due(state)
  end
  if not refresh and entry.paths == old_paths then
    if not next(replaced) and #added == 0 then return true, nil, false, file_info end
    -- Only a Machine can read its folders and ignore rules.
    if not fs.machine and not entry.updating then
      entry.updating = true
      local ok, changed, reason = pcall(update_membership, entry, replaced, added)
      entry.updating = false
      if ok and changed ~= nil then return true, nil, changed, file_info end
      core.log_quiet("Project files: scanning %s again: %s", root, tostring(ok and reason or changed))
    end
  end
  local files, err = project_files.list(root, { refresh = true })
  return files ~= nil, err, true, file_info
end

local function notify_subscribers(entry, paths, refreshed, err, previous_membership, file_info)
  local pending = 0
  local watch_generation = entry.watch_generation
  for id, callback in pairs(entry.subscribers or {}) do
    local event = {
      root = entry.root,
      refreshed = refreshed,
      error = err,
      generation = entry.generation or 0,
      previous_membership = previous_membership,
      file_info = file_info,
    }
    pending = pending + 1
    local source = debug.getinfo(callback, "S")
    local label = string.format("%s:%d", source.short_src, source.linedefined)
    local handle = core.add_thread(function()
      if entry.watch_generation == watch_generation and entry.subscribers[id] == callback then
        local started = system.get_time()
        core.try(callback, paths, event)
        core.log_quiet("Project subscriber delivered: source=%s root=%s elapsed_ms=%.1f",
          label, entry.root, (system.get_time() - started) * 1000)
      end
      pending = pending - 1
    end)
    core.threads[handle].loc = label .. " (Project subscriber)"
  end
  -- Keep delivery ordered. The watcher can collect changes while subscribers yield,
  -- but a new batch must not replace membership under the current delivery.
  while pending > 0 and entry.watch_generation == watch_generation do coroutine.yield(0.001) end
end

local function membership_snapshot(entry)
  local snapshot = {}
  local state = cooperative_state()
  for _, file in ipairs(entry.files or {}) do
    snapshot[common.path_compare_key(file.path)] = { path = file.path, kind = "file" }
    yield_if_due(state)
  end
  for _, path in ipairs(entry.directory_list or {}) do
    snapshot[common.path_compare_key(path)] = { path = path, kind = "dir" }
    yield_if_due(state)
  end
  return snapshot
end

local function rescan_membership(entry)
  local had_snapshot = entry.files ~= nil
  local before = membership_snapshot(entry)
  local files, err = project_files.list(entry.root, { refresh = true })
  if not files then return nil, err end
  if not had_snapshot then return {}, nil, {} end
  local after = membership_snapshot(entry)
  local paths, previous_membership = {}, {}
  local state = cooperative_state()
  local function add(path, previous)
    paths[path] = { precise = true, kind = "membership" }
    previous_membership[path] = previous
  end
  for key, old in pairs(before) do
    local new = after[key]
    if not new or old.kind ~= new.kind then
      add(old.path, true)
    elseif old.path ~= new.path then
      add(old.path, true)
      add(new.path, false)
    end
    yield_if_due(state)
  end
  for key, new in pairs(after) do
    local old = before[key]
    if not old or old.kind ~= new.kind then add(new.path, old ~= nil) end
    yield_if_due(state)
  end
  return paths, nil, previous_membership
end

local function take_paths(source)
  local paths, count = {}, 0
  for path, value in pairs(source) do
    paths[path] = value
    source[path] = nil
    count = count + 1
    if count >= WATCH_BATCH_PATH_LIMIT then break end
  end
  return paths
end

local function take_watch_paths(entry)
  return take_paths(entry.pending_watch_paths)
end

local function process_watch_batches(entry, generation)
  while entry.watcher and entry.watch_generation == generation do
    coroutine.yield(WATCH_BATCH_SECONDS)
    if entry.watch_generation ~= generation then return end
    if entry.pending_watch_rescan then
      entry.pending_watch_rescan = false
      local started = system.get_time()
      local paths, err, previous_membership = rescan_membership(entry)
      if entry.watch_generation ~= generation then return end
      local changed = paths and next(paths) ~= nil
      core.log_quiet(
        "Project watcher recovery scan: root=%s changes=%s elapsed_ms=%.1f error=%s",
        entry.root, changed and "yes" or "no", (system.get_time() - started) * 1000,
        tostring(err)
      )
      if changed or err then
        local first = true
        repeat
          local batch = take_paths(paths or {})
          local batch_previous = {}
          for path in pairs(batch) do
            batch_previous[path] = previous_membership and previous_membership[path] or false
          end
          local file_info, stat_error = project_files.stat_paths(batch)
          notify_subscribers(entry, batch, changed and first, err or stat_error,
            batch_previous, file_info or {})
          first = false
          if entry.watch_generation ~= generation then return end
        until not paths or not next(paths)
      end
      if entry.watch_generation ~= generation then return end
    else
      local paths = take_watch_paths(entry)
      if next(paths) then
        local previous_membership = {}
        local state = cooperative_state()
        for key, value in pairs(paths) do
          local path = type(key) == "number" and value or key
          if path then
            previous_membership[common.normalize_path(path)] =
              project_files.contains(entry.root, path, "file") == true
              or project_files.contains(entry.root, path, "dir") == true
          end
          yield_if_due(state)
        end
        local started = system.get_time()
        local ok, err, refreshed, file_info = project_files.reconcile(entry.root, paths)
        if entry.watch_generation ~= generation then return end
        core.log_quiet("Project watcher batch: root=%s refreshed=%s elapsed_ms=%.1f error=%s",
          entry.root, tostring(refreshed), (system.get_time() - started) * 1000, tostring(err))
        notify_subscribers(entry, paths, refreshed == true, ok and nil or err,
          previous_membership, file_info)
        if entry.watch_generation ~= generation then return end
      end
    end
    if not entry.pending_watch_rescan and not next(entry.pending_watch_paths) then
      entry.watch_processor_running = false
      return
    end
  end
  if entry.watch_generation == generation then entry.watch_processor_running = false end
end

local function start_watch_processor(entry)
  if entry.watch_processor_running then return end
  entry.watch_processor_running = true
  local generation = entry.watch_generation
  core.add_thread(function() process_watch_batches(entry, generation) end)
end

local function request_watch_rescan(entry, generation)
  entry.watch_rescan_activity_at = system.get_time()
  if entry.watch_rescan_waiting then return end
  entry.watch_rescan_waiting = true
  core.log_quiet("Project watcher: waiting for file activity to settle before recovery scan for %s",
    entry.root)
  core.add_thread(function()
    while entry.watcher and entry.watch_generation == generation and entry.watch_rescan_waiting do
      local remaining = WATCH_RESCAN_QUIET_SECONDS
        - (system.get_time() - entry.watch_rescan_activity_at)
      if remaining > 0 then
        coroutine.yield(math.min(remaining, WATCH_POLL_SECONDS))
      else
        entry.watch_rescan_waiting = false
        entry.pending_watch_rescan = true
        return
      end
    end
  end)
end

-- On a Machine, the Machine watches the folders. Its change notices go through the same batches as local ones.
-- After an error, such as a disconnect, the Project scans again, because the Client missed notices.
local function start_machine_watcher(entry)
  local watcher = {}
  entry.watcher = watcher
  entry.pending_watch_paths = {}
  entry.pending_watch_rescan = false
  entry.watch_rescan_waiting = false
  entry.watch_ignored_content_events = 0
  entry.watch_generation = entry.watch_generation + 1
  local generation = entry.watch_generation
  core.add_thread(function()
    while entry.watcher == watcher and entry.watch_generation == generation do
      -- Only a scan gives a sequence. A scan that fails, such as while the Machine is away, runs again.
      local retry_at = system.get_time() + 1
      while entry.watcher == watcher and entry.machine_changes == nil do
        coroutine.yield(0.05)
        if not entry.pending_watch_rescan and not entry.watch_processor_running and system.get_time() >= retry_at then
          retry_at = system.get_time() + 1
          entry.pending_watch_rescan = true
          start_watch_processor(entry)
        end
      end
      if entry.watcher ~= watcher then return end
      local since = entry.machine_changes
      local err, result = fs.wait(fs.changes, entry.root, since)
      if entry.watcher ~= watcher or entry.watch_generation ~= generation then return end
      if err or result.reset then
        core.log_quiet("Project watcher on a Machine scans again: root=%s error=%s", entry.root, tostring(err))
        if err then coroutine.yield(1) end
        entry.machine_changes = nil
        entry.pending_watch_rescan = true
      else
        if entry.machine_changes == since then entry.machine_changes = result.sequence end
        for _, relative in ipairs(result.paths or {}) do
          local path = common.normalize_path(entry.root .. PATHSEP .. relative)
          entry.pending_watch_paths[path] = {precise = true, kind = "unknown"}
        end
      end
      start_watch_processor(entry)
    end
  end)
  core.log_quiet("Project file watcher on a Machine started for %s", tostring(entry.root))
end

start_watcher = function(entry)
  if entry.watcher or entry.include_ignored then return end
  if fs.machine then return start_machine_watcher(entry) end
  local ok, watcher = pcall(DirWatch)
  if not ok then
    core.log_quiet("Project file watcher unavailable for %s: %s", tostring(entry.root), tostring(watcher))
    return
  end
  entry.watcher = watcher
  entry.watched_dirs = {}
  entry.pending_watch_paths = {}
  entry.pending_watch_rescan = false
  entry.watch_rescan_waiting = false
  entry.watch_ignored_content_events = 0
  entry.watch_generation = entry.watch_generation + 1
  local generation = entry.watch_generation
  watcher:watch(entry.root)
  entry.watched_dirs[common.path_compare_key(entry.root)] = entry.root
  core.add_thread(function()
    while entry.watcher == watcher and entry.watch_generation == generation do
      watcher:check(function(_, changed_path, precise, kind)
        changed_path = changed_path and common.normalize_path(changed_path)
        if changed_path and (common.path_equals(changed_path, entry.root)
          or common.path_belongs_to(changed_path, entry.root))
        then
          if entry.watch_rescan_waiting then
            entry.watch_rescan_activity_at = system.get_time()
          end
          if kind == "rescan" then
            request_watch_rescan(entry, generation)
          elseif kind == "content" and not is_ignore_rule(entry.root, changed_path) and entry.paths
            and not entry.paths[common.path_compare_key(changed_path)]
          then
            entry.watch_ignored_content_events = entry.watch_ignored_content_events + 1
            if entry.watch_ignored_content_events == 1 then
              core.log_quiet(
                "Project watcher: filtering content changes outside Project membership for %s",
                entry.root
              )
            end
          else
            local existing = entry.pending_watch_paths[changed_path]
            entry.pending_watch_paths[changed_path] = {
              precise = (not existing or existing.precise ~= false) and precise ~= false,
              kind = kind or (existing and existing.kind) or "unknown",
            }
          end
        end
      end, WORK_SLICE_SECONDS, 0)
      if entry.pending_watch_rescan or next(entry.pending_watch_paths) then
        start_watch_processor(entry)
      end
      coroutine.yield(core.in_background() and WATCH_BACKGROUND_POLL_SECONDS or WATCH_POLL_SECONDS)
    end
  end)
  if entry.files then core.add_thread(function() sync_watches(entry) end) end
  core.log_quiet("Project file watcher started for %s", tostring(entry.root))
end

local function stop_watcher(entry)
  local watcher = entry.watcher
  if not watcher then return end
  if fs.machine then
    entry.watcher = nil
    entry.watch_generation = entry.watch_generation + 1
    entry.watch_processor_running = false
    return
  end
  entry.watcher = nil
  entry.watch_generation = entry.watch_generation + 1
  entry.watch_processor_running = false
  entry.pending_watch_paths = {}
  entry.pending_watch_rescan = false
  entry.watch_rescan_waiting = false
  local watched_dirs = entry.watched_dirs or {}
  entry.watched_dirs = {}
  core.add_thread(function()
    local state = cooperative_state()
    for _, dir in pairs(watched_dirs) do
      pcall(watcher.unwatch, watcher, dir)
      yield_if_due(state)
    end
  end)
  core.log_quiet("Project file watcher stopped for %s", tostring(entry.root))
end

function project_files.subscribe(root, id, callback)
  assert(id ~= nil, "Project file subscriber id is required")
  assert(type(callback) == "function", "Project file subscriber callback is required")
  local entry = get_entry(root, false)
  entry.subscribers[id] = callback
  start_watcher(entry)
  return true
end

function project_files.unsubscribe(root, id)
  local entry = cache[cache_key(root, false)]
  if not entry or not entry.subscribers[id] then return false end
  entry.subscribers[id] = nil
  if not next(entry.subscribers) then stop_watcher(entry) end
  return true
end

function project_files.invalidate(root)
  local root_key = root and common.path_compare_key(root)
  for key, entry in pairs(cache) do
    if not root_key or common.path_compare_key(entry.root) == root_key then
      -- Project Path changes can remove roots. Resume watches only when a consumer requests them again.
      if not root_key then stop_watcher(entry) end
      if entry.scanning or entry.watcher or next(entry.subscribers) then
        -- A scan installing watches has already published its complete replacement.
        if entry.phase ~= "watching" then
          entry.files, entry.paths, entry.directories, entry.searchable_directories,
            entry.directory_list = nil, nil, nil, nil, nil
          entry.error = nil
        end
        if entry.scanning then
          core.log_quiet("Project files: retained active scan for %s during invalidation", entry.root)
        end
      else
        cache[key] = nil
      end
    end
  end
end

function project_files.cached(root, opts)
  opts = opts or {}
  local entry = cache[cache_key(root, opts.include_ignored == true)]
  return entry and entry.files or nil
end

---Return the set of lowercase file extensions in the cached Project list, or nil before its first scan.
function project_files.extensions(root, opts)
  opts = opts or {}
  local entry = cache[cache_key(root, opts.include_ignored == true)]
  return entry and entry.files and entry.extensions or nil
end

function project_files.watch_status(root)
  local entry = cache[cache_key(root, false)]
  if not entry then
    return {
      running = false,
      subscribers = 0,
      pending = 0,
      recovery_pending = false,
      ignored_content_events = 0,
    }
  end
  local subscribers, pending = 0, 0
  for _ in pairs(entry.subscribers or {}) do subscribers = subscribers + 1 end
  for _ in pairs(entry.pending_watch_paths or {}) do pending = pending + 1 end
  return {
    running = entry.watcher ~= nil,
    subscribers = subscribers,
    pending = pending,
    recovery_pending = entry.pending_watch_rescan == true or entry.watch_rescan_waiting == true,
    ignored_content_events = entry.watch_ignored_content_events or 0,
    generation = entry.generation or 0,
    phase = entry.phase,
  }
end

return project_files
