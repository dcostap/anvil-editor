-- Reads the clipboard's text when it is at most `max` characters.
local worker = {}

function worker.run(payload, context)
  context.send { type = "final", payload = { text = system.read_clipboard_text(payload.max) } }
end

return worker
