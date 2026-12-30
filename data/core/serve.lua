-- `anvil serve [<project>...]`: the Machine server. It runs Anvil's Lua without a window.
-- Without Projects, it serves the Projects of this user folder's Sidebar. One server runs for each user folder.
-- It listens on loopback. With LAN sharing on, it also listens on the local network, and a Client there must use TLS.
-- A loopback Client can use TLS too: Tailscale Serve forwards the bytes unchanged. Each Client sends `hello` first:
-- the local owner with the token from the discovery file, a paired device with its own token, and a new device with
-- a pairing code.
local common = require "core.common"
local json = require "core.json"
local machine = require "machine"
local net = require "net"

-- Shared modules, such as `core.project_files`, require "core". In the server they get this headless core.
local core = {threads = {}, background_threads = 0}
package.loaded.core = core
local PROTOCOL = 1
local FEATURES = {"projects.list", "files.list", "files.changes", "files.stat", "files.list_dir", "files.mkdir", "files.move", "files.copy", "files.delete", "search.start", "search.read", "search.cancel", "files.read", "files.write", "files.save_result", "files.put_temp", "pairing.start", "devices.list", "devices.revoke", "sharing.get", "sharing.set"}
if system.set_clipboard then FEATURES[#FEATURES + 1] = "clipboard.set" end
local linux_terminal = package.loaded.linux_terminal
local SERVICES = {"core.serve_files", "core.serve_search", "core.serve_layout", "core.serve_external", "core.serve_ports",
  "core.serve_exec"}
FEATURES[#FEATURES + 1] = "projects.paths"
FEATURES[#FEATURES + 1] = "projects.add"
FEATURES[#FEATURES + 1] = "projects.add.create"
FEATURES[#FEATURES + 1] = "files.transfer"
FEATURES[#FEATURES + 1] = "files.locate"
FEATURES[#FEATURES + 1] = "files.read.range"
for _, name in ipairs({"external.register", "external.list", "external.read", "external.post", "chat.read", "chat.recipients", "chat.send", "chat.reply"}) do
  FEATURES[#FEATURES + 1] = name
end
FEATURES[#FEATURES + 1] = "layout.get"
FEATURES[#FEATURES + 1] = "layout.set"
FEATURES[#FEATURES + 1] = "work.set"
FEATURES[#FEATURES + 1] = "reverse.offer"
for _, name in ipairs({"exec.start", "exec.read", "exec.cancel"}) do
  FEATURES[#FEATURES + 1] = name
end
for _, name in ipairs({"ports.open", "ports.read", "ports.write", "ports.close"}) do
  FEATURES[#FEATURES + 1] = name
end
if PLATFORM == "Windows" or linux_terminal then
  SERVICES[#SERVICES + 1] = "core.serve_terminal"
  for _, name in ipairs({"terminal.list", "terminal.attach", "terminal.read", "terminal.write", "terminal.detach",
      "terminal.start", "pi.new", "terminal.close", "pi.models", "pi.configure", "pi.image", "pi.compact", "pi.rewind", "pi.dequeue", "pi.draft", "pi.subagent"}) do
    FEATURES[#FEATURES + 1] = name
  end
  if not linux_terminal then
    for _, name in ipairs({"pi.start", "terminal.revive", "terminal.snooze", "projects.fold", "editor.call"}) do
      FEATURES[#FEATURES + 1] = name
    end
  end
  -- `terminal.list` accepts `known` and `wait`. Older servers list at once, so their Clients list on a timer.
  -- Linux gets Pi status from the live control connection, not a change to the host record.
  if not linux_terminal then FEATURES[#FEATURES + 1] = "terminal.list.wait" end
  FEATURES[#FEATURES + 1] = "pi.background"
end
local MAX_CLIENTS, MAX_REQUEST_JSON, MAX_FILE, HELLO_TIMEOUT = 32, 64 * 1024, 16 * 1024 * 1024, 10
local MAX_RANGE = 4 * 1024 * 1024
local MAX_SAVES, PAIRING_TIME, PAIRING_ATTEMPTS, MAX_NAME = 1024, 300, 5, 100
-- A View device only reads. These methods need Full control.
local FULL_CONTROL = {["projects.add"] = true, ["files.transfer"] = true, ["layout.set"] = true, ["files.write"] = true, ["files.put_temp"] = true, ["clipboard.set"] = true, ["files.mkdir"] = true, ["files.move"] = true,
  ["files.copy"] = true, ["files.delete"] = true, ["pairing.start"] = true, ["devices.list"] = true, ["devices.revoke"] = true,
  ["terminal.start"] = true, ["pi.new"] = true, ["pi.start"] = true, ["terminal.revive"] = true, ["terminal.snooze"] = true, ["projects.fold"] = true, ["terminal.close"] = true, ["pi.models"] = true, ["pi.configure"] = true,
  ["pi.image"] = true, ["pi.compact"] = true, ["pi.rewind"] = true, ["pi.dequeue"] = true, ["pi.draft"] = true, ["pi.subagent"] = true, ["sharing.set"] = true, ["external.register"] = true, ["external.post"] = true, ["chat.read"] = true,
  ["chat.recipients"] = true, ["chat.send"] = true, ["chat.reply"] = true, ["ports.open"] = true, ["ports.read"] = true,
  ["ports.write"] = true, ["ports.close"] = true, ["work.set"] = true, ["exec.start"] = true, ["exec.read"] = true,
  ["exec.cancel"] = true, ["guest.invite"] = true, ["guest.cancel"] = true, ["guest.accept"] = true, ["audio.attach"] = true, ["audio.transcribe"] = true, ["audio.speak"] = true, ["audio.cancel"] = true}
-- Tailscale Serve and other forwarders need a port that stays the same across restarts.
local DEFAULT_PORT, OWNER_CHECK_SECONDS = 7690, 1
if PLATFORM == "Windows" or linux_terminal then
  FULL_CONTROL["editor.call"] = true
  for method in pairs(require("core.machine_agents").methods) do
    FEATURES[#FEATURES + 1], FULL_CONTROL[method] = method, true
  end
end
-- A Client that does not read its replies holds them in memory. Above MAX_PENDING unsent bytes the server reads
-- no more requests from it, and after STALL_SECONDS without progress it closes the connection.
local MAX_PENDING, STALL_SECONDS = 64 * 1024 * 1024, 30
-- The first byte of a TLS handshake. A Machine frame starts with its type, 1 or 2.
local TLS_HANDSHAKE = 0x16
local server, test_root, lose_reply, fixed_port, owner, owner_created, waiting
-- The Reverse Dial and Work Permissions (`core.serve_reverse`).
local reverse
-- Guests of an invite (`core.serve_guest`). `--test-guest-seconds <n>` shortens the time until an absent guest ends.
local guest, guest_seconds
-- `--test-guest-address <host>` puts this address in invites, so a test does not use Tailscale.
local guest_address
-- `--test-lan-address <address>` replaces the address of all networks, so a test opens no port to the network.
local lan_address, share_address = "0.0.0.0", nil

-- A server often ends by a forced stop, and it logs little. So each record goes to disk at once.
local function log(...)
  if not core.session_log then return end
  core.session_log:write("INFO", string.format(...), "Machine")
  core.session_log:flush()
end

-- The part of the editor's runtime that shared modules use: logs, errors and scheduler threads.
core.log, core.log_quiet, core.warn = log, log, log
function core.error(...)
  log(...)
  return {}
end

function core.try(fn, ...)
  local ok, result = xpcall(fn, debug.traceback, ...)
  if ok then return true, result end
  log("Machine server error: %s", tostring(result))
  return false, result
end

local next_thread = 0
local function add_thread(f, key, background, ...)
  if not key then
    next_thread = next_thread + 1
    key = next_thread
  end
  local args = table.pack(...)
  core.threads[key] = {cr = coroutine.create(function() return core.try(f, table.unpack(args, 1, args.n)) end),
    wake = 0, background = background}
  return key
end

function core.add_thread(f, key, ...) return add_thread(f, key, false, ...) end
function core.add_background_thread(f, key, ...) return add_thread(f, key, true, ...) end
function core.wake_thread(key) if core.threads[key] then core.threads[key].wake = 0 end end
-- The server has no window, so it is never behind another app.
function core.in_background() return false end

-- Runs the due threads and returns the time until the next one is due.
local function run_threads()
  local now, due = system.get_time(), {}
  -- A thread can add threads, so the walk over the table does not resume them.
  for key, thread in pairs(core.threads) do
    if thread.wake <= now then due[#due + 1] = key end
  end
  for _, key in ipairs(due) do
    local thread = core.threads[key]
    if thread then
      local _, wait = coroutine.resume(thread.cr)
      if coroutine.status(thread.cr) == "dead" then
        if core.threads[key] == thread then core.threads[key] = nil end
      else
        thread.wake = system.get_time() + math.max(tonumber(wait) or 0, 0.001)
      end
    end
  end
  local next_wake = math.huge
  for _, thread in pairs(core.threads) do next_wake = math.min(next_wake, thread.wake) end
  local pools = package.loaded["core.worker_pool"]
  for _, pool in ipairs(pools and pools.open_pools() or {}) do pool:drain {max_ms = 4, max_messages = 256} end
  return next_wake - system.get_time()
end

local function write_file(path, text)
  local temporary = path .. ".tmp" .. system.get_process_id()
  local file = assert(io.open(temporary, "wb"))
  assert(file:write(text))
  assert(file:close())
  assert(system.replace_file(temporary, path))
end

-- The Machine ID is random and stays in USERDIR, because a path or a PC name can change.
local function machine_id(directory)
  local path = directory .. PATHSEP .. "id"
  local file = io.open(path, "rb")
  local id = file and file:read("*a")
  if file then file:close() end
  if id and id:match("^%x+$") then return id end
  id = net.random_token():sub(1, 32)
  write_file(path, id)
  return id
end

-- Paired devices stay in USERDIR. The file keeps the hash of each device's token, not the token.
local function load_devices(path)
  local file, err, errno = io.open(path, "rb")
  if not file and errno == 2 then return {}, {} end -- ENOENT on Windows and POSIX.
  assert(file, err)
  local ok, found = pcall(json.decode, file:read("*a") or "")
  file:close()
  assert(ok and type(found) == "table" and type(found.devices) == "table", "Invalid Machine device registry")
  assert(found.reserved == nil or type(found.reserved) == "table", "Invalid reserved Machine identities")
  return found.devices, found.reserved or {}
end

local function save_devices(devices, reserved)
  devices, reserved = devices or server.devices, reserved or server.reserved
  write_file(server.devices_path, json.encode {version = 1, devices = devices, reserved = reserved})
  server.devices, server.reserved = devices, reserved
end

local function find_device(id)
  for i, device in ipairs(server.devices) do
    if device.id == id then return device, i end
  end
  -- The grants of invites are in memory only, so they have no index in the saved devices.
  for _, device in ipairs(server.temporary) do
    if device.id == id then return device end
  end
end

-- A pairing code works one time, for PAIRING_TIME seconds, with PAIRING_ATTEMPTS wrong attempts.
-- Returns the new device and its token, or nil and an error code.
local function pair_device(params)
  local pairing = server.pairing
  if not pairing or system.get_time() > pairing.expires then
    server.pairing = nil
    return nil, "pairing_ended"
  end
  if params.pair ~= pairing.code then
    pairing.attempts = pairing.attempts + 1
    if pairing.attempts >= PAIRING_ATTEMPTS then server.pairing = nil end
    log("Machine server refused a pairing code: attempt %d", pairing.attempts)
    return nil, "unauthorized"
  end
  server.pairing = nil
  -- Only the holder of a regular device token can renew its grant. A name or an address is not proof.
  local old, index = find_device(params.device)
  local renew = index and not old.work and not old.machine and not pairing.replace
    and type(params.token) == "string" and machine.content_version(params.token) == old.token
  local token = renew and params.token or net.random_token()
  local device = {id = renew and old.id or net.random_token():sub(1, 16), level = pairing.level, paired = os.time(),
    name = type(params.name) == "string" and params.name ~= "" and params.name:sub(1, MAX_NAME) or "Device",
    token = machine.content_version(token)}
  local devices, reserved = common.merge(server.devices), common.merge(server.reserved)
  devices[renew and index or #devices + 1] = device
  if pairing.replace then
    device.machine = pairing.replace
    reserved[pairing.replace] = nil
  end
  if not pcall(save_devices, devices, reserved) then return nil, "save_failed" end
  if renew and old.level ~= device.level then
    for _, client in ipairs(server.clients) do
      if client.device == device.id then client.dead = true end
    end
  end
  log("Machine server paired device %s with %s access", device.id, device.level)
  return device, token
end

-- Returns the access level, the device and a new device's token. Returns nil and an error code
-- when the credentials are not valid.
local function log_in(params, reverse_device, at_guest_door)
  if at_guest_door then return guest.log_in(params) end
  if params.pair ~= nil then
    local device, token = pair_device(params)
    if not device then return nil, token end
    return device.level, device, token
  elseif params.device ~= nil then
    local device = find_device(params.device)
    if device and device.level ~= "guest" and (not device.work or device.id == reverse_device) and type(params.token) == "string"
        and machine.content_version(params.token) == device.token then
      return device.level, device
    end
  elseif params.token == server.token then
    return "full"
  end
end

-- Opens a loopback listener on a free port. Returns the listener and the port, or nil and an error.
local function open_free_listener(address, token)
  local listener, err
  for i = 1, 128 do
    -- Spread attempts across the range: Windows can exclude many adjacent ports.
    local port = 49152 + (tonumber(token:sub(1, 4), 16) + i * 127) % 16384
    listener, err = net.create_server(address, port)
    if listener then return listener, port end
  end
  return nil, err
end

local function open_listener(token)
  local address = assert(net.resolve_address("127.0.0.1"))
  assert(address:wait_until_resolved(5000) == "success", "Cannot resolve the loopback address")
  if fixed_port and fixed_port ~= 0 then
    local listener, err = net.create_server(address, fixed_port)
    if not listener then error("Cannot listen on port " .. fixed_port .. ": " .. tostring(err)) end
    return listener, fixed_port
  end
  local listener, err
  if not fixed_port then
    listener, err = net.create_server(address, DEFAULT_PORT)
    if listener then return listener, DEFAULT_PORT end
    log("Machine server cannot use port %d, so it uses another port: %s", DEFAULT_PORT, tostring(err))
  end
  local port
  listener, port = open_free_listener(address, token)
  if listener then return listener, port end
  error("Cannot open the Machine server's listener: " .. tostring(port))
end

-- The server's TLS certificate stays in USERDIR, because paired Clients pin it.
local function load_tls(directory)
  local function read(name)
    local file = io.open(directory .. PATHSEP .. name, "rb")
    local bytes = file and file:read("*a")
    if file then file:close() end
    return bytes
  end
  local key, cert = read("tls-key.der"), read("tls-cert.der")
  local identity = key and cert and net.tls_identity(key, cert)
  if identity then return identity end
  key, cert = assert(net.create_tls_identity())
  write_file(directory .. PATHSEP .. "tls-key.der", key)
  write_file(directory .. PATHSEP .. "tls-cert.der", cert)
  log("Machine server made a new TLS certificate")
  return assert(net.tls_identity(key, cert))
end

local function sharing_path()
  return USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "sharing.json"
end

-- Opens or closes the listener on the local network. Returns true, or nil and an error.
local function share_on_lan(on)
  if not on then
    if server.lan then server.lan:close() end
    server.lan = nil
    -- Devices on the network lose access at once, as after a revocation.
    for _, client in ipairs(server.clients) do
      if client.lan then client.dead = true end
    end
    return true
  end
  if server.lan then return true end
  local host = share_address or lan_address
  local address = net.resolve_address(host)
  if not address or address:wait_until_resolved(5000) ~= "success" then return nil, "Cannot resolve " .. host end
  local listener, err = net.create_server(address, server.port)
  if not listener then return nil, tostring(err) end
  server.lan = listener
  return true
end

local function reply(client, id, value, bytes)
  -- `--test-lose-reply <method>` does the first such request, then closes the connection without its reply.
  if lose_reply and lose_reply == client.method then
    lose_reply, client.dead = nil, true
    log("Machine server lost the reply to %s for a test", client.method)
    return
  end
  -- A service can reply after its Client went away.
  if client.dead then return end
  local ok, err = client.socket:write(machine.frame("reply", id, json.encode(value), bytes))
  if not ok then
    log("Machine server cannot write to a Client: %s", tostring(err))
    client.dead = true
  end
end

local function fail(client, id, code, message, details, bytes)
  local err = {code = code, message = message}
  for key, value in pairs(details or {}) do err[key] = value end
  reply(client, id, {error = err}, bytes)
end

-- `--test-root <folder>` keeps the files under a private folder: Machine path C:\a\b is <folder>\C\a\b.
-- Only tests use it, so one PC can hold a Client copy and a different Machine copy at the same path.
local function disk_path(path)
  if not test_root then return path end
  return test_root .. PATHSEP .. path:gsub("^(%a):", "%1"):gsub("^[/\\]+", "")
end

-- The Sidebar lists the recent Projects of the user folder's app state, and Scratch first.
-- The server reads the list again when the app state file changes.
local function sidebar_projects()
  local state_path = USERDIR .. PATHSEP .. "appstate.lua"
  local info = system.get_file_info(state_path)
  local stamp = info and info.modified .. ":" .. info.size or false
  if server.sidebar and server.sidebar_stamp == stamp then return server.sidebar end
  local recents = {}
  local chunk = info and loadfile(state_path, "t", {})
  local ok, state = pcall(chunk or function() end)
  if ok and type(state) == "table" and type(state.recents) == "table" then recents = state.recents end
  local projects, seen = {}, {}
  local function add(path, scratch)
    path = type(path) == "string" and common.is_absolute_path(path) and common.normalize_volume(path)
    local key = path and common.path_compare_key(path)
    local found = path and system.get_file_info(disk_path(path))
    if key and not seen[key] and found and found.type == "dir" then
      seen[key] = true
      projects[#projects + 1] = {path = path, scratch = scratch or nil}
    end
  end
  add(USERDIR .. PATHSEP .. "scratch", true)
  for _, path in ipairs(recents) do add(path) end
  server.sidebar, server.sidebar_stamp = projects, stamp
  log("Machine server read the Sidebar list: %d Projects", #projects)
  return projects
end

local function projects()
  return server.projects or sidebar_projects()
end

-- The desktop shell's saved Windows (`src/shell_state.c`): the Projects that open Windows show, and the last activity
-- of each Project, by path key.
local function shell_state()
  local state_path = USERDIR .. PATHSEP .. "shell-windows.state"
  local info = system.get_file_info(state_path)
  local stamp = info and info.modified .. ":" .. info.size or false
  if server.shell and server.shell_stamp == stamp then return server.shell end
  local file = info and io.open(state_path, "rb")
  local text = file and file:read("*a") or ""
  if file then file:close() end
  local state, open = {loaded = {}, activity = {}}, {}
  local function path_of(length, rest) return common.path_compare_key(rest:sub(1, tonumber(length))) end
  for line in text:gmatch("[^\r\n]+") do
    local id, length, rest = line:match("^window (%d+) %-?%d+ %-?%d+ %-?%d+ %-?%d+ %d %d (%d+) (.*)$")
    if id then
      open[id] = true
      if tonumber(length) > 0 then state.loaded[path_of(length, rest)] = true end
    end
    id, length, rest = line:match("^loaded (%d+) (%d+) (.*)$")
    if id and open[id] then state.loaded[path_of(length, rest)] = true end
    local time
    time, length, rest = line:match("^project (%d+) (%d+) (.*)$")
    if time and tonumber(time) > 0 then state.activity[path_of(length, rest)] = tonumber(time) end
  end
  server.shell, server.shell_stamp = state, stamp
  return state
end

local function contains(folder, path)
  return common.path_equals(path, folder) or common.path_belongs_to(path, folder)
end

-- For a create, resolve the nearest existing parent. Do not treat access
-- errors or dangling links as missing entries.
local function resolved_disk(path)
  local suffix = {}
  while path do
    local resolved, missing = machine.final_path(path)
    if resolved then
      if #suffix == 0 then return resolved end
      return resolved .. (resolved:sub(-1) == PATHSEP and "" or PATHSEP) .. table.concat(suffix, PATHSEP)
    end
    if not missing or #suffix >= 256 then return end
    local parent = common.dirname(path)
    if not parent or parent == path then return end
    table.insert(suffix, 1, common.basename(path))
    path = parent:match("^%a:$") and parent .. PATHSEP or parent
  end
end

local function is_private(disk)
  for _, folder in ipairs(server.private) do
    if contains(folder, disk) then return true end
  end
  return false
end

-- Read only host-owned Workspace slots. Never accept a list of roots from a Client.
local path_states = {}
local function slot_path(key)
  return USERDIR .. PATHSEP .. "storage" .. PATHSEP .. "ws" .. PATHSEP .. common.encode_filename_component(key)
end

local function load_paths(root)
  local selected = require("core.workspace_slots").matching(root, function(_, key)
    local chunk = loadfile(slot_path(key), "t", {})
    if chunk then
      local ok, workspace = pcall(chunk)
      if ok then return workspace end
    end
  end)[1]
  local workspace = selected and selected.workspace or {}
  local saved = workspace.project_paths or {}
  local state = {entries = {}, root_read_only = saved.root_read_only or nil}
  local roots = {}
  local function add(entry)
    if type(entry) ~= "table" or type(entry.path) ~= "string" or entry.path == "" then return end
    local path = common.normalize_path(common.is_absolute_path(entry.path) and entry.path or root .. PATHSEP .. entry.path)
    local disk = machine.final_path(disk_path(path))
    local info = disk and system.get_file_info(disk)
    if not info or info.type ~= "dir" or is_private(disk) then return end
    if contains(root, path) and not contains(machine.final_path(disk_path(root)), disk) then return end
    state.entries[#state.entries + 1] = {path = path, role = entry.role, label = entry.label,
      read_only = entry.read_only, rank_penalty = entry.rank_penalty, filetree_style = entry.filetree_style}
    if not contains(root, path) then roots[#roots + 1] = path end
  end
  for _, entry in ipairs(saved.entries or saved) do add(entry) end
  for _, path in ipairs(workspace.directories or {}) do add({path = path, role = "external"}) end
  local slot = selected and slot_path(selected.key)
  local info = slot and system.get_file_info(slot)
  path_states[root] = info and {roots = roots, slot = slot, size = info.size, modified = info.modified} or nil
  return state
end

local function content_roots()
  local roots = {}
  for _, project in ipairs(projects()) do
    local path = project.path
    roots[#roots + 1] = path
    local state = path_states[path]
    if state then
      local info = system.get_file_info(state.slot)
      if not info or state.modified ~= info.modified or state.size ~= info.size then
        load_paths(path)
        state = path_states[path]
      end
      for _, extra in ipairs(state and state.roots or {}) do roots[#roots + 1] = extra end
    end
  end
  return roots
end

-- Returns the normalized absolute path, or nil, an error code and a message. The path can be outside the Projects.
local function valid_path(path)
  if type(path) ~= "string" or not common.is_absolute_path(path) then
    return nil, "invalid_path", "The path must be absolute"
  end
  if path:find("%z") or #path > 32767 then return nil, "invalid_path", "Invalid path" end
  local ok, normalized = pcall(common.normalize_path, path)
  if not ok then return nil, "invalid_path", "Invalid path" end
  path = normalized
  if PLATFORM == "Windows" and (path:match("^\\\\[?.]\\") or path:gsub("^%a:", ""):find('[:*?"<>|]')
      or path:match("[ .]\\") or path:match("[ .]$") or common.path_has_windows_reserved_filename(path)) then
    return nil, "invalid_path", "Invalid Windows path"
  end
  return path
end

-- Returns the absolute Machine path, or nil, an error code and a message. `outside` also allows a path outside the
-- Projects, but never the credential folders.
local function check_path(path, outside)
  local code, message
  path, code, message = valid_path(path)
  if not path then return nil, code, message end
  for _, root in ipairs(content_roots()) do
    if contains(root, path) then
      local disk = resolved_disk(disk_path(path))
      if not disk then return nil, "invalid_path", "Cannot resolve the path" end
      if is_private(disk) then
        return nil, "private", "The path holds the credentials of this Machine"
      end
      if contains(machine.final_path(disk_path(root)), disk) then return path, nil, nil, disk end
    end
  end
  if outside then
    local disk = resolved_disk(disk_path(path))
    if not disk then return nil, "invalid_path", "Cannot resolve the path" end
    if is_private(disk) then return nil, "private", "The path holds the credentials of this Machine" end
    return path, nil, nil, disk
  end
  return nil, "outside_project", "The path is not in a Project of this Machine"
end

-- A process start folder, which can be anywhere: a Full control device can run any command anyway.
-- Returns the folder's disk path, or nil, an error code and a message.
local function check_folder(path)
  local code, message
  path, code, message = valid_path(path)
  if not path then return nil, code, message end
  local disk = disk_path(path)
  local info = system.get_file_info(disk)
  if not info or info.type ~= "dir" then return nil, "not_a_folder", "The folder does not exist" end
  return disk
end

-- True when a Project root is inside the path, so a change of the path changes that Project too.
local function holds_project(path)
  local disk = resolved_disk(disk_path(path))
  for _, root in ipairs(content_roots()) do
    if contains(disk, machine.final_path(disk_path(root))) or contains(path, root) then return true end
  end
  return false
end

-- Returns the Project root that `path` names, or nil.
local function project_root(path)
  if type(path) ~= "string" then return end
  for _, project in ipairs(projects()) do
    if common.path_equals(path, project.path) then return project.path end
  end
end

-- A Client with Full control can ask to read files outside the Projects. It can already run any command, so this gives
-- no new access.
local function reads_outside(client, params)
  return params.outside == true and client.level == "full"
end

-- Returns the absolute Machine path of a request, or nothing after it sends the error.
local function request_path(client, id, params, outside)
  local path, code, message = check_path(params.path, outside)
  if not path then return fail(client, id, code, message) end
  return path
end

-- Returns the file's bytes, or nil, an error code and a message.
local function load_file(path)
  local info = system.get_file_info(path)
  if not info then return nil, "not_found", "The file does not exist" end
  if info.type ~= "file" then return nil, "not_a_file", "The path is not a file" end
  if info.size > MAX_FILE then return nil, "too_large", "The file is too large" end
  local file, err = io.open(path, "rb")
  if not file then return nil, "read_failed", tostring(err) end
  local bytes = file:read("*a") or ""
  file:close()
  return bytes
end

-- `files.read {path, offset, length}` gives up to `length` bytes from `offset`, and the file's size. A Client reads
-- a large file in parts this way, for example to stream a video.
local function read_range(client, id, path, params)
  local offset, length = params.offset, params.length
  if type(offset) ~= "number" or offset < 0 or offset % 1 ~= 0 or type(length) ~= "number" or length < 1
      or length > MAX_RANGE or length % 1 ~= 0 then
    return fail(client, id, "invalid_request", "offset and length must be whole numbers, with length from 1 to 4 MiB")
  end
  local disk = disk_path(path)
  local info = system.get_file_info(disk)
  if not info then return fail(client, id, "not_found", "The file does not exist") end
  if info.type ~= "file" then return fail(client, id, "not_a_file", "The path is not a file") end
  local file, err = io.open(disk, "rb")
  if not file then return fail(client, id, "read_failed", tostring(err)) end
  local bytes = ""
  if offset < info.size and file:seek("set", offset) then bytes = file:read(length) or "" end
  file:close()
  reply(client, id, {result = {size = info.size, offset = offset}}, bytes)
end

local function read_file(client, id, params)
  local path = request_path(client, id, params, reads_outside(client, params))
  if not path then return end
  if params.offset ~= nil then return read_range(client, id, path, params) end
  local bytes, code, message = load_file(disk_path(path))
  if not bytes then return fail(client, id, code, message, code == "too_large" and {limit = MAX_FILE} or nil) end
  local version = machine.content_version(bytes)
  reply(client, id, {result = {size = #bytes, version = version}}, version ~= params.known_version and bytes or nil)
end

-- The server keeps the result of each recent save ID, so a Client that lost a reply can ask for it.
local function remember_save(save, version)
  if server.saves[save] == nil then
    server.save_order[#server.save_order + 1] = save
    if #server.save_order > MAX_SAVES then server.saves[table.remove(server.save_order, 1)] = nil end
  end
  server.saves[save] = version
end

-- `files.write {path, base, save}` replaces the whole file, but only while it has the version `base`.
-- Without `base`, it only creates a file. A conflict sends the current version and bytes.
local function write_file_request(client, id, params, bytes)
  local path = request_path(client, id, params)
  if not path then return end
  if params.base ~= nil and type(params.base) ~= "string" or params.save ~= nil and type(params.save) ~= "string" then
    return fail(client, id, "invalid_request", "The base and the save ID must be strings")
  end
  local disk = disk_path(path)
  local current, code, message = load_file(disk)
  if not current and code ~= "not_found" then return fail(client, id, code, message) end
  local version = current and machine.content_version(current)
  if version ~= params.base then
    log("Machine server refused a write: the file changed")
    return fail(client, id, "conflict", "The file changed on the Machine", {version = version}, current)
  end
  common.mkdirp(common.dirname(disk))
  local temporary = disk .. ".anvil-tmp" .. system.get_process_id()
  local file, err = io.open(temporary, "wb")
  local ok = file and file:write(bytes) and system.sync_file(file)
  if file then file:close() end
  if ok then ok, err = system.replace_file(temporary, disk) end
  if not ok then
    os.remove(temporary)
    return fail(client, id, "write_failed", tostring(err or "The file was not written"))
  end
  local written = machine.content_version(bytes)
  if params.save then remember_save(params.save, written) end
  reply(client, id, {result = {version = written}})
end

-- `files.save_result {save}` gives the version that a save wrote. A restarted server knows no saves.
local function save_result(client, id, params)
  local version = type(params.save) == "string" and server.saves[params.save]
  if not version then return fail(client, id, "unknown_save", "This Machine has no result for the save") end
  reply(client, id, {result = {version = version}})
end

-- Pasted and dropped files stay this many seconds. Each new one removes the older ones.
local TEMP_SECONDS = 7 * 24 * 3600

-- `files.put_temp {name}` keeps the bytes in a new file named `name` in this Machine's temporary folder, and gives
-- its `path`. A Terminal on a Client types that path for a pasted image or a dropped file, because the Client's own
-- paths do not exist here.
local function put_temp(client, id, params, bytes)
  local name = type(params.name) == "string" and params.name:match("[^/\\]+$")
  name = name and (name:gsub("[%c<>:\"|?*]", "_"))
  if not name or name == "" or name:match("^%.+$") or #name > 128 then
    return fail(client, id, "invalid_request", "The file needs a name")
  end
  if not bytes or #bytes == 0 then return fail(client, id, "invalid_request", "The file is empty") end
  -- On Linux /tmp is shared. Never walk or prune a predictable directory another user could own.
  local root = linux_terminal and USERDIR .. "/machine/anvil-pastes"
    or (os.getenv("TEMP") or os.getenv("TMP") or os.getenv("TMPDIR") or "/tmp") .. PATHSEP .. "anvil-pastes"
  if linux_terminal then net.private_directory(root) end
  local now = os.time()
  for _, old in ipairs(system.list_dir(root) or {}) do
    local info = system.get_file_info(root .. PATHSEP .. old)
    if info and info.type == "dir" and now - (info.modified or now) > TEMP_SECONDS then
      common.rm(root .. PATHSEP .. old, true)
    end
  end
  local folder = root .. PATHSEP .. os.date("%Y%m%d-%H%M%S") .. "-" .. net.random_token():sub(1, 8)
  local path = folder .. PATHSEP .. name
  local file = common.mkdirp(folder) and io.open(path, "wb")
  local ok = file and file:write(bytes)
  if file then file:close() end
  if not ok then return fail(client, id, "write_failed", "The Machine could not write " .. name) end
  reply(client, id, {result = {path = path}})
end

-- `clipboard.set` puts the bytes, UTF-8 text, on this Machine's clipboard. Pi pastes from the clipboard of the computer
-- that it runs on, so a Client sends its own clipboard first.
local function set_clipboard(client, id, bytes)
  if not system.set_clipboard(bytes or "") then
    return fail(client, id, "clipboard_failed", "The Machine could not write its clipboard")
  end
  reply(client, id, {result = {}})
end

-- `pairing.start {level}` makes a new pairing code. It replaces an earlier code.
local function start_pairing(client, id, params)
  if params.replace ~= nil and (client.device or params.level ~= "full" or not server.reserved[params.replace]) then
    return fail(client, id, "forbidden", "Only the owner can pair a replacement for a revoked Machine")
  end
  if params.level ~= "view" and params.level ~= "full" then
    return fail(client, id, "invalid_request", "The level must be view or full")
  end
  local code = string.format("%06d", tonumber(net.random_token():sub(1, 8), 16) % 1000000)
  server.pairing = {code = code, level = params.level, replace = params.replace, attempts = 0, expires = system.get_time() + PAIRING_TIME}
  log("Machine server started pairing for %s access", params.level)
  reply(client, id, {result = {code = code, expires_in = PAIRING_TIME, pin = server.tls:fingerprint()}})
end

-- The Machine ID of `key`, the key of a Project on another Machine with Terminals on this PC, such as a Pi for it. Only
-- the owner and devices with Full control reach such a key. Path comparison normalizes the whole key, so the key must
-- be canonical: a lowercase Machine ID, and an absolute path with no `.` or `..` part and no nested key.
local function key_machine(client, key)
  local machine_project = require "core.machine_project"
  local machine_id, path = machine_project.parse(key)
  if client.level ~= "full" or not machine_id or machine_id == server.machine or not machine_id:match("^[0-9a-f]+$")
      or machine_project.is_key(path) or not (path:match("^%a:[/\\]") or path:match("^[/\\]")) then
    return nil
  end
  for part in path:gmatch("[^/\\]+") do
    if part == "." or part == ".." then return nil end
  end
  return machine_id
end

-- Returns `key` when `client` may start Pi here for it: the owner, or the device whose Reverse Dial binding names the
-- key's Machine.
local function machine_key(client, key)
  local machine_id = key_machine(client, key)
  if not machine_id then return nil end
  if not client.device then return key end
  local device = find_device(client.device)
  return device and device.machine == machine_id and key or nil
end

-- Returns `key` when `client` may reach the sessions of this Project here: the owner, or a device that the owner paired
-- with Full control. Such a device can already run any program on this PC. A Work Permission is not a pairing.
local function session_key(client, key)
  if not key_machine(client, key) then return nil end
  if not client.device then return key end
  local device = find_device(client.device)
  return device and not device.work and key or nil
end

-- The name of another Machine, from its Reverse Dial or its device.
local function machine_name(id)
  local name = reverse and reverse.name(id)
  for _, devices in ipairs({server.devices, server.temporary}) do
    for _, device in ipairs(devices) do
      if not name and device.machine == id then name = device.name end
    end
  end
  return name or "Machine " .. id:sub(1, 8)
end

-- `loaded` marks a Project that a desktop Window shows. `activity` is its last activity in Unix seconds.
-- `projects.list {sessions, deferred, machines}` optionally includes saved sessions as well as running ones. With
-- `machines` and `sessions`, the list ends with the Projects on other Machines that have sessions here. Their `path` is
-- the Project's key, not a folder of this Machine, and `machine_name` names the other Machine.
-- The Projects that the desktop Sidebar folds, from its saved state. Each Window saves its own folds. A Project folds
-- when a Window folds it.
local function sidebar_folds()
  local folds = {}
  local ok, saved = pcall(require("core.storage").load, "sidebar", "folding")
  if not ok or type(saved) ~= "table" then return folds end
  for _, window in pairs(saved) do
    if type(window) == "table" then
      for key, value in pairs(window) do
        local path = type(key) == "string" and key:match("^project:(.+)$")
        if path and value == true then folds[common.path_compare_key(path)] = true end
      end
    end
  end
  return folds
end

local function list_projects(client, id, params)
  local state, folds, list = shell_state(), sidebar_folds(), {}
  local sessions, paths
  if params.sessions == true and server.sessions_by_project then
    sessions, paths = server.sessions_by_project(nil, params.deferred == true)
  end
  local function add(path, scratch, name)
    local key = common.path_compare_key(path)
    list[#list + 1] = {path = path, scratch = scratch, machine_name = name, loaded = state.loaded[key],
      activity = state.activity[key], collapsed = folds[key], sessions = sessions and (sessions[key] or {}) or nil}
  end
  for _, project in ipairs(projects()) do add(project.path, project.scratch) end
  if params.machines == true and sessions then
    local others = {}
    for _, path in pairs(paths) do
      if session_key(client, path) then others[#others + 1] = path end
    end
    table.sort(others)
    for _, path in ipairs(others) do add(path, nil, machine_name(key_machine(client, path))) end
  end
  reply(client, id, {result = {projects = list}})
end

-- `projects.add {path}` adds a folder of this Machine to the top of the Sidebar's recent Projects, so a Client can
-- open it as a Project. Full control can already start a Terminal in any folder, so it gives no new access. Each
-- Project process merges its own changes into the saved list, so they keep the new Project. A server with a fixed
-- list of Projects refuses it.
local function add_project(folder, create)
  if server.projects then return nil, "fixed_projects", "This Machine serves a fixed list of Projects" end
  local path, code, message = valid_path(folder)
  if not path then return nil, code, message end
  path = common.normalize_volume(path)
  local target = disk_path(path)
  local disk, missing = machine.final_path(target)
  if missing and create == true then
    local destination = resolved_disk(target)
    if not destination then return nil, "invalid_path", "Cannot resolve the folder" end
    if is_private(destination) then return nil, "private", "The folder holds the credentials of this Machine" end
    if not common.mkdirp(target) then return nil, "create_failed", "Cannot create this folder" end
    disk = machine.final_path(target)
  end
  local info = disk and system.get_file_info(disk)
  if not info or info.type ~= "dir" then return nil, "not_a_folder", "This Machine has no such folder" end
  if is_private(disk) then return nil, "private", "The folder holds the credentials of this Machine" end
  local known = project_root(path)
  if known then return known end
  local state_path = USERDIR .. PATHSEP .. "appstate.lua"
  local ok, state = true, {}
  if system.get_file_info(state_path) then ok, state = pcall(loadfile(state_path, "t", {})) end
  -- Do not replace an App State that cannot be read: it also keeps the window and other values.
  if not ok or type(state) ~= "table" then
    return nil, "save_failed", "Cannot read the recent Projects of this Machine"
  end
  local recents = {path}
  for _, other in ipairs(type(state.recents) == "table" and state.recents or {}) do
    if type(other) == "string" and not common.path_equals(other, path) then recents[#recents + 1] = other end
  end
  state.recents = recents
  if not pcall(write_file, state_path, "return " .. common.serialize(state, {pretty = true})) then
    return nil, "save_failed", "Cannot save the recent Projects of this Machine"
  end
  server.sidebar = nil
  return path
end

local function list_devices(client, id)
  local devices = {}
  for _, device in ipairs(server.devices) do
    devices[#devices + 1] = {id = device.id, name = device.name, level = device.level, paired = device.paired,
      work = device.work and device.work.machine or nil, machine = device.machine}
  end
  for _, device in ipairs(server.temporary) do
    devices[#devices + 1] = {id = device.id, name = device.name, level = device.level, paired = device.paired,
      work = device.work and device.work.machine or nil, machine = device.machine, temporary = true}
  end
  local connected = {}
  for _, peer in ipairs(server.clients) do
    if peer.device and not peer.dead then connected[peer.device] = true end
  end
  for _, device in ipairs(devices) do device.connected = connected[device.id] or false end
  local pairing = not client.device and server.pairing
  reply(client, id, {result = {devices = devices, invite_expires_in = guest.invite_left(),
    pairing = pairing and pairing.expires > system.get_time() and pairing.code or nil}})
end

-- `devices.revoke {device}` removes the device and closes its connections at once.
local function revoke_device(client, id, params)
  local device, index = find_device(params.device)
  if device and guest.remove(device) then return reply(client, id, {result = true}) end
  if not index then return fail(client, id, "unknown_device", "This Machine has no such device") end
  local devices, reserved = common.merge(server.devices), common.merge(server.reserved)
  table.remove(devices, index)
  if device.machine then reserved[device.machine] = true end
  if not pcall(save_devices, devices, reserved) then return fail(client, id, "save_failed", "Cannot save device registry") end
  for _, other in ipairs(server.clients) do
    if other.device == params.device and other ~= client then other.dead = true end
  end
  if client.device == params.device then client.closing = true end
  log("Machine server revoked device %s", params.device)
  reply(client, id, {result = true})
end

local function sharing_state()
  return {lan = server.lan ~= nil, port = server.port, error = server.lan_error}
end

-- `sharing.set {lan}` turns sharing on the local network on or off. The choice stays across restarts.
local function set_sharing(client, id, params)
  if share_address then return fail(client, id, "fixed_address", "This server shares only on its startup address") end
  if type(params.lan) ~= "boolean" then return fail(client, id, "invalid_request", "lan must be true or false") end
  local ok, err = share_on_lan(params.lan)
  server.lan_error = not ok and err or nil
  if not ok then
    log("Machine server cannot share on the local network: %s", err)
    return fail(client, id, "listen_failed", "Cannot listen on the local network: " .. err)
  end
  write_file(sharing_path(), json.encode {version = 1, lan = params.lan})
  log("Machine server sharing on the local network: %s", tostring(params.lan))
  reply(client, id, {result = sharing_state()})
end

local services = {}

local function handle(client, id, body, bytes)
  local ok, request = pcall(json.decode, body)
  local params = ok and type(request) == "table" and (request.params or {})
  client.method = type(params) == "table" and request.method or nil
  if type(params) ~= "table" or type(request.method) ~= "string" then
    if not client.authorized then client.closing = true end
    return fail(client, id, "invalid_request", "The request needs a method and a params object")
  end
  if request.method == "hello" then
    -- Terminal links and waiting requests belong to the identity of the connection, so it never changes.
    if client.authorized then
      client.closing = true
      return fail(client, id, "invalid_request", "This connection has already sent hello")
    end
    -- The version comes first: a later protocol can send its credentials in another way.
    if params.protocol ~= PROTOCOL then
      client.closing = true
      return fail(client, id, "protocol", "This Machine uses another protocol version", {protocol = PROTOCOL})
    end
    local level, device, token
    if reverse.check_hello(client, params) then level, device, token = log_in(params, client.reverse, client.guest) end
    if not level then
      client.closing = true
      if device == "save_failed" then return fail(client, id, device, "Cannot save device registry") end
      if device == "pairing_ended" then
        log("Machine server refused a pairing code: no code is active")
        return fail(client, id, "pairing_ended",
          "The pairing code has ended. Make a new code on the Machine with: anvil machine code full")
      end
      log("Machine server refused a Client: credentials not valid")
      return fail(client, id, "unauthorized", "The credentials are not valid")
    end
    if params.paired ~= nil then
      client.decoder:limits(MAX_REQUEST_JSON, MAX_FILE)
      return reverse.connect_paired(client, id, params.paired, level, device)
    end
    if params.relay ~= nil then
      local result, code, message = reverse.relay(client, params, level, device)
      if not result then
        client.closing = true
        return fail(client, id, code, message)
      end
      client.authorized, client.level = true, result.level
      client.decoder:limits(MAX_REQUEST_JSON, MAX_FILE)
      return reply(client, id, {result = result})
    end
    client.authorized, client.level, client.device = true, level, device and device.id
    client.name = device and device.name
    client.decoder:limits(MAX_REQUEST_JSON, MAX_FILE)
    return reply(client, id, {result = {protocol = PROTOCOL, machine = server.machine, epoch = server.epoch,
      os = PLATFORM, shell = require("core.serve_exec").shell(), features = FEATURES, level = level, device = token and {id = device.id, token = token}}})
  end
  if not client.authorized then
    client.closing = true
    return fail(client, id, "unauthorized", "Send hello first")
  end
  if not guest.allows(client, request.method) then
    return fail(client, id, "forbidden", "This PC is a guest: it cannot use this Machine")
  end
  reverse.request(client, request.method)
  if FULL_CONTROL[request.method] and client.level ~= "full" then
    return fail(client, id, "forbidden", "This device has View access")
  end
  -- A Client checks that a quiet connection still works.
  if request.method == "ping" then return reply(client, id, {result = {}}) end
  if request.method == "projects.list" then return list_projects(client, id, params) end
  if request.method == "projects.add" then
    local path, code, message = add_project(params.path, params.create)
    if not path then return fail(client, id, code, message) end
    return reply(client, id, {result = {path = path}})
  end
  if request.method == "projects.paths" then
    local root = project_root(params.project)
    if not root then return fail(client, id, "not_a_project", "Unknown Project") end
    return reply(client, id, {result = load_paths(root)})
  end
  if request.method == "files.read" then return read_file(client, id, params) end
  if request.method == "files.write" then return write_file_request(client, id, params, bytes) end
  if request.method == "files.save_result" then return save_result(client, id, params) end
  if request.method == "files.put_temp" then return put_temp(client, id, params, bytes) end
  if request.method == "clipboard.set" and system.set_clipboard then return set_clipboard(client, id, bytes) end
  if request.method == "pairing.start" then return start_pairing(client, id, params) end
  if request.method == "devices.list" then return list_devices(client, id) end
  if request.method == "devices.revoke" then return revoke_device(client, id, params) end
  if request.method == "sharing.get" then return reply(client, id, {result = sharing_state()}) end
  if request.method == "sharing.set" then return set_sharing(client, id, params) end
  if services[request.method] then return services[request.method](client, id, params, bytes) end
  fail(client, id, "unknown_method", "This Machine has no method " .. request.method)
end

-- True while the Client has too many unsent reply bytes. Closes a Client that stays stalled.
local function stalled(client)
  if (client.socket:get_pending_writes() or 0) <= MAX_PENDING then
    client.stalled = nil
    return false
  end
  client.stalled = client.stalled or system.get_time()
  if system.get_time() - client.stalled > STALL_SECONDS then
    log("Machine server closes a Client that does not read its replies")
    client.dead = true
  end
  return true
end

-- Requests that arrived during a stall wait in the decoder, so they run before the next socket read.
local function poll_client(client)
  while not client.closing and not client.dead do
    while not client.closing and not client.dead and not stalled(client) do
      -- After `reverse.offer`, the connection carries replies from the other Machine. After a relay `hello`, the
      -- requests of a local Client pass to its link.
      if client.connecting then return reverse.poll_paired(client) end
      if client.link then return reverse.poll_link(client) end
      if client.partner then return reverse.poll_relay(client) end
      local kind, id, body, bytes = client.decoder:next()
      if not kind then
        if id then client.dead = true end
        break
      end
      if kind ~= "request" then client.dead = true; break end
      -- An error in one request must not stop the server for its other Clients.
      local ok, err = xpcall(handle, debug.traceback, client, id, body, bytes)
      if not ok then
        log("Machine server request failed: %s", tostring(err))
        fail(client, id, "internal_error", "The Machine could not do the request")
      end
    end
    if client.closing or client.dead or stalled(client) then return end
    local chunk = client.socket:read(65536)
    if not chunk then client.dead = true; return end
    if chunk == "" then return end
    if client.first_read then
      client.first_read = nil
      if chunk:byte(1) == TLS_HANDSHAKE then
        -- The handshake reads these bytes, and the next reads give the requests.
        client.socket:start_tls(server.tls, chunk)
        chunk = ""
      elseif client.lan or client.guest then
        log("Machine server refused a Client from the network without TLS")
        client.dead = true
        return
      end
    end
    client.decoder:feed(chunk)
  end
end

-- Serves a connection that this server dialed for a Work Permission. Its first request must log in as that device.
local function add_reverse_client(socket, decoder, device)
  -- Keep room for the owner, who can remove the Work Permission.
  if #server.clients >= MAX_CLIENTS - 4 then
    socket:close()
    return nil
  end
  decoder:limits(MAX_REQUEST_JSON, 0)
  local client = {socket = socket, decoder = decoder, deadline = system.get_time() + HELLO_TIMEOUT, reverse = device}
  server.clients[#server.clients + 1] = client
  return client
end

local function accept(listener, lan, at_guest_door)
  for _ = 1, 4 do
    if #server.clients >= MAX_CLIENTS then break end
    local socket = listener:accept()
    if not socket then break end
    server.clients[#server.clients + 1] = {socket = socket, decoder = machine.decoder(MAX_REQUEST_JSON, 0),
      deadline = system.get_time() + HELLO_TIMEOUT, first_read = true, lan = lan, guest = at_guest_door}
  end
end

local function poll()
  accept(server.listener, false)
  if server.lan then accept(server.lan, true) end
  guest.poll()
  local door = guest.door()
  if door then accept(door, false, true) end
  local now = system.get_time()
  for i = #server.clients, 1, -1 do
    local client = server.clients[i]
    if not client.dead then poll_client(client) end
    if client.dead or not client.authorized and now > client.deadline
        or client.closing and (client.socket:get_pending_writes() or 0) == 0 then
      client.socket:close()
      client.dead = true
      table.remove(server.clients, i)
      for _, closed in ipairs(server.on_close) do closed(client) end
    end
  end
end

local function start(listed)
  local directory = USERDIR .. PATHSEP .. "machine"
  local token = net.random_token()
  local listener, port = open_listener(token)
  server = {listener = listener, port = port, token = token, projects = listed, clients = {},
    saves = {}, save_order = {}, devices_path = directory .. PATHSEP .. "devices.json",
    machine = machine_id(directory), epoch = net.random_token():sub(1, 16),
    temporary = {}, discovery = directory .. PATHSEP .. "server.json", owner_check = system.get_time(), on_close = {},
    private = {}}
  local user = system.absolute_path(USERDIR) or USERDIR
  for _, name in ipairs({"machine", "machines", "control", "storage" .. PATHSEP .. "ws", "storage-history", "journal"}) do
    server.private[#server.private + 1] = assert(resolved_disk(user .. PATHSEP .. name), "Cannot resolve credential folder")
  end
  server.devices, server.reserved = load_devices(server.devices_path)
  server.tls = load_tls(directory)
  local file = io.open(sharing_path(), "rb")
  local ok, sharing = pcall(json.decode, file and file:read("*a") or "")
  if file then file:close() end
  if share_address then
    assert(share_on_lan(true))
  elseif ok and type(sharing) == "table" and sharing.lan == true then
    local shared, err = share_on_lan(true)
    if not shared then
      server.lan_error = err
      log("Machine server cannot share on the local network: %s", err)
    end
  end
  local service_context = {reply = reply, fail = fail, check_path = check_path, check_folder = check_folder,
    reads_outside = reads_outside,
    disk_path = disk_path,
    content_root = function(path)
      if type(path) ~= "string" then return end
      for _, root in ipairs(content_roots()) do
        if common.path_equals(root, path) then return check_path(root) end
      end
    end,
    project_root = project_root, add_project = add_project, holds_project = holds_project, log = log,
    private = server.private, on_close = function(fn) server.on_close[#server.on_close + 1] = fn end,
    machine_key = machine_key, session_key = session_key,
    dialed = function(machine_id) return reverse ~= nil and reverse.dialed(machine_id) end}
  for _, module in ipairs(SERVICES) do
    for name, method in pairs(require(module).new(service_context)) do services[name] = method end
  end
  for name, method in pairs(require("core.serve_audio").new {
    features = FEATURES, reply = reply, fail = fail, put_temp = put_temp, on_close = service_context.on_close,
  }) do
    FEATURES[#FEATURES + 1], services[name] = name, method
  end
  reverse = require("core.serve_reverse").new({server = server, reply = reply, fail = fail, log = log,
    find_device = find_device, save_devices = save_devices, add_client = add_reverse_client,
    write_file = write_file, stalled = stalled, protocol = PROTOCOL, max_clients = MAX_CLIENTS,
    remove_guest = function(device) guest.remove(device) end})
  for name, method in pairs(reverse.methods) do services[name] = method end
  guest = require("core.serve_guest").new({server = server, reply = reply, fail = fail, log = log,
    find_device = find_device, grant = reverse.grant_guest, max_name = MAX_NAME, gone_seconds = guest_seconds,
    address = guest_address, write_file = write_file,
    listen = function()
      local address = net.resolve_address("127.0.0.1")
      if not address or address:wait_until_resolved(5000) ~= "success" then return nil, "no loopback address" end
      return open_free_listener(address, net.random_token())
    end})
  for name, method in pairs(guest.methods) do services[name] = method end
  server.on_close[#server.on_close + 1] = reverse.closed
  reverse.start()
  server.sessions_by_project = service_context.sessions_by_project
  write_file(server.discovery, json.encode {version = 1, port = port, token = token,
    pid = system.get_process_id(), machine = server.machine, epoch = server.epoch})
  log("Machine server started: port=%d machine=%s epoch=%s projects=%s owner=%s", port, server.machine,
    server.epoch, listed and #listed or "Sidebar", tostring(owner))
  io.stdout:write("Anvil Machine server on 127.0.0.1:" .. port .. "\n")
  io.stdout:flush()
end

function core.init()
  common.mkdirp(USERDIR)
  if linux_terminal then net.private_directory(USERDIR .. "/logs") end
  core.session_log = require("core.session_log").start(USERDIR .. PATHSEP .. "logs")
  local first = 3
  while true do
    if ARGS[first] == "--test-root" then
      test_root = system.absolute_path(ARGS[first + 1] or ".")
    elseif ARGS[first] == "--test-lose-reply" then
      lose_reply = ARGS[first + 1]
    elseif ARGS[first] == "--test-lan-address" then
      lan_address = ARGS[first + 1]
    elseif linux_terminal and ARGS[first] == "--share-address" then
      share_address = assert(ARGS[first + 1], "Missing sharing address")
      assert(share_address:match("^%d+%.%d+%.%d+%.%d+$") and share_address ~= "0.0.0.0", "Expected a specific IPv4 address")
    elseif ARGS[first] == "--test-guest-seconds" then
      guest_seconds = tonumber(ARGS[first + 1])
    elseif ARGS[first] == "--test-guest-address" then
      guest_address = ARGS[first + 1]
    elseif ARGS[first] == "--port" or ARGS[first] == "--owner" then
      local value = tonumber(ARGS[first + 1])
      if not value then
        io.stderr:write(ARGS[first] .. " needs a number\n")
        os.exit(1)
      end
      -- `--port 0` takes any free port. `--owner <pid>` ends the server with that process.
      if ARGS[first] == "--port" then fixed_port = value else owner = value end
    else
      break
    end
    first = first + 2
  end
  -- Windows reuses process IDs, so the creation time names the owner.
  if owner then owner_created = system.get_process_creation_time(owner) end
  local listed
  for i = first, #ARGS do
    local path = system.absolute_path(ARGS[i])
    local info = path and system.get_file_info(disk_path(path))
    if not info or info.type ~= "dir" then
      io.stderr:write("Not a folder: " .. ARGS[i] .. "\n")
      os.exit(1)
    end
    listed = listed or {}
    listed[#listed + 1] = {path = path}
  end
  local directory = USERDIR .. PATHSEP .. "machine"
  net.private_directory(directory)
  if machine.claim(directory .. PATHSEP .. "server.lock") then return start(listed) end
  if not owner or share_address then
    io.stderr:write("A Machine server already runs for this user folder\n")
    os.exit(1)
  end
  -- Anvil starts a server with `--owner`. It waits while another server runs, such as an older Anvil's
  -- server during an update, and takes over when that server ends.
  log("Machine server waits: another server runs for this user folder")
  waiting = {listed = listed, lock = directory .. PATHSEP .. "server.lock"}
end

function core.run() end

local function shutdown()
  if not server then return end
  for _, client in ipairs(server.clients) do client.socket:close() end
  if reverse then reverse.stop() end
  if guest then guest.stop() end
  server.listener:close()
  if server.lan then server.lan:close() end
  -- Another server can have replaced the discovery file. Remove only this server's file.
  local file = io.open(server.discovery, "rb")
  local found = file and json.decode(file:read("*a") or "")
  if file then file:close() end
  if type(found) == "table" and found.pid == system.get_process_id() then os.remove(server.discovery) end
  log("Machine server stopped")
  if core.session_log then core.session_log:close() end
end

function core.run_step()
  while true do
    local name = system.poll_event()
    if not name then break end
    if name == "quit" then shutdown(); return false end
  end
  if owner and (not server or system.get_time() >= server.owner_check) then
    if system.process_state(owner, owner_created) == "ended" then
      log("Machine server ends: its Anvil ended")
      shutdown()
      return false
    end
    if server then server.owner_check = system.get_time() + OWNER_CHECK_SECONDS end
  end
  if waiting then
    if machine.claim(waiting.lock) then
      local listed = waiting.listed
      waiting = nil
      start(listed)
    else
      system.wait_event(OWNER_CHECK_SECONDS)
      return true
    end
  end
  poll()
  local due = run_threads()
  -- The transport polls its sockets. Poll often only while a Client is connected.
  system.wait_event(math.max(0, math.min(due, #server.clients > 0 and 0.005 or 0.05)))
  return true
end

function core.on_error(err)
  log("Machine server error: %s", tostring(err))
end

return core
