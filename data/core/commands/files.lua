local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"

-- Commands on a path, for a list of files that is not a File Tree.
command.add(function(path) return type(path) == "string" and path ~= "" end, {
  ["file:rename"] = function(path)
    local file_ops = require "core.file_ops"
    local old_name = common.basename(path)
    core.global_prompt_bar:enter("Rename", {
      text = old_name,
      select_text = true,
      submit = function(text)
        local name = text:match("^%s*(.-)%s*$")
        if name == "" or name == old_name then return end
        local target = common.normalize_path(common.dirname(path) .. PATHSEP .. name)
        file_ops.run(path, function()
          local info = file_ops.info(path)
          local moved, err = file_ops.move(path, target)
          if not moved then
            core.error("Cannot rename %s: %s", path, err)
            return
          end
          file_ops.follow_move(path, target, info and info.type)
          core.log("Renamed %s to %s", path, target)
        end)
      end,
    })
  end,
})

command.add(function(paths) return type(paths) == "table" and type(paths[1]) == "string" end, {
  ["file:delete"] = function(paths)
    local file_ops = require "core.file_ops"
    local trash = file_ops.trashes(config.plugins.filetree.delete_to_trash)
    local names = {}
    for i, path in ipairs(paths) do names[i] = common.home_encode(path) end
    core.nag_view:show(trash and "Move to Recycle Bin?" or "Delete Permanently?", table.concat(names, "\n"), {
      { text = "Delete", default_yes = true },
      { text = "Cancel", default_no = true },
    }, function(option)
      if not option.default_yes then return end
      file_ops.run(paths[1], function()
        local deleted, err = file_ops.delete(paths, trash)
        if not deleted then
          core.error("Cannot delete: %s", err)
          return
        end
        for _, path in ipairs(paths) do core.log("%s %s", trash and "Trashed" or "Deleted", path) end
      end, trash)
    end)
  end,
})

command.add(nil, {
  ["core:create_directory"] = function()
    core.global_prompt_bar:enter("New directory name", {
      submit = function(text)
        local directory = common.home_expand(common.sanitize_prompt_path(text))
        local fs = require "core.fs"
        local file_ops = require "core.file_ops"
        -- This process's folder is not on the Machine, so a relative name starts at the Project.
        if fs.machine and not common.is_absolute_path(directory) then
          directory = core.project_absolute_path(directory)
        end
        file_ops.run(directory, function()
          local success, err, path = file_ops.mkdirp(directory)
          if not success then
            core.error("cannot create directory %q: %s", path, err)
          else
            command.perform("filetree:sync_path",
              not fs.on_machine(directory) and system.absolute_path(directory) or directory)
          end
        end)
      end
    })
  end,
})
