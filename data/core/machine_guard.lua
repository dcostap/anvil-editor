-- In a Project process on another Machine, the Project's paths name the Machine's files. The guard
-- makes the raw file functions refuse those paths, so code cannot use the Client's disk by mistake.
-- It also refuses relative paths, because they resolve against this process's folder.
-- All other absolute paths are local state: the Machine serves only paths inside its Projects.
-- A root can hold this PC's own folders, such as a Project at `C:\` or at the home folder. The guard
-- does not refuse paths in those folders, so the Client keeps its state there. They are still Machine
-- files for `owns`. This guard stops mistakes. It is not a security boundary.
local common = require "core.common"
local machine_guard = {}

local windows = PLATFORM == "Windows"
local sep = windows and "\\" or "/"
local part_pattern = windows and "[^\\]+" or "[^/]+"

-- The Project's roots in normalized form while the guard is on, or nil.
local roots = nil
-- This PC's own folders below a root, in normalized form.
local own_folders = {}
-- All of this PC's own folders, in normalized form.
local all_own_folders = {}
local restore = {}

-- Returns the path in one spelling for comparison, or nil for a relative path.
local function normalize(path)
  local prefix, rest, pattern, separator = nil, nil, part_pattern, sep
  if common.posix_machine_path(path) then
    prefix, rest, pattern, separator = "/", path:sub(2), "[^/\\]+", "/"
  elseif windows then
    path = path:gsub("^\\\\%?\\", ""):gsub("/", "\\"):lower()
    prefix, rest = path:match("^(%a:\\)(.*)$")
    if not prefix then prefix, rest = path:match("^(\\\\)(.*)$") end
  else
    prefix, rest = path:match("^(/)(.*)$")
  end
  if not prefix then return nil end
  local parts = {}
  for part in rest:gmatch(pattern) do
    if part == ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return prefix .. table.concat(parts, separator)
end

