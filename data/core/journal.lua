-- The Journal is a small, permanent record of the user's open work: each Pane that opens, closes, snoozes or wakes,
-- and each Snooze. Session Logs hold much more and are soon removed. The Journal is for recovery, so nothing removes it.
-- Each file has one writer: a Project's Workspace key, or "sidebar". Workers load this module, so it needs no editor.
local common = require "core.common"

local journal = {}

-- The conversation file of the last Pi in a Terminal Session. The report stays after Pi ends.
local function pi_conversation(session)
  local file = io.open(table.concat({USERDIR, "terminal-sessions", session .. ".agent"}, PATHSEP), "rb")
  local text = file and file:read(65536)
  if file then file:close() end
  return text and ("\n" .. text):match("\nsession=([^\r\n]+)")
end

-- A line that names a Terminal Session on this PC also gets its Pi conversation, which stays on the disk when the
-- Terminal is gone.
function journal.append(name, lines)
  if #lines == 0 then return true end
  local dir = USERDIR .. PATHSEP .. "journal"
  if not system.get_file_info(dir) then common.mkdirp(dir) end
  local path = dir .. PATHSEP .. common.encode_filename_component(name) .. os.date("-%Y-%m.log")
  local file, err = io.open(path, "ab")
  if not file then return false, err end
  local stamp, text = os.date("%Y-%m-%d %H:%M:%S "), {}
  for index, line in ipairs(lines) do
    local session = line:match(" session=(%x+)")
    local pi = session and #session == 32 and pi_conversation(session)
    text[index] = stamp .. (line .. (pi and " pi=" .. pi or "")):gsub("%c", " ") .. "\n"
  end
  local written, write_err = file:write(table.concat(text))
  local closed, close_err = file:close()
  return written ~= nil and closed ~= nil, write_err or close_err
end

return journal
