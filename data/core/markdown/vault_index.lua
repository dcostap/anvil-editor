local core = require "core"
local common = require "core.common"
local config = require "core.config"
local fs = require "core.fs"
local json = require "core.json"
local anchors = require "core.markdown.anchors"
local links = require "core.markdown.links"
local parser = require "core.markdown.parser"
local worker_pool = require "core.worker_pool"
local project_files = require "core.project_files"

local vault_index = {}

local function cooperative_yield(wait)
  local yieldable = coroutine.isyieldable and coroutine.isyieldable()
    or not coroutine.isyieldable and coroutine.running() ~= nil
  if yieldable then coroutine.yield(wait or 0) end
end

local MARKDOWN_EXTENSION_LIST = { "md", "markdown", "mdown" }
local MARKDOWN_EXTENSIONS = {}
for _, ext in ipairs(MARKDOWN_EXTENSION_LIST) do MARKDOWN_EXTENSIONS[ext] = true end

local MAX_COOPERATIVE_NOTE_BYTES = 512 * 1024
local DOC_UPDATE_DEBOUNCE_SECONDS = 0.03

local ATTACHMENT_EXTENSIONS = {
  ["3gp"] = true,
  avif = true,
  base = true,
  bmp = true,
  canvas = true,
  gif = true,
  jpeg = true,
  jpg = true,
  m4a = true,
  mkv = true,
  png = true,
  svg = true,
  webp = true,
  mp3 = true,
  wav = true,
  flac = true,
  ogg = true,
  mp4 = true,
  webm = true,
  mov = true,
  ogv = true,
  pdf = true,
}

local indexes_by_root = {}
local link_path_policies = {}
local pending_renames = {}
local buffer_hooks_installed = false

local function trim(text)
  text = text or ""
  local first = text:find("%S")
  if not first then return "" end
  local _, last = text:find("^.*%S")
  return text:sub(first, last)
end

local function extension(path)
  return (path or ""):match("%.([^.\\/]+)$") and (path or ""):match("%.([^.\\/]+)$"):lower() or nil
end

local function strip_markdown_extension(path)
  return (path:gsub("%.md$", ""):gsub("%.markdown$", ""):gsub("%.mdown$", ""))
end

local function strip_target_fragment(target)
  return (target or ""):match("^[^#?]+") or (target or "")
end

local function path_key(path)
  return common.path_compare_key(common.normalize_path(path))
end

local function display_path(path)
  return (path or ""):gsub("[/\\]", "/")
end

local function display_basename(path)
  return display_path(path):match("[^/]+$") or path
end

local function join_path(a, b)
  if not a or a == "" then return b end
  if a:sub(-1) == PATHSEP then return a .. b end
  return a .. PATHSEP .. b
end

local function absolute_path(path)
  return path and (system.absolute_path(path) or common.normalize_path(path))
end

local function file_exists(path)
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

local function is_markdown(path)
  return MARKDOWN_EXTENSIONS[extension(path) or ""] == true
end

local function name_key(path)
  return display_basename(path):lower()
end

local function is_attachment(path)
  return ATTACHMENT_EXTENSIONS[extension(path) or ""] == true
end

local function read_obsidian_app_settings(root)
  local path = join_path(join_path(root, ".obsidian"), "app.json")
  local text = read_file(path)
  if not text then return {} end
  local ok, decoded, decode_err = pcall(json.decode, text)
  if not ok or type(decoded) ~= "table" then
    core.log_quiet("Markdown ignored malformed Obsidian app settings in %s: %s",
      path, tostring(ok and decode_err or decoded))
    return {}
  end
  return decoded
end

