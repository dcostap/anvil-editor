---Utility functions.
---@class core.common
local common = {}
local native_fuzzy = require "fuzzy"


---Checks if the byte at offset is a UTF-8 continuation byte.
---
---UTF-8 encodes code points in 1 to 4 bytes.
---For a multi-byte sequence, each byte following the start byte is a continuation byte.
---@param s string
---@param offset? integer The offset of the string to start searching. Defaults to 1.
---@return boolean
function common.is_utf8_cont(s, offset)
  local byte = s:byte(offset or 1)
  return byte >= 0x80 and byte < 0xc0
end


---Returns an iterator that yields a UTF-8 character on each iteration.
---@param text string
---@return fun(): string
function common.utf8_chars(text)
  return text:gmatch("[%z\x01-\x7f\xc2-\xf4][\x80-\xbf]*")
end


---Clamps the number n between lo and hi.
---@param n number
---@param lo number
---@param hi number
---@return number
function common.clamp(n, lo, hi)
  return math.max(math.min(n, hi), lo)
end


---Returns a new table containing the contents of b merged into a.
---@param a table|nil
---@param b table?
---@return table
function common.merge(a, b)
  a = type(a) == "table" and a or {}
  local t = {}
  for k, v in pairs(a) do
    t[k] = v
  end
  if b and type(b) == "table" then
    for k, v in pairs(b) do
      t[k] = v
    end
  end
  return t
end


---Returns the value of a number rounded to the nearest integer.
---@param n number
---@return number
function common.round(n)
  return n >= 0 and math.floor(n + 0.5) or math.ceil(n - 0.5)
end


---Returns the first index where a subtable in tbl has prop set.
---If none is found, nil is returned.
---@param tbl table
---@param prop any
---@return number|nil
function common.find_index(tbl, prop)
  for i, o in ipairs(tbl) do
    if o[prop] then return i end
  end
end


---Returns a value between a and b on a linear scale, based on the
---interpolation point t.
---
---If a and b are tables, a table containing the result for all the
---elements in a and b is returned.
---@param a number
---@param b number
---@param t number
---@return number
---@overload fun(a: table, b: table, t: number): table
function common.lerp(a, b, t)
  if type(a) ~= "table" then
    return a + (b - a) * t
  end
  local res = {}
  for k, v in pairs(b) do
    res[k] = common.lerp(a[k], v, t)
  end
  return res
end


---Returns the euclidean distance between two points.
---@param x1 number
---@param y1 number
---@param x2 number
---@param y2 number
---@return number
function common.distance(x1, y1, x2, y2)
    return math.sqrt(((x2-x1) ^ 2)+((y2-y1) ^ 2))
end


---Parses a CSS color string.
---
---Only these formats are supported:
---* `rgb(r, g, b)`
---* `rgba(r, g, b, a)`
---* `#rrggbbaa`
---* `#rrggbb`
---@param str string
---@return number r
---@return number g
---@return number b
---@return number a
function common.color(str)
  local r, g, b, a = str:match("^#(%x%x)(%x%x)(%x%x)(%x?%x?)$")
  if r then
    r = tonumber(r, 16)
    g = tonumber(g, 16)
    b = tonumber(b, 16)
    a = tonumber(a, 16) or 0xff
  elseif str:match("rgba?%s*%([%d%s%.,]+%)") then
    local f = str:gmatch("[%d.]+")
    r = tonumber(f() or 0)
    g = tonumber(f() or 0)
    b = tonumber(f() or 0)
    a = tonumber(f() or 1) * 0xff
  else
    error(string.format("bad color string '%s'", str))
  end
  return r, g, b, a
end


---Converts an RGB color value to HSV. Conversion formula
---adapted from http://en.wikipedia.org/wiki/HSV_color_space.
---Assumes r, g, and b are contained in the set [0, 255] and
---returns h, s, and v in the set [0, 1].
---@param rgba renderer.color
---@return table hsva The HSV representation
function common.rgb_to_hsv(rgba)
  local r, g, b, a = rgba[1], rgba[2], rgba[3], rgba[4]
  r, g, b, a = r / 255, g / 255, b / 255, a / 255
  local max, min = math.max(r, g, b), math.min(r, g, b)
  local h, s, v
  v = max

  local d = max - min
  if max == 0 then s = 0 else s = d / max end

  if max == min then
    h = 0 -- achromatic
  else
    if max == r then
    h = (g - b) / d
    if g < b then h = h + 6 end
    elseif max == g then h = (b - r) / d + 2
    elseif max == b then h = (r - g) / d + 4
    end
    h = h / 6
  end

  return {h, s, v, a}
end


---Converts an HSV color value to RGB. Conversion formula
---adapted from http://en.wikipedia.org/wiki/HSV_color_space.
---Assumes h, s, and v are contained in the set [0, 1] and
---returns r, g, and b in the set [0, 255].
---@param h number The hue
---@param s number The saturation
---@param v number The brightness
---@param a number The alpha
---@return renderer.color rgba The RGB representation
function common.hsv_to_rgb(h, s, v, a)
  local r, g, b

  local i = math.floor(h * 6);
  local f = h * 6 - i;
  local p = v * (1 - s);
  local q = v * (1 - f * s);
  local t = v * (1 - (1 - f) * s);

  i = i % 6

  if i == 0 then r, g, b = v, t, p
  elseif i == 1 then r, g, b = q, v, p
  elseif i == 2 then r, g, b = p, v, t
  elseif i == 3 then r, g, b = p, q, v
  elseif i == 4 then r, g, b = t, p, v
  elseif i == 5 then r, g, b = v, p, q
  end

  return {math.ceil(r * 255), math.ceil(g * 255), math.ceil(b * 255), math.ceil(a * 255)}
