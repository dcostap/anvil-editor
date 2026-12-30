-- Copies a file of the Machine to this PC's Downloads folder, then shows it in File Explorer or opens it.
local core = require "core"
local common = require "core.common"
local fs = require "core.fs"
local style = require "core.style"

local M = {}

-- Small parts leave room on the connection for Terminals. Each part is one request and one write.
local PART = 1024 * 1024

function M.folder()
  return HOME .. PATHSEP .. "Downloads"
end

-- Names a new file in `folder`. Windows refuses some characters that a Linux name can have.
local function free_path(folder, name)
  name = name:gsub('[<>:"|?*%c]', "_")
  local stem, extension = name:match("^(.+)(%.[^.]+)$")
  stem, extension = stem or name, extension or ""
  local path, number = folder .. PATHSEP .. name, 0
  while system.get_file_info(path) or system.get_file_info(path .. ".part") do
    number = number + 1
    path = ("%s%s%s (%d)%s"):format(folder, PATHSEP, stem, number, extension)
  end
  return path
end

-- Writes in a worker, because a virus scan can hold the file.
local function write_part(payload)
  return fs.wait(function(done)
    local job, err = require("core.worker_pool").named("file-operations", { worker_count = 1 }):submit {
      kind = "download_part", payload = payload,
      on_result = function(message) done(message.payload.error) end,
      on_error = function(message) done(tostring(message.error)) end,
      on_cancelled = function() done("The write was cancelled") end,
    }
    if not job then done(tostring(err)) end
  end)
end

local function stat(path)
  local err, infos = fs.wait(fs.stat, { path })
  if err then return nil, err.message or err.code end
  if not infos[1] or infos[1].type ~= "file" then return nil, "The file does not exist on the Machine" end
  return infos[1]
end

-- Returns nil, or the reason of the failure.
local function copy(path, info, target)
  local offset, shown = 0, system.get_time()
  repeat
    local err, bytes = fs.wait(fs.read_part, path, offset, PART)
    if err then return err.message or err.code end
    offset = offset + #bytes
    local last = offset >= info.size
    -- A build can replace the file between two parts.
    if last or bytes == "" then
      local now, stat_err = stat(path)
      if not now then return stat_err end
      if offset ~= info.size or now.size ~= info.size or now.modified ~= info.modified then
        return "The file changed during the download"
      end
    end
    local write_err = write_part { path = target .. ".part", bytes = bytes, final_path = last and target or nil }
    if write_err then return write_err end
    if not last and system.get_time() - shown >= 1 then
      shown = system.get_time()
      core.status_bar:show_message("i", style.text,
        ("Downloading %s: %d%%"):format(common.basename(target), math.floor(offset / info.size * 100)))
    end
  until last
end

---Downloads a file of the Machine. `open` opens it with its default app. Otherwise File Explorer shows it.
---@param path string
---@param open? boolean
function M.start(path, open)
  -- File URIs use forward slashes.
  path = common.normalize_path(path)
  core.add_thread(function()
    local name, folder = common.basename(path), M.folder()
    local function fail(reason) core.error("Could not download %s: %s", name, tostring(reason)) end
    -- The Machine guard refuses this PC's folder when the Machine's Project has the same path.
    if fs.on_machine(folder) then return fail("this PC's Downloads folder has the same path as the Machine's Project") end
    local info, err = stat(path)
    if not info then return fail(err) end
    if not system.get_file_info(folder) then
      local made, mkdir_err = common.mkdirp(folder)
      if not made then return fail(mkdir_err) end
    end
    local target = free_path(folder, name)
    -- The partial file reserves the name for this download.
    local file, open_err = io.open(target .. ".part", "wb")
    if not file then return fail(open_err) end
    file:close()
    core.log("Downloading %s", name)
    local failed = copy(path, info, target)
    if failed then
      os.remove(target .. ".part")
      return fail(failed)
    end
    core.log("Downloaded %s", common.home_encode(target))
    local shown
    if open then shown = common.open_in_system(target) else shown = common.show_in_folder(target) end
    if not shown then core.error("Could not %s %s", open and "open" or "show", target) end
  end)
end

return M
