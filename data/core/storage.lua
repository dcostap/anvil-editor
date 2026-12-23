local common = require "core.common"

-- Workers use the same replacement rules without loading editor or UI state.
-- Worker callers report returned errors on the UI thread.
local function log(level, ...)
  local core = package.loaded.core
  if type(core) ~= "table" or not core[level] then return end
  -- The Sidebar has no styles for a visible message.
  if not pcall(core[level], ...) and core.log_quiet then pcall(core.log_quiet, ...) end
end

local function module_key_to_path(module, key)
  local path = USERDIR .. PATHSEP .. "storage"
  if module then
    path = path .. PATHSEP .. common.encode_filename_component(module)
    if key then
      path = path .. PATHSEP .. common.encode_filename_component(key)
    end
  end
  return path
end


---Provides persistent storage between restarts of the application.
---@class storage
local storage = {}

-- Values that the user cannot make again keep their earlier versions as snapshots, newest first. A snapshot is a copy
-- of the value's file, so a person can put it back.
storage.HISTORY_LIMIT = 200

local function history_dir(module, key)
  return table.concat({USERDIR, "storage-history", common.encode_filename_component(module),
    common.encode_filename_component(key)}, PATHSEP)
end

local function read_text(path)
  local file = io.open(path, "rb")
  local text = file and file:read("*a")
  if file then file:close() end
  return text
end

---Lists the snapshot files of a value, newest first.
---@return string[]
function storage.snapshots(module, key)
  local dir, names = history_dir(module, key), {}
  for _, name in ipairs(system.list_dir(dir) or {}) do
    if name:match("^%d+%-%d+Z%-%d+$") then names[#names + 1] = name end
  end
  table.sort(names, function(a, b) return a > b end)
  for index, name in ipairs(names) do names[index] = dir .. PATHSEP .. name end
  return names
end

---Copies the saved value into its history, unless the newest snapshot is the same.
---@return boolean success
---@return string? error
function storage.snapshot(module, key)
  local text = read_text(module_key_to_path(module, key))
  if not text or text == "" then return false, "no saved value" end
  local snapshots = storage.snapshots(module, key)
  if snapshots[1] and read_text(snapshots[1]) == text then return true end
  local dir = history_dir(module, key)
  if not system.get_file_info(dir) then
    local created, err = common.mkdirp(dir)
    if not created then return false, err end
  end
  -- UTC, so a change to winter time cannot put a new snapshot before an old one.
  local stamp, count = os.date("!%Y%m%d-%H%M%SZ"), 1
  local last = snapshots[1] and common.basename(snapshots[1]) or ""
  if last:sub(1, #stamp) == stamp then count = tonumber(last:match("%d+$")) + 1 end
  local path = dir .. PATHSEP .. string.format("%s-%04d", stamp, count)
  local file, err = io.open(path .. ".tmp", "wb")
  if not file then return false, err end
  local written, write_err = file:write(text)
  local closed, close_err = file:close()
  if not written or not closed then
    os.remove(path .. ".tmp")
    return false, write_err or close_err
  end
  local replaced, replace_err = system.replace_file(path .. ".tmp", path)
  if not replaced then
    os.remove(path .. ".tmp")
    return false, replace_err
  end
  for index = storage.HISTORY_LIMIT, #snapshots do os.remove(snapshots[index]) end
  return true
end

local function load_snapshot(module, key)
  for _, path in ipairs(storage.snapshots(module, key)) do
    local func = system.load_file(path)
    local ok, value = pcall(func or error)
    if ok and value ~= nil then return value, path end
  end
end


---Loads data from a persistent storage file.
---A damaged or unreadable value with history loads from its newest readable snapshot.
---
---@param module string The module under which the data is stored.
---@param key string The key under which the data is stored.
---@return string|table|number? data The stored data present for this module, at this key.
function storage.load(module, key)
  local path = module_key_to_path(module, key)
  local func, err, reason = system.load_file(path)
  if func then
    local ok, value = pcall(func)
    if ok and value ~= nil then return value end
    err = ok and "the file is empty" or value
  elseif reason == "not_found" then
    return nil
  end
  local value, snapshot = load_snapshot(module, key)
  if value ~= nil then
    log("error", "error loading storage file for %s[%s]: %s. Its snapshot %s loaded instead", module, key, err, snapshot)
    return value
  end
  log("error", "error loading storage file for %s[%s]: %s", module, key, err)
  return nil, err or reason or "Storage read failed"
end


---Saves data to a persistent storage file.
---
---@param module string The module under which the data is stored.
---@param key string The key under which the data is stored.
---@param value table|string|number The value to store.
---@param options? {history: boolean?} `history` also keeps the value as a snapshot.
---@return boolean success
---@return string? error
function storage.save(module, key, value, options)
  local path = module_key_to_path(module, key)
  local dir = common.dirname(path)
  if not system.get_file_info(dir) then
    local status, err = common.mkdirp(dir)
    if not status then
      log("error", "error creating storage directory for %s at %s: %s", module, dir, err)
      return false, err
    end
  end
  local function check_io(ok, err)
    if not ok then error(err or "I/O error") end
    return ok
  end
  local tmp = path .. ".tmp-" .. tostring(math.floor(system.get_time() * 1000000))
  local f, err = io.open(tmp, "wb")
  if f then
    local ok, write_err = pcall(function()
      check_io(f:write("return " .. common.serialize(value, {pretty = true})))
      check_io(f:flush())
      check_io(f:close())
    end)
    if ok then
      -- Other processes read some keys while they change, so the file must never be missing during a replace.
      local renamed, rename_err = system.replace_file(tmp, path)
      if not renamed then
        os.remove(tmp)
        log("error", "error replacing storage file %s: %s", path, rename_err)
        return false, rename_err
      end
      if options and options.history then
        local kept, keep_err = storage.snapshot(module, key)
        if not kept then log("log_quiet", "Storage snapshot failed for %s[%s]: %s", module, key, tostring(keep_err)) end
      end
      return true
    else
      pcall(function() f:close() end)
      os.remove(tmp)
      log("error", "error writing storage file %s: %s", path, write_err)
      return false, write_err
    end
  else
    log("error", "error opening storage file %s for writing: %s", tmp, err)
    return false, err
  end
end


---Gets the list of keys saved under a module.
---
---@param module string The module under which the data is stored.
---@return table A table of keys under which data is stored for this module.
function storage.keys(module)
  local keys = system.list_dir(module_key_to_path(module)) or {}
  for i, key in ipairs(keys) do
    keys[i] = common.decode_filename_component(key)
  end
  return keys
end


---Clears data for a particular module and optionally key.
---
---@param module string The module under which the data is stored.
---@param key? string The key under which the data is stored. If omitted, will clear the entire store for this module.
function storage.clear(module, key)
  local path = module_key_to_path(module, key)
  if system.get_file_info(path) then
    common.rm(path, true)
  end
end


return storage
