-- Appends one part of a download to its partial file. The last part also gives the file its final name.
local worker = {}

local function append(payload)
  local file, err = io.open(payload.path, "ab")
  if not file then return nil, err end
  local ok, write_err = file:write(payload.bytes)
  local closed, close_err = file:close()
  if not ok or not closed then return nil, write_err or close_err end
  if payload.final_path then return os.rename(payload.path, payload.final_path) end
  return true
end

function worker.run(payload, context)
  local ok, err = append(payload)
  context.send { type = "final", payload = { error = not ok and tostring(err) or nil } }
end

return worker
