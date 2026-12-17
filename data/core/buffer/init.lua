local Object = require "core.object"
local Highlighter = require ".highlighter"
local translate = require ".translate"
local text_edits = require ".text_edits"
local core = require "core"
local syntax = require "core.syntax"
local config = require "core.config"
local common = require "core.common"
local fs = require "core.fs"
local storage = require "core.storage"
local machine = require "machine"
local net = require "net"
local language_mode = require "core.language_mode"
local linewrapping = require "core.linewrapping"

-- Presize whole-Buffer arrays. PUC Lua grows them when table.new is unavailable.
local has_table_new, table_new = pcall(require, "table.new")
if not has_table_new then table_new = function() return {} end end

-- Match IntelliJ-style safe writes. Preserve file identity when replacement
-- would break links or metadata, and use atomic replacement otherwise.
-- Set config.safe_write = false to use the old direct truncate/write path.
if config.safe_write == nil then config.safe_write = true end
local tokenizer = require "core.tokenizer"

---@class core.buffer : core.object
---@field read_only? boolean Read-only source, independent of Project Path protection; use is_read_only() for edit checks
---@field read_only_reason? string Message shown when the user tries to edit this Buffer
local Buffer = Object:extend()

local function cancel_pending_save(buffer)
  local request = buffer.pending_save
  if not request then return end
  buffer.pending_save = nil
  request.status = "cancelled"
  request.pool:cancel(request.job)
  os.remove(request.path)
end

local function file_open_stage_begin(name)
  local perf = package.loaded["core.perf"]
  return perf and perf.file_open_stage_begin and perf.file_open_stage_begin(name)
end

local function file_open_stage_end(token)
  if not token then return end
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_stage_end then perf.file_open_stage_end(token) end
end

function Buffer:__tostring() return "Buffer" end

local function split_lines(text)
  local res = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    table.insert(res, line)
  end
  return res
end

local reset_registered_selection_states
local sanitize_registered_selection_states
local snapshot_registered_selection_states
local restore_registered_selection_states


function Buffer:new(filename, abs_filename, new_file)
  self.new_file = new_file
  self.encoding = nil
  self.bom = nil
  self.binary = false
  self.cache = {}
  local reset_stage = file_open_stage_begin("buffer_initial_reset")
  self:reset()
  file_open_stage_end(reset_stage)
  if filename then
    local filename_stage = file_open_stage_begin("buffer_set_filename")
    self:set_filename(filename, abs_filename)
    file_open_stage_end(filename_stage)
    if not new_file then
      local load_stage = file_open_stage_begin("buffer_load")
      self:load(abs_filename)
      file_open_stage_end(load_stage)
    end
  end
  if new_file then
    self.crlf = config.line_endings == "crlf"
  end
end


function Buffer:reset()
  self.lines = { "\n" }
  self.selections = { 1, 1, 1, 1 }
  self.search_selections = {}
  self.last_selection = 1
  self.undo_stack = { idx = 1 }
  self.redo_stack = { idx = 1 }
  self.clean_change_id = 1
  self.text_revision = (self.text_revision or 0) + 1
  self.highlighter = Highlighter(self)
  self.overwrite = false
  self:reset_syntax()
  reset_registered_selection_states(self)
end


function Buffer:clear_undo_redo()
  self.clean_change_id = 1
  self.undo_stack = { idx = 1 }
  self.redo_stack = { idx = 1 }
end

---Makes the undo entries after position `idx` of the undo stack undo and
---redo as one step with the entry at `idx`.
---@param idx integer A value of `undo_stack.idx` from before the edits
function Buffer:join_undo_since(idx)
  for i = idx + 1, self.undo_stack.idx - 1 do
    if self.undo_stack[i] then self.undo_stack[i].joins_previous = true end
  end
end


---Always returns a valid utf8 line even if the file contains binary data.
---@param idx integer
---@return string
function Buffer:get_utf8_line(idx)
  if self.binary and self.clean_lines[idx] then
    return self.clean_lines[idx]
  end
  return self.lines[idx]
end


local function metadata_snapshot(buffer)
  return {
    filename = buffer.filename,
    abs_filename = buffer.abs_filename,
    syntax = buffer.syntax,
  }
end

function Buffer:set_syntax(syn, reason, opts)
  opts = opts or {}
  if self.syntax == syn then return false end
  local old = metadata_snapshot(self)
  self.syntax = syn
  self.highlighter:soft_reset()
  -- Content detection can change syntax after input has stopped.
  core.redraw = true
  if opts.notify ~= false then
    self:notify_metadata_listeners({
      kind = "metadata",
      reason = reason or "set-syntax",
      filename_changed = false,
      syntax_changed = true,
      old = old,
      new = metadata_snapshot(self),
    })
  end
  return true
end

function Buffer:reset_syntax(opts)
  opts = opts or {}
  local header = self:get_text(1, 1, self:position_offset(1, 1, 128))
  local path = self.syntax_path or self.abs_filename
  if not path and self.filename then
    path = core.root_project().path .. PATHSEP .. self.filename
  end
  if path then path = common.normalize_path(path) end
  local override = language_mode.override_for_buffer(self, path)
  local syn
  if override then
    syn = language_mode.resolve(override)
    if not syn then
      core.log_quiet("Language Mode: waiting for unavailable mode %s on %s", override, self:get_name())
    end
  end
  syn = syn or syntax.find(path, header)
  if not syn and self.language_mode_inferred then
    syn = language_mode.resolve(self.language_mode_inferred)
    if not syn then
      core.log_quiet(
        "Language Mode: waiting for unavailable inference %s on %s",
        self.language_mode_inferred, self:get_name()
      )
    end
  end
  syn = syn or syntax.plain_text_syntax
  return self:set_syntax(syn, opts.reason or "reset-syntax", opts)
end


function Buffer:set_language_mode(mode, opts)
  return language_mode.set_buffer_mode(self, mode, opts)
end


local move_machine_record

function Buffer:set_filename(filename, abs_filename)
  local stage = file_open_stage_begin("buffer_set_filename_metadata")
  local old = metadata_snapshot(self)
  local old_path = language_mode.buffer_path(self)
  if core.buffer_registry and core.buffer_registry:identity(self)
      and not core.buffer_registry:can_use_identity(self, abs_filename) then
    error("another Buffer already has this file identity")
  end
  self.filename = filename
  self.abs_filename = abs_filename
  -- A recovery record names its file, so it moves with the name.
  if old.abs_filename and old.abs_filename ~= abs_filename then move_machine_record(self, old.abs_filename) end
  language_mode.on_buffer_path_changed(self, old_path, language_mode.buffer_path(self))
  local syntax_changed = self:reset_syntax({ notify = false })
  local filename_changed = old.filename ~= self.filename or old.abs_filename ~= self.abs_filename
  if filename_changed and core.buffer_registry and core.buffer_registry:identity(self) then
    core.buffer_registry:update_identity(self)
  end
  if filename_changed or syntax_changed then
    self:notify_metadata_listeners({
      kind = "metadata",
      reason = "set-filename",
      filename_changed = filename_changed,
      syntax_changed = syntax_changed,
      old = old,
      new = metadata_snapshot(self),
    })
  end
  file_open_stage_end(stage)
end


function Buffer:needs_encoding_conversion()
  local charset = self.encoding
  if charset and charset ~= "UTF-8" and charset ~= "ASCII" then
    return true
  end
  return false
end

local copy_file, prompt_stale_backup

