-- Absolute file paths in a line of prose, for a View that shows them as links.
local M = {}

-- A character that cannot be in a Windows path, or that quotes one.
local STOP = '["<>|?*\n\r\t`]'
-- A path with spaces can end at each of them. Longer text than this is not a path.
local MAX_ENDS, MAX_LENGTH = 12, 400

local function starts(line, from)
  local windows = line:find("%f[%w]%a:[\\/][^%s\\/]", from)
  local posix = line:find("%f[^%s%z(]/[%w%._~%-]+/", from)
  if not (windows and posix) then return windows or posix end
  return math.min(windows, posix)
end

---Returns `{col1, col2, path, name}` for each absolute path in `line` that `accept(path)` takes. `col2` is exclusive. The
---longest accepted path wins, so a path can contain spaces, and a sentence can go on after it.
function M.find(line, accept)
  local found, from = {}, 1
  while true do
    local first = starts(line, from)
    if not first then return found end
    -- The colon of the drive is the only one in a path.
    local limit = math.min(#line + 1, first + MAX_LENGTH, line:find(STOP, first) or math.huge, line:find(":", first + 2, true) or math.huge)
    local ends, at = {}, first
    while #ends < MAX_ENDS do
      local space = line:find(" ", at, true)
      if not space or space >= limit then ends[#ends + 1] = limit; break end
      ends[#ends + 1], at = space, space + 1
    end
    from = ends[1]
    for i = #ends, 1, -1 do
      -- Punctuation of the sentence can follow the path.
      local path = line:sub(first, ends[i] - 1):gsub("[%s%.,;!')%]}]+$", "")
      if #path > 3 and accept(path) then
        found[#found + 1] = {col1 = first, col2 = first + #path, path = path, name = path:match("([^/\\]+)[/\\]*$") or path}
        from = first + #path
        break
      end
    end
  end
end

---Opens an image in the Image Overlay. Another file or a folder shows its menu at (x, y).
function M.open(path, x, y)
  if require("core.image_formats").is_supported(path) and require("core.image_overlay").open(path) then return end
  local items = require("core.file_link_menu").items(path)
  if items then require("core.context_menu").open(x, y, items) end
end

return M
