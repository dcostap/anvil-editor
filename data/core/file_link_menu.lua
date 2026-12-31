-- The Context Menu of a link to a local file or folder: open it in Anvil or with its default app,
-- run a program, or show it in its folder. Terminal and Markdown links use the same menu.
local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local context_menu = require "core.context_menu"
local fs = require "core.fs"
local image_formats = require "core.image_formats"
local system_link = require "core.system_link"

local file_link_menu = {}

local function local_path(path)
  return type(path) == "string" and not fs.machine and not fs.on_machine(path)
end

command.add(function(path) return type(path) == "string" end, {
  ["file_link:open_in_anvil"] = function(path)
    require("core.panes").record_location()
    -- False means that Anvil asks how to open the file, or waits for the Machine.
    if core.open_file(path) == nil then core.warn("Could not open %s", path) end
  end,
})

command.add(local_path, {
  ["file_link:open_in_default_app"] = function(path, choose_app)
    if not system_link.can_run_program(path) and not system_link.open(path, choose_app) then
      core.warn("Could not open %s with the default app", path)
    end
  end,
  ["file_link:open_folder_in_explorer"] = function(path)
    local info = system.get_file_info(path)
    if not info or info.type ~= "dir" or not common.open_in_system(path) then
      core.warn("Could not open folder %s", path)
    end
  end,
  ["file_link:show_in_folder"] = function(path)
    if not common.show_in_folder(path) then core.warn("Could not show %s in its folder", path) end
  end,
})

command.add(function(path) return local_path(path) and system_link.is_program(path) end, {
  ["file_link:run_program"] = function(path)
    if not common.open_in_system(path) then core.warn("Could not run %s", path) end
  end,
})

---True when the name of a file tells that it holds text.
function file_link_menu.is_text(path)
  if require("core.syntax").find(path) then return true end
  local ext = (path:match("%.([^./\\]+)$") or ""):lower()
  for _, kind in ipairs(config.plugins.file_types and config.plugins.file_types.types or {}) do
    for _, extension in ipairs(kind.extensions) do
      if extension:lower() == ext then return true end
    end
  end
  return false
end

-- This PC's apps cannot open a Machine's file. Its menu opens it in Anvil or downloads it.
local function machine_items(path, opts)
  -- File URIs use forward slashes.
  path = common.normalize_path(path)
  local info = opts.right_click and require("core.project_files").info(path)
  if not info or info.type ~= "file" then return nil end
  local icons = context_menu.icons
  local open = opts.open or { command = "file_link:open_in_anvil", args = { path } }
  return {
    { heading = common.basename(path), icon = icons.file }, "-",
    { label = opts.target_line and ("Open at line %d in Anvil"):format(opts.target_line) or "Open in Anvil",
      icon = icons.open_file, command = open.command, args = open.args },
    { label = "Download and Show in Explorer", icon = icons.reveal, command = "machine:download_file", args = { path } },
  }
end

---Returns the menu items for a link to `path`, or nil when the link needs no menu.
---A left click on an image or a Machine's file needs no menu: the caller opens it.
---`opts.open` is the command and arguments that open the target in Anvil. The default opens the file.
---`opts.text` marks the target as text, such as a link to a line or a heading.
---`opts.target_line` names the line that "Open in Anvil" goes to.
---@param path string
---@param opts? { open?: { command: string, args: any[] }, text?: boolean, target_line?: integer, right_click?: boolean }
function file_link_menu.items(path, opts)
  opts = opts or {}
  if fs.on_machine(path) then return machine_items(path, opts) end
  if not local_path(path) then return nil end
  local info = system.get_file_info(path)
  if not info or (info.type ~= "file" and info.type ~= "dir") then return nil end
  local folder = info.type == "dir"
  local image = not folder and image_formats.is_supported(path)
  if image and not opts.right_click then return nil end
  local icons = context_menu.icons
  local items = { { heading = path:match("([^/\\]+)[/\\]*$") or path, icon = folder and icons.folder or icons.file }, "-" }
  local open = opts.open or { command = "file_link:open_in_anvil", args = { path } }
  local function add(label, icon, name, args)
    items[#items + 1] = { label = label, icon = icons[icon], command = name, args = args or { path } }
  end
  if folder then
    add("Open in Anvil File Tree", "file_tree", open.command, open.args)
    add("Open in OS File Explorer", "folder", "file_link:open_folder_in_explorer")
    return items
  end
  local ext = (path:match("%.([^./\\]+)$") or ""):lower()
  local tabular = command.is_valid("tabular_data:open_file", path)
  local text = opts.text or opts.target_line or tabular or file_link_menu.is_text(path)
  local function default_app()
    local name = system.default_app_name and system.default_app_name("." .. ext)
    if (text or image) and name and name:lower():gsub("%.exe$", "") == "anvil" then return end
    local choose = system.default_app_name and not name
    local label = name and ("Open with " .. name) or (choose and "Choose an app…" or "Open with default app")
    add(label, "open", "file_link:open_in_default_app", { path, choose })
  end
  local external = not system_link.can_run_program(path)
  local external_first = not opts.target_line and (ext == "html" or ext == "htm")
  if external and external_first then default_app() end
  if tabular and not opts.target_line and not opts.text then
    add("Open as Table", "table", "tabular_data:open_file")
  end
  if text or image then
    add(opts.target_line and ("Open at line %d in Anvil"):format(opts.target_line) or "Open in Anvil",
      "open_file", open.command, open.args)
  end
  if external and not external_first then default_app() end
  if system_link.is_program(path) then add("Run", "run", "file_link:run_program") end
  add("Show in OS File Explorer", "reveal", "file_link:show_in_folder")
  return items
end

return file_link_menu
