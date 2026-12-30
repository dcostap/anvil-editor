-- Project content for this Project process. A Project on another Machine reaches its files only
-- through this module. The Buffer's open and save flow and `core.project_files` use it (docs/machines.md).
local common = require "core.common"
local json = require "core.json"
local MachineClient = require "core.machine_client"
local machine_guard = require "core.machine_guard"

local fs = {}
local reconnect_listeners = {}

-- The Machine of this Project process, or nil when the Project is on this PC.
---@type core.machine_client?
fs.machine = nil
-- The Project's paths on the Machine, or nil.
fs.roots = nil

-- `path` names a Machine file: the local server's `server.json` or a paired Machine's record.
-- `roots` lists the Project's paths. The raw file functions then refuse them (`core.machine_guard`).
-- `on_connect` can request Project configuration after each handshake.
function fs.use_machine(path, roots, on_connect)
  fs.use_local()
  fs.roots = roots
  -- Path suggestions list the Machine's folders. The listings arrive later, so a first list can be empty.
  common.set_machine_listing {
    root = roots[1],
    list = function(path)
      if machine_guard.owns(path) then return require("core.machine_folders").list(path) or {} end
    end,
  }
  machine_guard.enable(roots)
  fs.machine = MachineClient.new(path, function(reconnect)
    if on_connect then on_connect(fs.machine) end
    if reconnect then fs.reconnected() end
  end)
end

function fs.use_local()
  if fs.machine then fs.machine:close() end
  fs.machine, fs.roots = nil, nil
  common.set_machine_listing(nil)
  machine_guard.disable()
end

-- True when `path` names a file of the Machine. Such paths cannot use the raw file functions.
function fs.on_machine(path)
  return machine_guard.owns(path)
end

-- True when a Buffer of `path` reads and saves through the Machine. Files in this PC's own folders, such
-- as the User Module, stay on this PC. The Machine refuses other paths outside its Projects.
function fs.machine_file(path)
  return fs.machine ~= nil and not machine_guard.local_state(path)
end

-- `listener()` runs after each reconnect, because the Client missed the Machine's changes.
function fs.on_reconnect(listener)
  reconnect_listeners[#reconnect_listeners + 1] = listener
end

-- Runs the reconnect listeners. The Machine Client calls it after each reconnect.
function fs.reconnected()
  for _, listener in ipairs(reconnect_listeners) do listener() end
end

-- Some callers join names with the Client's PATHSEP. Never send that spelling to a Linux Machine.
local function machine_path(path)
  if common.posix_machine_path(path) then return (path:gsub("\\", "/")) end
  return path
end

local function machine_paths(paths)
  if not common.posix_machine then return paths end
  local result = {}
  for i, path in ipairs(paths) do result[i] = machine_path(path) end
  return result
end

-- `on_done(err, bytes, version)`. A missing file gives the error code `not_found`.
function fs.read(path, on_done, known_version)
  fs.machine:request("files.read", {path = machine_path(path), known_version = known_version}, nil, function(err, result, bytes)
    if err then return on_done(err) end
    on_done(nil, bytes, result.version)
  end)
end

-- `on_done(err, bytes)` with up to `length` bytes from `offset`, also of a file that is too large for `fs.read`.
-- A Machine without `files.read.range` sends the whole file.
function fs.read_part(path, offset, length, on_done)
  fs.machine:request("files.read", {path = machine_path(path), offset = offset, length = length}, nil, function(err, _, bytes)
    if err then return on_done(err) end
    on_done(nil, bytes or "")
  end)
end

-- Replaces the whole file, only while it has the version `base`. A nil `base` only creates a file.
-- `save` is an ID for `fs.save_result`. `on_done(err, version)`. A `conflict` error has the current
-- `version`. A `disconnected` error means that the write can have happened.
function fs.write(path, bytes, base, save, on_done)
  fs.machine:request("files.write", {path = machine_path(path), base = base, save = save}, bytes, function(err, result)
    if err then return on_done(err) end
    on_done(nil, result.version)
  end)
end

-- Calls `fn(..., on_done)` and waits for `on_done` in this coroutine. Returns its arguments.
function fs.wait(fn, ...)
  local result
  local args = table.pack(...)
  args[args.n + 1] = function(...) result = table.pack(...) end
  fn(table.unpack(args, 1, args.n + 1))
  while not result do coroutine.yield(0.005) end
  return table.unpack(result, 1, result.n)
end

-- A literal backslash in a Linux name would alias a different file on the Windows Client.
local function displayable(items)
  if not common.posix_machine then return items end
  local visible = {}
  for _, item in ipairs(items) do
    local name = type(item) == "string" and item or item.name
    if not name:find("\\", 1, true) then visible[#visible + 1] = item end
  end
  return visible
end

-- Splits NUL-separated names: the first `count` go to the first list, the rest to the second.
local function split(bytes, count)
  local first, second = {}, {}
  if bytes == "" then return first, second end
  for name in (bytes .. "\0"):gmatch("(.-)%z") do
    if #first < count then first[#first + 1] = name else second[#second + 1] = name end
  end
  return first, second
end

-- `on_done(err, files, folders, changes)`. Paths are relative to `root`. `changes` is the sequence for
-- `fs.changes`. `include_ignored` also lists the files that the ignore rules hide.
function fs.list(root, include_ignored, on_done)
  fs.machine:request("files.list", {root = machine_path(root), ignored = include_ignored or nil}, nil, function(err, result, bytes)
    if err then return on_done(err) end
    local files, folders = split(bytes, result.files)
    on_done(nil, displayable(files), displayable(folders), result.changes)
  end)
end

-- Waits for a change after the sequence `since`. `on_done(err, result)`: `result.paths` lists relative paths,
-- `result.sequence` is the next `since`, and `result.reset` means that the list must be read again.
function fs.changes(root, since, on_done)
  fs.machine:request("files.changes", {root = machine_path(root), since = since, wait = true}, nil, function(err, result)
    on_done(err, result)
  end)
end

-- `on_done(err, results)`: `{type, size, modified}` or false for each path.
function fs.stat(paths, on_done)
  fs.machine:request("files.stat", {paths = machine_paths(paths)}, nil, function(err, _, bytes)
    if err then return on_done(err) end
    on_done(nil, json.decode(bytes))
  end)
end

-- `on_done(err, entries)`: `{name, type, size, modified}` for each entry of the folder.
function fs.list_dir(path, on_done)
  fs.machine:request("files.list_dir", {path = machine_path(path)}, nil, function(err, _, bytes)
    if err then return on_done(err) end
    on_done(nil, displayable(json.decode(bytes)))
  end)
end

-- `files.mkdir {path}`, `files.move {from, to}`, `files.copy {from, to}` and `files.delete {paths, trash}`
-- change files on the Machine. `on_done(err)`. `core.file_ops` calls them.
function fs.change(method, params, on_done)
  if common.posix_machine then
    params = common.merge(params)
    for _, key in ipairs({"path", "from", "to"}) do
      if params[key] then params[key] = machine_path(params[key]) end
    end
    if params.paths then params.paths = machine_paths(params.paths) end
  end
  fs.machine:request(method, params, nil, function(err) on_done(err) end)
end

-- `on_done(err, version)` with the version that the save wrote, or the error `unknown_save`.
function fs.save_result(save, on_done)
  fs.machine:request("files.save_result", {save = save}, nil, function(err, result)
    if err then return on_done(err) end
    on_done(nil, result.version)
  end)
end

return fs