local function add_to_multi(map, key, value)
  if not key or key == "" then return end
  local item = map[key]
  if not item then
    map[key] = value
  elseif item == value then
    return
  elseif item[1] then
    for _, existing in ipairs(item) do
      if existing == value then return end
    end
    item[#item + 1] = value
  else
    map[key] = { item, value }
  end
end

local function remove_from_multi(map, key, value)
  local item = map[key]
  if not item then return end
  if item == value then
    map[key] = nil
  elseif item[1] then
    for i = #item, 1, -1 do
      if item[i] == value then table.remove(item, i) end
    end
    if #item == 0 then
      map[key] = nil
    elseif #item == 1 then
      map[key] = item[1]
    end
  end
end

local OBSIDIAN_LINK_FORMATS = {
  shortest = "shortest_unique",
  relative = "relative",
  absolute = "root",
}

local Index = {}
Index.__index = Index

function Index:new(root)
  local index = setmetatable({
    root = common.normalize_path(root),
    generation = 0,
    status = "cold",
    reason = "not indexed",
    rebuild_serial = 0,
    listeners = {},
    notes_by_abs = {},
    attachments_by_abs = {},
    files_by_name = {},
    buffer_listeners = setmetatable({}, { __mode = "k" }),
    buffer_overlays = setmetatable({}, { __mode = "k" }),
    buffer_overlay_jobs = setmetatable({}, { __mode = "k" }),
    consumers = {},
    watcher = nil,
    watcher_serial = 0,
    buffer_update_serials = setmetatable({}, { __mode = "k" }),
    buffer_overlay_serials = setmetatable({}, { __mode = "k" }),
    -- Overlay requests share one counter, so a request from before an
    -- untrack never matches a request made after the Buffer is tracked again.
    buffer_overlay_serial = 0,
    watcher_mode = "stopped",
    diagnostics = {
      buffer_updates = 0,
      buffer_updates_coalesced = 0,
      last_rebuild = nil,
    },
    removed_paths = {},
    dirty_manifest_scopes = {},
  }, self)
  index:refresh_obsidian_settings()
  return index
end

---Returns true when the attachment classification changed.
function Index:refresh_obsidian_settings()
  local settings = read_obsidian_app_settings(self.root)
  local show_unsupported_files = settings.showUnsupportedFiles == true
  local changed = self.show_unsupported_files ~= nil and show_unsupported_files ~= self.show_unsupported_files
  self.show_unsupported_files = show_unsupported_files
  self.link_path_policy = link_path_policies[path_key(self.root)]
    or OBSIDIAN_LINK_FORMATS[settings.newLinkFormat]
    or config.markdown_live_link_path_policy or "shortest_unique"
  return changed
end

function Index:is_attachment(path)
  return is_attachment(path) or (self.show_unsupported_files and not is_markdown(path))
end

function Index:add_listener(id, fn)
  assert(type(id) == "string" and id ~= "", "Markdown index listener id is required")
  assert(type(fn) == "function", "Markdown index listener must be a function")
  self.listeners[id] = fn
end

function Index:remove_listener(id)
  if not self.listeners[id] then return false end
  self.listeners[id] = nil
  return true
end

function Index:notify(reason, detail)
  for id, fn in pairs(self.listeners) do
    local ok, err = pcall(fn, self, reason, detail)
    if not ok then core.log_quiet("Markdown index listener %s failed: %s", id, tostring(err)) end
  end
end

function Index:relative_path(path)
  return display_path(common.relative_path(self.root, common.normalize_path(path)))
end

function Index:clear()
  self.notes_by_abs = {}
  self.attachments_by_abs = {}
  self.files_by_name = {}
end

-- A link reaches a heading by its text or path, and a block by its ID.
-- Lines and the note's own links do not change where links resolve.
local function subtarget_signature(entry)
  if not entry then return nil end
  if not entry.subtarget_signature then
    local parts = {}
    for _, heading in ipairs(entry.headings or {}) do
      parts[#parts + 1] = tostring(heading.path_text or heading.text)
    end
    for _, block in ipairs(entry.blocks or {}) do parts[#parts + 1] = "^" .. tostring(block.id) end
    entry.subtarget_signature = table.concat(parts, "\0")
  end
  return entry.subtarget_signature
end

local function release_vault_snapshot(snapshot)
  if not snapshot then return end
  local pool = worker_pool.current_system()
  if not pool then snapshot:close(); return end
  local handle = pool:submit {
    kind = "markdown-vault-snapshot-release",
    priority = "background",
    native = true,
    native_kind = "markdown_vault_snapshot_release",
    native_payload = { release_markdown_vault_snapshot = snapshot },
  }
  snapshot:close()
  if not handle then
    core.log_quiet("Markdown vault snapshot release fell back to the current thread")
  end
end

function Index:note(path)
  if type(path) ~= "string" or path == "" then return nil end
  local absolute = common.is_absolute_path(path) and path or join_path(self.root, path)
  absolute = common.normalize_path(absolute)
  if self.removed_paths[path_key(absolute)] then return nil end
  local overlay = self.notes_by_abs[path_key(absolute)]
  if overlay then return overlay end
  return self.disk_snapshot and self.disk_snapshot:note(absolute) or nil
end

function Index:attachment(path)
  if type(path) ~= "string" or path == "" then return nil end
  local absolute = common.is_absolute_path(path) and path or join_path(self.root, path)
  absolute = common.normalize_path(absolute)
  if self.removed_paths[path_key(absolute)] then return nil end
  return self.attachments_by_abs[path_key(absolute)]
    or (self.disk_snapshot and self.disk_snapshot:attachment(absolute))
end

function Index:remove_path_entry(path)
  local key = path_key(path)
  local entry = self.notes_by_abs[key] or self.attachments_by_abs[key]
  if entry then
    remove_from_multi(self.files_by_name, name_key(entry.rel_path), entry)
  end
  self.notes_by_abs[key] = nil
  self.attachments_by_abs[key] = nil
  return entry
end

function Index:add_note_entry(entry)
  self:remove_path_entry(entry.abs_path)
  self.notes_by_abs[path_key(entry.abs_path)] = entry
  add_to_multi(self.files_by_name, name_key(entry.rel_path), entry)
end

function Index:add_attachment_entry(entry)
  self:remove_path_entry(entry.abs_path)
  self.attachments_by_abs[path_key(entry.abs_path)] = entry
  add_to_multi(self.files_by_name, name_key(entry.rel_path), entry)
end

function Index:remove_path(path)
  if type(path) ~= "string" or path == "" then return false end
  path = common.normalize_path(common.is_absolute_path(path) and path or join_path(self.root, path))
  local existing = self:note(path) or self:attachment(path)
  local removed = self:remove_path_entry(path)
  if existing then
    self.removed_paths[path_key(path)] = { path = common.normalize_path(path), serial = self.rebuild_serial }
  end
  self.dirty_manifest_scopes[path_key(path)] = common.normalize_path(path)
  if removed or existing then
    self.generation = self.generation + 1
    self:notify("path-removed", path)
    return true
  end
  return false
end

function Index:rebuild(reason, opts)
  opts = opts or {}
  self:rebuild_async(reason or "manual")
  while self.status == "indexing" or self.manifest_job or self.vault_job or self.pending_manifest_reason do
    coroutine.yield(0.001)
  end
  if opts.skip_path and self.status == "ready" then self:remove_path_entry(opts.skip_path) end
  return self
end

function Index:reconcile_dir(dir, reason, opts)
  opts = opts or {}
  local ok, normalized = pcall(common.normalize_path, dir)
  if not ok or not normalized or (
    path_key(normalized) ~= path_key(self.root)
    and not common.path_belongs_to(normalized, self.root)
  ) then return false end
  self.dirty_manifest_scopes[path_key(normalized)] = normalized
  if not opts.project_files_refreshed then
    local reconciled, reconcile_error = project_files.reconcile(self.root, { [normalized] = true })
    if not reconciled then
      core.log_quiet("Markdown index Project file reconciliation failed for %s: %s",
        tostring(normalized), tostring(reconcile_error))
    end
  end
  if opts.cooperative then
    self:rebuild_async(reason or "watch", {
      project_files_refreshed = opts.project_files_refreshed == true,
    })
  else self:rebuild(reason or "filesystem-reconcile") end
  return true
end

function Index:start_watcher()
  if self.watcher then return false end
  self.watcher = true
  self.watcher_mode = "shared"
  self.watcher_serial = self.watcher_serial + 1
  local serial = self.watcher_serial
  project_files.subscribe(self.root, self, function(paths, event)
    if not self.watcher or self.watcher_serial ~= serial then return end
    local file_info = event and event.file_info
    if not file_info then
      local err
      file_info, err = project_files.stat_paths(paths)
      if not file_info then
        core.log_quiet("Markdown watcher metadata failed for %s: %s", self.root, tostring(err))
        return
      end
    end
    local changed = false
    for key, value in pairs(paths or {}) do
      local path = type(key) == "number" and value or key
      path = path and common.normalize_path(path)
      if path then
        local name = common.basename(path)
        local parent = common.dirname(path)
        local ignore_rule = name == ".gitignore" or name == ".ignore" or name == ".rgignore"
          or (name == "exclude" and common.basename(parent) == "info"
            and common.basename(common.dirname(parent)) == ".git")
        local info = file_info[path]
        local included = project_files.contains(self.root, path, info and info.type or "file") == true
        local indexed = self:note(path) or self:attachment(path)
        if ignore_rule then
          self.dirty_manifest_scopes[path_key(self.root)] = self.root
          changed = true
        elseif not info and indexed then
          self:remove_path(path)
          changed = true
        elseif included and info and (info.type == "file" or info.type == "dir") then
          self.dirty_manifest_scopes[path_key(path)] = path
          changed = true
        end
      end
      coroutine.yield(0)
    end
    if event and event.error then
      core.log_quiet("Markdown index shared watcher reconciliation failed for %s: %s",
        tostring(self.root), tostring(event.error))
    end
    if changed then
      self:rebuild_async("watch", { project_files_refreshed = true, file_info = file_info })
    end
  end)
  core.log_quiet("Markdown index subscribed to Project file changes for %s", self.root)
  return true
end

function Index:stop_watcher()
  if not self.watcher then return false end
  self.watcher = nil
  self.watcher_serial = self.watcher_serial + 1
  project_files.unsubscribe(self.root, self)
  self.watcher_mode = "stopped"
  core.log_quiet("Markdown index unsubscribed from Project file changes for %s", self.root)
  return true
end

function Index:acquire(id)
  if self.consumers[id] then return false end
  self.consumers[id] = true
  self:start_watcher()
  return true
end

function Index:release(id)
  if not self.consumers[id] then return false end
  self.consumers[id] = nil
  if not next(self.consumers) then
    self:stop_watcher()
    if not next(self.buffer_listeners) and (self.manifest_job or self.vault_job) then
      self.rebuild_serial = self.rebuild_serial + 1
      local pool = worker_pool.current_system()
      if pool then
        if self.manifest_job then pool:cancel(self.manifest_job) end
        if self.vault_job then pool:cancel(self.vault_job) end
      end
      self.manifest_job, self.vault_job, self.pending_manifest_reason = nil, nil, nil
      self.status, self.reason = self.disk_snapshot and "ready" or "cold", "no active consumers"
      core.log_quiet("Markdown vault cancelled inactive rebuild: root=%s generation=%d", self.root, self.rebuild_serial)
    end
  end
  return true
end

function Index:ensure(reason)
  if self.status == "ready" then return true end
  if self.status == "indexing" then return false end
  return self:rebuild_async(reason or "first-use")
end

---Whether link resolution can use a published vault snapshot.
---The previous snapshot remains valid while its replacement is indexing.
function Index:can_resolve()
  return self.status == "ready" or self.disk_snapshot ~= nil
end

function Index:rebuild_async(reason, opts)
  opts = opts or {}
  local started_at = system.get_time()
  local rebuild_reason = reason or "async-rebuild"
  local project_files_refreshed = opts.project_files_refreshed == true
  if self.manifest_job or self.vault_job then
    self.pending_manifest_reason = rebuild_reason
    if self.pending_manifest_project_files_refreshed == nil then
      self.pending_manifest_project_files_refreshed = project_files_refreshed
    else
      self.pending_manifest_project_files_refreshed =
        self.pending_manifest_project_files_refreshed and project_files_refreshed
    end
    core.log_quiet("Markdown vault index coalesced native manifest request: root=%s reason=%s",
      self.root, rebuild_reason)
    return false
  end
  local classification_changed = self:refresh_obsidian_settings()
  local dirty_scopes = self.dirty_manifest_scopes
  self.dirty_manifest_scopes = {}
  self.manifest_job = {}
  local file_info
  self.rebuild_serial = self.rebuild_serial + 1
  local serial = self.rebuild_serial
  self.status, self.reason = "indexing", rebuild_reason
  self:notify("indexing")
  core.log_quiet(
    "Markdown vault index scheduled native manifest: root=%s generation=%d reason=%s",
    self.root, serial,
    rebuild_reason
  )

  local function submit_scan_paths(scan_paths, previous_manifest, remove_paths)
  remove_paths = remove_paths or {}
  if classification_changed then
    core.log_quiet("Markdown vault attachment policy changed; forcing a full manifest rebuild: root=%s", self.root)
  end

  local pool = worker_pool.system()
  local function finish_error(message)
    if serial ~= self.rebuild_serial then return end
    for _, path in ipairs(scan_paths) do self.dirty_manifest_scopes[path_key(path)] = path end
    for _, path in ipairs(remove_paths) do self.dirty_manifest_scopes[path_key(path)] = path end
    self.manifest_job = nil
    self.vault_job = nil
    self.pending_manifest_reason = nil
    self.pending_manifest_project_files_refreshed = nil
    self.status, self.reason = "error", tostring(message and (message.error or message) or "manifest failed")
    self:notify("error", self.reason)
    core.log_quiet("Markdown native manifest failed: root=%s generation=%d error=%s",
      self.root, serial, self.reason)
  end

  local handle, submit_error = pool:submit {
    kind = "markdown-project-file-manifest",
    generation = serial,
    phase = "manifest",
    priority = "background",
    native = true,
    native_kind = "project_file_manifest",
    native_payload = {
      project_root = self.root,
      show_unsupported_files = self.show_unsupported_files,
      manifest = previous_manifest,
      scan_paths = scan_paths,
      remove_paths = remove_paths,
      project_scoped = true,
    },
    is_stale = function() return serial ~= self.rebuild_serial end,
    on_stale = function(message)
      local manifest = message.manifest or (message.payload and message.payload.manifest)
      if manifest then manifest:close() end
    end,
    on_error = finish_error,
    on_cancelled = function(message)
      if serial == self.rebuild_serial then finish_error(message or "cancelled") end
    end,
    on_result = function(message)
      local manifest = message.manifest or (message.payload and message.payload.manifest)
      if not manifest and message.type == "final" then return end
      if not manifest then return finish_error("native manifest result missing snapshot") end
      self.manifest_job = nil
      if serial ~= self.rebuild_serial then manifest:close(); return end
      local manifest_summary = manifest:summary()
      local manifest_adopted = false
      local function close_unadopted_manifest()
        if not manifest_adopted then manifest:close() end
      end
      local vault_handle, vault_error = pool:submit {
        kind = "markdown-vault-index",
        generation = serial,
        phase = "vault",
        priority = "background",
        native = true,
        native_kind = "markdown_vault_index",
        native_payload = {
          manifest = manifest,
          previous_vault_snapshot = self.disk_snapshot,
          shallow_note_bytes = MAX_COOPERATIVE_NOTE_BYTES,
        },
        is_stale = function() return serial ~= self.rebuild_serial end,
        on_stale = function(vault_message)
          local snapshot = vault_message.vault_snapshot or (vault_message.payload and vault_message.payload.vault_snapshot)
          if snapshot then release_vault_snapshot(snapshot) end
          close_unadopted_manifest()
        end,
        on_error = function(vault_message) close_unadopted_manifest(); finish_error(vault_message) end,
        on_cancelled = function(vault_message) close_unadopted_manifest(); finish_error(vault_message or "cancelled") end,
        on_result = function(vault_message)
          local snapshot = vault_message.vault_snapshot or (vault_message.payload and vault_message.payload.vault_snapshot)
          if not snapshot and vault_message.type == "final" then return end
          if not snapshot then close_unadopted_manifest(); return finish_error("native vault result missing snapshot") end
          if serial ~= self.rebuild_serial then close_unadopted_manifest(); release_vault_snapshot(snapshot); return end
          self.vault_job = nil
          local overlays = {}
          for _, entry in pairs(self.notes_by_abs) do if entry.buffer then overlays[#overlays + 1] = entry end end
          self.notes_by_abs, self.attachments_by_abs = {}, {}
          self.files_by_name = {}
          for _, entry in ipairs(overlays) do self:add_note_entry(entry) end
          release_vault_snapshot(self.disk_snapshot)
          self.disk_snapshot = snapshot
          for key, removed in pairs(self.removed_paths) do
            if serial > (removed.serial or 0)
              and file_info[removed.path] and file_info[removed.path].type == "file"
              and (snapshot:note(removed.path) or snapshot:attachment(removed.path))
            then
              self.removed_paths[key] = nil
            end
          end
          if self.manifest_snapshot then self.manifest_snapshot:close() end
          self.manifest_snapshot = manifest
          manifest_adopted = true
          self.status, self.reason = "ready", nil
          self.generation = self.generation + 1
          local vault_summary = snapshot:summary()
          self:notify("ready", {
            reason = rebuild_reason,
            notes_reused = vault_summary.reused_notes,
            notes_rebuilt = vault_summary.rebuilt_notes,
            bytes_read = vault_summary.bytes_read,
          })
          core.redraw = true
          local elapsed_ms = (system.get_time() - started_at) * 1000
          self.diagnostics.last_rebuild = {
            reason = rebuild_reason,
            elapsed_ms = elapsed_ms,
            directories = manifest_summary.directories + 1,
            files = manifest_summary.files,
            notes = self:note_count(),
            attachments = self:attachment_count(),
            cooperative = true,
            native_manifest = true,
            native_vault = true,
            manifest_ms = manifest_summary.scan_ms,
            vault_ms = vault_summary.build_ms,
            bytes_read = vault_summary.bytes_read,
            notes_reused = vault_summary.reused_notes,
            notes_rebuilt = vault_summary.rebuilt_notes,
          }
          core.log_quiet(
            "Markdown vault native snapshot published: root=%s generation=%d elapsed=%.1fms manifest=%.1fms vault=%.1fms notes=%d attachments=%d reused=%d rebuilt=%d bytes=%d",
            self.root, serial, elapsed_ms, manifest_summary.scan_ms, vault_summary.build_ms,
            self:note_count(), self:attachment_count(), vault_summary.reused_notes,
            vault_summary.rebuilt_notes, vault_summary.bytes_read
          )
          local pending = self.pending_manifest_reason
          local pending_project_files_refreshed = self.pending_manifest_project_files_refreshed
          self.pending_manifest_reason = nil
          self.pending_manifest_project_files_refreshed = nil
          if pending then
            core.add_thread(function()
              self:rebuild_async(pending, {
                project_files_refreshed = pending_project_files_refreshed == true,
              })
            end)
          end
        end,
      }
      if not vault_handle then manifest:close(); finish_error(vault_error or "native vault submission failed")
      else self.vault_job = vault_handle end
    end,
  }
  if not handle then
    finish_error(submit_error or "native manifest submission failed")
  else
    self.manifest_job = handle
  end
  end

  core.add_thread(function()
    local metadata_paths = {}
    for _, path in pairs(dirty_scopes) do metadata_paths[path] = true end
    for _, removed in pairs(self.removed_paths) do metadata_paths[removed.path] = true end
    file_info = opts.file_info or {}
    local missing = {}
    for path in pairs(metadata_paths) do
      if file_info[path] == nil then missing[#missing + 1] = path end
    end
    local metadata, metadata_error = project_files.stat_paths(missing)
    if serial ~= self.rebuild_serial then return end
    if not metadata then
      for key, path in pairs(dirty_scopes) do self.dirty_manifest_scopes[key] = path end
      self.manifest_job = nil
      self.status, self.reason = "error", metadata_error
      self:notify("error", metadata_error)
      core.log_quiet("Markdown manifest metadata failed for %s: %s", self.root, tostring(metadata_error))
      return
    end
    for path, info in pairs(metadata) do file_info[path] = info end
    local scoped_paths, scoped_remove_paths = {}, {}
    local can_update_scopes = self.manifest_snapshot ~= nil and not classification_changed
    local scoped_count = 0
    for _, path in pairs(dirty_scopes) do
      local info = file_info[path]
      if info and info.type == "file"
        and project_files.contains(self.root, path, "file") == true
      then
        scoped_paths[#scoped_paths + 1] = path
      elseif not info then
        scoped_remove_paths[#scoped_remove_paths + 1] = path
      else
        can_update_scopes = false
        break
      end
      scoped_count = scoped_count + 1
      if scoped_count % 128 == 0 then cooperative_yield(0) end
    end
    if #scoped_paths == 0 and #scoped_remove_paths == 0 then can_update_scopes = false end
    if can_update_scopes then
      -- Keep the published snapshot available while a known file is refreshed.
      self.status, self.reason = "ready", nil
      submit_scan_paths(scoped_paths, self.manifest_snapshot, scoped_remove_paths)
      return
    end

    local listed = project_files_refreshed and project_files.cached(self.root) or nil
    local list_error
    if not listed then
      listed, list_error = project_files.list(self.root, { refresh = true })
    end
    if serial ~= self.rebuild_serial then return end
    self.manifest_job = nil
    if not listed then
      for key, path in pairs(dirty_scopes) do self.dirty_manifest_scopes[key] = path end
      self.status, self.reason = "error", list_error or "Project file listing failed"
      self:notify("error", self.reason)
      core.log_quiet("Markdown vault could not list Project files under %s: %s",
        tostring(self.root), tostring(self.reason))
      return
    end
    local scan_paths = {}
    for i, file in ipairs(listed) do
      scan_paths[#scan_paths + 1] = file.path
      if i % 128 == 0 then coroutine.yield(0) end
    end
    submit_scan_paths(scan_paths, nil)
  end)
  return false
end

function Index:note_count()
  local count = self.disk_snapshot and self.disk_snapshot:summary().note_count or 0
  for _, removed in pairs(self.removed_paths) do
    if self.disk_snapshot and self.disk_snapshot:note(removed.path)
      and not self.notes_by_abs[path_key(removed.path)]
    then
      count = count - 1
    end
  end
  for _, entry in pairs(self.notes_by_abs) do
    if not (self.disk_snapshot and self.disk_snapshot:note(entry.abs_path)) then count = count + 1 end
  end
  return count
end

function Index:attachment_count()
  local count = self.disk_snapshot and self.disk_snapshot:summary().attachment_count or 0
  for _, removed in pairs(self.removed_paths) do
    if self.disk_snapshot and self.disk_snapshot:attachment(removed.path)
      and not self.attachments_by_abs[path_key(removed.path)]
    then
      count = count - 1
    end
  end
  for _, entry in pairs(self.attachments_by_abs) do
    if not (self.disk_snapshot and self.disk_snapshot:attachment(entry.abs_path)) then count = count + 1 end
  end
  return count
end

local LINK_PATH_POLICIES = {
  shortest_unique = true,
  relative = true,
  root = true,
}

function Index:set_link_path_policy(policy)
  assert(LINK_PATH_POLICIES[policy], "invalid Markdown link path policy: " .. tostring(policy))
  if self.link_path_policy == policy then return false end
  self.link_path_policy = policy
  link_path_policies[path_key(self.root)] = policy
  self.generation = self.generation + 1
  self:notify("link-path-policy", policy)
  return true
end

local LINK_NAME_EXTENSIONS = { "", ".md", ".markdown", ".mdown" }

---Returns the indexed files named `name` (lowercase, with extension), Buffer overlays included.
function Index:files_named(name)
  local files, seen = {}, {}
  local item = self.files_by_name[name]
  if item then
    for _, entry in ipairs(item[1] and item or { item }) do
      seen[path_key(entry.abs_path)] = true
      files[#files + 1] = entry
    end
  end
  for _, file in ipairs(self.disk_snapshot and self.disk_snapshot:files_named(name) or {}) do
    local key = path_key(file.abs_path)
    if not (seen[key] or self.removed_paths[key] or self.notes_by_abs[key] or self.attachments_by_abs[key]) then
      files[#files + 1] = file
    end
  end
  return files
end

local function source_folder(index, source_path)
  if not source_path then return "" end
  return index:relative_path(source_path):lower():match("^(.*)/[^/]*$") or ""
end

local function join_link_path(folder, path)
  local parts = {}
  for part in (folder ~= "" and folder .. "/" .. path or path):gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

---Returns the files a link path can name, best first, in the order of Obsidian's getLinkpathDest.
---Backslashes count as separators, and path endings match only at a "/" boundary.
function Index:link_destinations(target, source_path)
  local linkpath = display_path(target):lower()
  local name = linkpath:match("[^/]*$")
  if name == "" then return {} end
  local files = {}
  for i, ext in ipairs(LINK_NAME_EXTENSIONS) do
    if i > 1 or name:find(".", 1, true) then
      files = self:files_named(name .. ext)
      if #files > 0 then linkpath = linkpath .. ext; break end
    end
  end
  if #files == 0 then return {} end
  if #files == 1 and not linkpath:find("/", 1, true) then return files end
  local function path_of(file) return display_path(file.rel_path):lower() end
  local folder = source_folder(self, source_path)

  if linkpath:match("^%.%.?/") then
    local wanted = join_link_path(folder, linkpath)
    for _, file in ipairs(files) do
      if path_of(file) == wanted then return { file } end
    end
    return {}
  end

  local rooted = linkpath:sub(1, 1) == "/"
  linkpath = linkpath:gsub("^/+", "")
  for _, file in ipairs(files) do
    if path_of(file) == linkpath then return { file } end
  end
  if rooted then return {} end

  local matches, suffix = {}, "/" .. linkpath
  for _, file in ipairs(files) do
    local path = path_of(file)
    if path == linkpath or path:sub(-#suffix) == suffix then
      matches[#matches + 1] = { file = file, path = path,
        local_file = folder == "" or path:sub(1, #folder + 1) == folder .. "/" }
    end
  end
  table.sort(matches, function(a, b)
    if a.local_file ~= b.local_file then return a.local_file end
    if #a.path ~= #b.path then return #a.path < #b.path end
    return a.path < b.path
  end)
  for i, match in ipairs(matches) do matches[i] = match.file end
  return matches
end

---Writes a link to `entry` in the Project's link format.
---Wiki links drop a note's ".md"; `opts.markdown` keeps it for Markdown links.
---`opts.renamed_from` names the file that `entry` replaces while `entry` is not indexed yet.
function Index:link_text(entry, source_path, opts)
  opts = opts or {}
  local rel = display_path(entry.rel_path)
  local function finish(path)
    if opts.markdown then return path end
    return (path:gsub("%.[mM][dD]$", ""))
  end
  if self.link_path_policy == "relative" and source_path then
    local relative = display_path(common.relative_path(common.dirname(source_path), entry.abs_path))
    if not relative:match("^%.%./") then relative = "./" .. relative end
    return finish(relative)
  end
  if self.link_path_policy ~= "root" then
    local short = finish(display_basename(rel))
    local others = 0
    for _, file in ipairs(self:link_destinations(short, nil)) do
      if not (common.path_equals(file.abs_path, entry.abs_path)
        or (opts.renamed_from and common.path_equals(file.abs_path, opts.renamed_from)))
      then
        others = others + 1
      end
    end
    if others == 0 then return short end
  end
  return finish(rel)
end

---Returns where Obsidian would create the note for a missing link target, or nil and a reason.
---Paths with a folder start at the Project root; "./" and "../" paths start at the note's folder.
---Bare names follow the vault's new-note location.
---`opts.keep_extension` keeps a name's extension, as a standard link names a file: `todo.txt` stays `todo.txt`.
function Index:new_note_path(target, source_path, opts)
  local path = display_path(strip_target_fragment(target)):gsub("/+$", "")
  if path == "" then return nil, "empty target" end
  local ext = extension(path)
  if ext and not MARKDOWN_EXTENSIONS[ext] and is_attachment(path) then return nil, "not a note" end
  if not (ext and (MARKDOWN_EXTENSIONS[ext] or opts and opts.keep_extension)) then path = path .. ".md" end
  local source_dir = source_path and common.dirname(source_path)
  local base = self.root
  if path:match("^%.%.?/") then
    base = source_dir or self.root
  elseif path:find("/", 1, true) then
    path = path:gsub("^/+", "")
  else
    local settings = read_obsidian_app_settings(self.root)
    if settings.newFileLocation == "current" and source_dir then
      base = source_dir
    elseif settings.newFileLocation == "folder" and type(settings.newFileFolderPath) == "string" then
      local folder = display_path(settings.newFileFolderPath):gsub("^/+", ""):gsub("/+$", "")
      local folder_path = absolute_path(join_path(self.root, folder))
      local info = folder_path and system.get_file_info(folder_path)
      if info and info.type == "dir" and common.path_belongs_to(folder_path, self.root) then base = folder_path end
    end
    core.log_quiet("Markdown new note location %s for %s: %s",
      tostring(settings.newFileLocation or "root"), path, base)
  end
  local abs = absolute_path(join_path(base, path))
  if not abs or not common.path_belongs_to(abs, self.root) then return nil, "outside the Project" end
  return abs
end

local function subtarget_suffix(link)
  local raw_target = link and link.raw_target or ""
  local query = raw_target:match("(%?[^#]*)") or ""
  local subtarget = link and link.subtarget
  if not subtarget then return query end
  if subtarget.type == "block" then return query .. "#^" .. (subtarget.id or "") end
  return query .. "#" .. (subtarget.text or "")
end

local function target_edit_for_link(line_text, link, target)
  local col1, col2 = link.source_col1, link.source_col2
  local source = line_text:sub(col1, col2 - 1)
  if link.kind == "wiki" or link.kind == "embed" then
    local opener = link.kind == "embed" and 3 or 2
    local close = source:find("]]", opener + 1, true)
    if not close then return nil end
    local pipe = source:find("|", opener + 1, true)
    local finish = pipe and pipe - 1 or close - 1
    -- Tables write the alias separator as `\|`.
    if pipe and source:sub(pipe - 1, pipe - 1) == "\\" then finish = finish - 1 end
    local raw = source:sub(opener + 1, finish)
    local leading = #(raw:match("^%s*") or "")
    local trailing = #(raw:match("%s*$") or "")
    local edit = {
      line1 = link.source_line, line2 = link.source_line,
      col1 = col1 + opener + leading,
      col2 = col1 + opener + #raw - trailing,
      text = target,
    }
    edit.expected_text = line_text:sub(edit.col1, edit.col2 - 1)
    return edit
  elseif link.kind == "markdown" or link.kind == "image" then
    local destination_open = source:find("](", 1, true)
    if not destination_open then return nil end
    local search_start = col1 + destination_open + 1
    local raw_target = link.raw_target or ""
    local found = line_text:find(raw_target, search_start, true)
    if not found or found >= col2 then return nil end
    if target:find("%s") and line_text:sub(found - 1, found - 1) ~= "<" then
      target = "<" .. target .. ">"
    end
    local edit = {
      line1 = link.source_line, line2 = link.source_line,
      col1 = found, col2 = found + #raw_target, text = target,
    }
    edit.expected_text = line_text:sub(edit.col1, edit.col2 - 1)
    return edit
  end
end

function Index:plan_note_rename(old_path, new_path)
  old_path, new_path = absolute_path(old_path), absolute_path(new_path)
  if not (old_path and new_path and is_markdown(old_path) and is_markdown(new_path)) then return nil end
  if not self:note(old_path) then return nil end
  local replacement = { abs_path = new_path, rel_path = self:relative_path(new_path) }
  local files = {}
  local entries, seen_entries = {}, {}
  for _, entry in pairs(self.notes_by_abs) do
    entries[#entries + 1] = entry
    seen_entries[path_key(entry.abs_path)] = true
  end
  for _, entry in ipairs(self.disk_snapshot and self.disk_snapshot:linked_notes(old_path) or {}) do
    if not seen_entries[path_key(entry.abs_path)] then entries[#entries + 1] = entry end
  end
  for _, entry in ipairs(entries) do
    local source_path = common.path_equals(entry.abs_path, old_path) and new_path or entry.abs_path
    local text = entry.buffer and entry.buffer:get_text(1, 1, math.huge, math.huge) or read_file(entry.abs_path)
    if text then
      local lines = parser.split_lines(text)
      local edits = {}
      for _, link in ipairs(entry.outbound_links or {}) do
        local resolution = self:resolve(link, entry.abs_path)
        if resolution.status == "resolved" and common.path_equals(resolution.path, old_path) then
          local base = self:link_text(replacement, source_path, {
            renamed_from = old_path,
            markdown = link.kind == "markdown" or link.kind == "image",
          })
          local edit = target_edit_for_link(lines[link.source_line] or "", link,
            base .. subtarget_suffix(link))
          if edit then edits[#edits + 1] = edit end
        end
      end
      if #edits > 0 then
        table.sort(edits, function(a, b)
          if a.line1 ~= b.line1 then return a.line1 < b.line1 end
          return a.col1 < b.col1
        end)
        files[#files + 1] = {
          path = common.normalize_path(source_path),
          old_source_path = entry.abs_path,
          buffer = entry.buffer,
          edits = edits,
        }
      end
    end
  end
  table.sort(files, function(a, b) return path_key(a.path) < path_key(b.path) end)
  return { old_path = old_path, new_path = new_path, index = self, files = files }
end

function Index:completion_candidates(mode, query, source_path, limit)
  source_path = source_path and absolute_path(source_path) or nil
  query = tostring(query or "")
  limit = math.max(1, tonumber(limit) or 200)
  local candidates, seen = {}, {}
  local function score(text, target, kind, info)
    if query == "" then return 0 end
    local result = common.fuzzy_match(text, query)
    if kind == "note" or kind == "attachment" then
      result = math.max(result or -math.huge,
        common.fuzzy_match(target, query) or -math.huge,
        common.fuzzy_match(info or "", query) or -math.huge)
    end
    return result
  end
  local function add(text, target, kind, entry, line, info, name)
    local key = kind .. "\0" .. target .. "\0" .. tostring(entry and entry.abs_path or "")
    if seen[key] then return end
    local match_score = score(text, target, kind, info)
    if not match_score or match_score == -math.huge then return end
    seen[key] = true
    candidates[#candidates + 1] = {
      text = text,
      name = name,
      target = target,
      kind = kind,
      path = entry and entry.abs_path,
      rel_path = entry and entry.rel_path,
      line = line,
      info = info,
      score = match_score,
    }
  end

  if self.disk_snapshot then
    for _, candidate in ipairs(self.disk_snapshot:completion(
      mode, query, source_path or "", self.link_path_policy, limit
    )) do
      local candidate_key = candidate.path and path_key(candidate.path)
      if not (candidate_key and (
        self.removed_paths[candidate_key] or self.notes_by_abs[candidate_key]
          or self.attachments_by_abs[candidate_key]
      )) then
        local key = candidate.kind .. "\0" .. candidate.target .. "\0" .. tostring(candidate.path or "")
        seen[key] = true
        candidate.score = score(candidate.text, candidate.target, candidate.kind, candidate.info)
        candidates[#candidates + 1] = candidate
      end
    end
  end

  local source_entry = source_path and self.notes_by_abs[path_key(source_path)] or nil
  if mode == "note" then
    for _, entry in pairs(self.notes_by_abs) do
      local target = self:link_text(entry, source_path)
      add(entry.display_name, target, "note", entry, 1, entry.rel_path)
      for _, alias in ipairs(entry.aliases or {}) do
        add(alias, target .. "|" .. alias, "alias", entry, 1, entry.rel_path)
      end
    end
    for _, entry in pairs(self.attachments_by_abs) do
      add(entry.display_name, self:link_text(entry, source_path), "attachment", entry, 1, entry.rel_path)
    end
  elseif mode == "current_heading" and source_entry then
    for _, heading in ipairs(source_entry.headings or {}) do
      local heading_target = heading.path_text or heading.text
      add(heading_target, "#" .. heading_target, "heading", source_entry, heading.line, source_entry.rel_path, heading.text)
    end
  elseif mode == "global_heading" then
    for _, entry in pairs(self.notes_by_abs) do
      local note_target = self:link_text(entry, source_path)
      for _, heading in ipairs(entry.headings or {}) do
        local heading_target = heading.path_text or heading.text
        add(heading_target, note_target .. "#" .. heading_target,
          "heading", entry, heading.line, entry.rel_path, heading.text)
      end
    end
  elseif mode == "current_block" and source_entry then
    for _, block in ipairs(source_entry.blocks or {}) do
      add(block.id, "^" .. block.id, "block", source_entry, block.line, source_entry.rel_path)
    end
  elseif mode == "global_block" then
    for _, entry in pairs(self.notes_by_abs) do
      local note_target = self:link_text(entry, source_path)
      for _, block in ipairs(entry.blocks or {}) do
        add(block.id, note_target .. "#^" .. block.id,
          "block", entry, block.line, entry.rel_path)
      end
    end
  end

  table.sort(candidates, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    local at, bt = a.text:lower(), b.text:lower()
    if at ~= bt then return at < bt end
    return (a.rel_path or "") < (b.rel_path or "")
  end)
  while #candidates > limit do candidates[#candidates] = nil end
  return candidates
end

function Index:update_path(path, opts)
  opts = opts or {}
  path = absolute_path(path)
  if not path then return false end
  self.removed_paths[path_key(path)] = nil
  if not ((is_markdown(path) or self:is_attachment(path)) and file_exists(path)) then return false end
  self.dirty_manifest_scopes[path_key(path)] = path
  if opts.cooperative then
    self:rebuild_async(opts.reason or "path-updated")
    return true
  end
  self:rebuild(opts.reason or "path-updated")
  return self:note(path) ~= nil or self:attachment(path) ~= nil
end

function Index:update_buffer(buffer, opts)
  opts = opts or {}
  if not (buffer and buffer.abs_filename and is_markdown(buffer.abs_filename)) then return false end
  if not common.path_belongs_to(common.normalize_path(buffer.abs_filename), self.root) then return false end
  local pool = worker_pool.current_system()
  if not pool then return false end
  local revision = buffer.text_revision
  local text = buffer:get_text(1, 1, math.huge, math.huge)
  self.buffer_overlay_serial = self.buffer_overlay_serial + 1
  local serial = self.buffer_overlay_serial
  self.buffer_overlay_serials[buffer] = serial
  local old_job = self.buffer_overlay_jobs[buffer]
  if old_job then pool:cancel(old_job) end
  local path = common.normalize_path(buffer.abs_filename)
  local handle, submit_error = pool:submit {
    kind = "markdown-vault-overlay",
    generation = serial,
    priority = "interactive",
    native = true,
    native_kind = "markdown_vault_overlay",
    native_payload = {
      path = path,
      relpath = self:relative_path(path),
      text = text,
      shallow_note_bytes = MAX_COOPERATIVE_NOTE_BYTES,
    },
    is_stale = function()
      return not self.buffer_listeners[buffer] or self.buffer_overlay_serials[buffer] ~= serial
        or not buffer.abs_filename or not common.path_equals(buffer.abs_filename, path)
    end,
    on_stale = function(message)
      local snapshot = message.vault_snapshot or (message.payload and message.payload.vault_snapshot)
      if snapshot then release_vault_snapshot(snapshot) end
      core.log_quiet("Markdown vault stale overlay released: path=%s request=%d current=%s tracked=%s current_path=%s",
        path, serial, tostring(self.buffer_update_serials[buffer]), tostring(self.buffer_listeners[buffer] ~= nil), tostring(buffer.abs_filename))
    end,
    on_error = function(message)
      if self.buffer_overlay_serials[buffer] == serial then self.buffer_overlay_jobs[buffer] = nil end
      core.log_quiet("Markdown vault overlay failed for %s: %s", path, tostring(message.error or message))
    end,
    on_cancelled = function()
      if self.buffer_overlay_serials[buffer] == serial then self.buffer_overlay_jobs[buffer] = nil end
    end,
    on_result = function(message)
      local snapshot = message.vault_snapshot or (message.payload and message.payload.vault_snapshot)
      if not snapshot and message.type == "final" then return end
      if not snapshot then return end
      if not self.buffer_listeners[buffer] or self.buffer_overlay_serials[buffer] ~= serial then
        release_vault_snapshot(snapshot)
        core.log_quiet("Markdown vault superseded overlay released: path=%s request=%d current=%s",
          path, serial, tostring(self.buffer_overlay_serials[buffer]))
        return
      end
      self.buffer_overlay_jobs[buffer] = nil
      local entry = snapshot:note(path)
      if not entry then release_vault_snapshot(snapshot); return end
      entry.buffer = buffer
      entry.buffer_revision = revision
      local previous_entry = self.notes_by_abs[path_key(path)]
      local facts_changed = not previous_entry or previous_entry.fact_signature ~= entry.fact_signature
      -- Other notes reach this note by its name or an alias. Only an alias
      -- change can make their links to other names resolve differently.
      local known_entry = previous_entry or (self.disk_snapshot and self.disk_snapshot:note(path))
      local aliases_changed = not known_entry
        or table.concat(known_entry.aliases or {}, "\0") ~= table.concat(entry.aliases or {}, "\0")
      local subtargets_changed = subtarget_signature(known_entry) ~= subtarget_signature(entry)
      local previous_overlay = self.buffer_overlays[buffer]
      self.buffer_overlays[buffer] = { snapshot = snapshot, path = path, serial = serial }
      self:add_note_entry(entry)
      if previous_overlay and previous_overlay.snapshot ~= snapshot then
        release_vault_snapshot(previous_overlay.snapshot)
      end
      self.diagnostics.buffer_updates = self.diagnostics.buffer_updates + 1
      if not opts.rebuilding and facts_changed then
        self.generation = self.generation + 1
        self:notify("buffer-updated", {
          buffer = buffer, path = path,
          aliases_changed = aliases_changed, subtargets_changed = subtargets_changed,
        })
      end
      core.log_quiet("Markdown vault native overlay published: path=%s generation=%d bytes=%d shallow=%s facts_changed=%s aliases_changed=%s subtargets_changed=%s",
        path, serial, #text, tostring(entry.shallow == true), tostring(facts_changed),
        tostring(aliases_changed), tostring(subtargets_changed))
    end,
  }
  if not handle then
    core.log_quiet("Markdown vault overlay submission failed for %s: %s", path, tostring(submit_error))
    return false
  end
  self.buffer_overlay_jobs[buffer] = handle
  return true
end

function Index:schedule_buffer_update(buffer)
  local serial = (self.buffer_update_serials[buffer] or 0) + 1
  if serial > 1 then
    self.diagnostics.buffer_updates_coalesced = self.diagnostics.buffer_updates_coalesced + 1
  end
  self.buffer_update_serials[buffer] = serial
  core.add_thread(function()
    coroutine.yield(DOC_UPDATE_DEBOUNCE_SECONDS)
    if self.buffer_listeners[buffer] and self.buffer_update_serials[buffer] == serial then
      self:update_buffer(buffer, { cooperative = true })
    end
  end)
  return true
end

function Index:track_buffer(buffer)
  if not (buffer and buffer.add_text_change_listener) then return false end
  -- Read-only snapshots use disk entries, not editable Buffer overlays.
  if buffer.read_only then return false end
  if not (buffer.abs_filename and common.path_belongs_to(common.normalize_path(buffer.abs_filename), self.root)) then return false end
  if self.buffer_listeners[buffer] then
    self:schedule_buffer_update(buffer)
    return false
  end
  local id = "markdown-vault-index-" .. tostring(self)
  buffer:add_text_change_listener(id, {
    after_change = function()
      self:schedule_buffer_update(buffer)
    end,
  })
  if buffer.add_metadata_listener then
    buffer:add_metadata_listener(id, function(_, event)
      if event and event.kind == "close" then self:on_buffer_closed(buffer) end
    end)
  end
  self.buffer_listeners[buffer] = id
  self:update_buffer(buffer)
  return true
end

function Index:untrack_buffer(buffer)
  local id = self.buffer_listeners[buffer]
  if not id then return false end
  if buffer and buffer.remove_text_change_listener then buffer:remove_text_change_listener(id) end
  if buffer and buffer.remove_metadata_listener then buffer:remove_metadata_listener(id) end
  self.buffer_update_serials[buffer] = nil
  self.buffer_overlay_serials[buffer] = nil
  self.buffer_listeners[buffer] = nil
  local job = self.buffer_overlay_jobs[buffer]
  local pool = worker_pool.current_system()
  if job and pool then pool:cancel(job) end
  self.buffer_overlay_jobs[buffer] = nil
  local overlay = self.buffer_overlays[buffer]
  if overlay then
    self:remove_path_entry(overlay.path)
    release_vault_snapshot(overlay.snapshot)
  end
  self.buffer_overlays[buffer] = nil
  return true
end

function Index:on_buffer_closed(buffer)
  local path = buffer and buffer.abs_filename
  if not self:untrack_buffer(buffer) then return false end
  if path then
    self:remove_path_entry(path)
    -- Every named Buffer is tracked. Only check the disk for a file that the index keeps.
    if (is_markdown(path) or self:is_attachment(path)) and file_exists(path) then
      self:update_path(path, { rebuilding = true, cooperative = true })
    end
  end
  self.generation = self.generation + 1
  self:notify("buffer-closed", buffer)
  core.log_quiet("Markdown vault index released closed Buffer overlay %s", tostring(path))
  return true
end

local function missing(target, reason)
  return { status = "missing", target = target, reason = reason or "not found" }
end

local function resolved(kind, entry, extra)
  local result = { status = "resolved", kind = kind, path = entry.abs_path, entry = entry }
  if extra then for key, value in pairs(extra) do result[key] = value end end
  return result
end

function Index:resolve_subtarget(entry, subtarget)
  if not subtarget then return {} end
  if subtarget.type == "heading" then
    local text = subtarget.text or ""
    local path_slugs = {}
    for part in (text .. "#"):gmatch("(.-)#") do
      if part ~= "" then path_slugs[#path_slugs + 1] = anchors.normalize_heading(part) end
    end
    local path_slug = table.concat(path_slugs, "#")
    local slug = anchors.normalize_heading(text)
    local heading = entry.headings_by_path[path_slug]
      or entry.headings_by_slug[slug] or entry.headings_by_text[slug]
    if heading then return { line = heading.line, heading = heading } end
    return nil, "heading not found"
  elseif subtarget.type == "block" then
    local block = entry.blocks_by_id[subtarget.id or ""]
    if block then return { line = block.line, block = block } end
    return nil, "block not found"
  end
  return {}
end

---Resolve from the loaded Buffer, not a disk entry or a loading placeholder.
---Reuse complete current facts; otherwise parse this note on the native worker without the vault size limit.
function Index:resolve_buffer_subtarget(buffer, subtarget, current, complete)
  local path = buffer.abs_filename
  if not path then
    if current() then complete(nil, "note could not be opened") end
    return
  end
  local function cached()
    if buffer:is_loading() or buffer.load_error then return nil end
    local entry = self:note(buffer.abs_filename)
    if entry and entry.buffer == buffer and entry.buffer_revision == buffer.text_revision
      and not entry.shallow then return entry end
  end
  local entry = cached()
  if entry then
    if current() then complete(self:resolve_subtarget(entry, subtarget)) end
    return
  end
  local owner = {}
  core.buffer_registry:retain(buffer, owner)
  local function finish(target, reason, cancelled)
    core.buffer_registry:release(buffer, owner)
    if not cancelled and current() then complete(target, reason) end
  end
  core.add_thread(function()
    local deadline = system.get_time() + 30
    while buffer:is_loading() and current() and system.get_time() < deadline do
      coroutine.yield(0.02)
    end
    if not current() or buffer.abs_filename ~= path then finish(nil, nil, true); return end
    if buffer:is_loading() or buffer.load_error then
      finish(nil, buffer.load_error or "note is still loading")
      return
    end
    local entry = cached()
    if entry then finish(self:resolve_subtarget(entry, subtarget)); return end
    local revision = buffer.text_revision
    local function unchanged()
      return current() and buffer.text_revision == revision and buffer.abs_filename == path
        and not buffer:is_loading() and not buffer.load_error
    end
    local pool = worker_pool.system()
    local done, target, reason
    local function release_message(message)
      local snapshot = message.vault_snapshot or (message.payload and message.payload.vault_snapshot)
      if snapshot then release_vault_snapshot(snapshot) end
    end
    local job, err = pool:submit {
      kind = "markdown-link-target",
      priority = "interactive",
      native = true,
      native_kind = "markdown_vault_overlay",
      native_payload = {
        path = path, relpath = self:relative_path(path),
        text = buffer:get_text(1, 1, math.huge, math.huge),
        shallow_note_bytes = 0,
      },
      is_stale = function() return not unchanged() end,
      on_stale = function(message) release_message(message); done = true end,
      on_cancelled = function() done = true end,
      on_error = function(message) reason = tostring(message.error); done = true end,
      on_result = function(message)
        local snapshot = message.vault_snapshot or (message.payload and message.payload.vault_snapshot)
        if not snapshot then return end
        local facts = snapshot:note(path)
        if facts then target, reason = self:resolve_subtarget(facts, subtarget) end
        release_vault_snapshot(snapshot)
        done = true
      end,
    }
    if not job then finish(nil, tostring(err)); return end
    while not done and unchanged() and system.get_time() < deadline do coroutine.yield(0.02) end
    if not done then pool:cancel(job) end
    if not unchanged() then finish(nil, nil, true); return end
    core.log_quiet("Markdown link resolved from Buffer: %s revision=%s line=%s",
      path, tostring(revision), tostring(target and target.line))
    finish(target, reason or (not done and "target resolution timed out") or "target not found")
  end)
end

function Index:resolve_entry_result(entry, link, target)
  if entry.kind == "note" then
    local extra, err = self:resolve_subtarget(entry, link.subtarget)
    if not extra then
      return resolved(entry.kind, entry, {
        line = 1,
        subtarget_missing = true,
        reason = err,
      })
    end
    return resolved(entry.kind, entry, extra)
  end
  return resolved(entry.kind, entry)
end

-- The index has only notes and attachments. A link can also name another file with its extension,
-- such as `todo.txt` or a dropped `spec.html`. It is beside the note, as in CommonMark, or else under the root.
local function existing_file(index, target, source_path)
  local root, path = index.root, display_path(target)
  if not path:match("%.[^./]+$") or is_markdown(path) or index:is_attachment(path)
    or path:match("^[%a][%w+.-]*:")
  then
    return nil
  end
  local bases = { root }
  if source_path and not path:match("^/[^/]") then table.insert(bases, 1, common.dirname(source_path)) end
  path = path:gsub("^/+", "")
  for _, base in ipairs(bases) do
    local abs = common.normalize_path(join_path(base, path))
    if file_exists(abs) then
      return { kind = "file", abs_path = abs, rel_path = display_path(common.relative_path(root, abs)) }
    end
  end
end

function Index:resolve(link_or_target, source_path)
  local link = type(link_or_target) == "table" and link_or_target or links.find_links("[[" .. tostring(link_or_target or "") .. "]]", 1)[1]
  local target = strip_target_fragment(
    link.path ~= nil and link.path or link.raw_target or ""
  )
  if target == "" and link.subtarget then
    if source_path then target = self:relative_path(source_path) else return missing(target, "current note is unknown") end
  end

  if target == "" then return missing(target, "empty target") end

  if not common.is_absolute_path(target) and target:match("^[%a][%w+.-]*:") then
    return { status = "external", target = target, path = target, reason = "URI scheme" }
  end

  -- Obsidian reads a leading "/" as the vault root, so only other outside paths are external.
  if common.is_absolute_path(target) then
    local abs = common.normalize_path(target)
    if common.path_belongs_to(abs, self.root) then
      local entry = self:note(abs) or self:attachment(abs)
      if not entry then return missing(target) end
      return self:resolve_entry_result(entry, link, target)
    elseif not target:match("^/[^/]") then
      return { status = "external", target = target, path = abs, reason = "outside vault" }
    end
  end

  local destinations = self:link_destinations(target, source_path)
  local destination = destinations[1]
  local entry = destination and (self:note(destination.abs_path) or self:attachment(destination.abs_path))
  if not entry then
    local file = existing_file(self, target, source_path)
    return file and resolved(file.kind, file) or missing(target)
  end
  if #destinations > 1 then
    core.log_quiet("Markdown link %s matched %d files; chose %s", target, #destinations, entry.rel_path)
  end
  return self:resolve_entry_result(entry, link, target)
end

---Find the destination file without trusting indexed heading or block positions.
function Index:resolve_file(link, source_path)
  local path = link.path or link.raw_target or ""
  if path == "" and link.subtarget then path = source_path or "" end
  return self:resolve_preview({ path = path }, source_path)
end

function Index:resolve_preview(link, source_path)
  if self:can_resolve() then return self:resolve(link, source_path) end
  local files = project_files.cached(self.root)
  if not files then return { status = "pending", reason = "listing files" } end

  -- Reuse normal link precedence without parsing every note.
  -- This temporary lookup never replaces the complete index or its Buffer overlays.
  local paths = Index:new(self.root)
  for _, file in ipairs(files) do
    local entry = { abs_path = file.path, rel_path = display_path(file.relative) }
    if is_markdown(file.path) then
      entry.kind = "note"
      entry.display_name = display_basename(strip_markdown_extension(file.relative))
      paths:add_note_entry(entry)
    elseif paths:is_attachment(file.path) then
      entry.kind = "attachment"
      entry.display_name = display_basename(file.relative)
      paths:add_attachment_entry(entry)
    end
  end
  local target = link.path or link.raw_target or ""
  if target == "" and link.subtarget then target = source_path or "" end
  local result = paths:resolve({ path = target }, source_path)
  if result.status ~= "resolved" or result.kind ~= "note" then return result end
  core.log_quiet("Markdown preview resolved one note before vault publication: %s", result.path)
  if not link.subtarget then return result end

  local text
  for _, buffer in ipairs(core.buffers) do
    if buffer.abs_filename and common.path_equals(buffer.abs_filename, result.path) then
      text = buffer:get_text(1, 1, math.huge, math.huge)
      break
    end
  end
  if not text then
    local info = system.get_file_info(result.path)
    if info and info.type == "file" and info.size <= 1024 * 1024 then text = read_file(result.path) end
  end
  -- The preview body reports unavailable files and files above its size bound.
  if not text or #text > 1024 * 1024 then return result end
  local facts = anchors.index_buffer(text:gsub("\r\n", "\n"))
  local entry = result.entry
  entry.headings_by_path, entry.headings_by_slug, entry.headings_by_text, entry.blocks_by_id = {}, {}, {}, {}
  for _, heading in ipairs(facts.headings) do
    entry.headings_by_path[heading.path_slug] = entry.headings_by_path[heading.path_slug] or heading
    entry.headings_by_slug[heading.slug] = entry.headings_by_slug[heading.slug] or heading
    local key = anchors.normalize_heading(heading.text)
    entry.headings_by_text[key] = entry.headings_by_text[key] or heading
  end
  for _, block in ipairs(facts.blocks) do
    entry.blocks_by_id[block.id] = entry.blocks_by_id[block.id] or block
  end
  return self:resolve_entry_result(entry, link, target)
end

function vault_index.get_index(root)
  root = common.normalize_path(root)
  local key = path_key(root)
  local index = indexes_by_root[key]
  if not index then
    index = Index:new(root)
    indexes_by_root[key] = index
  end
  return index
end

function vault_index.index_for_path(path)
  local project = core.current_project(path)
  local root = project and project.path or common.dirname(path) or system.getcwd()
  return vault_index.get_index(root)
end

function vault_index.rebuild_for_path(path, reason)
  return vault_index.index_for_path(path):rebuild(reason)
end

function vault_index.set_link_path_policy(root, policy)
  local normalized = common.normalize_path(root)
  assert(normalized, "Markdown link policy root is required")
  assert(LINK_PATH_POLICIES[policy], "invalid Markdown link path policy: " .. tostring(policy))
  link_path_policies[path_key(normalized)] = policy
  local index = indexes_by_root[path_key(normalized)]
  if index then return index:set_link_path_policy(policy) end
  return true
end

function vault_index.resolve(link_or_target, source_path)
  return vault_index.index_for_path(source_path):resolve(link_or_target, source_path)
end

function vault_index.track_buffer(buffer)
  if not (buffer and buffer.abs_filename) then return false end
  -- A preview Buffer has no language services. Live Preview tracks it when it renders it.
  if buffer.disable_language_services then return false end
  -- The index reads the Project's files. A Machine's Project needs the Machine's Index service.
  if fs.machine then return false end
  return vault_index.index_for_path(buffer.abs_filename):track_buffer(buffer)
end

function vault_index.on_buffer_filename_changed(buffer, old_abs_filename)
  if fs.machine then return end
  if old_abs_filename and buffer and buffer.abs_filename
    and common.path_equals(old_abs_filename, buffer.abs_filename)
  then
    vault_index.track_buffer(buffer)
    return
  end
  if old_abs_filename then
    local old_index = vault_index.index_for_path(old_abs_filename)
    if buffer and buffer.abs_filename and is_markdown(old_abs_filename) and is_markdown(buffer.abs_filename)
      and common.path_belongs_to(common.normalize_path(buffer.abs_filename), old_index.root)
    then
      local plan = old_index:plan_note_rename(old_abs_filename, buffer.abs_filename)
      if plan and #plan.files > 0 then
        pending_renames[path_key(buffer.abs_filename)] = plan
        core.log_quiet("Markdown rename found %d affected files for %s -> %s",
          #plan.files, old_abs_filename, buffer.abs_filename)
        core.add_thread(function()
          coroutine.yield(0)
          local ok, maintenance = pcall(require, "core.markdown.rename_links")
          if ok then maintenance.present(plan) end
        end)
      end
    end
    old_index:remove_path(old_abs_filename)
    if file_exists(old_abs_filename) then
      old_index:update_path(old_abs_filename, { cooperative = true })
    end
    if not (buffer and buffer.abs_filename and common.path_belongs_to(common.normalize_path(buffer.abs_filename), old_index.root)) then
      old_index:untrack_buffer(buffer)
    end
    if old_index.status == "indexing" then
      old_index:rebuild_async("tracked-buffer-moved")
    end
  end
  if buffer and buffer.abs_filename then
    vault_index.track_buffer(buffer)
  end
end

function vault_index.pending_rename(path, consume)
  local key = path and path_key(path)
  local plan = key and pending_renames[key] or nil
  if consume and key then pending_renames[key] = nil end
  return plan
end

function vault_index.install_buffer_hooks()
  if buffer_hooks_installed then return end
  buffer_hooks_installed = true
  local Buffer = require "core.buffer"
  Buffer.register_text_transaction_handler("markdown-vault-load", function(buffer, transaction)
    if fs.machine or not (transaction and transaction.type == "load"
      and buffer.abs_filename and is_markdown(buffer.abs_filename)) then return end
    local index = vault_index.index_for_path(buffer.abs_filename)
    if not index.buffer_listeners[buffer] then return end
    -- Loads replace the text without calling the per-edit listeners. Replace
    -- any pending empty snapshot captured when the filename was assigned.
    if index:update_buffer(buffer) then
      core.log_quiet("Markdown vault refreshed loaded Buffer: %s", buffer.abs_filename)
    end
  end)
  local old_set_filename = Buffer.set_filename
  function Buffer:set_filename(...)
    local old_abs_filename = self.abs_filename
    local result = old_set_filename(self, ...)
    vault_index.on_buffer_filename_changed(self, old_abs_filename)
    return result
  end
end

vault_index.Index = Index
vault_index.is_markdown = is_markdown
vault_index.is_attachment = is_attachment

vault_index.install_buffer_hooks()

return vault_index
