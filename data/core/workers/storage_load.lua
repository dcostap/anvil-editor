-- Read storage keys of one module away from the UI thread.
local worker = {}

function worker.run(payload, context)
  USERDIR = payload.userdir
  local storage = require "core.storage"
  local values, errors = {}, {}
  for _, key in ipairs(payload.keys) do values[key], errors[key] = storage.load(payload.module, key) end
  context.send { type = "final", payload = { values = values, errors = errors } }
end

return worker