local function in_project(normalized)
  for _, root in ipairs(roots) do
    local prefix = common.folder_prefix(root)
    if normalized == root or normalized:sub(1, #prefix) == prefix then return true end
  end
  return false
end

local function in_folders(normalized, folders)
  for _, folder in ipairs(folders) do
    local prefix = common.folder_prefix(folder)
    if normalized == folder or normalized:sub(1, #prefix) == prefix then return true end
  end
  return false
end

local function in_own_folder(normalized) return in_folders(normalized, own_folders) end

-- Arguments and worker values can be Windows switches such as /d. Only reject Project paths there.
local function guarded(normalized)
  return in_project(normalized) and not in_own_folder(normalized)
end

local function refuse(name, kind, path)
  error(string.format("%s refused %s in a Project on a Machine: %s", name, kind, path), 0)
end

local function check_path(name, path)
  if type(path) ~= "string" then return end
  local normalized = normalize(path)
  if not normalized then
    refuse(name, "a relative path", path)
  elseif common.posix_machine_path(normalized) or guarded(normalized) then
    refuse(name, "a Project path", path)
  end
end

-- A command line or an argument can hold any text. Only absolute Project paths in it are refused.
local function check_text(name, text)
  if type(text) ~= "string" then return end
  local normalized = normalize(text)
  if normalized and guarded(normalized) then refuse(name, "a Project path", text) end
  local posix = common.posix_machine
  local separator = posix and "/" or sep
  local spelled = posix and text:gsub("\\", "/") or windows and text:gsub("/", "\\"):lower() or text
  for _, root in ipairs(roots) do
    local first, last = spelled:find(root, 1, true)
    while first do
      -- `C:\project-old` holds the text of the root `C:\project`, but it is not inside it.
      local after = spelled:sub(last + 1, last + 1)
      local own = in_own_folder(normalize(spelled:sub(first):match("^[^\"'\n]*")) or "")
      if not own and (after == "" or after == separator or after:match("[%s\"']") or root:sub(-1) == separator) then
        refuse(name, "a Project path", text)
      end
      first, last = spelled:find(root, last + 1, true)
    end
  end
end

-- File text in a job, such as the `bytes` of a Buffer read, is not a path, also when it names one. A
-- `command_text` is a command line that a worker finds in output. The worker does not run it.
local TEXT_FIELDS = { bytes = true, text = true, command_text = true }

local function check_values(name, value, depth)
  if type(value) == "string" then
    if #value < 4096 and not value:find("\n", 1, true) then
      local normalized = normalize(value)
      if normalized and guarded(normalized) then refuse(name, "a Project path", value) end
    end
  elseif type(value) == "table" and depth < 8 then
    for key, item in pairs(value) do
      if not TEXT_FIELDS[key] then check_values(name, item, depth + 1) end
    end
  end
end

local function path_args(count, optional)
  return function(name, ...)
    for i = 1, count do
      local path = select(i, ...)
      if not (optional and path == nil) then check_path(name, path) end
    end
  end
end

local first_path = path_args(1)
local first_path_if_any = path_args(1, true)
local two_paths = path_args(2)

local function process_args(name, command, options)
  if type(command) == "table" then
    for _, arg in ipairs(command) do check_text(name, arg) end
  else
    check_text(name, command)
  end
  if type(options) == "table" and options.cwd ~= nil then check_path(name, options.cwd) end
end

local function system_target(name, target)
  -- A URL, such as https://, is not a file.
  if type(target) == "string" and target:match("^%a[%w+.-]+:") then return end
  check_path(name, target)
end

local function method_path(name, _, path) check_path(name, path) end

local function options_cwd(name, options)
  if type(options) == "table" and options.cwd ~= nil then check_path(name, options.cwd) end
end

local function wrap(owner, owner_name, name, check)
  local original = type(owner) == "table" and rawget(owner, name)
  if type(original) ~= "function" then return end
  local full_name = owner_name .. "." .. name
  owner[name] = function(...)
    check(full_name, ...)
    return original(...)
  end
  restore[#restore + 1] = function() owner[name] = original end
end

-- `project_roots` lists the Project's paths, in the Machine's spelling.
function machine_guard.set_roots(project_roots)
  roots = {}
  for _, root in ipairs(project_roots) do roots[#roots + 1] = assert(normalize(root), "A Project root must be absolute") end
  own_folders, all_own_folders = {}, {}
  for _, folder in ipairs({ USERDIR, DATADIR, EXEDIR, os.getenv("TEMP") or os.getenv("TMPDIR") }) do
    local normalized = type(folder) == "string" and normalize(folder)
    if normalized then all_own_folders[#all_own_folders + 1] = normalized end
    if normalized and in_project(normalized) then
      local is_root = false
      for _, root in ipairs(roots) do is_root = is_root or root == normalized end
      if not is_root then own_folders[#own_folders + 1] = normalized end
    end
  end

end

function machine_guard.enable(project_roots)
  machine_guard.disable()
  machine_guard.set_roots(project_roots)
  wrap(io, "io", "open", first_path)
  wrap(io, "io", "lines", first_path_if_any)
  wrap(io, "io", "input", first_path_if_any)
  wrap(io, "io", "output", first_path_if_any)
  wrap(io, "io", "popen", check_text)
  wrap(os, "os", "remove", first_path)
  wrap(os, "os", "rename", two_paths)
  wrap(os, "os", "execute", check_text)
  wrap(_G, "_G", "dofile", first_path_if_any)
  wrap(_G, "_G", "loadfile", first_path_if_any)
  for _, name in ipairs({ "get_file_info", "list_dir", "list_dir_info", "absolute_path", "mkdir", "rmdir",
      "chdir", "get_fs_type", "load_file", "show_in_folder", "load_native_plugin" }) do
    wrap(system, "system", name, first_path)
  end
  wrap(system, "system", "replace_file", two_paths)
  wrap(require "machine", "machine", "final_path", first_path)
  wrap(system, "system", "atomic_replace_file", two_paths)
  wrap(system, "system", "trash_files", function(name, paths)
    for _, path in ipairs(paths) do check_path(name, path) end
  end)
  wrap(system, "system", "exec", check_text)
  wrap(system, "system", "open_in_system", system_target)
  wrap(process, "process", "start", process_args)
  wrap(encoding, "encoding", "detect", first_path)
  wrap(canvas, "canvas", "load_image", first_path)
  wrap(canvas, "canvas", "load_svg_image", first_path)
  wrap(canvas, "canvas", "open_animation", first_path)
  wrap(debug.getregistry().Canvas, "canvas", "save_image", method_path)
  wrap(renderer and renderer.font, "renderer.font", "load", first_path)
  wrap(rawget(_G, "terminal_native"), "terminal_native", "new", options_cwd)
end

function machine_guard.disable()
  for i = #restore, 1, -1 do restore[i]() end
  restore = {}
  roots, own_folders, all_own_folders = nil, {}, {}
end

-- True when the guard is on and the path names a file of this PC's own folders, such as the User Module.
-- A Project path is the Machine's, unless it is in an own folder below a root.
function machine_guard.local_state(path)
  if not roots or type(path) ~= "string" then return false end
  local normalized = normalize(path)
  return normalized ~= nil and not guarded(normalized) and in_folders(normalized, all_own_folders)
end

-- True when the guard is on and the path names a file of the Machine.
function machine_guard.owns(path)
  if not roots or type(path) ~= "string" then return false end
  local normalized = normalize(path)
  return normalized ~= nil and in_project(normalized)
end

-- Storage workers access only userdir. They encode module/key as filename components and
-- serialize value as data; paths in those fields do not cause file access.
function machine_guard.check_job(kind, payload)
  if not roots then return end
  local name = "worker job " .. tostring(kind)
  if kind == "storage_save" or kind == "storage_load" then
    check_path(name, payload.userdir)
  else
    check_values(name, payload, 0)
  end
end

return machine_guard
