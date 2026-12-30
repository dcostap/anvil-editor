-- Adds up the lines of files, as Git counts the lines of a new file. A binary file has none.
local worker = {}

-- Git looks for a zero byte in this much of a file, to tell that it is binary.
local HEAD = 8000
-- Files after this many bytes do not count, so a large folder without a .gitignore entry stays cheap.
local BUDGET = 32 * 1024 * 1024

function worker.run(payload, context)
  local lines, budget = 0, BUDGET
  for _, path in ipairs(payload.paths) do
    if context.cancelled() or budget <= 0 then break end
    local file = io.open(path, "rb")
    local text = file and file:read(HEAD)
    if text and not text:find("\0", 1, true) then
      while text do
        budget = budget - #text
        local _, breaks = text:gsub("\n", "")
        lines = lines + breaks
        local rest = budget > 0 and file:read(65536)
        if not rest and text:sub(-1) ~= "\n" then lines = lines + 1 end
        text = rest
      end
    end
    if file then file:close() end
  end
  context.send {type = "final", payload = {lines = lines}}
end

return worker
