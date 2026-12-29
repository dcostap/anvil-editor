-- A Project on another Machine has one key in the Sidebar, Shell App State, recent Projects and Workspaces:
-- `anvil-machine://<Machine ID>/<path on the Machine>`. Inside its Project process, paths stay native paths.
local fs = require "core.fs"

local machine_project = {}

local PREFIX = "anvil-machine://"

function machine_project.valid_id(id)
  return type(id) == "string" and #id >= 8 and #id <= 64 and id:match("^[0-9a-f]+$") ~= nil
end

-- The key of this process's Project when it is on another Machine, or nil.
machine_project.current = nil

function machine_project.key(machine, path)
  return PREFIX .. machine .. "/" .. path
end

-- Returns the Machine ID and the path of a key, or nil for another value.
function machine_project.parse(key)
  if type(key) ~= "string" then return end
  return key:match("^anvil%-machine://(%x+)/(.+)$")
end

function machine_project.is_key(value)
  return machine_project.parse(value) ~= nil
end

-- Names are presentation only. Keep the full key for routing and storage.
local tags = {}
function machine_project.tag(id)
  if type(id) ~= "string" or not id:match("^%x+$") then return "Machine" end
  if not tags[id] then
    tags[id] = "Machine " .. id:sub(1, 8)
    require("core.worker_pool").named("file_io", {worker_count = 1}):submit {
      kind = "file_read", payload = {path = machine_project.machine_file(id)},
      on_result = function(message)
        local bytes = message.payload.bytes
        if not bytes then return end
        local ok, record = pcall(require("core.json").decode, bytes)
        -- A paired record has a host and a port. A Reverse Dial file has the Machine's name.
        local host = ok and type(record) == "table" and record.machine == id and (record.host or record.name)
        if type(host) == "string" and host ~= "" and not host:find("%c") then
          tags[id] = host .. (record.host and record.port and record.port ~= 7690 and ":" .. tostring(record.port) or "")
          local core = require "core"
          core.redraw = true
          local picker = core.fuzzy_searcher_active_view
          if picker and picker.input then picker:refresh(picker.input:get_text()) end
        end
      end,
    }
  end
  return tags[id]
end

function machine_project.label(key, full_path)
  local id, path = machine_project.parse(key)
  if not id then return end
  local name = full_path and path or path:match("([^/\\]+)[/\\]*$") or path
  return name .. " @ " .. machine_project.tag(id)
end

function machine_project.own_id()
  local directory = USERDIR .. PATHSEP .. "machine"
  local file = io.open(directory .. PATHSEP .. "id", "rb")
  local own = file and file:read("*a")
  if file then file:close() end
  return own and own:match("^%x+$")
end

-- The Machine file for `fs.use_machine`: this PC's own server, the record of a paired Machine, or the file of a
-- Machine that reaches this PC only through a Reverse Dial. The Client reads the file again at each connect, so
-- a Reverse Dial file can appear later.
function machine_project.machine_file(machine)
  if machine_project.own_id() == machine then return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "server.json" end
  local record = USERDIR .. PATHSEP .. "machines" .. PATHSEP .. machine .. ".json"
  if system.get_file_info(record) then return record end
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "reverse" .. PATHSEP .. machine .. ".json"
end

