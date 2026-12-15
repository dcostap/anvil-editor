local model = require "plugins.diff.model"

-- Buffer lines already include their newline. Keep the final blank line and
-- all source bytes exactly as they appeared in the snapshot.
local function lines(text)
  local result = {}
  for line in text:gmatch("[^\n]*\n") do result[#result + 1] = line end
  return result
end

local function run(payload, job)
  local a, b = lines(payload.text[1]), lines(payload.text[2])
  if job.cancelled() then return end
  local tags = {}
  for edit in model.line_edits(a, b, payload.mode) do
    tags[#tags + 1] = edit.tag:sub(1, 1)
    if #tags % 1024 == 0 and job.cancelled() then return end
  end
  job.send { type = "final", payload = table.concat(tags) }
end

return { run = run }
