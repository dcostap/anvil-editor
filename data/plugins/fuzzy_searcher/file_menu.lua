-- The Context Menu of a Fuzzy Searcher row that points to a file or folder: the File Tree's actions that need no tree.
local core = require "core"
local common = require "core.common"
local fs = require "core.fs"
local icons = require("core.context_menu").icons
local machine_project = require "core.machine_project"

local file_menu = {}

-- These rows have a path, but they stand for a Project or for a path that does not exist.
local NO_MENU = { project = true, new_project = true, create_path = true }

local function row_path(picker, row)
  if NO_MENU[row.kind] or row.buffer and not row.buffer.abs_filename then return nil end
  return picker:result_file_path(row)
end

-- An item whose command needs the picker's place, such as a prompt: the picker closes first.
local function after_close(label, icon, name, ...)
  return { label = label, icon = icon, command = "fuzzy:close_and_perform", args = { name, ... } }
end

---Returns the menu items for the row, or nil when it points to no file. With several selected files, the menu has
---only the actions that apply to all of them.
function file_menu.items(picker, index)
  local paths, seen, foreign = {}, {}, false
  for _, row in ipairs(picker:target_results(index)) do
    local path = row_path(picker, row)
    if not path then return nil end
    local key = common.path_compare_key(path)
    if not seen[key] then
      seen[key] = true
      paths[#paths + 1] = path
    end
    foreign = foreign or row.other_project ~= nil
  end
  local row, path = picker.results[index], paths[1]
  local folder = row.is_folder == true
  local items = { { label = "Open", icon = icons.open, command = "fuzzy:confirm" } }
  local function add(item) items[#items + 1] = item end

  if #paths > 1 then
    if foreign then return items end
    add("-")
    add(after_close("Delete", icons.delete, "file:delete", paths))
  else
    local on_this_pc = not fs.on_machine(path)
      and not (row.other_project and machine_project.is_key(row.other_project))
    if not folder then
      if not foreign then
        add(after_close("Open as Table", icons.table, "tabular_data:open_file", path))
        add({ label = "Open to the Right", icon = icons.split_right, command = "fuzzy:open_selected_right" })
      end
      if on_this_pc then
        add(after_close("Open with OS Default App", icons.open, "editor:open_file_in_associated_program", path))
      end
      add({ label = "Open in File Tree", icon = icons.file_tree, command = "fuzzy:open_selected_in_filetree" })
    end
    -- Another Project's own process holds its open Buffers, so this one does not change its files.
    if not foreign then
      local directory = folder and path or common.dirname(path)
      add("-")
      add(after_close("New File…", icons.new_file, "editor:new_file_with_path", directory))
      add(after_close("New Folder…", icons.new_folder, "editor:new_folder_with_path", directory))
      add("-")
      add(after_close("Rename…", icons.rename, "file:rename", path))
      add(after_close("Delete", icons.delete, "file:delete", paths))
    end
    add("-")
    add({ label = "Copy Path", icon = icons.path, command = "editor:copy_absolute_filepath", args = { path } })
    local project = core.root_project()
    if project and common.path_belongs_to(path, project.path) then
      add({ label = "Copy Relative Path", icon = icons.path, command = "editor:copy_relative_filepath", args = { path } })
    end
    if on_this_pc then
      add({ label = "Reveal in Explorer", icon = icons.reveal, command = "fuzzy:reveal_selected_in_explorer" })
    elseif not folder and not foreign then
      add(after_close("Download and Show in Explorer", icons.reveal, "machine:download_file", path))
    end
    if not foreign then
      add(after_close("Open Terminal Here", icons.terminal, "terminal:open_at_current_path"))
      if folder then add(after_close("Add to Project Paths", icons.new_folder, "project_paths:add", path)) end
    end
  end

  if not folder and not foreign then
    for _, item in ipairs(require("plugins.git_view").add_file_commit_items({}, paths)) do
      add(item == "-" and item or after_close(item.label, item.icon, item.command, table.unpack(item.args)))
    end
  end
  return items
end

return file_menu