end


---Combine two colors to create a new color based on their transparency.
---@param dst renderer.color
---@param src renderer.color
---@return renderer.color blended_color
function common.blend_colors(dst, src)
  local ia = 0xff - src[4]
  local blended = {}
  blended[1] = math.floor((src[1] * src[4] + dst[1] * ia) / 255)
  blended[2] = math.floor((src[2] * src[4] + dst[2] * ia) / 255)
  blended[3] = math.floor((src[3] * src[4] + dst[3] * ia) / 255)
  return blended
end


---Makes a color brighter by the given percentage.
---@param rgba renderer.color
---@param percent integer
---@return renderer.color
function common.lighten_color(rgba, percent)
  return common.blend_colors(rgba, {255, 255, 255, 255 * (percent / 100)})
end


---Makes a color darker by the given percentage.
---@param rgba renderer.color
---@param percent integer
---@return renderer.color
function common.darken_color(rgba, percent)
  return common.blend_colors(rgba, {0, 0, 0, 255 * (percent / 100)})
end


---Splices a numerically indexed table.
---This function mutates the original table.
---@param t any[]
---@param at number Index at which to start splicing.
---@param remove number Number of elements to remove.
---@param insert? any[] A table containing elements to insert after splicing.
---Moves `a1[f..e]` to `a2[t..]` like Lua 5.3 `table.move`, and returns `a2`.
---The compatibility `table.move` reads and writes each element through the C
---API. This loop is compiled by the JIT and is much faster on large arrays.
---@param a1 table
---@param f integer
---@param e integer
---@param t integer
---@param a2? table
---@return table
function common.move(a1, f, e, t, a2)
  a2 = a2 or a1
  if e >= f then
    local d = t - f
    if t > e or t <= f or a2 ~= a1 then
      for i = f, e do a2[i + d] = a1[i] end
    else
      for i = e, f, -1 do a2[i + d] = a1[i] end
    end
  end
  return a2
end


