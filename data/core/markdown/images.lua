local perf = require "core.perf"
local common = require "core.common"
local json = require "core.json"
local image_animation = require "core.image_animation"

local images = {}

local DATA_IMAGE_MIME_TYPES = {
  ["image/avif"] = true,
  ["image/bmp"] = true,
  ["image/gif"] = true,
  ["image/jpeg"] = true,
  ["image/jpg"] = true,
  ["image/png"] = true,
  ["image/webp"] = true,
}
-- Embedded source expands in memory during Base64 decoding.
local DEFAULT_MAX_DATA_IMAGE_BYTES = 32 * 1024 * 1024
local BASE64_VALUES = {}
do
  local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for index = 1, #alphabet do
    BASE64_VALUES[alphabet:byte(index)] = index - 1
  end
end

local perf_frame_add = perf.frame_add

images.default_cache_dir = USERDIR .. PATHSEP .. "cache"

-- Hashing an embedded image's data URI takes milliseconds, and layout asks
-- for its identity on every rebuild. Strings are interned, so a long text is
-- a cheap key.
local LONG_HASH_TEXT = 4096
local long_text_hashes, long_text_hash_count = {}, 0

local function hash_text(text)
  local cached = long_text_hashes[text]
  if cached then return cached end
  local hash = 2166136261
  for i = 1, #text do
    hash = (hash * 16777619 + text:byte(i)) % 4294967296
  end
  hash = string.format("%08x", hash)
  if #text >= LONG_HASH_TEXT then
    if long_text_hash_count >= 16 then long_text_hashes, long_text_hash_count = {}, 0 end
    long_text_hashes[text] = hash
    long_text_hash_count = long_text_hash_count + 1
  end
  return hash
end

