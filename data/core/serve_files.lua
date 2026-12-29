-- The Files service of the Machine server (`core.serve`): file lists, stats, folder listings and change notices.
-- The file list is the editor's own scan (`core.project_files`), so a Client gets the same files as a local Project.
-- Paths in lists and change notices are relative to the Project root, with `/` or `\` as on the Machine.
local core = require "core"
local common = require "core.common"
local file_ops = require "core.file_ops"
local json = require "core.json"
local project_files = require "core.project_files"
local locations = require "core.text_poi_locations"

local files = {}
local MAX_STAT_PATHS, MAX_CHANGE_BATCHES, MAX_CHANGE_PATHS, MAX_LOCATE = 4096, 64, 4096, 1000

-- `server` gives: reply, fail, check_path (path, outside -> path or nil, code, message), reads_outside, disk_path,
-- project_root, holds_project, on_close and log.
function files.new(server)
  local roots = {}

  -- A closed Client's waits go at once, also in a Project without changes.
  server.on_close(function(client)
    for _, state in pairs(roots) do
      for i = #state.waiters, 1, -1 do
        if state.waiters[i].client == client then table.remove(state.waiters, i) end
      end
    end
  end)

  local function relative(state, path)
    path = common.normalize_path(path)
    if common.path_equals(path, state.disk_root) then return "" end
    return path:sub(#state.disk_root + 2)
  end

  -- Replies to each waiting `files.changes` with the batches after its `since`.
  local function answer_waiters(state)
    local first = state.batches[1]
    for i = #state.waiters, 1, -1 do
      local waiter = state.waiters[i]
      if waiter.client.dead then
        table.remove(state.waiters, i)
      elseif waiter.since < state.sequence then
        table.remove(state.waiters, i)
        local result = {sequence = state.sequence}
        if not first or waiter.since < first.sequence - 1 then
          result.reset = true
        else
          local paths, seen = {}, {}
          for _, batch in ipairs(state.batches) do
            if batch.sequence > waiter.since then
              result.refreshed = result.refreshed or batch.refreshed
              for _, path in ipairs(batch.paths) do
                if not seen[path] then seen[path], paths[#paths + 1] = true, path end
              end
            end
          end
          if #paths > MAX_CHANGE_PATHS then result.reset = true else result.paths = paths end
        end
        server.reply(waiter.client, waiter.id, {result = result})
      end
    end
  end

  -- The first list of a Project starts its folder watcher. The watcher stays while the server runs.
  local function root_state(root)
    local key = common.path_compare_key(root)
    if roots[key] then return roots[key] end
    local state = {root = root, disk_root = common.normalize_path(server.disk_path(root)), sequence = 0,
      batches = {}, waiters = {}}
    roots[key] = state
    project_files.subscribe(state.disk_root, "machine", function(paths, event)
      local batch = {paths = {}, refreshed = event.refreshed or nil}
      for key_path, value in pairs(paths) do
        local path = type(key_path) == "number" and value or key_path
        if type(path) == "string" then batch.paths[#batch.paths + 1] = relative(state, path) end
      end
      state.sequence = state.sequence + 1
      batch.sequence = state.sequence
      state.batches[#state.batches + 1] = batch
      if #state.batches > MAX_CHANGE_BATCHES then table.remove(state.batches, 1) end
      server.log("Machine server change notice: root=%s sequence=%d paths=%d", root, state.sequence, #batch.paths)
      answer_waiters(state)
    end)
    return state
  end

  -- `files.list {root, ignored}` gives the Project's files, then its folders, separated by NUL bytes.
  -- `files` counts the files. `changes` is the sequence to pass to `files.changes`. `ignored = true` also
  -- lists the files that the ignore rules hide.
  local function list(client, id, params)
    local root = server.content_root(params.root)
    if not root then return server.fail(client, id, "not_a_project", "The root is not a Project of this Machine") end
    local state = root_state(root)
    core.add_thread(function()
      local found, err, directories = project_files.list(state.disk_root,
        {include_ignored = params.ignored == true, refresh = params.ignored == true})
      if client.dead then return end
      if not found then return server.fail(client, id, "list_failed", tostring(err)) end
      local names = {}
      for i, file in ipairs(found) do names[i] = file.relative end
      for _, directory in ipairs(directories or {}) do
        local name = relative(state, directory)
        if name ~= "" then names[#names + 1] = name end
      end
      local status = project_files.watch_status(state.disk_root)
      server.reply(client, id, {result = {files = #found, generation = status.generation, changes = state.sequence}},
        table.concat(names, "\0"))
    end)
  end

  -- `files.changes {root, since}` waits until a change after `since`. Its reply gives the changed paths and the
  -- new sequence. `reset = true` means that the Client must list the Project again.
  local function changes(client, id, params)
    local root = server.content_root(params.root)
    if not root then return server.fail(client, id, "not_a_project", "The root is not a Project of this Machine") end
    if type(params.since) ~= "number" then return server.fail(client, id, "invalid_request", "since must be a number") end
    local state = root_state(root)
    -- A Client waits once for each Project. A new wait ends its earlier wait.
    for i = #state.waiters, 1, -1 do
      local waiter = state.waiters[i]
      if waiter.client == client then
        table.remove(state.waiters, i)
        server.fail(client, waiter.id, "replaced", "A newer files.changes request replaced this request")
      end
    end
    state.waiters[#state.waiters + 1] = {client = client, id = id, since = params.since}
    answer_waiters(state)
  end

  local function stat(path)
    local info = system.get_file_info(server.disk_path(path))
    return info and {type = info.type, size = info.size, modified = info.modified} or false
  end

  -- `files.stat {paths}` gives `{type, size, modified}` or false for each path, as JSON in the bytes.
  local function stat_paths(client, id, params)
    if type(params.paths) ~= "table" or #params.paths > MAX_STAT_PATHS then
      return server.fail(client, id, "invalid_request", "paths must be a list of at most " .. MAX_STAT_PATHS)
    end
    local results = {}
    for i, path in ipairs(params.paths) do
      local checked, code, message = server.check_path(path)
      if not checked then return server.fail(client, id, code, message) end
      results[i] = stat(checked)
    end
    server.reply(client, id, {result = {count = #results}}, json.encode(results))
  end

  -- `files.list_dir {path}` gives `{name, type, size, modified}` for each entry, as JSON in the bytes.
  local function list_dir(client, id, params)
    local path, code, message = server.check_path(params.path)
    if not path then return server.fail(client, id, code, message) end
    local names = system.list_dir(server.disk_path(path))
    if not names then return server.fail(client, id, "not_found", "The folder does not exist") end
    local entries = {}
    for _, name in ipairs(names) do
      local info = stat(path .. PATHSEP .. name)
      if info then
        info.name = name
        entries[#entries + 1] = info
      end
    end
    -- An empty Lua table encodes as an object. An empty folder is an empty list.
    server.reply(client, id, {result = {count = #entries}}, #entries == 0 and "[]" or json.encode(entries))
  end

  -- `files.locate {root, text}` finds the paths that a text names, with the rule of desktop Terminal text. It gives
  -- `{text, path, type, size, modified, line}` for each path that exists in a Project, as JSON in the bytes. `text` is
  -- the path as written, so a Client can find it in the text that it shows. A relative path is in `root`. With
  -- `outside = true`, a Client with Full control also gets files outside the Projects, each with `outside = true`.
  local function locate(client, id, params)
    local root = server.content_root(params.root)
    if not root then return server.fail(client, id, "not_a_project", "The root is not a Project of this Machine") end
    if type(params.text) ~= "string" then return server.fail(client, id, "invalid_request", "text must be a string") end
    local lines = {}
    for line in (params.text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = line end
    local links, seen, found = {}, {}, {}
    local reads_outside = server.reads_outside(client, params)
    for _, candidate in ipairs(locations.extract_candidates(params.text, MAX_LOCATE, {plain_paths = true})) do
      local written = lines[candidate.line]:sub(candidate.col, candidate.col2 - 1)
        :gsub("^[%(%[\"'`]+", ""):gsub("[%.%]%),;:\"'`]+$", "")
      local path = not seen[written] and locations.candidate_path(candidate.source_path, root)
      seen[written] = true
      if path then
        if found[path] == nil then
          local info = system.get_file_info(server.disk_path(path))
          if info and not server.check_path(path) then
            info.outside = true
            if not reads_outside or info.type ~= "file" or not server.check_path(path, true) then info = nil end
          end
          found[path] = info or false
        end
        local info = found[path]
        if info then
          links[#links + 1] = {text = written, path = path, type = info.type, size = info.size, modified = info.modified,
            line = candidate.target_line, outside = info.outside}
        end
      end
    end
    server.reply(client, id, {result = {count = #links}}, #links == 0 and "[]" or json.encode(links))
  end

  -- Returns the disk path of a path that a change can name, or nothing after it sends the error.
  -- A change cannot move or delete a Project root, or a folder that holds one.
  local function change_path(client, id, path, root_ok, recursive)
    local checked, code, message, disk = server.check_path(path)
    if not checked then return server.fail(client, id, code, message) end
    if recursive then
      for _, private in ipairs(server.private) do
        if common.path_belongs_to(private, disk) then
          return server.fail(client, id, "private", "The folder contains private Machine state")
        end
      end
    end
    if not root_ok and (server.project_root(checked) or server.holds_project(checked)) then
      return server.fail(client, id, "project_root", "A Project root cannot move or be deleted")
    end
    return server.disk_path(checked)
  end

  local function finish(client, id, ok, err)
    if not ok then return server.fail(client, id, "change_failed", tostring(err)) end
    server.reply(client, id, {result = {}})
  end

  -- `files.mkdir {path}` makes the folder and its missing parents.
  local function mkdir(client, id, params)
    local path = change_path(client, id, params.path, true)
    if path then finish(client, id, file_ops.mkdirp(path)) end
  end

  -- `files.move {from, to}` and `files.copy {from, to}` fail when `to` exists.
  local function move(client, id, params)
    local from = change_path(client, id, params.from, false, true)
    local to = from and change_path(client, id, params.to)
    if not to then return end
    local parent = common.dirname(to)
    if parent and not system.get_file_info(parent) then
      local ok, err = file_ops.mkdirp(parent)
      if not ok then return finish(client, id, ok, err) end
    end
    finish(client, id, file_ops.move(from, to))
  end

  local function copy(client, id, params)
    local from = change_path(client, id, params.from, true, true)
    local to = from and change_path(client, id, params.to)
    if to then finish(client, id, file_ops.copy(from, to)) end
  end

  -- `files.delete {paths, trash}` deletes the paths. `trash = true` moves them to the Recycle Bin.
  local function delete(client, id, params)
    if type(params.paths) ~= "table" or #params.paths > MAX_STAT_PATHS then
      return server.fail(client, id, "invalid_request", "paths must be a list of at most " .. MAX_STAT_PATHS)
    end
    local paths = {}
    for i, path in ipairs(params.paths) do
      paths[i] = change_path(client, id, path, false, true)
      if not paths[i] then return end
    end
    if params.trash == true then
      if not file_ops.trashes(true) then
        return server.fail(client, id, "not_supported", "This Machine has no Recycle Bin")
      end
      core.add_thread(function()
        if client.dead then return end
        local ok, err = file_ops.delete(paths, true)
        if not client.dead then finish(client, id, ok, err) end
      end)
    else
      finish(client, id, file_ops.delete(paths, false))
    end
  end

  -- Each copy uses a dedicated Reverse Dial connection. Closing it discards unfinished work.
  local function discard(client)
    local t = client.transfer
    if not t then return end
    client.transfer = nil
    if t.file then t.file:close() end
    if t.temp then
      local _, _, _, disk = server.check_path(t.temp_path)
      if disk == t.temp then os.remove(t.temp) end
    end
  end
  server.on_close(discard)
  local function transfer(client, id, p, bytes)
    local t, result, out = client.transfer, {}, nil
    local function fail(message)
      discard(client)
      return server.fail(client, id, "transfer_failed", message)
    end
    if p.op == "send" or p.op == "receive" then
      if t then return fail("A transfer is already open") end
      local path, code, message, disk = server.check_path(p.path)
      if not path then return server.fail(client, id, code, message) end
      t = {path = path, disk = disk, offset = 0, upload = p.op == "send"}
      if t.upload then
        if system.get_file_info(disk) then return fail("Destination already exists") end
        local suffix = ".anvil-copy-" .. require("net").random_token()
        t.temp_path = path .. suffix
        local parent = common.dirname(disk)
        if not system.get_file_info(parent) and not common.mkdirp(parent) then return fail("Cannot create destination folder") end
        local _, _, _, temp = server.check_path(t.temp_path)
        if not temp or system.get_file_info(temp) then return fail("Cannot create temporary file") end
        t.temp = temp
      elseif (system.get_file_info(disk) or {}).type ~= "file" then return fail("Expected a source file") end
      t.file = io.open(t.temp or disk, t.upload and "wb" or "rb")
      if not t.file then return fail("Cannot open file") end
      client.transfer = t
      if not t.upload then result.size = t.file:seek("end"); t.file:seek("set") end
    elseif not t or p.offset ~= t.offset then return fail("Unexpected transfer offset")
    elseif p.op == "chunk" then
      if t.upload then
        if #bytes == 0 or #bytes > 1024 * 1024 or not t.file:write(bytes) then return fail("Cannot write chunk") end
      else
        local err
        out, err = t.file:read(1024 * 1024)
        if err then return fail("Cannot read chunk") end
        bytes = out or ""
      end
      result.hash = require("machine").content_version(bytes)
      t.offset = t.offset + #bytes
    elseif p.op == "finish" then
      local ok = t.file:close(); t.file = nil
      if not ok then return fail("Cannot close file") end
      if t.upload then
        local _, _, _, dest = server.check_path(t.path)
        local _, _, _, temp = server.check_path(t.temp_path)
        if dest ~= t.disk or temp ~= t.temp or not system.publish_new_file(temp, dest) then
          return fail("Cannot publish file. The destination must not exist.")
        end
      end
      client.transfer = nil
    else return fail("Unknown transfer operation") end
    server.reply(client, id, {result = result}, out)
  end

  return {["files.transfer"] = transfer, ["files.list"] = list, ["files.changes"] = changes, ["files.stat"] = stat_paths,
    ["files.list_dir"] = list_dir, ["files.mkdir"] = mkdir, ["files.move"] = move, ["files.copy"] = copy,
    ["files.delete"] = delete, ["files.locate"] = locate}
end

return files