function common.splice(t, at, remove, insert)
  assert(remove >= 0, "bad argument #3 to 'splice' (non-negative value expected)")
  insert = insert or {}
  local len = #insert
  if remove ~= len then common.move(t, at + remove, #t + remove, at + len) end
  common.move(insert, 1, len, at, t)
end


local function fuzzy_item_text(item)
  return type(item) == "table" and tostring(item.text) or tostring(item)
end

local function compare_text(a, b)
  return fuzzy_item_text(a) < fuzzy_item_text(b)
end

local function fuzzy_match_items(items, needle, files)
  needle = (PLATFORM == "Windows" and files) and needle:gsub('/', PATHSEP) or needle
  if needle == "" then
    local res = {}
    for _, item in ipairs(items) do table.insert(res, item) end
    if not files then table.sort(res, compare_text) end
    return res
  end

  local texts = {}
  for i, item in ipairs(items) do texts[i] = fuzzy_item_text(item) end
  local matches = native_fuzzy.filter(texts, needle, {
    mode = files and "path" or "generic",
    limit = #items,
    spans = false
  })
  local res = {}
  for _, match in ipairs(matches) do res[#res+1] = items[match.index] end
  return res
end


---Performs fuzzy matching.
---
---If the haystack is a string, a numeric score is returned, or nil on no match. </br>
---If the haystack is a table, a table containing the haystack sorted from best
---to worst match is returned.
---@param haystack string
---@param needle string
---@param files? boolean If true, path-aware matching/ranking is used.
---@return number
---@overload fun(haystack: string[], needle: string, files?: boolean): string[]
function common.fuzzy_match(haystack, needle, files)
  if type(haystack) == "table" then
    return fuzzy_match_items(haystack, needle, files)
  end
  needle = (PLATFORM == "Windows" and files) and needle:gsub('/', PATHSEP) or needle
  return native_fuzzy.score(tostring(haystack), needle, { mode = files and "path" or "generic" })
end


---Performs fuzzy matching and returns recently used strings if needed.
---
---If the needle is empty, then a list of recently used strings
---are added to the result, followed by strings from the haystack.
---@param haystack string[]
---@param recents string[]
---@param needle string
---@return string[]
function common.fuzzy_match_with_recents(haystack, recents, needle)
  if needle == "" then
    local recents_ext = {}
    for i = 1, #recents do
      table.insert(recents_ext, recents[i])
    end
    local others = common.fuzzy_match(haystack, "", true)
    for i = 1, #others do
      table.insert(recents_ext, others[i])
    end
    return recents_ext
  else
    return fuzzy_match_items(haystack, needle, true)
  end
end


local function list_dir_path_variants(path)
  local files = system.list_dir(path)
  if PLATFORM ~= "Windows" then return files, path end
  if files and #files > 0 then return files, path end

  local slash_path = path:gsub("\\", "/")
  if slash_path ~= path then
    local slash_files = system.list_dir(slash_path)
    if slash_files and #slash_files > 0 then return slash_files, slash_path end
    files = files or slash_files
  end

  local backslash_path = path:gsub("/", "\\")
  if backslash_path ~= path then
    local backslash_files = system.list_dir(backslash_path)
    if backslash_files and #backslash_files > 0 then return backslash_files, backslash_path end
    files = files or backslash_files
  end

  return files, path
end

-- A Project process on a Machine sets this (`core.fs`). `list(path)` gives the entries of a Machine folder,
-- or nil for other folders. `root` is the folder of relative paths, because this process's folder is not on
-- the Machine.
common.machine_listing = nil
common.posix_machine = false

-- A Linux Project keeps its absolute paths in the Machine's spelling. Windows drive and UNC
-- paths still name local state. UI code may have joined a relative name with PATHSEP.
function common.posix_machine_path(path)
  return common.posix_machine and path:sub(1, 1) == "/" and path:sub(2, 2) ~= "/"
end

function common.folder_prefix(path)
  local sep = common.posix_machine_path(path) and "/" or PATHSEP
  return path:sub(-1) == sep and path or path .. sep
end

local function list_dir_info_path_variants(path, limit, entry_type, name_prefix)
  local machine_entries = common.machine_listing and common.machine_listing.list(path)
  if machine_entries then return machine_entries, path end
  if not system.list_dir_info then return nil, path end
  local native_limit = limit or 2147483647
  local entries = system.list_dir_info(
    path, native_limit, entry_type, name_prefix
  )
  if PLATFORM ~= "Windows" then return entries, path end
  if entries and #entries > 0 then return entries, path end

  local slash_path = path:gsub("\\", "/")
  if slash_path ~= path then
    local slash_entries = system.list_dir_info(
      slash_path, native_limit, entry_type, name_prefix
    )
    if slash_entries and #slash_entries > 0 then
      return slash_entries, slash_path
    end
    entries = entries or slash_entries
  end

  local backslash_path = path:gsub("/", "\\")
  if backslash_path ~= path then
    local backslash_entries = system.list_dir_info(
      backslash_path, native_limit, entry_type, name_prefix
    )
    if backslash_entries and #backslash_entries > 0 then
      return backslash_entries, backslash_path
    end
    entries = entries or backslash_entries
  end

  return entries, path
end

---Returns a list of paths that are relative to the input path.
---
---If a root directory is specified, the function returns paths
---that are relative to the root directory.
---@param text string The input path.
---@param root? string The root directory.
---@param limit? integer Maximum suggestions to return.
---@return string[]
function common.path_suggest(text, root, limit)
  if not root and common.machine_listing and not common.is_absolute_path(text) then
    root = common.machine_listing.root
  end
  if root and ((PLATFORM == "Windows" and not root:match("[/\\]$")) or (PLATFORM ~= "Windows" and root:sub(-1) ~= PATHSEP)) then
    root = root .. PATHSEP
  end

  local pathsep = PATHSEP
  if PLATFORM == "Windows" then
    pathsep = "\\/"
  end
  local path, name = text:match("^(.-)([^"..pathsep.."]*)$")
  local clean_dotslash = false
  -- ignore root if path is absolute
  local is_absolute = common.is_absolute_path(text)
  if not is_absolute then
    if path == "" then
      path = root or "."
      clean_dotslash = not root
    else
      path = (root or "") .. path
    end
  end

  -- On Windows allow both slash styles, even when Anvil's PATHSEP is '/'.
  -- Do not append another separator after a pasted backslash path like
  -- C:\foo\; that produced mixed trailing separators and broke listing.
  if (PLATFORM == "Windows" and not path:match("[/\\]$")) or
     (PLATFORM ~= "Windows" and path:sub(-1) ~= PATHSEP) then
    path = path .. PATHSEP
  end
  local input_ends_with_separator = PLATFORM == "Windows" and text:match("[/\\]$") ~= nil
    or PLATFORM ~= "Windows" and text:sub(-1) == PATHSEP
  local entries, list_path = list_dir_info_path_variants(
    path, limit, nil, name
  )
  local files
  if not entries then
    files, list_path = list_dir_path_variants(path)
    files = files or {}
  end
  local compare_text = text
  local compare_root = root
  if PLATFORM == "Windows" then
    compare_text = compare_text:gsub("[/\\]", PATHSEP)
    if compare_root then compare_root = compare_root:gsub("[/\\]", PATHSEP) end
  end
  local res = {}
  for _, item in ipairs(entries or files) do
    local entry_name = entries and item.name or item
    local file = list_path .. entry_name
    local suggestion = file
    if compare_root then
      local match_file = PLATFORM == "Windows"
        and suggestion:gsub("[/\\]", PATHSEP) or suggestion
      local s, e = match_file:find(compare_root, nil, true)
      if s == 1 then
        suggestion = match_file:sub(e + 1)
      end
    elseif clean_dotslash then
      local s, e = suggestion:find("." .. PATHSEP, nil, true)
      if s == 1 then
        suggestion = suggestion:sub(e + 1)
      end
    end
    local compare_suggestion = suggestion
    if PLATFORM == "Windows" then
      compare_suggestion = compare_suggestion:gsub("[/\\]", PATHSEP)
    end
    if input_ends_with_separator
        or compare_suggestion:lower():find(compare_text:lower(), nil, true) == 1 then
      local info = entries and item or system.get_file_info(file)
      if info then
        if info.type == "dir" then
          suggestion = suggestion .. PATHSEP
        end
        table.insert(res, suggestion)
        if limit and #res >= limit then break end
      end
    end
  end
  return res
end


---Returns a list of directories that are related to a path.
---@param text string The input path.
---@param root string The path to relate to.
---@param limit? integer Maximum suggestions to return.
---@return string[]
function common.dir_path_suggest(text, root, limit)
  local pathsep = PATHSEP
  if PLATFORM == "Windows" then
    pathsep = "\\/"
  end
  local path, name = text:match("^(.-)([^"..pathsep.."]*)$")
  path = path == "" and (root or ".") or path
  path = path:gsub("[/\\]$", "") .. PATHSEP
  local entries, list_path = list_dir_info_path_variants(
    path, name == "" and limit or nil, "dir"
  )
  local files
  if not entries then
    files, list_path = list_dir_path_variants(path)
    files = files or {}
  end
  local compare_text = text
  if PLATFORM == "Windows" then
    compare_text = compare_text:gsub("[/\\]", PATHSEP)
  end
  local res = {}
  for _, item in ipairs(entries or files) do
    local name = entries and item.name or item
    local file = list_path .. name
    local compare_file = file
    if PLATFORM == "Windows" then compare_file = compare_file:gsub("[/\\]", PATHSEP) end
    if compare_file:lower():find(compare_text:lower(), nil, true) == 1 then
      local is_directory = entries ~= nil
      if not is_directory then
        local info = system.get_file_info(file)
        is_directory = info and info.type == "dir"
      end
      if is_directory then
        table.insert(res, file)
        if limit and #res >= limit then break end
      end
    end
  end
  return res
end


---Filters a list of paths to find those that are related to the input path.
---@param text string The input path.
---@param dir_list string[] A list of paths to filter.
---@return string[]
function common.dir_list_suggest(text, dir_list)
  local path, name = text:match("^(.-)([^"..PATHSEP.."]*)$")
  local res = {}
  for _, dir_path in ipairs(dir_list) do
    if dir_path:lower():find(text:lower(), nil, true) == 1 then
      table.insert(res, dir_path)
    end
  end
  return res
end


---Matches a string against a list of patterns.
---
---If a match was found, its start and end index is returned.
---Otherwise, false is returned.
---@param text string
---@param pattern string|string[]
---@param ... any Other options for string.find().
---@return number|boolean start_index
---@return number|nil end_index
function common.match_pattern(text, pattern, ...)
  if type(pattern) == "string" then
    return text:find(pattern, ...)
  end
  for _, p in ipairs(pattern) do
    local s, e = common.match_pattern(text, p, ...)
    if s then return s, e end
  end
  return false
end


---Draws text onto the window.
---The function returns the X and Y coordinates of the bottom-right
---corner of the text.
---@param font renderer.font
---@param color renderer.color
---@param text string
---@param align string
---| '"left"'   # Align text to the left of the bounding box
---| '"right"'  # Align text to the right of the bounding box
---| '"center"' # Center text in the bounding box
---@param x number
---@param y number
---@param w number
---@param h number
---@return number x_advance
---@return number y_advance
---@return number x
---@return number y
function common.draw_text(font, color, text, align, x,y,w,h)
  local th = font:get_height()
  if align == "center" then
    x = x + (w - font:get_width(text)) / 2
  elseif align == "right" then
    x = x + (w - font:get_width(text))
  end
  y = common.round(y + (h - th) / 2)
  return renderer.draw_text(font, text, x, y, color), y + th, x, y
end


---Prints the execution time of a function.
---
---The execution time and percentage of frame time
---for the function is printed to standard output. </br>
---The frame rate is always assumed to be 60 FPS, thus
---a value of 100% would mean that the benchmark took
---1/60 of a second to execute.
---@param name string
---@param fn fun(...: any): any
---@return any # The result returned by the function
function common.bench(name, fn, ...)
  local start = system.get_time()
  local res = fn(...)
  local t = system.get_time() - start
  local ms = t * 1000
  local per = (t / (1 / 60)) * 100
  print(string.format("*** %-16s : %8.3fms %6.2f%%", name, ms, per))
  return res
end


---Print debugging information about the caller at a given stack level.
---
---This function retrieves and prints:
---  * Source file of the call
---  * Line number within that file
---  * Name of the calling function (if available)
---
---Useful for tracing execution flow.
---
---Stack levels:
---  1 = get_caller_info()
---  2 = the function that called get_caller_info()
---  3 = that function’s caller (default)
---
---@param stacklevel? integer The stack frame to inspect. Defaults to 3.
function common.get_caller_info(stacklevel)
  local lvl = stacklevel or 3
  local info = debug.getinfo(lvl, "nSl")
  if not info then
    print(string.format("Caller info unavailable (stack level %d).", lvl))
    return
  end
  -- Normalize the source: strip leading '@'
  local source = info.source
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  print("Caller info:")
  print(string.format("  File    : %s", source))
  print(string.format("  Line    : %d", info.currentline or -1))
  print(string.format("  Function: %s", info.name or "(anonymous)"))
end


-- From gvx/Ser
local oddvals = {[tostring(1/0)] = "1/0", [tostring(-1/0)] = "-1/0", [tostring(-(0/0))] = "-(0/0)", [tostring(0/0)] = "0/0"}

local string_escapes = {
  ["\a"] = "\\a", ["\b"] = "\\b", ["\t"] = "\\t", ["\n"] = "\\n", ["\v"] = "\\v", ["\f"] = "\\f",
  ["\r"] = "\\r", ["\\"] = "\\\\", ['"'] = '\\"',
}

local function serialize(val, pretty, indent_str, escape, sort, limit, level)
  local space = pretty and " " or ""
  local indent = pretty and string.rep(indent_str, level) or ""
  local newline = pretty and "\n" or ""
  local ty = type(val)
  if ty == "string" then
    if escape then
      return '"' .. val:gsub('[%c"\\]', function(c)
        return string_escapes[c] or string.format("\\%03d", c:byte())
      end) .. '"'
    end
    return string.format("%q", val)
  elseif ty == "table" then
    -- early exit
    if level >= limit then return tostring(val) end
    local next_indent = pretty and (indent .. indent_str) or ""
    local t = {}
    for k, v in pairs(val) do
      table.insert(t,
        next_indent .. "[" ..
          serialize(k, pretty, indent_str, escape, sort, limit, level + 1) ..
        "]" .. space .. "=" .. space .. serialize(v, pretty, indent_str, escape, sort, limit, level + 1))
    end
    if #t == 0 then return "{}" end
    if sort then table.sort(t) end
    return "{" .. newline .. table.concat(t, "," .. newline) .. newline .. indent .. "}"
  end
  if ty == "number" then
    -- tostring is locale-dependent, so we need to replace an eventual `,` with `.`
    local res, _ = tostring(val):gsub(",", ".")
    -- handle inf/nan
    return oddvals[res] or res
  end
  return tostring(val)
end


---@class common.serializeoptions
---@field pretty? boolean Enables pretty printing.
---@field indent_str? string The indentation character to use. Defaults to `"  "`.
---@field escape? boolean Uses normal escape characters ("\n") instead of decimal escape sequences ("\10").
---@field limit? number Limits the depth when serializing nested tables. Defaults to `math.huge`.
---@field sort? boolean Sorts the output if it is a sortable table.
---@field initial_indent? number The initial indentation level. Defaults to 0.

---Serializes a value into a Lua string that is loadable with load().
---
---Only these basic types are supported:
---* nil
---* boolean
---* number (except very large numbers and special constants, e.g. `math.huge`, `inf` and `nan`)
---* integer
---* string
---* table
---
---@param val any
---@param opts? common.serializeoptions
---@return string
function common.serialize(val, opts)
  opts = opts or {}
  local indent_str = opts.indent_str or "  "
  local initial_indent = opts.initial_indent or 0
  local indent = opts.pretty and string.rep(indent_str, initial_indent) or ""
  local limit = (opts.limit or math.huge) + initial_indent
  return indent .. serialize(val, opts.pretty, indent_str,
                   opts.escape, opts.sort, limit, initial_indent)
end


---Returns the last portion of a path.
---@param path string
---@return string
function common.basename(path)
  if common.posix_machine_path(path) then return path:match("[^/\\]+$") or path end
  -- a path should never end by / or \ except if it is '/' (unix root) or
  -- 'X:\' (windows drive)
  return path:match("[^"..PATHSEP.."]+$") or path
end


---Returns the directory name of a path.
---If the path doesn't have a directory, this function may return nil.
---@param path string
---@return string|nil
function common.dirname(path)
  if common.posix_machine_path(path) then return path:match("(.+)[/\\][^/\\]+$") or path ~= "/" and "/" or nil end
  local dirname = path:match("(.+)["..PATHSEP.."][^"..PATHSEP.."]+$")
  if not dirname and PLATFORM ~= "Windows" and path:sub(1, 1) == PATHSEP then
    return PATHSEP
  end
  return dirname
end


local windows_reserved_filenames = {
  CON = true, PRN = true, AUX = true, NUL = true,
  COM1 = true, COM2 = true, COM3 = true, COM4 = true, COM5 = true,
  COM6 = true, COM7 = true, COM8 = true, COM9 = true,
  LPT1 = true, LPT2 = true, LPT3 = true, LPT4 = true, LPT5 = true,
  LPT6 = true, LPT7 = true, LPT8 = true, LPT9 = true,
}

---Returns true when a filename uses a reserved Windows device name.
---@param filename string
---@return boolean
function common.is_windows_reserved_filename(filename)
  local normalized = tostring(filename or ""):gsub("[ .]+$", "")
  local stem = normalized:match("^([^.]+)") or normalized
  return windows_reserved_filenames[stem:upper()] == true
end

---Returns true when a path contains a reserved Windows device name.
---@param path string
---@return boolean
function common.path_has_windows_reserved_filename(path)
  for component in tostring(path or ""):gmatch("[^/\\]+") do
    if common.is_windows_reserved_filename(component) then return true end
  end
  return false
end

local function percent_encode_byte(ch)
  return string.format("%%%02X", ch:byte())
end

---Encodes arbitrary text into a filesystem-safe filename component.
---The encoding is byte-stable and avoids collisions with unencoded percent
---escapes, path separators, Windows-invalid characters, trailing dots/spaces,
---and Windows reserved device names.
---@param text string|number
---@return string
function common.encode_filename_component(text)
  local encoded = tostring(text or ""):gsub("([^A-Za-z0-9._ -])", percent_encode_byte)
  encoded = encoded:gsub("[ .]+$", function(s)
    return (s:gsub(".", percent_encode_byte))
  end)
  if encoded == "" then return "%00" end
  if common.is_windows_reserved_filename(encoded) then
    encoded = percent_encode_byte(encoded:sub(1, 1)) .. encoded:sub(2)
  end
  return encoded
end

---Decodes a filename component produced by encode_filename_component.
---@param text string
---@return string
function common.decode_filename_component(text)
  return tostring(text or ""):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
end


---Returns a path where the user's home directory is replaced by `"~"`.
---@param text string
---@return string
function common.home_encode(text)
  if HOME and string.find(text, HOME, 1, true) == 1 then
    local dir_pos = #HOME + 1
    -- ensure we don't replace if the text is just "$HOME" or "$HOME/" so
    -- it must have a "/" following the $HOME and some characters following.
    if string.find(text, PATHSEP, dir_pos, true) == dir_pos and #text > dir_pos then
      return "~" .. text:sub(dir_pos)
    end
  end
  return text
end


---Returns a list of paths where the user's home directory is replaced by `"~"`.
---@param paths string[] A list of paths to encode
---@return string[]
function common.home_encode_list(paths)
  local t = {}
  for i = 1, #paths do
    t[i] = common.home_encode(paths[i])
  end
  return t
end


---Expands the `"~"` prefix in a path into the user's home directory.
---This function is not guaranteed to return an absolute path.
---@param text string
---@return string
function common.home_expand(text)
  return HOME and text:gsub("^~", HOME) or text
end


---Removes prompt framing from a pasted path while preserving the path itself.
---Useful for path prompts where users often paste quoted paths or clipboard
---text with trailing CR/LF. This intentionally trims only leading/trailing
---whitespace and one layer of matching surrounding quotes; spaces inside the
---path are preserved.
---@param text string|nil
---@return string
function common.sanitize_prompt_path(text)
  text = tostring(text or "")
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  local quote = text:sub(1, 1)
  if (quote == '"' or quote == "'") and text:sub(-1) == quote then
    text = text:sub(2, -2)
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
  end
  return text
end


local function split_on_slash(s, sep_pattern)
  local t = {}
  local sep = sep_pattern or PATHSEP
  if s:match("^["..sep.."]") then
    t[#t + 1] = ""
  end
  for fragment in string.gmatch(s, "([^"..sep.."]+)") do
    t[#t + 1] = fragment
  end
  return t
end


---Normalizes the drive letter in a Windows path to uppercase.
---This function expects an absolute path, e.g. a path from `system.absolute_path`.
---
---This function is needed because the path returned by `system.absolute_path`
---may contain drive letters in upper or lowercase.
---@param filename string|nil The input path.
---@return string|nil
function common.normalize_volume(filename)
  -- The filename argument given to the function is supposed to
  -- come from system.absolute_path and as such should be an
  -- absolute path without . or .. elements.
  -- This function exists because on Windows the drive letter returned
  -- by system.absolute_path is sometimes with a lower case and sometimes
  -- with an upper case so we normalize to upper case.
  if not filename then return end
  if PATHSEP == '\\' then
    local drive, rem = filename:match('^([a-zA-Z]:\\)(.-)'..PATHSEP..'?$')
    if drive then
      return drive:upper() .. rem
    end
  end
  return filename
end


local function is_plain_drive_path(filename)
  return filename:find('^%a:\\') and not filename:find('/', 1, true)
    and not filename:find('\\\\', 1, true) and filename:sub(-1) ~= '\\'
    and not filename:find('\\%.%.?\\') and not filename:find('\\%.%.?$')
end


---Normalizes a path into the same format across platforms.
---
---On Windows, all drive letters are converted to uppercase.
---UNC paths with drive letters are converted back to ordinary Windows paths.
---All path separators (`"/"`, `"\\"`) are converted to platform-specific ones.
---@param filename string|nil
---@return string|nil
function common.normalize_path(filename)
  if not filename then return end
  local volume
  local volume_type
  local sep = PATHSEP
  if common.posix_machine_path(filename) then
    sep, volume, filename = "/", "/", filename:sub(2):gsub("\\", "/")
  elseif PATHSEP == '\\' then
    -- Most indexed paths already have canonical components. Avoid splitting
    -- and rebuilding those paths for every file and every consumer.
    if is_plain_drive_path(filename) then
      local drive = filename:sub(1, 1)
      local upper = drive:upper()
      return drive == upper and filename or (upper .. filename:sub(2))
    end
    filename = filename:gsub('[/\\]', '\\')
    local drive, rem = filename:match('^([a-zA-Z]:\\)(.*)')
    if drive then
      volume, filename = drive:upper(), rem
      volume_type = "drive"
    else
      local unc, unc_rem = filename:match('^(\\\\[^\\]+\\[^\\]+)\\(.*)$')
      if not unc then
        unc = filename:match('^(\\\\[^\\]+\\[^\\]+)$')
        unc_rem = ""
      end
      if unc then
        volume, filename = unc, unc_rem
        volume_type = "unc"
      end
    end
  else
    local relpath = filename:match('^/(.+)')
    if relpath then
      volume, filename = "/", relpath
    end
  end
  local parts = split_on_slash(filename, sep)
  local accu = {}
  for _, part in ipairs(parts) do
    if part == '..' then
      if #accu > 0 and accu[#accu] ~= ".." then
        table.remove(accu)
      elseif volume then
        error("invalid path " .. volume .. filename)
      else
        table.insert(accu, part)
      end
    elseif part ~= '.' then
      table.insert(accu, part)
    end
  end
  local npath = table.concat(accu, sep)
  if volume_type == "unc" then
    return npath == "" and volume or (volume .. PATHSEP .. npath)
  end
  if volume and npath == "" then return volume end
  return (volume or "") .. (npath == "" and PATHSEP or npath)
end


local function compute_path_compare_key(filename)
  -- Scans and joins produce plain drive paths. Normalizing one changes
  -- nothing that lowercasing does not already fold.
  if PATHSEP == '\\' and is_plain_drive_path(filename) then
    return filename:lower()
  end
  if filename:match("^anvil%-machine://%x+//") then return filename end
  if common.posix_machine_path(filename) then return common.normalize_path(filename) end
  local raw =filename:gsub('[/\\]', '\\')
  local raw_trimmed = raw:gsub('\\+$', '')
  local is_unc_root = false
  if raw_trimmed:sub(1, 2) == "\\\\" then
    local share_sep = raw_trimmed:find("\\", 3, true)
    local child_sep = share_sep and raw_trimmed:find("\\", share_sep + 1, true)
    is_unc_root = share_sep ~= nil and child_sep == nil and #raw_trimmed > share_sep
  end
  local ok, normalized = pcall(common.normalize_path, filename)
  filename = ok and normalized or filename
  if PATHSEP == '\\' then
    filename = filename:gsub('[/\\]', '\\')
    if is_unc_root and filename:sub(1, 2) ~= "\\\\" then
      filename = "\\" .. filename
    end
    filename = filename:gsub('^(%a:\\)\\+$', '%1')
    filename = filename:gsub('([^\\])\\+$', '%1')
    return filename:lower()
  end
  filename = filename:gsub('/+$', '')
  return filename ~= "" and filename or PATHSEP
end

-- Views compute keys for every visible row on every frame. A single leading slash has a
-- different meaning in a Linux Project, so discard the cache when switching conventions.
local compare_keys, compare_key_count = {}, 0
local MAX_COMPARE_KEYS = 16384

function common.set_machine_listing(listing)
  local root = listing and listing.root
  local posix = PLATFORM == "Windows" and root ~= nil and root:sub(1, 1) == "/" and root:sub(2, 2) ~= "/"
  if posix ~= common.posix_machine then compare_keys, compare_key_count = {}, 0 end
  common.machine_listing, common.posix_machine = listing, posix
end

---Returns a normalized key for comparing path identity.
---
---On Windows, filesystem path identity is case-insensitive for the normal
---project/workspace use cases in Anvil, so the key is folded to lowercase.
---The key intentionally does not resolve symlinks or short names; it only
---normalizes separators/dot components and platform case rules.
---@param filename string|nil
---@return string|nil
function common.path_compare_key(filename)
  if type(filename) ~= "string" then return end
  if filename == "" then return "" end
  local key = compare_keys[filename]
  if key then return key end
  key = compute_path_compare_key(filename)
  if compare_key_count >= MAX_COMPARE_KEYS then compare_keys, compare_key_count = {}, 0 end
  compare_keys[filename] = key
  compare_key_count = compare_key_count + 1
  return key
end


---Compares two paths using platform path identity semantics.
---@param a string|nil
---@param b string|nil
---@return boolean
function common.path_equals(a, b)
  local ak, bk = common.path_compare_key(a), common.path_compare_key(b)
  return ak ~= nil and bk ~= nil and ak == bk
end


---Checks whether a path is absolute or relative.
---@param path string
---@return boolean? true when the path is absolute, nil otherwise
function common.is_absolute_path(path)
  if PLATFORM == "Windows" then
    if common.posix_machine_path(path) then return true end
    return (path:match("^(%a):[/\\]") or path:match("^[/\\][/\\]")) and true or nil
  end
  return path:sub(1, 1) == PATHSEP and true or nil
end


---Checks whether a path belongs to a parent directory.
---@param filename string The path to check.
---@param path string The parent path.
---@return boolean
function common.path_belongs_to(filename, path)
  local filename_key = common.path_compare_key(filename)
  local path_key = common.path_compare_key(path)
  if not filename_key or not path_key or filename_key == "" or path_key == "" or filename_key == path_key then return false end
  local prefix = common.folder_prefix(path_key)
  return filename_key:find(prefix, 1, true) == 1
end


local function path_part_equals(a, b)
  if a == b then return true end
  if a == nil or b == nil then return false end
  return PATHSEP == '\\' and a:lower() == b:lower() or false
end


---Makes a path relative to the given reference directory when possible.
---@param ref_dir string The path to check against.
---@param dir string The input path.
---@return string
function common.relative_path(ref_dir, dir)
  local posix = common.posix_machine_path(ref_dir)
  if posix then
    if not common.posix_machine_path(dir) then return dir end
    ref_dir, dir = ref_dir:gsub("\\", "/"), dir:gsub("\\", "/")
  end
  local drive_pattern = "^(%a):\\"
  local drive, ref_drive = dir:match(drive_pattern), ref_dir:match(drive_pattern)
  if drive and ref_drive and not path_part_equals(drive, ref_drive) then
    -- Windows, different drives, system.absolute_path fails for C:\..\D:\
    return dir
  end
  local sep = posix and "/" or PATHSEP
  local ref_ls = split_on_slash(ref_dir, sep)
  local dir_ls = split_on_slash(dir, sep)
  local i = 1
  while i <= #ref_ls do
    if dir_ls[i] ~= ref_ls[i] and (posix or not path_part_equals(dir_ls[i], ref_ls[i])) then
      break
    end
    i = i + 1
  end
  local ups = ""
  for k = i, #ref_ls do
    ups = ups .. ".." .. sep
  end
  local rel_path = ups .. table.concat(dir_ls, sep, i)
  return rel_path ~= "" and rel_path or "."
end


---Creates a directory recursively if necessary.
---@param path string
---@return boolean success
---@return string|nil error
---@return string|nil path The path where an error occured.
function common.mkdirp(path)
  local stat = system.get_file_info(path)
  if stat and stat.type then
    return false, "path exists", path
  end
  local subdirs = {}
  while path and path ~= "" do
    local success_mkdir = system.mkdir(path)
    if success_mkdir then break end
    local updir, basedir = path:match("(.*)["..PATHSEP.."](.+)$")
    table.insert(subdirs, 1, basedir or path)
    path = updir
  end
  for _, dirname in ipairs(subdirs) do
    path = path and path .. PATHSEP .. dirname or dirname
    if not system.mkdir(path) then
      return false, "cannot create directory", path
    end
  end
  return true
end


---Removes a path.
---@param path string
---@param recursively boolean If true, the function will attempt to remove everything in the specified path.
---@return boolean success
---@return string|nil error
---@return string|nil path The path where the error occured.
function common.rm(path, recursively)
  local stat = system.get_file_info(path)
  if not stat or (stat.type ~= "file" and stat.type ~= "dir") then
    return false, "invalid path given", path
  end

  if stat.symlink and stat.type == "dir" and PLATFORM == "Windows" then
    local removed, error = system.rmdir(path)
    if not removed then return false, error, path end
  elseif stat.type == "file" or stat.symlink then
    local removed, error = os.remove(path)
    if not removed then
      return false, error, path
    end
  else
    local contents, error = system.list_dir(path)
    if not contents then return false, error, path end
    if #contents > 0 and not recursively then
      return false, "directory is not empty", path
    end

    for _, item in pairs(contents) do
      local item_path = path .. PATHSEP .. item
      local item_stat = system.get_file_info(item_path)

      if not item_stat then
        return false, "invalid file encountered", item_path
      end

      if item_stat.type == "dir" then
        local deleted, error, ipath = common.rm(item_path, recursively)
        if not deleted then
          return false, error, ipath
        end
      elseif item_stat.type == "file" then
        local removed, error = os.remove(item_path)
        if not removed then
          return false, error, item_path
        end
      end
    end

    local removed, error = system.rmdir(path)
    if not removed then
      return false, error, path
    end
  end

  return true
end


---Tell if text is binary data, by Git's rule: a NUL byte in the first 8000 bytes.
---UTF-16 and UTF-32 text has NUL bytes, so text with their BOM is not binary.
---@param text string
---@return boolean
function common.is_binary(text)
  local head = text:sub(1, 4)
  if head:sub(1, 2) == "\255\254" or head:sub(1, 2) == "\254\255"
    or head == "\0\0\254\255" then
    return false
  end
  local nul = text:find("\0", 1, true)
  return nul ~= nil and nul <= 8000
end


---Tell if a file is binary data. It reads only the first 8000 bytes.
---@param path string
---@return boolean
function common.is_binary_file(path)
  local file = io.open(path, "rb")
  if not file then return false end
  local head = file:read(8000) or ""
  file:close()
  return common.is_binary(head)
end


---Show a file or folder in the system file manager.
---Windows selects the item in its parent folder. Other platforms open the parent folder.
---@param path string
---@return boolean success
function common.show_in_folder(path)
  if system.show_in_folder then return system.show_in_folder(path) end
  return common.open_in_system(common.dirname(path) or path)
end


---Open the given resource using the system launcher.
---The resource can be an url, file or directory in most cases...
---@param resource string
---@param choose_app? boolean Show the Windows app chooser instead of using the default app.
---@return boolean success
function common.open_in_system(resource, choose_app)
  if system.open_in_system then return system.open_in_system(resource, choose_app) end
  -- Detect platforms
  local function detect_platform()
    if PLATFORM:lower():find("unknown", 1, true) then
      -- Try uname for exotic unix platforms like SerenityOS in case
      -- that the PLATFORM is set to unknown
      local uname = process.start({"uname", "-s"})
      if uname then
        uname:wait(1000)
        return uname:read_stdout(128):lower()
      end
      return "unknown"
    end
    return PLATFORM:lower()
  end

  local function is_url(str)
    return str:match("^[a-z]+://")
  end

  local launcher
  local platform = detect_platform()

  if platform:find("windows", 1, true) then
    -- the first argument is the title of the window so set it to empty
    launcher = 'start "" %q'
  elseif
    platform:find("mac", 1, true)
    or platform:find("haiku", 1, true)
    or platform:find("morphos", 1, true)
    or platform:find("serenity", 1, true)
  then
    launcher = "open %q"
  elseif platform:find("amigaos", 1, true) then
    if is_url(resource) then
      launcher = "URLOpen %q"
    else
      launcher = "WBRun %q SHOW=all VIEWBY=name"
    end
  else
    launcher = "xdg-open %q"
  end

  if launcher then
    system.exec(string.format(launcher, resource))
    return true
  end

  return false
end


return common