local function data_asset_identity(url, max_bytes, separator)
  local source = tostring(url or "")
  return table.concat({
    "data", hash_text(source), tostring(#source), source:sub(1, 32), source:sub(-32),
    tostring(max_bytes or ""),
  }, separator)
end

function images.is_remote(url)
  return type(url) == "string" and url:match("^https?://") ~= nil
end

local function data_image_payload(url)
  if type(url) ~= "string" or url:sub(1, 5):lower() ~= "data:" then
    return nil, "not an embedded image"
  end
  local comma = url:find(",", 6, true)
  if not comma then return nil, "embedded image data has no payload" end
  local header = url:sub(6, comma - 1):lower()
  local mime = header:match("^%s*([^;%s]+)")
  if not DATA_IMAGE_MIME_TYPES[mime or ""] then
    return nil, "unsupported embedded image type"
  end
  local base64 = false
  for parameter in header:gmatch(";([^;]*)") do
    if parameter:gsub("^%s+", ""):gsub("%s+$", "") == "base64" then
      base64 = true
      break
    end
  end
  if not base64 then return nil, "embedded image is not base64 encoded" end
  return comma + 1, mime
end

function images.is_data_image(url)
  return data_image_payload(url) ~= nil
end

function images.decode_data_image(url, max_bytes)
  local payload_start, mime_or_error = data_image_payload(url)
  if not payload_start then return nil, mime_or_error end
  max_bytes = math.max(0, math.floor(tonumber(max_bytes) or DEFAULT_MAX_DATA_IMAGE_BYTES))
  local encoded_length = #url - payload_start + 1
  if encoded_length == 0 or encoded_length % 4 ~= 0 then
    return nil, "embedded image has malformed base64 data"
  end
  if math.floor(encoded_length / 4) * 3 - 2 > max_bytes then
    return nil, "embedded image exceeds the decoded size limit"
  end

  local chunks, output = {}, {}
  local output_bytes, decoded_bytes = 0, 0
  for index = payload_start, #url, 4 do
    local byte1, byte2, byte3, byte4 = url:byte(index, index + 3)
    local value1, value2 = BASE64_VALUES[byte1], BASE64_VALUES[byte2]
    local value3 = byte3 ~= 61 and BASE64_VALUES[byte3] or nil
    local value4 = byte4 ~= 61 and BASE64_VALUES[byte4] or nil
    local final = index + 3 == #url
    if not value1 or not value2
      or (byte3 ~= 61 and not value3) or (byte4 ~= 61 and not value4)
      or (byte3 == 61 and byte4 ~= 61) or ((byte3 == 61 or byte4 == 61) and not final)
    then
      return nil, "embedded image has malformed base64 data"
    end

    local count = byte3 == 61 and 1 or byte4 == 61 and 2 or 3
    decoded_bytes = decoded_bytes + count
    if decoded_bytes > max_bytes then
      return nil, "embedded image exceeds the decoded size limit"
    end
    local decoded1 = value1 * 4 + math.floor(value2 / 16)
    if count == 1 then
      output[#output + 1] = string.char(decoded1)
    elseif count == 2 then
      output[#output + 1] = string.char(
        decoded1, (value2 % 16) * 16 + math.floor(value3 / 4)
      )
    else
      output[#output + 1] = string.char(
        decoded1, (value2 % 16) * 16 + math.floor(value3 / 4),
        (value3 % 4) * 64 + value4
      )
    end
    output_bytes = output_bytes + count
    if output_bytes >= 3072 then
      chunks[#chunks + 1] = table.concat(output)
      output, output_bytes = {}, 0
    end
  end
  if #output > 0 then chunks[#chunks + 1] = table.concat(output) end
  return table.concat(chunks), mime_or_error
end

function images.get_image_cache_path(url, cache_dir)
  cache_dir = cache_dir or images.default_cache_dir
  local normalized = (url or ""):match("^[^?#]+") or (url or "")
  local ext = normalized:match("%.([%w]+)$")
  ext = ext and ext:lower() or "img"
  return cache_dir .. PATHSEP .. "markdown-image-" .. hash_text(url or "") .. "." .. ext
end

function images.parse_resize(text)
  local links = require "core.markdown.links"
  return links.parse_resize(text)
end

local function dirname(path)
  if not path then return nil end
  return path:match("^(.*)[/\\][^/\\]*$")
end

local function join_path(a, b)
  if not a or a == "" then return b end
  if a:sub(-1) == PATHSEP or a:sub(-1) == "/" or a:sub(-1) == "\\" then
    return a .. b
  end
  return a .. PATHSEP .. b
end

local function percent_decode(text)
  return (text or ""):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
end

local function filesystem_path_from_url(url)
  local path = percent_decode((url or ""):match("^[^#?]+") or (url or ""))
  if path:match("^file://") then
    local body = path:gsub("^file://", "")
    if body:match("^/%a:[/\\]") then
      return body:sub(2)
    elseif body:match("^%a:[/\\]") then
      return body
    elseif body:sub(1, 1) ~= "/" and body ~= "" then
      return "\\\\" .. body:gsub("/", "\\")
    end
    return body
  end
  return path
end

local function is_absolute_path(path)
  return path:match("^%a:[/\\]") or path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
end

local function file_exists(path)
  perf_frame_add("markdown_image_file_exists_calls", 1)
  local info = path and system.get_file_info(path)
  return info and info.type == "file"
end

local function read_file(path)
  local fp = io.open(path, "rb")
  if not fp then return nil end
  local text = fp:read("*a")
  fp:close()
  return text
end

local local_files = { exists = file_exists, read = read_file }

local function try_relative_file(root, rel, files)
  if not root then return nil end
  local path = join_path(root, rel)
  return files.exists(path) and path or nil
end

-- The files of a note on a Machine. Only paths in its Project exist. The caller waits in a coroutine
-- (`file_ops.run`).
local function machine_files(project_root)
  local fs = require "core.fs"
  local file_ops = require "core.file_ops"
  return {
    exists = function(path)
      if not (project_root and common.path_belongs_to(path, project_root)) then return false end
      local info = file_ops.info(path)
      return info and info.type == "file"
    end,
    read = function(path)
      local err, bytes = fs.wait(fs.read, path)
      if not err then return bytes end
    end,
  }
end

local obsidian_vault_root_cache = {}
local OBSIDIAN_VAULT_ROOT_TTL = 10.0

local function find_obsidian_vault_root(source_dir, project_root, files)
  files = files or local_files
  local cache_key
  local now
  if files == local_files then
    cache_key = (source_dir or "") .. "\0" .. (project_root or "")
    now = system.get_time()
    local cached = obsidian_vault_root_cache[cache_key]
    if cached and (now - cached.at) < OBSIDIAN_VAULT_ROOT_TTL then
      return cached.root or nil
    end
  end
  local seen = {}
  local function scan_up(dir)
    while dir and dir ~= "" and not seen[dir] do
      seen[dir] = true
      local app_json = join_path(join_path(dir, ".obsidian"), "app.json")
      if files.exists(app_json) then return dir end
      local parent = dirname(dir)
      if parent == dir then return nil end
      dir = parent
    end
  end
  local found = scan_up(source_dir) or scan_up(project_root)
  if cache_key then
    obsidian_vault_root_cache[cache_key] = { root = found or false, at = now }
  end
  return found
end

local function obsidian_attachment_folder(root, source_dir, files)
  if not root then return nil end
  local app_json = join_path(join_path(root, ".obsidian"), "app.json")
  local settings = (files or local_files).read(app_json)
  if not settings then return nil end
  local ok, decoded = pcall(json.decode, settings)
  if not ok then
    local core = package.loaded.core
    if core and core.log_quiet then
      core.log_quiet("Markdown ignored malformed Obsidian attachment settings in %s: %s",
        app_json, tostring(decoded))
    end
    return nil
  end
  local folder = type(decoded) == "table" and decoded.attachmentFolderPath or nil
  if type(folder) ~= "string" or folder == "" then return nil end
  if folder == "/" or folder == "\\" then return root end
  if folder == "." or folder == "./" or folder == ".\\" then return source_dir or root end
  local note_relative = folder:match("^%./(.+)$") or folder:match("^%.\\(.+)$")
  if note_relative then return join_path(source_dir or root, note_relative) end
  if is_absolute_path(folder) then return folder end
  return join_path(root, folder)
end

local function resolve_in_obsidian_attachment_folder(rel, source_dir, project_root, files)
  local root = find_obsidian_vault_root(source_dir, project_root, files)
  local folder = obsidian_attachment_folder(root, source_dir, files)
  return try_relative_file(folder, rel, files)
end

-- A note on a Machine has its images on the Machine. Only remote and embedded images are local.
local function on_machine(url, opts)
  return opts.source_path and not images.is_remote(url) and not images.is_data_image(url)
    and require("core.fs").on_machine(opts.source_path)
end

function images.attachment_directory(opts)
  opts = opts or {}
  local source_dir = dirname(opts.source_path)
  local files = opts.source_path and require("core.fs").on_machine(opts.source_path)
    and machine_files(opts.project_root) or local_files
  local root = find_obsidian_vault_root(source_dir, opts.project_root, files)
  local obsidian_folder = obsidian_attachment_folder(root, source_dir, files)
  if obsidian_folder then return common.normalize_path(obsidian_folder) end
  local configured = opts.configured_folder or "attachments"
  if configured == "." then return common.normalize_path(source_dir or opts.project_root) end
  if is_absolute_path(configured) then return common.normalize_path(configured) end
  return opts.project_root and common.normalize_path(join_path(opts.project_root, configured)) or nil
end

---`files` reads a Machine's files instead of the local disk. It must run in a thread.
function images.resolve_local_path(url, opts, files)
  perf_frame_add("markdown_image_resolve_local_path_calls", 1)
  opts = opts or {}
  files = files or local_files
  if type(url) ~= "string" or url == "" or images.is_remote(url)
    or url:sub(1, 5):lower() == "data:"
  then
    perf_frame_add("markdown_image_resolve_local_path_skips", 1)
    return nil
  end
  local filesystem_url = filesystem_path_from_url(url)
  if filesystem_url == "" then
    perf_frame_add("markdown_image_resolve_local_path_misses", 1)
    return nil
  end
  if is_absolute_path(filesystem_url) then
    local resolved = files.exists(filesystem_url) and filesystem_url or nil
    perf_frame_add(
      resolved and "markdown_image_resolve_absolute_hits"
        or "markdown_image_resolve_local_path_misses",
      1
    )
    return resolved
  end

  local source_dir = dirname(opts.source_path)
  local path = try_relative_file(source_dir, filesystem_url, files)
  if path then
    perf_frame_add("markdown_image_resolve_source_hits", 1)
    return path
  end

  path = try_relative_file(opts.project_root, filesystem_url, files)
  if path then
    perf_frame_add("markdown_image_resolve_project_hits", 1)
    return path
  end

  path = resolve_in_obsidian_attachment_folder(filesystem_url, source_dir, opts.project_root, files)
  perf_frame_add(
    path and "markdown_image_resolve_attachment_hits"
      or "markdown_image_resolve_local_path_misses",
    1
  )
  return path
end

function images.load_from_path(path, opts)
  opts = opts or {}
  local loader = opts.loader or function(filename) return canvas.load_image(filename) end
  local started_at = system.get_time()
  local image, errmsg = loader(path)
  local elapsed = system.get_time() - started_at
  if elapsed >= 0.1 then
    local core = package.loaded.core
    if core and core.log_quiet then
      core.log_quiet(
        "Markdown image load %s in %.1fms: %s",
        image and "completed" or "failed", elapsed * 1000, tostring(path)
      )
    end
  end
  if not image then
    return { status = "error", path = path, errmsg = errmsg or "image could not be loaded" }
  end
  return {
    status = "ready", path = path, image = image,
    animation_type = image_animation.detect_file_type(path),
  }
end

function images.load_from_data_image(url, opts)
  opts = opts or {}
  local data, mime_or_error = images.decode_data_image(url, opts.max_data_image_bytes)
  if not data then return { status = "error", errmsg = mime_or_error } end
  local loader = opts.data_loader or canvas.load_image_data
  if not loader then
    return { status = "error", errmsg = "in-memory image loading is unavailable" }
  end
  local started_at = system.get_time()
  local image, errmsg = loader(data)
  local elapsed = system.get_time() - started_at
  if elapsed >= 0.1 then
    local loaded_core = package.loaded.core
    if loaded_core and loaded_core.log_quiet then
      loaded_core.log_quiet(
        "Embedded Markdown image load %s in %.1fms: bytes=%d type=%s",
        image and "completed" or "failed", elapsed * 1000, #data, mime_or_error
      )
    end
  end
  if not image then
    return { status = "error", errmsg = errmsg or "image data could not be loaded" }
  end
  return {
    status = "ready", image = image, mime = mime_or_error,
    animation_type = image_animation.detect_type(data),
  }
end

---Open a streaming animation for a ready asset whose `animation_type` is set.
---@return userdata? animation
---@return string? errmsg
function images.open_animation(entry)
  if entry.machine_bytes then return canvas.open_animation_data(entry.machine_bytes, entry.animation_type) end
  if entry.path then return canvas.open_animation(entry.path, entry.animation_type) end
  local data, errmsg = images.decode_data_image(entry.url)
  if not data then return nil, errmsg end
  return canvas.open_animation_data(data, entry.animation_type)
end

local assets = {}
local asset_request_keys = {}
local asset_clock = 0
local MAX_ASSETS = 256

local function touch(entry)
  asset_clock = asset_clock + 1
  entry.last_used = asset_clock
end

local function prune_assets()
  local count = 0
  for _ in pairs(assets) do count = count + 1 end
  while count > MAX_ASSETS do
    local oldest_key, oldest
    for key, entry in pairs(assets) do
      if entry.status ~= "loading" and not next(entry.subscribers or {})
        and (not oldest or (entry.last_used or 0) < (oldest.last_used or 0))
      then
        oldest_key, oldest = key, entry
      end
    end
    if not oldest_key then return end
    assets[oldest_key] = nil
    count = count - 1
  end
end

local function normalize_context_path(path)
  return path and common.path_compare_key(common.normalize_path(path)) or ""
end

local function asset_request_key(url, opts)
  local source = tostring(url or "")
  if images.is_data_image(url) then
    source = data_asset_identity(source, opts.max_data_image_bytes, ":")
  end
  return table.concat({
    source,
    normalize_context_path(opts.source_path),
    normalize_context_path(opts.project_root),
    normalize_context_path(opts.cache_dir or images.default_cache_dir),
    opts.download_remote and "on" or "off",
    tostring(opts.retry_generation or ""),
  }, "\0")
end

function images.asset_key(url, opts)
  perf_frame_add("markdown_image_asset_key_calls", 1)
  opts = opts or {}
  if images.is_data_image(url) then
    return data_asset_identity(url, opts.max_data_image_bytes, "\0")
  end
  if on_machine(url, opts) then
    return table.concat({
      "machine", tostring(url or ""),
      normalize_context_path(opts.source_path),
      normalize_context_path(opts.project_root),
    }, "\0")
  end
  local local_path = images.resolve_local_path(url, opts)
  if local_path then return "local\0" .. normalize_context_path(local_path) end
  if images.is_remote(url) then
    return table.concat({
      "remote", tostring(url or ""),
      normalize_context_path(opts.cache_dir or images.default_cache_dir),
      opts.download_remote and "on" or "off",
    }, "\0")
  end
  return table.concat({
    "missing", tostring(url or ""),
    normalize_context_path(opts.source_path),
    normalize_context_path(opts.project_root),
  }, "\0")
end

local function notify(entry)
  for owner, callback in pairs(entry.subscribers or {}) do
    local ok, err = pcall(callback, entry)
    if not ok then
      local core = require "core"
      core.log_quiet("Markdown image asset subscriber failed: %s", tostring(err))
      entry.subscribers[owner] = nil
    end
  end
end

local function apply_loaded(entry, loaded)
  entry.image = nil
  entry.errmsg = nil
  entry.animation_type = nil
  for key, value in pairs(loaded) do entry[key] = value end
  local info = entry.path and system.get_file_info(entry.path)
  entry.modified = info and info.modified
  entry.size = info and info.size
end

-- A Machine image has no local file to check. The Project's file watcher reports the Machine's changes,
-- and a reconnect can hide changes. Then a failed image, or an image whose file changed, loads again.
local machine_roots = {}
local refresh_asset

local function retry_machine_images(changed)
  for _, entry in pairs(assets) do
    local again = entry.machine and entry.status ~= "loading" and entry.machine_opts
      and (entry.status == "error" or not changed)
    if not again and changed and entry.machine and entry.path and entry.status ~= "loading" then
      for path in pairs(changed) do
        if common.path_equals(path, entry.path) then again = true break end
      end
    end
    if again then refresh_asset(entry, entry.url, entry.machine_opts) end
  end
end

local function watch_machine_root(root)
  if not root or machine_roots[root] then return end
  machine_roots[root] = true
  require("core.project_files").subscribe(root, "markdown-images", function(paths) retry_machine_images(paths) end)
end

do
  local fs = require "core.fs"
  fs.on_reconnect(function() retry_machine_images(nil) end)
end

-- Each check on a Machine waits for a reply, so the asset loads in a thread. Its subscribers
-- hear when it is ready.
local function load_from_machine(entry, url, opts)
  entry.status, entry.machine, entry.machine_opts = "loading", true, opts
  watch_machine_root(opts.project_root)
  require("core").add_thread(function()
    local files = machine_files(opts.project_root)
    local path = images.resolve_local_path(url, opts, files)
    local bytes = path and files.read(path)
    local image, errmsg
    if bytes then image, errmsg = canvas.load_image_data(bytes) end
    entry.path = path
    if image then
      entry.status, entry.image = "ready", image
      entry.animation_type = image_animation.detect_type(bytes)
      entry.machine_bytes = entry.animation_type and bytes or nil
    else
      entry.status = "error"
      entry.errmsg = errmsg or (path and "image could not be loaded" or "image not found on the Machine")
    end
    require("core").log_quiet("Markdown image on a Machine: %s %s", tostring(url), entry.status)
    notify(entry)
  end)
  return entry
end

refresh_asset = function(entry, url, opts)
  perf_frame_add("markdown_image_asset_refreshes", 1)
  entry.alt = opts.alt
  entry.url = url
  entry.retry_generation = opts.retry_generation
  entry.status = "idle"
  entry.image = nil
  entry.errmsg = nil
  entry.machine_bytes = nil

  if on_machine(url, opts) then return load_from_machine(entry, url, opts) end

  if images.is_data_image(url) then
    entry.path = nil
    apply_loaded(entry, images.load_from_data_image(url, opts))
    notify(entry)
    return entry
  end

  local local_path = images.resolve_local_path(url, opts)
  if local_path then
    entry.path = local_path
    apply_loaded(entry, images.load_from_path(local_path, opts))
    notify(entry)
    return entry
  end

  if images.is_remote(url) then
    local cache_path = images.get_image_cache_path(url, opts.cache_dir)
    entry.path = cache_path
    if system.get_file_info(cache_path) then
      apply_loaded(entry, images.load_from_path(cache_path, opts))
      notify(entry)
      return entry
    end
    if not opts.download_remote then
      entry.status = "remote-disabled"
      entry.errmsg = "remote image downloads are disabled"
      notify(entry)
      return entry
    end

    local downloader = opts.downloader
    if not downloader then
      local http = require "core.http"
      downloader = http.download
    end
    entry.status = "loading"
    downloader(url, {
      directory = opts.cache_dir or images.default_cache_dir,
      filename = common.basename(cache_path),
      on_done = function(ok, err, filename)
        if ok and filename then
          entry.path = filename
          apply_loaded(entry, images.load_from_path(filename, opts))
        else
          entry.status = "error"
          entry.errmsg = err or "image download failed"
        end
        notify(entry)
      end,
    })
    return entry
  end

  entry.status = "error"
  entry.errmsg = "unsupported image source"
  notify(entry)
  return entry
end

function images.get_asset(url, opts)
  perf_frame_add("markdown_image_get_asset_calls", 1)
  opts = opts or {}
  local request_key = asset_request_key(url, opts)
  local key = asset_request_keys[request_key]
  -- Missing local references must be re-resolved: an explicit render
  -- invalidation is also how newly-created attachment files are adopted.
  if key and key:sub(1, 8) == "missing\0" then key = nil end
  if key then
    perf_frame_add("markdown_image_asset_request_key_cache_hits", 1)
  else
    key = images.asset_key(url, opts)
    asset_request_keys[request_key] = key
  end
  local entry = assets[key]
  if not entry then
    perf_frame_add("markdown_image_asset_cache_misses", 1)
    entry = {
      key = key,
      status = "idle",
      subscribers = setmetatable({}, { __mode = "k" }),
    }
    assets[key] = entry
    touch(entry)
    prune_assets()
    return refresh_asset(entry, url, opts)
  end

  perf_frame_add("markdown_image_asset_cache_hits", 1)
  touch(entry)
  local retry = entry.retry_generation ~= opts.retry_generation
  if retry and entry.status ~= "loading" then
    perf_frame_add("markdown_image_asset_retry_checks", 1)
    -- A Machine's image has no local file to check. A failed load tries again.
    local info = entry.path and not entry.machine and system.get_file_info(entry.path)
    local changed = info and (info.modified ~= entry.modified or info.size ~= entry.size)
    if entry.status == "error" or entry.status == "remote-disabled" or changed then
      refresh_asset(entry, url, opts)
    else
      entry.retry_generation = opts.retry_generation
    end
  end
  return entry
end

function images.subscribe(entry, owner, callback)
  assert(entry and entry.subscribers, "Markdown image asset entry is required")
  assert(owner ~= nil, "Markdown image asset subscriber owner is required")
  assert(type(callback) == "function", "Markdown image asset subscriber must be a function")
  entry.subscribers[owner] = callback
end

function images.unsubscribe(entry, owner)
  if not (entry and entry.subscribers and entry.subscribers[owner]) then return false end
  entry.subscribers[owner] = nil
  return true
end

function images.clear_assets()
  for root in pairs(machine_roots) do require("core.project_files").unsubscribe(root, "markdown-images") end
  machine_roots = {}
  assets = {}
  asset_request_keys = {}
  obsidian_vault_root_cache = {}
  asset_clock = 0
end

function images.scale_size(width, height, max_width, resize, allow_upscale)
  if not width or not height then return nil, nil end
  local target_width = width
  local target_height = height

  if resize then
    if resize.width and resize.height then
      local scale = math.min(resize.width / width, resize.height / height)
      if not allow_upscale then scale = math.min(scale, 1) end
      target_width = math.max(math.floor(width * scale), 1)
      target_height = math.max(math.floor(height * scale), 1)
    elseif resize.width then
      target_width = resize.width
      target_height = math.max(math.floor(height * (target_width / width)), 1)
    end
  end

  if max_width and target_width > max_width then
    local scale = max_width / target_width
    target_width = max_width
    target_height = math.max(math.floor(target_height * scale), 1)
  end

  if not allow_upscale then
    if target_width > width then
      local scale = width / target_width
      target_width = width
      target_height = math.max(math.floor(target_height * scale), 1)
    end
    if target_height > height then
      local scale = height / target_height
      target_height = height
      target_width = math.max(math.floor(target_width * scale), 1)
    end
  end

  return math.max(math.floor(target_width), 1), math.max(math.floor(target_height), 1)
end

return images