-- Connects this Project process to the Machine of `key`, and returns the Project's path on the Machine.
function machine_project.use(key)
  local machine, path = machine_project.parse(key)
  local common = require "core.common"
  local guarded, seen = {path}, {[common.path_compare_key(path)] = true}
  machine_project.paths = nil
  fs.use_machine(machine_project.machine_file(machine), { path }, function(client)
    local supported = false
    for _, method in ipairs(client.features or {}) do supported = supported or method == "projects.paths" end
    if not supported then return end
    client:request("projects.paths", {project = path}, nil, function(err, state)
      if fs.machine ~= client then return end
      if err then return require("core").log_quiet("Machine Project Paths: %s", err.message) end
      local roots = {path}
      for _, entry in ipairs(state.entries) do
        roots[#roots + 1] = entry.path
        local id = common.path_compare_key(entry.path)
        if not seen[id] then guarded[#guarded + 1], seen[id] = entry.path, true end
      end
      -- An open View of a removed root must not start reading the Client's disk.
      require("core.machine_guard").set_roots(guarded)
      fs.roots, machine_project.paths = roots, state
      local core = require "core"
      if core.workspace_restored then
        local _, changed = require("core.project_paths").load_workspace_state(state)
        if changed then core.refresh_project_path_consumers("Machine Project Paths") end
      end
    end)
  end)
  machine_project.current = key
  return path
end

-- Guest PCs and paired Linux Projects use this PC's Pi. The server verifies the Linux peer again before relaying.
function machine_project.pi_host(key)
  local machine, path = machine_project.parse(key)
  if not machine then return end
  local file = io.open(machine_project.machine_file(machine), "rb")
  if not file then return end
  local ok, found = pcall(require("core.json").decode, file:read("*a") or "")
  file:close()
  if not ok or type(found) ~= "table" or found.machine ~= machine then return end
  local linux = path:sub(1, 1) == "/" and path:sub(1, 2) ~= "//"
  if found.guest ~= true and not (linux and found.host and found.level == "full" and found.pin) then return end
  local own = machine_project.own_id()
  return machine_project.valid_id(own) and own or nil
end

-- The folder on this PC where a shell starts for the Project `key` on another Machine. The sessions of one Project
-- share it. The Project's files are not there: Pi reaches them with Remote Tools.
function machine_project.work_folder(key)
  local common = require "core.common"
  local text, a, b = common.path_compare_key(key), 0, 0
  for i = 1, #text do
    local byte = text:byte(i)
    a, b = (a * 31 + byte) % 4294967296, (b * 131 + byte) % 4294967296
  end
  local path = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "work" .. PATHSEP .. string.format("%08x%08x", a, b)
  common.mkdirp(path)
  return path
end

-- The Machines that can run Pi for this PC's Projects: this PC gave each a Work Permission, and has a Full record
-- for it. Each item has `machine` and `name`. Each Fuzzy Searcher asks, so the IDs stay until the device list or
-- the folder of paired records changes.
local work_cache
function machine_project.work_machines()
  local path = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "devices.json"
  local devices = system.get_file_info(path)
  if not devices then return {} end
  local records = system.get_file_info(USERDIR .. PATHSEP .. "machines")
  local stamp = table.concat({devices.modified, devices.size, records and records.modified or 0}, ":")
  if not work_cache or work_cache.stamp ~= stamp then
    local file = io.open(path, "rb")
    local ok, saved = pcall(require("core.json").decode, file and file:read("*a") or "")
    if file then file:close() end
    local ids = {}
    for _, device in ipairs(ok and type(saved) == "table" and type(saved.devices) == "table" and saved.devices or {}) do
      local machine = type(device) == "table" and type(device.work) == "table" and device.work.machine
      local record = type(machine) == "string" and machine:match("^%x+$")
        and io.open(USERDIR .. PATHSEP .. "machines" .. PATHSEP .. machine .. ".json", "rb")
      if record then
        local read, found = pcall(require("core.json").decode, record:read("*a") or "")
        record:close()
        if read and type(found) == "table" and found.machine == machine and found.level == "full"
            and type(found.pin) == "string" and device.work.pin == found.pin then
          ids[#ids + 1] = machine
        end
      end
    end
    work_cache = {stamp = stamp, ids = ids}
  end
  local machines = {}
  for _, machine in ipairs(work_cache.ids) do
    machines[#machines + 1] = {machine = machine, name = machine_project.tag(machine)}
  end
  return machines
end

-- The name of this process's Project in the Sidebar and other processes: its key on a Machine, or its path.
function machine_project.root_key(path)
  return machine_project.current or path
end

-- The name of a folder that opens as a Project: a folder on this process's Machine gets its key.
-- Other paths and keys stay unchanged.
function machine_project.folder_key(path)
  local machine = machine_project.parse(machine_project.current)
  if machine and not machine_project.is_key(path) and fs.on_machine(path) then
    return machine_project.key(machine, path)
  end
  return path
end

return machine_project
