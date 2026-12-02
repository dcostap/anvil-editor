-- Shared line matching for the UI slices and long-line workers.
local encoded_data = require "core.encoded_data"
local fuzzy = require "fuzzy"
local line_search = require "line_search"

local scan = {}

function scan.compile(query, is_regex, case_sensitive, ignore_accents)
  local compiled
  if is_regex then
    local ok, result = pcall(regex.compile, query, case_sensitive and "" or "i")
    if not ok or not result then return nil, "Invalid regex" end
    compiled = result
  elseif ignore_accents then
    compiled = fuzzy.literal(query, { case_sensitive = case_sensitive })
  elseif not case_sensitive then
    query = query:lower()
  end
  return { query = query, regex = is_regex, case_sensitive = case_sensitive, compiled = compiled }
end

function scan.line(text, search, emit, checkpoint)
  local source = (not search.compiled and not search.case_sensitive) and text:lower() or text
  local pos = 1
  while pos <= #source do
    local s, e
    if search.regex then
      s, e = regex.find_offsets(search.compiled, source, pos)
    elseif search.compiled then
      s, e = search.compiled:find(source, pos)
    else
      s, e = source:find(search.query, pos, true)
    end
    if not s then break end
    -- Matches inside encoded data, such as a pasted base64 image, are not text.
    if encoded_data.covers(text, s) then
      pos = encoded_data.run_end(text, s) + 1
    else
      if e and e >= s and (e ~= #source or s ~= e) then
        local splits_mark = not search.compiled and (text:byte(e + 1) or 0) >= 128
          and line_search.before_combining_mark(text, e + 1)
        if not splits_mark then emit(s, e == #source and e or e + 1) end
      end
      pos = math.max((e or s) + 1, s + 1)
    end
    if checkpoint then checkpoint() end
  end
  if checkpoint then checkpoint() end
end

return scan
