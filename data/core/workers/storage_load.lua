-- Read storage keys of one module away from the UI thread.
local worker = {}

function worker.run(payload, context)
  USERDIR = payload.userdir
  local storage = require "core.storage"
  local values = {}
  for _, key in ipairs(payload.keys) do values[key] = storage.load(payload.module, key) end
  context.send { type = "final", payload = { values = values } }
end

return worker