local function publish_snapshot(self, lines, clean_lines, highlights, crlf, binary, opts)
  opts = opts or {}
  if #lines == 0 then lines[1] = "\n" end
  local old_line_count = #self.lines
  -- Source lines have normalized endings. Compare them without allocating and
  -- hashing another complete copy of each Buffer.
  local content_changed = old_line_count ~= #lines
  if not content_changed then
    for i = 1, #lines do
      if self.lines[i] ~= lines[i] then content_changed = true; break end
    end
  end
  local selection_snapshots = snapshot_registered_selection_states(self)
  local old_metadata = metadata_snapshot(self)
  local transaction = {
    applied = true,
    changed = true,
    type = "load",
    full_snapshot = true,
    content_changed = content_changed,
    edits = {}, -- A snapshot requires a full parser refresh.
    changed_ranges = {
      {
        old_line1 = 1, old_line2 = old_line_count,
        new_line1 = 1, new_line2 = #lines,
        old_line_count = old_line_count, new_line_count = #lines,
        line_delta = #lines - old_line_count,
      },
    },
  }
  cancel_pending_save(self)
  self:notify_text_change_listeners("before", { kind = "load", transaction = transaction })
  self.lines, self.clean_lines = lines, clean_lines
  self.crlf = opts.crlf
  if self.crlf == nil then self.crlf = crlf end
  self.binary = binary
  self.text_revision = (self.text_revision or 0) + 1
  self.search_selections = {}
  self.overwrite = false
  self:clear_undo_redo()
  for _, cache in pairs(self.cache) do
    for key in pairs(cache) do cache[key] = nil end
  end
  self.highlighter:reset()
  self.highlighter.lines = highlights
  self:sanitize_selection()
  restore_registered_selection_states(self, selection_snapshots)
  local syntax_stage = file_open_stage_begin("buffer_syntax_detection")
  local syntax_changed = self:reset_syntax({ notify = false })
  file_open_stage_end(syntax_stage)
  if syntax_changed then
    self:notify_metadata_listeners({
      kind = "metadata", reason = "replace-snapshot",
      filename_changed = false, syntax_changed = true,
      old = old_metadata, new = metadata_snapshot(self),
    })
  end
  local transaction_stage = file_open_stage_begin("buffer_load_transaction")
  self:on_text_transaction(transaction)
  self:notify_text_change_listeners("after", { kind = "load", transaction = transaction })
  file_open_stage_end(transaction_stage)
  core.redraw = true
  core.log_quiet("Buffer snapshot replaced: revision=%d lines=%d changed=%s path=%s",
    self.text_revision, #lines, tostring(transaction.content_changed), self:get_name())
  return transaction
end


---Replace UTF-8 source without an undo step. Publish one complete transaction.
---Source loaders must use this method, not assign lines directly.
---Keep selection positions and clamp them to the replacement text.
---@param text string
---@param opts? { crlf?: boolean }
---@return table transaction
function Buffer:replace_snapshot(text, opts)
  local stage = file_open_stage_begin("buffer_split_lines")
  local lines, clean, highlights, crlf, binary = encoding.split_lines(text)
  file_open_stage_end(stage)
  return publish_snapshot(self, lines, clean, highlights, crlf, binary, opts)
end


-- Read a file as UTF-8 text in this Buffer's encoding.
local function read_text(self, filename)
  local file_info = system.get_file_info(filename)
  self.loaded_file_size = file_info and file_info.size or nil
  if not self.encoding then
    local errmsg
    local encoding_stage = file_open_stage_begin("buffer_encoding_detection")
    self.encoding, self.bom, errmsg = encoding.detect(filename);
    file_open_stage_end(encoding_stage)
    if not self.encoding then
      core.error("%s", errmsg)
      self.encoding = "UTF-8"
    end
  elseif self.bom then
    self.bom = encoding.get_charset_bom(self.encoding)
  end
  local convert = self:needs_encoding_conversion()
  local open_stage = file_open_stage_begin("buffer_file_open")
  local fp = assert( io.open(filename, "rb") )
  file_open_stage_end(open_stage)
  local read_stage = file_open_stage_begin("buffer_file_read")
  local text = fp:read("*a")
  fp:close()
  assert(text, "could not read file text")
  if convert then
    text = assert(encoding.convert("UTF-8", self.encoding, text, {
      strict = false,
      handle_from_bom = true
    }))
  else
    text = encoding.strip_bom(text, "UTF-8")
  end
  file_open_stage_end(read_stage)
  return text
end


-- Prepared input lets background loads use the same load hooks as direct loads.
function Buffer:load(filename, prepared)
  if prepared then
    self.loaded_file_size = prepared.info.size
    self.encoding, self.bom = prepared.encoding, prepared.bom
    publish_snapshot(self, prepared.lines, prepared.clean, prepared.highlights, prepared.crlf, prepared.binary)
    self.load_error = nil
    return
  end
  self:cancel_load()
  local load_stage = file_open_stage_begin("buffer_load_contents")
  if prompt_stale_backup then prompt_stale_backup(filename) end
  self:replace_snapshot(read_text(self, filename))
  self.load_error = nil
  file_open_stage_end(load_stage)
end


function Buffer:is_loading()
  return self.pending_load ~= nil
end

-- Run only the latest action for each owner, and only if this load succeeds.
function Buffer:after_load(owner, action)
  local request = self.pending_load
  if not request then return action(owner) end
  request.actions = request.actions or {}
  request.actions[owner] = action
end

function Buffer:cancel_load()
  local request = self.pending_load
  if not request then return false end
  request.pool:cancel(request.job)
  request.finish("cancelled", "file loading was cancelled")
  return true
end

---Read and decode on a worker. Construct lines in batches, then publish once.
---The Buffer rejects edits and saves until the load succeeds.
---Set `opts.backup_prompt` to false for read-only copies, such as previews.
---The worker checks that the file did not change while it read it. Before publishing, the UI
---checks the file again. Set `opts.recheck` to false to skip that UI-thread check for a read-only
---copy: a slow disk must not stop the UI for a preview.
---On a Machine, the Buffer first gets the file's bytes. A missing file makes a new file.
---@param opts? { backup_prompt?: boolean, recheck?: boolean }
local restore_machine_record

function Buffer:load_async(filename, on_finish, opts)
  self:cancel_load()
  cancel_pending_save(self)
  -- Save backups belong to local saves.
  if prompt_stale_backup and not fs.machine_file(filename) and not (opts and opts.backup_prompt == false) then
    prompt_stale_backup(filename)
  end
  local request = {
    status = "pending", path = filename, abs_filename = self.abs_filename,
    started = system.get_time(), split_ms = 0,
    revision = self.text_revision, source_lines = self.lines,
    encoding = self.encoding, bom = self.bom,
    data = { lines = {}, clean = {}, highlights = {} },
    pool = require("core.worker_pool").named("file_io", { worker_count = 1 }),
  }
  self.pending_load, self.load_error = request, nil
  local function finish(status, err)
    if request.status ~= "pending" then return end
    if self.pending_load == request then
      self.pending_load = nil
      self.load_error = (status == "failed" or status == "cancelled") and err or nil
    end
    request.status, request.error = status, err
    request.total_ms = (system.get_time() - request.started) * 1000
    request.data, request.source_lines, request.finish = nil, nil, nil
    if status == "loaded" and fs.machine_file(filename) then
      self.machine_version, self.machine_conflict = request.version, nil
      restore_machine_record(self)
    end
    core.redraw = true
    core.log_quiet("Background load %s for %s: %s", status, filename, err or "complete")
    if status == "loaded" then
      core.log_quiet("Background load timings: read=%.1fms split=%.1fms publish=%.1fms total=%.1fms",
        request.read_ms, request.split_ms, request.publish_ms, request.total_ms)
    end
    local actions = request.actions
    request.actions = nil
    if actions and status == "loaded" then
      for owner, action in pairs(actions) do core.try(action, owner) end
    end
    if on_finish then core.try(on_finish, status == "loaded", err, request) end
  end
  request.finish = finish
  local function current()
    return request.status == "pending" and self.pending_load == request
      and self.abs_filename == request.abs_filename and self.text_revision == request.revision
      and self.lines == request.source_lines
      and self.encoding == request.encoding and self.bom == request.bom
  end
  local function abandon()
    local replaced = self.lines ~= request.source_lines or self.text_revision ~= request.revision
    -- A newer source is valid. A renamed or reconfigured placeholder is not.
    finish(replaced and "stale" or "cancelled", "Buffer changed during file loading")
  end
  local function accept(message)
    if request.status ~= "pending" then return end
    if not current() then
      request.pool:cancel(request.job)
      abandon()
      return
    end
    local data, batch = request.data, message.payload
    if message.type == "chunk" then
      request.expected_lines = batch.line_count
      data.lines, data.highlights = table_new(batch.line_count, 0), table_new(batch.line_count, 0)
      return
    end
    if message.type == "final" then
      for key, value in pairs(batch) do data[key] = value end
      return
    end
    local split_started = system.get_time()
    local lines, clean, highlights, crlf, binary = encoding.split_lines(batch)
    request.split_ms = request.split_ms + (system.get_time() - split_started) * 1000
    local offset = #data.lines
    common.move(lines, 1, #lines, offset + 1, data.lines)
    common.move(highlights, 1, #lines, offset + 1, data.highlights)
    for line, value in pairs(clean) do data.clean[offset + line] = value end
    data.crlf, data.binary = data.crlf or crlf, data.binary or binary
  end
  local function submit(bytes)
    local job, err = request.pool:submit {
      kind = "buffer_read", priority = "interactive",
      -- Bytes from a Machine need no path, and the worker then does not touch the disk.
      payload = { path = not bytes and filename or nil, encoding = self.encoding, bom = self.bom, bytes = bytes },
      on_result = function(message)
        local ok, failure = pcall(accept, message)
        if not ok then
          request.pool:cancel(request.job)
          finish("failed", tostring(failure))
        end
      end,
      on_complete = function()
        if request.status ~= "pending" then return end
        if not current() then abandon(); return end
        local data = request.data
        if #data.lines ~= request.expected_lines or not data.info then
          finish("failed", "file loading returned incomplete text")
          return
        end
        -- Bytes from a Machine came with their version. The local disk does not matter.
        local recheck = not request.version and not (opts and opts.recheck == false)
        local info = recheck and system.get_file_info(filename)
        if recheck and (not info or info.file_id ~= data.info.file_id
          or info.size ~= data.info.size or info.modified ~= data.info.modified) then
          finish("failed", "source changed during file loading")
          return
        end
        if data.detection_error then core.error("%s", data.detection_error) end
        request.read_ms = data.read_ms
        local publish_started = system.get_time()
        local ok, failure = pcall(self.load, self, filename, data)
        request.publish_ms = (system.get_time() - publish_started) * 1000
        if not ok then finish("failed", tostring(failure)); return end
        self.new_file = false
        self:clean()
        finish("loaded")
      end,
      on_error = function(message)
        if not current() then abandon(); return end
        finish("failed", message.error or "file loading failed")
      end,
      on_cancelled = function() finish("cancelled", "file loading was cancelled") end,
    }
    request.job = job
    if not job then finish("failed", err) end
    return job, err
  end
  if not fs.machine_file(filename) then
    local job, err = submit()
    if not job then return nil, err end
    core.log_quiet("Background load started for %s", filename)
    return request
  end
  fs.read(filename, function(read_err, bytes, version)
    if request.status ~= "pending" then return end
    if not current() then abandon(); return end
    if read_err and read_err.code == "not_found" then
      self.new_file = true
      self.crlf = config.line_endings == "crlf"
      self:clean()
      finish("loaded")
    elseif read_err then
      finish("failed", read_err.message or read_err.code)
    else
      request.version = version
      submit(bytes)
    end
  end)
  core.log_quiet("Machine load started for %s", filename)
  return request
end


---Change the Buffer to these lines with the fewest edits, as one undo step.
---Selections, scroll positions and other text positions move with the text.
---@param lines string[] Buffer lines, each with its "\n"
---@param change_type? string The transaction type
---@return table transaction
function Buffer:apply_lines(lines, change_type)
  local edits = text_edits.between(self.lines, lines)
  return self:apply_edits(edits, { type = change_type, merge_undo = false, strict = true })
end


local reload_from_machine

---Take the file's current text as edits, so the view and the selections stay
---on their text. The reload is one undo step, and the Buffer is clean after it.
---On a Machine, the reload waits for the file's bytes.
function Buffer:reload()
  if not self.filename then return end
  if fs.machine_file(self.abs_filename) then return reload_from_machine(self) end
  if self:is_loading() or self.load_error or self.binary then
    self:load(self.abs_filename)
    self.new_file = false
    self:clean()
    sanitize_registered_selection_states(self)
    return
  end
  local text = read_text(self, self.abs_filename)
  local lines, _, _, crlf, binary = encoding.split_lines(text)
  if binary then
    self:replace_snapshot(text)
  else
    local tx = self:apply_lines(lines, "reload")
    self.crlf = crlf
    core.log_quiet("Reloaded %s as %d edits", self:get_name(), #tx.edits)
  end
  -- The text now comes from the file, so a new-file Buffer has a file now.
  self.new_file = false
  self:clean()
end


local function open_for_writing(filename)
  local fp
  if PLATFORM == "Windows" then
    -- On Windows, opening a hidden file with wb fails with a permission error.
    -- To get around this, we must open the file as r+b and truncate.
    -- Since r+b fails if file doesn't exist, fall back to wb.
    fp = io.open(filename, "r+b")
    if fp then
      local truncated, truncate_err = system.ftruncate(fp)
      if not truncated then
        fp:close()
        error(truncate_err or "could not truncate file")
      end
    else
      -- file probably doesn't exist, create one
      fp = assert ( io.open(filename, "wb") )
    end
  else
    fp = assert ( io.open(filename, "wb") )
  end
  return fp
end


local function split_path(filename)
  local dir, base = filename:match("^(.*[\\/])([^\\/]*)$")
  if dir then return dir, base end
  return "", filename
end


local function unique_sidecar_name(filename, suffix)
  local dir, base = split_path(filename)
  local seed = tostring(math.floor(system.get_time() * 1000000))
  for i = 1, 1000 do
    local candidate = string.format("%s.%s.%s.%d.%s", dir, base, seed, i, suffix)
    if not system.get_file_info(candidate) then return candidate end
  end
  error("could not allocate temporary filename for " .. filename)
end


local function check_io(ok, err)
  if not ok then error(err or "I/O error") end
  return ok
end


copy_file = function(src, dst, on_output_opened)
  local input = assert(io.open(src, "rb"))
  local opened, output = pcall(open_for_writing, dst)
  if not opened then
    input:close()
    error(output or "could not open output file")
  end
  if on_output_opened then on_output_opened() end
  local ok, err = pcall(function()
    while true do
      local chunk, read_err = input:read(1024 * 1024)
      if not chunk then
        if read_err then error(read_err) end
        break
      end
      check_io(output:write(chunk))
    end
    check_io(output:flush())
    if system.sync_file then check_io(system.sync_file(output)) end
  end)
  local close_in_ok, close_in_err = input:close()
  local close_out_ok, close_out_err = output:close()
  if not ok then error(err) end
  check_io(close_in_ok, close_in_err)
  check_io(close_out_ok, close_out_err)
end


local prompted_backups = {}

local function find_stale_backup(filename)
  local dir, base = split_path(filename)
  local list_dir = dir ~= "" and dir:sub(1, -2) or "."
  local items = system.list_dir(list_dir)
  if not items then return nil end
  local prefix = "." .. base .. "."
  local best, best_time
  for _, item in ipairs(items) do
    if item:sub(1, #prefix) == prefix and item:match("%.anvil%-bak$") then
      local path = dir .. item
      local info = system.get_file_info(path)
      if info and (not best_time or info.modified > best_time) then
        best, best_time = path, info.modified
      end
    end
  end
  return best
end

prompt_stale_backup = function(filename)
  local backup = find_stale_backup(filename)
  if not backup or prompted_backups[backup] then return end
  prompted_backups[backup] = true
  core.nag_view:show(
    "Save Backup Found",
    string.format("Anvil found a backup created during an earlier save of %s. The previous save may have been interrupted.", filename),
    {
      { text = "Restore Backup" },
      { text = "Delete Backup" },
      { text = "Ignore", default_no = true },
    },
    function(item)
      if item.text == "Restore Backup" then
        local ok, err = pcall(copy_file, backup, filename)
        if ok then
          os.remove(backup)
          for _, buffer in ipairs(core.buffers or {}) do
            if common.path_equals(buffer.abs_filename, filename) then
              local loaded, load_err = pcall(buffer.load, buffer, filename)
              if loaded then
                buffer:clean()
                sanitize_registered_selection_states(buffer)
              else
                core.error("Couldn't reload restored backup %s: %s", filename, load_err)
              end
            end
          end
          core.log("Restored save backup for %s", filename)
        else
          core.error("Couldn't restore save backup %s: %s", backup, err)
        end
      elseif item.text == "Delete Backup" then
        local removed, err = os.remove(backup)
        if not removed then core.error("Couldn't delete save backup %s: %s", backup, err) end
      end
    end
  )
end


local function ensure_parent_directory(filename)
  local dir = common.dirname(filename)
  if not dir then return end
  local info = system.get_file_info(dir)
  if info then
    if info.type ~= "dir" then
      error(string.format("parent path is not a directory: %s", dir))
    end
    return
  end
  local ok, err, path = common.mkdirp(dir)
  if not ok then
    error(string.format("could not create parent directory %s: %s", path or dir, err or "unknown error"))
  end
  core.log_quiet("Created parent directory hierarchy \"%s\" before saving", dir)
end

local function write_file_safely(filename, writer, before_replace, prepared)
  ensure_parent_directory(filename)

  local safe = config.safe_write ~= false
  local target_info = safe and system.get_file_info(filename) or nil
  local preserve_identity = target_info and (
    target_info.symlink
    or (target_info.link_count or 1) > 1
  )
  local atomic = safe and not preserve_identity
  local write_path = atomic and (prepared and prepared.path
    or unique_sidecar_name(filename, "anvil-tmp")) or filename

  local function run_guard()
    if prepared then
      local info = system.get_file_info(filename)
      if not info or info.file_id ~= prepared.target_info.file_id then
        error("save target changed while preparing the file")
      end
      if prepared.guard then
        local allowed, err = prepared.guard()
        if not allowed then error(err or "file changed while saving") end
      end
    end
    if not before_replace then return end
    local allowed, guard_err = before_replace()
    if not allowed then error(guard_err or "file changed while saving") end
  end

  local function create_backup()
    local backup_path = unique_sidecar_name(filename, "anvil-bak")
    local backup_staging = unique_sidecar_name(filename, "anvil-bak-writing")
    local copied, copy_err = pcall(copy_file, filename, backup_staging)
    if not copied then
      os.remove(backup_staging)
      error(copy_err)
    end
    local installed, install_err = system.atomic_replace_file(backup_staging, backup_path, false)
    if not installed then
      os.remove(backup_staging)
      error(install_err or "could not install save backup")
    end
    if install_err then
      core.log_quiet("Save backup warning for %s: %s", filename, install_err)
    end
    return backup_path
  end

  local function restore_backup(backup_path, original_err)
    local restored, restore_err = pcall(copy_file, backup_path, filename)
    if not restored then
      error(string.format(
        "%s; additionally failed to restore backup %s: %s",
        tostring(original_err), backup_path, tostring(restore_err)
      ))
    end
    os.remove(backup_path)
  end

  local backup
  if preserve_identity then
    run_guard()
    backup = create_backup()
    local guard_ok, guard_err = pcall(run_guard)
    if not guard_ok then
      os.remove(backup)
      error(guard_err)
    end
  elseif not atomic then
    run_guard()
  end

  if not (atomic and prepared) then
  local opened, fp = pcall(open_for_writing, write_path)
  if not opened then
    if atomic then os.remove(write_path) end
    if backup then os.remove(backup) end
    error(fp)
  end
  local ok, err = pcall(function()
    writer(fp)
    check_io(fp:flush())
    if safe then
      assert(system.sync_file, "durable file sync is unavailable")
      check_io(system.sync_file(fp))
    end
    check_io(fp:close())
  end)

  if not ok then
    pcall(function() fp:close() end)
    if atomic then os.remove(write_path) end
    if backup then
      restore_backup(backup, err)
    end
    error(err)
  end
  end

  if atomic then
    local guard_ok, guard_err = pcall(run_guard)
    if not guard_ok then
      os.remove(write_path)
      error(guard_err)
    end
    if not system.atomic_replace_file then
      os.remove(write_path)
      error("atomic file replacement is unavailable")
    end
    local replaced, replace_err, replace_reason = system.atomic_replace_file(
      write_path, filename,
      target_info and (target_info.file_id or true) or false
    )
    if not replaced then
      if replace_reason then
        os.remove(write_path)
        error(replace_err or "save target changed before replacement")
      end
      if not target_info then
        os.remove(write_path)
        error(replace_err or "atomic file replacement failed")
      end

      core.log_quiet(
        "Atomic replacement unavailable for %s; using identity-preserving save: %s",
        filename, replace_err or "unknown error"
      )
      local fallback_backup
      local fallback_write_started = false
      local fallback_ok, fallback_err = pcall(function()
        run_guard()
        fallback_backup = create_backup()
        run_guard()
        copy_file(write_path, filename, function() fallback_write_started = true end)
      end)
      os.remove(write_path)
      if not fallback_ok then
        if fallback_backup then
          if fallback_write_started then restore_backup(fallback_backup, fallback_err)
          else os.remove(fallback_backup) end
        end
        error(fallback_err)
      end
      local removed, remove_err = os.remove(fallback_backup)
      if not removed then core.error("Couldn't delete save backup %s: %s", fallback_backup, remove_err) end
      return
    end
    if replace_err then core.log_quiet("Safe write warning for %s: %s", filename, replace_err) end
  elseif backup then
    local removed, remove_err = os.remove(backup)
    if not removed then core.error("Couldn't delete save backup %s: %s", backup, remove_err) end
  end
end

function Buffer.write_text_safely(filename, text)
  assert(type(filename) == "string" and filename ~= "", "safe-write filename is required")
  assert(type(text) == "string", "safe-write text is required")
  write_file_safely(filename, function(fp) check_io(fp:write(text)) end)
  return true
end


-- The file's bytes for this Buffer's text, line endings, encoding and BOM.
local function encode_text(self)
  local output = table.concat(self.lines)
  if self.crlf then output = output:gsub("\n", "\r\n") end
  if self:needs_encoding_conversion() then
    local errmsg
    output, errmsg = encoding.convert(self.encoding, "UTF-8", output, {
      strict = true
    })
    if not output then
      self.new_file = true
      core.error("%s", errmsg)
      error(errmsg)
    end
  end
  if self.bom then output = self.bom .. output end
  return output
end

-- Machine files. The Machine refuses a write over a file that changed since the Buffer read it.
-- The Buffer then keeps its text and records the Machine's version in `machine_conflict`.

---A Machine refused a save, or the file changed on the Machine while the Buffer has unsaved text.
---Autosave replaces this with its conflict choice.
function Buffer:on_machine_conflict()
  core.warn("%s changed on the Machine. Anvil did not save it.", self:get_name())
end

---Make the Machine's version from the last conflict the base of the next save, so that save
---replaces the Machine's file. After a conflict with a missing file, the save creates the file.
function Buffer:accept_machine_version()
  local conflict = self.machine_conflict
  if not conflict then return end
  self.machine_version, self.machine_conflict = conflict.version, nil
end

local function machine_conflict(self, version)
  self.machine_conflict = { version = version }
  core.log_quiet("Machine conflict for %s: machine version=%s", self:get_name(), tostring(version))
  self:on_machine_conflict()
end

-- Recovery records keep the unsaved text of Machine files through a crash. Each dirty Buffer has
-- one record. It holds the text, the version that the text is based on, and the open save.
local RECORD_DELAY = 0.5
local records_due, records_thread = setmetatable({}, { __mode = "k" }), nil

local function record_key(path)
  local identity = path:gsub("/", "\\")
  if PLATFORM == "Windows" then identity = identity:lower() end
  return fs.machine.machine .. "-" .. machine.content_version(identity):sub(1, 32)
end

local function write_machine_record(self)
  -- A closed Buffer has no record, also when a write was due or a save replies later.
  if not fs.machine_file(self.abs_filename) or not fs.machine.machine or not self.abs_filename
      or self.machine_closed then
    return
  end
  local key = record_key(self.abs_filename)
  local save = self.machine_save
  -- The Machine can have the bytes of an unresolved save, so text that looks saved keeps its record.
  if not self:is_dirty() and not save then return storage.clear("machine_recovery", key) end
  storage.save("machine_recovery", key, {
    path = self.abs_filename, text = table.concat(self.lines), crlf = self.crlf,
    encoding = self.encoding, bom = self.bom, base = self.machine_version,
    sent = save and save.same_file and save.sent or nil,
  })
end

local function forget_machine_record(path)
  if fs.machine and fs.machine.machine then storage.clear("machine_recovery", record_key(path)) end
end

-- A Buffer with a new name has no record under its old name. Its unsaved text gets a record under the new name.
move_machine_record = function(self, old_path)
  forget_machine_record(old_path)
  write_machine_record(self)
end

local function machine_record_due(self)
  records_due[self] = true
  if records_thread then return end
  records_thread = core.add_thread(function()
    coroutine.yield(RECORD_DELAY)
    records_thread = nil
    for buffer in pairs(records_due) do
      records_due[buffer] = nil
      core.try(write_machine_record, buffer)
    end
  end)
end

-- After a crash, the Buffer takes the record's text as one edit. The Machine's version decides:
-- the same bytes mean saved, the record's base or sent save means unsaved, other bytes a conflict.
restore_machine_record = function(self)
  local record = storage.load("machine_recovery", record_key(self.abs_filename))
  if type(record) ~= "table" or type(record.text) ~= "string" then return end
  local current = self.machine_version
  self.encoding, self.bom = record.encoding, record.bom
  self:apply_lines((encoding.split_lines(record.text)), "recovery")
  self.crlf = record.crlf
  local ok, bytes = pcall(encode_text, self)
  if ok and machine.content_version(bytes) == current then
    self:clean()
  elseif current == record.base or current and current == record.sent then
    self.new_file = current == nil
  else
    self.machine_version, self.new_file = record.base, record.base == nil
    machine_conflict(self, current)
  end
  core.log_quiet("Restored %s from its recovery record: dirty=%s", self:get_name(), tostring(self:is_dirty()))
  write_machine_record(self)
end

-- Bytes from the Machine as UTF-8 text, in this Buffer's encoding.
local function decode_bytes(self, bytes)
  if not self.encoding then
    self.encoding, self.bom = encoding.detect_string(bytes)
    self.encoding = self.encoding or "UTF-8"
  elseif self.bom then
    self.bom = encoding.get_charset_bom(self.encoding)
  end
  if self:needs_encoding_conversion() then
    return assert(encoding.convert("UTF-8", self.encoding, bytes, { strict = false, handle_from_bom = true }))
  end
  return encoding.strip_bom(bytes, "UTF-8")
end

-- Takes the Machine's file as edits, as a local reload does. The Buffer is clean after it.
local function apply_machine_file(self, bytes, version)
  local text = decode_bytes(self, bytes)
  local lines, _, _, crlf, binary = encoding.split_lines(text)
  if binary then
    self:replace_snapshot(text)
  else
    self:apply_lines(lines, "reload")
    self.crlf = crlf
  end
  self.machine_version, self.machine_conflict, self.new_file = version, nil, false
  self:clean()
  core.log_quiet("Reloaded %s from the Machine", self:get_name())
end

reload_from_machine = function(self)
  local path, revision = self.abs_filename, self.text_revision
  fs.read(path, function(err, bytes, version)
    if err then
      core.error("Cannot reload %s from the Machine: %s", self:get_name(), err.message or err.code)
      return
    end
    -- Text that the user typed during the read wins. Its next save meets any change on the Machine as a conflict.
    if self.text_revision ~= revision or self.abs_filename ~= path then
      core.log_quiet("Machine reload of %s skipped: the Buffer changed during the read", self:get_name())
      return
    end
    apply_machine_file(self, bytes, version)
  end)
end

local save_on_machine

-- A save that waited for this one runs now. A closed Buffer sends nothing more. A plain Save has no file:
-- it saves the Buffer's file, which a Save As can change. It runs also when the text looks saved, because
-- an encoding or line ending change does not change the text.
local function save_again(self, request, failed)
  local again = request.again
  if not again or self.machine_closed then return end
  if again.abs_filename and not common.path_equals(again.abs_filename, self.abs_filename) then
    self:save(again.filename, again.abs_filename)
  elseif not failed then
    self:save()
  end
end

local function finish_machine_save(self, request, err, version)
  self.machine_save = nil
  machine_record_due(self)
  if err then
    -- The user chose this Save As file, so the save replaces it, as a local Save As does. A file that
    -- changes again stops the Save As. The conflict choice would act on the Buffer's own file.
    if err.code == "conflict" and not request.same_file and err.version and not request.overwrite
        and not self.machine_closed then
      save_on_machine(self, request.filename, request.abs_filename, err.version)
      if self.machine_save then self.machine_save.again = request.again end
      return
    elseif err.code == "conflict" and not request.same_file then
      core.error("Cannot save %s on the Machine: the file changed there", request.filename)
    elseif err.code == "conflict" then
      machine_conflict(self, err.version)
    elseif err.code == "offline" then
      -- The save did not leave this PC. It runs again after the reconnect, to the same file.
      self.machine_offline_save = { filename = request.filename, abs_filename = request.abs_filename,
        same_file = request.same_file }
      core.log_quiet("Machine save for %s waits for the connection", request.filename)
    else
      core.error("Cannot save %s on the Machine: %s", request.filename, err.message or err.code)
    end
    return save_again(self, request, true)
  end
  -- A conflict of the old file does not hold for the new file.
  if not request.same_file then
    self:set_filename(request.filename, request.abs_filename)
    self.machine_conflict = nil
  end
  self.machine_version, self.new_file = version, false
  -- Only the sent text is saved. Later edits stay unsaved. After an edit or an undo, the history can hold
  -- other text at the sent undo position, so the Buffer is clean only when its text is the sent text.
  if self.text_revision == request.revision then
    self.clean_change_id = request.change_id
  elseif machine.content_version(encode_text(self)) == request.sent then
    self.clean_change_id = self:get_change_id()
  else
    self.clean_change_id = -1
  end
  core.log_quiet("Machine save finished for %s at revision %d", request.filename, request.revision)
  if core.set_recent_file_edited then core.set_recent_file_edited(self.abs_filename) end
  core.redraw = true
  save_again(self, request)
end

-- A Machine save runs in the background. The Buffer stays dirty until the Machine confirms
-- the text that the save sent. A save during another save waits, with its file, for the reply.
-- `overwrite` is the version of an existing Save As file that the save replaces.
-- `plain` is a Save without a file name.
save_on_machine = function(self, filename, abs_filename, overwrite, plain)
  if self.machine_closed then
    core.log_quiet("Machine save for %s skipped: the Buffer is closed", filename)
    return
  end
  if self.machine_save then
    -- A Save As that waits already sends the newest text, so a later plain Save does not replace it.
    if not plain then
      self.machine_save.again = { filename = filename, abs_filename = abs_filename }
    elseif not self.machine_save.again then
      self.machine_save.again = {}
    end
    return
  end
  local same_file = common.path_equals(abs_filename, self.abs_filename)
  local bytes = encode_text(self)
  if #bytes > require("core.machine_client").MAX_FILE then
    core.error("Cannot save %s on the Machine: the file is larger than 16 MiB", filename)
    return
  end
  local request = {
    id = net.random_token():sub(1, 24), change_id = self:get_change_id(), revision = self.text_revision,
    filename = filename, abs_filename = abs_filename, same_file = same_file, overwrite = overwrite,
    base = overwrite or same_file and not self.new_file and self.machine_version or nil,
    sent = machine.content_version(bytes),
  }
  self.machine_save, self.machine_offline_save = request, nil
  -- The record names the save before it leaves, so a restart can find its result.
  write_machine_record(self)
  core.log_quiet("Machine save %s started for %s at revision %d", request.id, filename, request.revision)
  fs.write(abs_filename, bytes, request.base, request.id, function(err, version)
    if self.machine_save ~= request then return end
    if err and err.code == "disconnected" then
      -- The Machine can have written the file. The Client asks for the result after the reconnect.
      request.unknown = true
      core.log_quiet("Machine save %s for %s has an unknown result", request.id, filename)
      return
    end
    finish_machine_save(self, request, err, version)
  end)
end

local check_machine_file

-- After a reconnect, find the result of a save whose reply did not arrive. A restarted server
-- does not know the save, so the file's version tells: the sent bytes, the base, or other work.
local function resolve_machine_save(self, request)
  fs.save_result(request.id, function(err, version)
    if self.machine_save ~= request then return end
    if not err then
      -- Another program can have changed the file after the save.
      finish_machine_save(self, request, nil, version)
      if not self.machine_save then check_machine_file(self) end
      return
    end
    if err.code ~= "unknown_save" then return end
    fs.read(request.abs_filename, function(read_err, _, current)
      if self.machine_save ~= request then return end
      if read_err and read_err.code ~= "not_found" then return end
      if current == request.sent then return finish_machine_save(self, request, nil, current) end
      if current ~= request.base then
        return finish_machine_save(self, request, { code = "conflict", version = current })
      end
      -- The save did not happen. Never send its old bytes: send the current text, then the saves that wait.
      self.machine_save = nil
      machine_record_due(self)
      if not request.same_file then
        save_on_machine(self, request.filename, request.abs_filename, request.overwrite)
      elseif self:is_dirty() then
        self:save()
      end
      if self.machine_save then
        self.machine_save.again = request.again
      else
        save_again(self, request, true)
      end
    end)
  end)
end

-- After a reconnect, the Client missed the Machine's changes. A clean Buffer whose file changed
-- reloads. A Buffer with unsaved text keeps it, and gets a conflict.
check_machine_file = function(self, on_focus)
  if on_focus and self.machine_file_check then return end
  local client, path, base = fs.machine, self.abs_filename, self.machine_version
  local request = {}
  self.machine_file_check = request
  fs.read(path, function(err, bytes, version)
    if self.machine_file_check ~= request then return end
    self.machine_file_check = nil
    if fs.machine ~= client or self.abs_filename ~= path or self.machine_version ~= base or self.machine_closed
        or self.machine_save or self:is_loading() then return end
    if on_focus and (not core.active_view or core.active_view.buffer ~= self) then return end
    if err and err.code ~= "not_found" then return end
    if version == self.machine_version then
      if self.machine_offline_save and self:is_dirty() then
        self.machine_offline_save = nil
        self:save()
      end
      return
    end
    if bytes and not self:is_dirty() then return apply_machine_file(self, bytes, version) end
    if on_focus and self.machine_conflict and self.machine_conflict.version == version then return end
    machine_conflict(self, version)
  end, base)
end

function Buffer:check_machine_file_on_focus()
  if self.abs_filename and fs.machine_file(self.abs_filename) and not self:is_loading() and not self.load_error
      and not self.machine_save and not self.machine_closed then check_machine_file(self, true) end
end

function Buffer:read_machine_conflict_text(on_read)
  local path, client = self.abs_filename, fs.machine
  fs.read(path, function(err, bytes)
    if self.machine_closed or self.abs_filename ~= path or fs.machine ~= client or not self.machine_conflict then return end
    if err then return core.error("Cannot compare %s: %s", path, err.message or err.code) end
    on_read((decode_bytes(self, bytes):gsub("\r\n", "\n")))
  end)
end

fs.on_reconnect(function()
  for _, buffer in ipairs(core.buffer_registry:list()) do
    local offline = buffer.machine_offline_save
    if offline and not offline.same_file and not buffer.machine_save then
      -- A Save As to another file sends the current text there. The file it came from does not change.
      buffer.machine_offline_save = nil
      buffer:save(offline.filename, offline.abs_filename)
    elseif buffer.abs_filename and fs.machine_file(buffer.abs_filename) and not buffer:is_loading()
        and not buffer.load_error then
      local request = buffer.machine_save
      if request and request.unknown then
        resolve_machine_save(buffer, request)
      elseif not request then
        check_machine_file(buffer)
      end
    end
  end
end)

---Read-only sources and Project Paths both prevent user edits. Cache the path lookup
---until the filename or Project Paths change. Repeated input checks reuse the result.
function Buffer:is_read_only()
  if self.read_only then return true, self.read_only_reason or "This Buffer is read-only" end
  if not self.abs_filename then return false end
  local paths = require "core.project_paths"
  local generation = paths.generation()
  if self.read_only_path ~= self.abs_filename or self.read_only_generation ~= generation then
    self.project_read_only = paths.is_read_only(self.abs_filename)
    self.read_only_path, self.read_only_generation = self.abs_filename, generation
  end
  if self.project_read_only then return true, "This Project Path is read-only" end
  return false
end

function Buffer:save(filename, abs_filename)
  assert(not self:is_loading() and not self.load_error, self.load_error or "file is still loading")
  local prepared = self.prepared_save
  if not prepared then cancel_pending_save(self) end
  local plain = not filename
  if not filename then
    assert(self.filename, "no filename set to default to")
    filename = self.filename
    abs_filename = self.abs_filename
  else
    assert(self.filename or abs_filename, "calling save on unnamed buffer without absolute path")
    abs_filename = abs_filename or core.project_absolute_path(filename)
  end

  assert(not require("core.project_paths").is_read_only(abs_filename), "This Project Path is read-only")
  if core.buffer_registry and core.buffer_registry:identity(self)
      and not core.buffer_registry:can_use_identity(self, abs_filename) then
    error("another Buffer already has this file identity")
  end
  if fs.machine_file(abs_filename) then return save_on_machine(self, filename, abs_filename, nil, plain) end

  local output
  if not prepared and self:needs_encoding_conversion() then output = encode_text(self) end

  write_file_safely(abs_filename, function(fp)
    if prepared then
      output = prepared.text
      if prepared.crlf then output = output:gsub("\n", "\r\n") end
      if prepared.bom then output = prepared.bom .. output end
    end
    if output then
      check_io(fp:write(output))
    else
      if self.bom then check_io(fp:write(self.bom)) end
      local batch, bytes = {}, 0
      for _, line in ipairs(self.lines) do
        if self.crlf then line = line:gsub("\n", "\r\n") end
        batch[#batch + 1], bytes = line, bytes + #line
        if bytes >= 65536 then
          check_io(fp:write(table.concat(batch)))
          batch, bytes = {}, 0
        end
      end
      if #batch > 0 then check_io(fp:write(table.concat(batch))) end
    end
  end, self.safe_write_guard, prepared)

  self:set_filename(filename, abs_filename)
  self.new_file = false
  if prepared then
    self.clean_change_id = prepared.change_id
    if self:get_change_id() == prepared.change_id
      and self.text_revision ~= prepared.revision
      and table.concat(self.lines) ~= prepared.text then
      self.clean_change_id = -1
    end
  else
    self:clean()
  end
  if core.set_recent_file_edited then core.set_recent_file_edited(self.abs_filename) end
  -- Background saves must show the new clean state without another input event.
  core.redraw = true
end

---Return whether a worker can prepare this file without changing save rules.
function Buffer:can_save_async()
  if self:is_read_only() then return false end
  if fs.machine_file(self.abs_filename) or self:is_loading() or self.load_error then return false end
  if not self.abs_filename or self:needs_encoding_conversion()
    or config.safe_write == false or not system.sync_file
    or not system.atomic_replace_file then return false end
  local info = system.get_file_info(self.abs_filename)
  if not info or info.type ~= "file" or info.symlink or (info.link_count or 1) > 1 then return false end
  local documents = package.loaded["core.lsp.documents"]
  if documents and #documents.states_for_buffer(self) > 0 then return false end
  return true
end

---Prepare a durable temporary file on a worker, then use normal save hooks.
---Only one request runs per Buffer. Later edits remain dirty.
function Buffer:save_async(on_finish, guard)
  if self.pending_save then return self.pending_save end
  if not self:can_save_async() then return nil, "save requires synchronous file handling" end
  local request = {
    status = "pending", text = table.concat(self.lines),
    filename = self.filename, abs_filename = self.abs_filename,
    encoding = self.encoding, crlf = self.crlf, bom = self.bom,
    revision = self.text_revision, change_id = self:get_change_id(),
    target_info = system.get_file_info(self.abs_filename),
    path = unique_sidecar_name(self.abs_filename, "anvil-tmp"),
    guard = guard or self.safe_write_guard,
    pool = require("core.worker_pool").named("file_io", { worker_count = 1 }),
  }
  self.pending_save = request
  local function finish(status, err)
    os.remove(request.path)
    request.text = nil
    if request.status == "cancelled" then return end
    if self.pending_save == request then self.pending_save = nil end
    request.status, request.error = status, err
    core.log_quiet("Background save %s for %s: %s", status, request.filename, err or "complete")
    if on_finish then on_finish(status == "saved", err, request) end
  end
  local job, err = request.pool:submit {
    kind = "buffer_write", priority = "background",
    payload = { text = request.text, path = request.path, crlf = request.crlf, bom = request.bom,
      queued_at = system.get_time() },
    on_result = function(message)
      if message.type ~= "final" then return end
      request.worker_ms, request.write_ms, request.sync_ms = message.prepared_ms, message.write_ms, message.sync_ms
      request.queue_ms = message.queue_ms
      request.delivery_ms = (system.get_time() - (message.finished_at or system.get_time())) * 1000
      if self.pending_save ~= request or request.status == "cancelled" then
        finish("cancelled")
        return
      end
      if self.abs_filename ~= request.abs_filename or self.encoding ~= request.encoding
        or self.crlf ~= request.crlf or self.bom ~= request.bom or not self:can_save_async() then
        finish("failed", "save settings changed while preparing the file")
        return
      end
      self.prepared_save = request
      local started = system.get_time()
      local ok, save_err = pcall(self.save, self)
      request.completion_ms = (system.get_time() - started) * 1000
      core.log_quiet("Background save preparation %.3fms, sync %.3fms, completion %.3fms for %s",
        request.worker_ms or 0, request.sync_ms or 0, request.completion_ms, request.filename)
      self.prepared_save = nil
      finish(ok and "saved" or "failed", save_err)
    end,
    on_error = function(message) finish("failed", message.error) end,
    on_cancelled = function() finish("cancelled") end,
    on_stale = function() finish("cancelled") end,
  }
  if not job then finish("failed", err); return request end
  request.job = job
  core.log_quiet("Started background save for %s at revision %d", request.filename, request.revision)
  return request
end


function Buffer:get_name()
  return self.display_name or self.filename or "unsaved"
end


function Buffer:is_dirty()
  if self.new_file then
    if self.filename then return true end
    return #self.lines > 1 or #self:get_utf8_line(1) > 1
  else
    return self.clean_change_id ~= self:get_change_id()
  end
end


---Return true when the UI must show that this Buffer has unsaved text.
function Buffer:should_show_dirty_marker()
  return self:is_dirty()
end


function Buffer:clean()
  self.clean_change_id = self:get_change_id()
end


---Represent a saved file whose disk copy is gone. The Buffer stays clean, so
---nothing recreates the file until the user edits or saves it.
function Buffer:mark_file_missing()
  self.new_file = false
  self.file_missing = true
  self:clean()
  core.log_quiet("Buffer restored for missing file: %s", self.abs_filename)
end


function Buffer:get_indent_info()
  if not self.indent_info then return config.tab_type, config.indent_size, false end
  return self.indent_info.type or config.tab_type,
         self.indent_info.size or config.indent_size,
         self.indent_info.confirmed
end


function Buffer:get_change_id()
  return self.undo_stack.idx
end

local function sort_positions(line1, col1, line2, col2)
  if line1 > line2 or line1 == line2 and col1 > col2 then
    return line2, col2, line1, col1, true
  end
  return line1, col1, line2, col2, false
end

local function selection_state_count(state)
  return math.max(1, math.floor(#(state.selections or {}) / 4))
end

local function sync_unbound_selection_mutation(self, table_cell_selection)
  self.table_cell_selection = table_cell_selection or nil
  self.selection_revision = (self.selection_revision or 0) + 1
  if self.bound_selection_view or self.__selection_text_adjusting then return end
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.sync_buffer_mirror_owner_state then
    TextView.sync_buffer_mirror_owner_state(self)
  end
end

local function perf_frame_add(key, amount)
  local stats = core.perf_frame_stats
  if not stats then return end
  stats[key] = (stats[key] or 0) + (amount or 1)
end

local function perf_detail_add(key, amount)
  local perf = package.loaded["core.perf"]
  if perf and perf.add_detail then perf.add_detail(key, amount or 1) end
end

local function perf_add(key, amount)
  perf_frame_add(key, amount)
  perf_detail_add(key, amount)
end

local function perf_start()
  if core.perf_frame_stats then return system.get_time() end
  local perf = package.loaded["core.perf"]
  if perf and perf.is_recording and perf.is_recording() then return system.get_time() end
end

local function perf_time_add(key, start_time)
  if not start_time then return end
  local elapsed = (system.get_time() - start_time) * 1000
  perf_frame_add(key, elapsed)
  perf_detail_add(key, elapsed)
end

reset_registered_selection_states = function(self)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.reset_registered_selection_states then
    TextView.reset_registered_selection_states(self)
  end
end

sanitize_registered_selection_states = function(self)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.sanitize_registered_selection_states then
    TextView.sanitize_registered_selection_states(self)
  end
end

snapshot_registered_selection_states = function(self)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.snapshot_registered_selection_states then
    return TextView.snapshot_registered_selection_states(self)
  end
  return nil
end

restore_registered_selection_states = function(self, snapshots)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.restore_registered_selection_states then
    TextView.restore_registered_selection_states(self, snapshots)
  end
end

local function adjust_registered_selection_states(self, kind, ...)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.adjust_registered_selection_states then
    TextView.adjust_registered_selection_states(self, kind, self.bound_selection_view, ...)
  end
end

local function adjust_registered_selection_states_for_batch(self, mapper, transaction)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.adjust_registered_selection_states_for_batch then
    TextView.adjust_registered_selection_states_for_batch(self, self.bound_selection_view, mapper, transaction)
  end
end

local function current_selection_owner_id(self)
  if self.bound_selection_owner_id then return self.bound_selection_owner_id end
  if self.bound_selection_session_id then return self.bound_selection_session_id end
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.get_buffer_mirror_owner_id then
    return TextView.get_buffer_mirror_owner_id(self)
  end
  if ok and TextView.get_buffer_mirror_owner_session_id then
    return TextView.get_buffer_mirror_owner_session_id(self)
  end
end

local function registered_textview_count(self)
  local ok, TextView = pcall(require, "core.textview")
  if ok and TextView.count_registered_textviews then
    return TextView.count_registered_textviews(self)
  end
  return 0
end

local function can_restore_selection_undo(self, cmd)
  local owner = cmd.selection_owner_id or cmd.selection_session_id
  if owner then
    return owner == current_selection_owner_id(self)
  end
  return registered_textview_count(self) <= 1
end

local function state_selection_iterator(invariant, idx)
  local target = invariant[3] and (idx*4 - 7) or (idx*4 + 1)
  if target > #invariant[1] or target <= 0 or (type(invariant[3]) == "number" and invariant[3] ~= idx - 1) then return end
  local s = invariant[1]
  if invariant[2] then
    return idx+(invariant[3] and -1 or 1), sort_positions(s[target], s[target+1], s[target+2], s[target+3], s[target+4])
  else
    return idx+(invariant[3] and -1 or 1), s[target], s[target+1], s[target+2], s[target+3], s[target+4]
  end
end

local function each_state_selection(state, sort_intra, idx_reverse)
  local selections = state.selections
  return state_selection_iterator, { selections, sort_intra, idx_reverse },
    idx_reverse == true and ((#selections / 4) + 1) or ((idx_reverse or -1)+1)
end

local function set_state_selections(self, state, idx, line1, col1, line2, col2, swap, rm)
  assert(not line2 == not col2, "expected 3 or 5 arguments")
  if swap then line1, col1, line2, col2 = line2, col2, line1, col1 end
  line1, col1 = self:sanitize_position(line1, col1)
  line2, col2 = self:sanitize_position(line2 or line1, col2 or col1)
  common.splice(state.selections, (idx - 1)*4 + 1, rm == nil and 4 or rm, { line1, col1, line2, col2 })
end

local function sanitize_selection_state(self, state)
  if type(state.selections) ~= "table" or #state.selections < 4 then
    local line, col = self:sanitize_position(1, 1)
    state.selections = { line, col, line, col }
  end
  for idx, line1, col1, line2, col2 in each_state_selection(state, false) do
    set_state_selections(self, state, idx, line1, col1, line2, col2)
  end
  state.last_selection = common.clamp(math.floor(tonumber(state.last_selection) or 1), 1, selection_state_count(state))
end

local function merge_state_cursors(state, idx)
  local table_index = idx and (idx - 1) * 4 + 1
  for i = (table_index or (#state.selections - 3)), (table_index or 5), -4 do
    for j = 1, i - 4, 4 do
      if state.selections[i] == state.selections[j] and
        state.selections[i+1] == state.selections[j+1] then
          common.splice(state.selections, i, 4)
          if state.last_selection >= (i+3)/4 then
            state.last_selection = state.last_selection - 1
          end
          break
      end
    end
  end
  state.last_selection = common.clamp(math.floor(tonumber(state.last_selection) or 1), 1, selection_state_count(state))
end

function Buffer:adjust_selection_state_for_insert(state, line, col, lines, len)
  sanitize_selection_state(self, state)
  for idx, cline1, ccol1, cline2, ccol2 in each_state_selection(state, true, true) do
    if cline1 < line then break end
    local line_addition = (line < cline1 or col < ccol1) and #lines - 1 or 0
    local column_addition = line == cline1 and ccol1 > col and len or 0
    set_state_selections(self, state, idx, cline1 + line_addition, ccol1 + column_addition, cline2 + line_addition, ccol2 + column_addition)
  end
  sanitize_selection_state(self, state)
end

function Buffer:adjust_selection_state_for_remove(state, line1, col1, line2, col2)
  if type(state.selections) ~= "table" or #state.selections < 4 then
    local line, col = self:sanitize_position(1, 1)
    state.selections = { line, col, line, col }
  end
  local line_removal = line2 - line1
  local col_removal = col2 - col1
  local merge = false
  for idx, cline1, ccol1, cline2, ccol2 in each_state_selection(state, true, true) do
    if cline2 < line1 then break end
    local l1, c1, l2, c2 = cline1, ccol1, cline2, ccol2

    if cline1 > line1 or (cline1 == line1 and ccol1 > col1) then
      if cline1 > line2 then
        l1 = l1 - line_removal
      else
        l1 = line1
        c1 = (cline1 == line2 and ccol1 > col2) and c1 - col_removal or col1
      end
    end

    if cline2 > line1 or (cline2 == line1 and ccol2 > col1) then
      if cline2 > line2 then
        l2 = l2 - line_removal
      else
        l2 = line1
        c2 = (cline2 == line2 and ccol2 > col2) and c2 - col_removal or col1
      end
    end

    if l1 == line1 and c1 == col1 then merge = true end
    set_state_selections(self, state, idx, l1, c1, l2, c2)
  end
  if merge then merge_state_cursors(state) end
  sanitize_selection_state(self, state)
end

-- Cursor section. Cursor indices are *only* valid during a get_selections() call.
-- Cursors will always be iterated in order from top to bottom. Through normal operation
-- curors can never swap positions; only merge or split, or change their position in cursor
-- order.
function Buffer:get_selection(sort)
  local line1, col1, line2, col2, swap = self:get_selection_idx(self.last_selection, sort)
  if not line1 then
    line1, col1, line2, col2, swap = self:get_selection_idx(1, sort)
  end
  return line1, col1, line2, col2, swap
end


---Get the selection specified by `idx`
---@param idx integer @the index of the selection to retrieve
---@param sort? boolean @whether to sort the selection returned
---@return integer,integer,integer,integer,boolean? @line1, col1, line2, col2, was the selection sorted
function Buffer:get_selection_idx(idx, sort)
  local line1, col1, line2, col2 = self.selections[idx*4-3], self.selections[idx*4-2], self.selections[idx*4-1], self.selections[idx*4]
  if line1 and sort then
    return sort_positions(line1, col1, line2, col2)
  else
    return line1, col1, line2, col2
  end
end

function Buffer:get_selection_text(limit)
  limit = limit or math.huge
  local result = {}
  for idx, line1, col1, line2, col2 in self:get_selections() do
    if idx > limit then break end
    if line1 ~= line2 or col1 ~= col2 then
      local text = self:get_text(line1, col1, line2, col2)
      if text ~= "" then result[#result + 1] = text end
    end
  end
  return table.concat(result, "\n")
end

function Buffer:has_selection()
  local line1, col1, line2, col2 = self:get_selection(false)
  return line1 ~= line2 or col1 ~= col2
end

function Buffer:has_any_selection()
  for idx, line1, col1, line2, col2 in self:get_selections() do
    if line1 ~= line2 or col1 ~= col2 then return true end
  end
  return false
end

function Buffer:sanitize_selection()
  local perf_t = perf_start()
  perf_add("buffer_sanitize_selection_calls", 1)
  for idx, line1, col1, line2, col2 in self:get_selections() do
    self:set_selections(idx, line1, col1, line2, col2)
  end
  perf_time_add("buffer_sanitize_selection_ms", perf_t)
end

function Buffer:set_selections(idx, line1, col1, line2, col2, swap, rm)
  local perf_t = perf_start()
  perf_add("buffer_set_selections_calls", 1)
  assert(not line2 == not col2, "expected 3 or 5 arguments")
  if swap then line1, col1, line2, col2 = line2, col2, line1, col1 end
  line1, col1 = self:sanitize_position(line1, col1)
  line2, col2 = self:sanitize_position(line2 or line1, col2 or col1)
  common.splice(self.selections, (idx - 1)*4 + 1, rm == nil and 4 or rm, { line1, col1, line2, col2 })
  sync_unbound_selection_mutation(self)
  perf_time_add("buffer_set_selections_ms", perf_t)
end

function Buffer:add_selection(line1, col1, line2, col2, swap)
  local perf_t = perf_start()
  perf_add("buffer_add_selection_calls", 1)
  local l1, c1 = sort_positions(line1, col1, line2 or line1, col2 or col1)
  local target = #self.selections / 4 + 1
  for idx, tl1, tc1 in self:get_selections(true) do
    if l1 < tl1 or l1 == tl1 and c1 < tc1 then
      target = idx
      break
    end
  end
  self:set_selections(target, line1, col1, line2, col2, swap, 0)
  self.last_selection = target
  sync_unbound_selection_mutation(self)
  perf_time_add("buffer_add_selection_ms", perf_t)
end


function Buffer:remove_selection(idx)
  perf_add("buffer_remove_selection_calls", 1)
  if self.last_selection >= idx then
    self.last_selection = self.last_selection - 1
  end
  common.splice(self.selections, (idx - 1) * 4 + 1, 4)
  if #self.selections < 4 then
    local line, col = self:sanitize_position(1, 1)
    self.selections = { line, col, line, col }
  end
  self.last_selection = common.clamp(math.floor(tonumber(self.last_selection) or 1), 1, selection_state_count(self))
  sync_unbound_selection_mutation(self)
end


function Buffer:set_selection(line1, col1, line2, col2, swap)
  self.selections = {}
  self:set_selections(1, line1, col1, line2, col2, swap)
  self.last_selection = 1
  sync_unbound_selection_mutation(self)
end

function Buffer:set_selection_list(selections, last_selection, opts)
  local perf_t = perf_start()
  perf_add("buffer_set_selection_list_calls", 1)
  opts = opts or {}
  selections = selections or {}
  local usable_count = #selections - (#selections % 4)
  local normalized

  if opts.sanitized and opts.take_ownership and usable_count == #selections then
    normalized = selections
  else
    normalized = {}
    for i = 1, usable_count, 4 do
      local line1, col1 = selections[i], selections[i + 1]
      local line2, col2 = selections[i + 2], selections[i + 3]
      if not opts.sanitized then
        line1, col1 = self:sanitize_position(line1, col1)
        if line1 == line2 and col1 == col2 then
          line2, col2 = line1, col1
        else
          line2, col2 = self:sanitize_position(line2 or line1, col2 or col1)
        end
      else
        line2, col2 = line2 or line1, col2 or col1
      end
      normalized[#normalized + 1] = line1
      normalized[#normalized + 1] = col1
      normalized[#normalized + 1] = line2
      normalized[#normalized + 1] = col2
    end
  end

  if #normalized < 4 then
    local line, col = self:sanitize_position(1, 1)
    normalized = { line, col, line, col }
  end

  self.selections = normalized
  self.last_selection = common.clamp(
    math.floor(tonumber(last_selection or self.last_selection) or 1),
    1,
    selection_state_count(self)
  )

  -- Whole cells keep their selection identity, including empty cell carets.
  if opts.merge_cursors and not opts.table_cell_selection then
    self:merge_cursors()
  else
    sync_unbound_selection_mutation(self, opts.table_cell_selection)
  end
  perf_time_add("buffer_set_selection_list_ms", perf_t)
end

function Buffer:merge_cursors(idx)
  local perf_t = perf_start()
  perf_add("buffer_merge_cursors_calls", 1)
  if idx then
    local table_index = (idx - 1) * 4 + 1
    for i = table_index, table_index, -4 do
      for j = 1, i - 4, 4 do
        if self.selections[i] == self.selections[j] and
          self.selections[i+1] == self.selections[j+1] then
            common.splice(self.selections, i, 4)
            if self.last_selection >= (i+3)/4 then
              self.last_selection = self.last_selection - 1
            end
            break
        end
      end
    end
  else
    local old = self.selections or {}
    local old_last = common.clamp(
      math.floor(tonumber(self.last_selection) or 1),
      1,
      math.max(1, math.floor(#old / 4))
    )
    local seen = {}
    local normalized = {}
    local old_to_new = {}

    for old_idx = 1, math.floor(#old / 4) do
      local i = (old_idx - 1) * 4 + 1
      local line, col = old[i], old[i + 1]
      local by_col = seen[line]
      if not by_col then
        by_col = {}
        seen[line] = by_col
      end
      local kept_idx = by_col[col]
      if kept_idx then
        old_to_new[old_idx] = kept_idx
      else
        local new_idx = math.floor(#normalized / 4) + 1
        by_col[col] = new_idx
        old_to_new[old_idx] = new_idx
        normalized[#normalized + 1] = old[i]
        normalized[#normalized + 1] = old[i + 1]
        normalized[#normalized + 1] = old[i + 2]
        normalized[#normalized + 1] = old[i + 3]
      end
    end

    if #normalized < 4 then
      local line, col = self:sanitize_position(1, 1)
      normalized = { line, col, line, col }
    end

    self.selections = normalized
    self.last_selection = common.clamp(old_to_new[old_last] or old_last, 1, selection_state_count(self))
  end
  self.last_selection = common.clamp(math.floor(tonumber(self.last_selection) or 1), 1, selection_state_count(self))
  sync_unbound_selection_mutation(self)
  perf_time_add("buffer_merge_cursors_ms", perf_t)
end

local function selection_iterator(invariant, idx)
  local target = invariant[3] and (idx*4 - 7) or (idx*4 + 1)
  if target > #invariant[1] or target <= 0 or (type(invariant[3]) == "number" and invariant[3] ~= idx - 1) then return end
  perf_frame_add("buffer_get_selections_iters", 1)
  -- Index directly. The compatibility table.unpack goes through the C API.
  local s = invariant[1]
  if invariant[2] then
    return idx+(invariant[3] and -1 or 1), sort_positions(s[target], s[target+1], s[target+2], s[target+3], s[target+4])
  else
    return idx+(invariant[3] and -1 or 1), s[target], s[target+1], s[target+2], s[target+3], s[target+4]
  end
end

-- If idx_reverse is true, it'll reverse iterate. If nil, or false, regular iterate.
-- If a number, runs for exactly that iteration.
function Buffer:get_selections(sort_intra, idx_reverse)
  perf_add("buffer_get_selections_calls", 1)
  if sort_intra then perf_detail_add("buffer_get_selections_sorted_calls", 1) end
  if idx_reverse then perf_detail_add("buffer_get_selections_reverse_or_idx_calls", 1) end
  return selection_iterator, { self.selections, sort_intra, idx_reverse },
    idx_reverse == true and ((#self.selections / 4) + 1) or ((idx_reverse or -1)+1)
end
-- End of cursor seciton.

function Buffer:sanitize_position(line, col)
  local nlines = #self.lines
  if line > nlines then
    return nlines, #self:get_utf8_line(nlines)
  elseif line < 1 then
    return 1, 1
  end
  return line, common.clamp(col, 1, #self:get_utf8_line(line))
end


local function position_offset_func(self, line, col, fn, ...)
  line, col = self:sanitize_position(line, col)
  return fn(self, line, col, ...)
end


local function position_offset_byte(self, line, col, offset)
  line, col = self:sanitize_position(line, col)
  col = col + offset
  while line > 1 and col < 1 do
    line = line - 1
    col = col + #self:get_utf8_line(line)
  end
  while line < #self.lines and col > #self:get_utf8_line(line) do
    col = col - #self:get_utf8_line(line)
    line = line + 1
  end
  return self:sanitize_position(line, col)
end


local function position_offset_linecol(self, line, col, lineoffset, coloffset)
  return self:sanitize_position(line + lineoffset, col + coloffset)
end


function Buffer:position_offset(line, col, ...)
  if type(...) ~= "number" then
    return position_offset_func(self, line, col, ...)
  elseif select("#", ...) == 1 then
    return position_offset_byte(self, line, col, ...)
  elseif select("#", ...) == 2 then
    return position_offset_linecol(self, line, col, ...)
  else
    error("bad number of arguments")
  end
end


---Returns the content of the buffer between two positions. </br>
---The positions will be sanitized and sorted. </br>
---The character at the "end" position is not included by default.
---@see core.buffer.sanitize_position
---@param line1 integer
---@param col1 integer
---@param line2 integer
---@param col2 integer
---@param inclusive boolean? Whether or not to return the character at the last position
---@return string
function Buffer:get_text(line1, col1, line2, col2, inclusive)
  line1, col1 = self:sanitize_position(line1, col1)
  line2, col2 = self:sanitize_position(line2, col2)
  line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
  local col2_offset = inclusive and 0 or 1
  if line1 == line2 then
    return self.lines[line1]:sub(col1, col2 - col2_offset)
  end
  local lines = { self.lines[line1]:sub(col1) }
  for i = line1 + 1, line2 - 1 do
    table.insert(lines, self.lines[i])
  end
  table.insert(lines, self.lines[line2]:sub(1, col2 - col2_offset))
  return table.concat(lines)
end


function Buffer:get_char(line, col)
  line, col = self:sanitize_position(line, col)
  return self:get_utf8_line(line):sub(col, col)
end


local function push_undo(undo_stack, time, type, ...)
  undo_stack[undo_stack.idx] = { type = type, time = time, ... }
  undo_stack[undo_stack.idx - config.max_undos] = nil
  undo_stack.idx = undo_stack.idx + 1
  return undo_stack[undo_stack.idx - 1]
end

local function copy_undo_array(t)
  local res = {}
  if t then for i = 1, #t do res[i] = t[i] end end
  return res
end

local function push_batch_undo(undo_stack, time, transaction, before_selections, before_last_selection, after_selections, after_last_selection)
  undo_stack[undo_stack.idx] = {
    type = "batch",
    time = time,
    change_type = transaction.type,
    selection_owner_id = transaction.selection_owner_id,
    before_selections = before_selections,
    before_last_selection = before_last_selection,
    after_selections = after_selections,
    after_last_selection = after_last_selection,
    edits = transaction.inverse_edits,
    observer_state = transaction.observer_state,
    merge_undo = transaction.merge_undo,
    joins_previous = transaction.joins_previous,
  }
  undo_stack[undo_stack.idx - config.max_undos] = nil
  undo_stack.idx = undo_stack.idx + 1
  return undo_stack[undo_stack.idx - 1]
end

local function push_selection_undo(self, undo_stack, time)
  local cmd = push_undo(undo_stack, time, "selection", table.unpack(self.selections))
  cmd.selection_owner_id = current_selection_owner_id(self)
  cmd.selection_session_id = cmd.selection_owner_id -- deprecated compatibility alias
  return cmd
end


local function pop_undo(self, undo_stack, redo_stack, modified)
  -- pop command
  local cmd = undo_stack[undo_stack.idx - 1]
  if not cmd then return end
  undo_stack.idx = undo_stack.idx - 1

  -- handle command
  if cmd.type == "insert" then
    local line, col, text = table.unpack(cmd)
    self:raw_insert(line, col, text, redo_stack, cmd.time, cmd.observer_state)
  elseif cmd.type == "remove" then
    local line1, col1, line2, col2 = table.unpack(cmd)
    self:raw_remove(line1, col1, line2, col2, redo_stack, cmd.time, cmd.observer_state)
  elseif cmd.type == "batch" then
    local is_redo = undo_stack == self.redo_stack
    local current_selections = copy_undo_array(self.selections)
    local current_last_selection = self.last_selection or 1
    local restore_selection = can_restore_selection_undo(self, cmd)
    local selections = restore_selection and (is_redo and cmd.after_selections or cmd.before_selections) or nil
    local last_selection = restore_selection and (is_redo and cmd.after_last_selection or cmd.before_last_selection) or nil
    local tx = self:apply_edits(cmd.edits, {
      type = is_redo and "redo" or "undo",
      record_undo = false,
      notify = false,
      clear_redo = false,
      selections = selections,
      last_selection = last_selection,
      merge_cursors = false,
      owner_id = cmd.selection_owner_id,
      restore_observer_state = cmd.observer_state,
    })
    if tx.rejected then
      -- Keep the step. Older steps only fit the text from before it.
      undo_stack.idx = undo_stack.idx + 1
      core.error("Could not %s the last edit in %s: %s", is_redo and "redo" or "undo", self:get_name(), tx.reason)
      if modified then
        if fs.machine then machine_record_due(self) end
        self:on_text_change("undo")
      end
      return
    end
    if tx and tx.applied and tx.changed then
      local before_selections, before_last_selection, after_selections, after_last_selection
      if is_redo then
        before_selections = current_selections
        before_last_selection = current_last_selection
        after_selections = tx.new_selections
        after_last_selection = tx.new_last_selection
      else
        before_selections = tx.new_selections
        before_last_selection = tx.new_last_selection
        after_selections = current_selections
        after_last_selection = current_last_selection
      end
      local entry = push_batch_undo(
        redo_stack,
        cmd.time,
        tx,
        before_selections,
        before_last_selection,
        after_selections,
        after_last_selection
      )
      -- The opposite entry is the same step, so a redone reload is still a reload.
      entry.change_type = cmd.change_type
      entry.merge_undo = cmd.merge_undo
      entry.joins_previous = cmd.joins_previous
    end
  elseif cmd.type == "selection" then
    if can_restore_selection_undo(self, cmd) then
      self.selections = { table.unpack(cmd) }
      self:sanitize_selection()
      sync_unbound_selection_mutation(self)
    end
  end

  modified = modified or (cmd.type ~= "selection")

  -- if next undo command is within the merge timeout then treat as a single
  -- command and continue to execute it
  local next = undo_stack[undo_stack.idx - 1]
  -- An entry that joins the one before it always undoes and redoes with it.
  local joined
  if undo_stack == self.redo_stack then
    joined = next and next.joins_previous
  else
    joined = next and cmd.joins_previous
  end
  if joined or next and cmd.merge_undo ~= false and next.merge_undo ~= false
      and math.abs(cmd.time - next.time) < config.undo_merge_timeout then
    return pop_undo(self, undo_stack, redo_stack, modified)
  end

  if modified then
    if fs.machine then machine_record_due(self) end
    self:on_text_change("undo")
  end
  return cmd.change_type or cmd.type
end

local function update_clean_lines(self, line1, line2)
  if self.binary then
    for i=line1, line2 do
      local clean_text, was_valid = "", true
      if self.lines[i] then
        clean_text, was_valid = self.lines[i]:uclean("\26", true)
      end
      if self.clean_lines[i] then self.clean_lines[i] = nil end
      if not was_valid then self.clean_lines[i] = clean_text end
    end
  end
end


function Buffer:clear_cache(l, n)
  for _, cache in pairs(self.cache) do
    local lines = l + n
    for ln=l-1, lines do
      local line = ln + 1
      if cache[line] then
        cache[line] = nil
      end
      if line == lines then break end
    end
  end
end

function Buffer:normalize_edit_text(text, edit, opts)
  return tostring(text or "")
end

function Buffer:can_apply_edits(edits, opts)
  return not self:is_loading() and not self.load_error
end

local function copy_array(t)
  local res = {}
  if t then for i = 1, #t do res[i] = t[i] end end
  return res
end

-- Byte offsets use one start per block of lines. A per-line array would
-- allocate a whole-Buffer table for every keystroke and feed the collector.
local LINE_OFFSET_BLOCK = 64

local function line_offsets_for(lines)
  local count = #lines
  local blocks, offset, block = table_new(math.floor(count / LINE_OFFSET_BLOCK) + 1, 0), 0, 0
  for first = 1, count, LINE_OFFSET_BLOCK do
    block = block + 1
    blocks[block] = offset
    for i = first, math.min(first + LINE_OFFSET_BLOCK - 1, count) do
      offset = offset + #lines[i]
    end
  end
  return { lines = lines, count = count, blocks = blocks, total = offset }
end

-- Share preparation within one input operation, not across Buffer edits.
-- Recheck the source because a caller can keep a plan or a hook can edit it.
local function edit_offsets(buffer, index)
  if index and index.lines == buffer.lines and index.revision == buffer.text_revision then
    return index
  end
  index = line_offsets_for(buffer.lines)
  index.revision = buffer.text_revision
  return index
end

local function sanitize_position_in_lines(lines, line, col)
  local nlines = #lines
  if line > nlines then
    return nlines, #(lines[nlines] or "")
  elseif line < 1 then
    return 1, 1
  end
  return line, common.clamp(col, 1, #(lines[line] or ""))
end

local function position_to_offset(index, line, col)
  local first = math.floor((line - 1) / LINE_OFFSET_BLOCK) * LINE_OFFSET_BLOCK + 1
  local offset, lines = index.blocks[(first - 1) / LINE_OFFSET_BLOCK + 1], index.lines
  for i = first, line - 1 do offset = offset + #lines[i] end
  return offset + col - 1
end

local function offset_to_position(index, offset)
  local lines, count = index.lines, index.count
  if offset <= 0 then return 1, 1 end
  if offset >= index.total then return count, #(lines[count] or "") end
  local blocks = index.blocks
  local lo, hi = 1, #blocks
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if blocks[mid] <= offset then lo = mid else hi = mid - 1 end
  end
  local line, start = (lo - 1) * LINE_OFFSET_BLOCK + 1, blocks[lo]
  while line < count and offset >= start + #lines[line] do
    start = start + #lines[line]
    line = line + 1
  end
  return line, offset - start + 1
end

local function text_from_lines(lines, line1, col1, line2, col2)
  if line1 == line2 then
    return lines[line1]:sub(col1, col2 - 1)
  end
  local parts = { lines[line1]:sub(col1) }
  for line = line1 + 1, line2 - 1 do
    parts[#parts + 1] = lines[line]
  end
  parts[#parts + 1] = lines[line2]:sub(1, col2 - 1)
  return table.concat(parts)
end

local function append_text_linewise(out, text)
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      out[#out] = out[#out] .. text:sub(pos)
      break
    end
    out[#out] = out[#out] .. text:sub(pos, nl)
    out[#out + 1] = ""
    pos = nl + 1
  end
end

local function append_span(out, lines, line1, col1, line2, col2)
  if line1 > line2 or (line1 == line2 and col1 >= col2) then return end
  if line1 == line2 then
    append_text_linewise(out, lines[line1]:sub(col1, col2 - 1))
    return
  end
  append_text_linewise(out, lines[line1]:sub(col1))
  if line2 > line1 + 1 then
    -- Whole lines keep their boundaries; move the references in one call.
    local at = #out
    common.move(lines, line1 + 1, line2 - 1, at, out)
    out[at + line2 - line1 - 1] = ""
  end
  append_text_linewise(out, lines[line2]:sub(1, col2 - 1))
end

local function append_span_to_end(out, lines, line, col)
  if line > #lines then return end
  append_text_linewise(out, lines[line]:sub(col))
  if line < #lines then
    -- Unchanged lines already have the correct boundaries. Copy references only.
    common.move(lines, line + 1, #lines, #out, out)
  end
end

local function finalize_lines(out)
  if #out > 1 and out[#out] == "" then out[#out] = nil end
  if #out == 0 or (#out == 1 and out[1] == "") then return { "\n" } end
  return out
end

-- Locate positions in the edited text without constructing that text.
local function edit_position_map(old_lines, edits, index)
  index = index or line_offsets_for(old_lines)
  local total = index.total
  local spans, delta = {}, 0
  local old_line, old_col, new_line, new_col = 1, 1, 1, 1
  local function translate_position(line, col, from_line, from_col, to_line, to_col)
    if line == from_line then return to_line, to_col + col - from_col end
    return to_line + line - from_line, col
  end
  local function advance(line, col, text, bytes)
    local pos = 1
    while true do
      local nl = text:find("\n", pos, true)
      if not nl or nl > bytes then return line, col + bytes - pos + 1 end
      line, col, pos = line + 1, 1, nl + 1
    end
  end
  -- Sorted edits that do not overlap allow binary searches. shifts[i] is the
  -- byte delta after edit i. Planned edits can overlap, so keep the scan.
  local shifts, ordered = {}, true
  for i, edit in ipairs(edits) do
    local line, col = translate_position(edit.line1, edit.col1, old_line, old_col, new_line, new_col)
    local end_line, end_col = advance(line, col, edit.text, #edit.text)
    spans[i] = { start = edit.start_offset + delta, line = line, col = col,
      end_line = end_line, end_col = end_col }
    delta = delta + #edit.text - (edit.end_offset - edit.start_offset)
    shifts[i] = delta
    if i > 1 and edits[i - 1].end_offset > edit.start_offset then ordered = false end
    old_line, old_col = edit.line2, edit.col2
    new_line, new_col = end_line, end_col
  end
  local count = #spans
  local new_total = total + delta
  local function position(offset)
    -- The last byte is the final caret position, not a phantom trailing line.
    offset = common.clamp(offset, 0, math.max(0, new_total - 1))
    local shift, ol, oc, nl, nc = 0, 1, 1, 1, 1
    if ordered then
      -- The last edit that starts at or before the offset decides the mapping.
      local lo, hi = 0, count
      while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        if spans[mid].start <= offset then lo = mid else hi = mid - 1 end
      end
      if lo > 0 then
        local edit, span = edits[lo], spans[lo]
        if offset < span.start + #edit.text then
          return advance(span.line, span.col, edit.text, offset - span.start)
        end
        shift, ol, oc, nl, nc = shifts[lo], edit.line2, edit.col2, span.end_line, span.end_col
      end
      local line, col = offset_to_position(index, offset - shift)
      return translate_position(line, col, ol, oc, nl, nc)
    end
    for i, edit in ipairs(edits) do
      local span = spans[i]
      if offset < span.start then break end
      if offset < span.start + #edit.text then
        return advance(span.line, span.col, edit.text, offset - span.start)
      end
      shift = shift + #edit.text - (edit.end_offset - edit.start_offset)
      ol, oc, nl, nc = edit.line2, edit.col2, span.end_line, span.end_col
    end
    local line, col = offset_to_position(index, offset - shift)
    return translate_position(line, col, ol, oc, nl, nc)
  end
  local function map_position(line, col, affinity)
    line, col = sanitize_position_in_lines(old_lines, line, col)
    local offset = position_to_offset(index, line, col)
    local shift = 0
    if ordered then
      -- End offsets do not decrease. Edits that end before the offset only shift it.
      local lo, hi = 1, count + 1
      while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if edits[mid].end_offset >= offset then hi = mid else lo = mid + 1 end
      end
      shift = shifts[lo - 1] or 0
      local edit = edits[lo]
      if edit and offset >= edit.start_offset then
        if edit.start_offset == edit.end_offset and offset == edit.start_offset then
          if affinity == "after" then shift = shift + #edit.text end
        else
          return position(edit.start_offset + shift)
        end
      end
      return position(offset + shift)
    end
    for _, edit in ipairs(edits) do
      if offset < edit.start_offset then break end
      if edit.start_offset == edit.end_offset and offset == edit.start_offset then
        if affinity == "after" then shift = shift + #edit.text end
        break
      elseif offset <= edit.end_offset then
        return position(edit.start_offset + shift)
      end
      shift = shift + #edit.text - (edit.end_offset - edit.start_offset)
    end
    return position(offset + shift)
  end
  return position, map_position
end

function Buffer:apply_edits(edits, opts)
  local diagnostic_started = system.get_time()
  local perf_t = perf_start()
  perf_add("buffer_apply_edits_calls", 1)
  opts = opts or {}
  local time = opts.time or system.get_time()
  local owner_id = opts.owner_id or current_selection_owner_id(self)
  local old_lines = self.lines
  local old_index = edit_offsets(self, opts._offset_index)
  local old_selections = copy_array(self.selections)
  local old_last_selection = self.last_selection or 1
  local normalized = {}
  local transaction = {
    applied = false,
    changed = false,
    selection_changed = false,
    rejected = false,
    type = opts.type or "batch",
    edits = normalized,
    inverse_edits = {},
    changed_ranges = {},
    old_selections = old_selections,
    new_selections = old_selections,
    old_last_selection = old_last_selection,
    new_last_selection = old_last_selection,
    selection_owner_id = owner_id,
    merge_undo = opts.merge_undo,
    joins_previous = opts.joins_previous,
    -- Text observers can retain their own reversible location state.
    observer_state = {},
    restore_observer_state = opts.restore_observer_state,
    line_mapping = opts.line_mapping,
  }

  if type(edits) ~= "table" then
    transaction.rejected = true
    transaction.reason = "edits must be a table"
    if opts.strict then error(transaction.reason) end
    perf_time_add("buffer_apply_edits_ms", perf_t)
    return transaction
  end

  for i, edit in ipairs(edits) do
    local line1, col1 = sanitize_position_in_lines(old_lines, edit.line1 or 1, edit.col1 or 1)
    local line2, col2 = sanitize_position_in_lines(old_lines, edit.line2 or line1, edit.col2 or col1)
    line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
    local text = self:normalize_edit_text(edit.text or "", edit, opts)
    local old_text = text_from_lines(old_lines, line1, col1, line2, col2)
    if opts.allow_selection_only or old_text ~= text then
      local start_offset = position_to_offset(old_index, line1, col1)
      local end_offset = position_to_offset(old_index, line2, col2)
      normalized[#normalized + 1] = {
        line1 = line1, col1 = col1, line2 = line2, col2 = col2,
        text = text, old_text = old_text, idx = edit.idx, selection = edit.selection,
        affinity = edit.affinity, start_offset = start_offset, end_offset = end_offset,
        order = i,
      }
    end
  end

  table.sort(normalized, function(a, b)
    if a.start_offset == b.start_offset then return a.end_offset < b.end_offset end
    return a.start_offset < b.start_offset
  end)

  for i = 2, #normalized do
    local prev, cur = normalized[i - 1], normalized[i]
    if prev.end_offset > cur.start_offset
    or (prev.start_offset == prev.end_offset and cur.start_offset == cur.end_offset and prev.start_offset == cur.start_offset) then
      transaction.rejected = true
      transaction.reason = "overlapping edits"
      core.log_quiet("Rejected batch edit for %s: %s", self:get_name(), transaction.reason)
      if opts.strict then error(transaction.reason) end
      perf_time_add("buffer_apply_edits_ms", perf_t)
      return transaction
    end
  end

  if not self:can_apply_edits(normalized, opts) then
    transaction.rejected = true
    transaction.reason = "buffer rejected edits"
    core.log_quiet("Rejected batch edit for %s: %s", self:get_name(), transaction.reason)
    if opts.strict then error(transaction.reason) end
    perf_time_add("buffer_apply_edits_ms", perf_t)
    return transaction
  end

  local changed = #normalized > 0
  local before_listener_ms = 0
  if changed then
    local started = system.get_time()
    self:notify_text_change_listeners("before", { type = transaction.type, kind = "apply_edits", transaction = transaction })
    before_listener_ms = (system.get_time() - started) * 1000
  end
  local out = table_new(#old_lines, 0)
  out[1] = ""
  local cursor_line, cursor_col = 1, 1
  for _, edit in ipairs(normalized) do
    append_span(out, old_lines, cursor_line, cursor_col, edit.line1, edit.col1)
    append_text_linewise(out, edit.text)
    cursor_line, cursor_col = edit.line2, edit.col2
  end
  append_span_to_end(out, old_lines, cursor_line, cursor_col)
  local new_lines = finalize_lines(out)
  local position, map_position = edit_position_map(old_lines, normalized, old_index)

  local delta = 0
  local inverse_edits = transaction.inverse_edits
  for i, edit in ipairs(normalized) do
    local new_start = edit.start_offset + delta
    local new_end = new_start + #edit.text
    local il1, ic1 = position(new_start)
    local il2, ic2 = position(new_end)
    -- Two deletions that touch, such as the last character of a line and
    -- its line break, undo as one insert. Two inserts at one position are
    -- an overlap for apply_edits. Other edits keep their own undo edit, so
    -- each undo edit changes the text.
    local previous_edit = normalized[i - 1]
    if previous_edit and previous_edit.end_offset == edit.start_offset
    and previous_edit.text == "" and edit.text == "" then
      local previous = inverse_edits[#inverse_edits]
      previous.text = previous.text .. edit.old_text
    else
      inverse_edits[#inverse_edits + 1] = {
        line1 = il1, col1 = ic1, line2 = il2, col2 = ic2, text = edit.old_text,
      }
    end
    transaction.changed_ranges[#transaction.changed_ranges + 1] = {
      old_line1 = edit.line1,
      old_line2 = edit.line2,
      new_line1 = il1,
      new_line2 = il2,
      old_line_count = edit.line2 - edit.line1 + 1,
      new_line_count = il2 - il1 + 1,
      line_delta = (il2 - il1) - (edit.line2 - edit.line1),
    }
    delta = delta + #edit.text - (edit.end_offset - edit.start_offset)
  end

  self.lines = new_lines

  local new_selections
  if opts.selections then
    new_selections = copy_array(opts.selections)
  else
    new_selections = {}
    local by_idx = {}
    for _, edit in ipairs(normalized) do
      if edit.selection then by_idx[edit.idx or edit.order] = edit.selection end
    end
    if next(by_idx) then
      for i = 1, math.max(1, #old_selections / 4) do
        local selection = by_idx[i]
        if selection then
          for j = 1, 4 do new_selections[#new_selections + 1] = selection[j] end
        end
      end
    else
      for i = 1, #old_selections, 4 do
        local l1, c1 = map_position(old_selections[i], old_selections[i + 1])
        local l2, c2 = map_position(old_selections[i + 2], old_selections[i + 3])
        new_selections[#new_selections + 1] = l1
        new_selections[#new_selections + 1] = c1
        new_selections[#new_selections + 1] = l2
        new_selections[#new_selections + 1] = c2
      end
    end
  end
  if #new_selections == 0 then new_selections = { 1, 1, 1, 1 } end
  local state = { selections = new_selections, last_selection = opts.last_selection or old_last_selection }
  sanitize_selection_state(self, state)
  if opts.merge_cursors then merge_state_cursors(state) end
  local selection_target = self.selections
  if type(selection_target) == "table" then
    for i = #selection_target, 1, -1 do selection_target[i] = nil end
    for i = 1, #state.selections do selection_target[i] = state.selections[i] end
    self.selections = selection_target
  else
    self.selections = state.selections
  end
  self.last_selection = state.last_selection
  self.table_cell_selection = nil
  transaction.new_selections = copy_array(self.selections)
  transaction.new_last_selection = self.last_selection
  transaction.selection_changed = true

  transaction.applied = true
  transaction.changed = changed

  if changed then
    local first_line = transaction.changed_ranges[1] and transaction.changed_ranges[1].new_line1 or 1
    local clean_suffix = false
    for _, range in ipairs(transaction.changed_ranges) do
      if range.line_delta ~= 0 then
        clean_suffix = true
        break
      end
    end
    if clean_suffix then
      update_clean_lines(self, first_line, #self.lines)
    else
      for _, range in ipairs(transaction.changed_ranges) do
        update_clean_lines(self, range.new_line1, range.new_line2)
      end
    end
    if self.highlighter.batch_notify then
      self.highlighter:batch_notify(transaction.changed_ranges)
    else
      self.highlighter:soft_reset()
    end
    if clean_suffix then
      self:clear_cache(first_line, #self.lines - first_line)
    else
      for _, range in ipairs(transaction.changed_ranges) do
        self:clear_cache(range.new_line1, range.new_line2 - range.new_line1)
      end
    end
    adjust_registered_selection_states_for_batch(self, map_position, transaction)

    if opts.record_undo ~= false then
      if opts.clear_redo ~= false then self.redo_stack = { idx = 1 } end
      if self:get_change_id() < self.clean_change_id then self.clean_change_id = -1 end
      push_batch_undo(self.undo_stack, time, transaction, old_selections, old_last_selection, transaction.new_selections, transaction.new_last_selection)
    end
    self.text_revision = (self.text_revision or 0) + 1
    if fs.machine then machine_record_due(self) end
    local transaction_started = system.get_time()
    self:on_text_transaction(transaction)
    local transaction_ms = (system.get_time() - transaction_started) * 1000
    if opts.notify ~= false then self:on_text_change(transaction.type, transaction) end
    local after_started = system.get_time()
    self:notify_text_change_listeners("after", { type = transaction.type, kind = "apply_edits", transaction = transaction })
    local after_listener_ms = (system.get_time() - after_started) * 1000
    local total_ms = (system.get_time() - diagnostic_started) * 1000
    if total_ms >= 16 then
      core.log_quiet(
        "Buffer slow batch edit: total=%.1fms before=%.1fms transaction=%.1fms after=%.1fms other=%.1fms type=%s edits=%d lines=%d revision=%d path=%s",
        total_ms, before_listener_ms, transaction_ms, after_listener_ms,
        math.max(0, total_ms - before_listener_ms - transaction_ms - after_listener_ms),
        tostring(transaction.type), #normalized, #self.lines,
        self.text_revision, self:get_name()
      )
    end
    core.log_quiet("Applied batch edit to %s: edits=%d lines=%d", self:get_name(), #normalized, #self.lines)
  else
    sync_unbound_selection_mutation(self)
  end

  perf_time_add("buffer_apply_edits_ms", perf_t)
  return transaction
end


function Buffer:raw_insert(line, col, text, undo_stack, time, restore_observer_state)
  assert(not self:is_loading() and not self.load_error, self.load_error or "file is still loading")
  self.table_cell_selection = nil
  local observer_state = {}
  local observer_transaction = { observer_state = observer_state, restore_observer_state = restore_observer_state }
  observer_transaction.edits = { { line1 = line, col1 = col, line2 = line, col2 = col, text = text } }
  self:notify_text_change_listeners("before", { type = "raw_insert", kind = "raw_insert", line = line, col = col, text = text, transaction = observer_transaction })
  push_selection_undo(self, undo_stack, time)
  local start_offset = position_to_offset(line_offsets_for(self.lines), line, col)
  -- split text into lines and merge with line at insertion point
  local lines = split_lines(text)
  local len = #lines[#lines]
  local before = self.lines[line]:sub(1, col - 1)
  local after = self.lines[line]:sub(col)
  for i = 1, #lines - 1 do
    lines[i] = lines[i] .. "\n"
  end
  lines[1] = before .. lines[1]
  lines[#lines] = lines[#lines] .. after

  -- splice lines into line array
  common.splice(self.lines, line, 1, lines)

  update_clean_lines(self, line, ((line + #lines - 1) == line) and line or #self.lines)

  -- keep cursors where they should be
  local active_state = { selections = self.selections, last_selection = self.last_selection }
  self.__selection_text_adjusting = true
  self:adjust_selection_state_for_insert(active_state, line, col, lines, len)
  self.__selection_text_adjusting = nil
  self.selections = active_state.selections
  self.last_selection = active_state.last_selection
  adjust_registered_selection_states(self, "insert", line, col, lines, len)

  -- push undo
  local line2, col2 = self:position_offset(line, col, #text)
  push_undo(undo_stack, time, "remove", line, col, line2, col2).observer_state = observer_state

  -- update highlighter and assure selection is in bounds
  self.highlighter:insert_notify(line, #lines - 1)
  self:clear_cache(line, #lines - 1)
  self:sanitize_selection()
  self.text_revision = (self.text_revision or 0) + 1
  self:on_text_transaction({
    applied = true,
    changed = true,
    type = "raw_insert",
    observer_state = observer_state,
    restore_observer_state = restore_observer_state,
    edits = {
      {
        line1 = line, col1 = col, line2 = line, col2 = col,
        start_offset = start_offset, end_offset = start_offset,
        text = text, old_text = "",
      },
    },
    changed_ranges = {
      {
        old_line1 = line, old_line2 = line,
        new_line1 = line, new_line2 = line2,
        old_line_count = 1, new_line_count = line2 - line + 1,
        line_delta = line2 - line,
      },
    },
  })
  self:notify_text_change_listeners("after", { type = "raw_insert", kind = "raw_insert", line = line, col = col, text = text, transaction = observer_transaction })
  if self.abs_filename and core.set_recent_file_edited then core.set_recent_file_edited(self.abs_filename) end
end


function Buffer:raw_remove(line1, col1, line2, col2, undo_stack, time, restore_observer_state)
  assert(not self:is_loading() and not self.load_error, self.load_error or "file is still loading")
  self.table_cell_selection = nil
  local observer_state = {}
  local observer_transaction = { observer_state = observer_state, restore_observer_state = restore_observer_state }
  observer_transaction.edits = { { line1 = line1, col1 = col1, line2 = line2, col2 = col2, text = "" } }
  self:notify_text_change_listeners("before", { type = "raw_remove", kind = "raw_remove", line1 = line1, col1 = col1, line2 = line2, col2 = col2, transaction = observer_transaction })
  -- push undo
  local text = self:get_text(line1, col1, line2, col2)
  local old_index = line_offsets_for(self.lines)
  local start_offset = position_to_offset(old_index, line1, col1)
  local end_offset = position_to_offset(old_index, line2, col2)
  push_selection_undo(self, undo_stack, time)
  push_undo(undo_stack, time, "insert", line1, col1, text).observer_state = observer_state

  -- get line content before/after removed text
  local before = self.lines[line1]:sub(1, col1 - 1)
  local after = self.lines[line2]:sub(col2)

  local line_removal = line2 - line1
  local col_removal = col2 - col1

  -- splice line into line array
  common.splice(self.lines, line1, line_removal + 1, { before .. after })

  update_clean_lines(self, line1, line2 == line1 and line2 or #self.lines)

  -- keep selections in correct positions: each pair (line, col)
  -- * remains unchanged if before the deleted text
  -- * is set to (line1, col1) if in the deleted text
  -- * is set to (line1, col - col_removal) if on line2 but out of the deleted text
  -- * is set to (line - line_removal, col) if after line2
  local active_state = { selections = self.selections, last_selection = self.last_selection }
  self.__selection_text_adjusting = true
  self:adjust_selection_state_for_remove(active_state, line1, col1, line2, col2)
  self.__selection_text_adjusting = nil
  self.selections = active_state.selections
  self.last_selection = active_state.last_selection
  adjust_registered_selection_states(self, "remove", line1, col1, line2, col2)

  -- update highlighter and assure selection is in bounds
  self.highlighter:remove_notify(line1, line_removal)
  self:clear_cache(line1, line_removal)
  self:sanitize_selection()
  self.text_revision = (self.text_revision or 0) + 1
  self:on_text_transaction({
    applied = true,
    changed = true,
    type = "raw_remove",
    observer_state = observer_state,
    restore_observer_state = restore_observer_state,
    edits = {
      {
        line1 = line1, col1 = col1, line2 = line2, col2 = col2,
        start_offset = start_offset, end_offset = end_offset,
        text = "", old_text = text,
      },
    },
    changed_ranges = {
      {
        old_line1 = line1, old_line2 = line2,
        new_line1 = line1, new_line2 = line1,
        old_line_count = line2 - line1 + 1, new_line_count = 1,
        line_delta = line1 - line2,
      },
    },
  })
  self:notify_text_change_listeners("after", { type = "raw_remove", kind = "raw_remove", line1 = line1, col1 = col1, line2 = line2, col2 = col2, transaction = observer_transaction })
  if self.abs_filename and core.set_recent_file_edited then core.set_recent_file_edited(self.abs_filename) end
end


function Buffer:insert(line, col, text)
  line, col = self:sanitize_position(line, col)
  return self:apply_edits({
    { line1 = line, col1 = col, line2 = line, col2 = col, text = text },
  }, {
    type = "insert",
    merge_cursors = false,
  })
end


function Buffer:remove(line1, col1, line2, col2)
  line1, col1 = self:sanitize_position(line1, col1)
  line2, col2 = self:sanitize_position(line2, col2)
  line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
  return self:apply_edits({
    { line1 = line1, col1 = col1, line2 = line2, col2 = col2, text = "" },
  }, {
    type = "remove",
    merge_cursors = true,
  })
end


---Revert the last step. Steps that do not merge, such as a reload, revert alone.
---@return string? change_type The type of the last step it reverted, such as "reload"
function Buffer:undo()
  if self:is_loading() or self.load_error then return end
  return pop_undo(self, self.undo_stack, self.redo_stack, false)
end


---Apply the last reverted step again.
---@return string? change_type The type of the last step it applied, such as "reload"
function Buffer:redo()
  if self:is_loading() or self.load_error then return end
  return pop_undo(self, self.redo_stack, self.undo_stack, false)
end

local function plan_normalized_edits(self, edits, opts)
  opts = opts or {}
  local old_lines = self.lines
  local index = edit_offsets(self)
  local normalized = {}
  for _, edit in ipairs(edits) do
    local line1, col1 = sanitize_position_in_lines(old_lines, edit.line1, edit.col1)
    local line2, col2 = sanitize_position_in_lines(old_lines, edit.line2, edit.col2)
    line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
    local text = self:normalize_edit_text(edit.text or "", edit, opts)
    local start_offset = position_to_offset(index, line1, col1)
    local end_offset = position_to_offset(index, line2, col2)
    normalized[#normalized + 1] = {
      line1 = line1, col1 = col1, line2 = line2, col2 = col2,
      text = text, idx = edit.idx,
      start_offset = start_offset, end_offset = end_offset,
    }
  end
  table.sort(normalized, function(a, b)
    if a.start_offset == b.start_offset then return a.end_offset < b.end_offset end
    return a.start_offset < b.start_offset
  end)
  return normalized, index
end

local function final_selections_after_edits(self, normalized, final_by_idx, last_selection, index)
  local position, map_position = edit_position_map(self.lines, normalized, edit_offsets(self, index))
  local final_offsets = {}
  local delta = 0
  local function final_offset_for(target, new_start, edit)
    if target == "start" then return new_start end
    if type(target) == "number" then return new_start + target end
    return new_start + #edit.text
  end
  for _, edit in ipairs(normalized) do
    local new_start = edit.start_offset + delta
    local target = final_by_idx and final_by_idx[edit.idx]
    if type(target) == "table" then
      final_offsets[edit.idx] = {}
      for i, item in ipairs(target) do
        final_offsets[edit.idx][i] = final_offset_for(item, new_start, edit)
      end
    else
      final_offsets[edit.idx] = final_offset_for(target, new_start, edit)
    end
    delta = delta + #edit.text - (edit.end_offset - edit.start_offset)
  end

  local new_selections = {}
  for i = 1, #self.selections, 4 do
    local selection_idx = (i - 1) / 4 + 1
    local final_offset = final_offsets[selection_idx]
    if final_offset then
      local offsets = type(final_offset) == "table" and final_offset or { final_offset }
      for _, offset in ipairs(offsets) do
        local line, col = position(offset)
        new_selections[#new_selections + 1] = line
        new_selections[#new_selections + 1] = col
        new_selections[#new_selections + 1] = line
        new_selections[#new_selections + 1] = col
      end
    else
      local l1, c1 = map_position(self.selections[i], self.selections[i + 1])
      local l2, c2 = map_position(self.selections[i + 2], self.selections[i + 3])
      new_selections[#new_selections + 1] = l1
      new_selections[#new_selections + 1] = c1
      new_selections[#new_selections + 1] = l2
      new_selections[#new_selections + 1] = c2
    end
  end
  return new_selections, last_selection or self.last_selection
end

function Buffer:plan_edits(edits, opts)
  return plan_normalized_edits(self, edits, opts)
end

function Buffer:selections_after_edits(edits, final_by_idx, last_selection, opts)
  opts = opts or {}
  local normalized, index = edits, opts._offset_index
  if not opts.normalized then normalized, index = plan_normalized_edits(self, edits, opts) end
  return final_selections_after_edits(self, normalized, final_by_idx, last_selection, index)
end

local function clip_overlapping_edits_to_later_starts(self, normalized, index)
  if #normalized < 2 then return normalized end
  index = edit_offsets(self, index)
  local clipped = {}
  local next_start
  for i = #normalized, 1, -1 do
    local edit = normalized[i]
    local end_offset = edit.end_offset
    if next_start and edit.start_offset < next_start and end_offset > next_start then
      end_offset = next_start
    end
    if edit.start_offset < end_offset or edit.start_offset == edit.end_offset then
      local line2, col2 = offset_to_position(index, end_offset)
      clipped[#clipped + 1] = {
        line1 = edit.line1,
        col1 = edit.col1,
        line2 = line2,
        col2 = col2,
        text = edit.text,
        idx = edit.idx,
        start_offset = edit.start_offset,
        end_offset = end_offset,
      }
      if not next_start or edit.start_offset < next_start then next_start = edit.start_offset end
    end
  end
  for i = 1, math.floor(#clipped / 2) do
    clipped[i], clipped[#clipped - i + 1] = clipped[#clipped - i + 1], clipped[i]
  end
  return clipped
end

local function selection_ranges_after_edits(self, normalized, ranges_by_idx, last_selection, index)
  local position, map_position = edit_position_map(self.lines, normalized, edit_offsets(self, index))
  local range_offsets = {}
  local delta = 0
  for _, edit in ipairs(normalized) do
    local new_start = edit.start_offset + delta
    local range = ranges_by_idx and ranges_by_idx[edit.idx]
    if range then
      local function range_offset(target)
        if target == "end" then return new_start + #edit.text end
        if type(target) == "number" then return new_start + target end
        return new_start
      end
      local start_offset = range_offset(range[1])
      local end_offset = range_offset(range[2])
      range_offsets[edit.idx] = { start_offset, end_offset }
    end
    delta = delta + #edit.text - (edit.end_offset - edit.start_offset)
  end

  local new_selections = {}
  for i = 1, #self.selections, 4 do
    local selection_idx = (i - 1) / 4 + 1
    local range = range_offsets[selection_idx]
    if range then
      local l1, c1 = position(range[1])
      local l2, c2 = position(range[2])
      new_selections[#new_selections + 1] = l1
      new_selections[#new_selections + 1] = c1
      new_selections[#new_selections + 1] = l2
      new_selections[#new_selections + 1] = c2
    else
      local l1, c1 = map_position(self.selections[i], self.selections[i + 1])
      local l2, c2 = map_position(self.selections[i + 2], self.selections[i + 3])
      new_selections[#new_selections + 1] = l1
      new_selections[#new_selections + 1] = c1
      new_selections[#new_selections + 1] = l2
      new_selections[#new_selections + 1] = c2
    end
  end
  return new_selections, last_selection or self.last_selection
end

function Buffer:selection_ranges_after_edits(edits, ranges_by_idx, last_selection, opts)
  opts = opts or {}
  local normalized, index = edits, opts._offset_index
  if not opts.normalized then normalized, index = plan_normalized_edits(self, edits, opts) end
  return selection_ranges_after_edits(self, normalized, ranges_by_idx, last_selection, index)
end


function Buffer:text_input_by_selection(text_by_idx, idx, opts)
  opts = opts or {}
  local edits = {}
  local final_by_idx = {}
  for sidx, line1, col1, line2, col2 in self:get_selections(true, idx or true) do
    -- A function can also return an earlier column on line1 where the edit starts.
    local text, start_col
    if type(text_by_idx) == "function" then
      text, start_col = text_by_idx(sidx, line1, col1, line2, col2)
    else
      text = text_by_idx[sidx]
    end
    text = tostring(text or "")
    local edit_line1, edit_col1, edit_line2, edit_col2 = line1, col1, line2, col2
    if type(start_col) == "number" and start_col < col1 then edit_col1 = start_col end

    if opts.overwrite ~= false
    and self.overwrite
    and (line1 == line2 and col1 == col2)
    and col1 < #self:get_utf8_line(line1)
    and text:ulen(nil, nil, true) == 1 then
      edit_line2, edit_col2 = translate.next_char(self, line1, col1)
    end

    edits[#edits + 1] = {
      line1 = edit_line1, col1 = edit_col1, line2 = edit_line2, col2 = edit_col2,
      text = text, idx = sidx,
    }
    final_by_idx[sidx] = "end"
  end
  if #edits == 0 then return end
  local normalized, index = self:plan_edits(edits, opts)
  normalized = clip_overlapping_edits_to_later_starts(self, normalized, index)
  if #normalized == 0 then return end
  local clipped_edits = {}
  local clipped_final_by_idx = {}
  for _, edit in ipairs(normalized) do
    clipped_edits[#clipped_edits + 1] = {
      line1 = edit.line1,
      col1 = edit.col1,
      line2 = edit.line2,
      col2 = edit.col2,
      text = edit.text,
      idx = edit.idx,
    }
    clipped_final_by_idx[edit.idx] = final_by_idx[edit.idx]
  end
  local new_selections, new_last_selection = self:selections_after_edits(normalized, clipped_final_by_idx, self.last_selection, {
    normalized = true, _offset_index = index,
  })
  local result = self:apply_edits(clipped_edits, {
    type = opts.type or "insert",
    selections = new_selections,
    last_selection = new_last_selection,
    merge_cursors = opts.merge_cursors or false,
    _offset_index = index,
  })
  linewrapping.notify_buffer_text_input(self, result)
  return result
end

function Buffer:text_input(text, idx)
  text = tostring(text or "")
  return self:text_input_by_selection(function() return text end, idx, { type = "insert" })
end


function Buffer:ime_text_editing_by_selection(text_for_selection, idx)
  assert(type(text_for_selection) == "function", "IME text provider must be a function")
  local edits = {}
  local ranges_by_idx = {}
  for sidx, line1, col1, line2, col2 in self:get_selections(true, idx or true) do
    edits[#edits + 1] = {
      line1 = line1, col1 = col1, line2 = line2, col2 = col2,
      text = tostring(text_for_selection(sidx, line1, col1, line2, col2) or ""),
      idx = sidx,
    }
    ranges_by_idx[sidx] = { "end", "start" }
  end
  if #edits == 0 then return end
  local normalized, index = self:plan_edits(edits)
  local selections, last_selection = selection_ranges_after_edits(self, normalized, ranges_by_idx, self.last_selection, index)
  return self:apply_edits(edits, {
    type = "insert",
    selections = selections,
    last_selection = last_selection,
    merge_cursors = false,
    _offset_index = index,
  })
end


function Buffer:ime_text_editing(text, start, length, idx)
  text = tostring(text or "")
  return self:ime_text_editing_by_selection(function() return text end, idx)
end


function Buffer:replace_cursor(idx, line1, col1, line2, col2, fn)
  local old_text = self:get_text(line1, col1, line2, col2)
  local new_text, res = fn(old_text)
  if old_text ~= new_text then
    new_text = tostring(new_text or "")
    local edit = { line1 = line1, col1 = col1, line2 = line2, col2 = col2, text = new_text, idx = idx }
    local selections, last_selection
    if idx and line1 == line2 and col1 == col2 then
      local normalized = self:plan_edits({ edit })
      selections, last_selection = selection_ranges_after_edits(self, normalized, { [idx] = { "start", "end" } }, self.last_selection)
    end
    self:apply_edits({ edit }, {
      type = "replace",
      selections = selections,
      last_selection = last_selection,
      merge_cursors = false,
    })
  end
  return res
end

function Buffer:replace(fn)
  local has_selection, results, edits, final_by_idx = false, { }, {}, {}
  for idx, line1, col1, line2, col2 in self:get_selections(true) do
    if line1 ~= line2 or col1 ~= col2 then
      local old_text = self:get_text(line1, col1, line2, col2)
      local new_text, res = fn(old_text)
      results[idx] = res
      if old_text ~= new_text then
        edits[#edits + 1] = { line1 = line1, col1 = col1, line2 = line2, col2 = col2, text = new_text, idx = idx }
        final_by_idx[idx] = "start"
      end
      has_selection = true
    end
  end
  if not has_selection then
    self:set_selection(table.unpack(self.selections))
    local line1, col1, line2, col2 = 1, 1, #self.lines, #self.lines[#self.lines]
    local old_text = self:get_text(line1, col1, line2, col2)
    local new_text, res = fn(old_text)
    results[1] = res
    if old_text ~= new_text then
      edits[#edits + 1] = { line1 = line1, col1 = col1, line2 = line2, col2 = col2, text = new_text, idx = 1 }
    end
  end
  if #edits > 0 then
    local normalized = self:plan_edits(edits)
    local selections, last_selection
    if next(final_by_idx) then
      selections, last_selection = self:selections_after_edits(normalized, final_by_idx, self.last_selection, { normalized = true })
    end
    self:apply_edits(edits, {
      type = "replace",
      selections = selections,
      last_selection = last_selection,
      merge_cursors = true,
    })
  end
  return results
end


function Buffer:delete_to_cursor(idx, ...)
  local edits = {}
  local final_positions = {}
  for sidx, line1, col1, line2, col2 in self:get_selections(true, idx) do
    local start_line, start_col, end_line, end_col = line1, col1, line2, col2
    if line1 == line2 and col1 == col2 then
      local l2, c2 = self:position_offset(line1, col1, ...)
      start_line, start_col, end_line, end_col = sort_positions(line1, col1, l2, c2)
    end
    edits[#edits + 1] = {
      line1 = start_line, col1 = start_col, line2 = end_line, col2 = end_col,
      text = "", idx = sidx,
    }
    final_positions[sidx] = { start_line, start_col }
  end
  if #edits == 0 then return end
  local normalized = self:plan_edits(edits)
  local changed_edits = {}
  local changed_final_by_idx = {}
  for _, edit in ipairs(normalized) do
    if edit.start_offset ~= edit.end_offset then
      -- Distinct carets can delete the same text, for example to a line's
      -- start. Delete the union once. Other carets map into that removal.
      local previous = changed_edits[#changed_edits]
      if previous and edit.start_offset <= previous.end_offset then
        if edit.end_offset > previous.end_offset then
          previous.end_offset = edit.end_offset
          previous.line2, previous.col2 = edit.line2, edit.col2
        end
      else
        changed_edits[#changed_edits + 1] = edit
        changed_final_by_idx[edit.idx] = "start"
      end
    end
  end
  local new_selections
  if #changed_edits > 0 then
    new_selections = self:selections_after_edits(changed_edits, changed_final_by_idx, self.last_selection, { normalized = true })
  else
    new_selections = copy_array(self.selections)
    for sidx, pos in pairs(final_positions) do
      local i = (sidx - 1) * 4 + 1
      new_selections[i], new_selections[i + 1], new_selections[i + 2], new_selections[i + 3] = pos[1], pos[2], pos[1], pos[2]
    end
  end
  local tx = self:apply_edits(changed_edits, {
    type = "remove",
    selections = new_selections,
    last_selection = self.last_selection,
    merge_cursors = true,
  })
  if not (tx and tx.changed) then
    self.selections = new_selections
    self:merge_cursors(idx)
  end
  return tx
end
function Buffer:delete_to(...) return self:delete_to_cursor(nil, ...) end

function Buffer:move_to_cursor(idx, ...)
  for sidx, line, col in self:get_selections(false, idx) do
    self:set_selections(sidx, self:position_offset(line, col, ...))
  end
  self:merge_cursors(idx)
end
function Buffer:move_to(...) return self:move_to_cursor(nil, ...) end


function Buffer:select_to_cursor(idx, ...)
  for sidx, line, col, line2, col2 in self:get_selections(false, idx) do
    line, col = self:position_offset(line, col, ...)
    self:set_selections(sidx, line, col, line2, col2)
  end
  self:merge_cursors(idx)
end
function Buffer:select_to(...) return self:select_to_cursor(nil, ...) end


function Buffer:get_indent_string(col)
  local indent_type, indent_size = self:get_indent_info()
  if indent_type == "hard" then
    return "\t", "\t"
  end
  return string.rep(" ", indent_size),
    string.rep(" ", indent_size - ((col-1) % indent_size))
end

-- returns the size of the original indent, and the indent
-- in your config format, rounded either up or down
function Buffer:get_line_indent(line, rnd_up)
  local _, e = line:find("^[ \t]+")
  local indent_type, indent_size = self:get_indent_info()
  local soft_tab = string.rep(" ", indent_size)
  if indent_type == "hard" then
    local indent = e and line:sub(1, e):gsub(soft_tab, "\t") or ""
    return e, indent:gsub(" +", rnd_up and "\t" or "")
  else
    local indent = e and line:sub(1, e):gsub("\t", soft_tab) or ""
    local number = #indent / #soft_tab
    return e, indent:sub(1,
      (rnd_up and math.ceil(number) or math.floor(number))*#soft_tab)
  end
end

-- un/indents text; behaviour varies based on selection and un/indent.
-- * if there's a selection, it will stay static around the
--   text for both indenting and unindenting.
-- * if you are in the beginning whitespace of a line, and are indenting, the
--   cursor will insert the exactly appropriate amount of spaces, and jump the
--   cursor to the beginning of first non whitespace characters
-- * if you are not in the beginning whitespace of a line, and you indent, it
--   inserts the appropriate whitespace, as if you typed them normally.
-- * if you are unindenting, the cursor will jump to the start of the line,
--   and remove the appropriate amount of spaces (or a tab).
-- Commands share indented_lines across selections to change each line once.
-- Tabs inserted inside text still act at each caret.
function Buffer:indent_text(unindent, line1, col1, line2, col2, indented_lines)
  local _, se = self.lines[line1]:find("^[ \t]+")
  local text, text_stop = self:get_indent_string(
    unindent and (se and se + 1 or 1) or col1
  )
  local in_beginning_whitespace = col1 == 1 or (se and col1 <= se + 1)
  local has_selection = line1 ~= line2 or col1 ~= col2
  if unindent or has_selection or in_beginning_whitespace then
    local line1_delta, line2_delta = 0, 0
    local edits = {}
    for line = line1, line2 do
      if (not indented_lines or not indented_lines[line])
        and (not has_selection or #self.lines[line] > 1)
      then -- don't indent empty lines in a selection
        if indented_lines then indented_lines[line] = true end
        local e, rnded = self:get_line_indent(self.lines[line], unindent)
        local removed = e or 0
        local replacement = unindent and rnded:sub(
          1, #rnded - (#text - (#text == #text_stop and 0 or #text_stop))
        ) or rnded .. text
        edits[#edits + 1] = {
          line1 = line,
          col1 = 1,
          line2 = line,
          col2 = removed + 1,
          text = replacement,
        }
        local delta = #replacement - removed
        if line == line1 then line1_delta = delta end
        if line == line2 then line2_delta = delta end
      end
    end
    if #edits > 0 then
      self:apply_edits(edits, {
        type = unindent and "remove" or "insert",
        merge_cursors = false,
      })
    end
    if (unindent or in_beginning_whitespace) and not has_selection then
      local start_cursor = (se and se + 1 or 1) + line1_delta or #(self.lines[line1])
      return line1, start_cursor, line2, start_cursor
    end
    return line1, col1 + line1_delta, line2, col2 + line2_delta
  end
  self:insert(line1, col1, text_stop)
  return line1, col1 + #text_stop, line1, col1 + #text_stop
end

local text_transaction_handlers = {}

local function metadata_listeners(buffer)
  buffer.metadata_listeners = buffer.metadata_listeners or {}
  return buffer.metadata_listeners
end

---Register a per-buffer filename/syntax/lifecycle observer.
---@param id string
---@param listener function
function Buffer:add_metadata_listener(id, listener)
  assert(type(id) == "string" and id ~= "", "metadata listener id must be a non-empty string")
  assert(type(listener) == "function", "metadata listener must be a function")
  metadata_listeners(self)[id] = listener
end

function Buffer:remove_metadata_listener(id)
  if not self.metadata_listeners or not self.metadata_listeners[id] then return false end
  self.metadata_listeners[id] = nil
  return true
end

function Buffer:notify_metadata_listeners(event)
  local listeners = self.metadata_listeners
  if not listeners then return end
  for id, listener in pairs(listeners) do
    local ok, err = pcall(listener, self, event or {})
    if not ok and core and core.log_quiet then
      core.log_quiet(
        "Buffer metadata listener %s failed for %s: %s",
        tostring(id), self:get_name(), tostring(err)
      )
    end
  end
end

local function text_change_listeners(buffer)
  buffer.text_change_listeners = buffer.text_change_listeners or {}
  return buffer.text_change_listeners
end

---Register a per-buffer text change observer.
---Listeners may be functions, or tables with before_change/after_change callbacks.
---@param id string
---@param listener function|table
function Buffer:add_text_change_listener(id, listener)
  assert(type(id) == "string" and id ~= "", "text change listener id must be a non-empty string")
  assert(type(listener) == "function" or type(listener) == "table", "text change listener must be a function or table")
  text_change_listeners(self)[id] = listener
end

function Buffer:remove_text_change_listener(id)
  if not self.text_change_listeners or not self.text_change_listeners[id] then return false end
  self.text_change_listeners[id] = nil
  return true
end

function Buffer:notify_text_change_listeners(phase, change)
  local listeners = self.text_change_listeners
  if not listeners then return end
  for id, listener in pairs(listeners) do
    local fn = type(listener) == "function" and listener or listener[phase == "before" and "before_change" or "after_change"]
    if fn then
      local started = system.get_time()
      local ok, err = pcall(fn, self, change or {})
      local elapsed = (system.get_time() - started) * 1000
      if elapsed >= 8 then
        core.log_quiet(
          "Buffer slow text listener: id=%s phase=%s elapsed=%.1fms revision=%d path=%s",
          tostring(id), phase, elapsed, self.text_revision, self:get_name()
        )
      end
      if not ok and core and core.log_quiet then
        core.log_quiet("Buffer text change listener %s failed for %s: %s", tostring(id), self:get_name(), tostring(err))
      end
    end
  end
end

---Register a batch-aware buffer transaction observer.
---Handlers are called from Buffer:on_text_transaction after text has been applied.
---Call handlers in registration order. Replacing a handler keeps its position.
---@param id string
---@param fn function
function Buffer.register_text_transaction_handler(id, fn)
  assert(type(id) == "string" and id ~= "", "text transaction handler id must be a non-empty string")
  assert(type(fn) == "function", "text transaction handler must be a function")
  for _, entry in ipairs(text_transaction_handlers) do
    if entry.id == id then
      entry.fn = fn
      return
    end
  end
  text_transaction_handlers[#text_transaction_handlers + 1] = { id = id, fn = fn }
end

function Buffer.unregister_text_transaction_handler(id)
  for index, entry in ipairs(text_transaction_handlers) do
    if entry.id == id then
      table.remove(text_transaction_handlers, index)
      return
    end
  end
end

-- Internal transaction hook for batch-aware buffer change observers.
function Buffer:on_text_transaction(transaction)
  for _, entry in ipairs(text_transaction_handlers) do
    local id, handler = entry.id, entry.fn
    local started = system.get_time()
    local ok, err = pcall(handler, self, transaction)
    local elapsed = (system.get_time() - started) * 1000
    if elapsed >= 8 then
      core.log_quiet("Buffer slow transaction handler: id=%s elapsed=%.1fms revision=%d path=%s", tostring(id), elapsed, self.text_revision, self:get_name())
    end
    if not ok and core and core.log_quiet then
      core.log_quiet("Buffer text transaction handler %s failed for %s: %s", tostring(id), self:get_name(), tostring(err))
    end
  end
  local started = system.get_time()
  language_mode.on_text_transaction(self, transaction)
  local elapsed = (system.get_time() - started) * 1000
  if elapsed >= 8 then
    core.log_quiet("Buffer slow language transaction: elapsed=%.1fms revision=%d path=%s", elapsed, self.text_revision, self:get_name())
  end
end

-- For plugins to add custom actions of buffer change
function Buffer:on_text_change(type, transaction)
end

-- For plugins to get notified when a buffer is closed
function Buffer:on_close()
  -- A dirty Buffer closes only after the user discards its text. A crash does not get here.
  self.machine_closed, records_due[self] = true, nil
  if self.abs_filename then forget_machine_record(self.abs_filename) end
  self:cancel_load()
  cancel_pending_save(self)
  language_mode.cancel_content_detection(self)
  self:notify_metadata_listeners({
    kind = "close",
    reason = "buffer-close",
    old = metadata_snapshot(self),
  })
  self.metadata_listeners = nil
  linewrapping.notify_buffer_close(self)
  -- this shouldn't be needed but we do it to better hint the gc to collect
  self.highlighter.buffer = nil
  self.highlighter.lines = nil

  core.log_quiet("Closed buffer \"%s\"", self:get_name())
end

---Get the lua pattern used to match symbols taking into account current subsyntax.
---@return string
function Buffer:get_symbol_pattern()
  local line = self:get_selection(true)
  local current_syntax = self.syntax
  if current_syntax and line > 1 then
    local state = self.highlighter:get_line(line - 1).state
    if state then
      local syntaxes = tokenizer.extract_subsyntaxes(current_syntax, state)
      for _, s in pairs(syntaxes) do
        if s.symbol_pattern then
          current_syntax = s
          break
        end
      end
    end
  end
  return (current_syntax and current_syntax.symbol_pattern)
    and current_syntax.symbol_pattern or config.symbol_pattern
end

---Get a string of characters not belonging to a word taking into account
---current subsyntax.
---
---Note: when setting `symbol` param to true the characters property
---`symbol_non_word_chars` will be searched, if false `non_word_chars`. In both
---cases will fallback to `config.non_word_chars` when not found.
---@param symbol boolean Indicates if non word characters are for a symbol
---@return string
function Buffer:get_non_word_chars(symbol)
  local non_word_chars = symbol and "symbol_non_word_chars" or "non_word_chars"
  local line = self:get_selection(true)
  local current_syntax = self.syntax
  if current_syntax and line > 1 then
    local state = self.highlighter:get_line(line - 1).state
    if state then
      local syntaxes = tokenizer.extract_subsyntaxes(current_syntax, state)
      for _, s in pairs(syntaxes) do
        if s[non_word_chars] then
          current_syntax = s
          break
        end
      end
    end
  end
  return (current_syntax and current_syntax[non_word_chars])
    and current_syntax[non_word_chars] or config.non_word_chars
end


function Buffer:add_search_selection(line1, col1, line2, col2)
  line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
  local idx = string.format("%d:%d-%d:%d", line1, col1, line2, col2)
  self.search_selections[idx] = true
end

function Buffer:is_search_selection(line1, col1, line2, col2)
  line1, col1, line2, col2 = sort_positions(line1, col1, line2, col2)
  local idx = string.format("%d:%d-%d:%d", line1, col1, line2, col2)
  if self.search_selections[idx] then return true end
  return false
end

function Buffer:clear_search_selections()
  self.search_selections = {}
end


return Buffer
