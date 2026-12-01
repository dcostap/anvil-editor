-- File locations in command output, such as a Terminal's text or a Quick Command's output. A worker
-- (`core.workers.command_output`) parses the text and checks each path on disk. In a Project on a Machine the paths
-- name the Machine's files, which do not exist on this PC's disk. So there the worker only parses, and this process
-- resolves the paths against the Machine's file lists.
local core = require "core"
local location_list = require "core.file_location_list"

local command_locations = {}

-- Submits a scan to `pool`. `scan` has `text`, `command`, `root` and `is_stale()`, and these callbacks:
-- `on_done(text, locations)` with the scanned text and the decoded locations, `on_failed(reason)`, and the optional
-- `on_stale` and `on_cancelled`. Returns the worker handle, or nil and an error.
function command_locations.submit(pool, scan)
  local machine = require("core.fs").machine ~= nil
  local result
  return pool:submit {
    kind = "core.workers.command_output",
    priority = "interactive",
    payload = { text = scan.text, command_text = scan.command, root = not machine and scan.root or nil,
      resolve = not machine },
    is_stale = scan.is_stale,
    on_result = function(message) result = message.payload end,
    on_complete = function()
      if not result then return scan.on_failed("worker returned no output") end
      if result.locations then return scan.on_done(result.text, location_list.decode(result.locations)) end
      -- A Machine's file lists arrive later, so the resolution waits in a thread.
      core.add_thread(function()
        local points = location_list.new(result.candidates, scan.root, "terminal-location", scan.is_stale,
          { wait = true })
        if points and not scan.is_stale() then scan.on_done(result.text, points) end
      end)
    end,
    on_error = function(message) scan.on_failed(message.error) end,
    on_stale = scan.on_stale,
    on_cancelled = scan.on_cancelled,
  }
end

return command_locations
