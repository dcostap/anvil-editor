-- mod-version:3
local core = require "core"
local command = require "core.command"
local common = require "core.common"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local card = require "core.card"
local popup = require "core.popup"
local linewrapping = require "core.linewrapping"
local RowHighlight = require "core.row_highlight"
local Buffer = require "core.buffer"
local Editor = require "core.editor"
local View = require "core.view"
local RootPanel = require "core.rootpanel"
local project_paths = require "core.project_paths"
local encoded_data = require "core.encoded_data"
local syntax = require "core.syntax"
local poi = require "core.poi"
local symbol_icons = require "core.symbol_icons"
local file_icons = require "core.file_icons"
local tree_sitter_registry = require "core.treesitter.registry"

---@class plugins.autocomplete.symbolinfo
---Text value of the symbol displayed on the autocomplete box.
---@field text string
---Inclusive byte span of the target name within a contextual label.
---@field name_span? integer[]
---Additional information displayed on autocomplete box, eg: item type.
---@field info? string
---Rich row preview containing the displayed declaration or contextual symbol.
---@field preview_text? string
---Inclusive byte span of `text` within `preview_text`.
---@field preview_name_span? integer[]
---Whether `info` is shown beside a rich preview.
---@field preview_show_info? boolean
---Containing symbol used to build a contextual preview.
---@field preview_context? string
---Signature or value suffix used to build a contextual preview.
---@field preview_detail? string
---Context prefix inserted before the completed symbol unless it is already present.
---@field completion_prefix? string
---Name of a registered icon.
---@field icon? string
---File path used to select a shared file-type icon instead of a symbol icon.
---@field file_icon_path? string
---Description shown when the symbol is hovered on the autocomplete box.
---@field desc? string
---Internal source classification used to keep Buffer Word Completion behavior distinct.
---@field autocomplete_source? "buffer_word"
---An optional callback called once when the symbol is hovered.
---@field onhover? fun(idx:integer,item:plugins.autocomplete.symbolinfo)
---An optional callback called when the symbol is selected.
---@field onselect? fun(idx:integer,item:plugins.autocomplete.symbolinfo):boolean
---Optional data that can be used for onhover and onselect callbacks.
---@field data? any

---@class plugins.autocomplete.symbols
---Name of the symbols table.
---@field name string
---Lua patterns which match the files where the symbols are valid.
---@field files string | table<integer,string>
---List of symbols that belong to this symbols table.
---@field items table<string,plugins.autocomplete.symbolinfo|string|false|nil>

---@class plugins.autocomplete.context
---@field query string Complete query, including spaces.
---@field line integer Query line in the Buffer.
---@field query_col integer First query column in the Buffer.
---@field items plugins.autocomplete.symbolinfo[] Ordered, filtered results.

---@class plugins.autocomplete.map
---Lua patterns which match the files where the symbols are valid.
---@field files string | table<integer,string>
---List of symbols that belong to this symbols table.
---@field items table<string,plugins.autocomplete.symbolinfo>

---@class plugins.autocomplete.icon
---@field char string
---@field font renderer.font
---@field color string | renderer.color

---@alias plugins.autocomplete.onclose fun(buffer:core.buffer,item:plugins.autocomplete.symbolinfo)

---@class plugins.autocomplete.cachedata
---@field last_change_id number
---@field symbols table<string,boolean>

---Symbols cache of all open Buffers
---@type table<core.buffer,plugins.autocomplete.cachedata>
local cache = setmetatable({}, { __mode = "k" })

---Configuration options for `autocomplete` plugin.
---@class config.plugins.autocomplete
---Amount of characters that need to be written for autocomplete
---@field min_len integer
---The max amount of scrollable items
---@field max_suggestions integer
---Maximum amount of symbols to cache per buffer
---@field max_symbols integer
---Maximum length of buffer symbols to cache and render in autocomplete.
---@field max_symbol_length integer
---Which symbols to show on the suggestions list: global, local, related, none
---@field suggestions_scope "global" | "local" | "related" | "none"
---Font size of the description box
---@field desc_font_size number
---Do not show the icons associated to the suggestions
---@field hide_icons boolean
---Position where icons will be displayed on the suggestions list
---@field icon_position "left" | "right"
---Do not show the additional information related to a suggestion
---@field hide_info boolean
config.plugins.autocomplete.config_spec = {
    name = "Autocomplete",
    {
      label = "Minimum Length",
      description = "Amount of characters that need to be written for autocomplete to popup.",
      path = "min_len",
      type = "number",
      default = 3,
      min = 1,
      max = 5
    },
    {
      label = "Maximum Suggestions",
      description = "The maximum amount of scrollable items.",
      path = "max_suggestions",
      type = "number",
      default = 20,
      min = 10,
      max = 10000
    },
    {
      label = "Maximum Symbols",
      description = "Maximum amount of symbols to cache per buffer.",
      path = "max_symbols",
      type = "number",
      default = 4000,
      min = 1000,
      max = 10000
    },
    {
      label = "Maximum Symbol Length",
      description = "Maximum length of buffer symbols to cache and render in autocomplete.",
      path = "max_symbol_length",
      type = "number",
      default = 40,
      min = 8,
      max = 256
    },
    {
      label = "Suggestions Scope",
      description = "Which symbols to show on the suggestions list.",
      path = "suggestions_scope",
      type = "selection",
      default = "local",
      values = {
        {"All Buffers", "global"},
        {"Current Buffer", "local"},
        {"Related Buffers", "related"},
        {"Known Symbols", "none"}
      },
      on_apply = function(value)
        if value == "global" then
          for _, buffer in ipairs(core.buffers) do
            if cache[buffer] then cache[buffer] = nil end
          end
        end
      end
    },
    {
      label = "Description Font Size",
      description = "Font size of the description box.",
      path = "desc_font_size",
      type = "number",
      default = 15,
      min = 8
    },
    {
      label = "Hide Icons",
      description = "Do not show icons on the suggestions list.",
      path = "hide_icons",
      type = "toggle",
      default = false
    },
    {
      label = "Icons Position",
      description = "Position to display icons on the suggestions list.",
      path = "icon_position",
      type = "selection",
      default = "left",
      values = {
        {"Left", "left"},
        {"Right", "Right"}
      }
    },
    {
      label = "Hide Items Info",
      description = "Do not show the additional info related to each suggestion.",
      path = "hide_info",
      type = "toggle",
      default = false
    }
  }

---@class plugins.autocomplete
local autocomplete = {}

---@type table<string,plugins.autocomplete.map>
autocomplete.map = {}
---@type table<string,plugins.autocomplete.map>
autocomplete.map_manually = {}
---@type nil | plugins.autocomplete.onclose
autocomplete.on_close = nil
---@type table<string,plugins.autocomplete.icon>
autocomplete.icons = {}
-- Flag that indicates if the autocomplete box was manually triggered
-- with the autocomplete.complete() function to prevent the suggestions
-- from getting cluttered with arbitrary buffer symbols by using the
-- autocomplete.map_manually table.
local triggered_manually = false
-- The Buffer, line and column where the user asked for completion.
local manual_position

---A provider returns a query, its line/column, and ordered completion items.
---A non-nil result owns completion at the caret, including an empty result.
---`opts.manual` is true while the caret stays where the user asked for completion,
---so a provider can offer more than it opens by itself.
---@type table<string,fun(view:core.textview,opts:{manual:boolean}):plugins.autocomplete.context?>
autocomplete.providers = {}
local provider_completion

local function refresh_providers(view)
  provider_completion = nil
  local line, col = view.buffer:get_selection()
  local at = manual_position
  local opts = { manual = triggered_manually and at ~= nil and at[1] == view.buffer and at[2] == line and at[3] == col }
  for id, provider in pairs(autocomplete.providers) do
    local ok, result = pcall(provider, view, opts)
    if not ok then
      core.log_quiet("Autocomplete provider %s failed: %s", id, tostring(result))
    elseif result then
      provider_completion = result
      break
    end
  end
end

local mt = { __tostring = function(t) return t.text end }

---Register a symbols table used for autocompletion.
---@param t plugins.autocomplete.symbols
---@param manually_triggered? boolean
function autocomplete.add_provider(id, fn)
  assert(type(id) == "string" and id ~= "", "autocomplete provider id is required")
  assert(type(fn) == "function", "autocomplete provider must be a function")
  autocomplete.providers[id] = fn
end

function autocomplete.remove_provider(id)
  if not autocomplete.providers[id] then return false end
  autocomplete.providers[id] = nil
  return true
end

function autocomplete.add(t, manually_triggered)
  local items = {}
  for text, info in pairs(t.items) do
    if type(info) == "table" then
      table.insert(
        items,
        setmetatable(
          {
            text = text,
            info = info.info,
            icon = info.icon,
            file_icon_path = info.file_icon_path,
            desc = info.desc,
            onhover = info.onhover,
            onselect = info.onselect,
            data = info.data
          },
          mt
        )
      )
    else
      info = (type(info) == "string") and info
      table.insert(items, setmetatable({ text = text, info = info }, mt))
    end
  end

  if not manually_triggered then
    autocomplete.map[t.name] =  { files = t.files or ".*", items = items }
  else
    autocomplete.map_manually[t.name] =  { files = t.files or ".*", items = items }
  end
end

---Same as translate.start_of_word but uses `symbol_non_word_chars` instead.
---@param buffer core.buffer
---@param line integer
---@param col integer
---@return integer line
---@return integer col
-- Text metrics and clip rectangles use fractional and pixel-aligned geometry,
-- respectively. Keep a physical pixel outside the measured content so an
-- unconstrained popup does not truncate text because of rounding.
local TEXT_FIT_RESERVE = 1
local TEXT_OVERFLOW_TOLERANCE = 0.5
local MIN_POPUP_COLUMNS = 90
local MAX_POPUP_COLUMNS = 90
local MAX_POPUP_ROWS = 8

local function max_symbol_length()
  return math.max(1, tonumber(config.plugins.autocomplete.max_symbol_length) or 256)
end

local function suggestion_text(item)
  if type(item) == "table" then
    return tostring(item.insert_text or item.label or item.text or "")
  end
  return tostring(item or "")
end

local function suggestion_within_length(item)
  return #suggestion_text(item) <= max_symbol_length()
end

local WORD_APOSTROPHES = { "'", "’", "ʼ" }

local function is_prose_buffer(buffer)
  return buffer.syntax == syntax.plain_text_syntax
    or require("core.markdown.live_render").is_markdown_buffer(buffer)
end

local function word_separator(char)
  -- Keep byte positions for the data-run and apostrophe checks.
  return string.rep(" ", #char)
end

local function is_ascii_letter_at(text, byte_index)
  local byte = text:byte(byte_index)
  return byte and (byte >= 65 and byte <= 90 or byte >= 97 and byte <= 122) or false
end

-- The generic symbol pattern deliberately excludes apostrophes because they
-- are not valid in most programming-language identifiers. In prose, however,
-- blindly accepting each pattern match would learn `Isn` and `t` from
-- `Isn't`. Reject a match only when an apostrophe directly joins letters on
-- its two sides; standalone quotation marks remain ordinary boundaries.
local function is_apostrophe_word_fragment(line, match_start, match_end)
  for _, apostrophe in ipairs(WORD_APOSTROPHES) do
    local apostrophe_length = #apostrophe
    if is_ascii_letter_at(line, match_end)
      and line:sub(match_end + 1, match_end + apostrophe_length) == apostrophe
      and is_ascii_letter_at(line, match_end + apostrophe_length + 1)
    then
      return true
    end
    if is_ascii_letter_at(line, match_start)
      and line:sub(match_start - apostrophe_length, match_start - 1) == apostrophe
      and is_ascii_letter_at(line, match_start - apostrophe_length - 1)
    then
      return true
    end
  end
  return false
end

local function display_text(text, max_len)
  text = tostring(text or "")
  max_len = max_len or max_symbol_length()
  if #text <= max_len then return text end
  if max_len <= 1 then return "…" end
  local last = max_len - 1
  while last > 0 and common.is_utf8_cont(text, last + 1) do last = last - 1 end
  return text:sub(1, last) .. "…"
end

local function translate_start_of_word(buffer, line, col)
  local non_word_chars = buffer:get_non_word_chars(true)
  while true do
    local line2, col2 = buffer:position_offset(line, col, -1)
    local char = buffer:get_char(line2, col2)
    if non_word_chars:find(char, nil, true)
    or line == line2 and col == col2 then
      break
    end
    line, col = line2, col2
  end
  return line, col
end

---Retrieve the current buffer partial symbol.
---@return string partial
---@return integer line1
---@return integer col1
---@return integer line2
---@return integer col2
function autocomplete.get_partial_symbol()
  local buffer = core.active_view.buffer
  local line2, col2 = buffer:get_selection()
  if provider_completion then
    return provider_completion.query, provider_completion.line, provider_completion.query_col, line2, col2
  end
  local line1, col1 = buffer:position_offset(line2, col2, translate_start_of_word)
  return buffer:get_text(line1, col1, line2, col2), line1, col1, line2, col2
end

--
-- Thread that scans open buffer symbols and cache them
--
local global_symbols = {}

core.add_thread(function()
  ---@param buffer core.buffer
  ---@return table<string,string>
  local function load_syntax_symbols(buffer)
    return {}
  end

  ---@param buffer core.buffer
  ---@return table<string,boolean>
  local function get_symbols(buffer)
    if buffer.binary then return {} end
    local s = {}
    local syntax_symbols = load_syntax_symbols(buffer)
    local max_symbols = config.plugins.autocomplete.max_symbols
    if buffer.disable_symbols then return syntax_symbols end
    local i = 1
    local symbols_count = 0
    local scanned_symbols = 0
    local symbol_pattern = buffer:get_symbol_pattern()
    local prose = is_prose_buffer(buffer)
    local slice_start = system.get_time()
    local slice_budget = 0.001
    while i <= #buffer.lines do
      local line = buffer.lines[i]
      local scan_line, pattern = line, symbol_pattern
      if prose and line:find("[\128-\255]") then
        scan_line = line:ugsub("[^%w_]", word_separator)
        pattern = "[%a_\128-\255][%w_\128-\255]*"
      end
      local search_from = 1
      local run_start, run_end
      -- Fragments of encoded data, such as a pasted base64 image, are not words.
      run_start, run_end = encoded_data.next_run(line, 1)
      while search_from <= #line do
        local match_start, match_end, captured_symbol = scan_line:find(pattern, search_from)
        if not match_start then break end
        while run_end and run_end < match_start do
          run_start, run_end = encoded_data.next_run(line, run_end + 1)
        end
        if run_start and match_start >= run_start then
          core.log_quiet("Autocomplete skipped a %d-byte data run on line %d of %s",
            run_end - run_start + 1, i, buffer.filename or "unnamed")
          search_from = run_end + 1
          run_start, run_end = encoded_data.next_run(line, search_from)
          goto continue
        end
        local sym = captured_symbol or line:sub(match_start, match_end)
        scanned_symbols = scanned_symbols + 1
        if scanned_symbols % 200 == 0 and system.get_time() - slice_start >= slice_budget then
          coroutine.yield()
          slice_start = system.get_time()
        end
        if not is_apostrophe_word_fragment(line, match_start, match_end)
          and #sym <= max_symbol_length() and not s[sym] and not syntax_symbols[sym]
        then
          symbols_count = symbols_count + 1
          if symbols_count > max_symbols then
            s = nil
            buffer.disable_symbols = true
            local filename_message
            if buffer.filename then
              filename_message = buffer.filename
            else
              filename_message = "unnamed"
            end
            core.warn(
              "Too many symbols in '%s': stopping auto-complete for this buffer "
                .. "according to config.plugins.autocomplete.max_symbols.",
              filename_message
            )
            collectgarbage('collect')
            return {}
          end
          s[sym] = true
        end
        search_from = math.max(match_end + 1, match_start + 1)
        ::continue::
      end
      i = i + 1
      if i % 25 == 0 and system.get_time() - slice_start >= slice_budget then
        coroutine.yield()
        slice_start = system.get_time()
      end
    end
    return s
  end

  ---@param buffer core.buffer
  ---@return boolean
  local function cache_is_valid(buffer)
    local c = cache[buffer]
    return c and c.last_change_id == buffer:get_change_id()
  end

  while true do
    local symbols = {}

    -- lift all symbols from all buffers
    for _, buffer in ipairs(core.buffers) do
      -- update the cache if the buffer has changed since the last iteration
      if not cache_is_valid(buffer) then
        cache[buffer] = {
          last_change_id = buffer:get_change_id(),
          symbols = get_symbols(buffer)
        }
      end
      -- update symbol set with buffer's symbol set
      if config.plugins.autocomplete.suggestions_scope == "global" then
        for sym in pairs(cache[buffer].symbols) do
          symbols[sym] = true
        end
      end
      coroutine.yield()
    end

    -- update global symbols list
    if config.plugins.autocomplete.suggestions_scope == "global" then
      global_symbols = symbols
    end

    -- wait for next scan
    local valid = true
    while valid do
      coroutine.yield(1)
      for _, buffer in ipairs(core.buffers) do
        if not cache_is_valid(buffer) then
          valid = false
          break
        end
      end
    end

  end
end)


local partial = ""
local suggestions_offset = 1
local suggestions_idx = 1
local suggestions = {}
local selection_highlight = RowHighlight(RowHighlight.selection)
local last_line, last_col
local last_buffer
local pending_tree_sitter_completion
local project_completion
local project_completion_thread
local pending_deletion_buffer
local pending_paste_buffer

local function display_info(suggestion)
  local info = suggestion and suggestion.info
  if info == "normal" then return nil end
  return info
end

local function display_icon(suggestion)
  if suggestion and suggestion.no_icon then return nil end
  return suggestion and (suggestion.file_icon_path or suggestion.icon)
end

local function display_icon_width(suggestion, row_height)
  local icon = display_icon(suggestion)
  if not icon then return 0 end
  if suggestion.file_icon_path then return file_icons.size_for_row(row_height) end
  if symbol_icons.resolve_kind(icon) then
    return symbol_icons.size_for_row(row_height)
  end
  local registered = autocomplete.icons[icon]
  return registered and registered.font:get_width(registered.char) or 0
end

local function draw_display_icon(suggestion, x, y, width, row_height)
  local icon = display_icon(suggestion)
  if not icon then return false end
  local icon_width = display_icon_width(suggestion, row_height)
  if icon_width <= 0 then return false end
  local draw_x = x + math.max(0, math.floor((width - icon_width) / 2))
  if suggestion.file_icon_path then
    return file_icons.draw(suggestion.file_icon_path, draw_x, y, row_height, icon_width)
  end
  if symbol_icons.resolve_kind(icon) then
    return symbol_icons.draw(icon, draw_x, y, row_height, icon_width)
  end

  local registered = autocomplete.icons[icon]
  if not registered then return false end
  local color = type(registered.color) == "string" and style.syntax[registered.color] or registered.color
  common.draw_text(registered.font, color or style.dim, registered.char, "center", x, y, width, row_height)
  return true
end

local update_suggestions
local lsp_completion_items = nil
local lsp_completion_context = nil
local force_basic_suggestions = true
local native_fuzzy_ok, native_fuzzy = nil, nil

local function lsp_completion_module()
  local ok, completion = pcall(require, "core.lsp.completion")
  return ok and completion or nil
end

local function tree_sitter_locals_module()
  local ok, locals = pcall(require, "core.treesitter.locals")
  return ok and locals or nil
end

local function tree_sitter_symbol_index_module()
  local ok, symbols = pcall(require, "core.treesitter.symbol_index")
  return ok and symbols or nil
end

local function project_completion_language_ids(buffer)
  local path = buffer and (buffer.abs_filename or buffer.filename)
  if not path or path == "" then return nil end
  local resolved = project_paths.resolve(path)
  if not resolved then return nil end
  local ts = buffer.treesitter
  local language_id = ts and ts.language_id
  if not language_id then return nil end
  local language = ts.language or tree_sitter_registry.get(path, "")
  local configured = language and language.autocomplete_languages
  if configured and #configured > 0 then
    local ids = {}
    for i, id in ipairs(configured) do ids[i] = id end
    return ids
  end
  return { language_id }
end

local function member_completion_receiver(buffer)
  if not buffer or not core.active_view or core.active_view.buffer ~= buffer then return nil end
  local _, line1, col1 = autocomplete.get_partial_symbol()
  local language = buffer.treesitter and buffer.treesitter.language
  local separators = language and language.member_completion_separators or { "." }
  local separator_line, separator_col, separator_length
  for _, separator in ipairs(separators) do
    separator = tostring(separator or "")
    if separator ~= "" and (not separator_length or #separator > separator_length) then
      local start_line, start_col = buffer:position_offset(line1, col1, -#separator)
      if start_line == line1 and buffer:get_text(start_line, start_col, line1, col1) == separator then
        separator_line, separator_col, separator_length = start_line, start_col, #separator
      end
    end
  end
  if not separator_line then return nil end
  local receiver_line, receiver_col = buffer:position_offset(separator_line, separator_col, translate_start_of_word)
  if receiver_line ~= separator_line or receiver_col == separator_col then return nil end
  local receiver = buffer:get_text(receiver_line, receiver_col, separator_line, separator_col)
  return receiver ~= "" and receiver or nil
end

local function valid_preview_span(name, text, span)
  if type(span) ~= "table" or not span[1] or not span[2] then return false end
  text = tostring(text or "")
  local first, last = tonumber(span[1]), tonumber(span[2])
  return first and last and first >= 1 and last >= first and last <= #text
     and text:sub(first, last) == tostring(name or "")
end

local function project_symbol_preview(symbol)
  local name = tostring(symbol and symbol.name or "")
  local parent = symbol and symbol.parent_name and tostring(symbol.parent_name) or ""
  local signature = symbol and symbol.signature and tostring(symbol.signature) or ""
  if parent ~= "" then
    local prefix = parent .. "."
    local detail = ""
    if signature ~= "" then
      if symbol.kind == "enum_member" then
        detail = " = " .. signature
      elseif signature:match("^[%(%[]") then
        detail = signature
      else
        detail = " " .. signature
      end
    end
    return prefix .. name .. detail, { #prefix + 1, #prefix + #name }, true, parent, detail
  end
  if valid_preview_span(name, symbol and symbol.declaration, symbol and symbol.declaration_name_span) then
    return symbol.declaration, symbol.declaration_name_span, false
  end
  return nil, nil, false
end

local function human_symbol_kind(kind)
  kind = tostring(kind or "project symbol")
  return kind:gsub("_", " ")
end

local function native_fuzzy_module()
  if native_fuzzy_ok == nil then native_fuzzy_ok, native_fuzzy = pcall(require, "fuzzy") end
  return native_fuzzy_ok and native_fuzzy or nil
end

local function has_lsp_completion(buffer)
  local completion = lsp_completion_module()
  return completion and completion.has_available_client and completion.has_available_client(buffer) or false
end

local function at_word_completion_position()
  return partial:match("%a") ~= nil
end

local function reset_lsp_completion_items()
  lsp_completion_items = nil
  lsp_completion_context = nil
end

local function completion_context_key(buffer, line, col)
  return table.concat({ tostring(buffer), tostring(buffer.get_change_id and buffer:get_change_id() or 0), tostring(line), tostring(col) }, ":")
end

local function set_lsp_completion_items(buffer, line, col, items)
  if not lsp_completion_context or lsp_completion_context.key ~= completion_context_key(buffer, line, col) then return end
  lsp_completion_items = items or {}
  update_suggestions()
  core.redraw = true
end

local function annotate_match(item, needle)
  if type(item) ~= "table" then return item end
  item.autocomplete_matches = nil
  needle = tostring(needle or "")
  if needle == "" then return item end
  local text = tostring(item.text or "")

  local fuzzy = native_fuzzy_module()
  local ok, match = false, nil
  if fuzzy and fuzzy.match then
    ok, match = pcall(function() return fuzzy.match(text, needle, { mode = "generic", spans = true }) end)
  end
  if ok and match and match.spans then
    local matches = {}
    for _, span in ipairs(match.spans or {}) do
      local first = math.max(1, tonumber(span[1]) or 1)
      local last = math.min(#text, tonumber(span[2]) or first)
      for i = first, last do matches[i] = true end
    end
    item.autocomplete_matches = matches
    return item
  end

  local lower_text = text:lower()
  local lower_needle = needle:lower()
  local matches = {}
  local search_from = 1
  for i = 1, #lower_needle do
    local ch = lower_needle:sub(i, i)
    local pos = lower_text:find(ch, search_from, true)
    if not pos then
      item.autocomplete_matches = nil
      return item
    end
    matches[pos] = true
    search_from = pos + 1
  end
  item.autocomplete_matches = matches
  return item
end

local function annotate_matches(items, needle)
  for _, item in ipairs(items or {}) do annotate_match(item, needle) end
  return items
end

local function completion_sort_text(item)
  return suggestion_text(item):gsub("^%s+", "")
end

local function character_count(text)
  text = tostring(text or "")
  local count = 0
  for i = 1, #text do
    local byte = text:byte(i)
    if byte < 128 or byte >= 192 then count = count + 1 end
  end
  return count
end

local function automatic_buffer_word_match(item, needle)
  if type(item) ~= "table" or item.autocomplete_source ~= "buffer_word" then return true end
  local text = suggestion_text(item)
  needle = tostring(needle or "")
  if item.autocomplete_word_key then
    needle = needle:ulower()
    return character_count(text) >= 5
      and item.autocomplete_word_key:sub(1, #needle) == needle
  end
  return character_count(text) >= 5
    and text:sub(1, #needle):lower() == needle:lower()
end

local function match_stats(text, needle)
  text = tostring(text or ""):lower()
  needle = tostring(needle or ""):lower()
  if needle == "" then return nil end
  local exact = text:find(needle, 1, true)
  if exact then
    return { exact = true, first = exact, last = exact + #needle - 1, width = #needle }
  end
  local first, last
  local search_from = 1
  for i = 1, #needle do
    local pos = text:find(needle:sub(i, i), search_from, true)
    if not pos then return nil end
    first = first or pos
    last = pos
    search_from = pos + 1
  end
  return { exact = false, first = first, last = last, width = last - first + 1 }
end

local function sort_display_matches(items, needle)
  needle = tostring(needle or "")
  if needle == "" then return items end
  local original_index = {}
  for i, item in ipairs(items or {}) do original_index[item] = i end
  table.sort(items, function(a, b)
    local at = tostring(a and a.text or a)
    local bt = tostring(b and b.text or b)
    local am = match_stats(at, needle)
    local bm = match_stats(bt, needle)
    if am and bm then
      if am.exact ~= bm.exact then return am.exact end
      local ap, bp = tonumber(a and a.autocomplete_priority) or 0, tonumber(b and b.autocomplete_priority) or 0
      if ap ~= bp then return ap > bp end
      if am.width ~= bm.width then return am.width < bm.width end
      if am.first ~= bm.first then return am.first < bm.first end
      local al = completion_sort_text(a)
      local bl = completion_sort_text(b)
      if #al ~= #bl then return #al < #bl end
      if #at ~= #bt then return #at < #bt end
      if at ~= bt then return at < bt end
    elseif am or bm then
      return am ~= nil
    end
    return (original_index[a] or 0) < (original_index[b] or 0)
  end)
  return items
end

local function code_symbol_chunks(text)
  text = tostring(text or "")
  local chunks = {}
  local buf = {}
  local saw_separator = false
  local function flush()
    if #buf > 0 then
      chunks[#chunks + 1] = table.concat(buf)
      buf = {}
    end
  end

  for i = 1, #text do
    local ch = text:sub(i, i)
    local prev = i > 1 and text:sub(i - 1, i - 1) or ""
    local next_ch = i < #text and text:sub(i + 1, i + 1) or ""
    if ch == "_" or ch == "-" or ch == "." then
      saw_separator = true
      flush()
    else
      local camel_boundary = #buf > 0
        and ch:match("%u")
        and ((prev:match("%l") or prev:match("%d")) or (prev:match("%u") and next_ch:match("%l")))
      if camel_boundary then
        saw_separator = true
        flush()
      end
      buf[#buf + 1] = ch
    end
  end
  flush()

  local kept = {}
  for _, chunk in ipairs(chunks) do
    if chunk ~= "" then kept[#kept + 1] = chunk:lower() end
  end
  return kept, saw_separator
end

local function code_symbol_chunk_query(text)
  local chunks, saw_separator = code_symbol_chunks(text)
  if not saw_separator or #chunks < 2 then return nil end
  for _, chunk in ipairs(chunks) do
    if #chunk < 2 then return nil end
  end
  return table.concat(chunks, " "), chunks
end

local function completion_matches(text, needle)
  needle = tostring(needle or ""):lower()
  if needle == "" or text:lower():find(needle, 1, true) then return true end

  -- Each gap must lead to another word's prefix, such as al-li-ca for
  -- AlmacenLineCard. Keep all prefix lengths: a greedy match can consume
  -- too much of one word and miss a valid abbreviation in later words.
  local positions = { [1] = true }
  for _, chunk in ipairs(code_symbol_chunks(text)) do
    local next_positions = {}
    for pos in pairs(positions) do
      next_positions[pos] = true -- Words can be skipped.
      for i = 1, math.min(#chunk, #needle - pos + 1) do
        if chunk:byte(i) ~= needle:byte(pos + i - 1) then break end
        if pos + i > #needle then return true end
        next_positions[pos + i] = true
      end
    end
    positions = next_positions
  end
  return false
end

local function match_completion_items(items, needle)
  if needle == "" then return common.fuzzy_match(items, needle, false) end
  local matches = {}
  local word_query
  for _, item in ipairs(items) do
    local text = type(item) == "table" and item.text or item
    local query = needle
    if type(item) == "table" and item.autocomplete_word_key then
      word_query = word_query or needle:ulower()
      text, query = item.autocomplete_word_key, word_query
    end
    if completion_matches(tostring(text or ""), query) then
      matches[#matches + 1] = item
    end
  end
  return sort_display_matches(matches, needle)
end

local function score_code_chunk_match(query_chunk, candidate_chunk)
  query_chunk = tostring(query_chunk or "")
  candidate_chunk = tostring(candidate_chunk or "")
  if query_chunk == "" or candidate_chunk == "" then return nil end

  if query_chunk == candidate_chunk then return 1400 + #query_chunk * 60 end
  if candidate_chunk:sub(1, #query_chunk) == query_chunk then
    return 1150 + #query_chunk * 55 - math.max(0, #candidate_chunk - #query_chunk) * 8
  end

  local pos = #query_chunk >= 3 and candidate_chunk:find(query_chunk, 1, true) or nil
  if pos then
    return 850 + #query_chunk * 45 - (pos - 1) * 40 - math.max(0, #candidate_chunk - #query_chunk) * 4
  end

  return nil
end

local function code_symbol_chunk_match_score(candidate, query_chunks)
  if not query_chunks or #query_chunks < 2 then return nil end
  local candidate_chunks = code_symbol_chunks(candidate)
  if #candidate_chunks == 0 then return nil end

  local used, indexes = {}, {}
  local total = 0
  for _, query_chunk in ipairs(query_chunks) do
    local best_idx, best_score
    for i, candidate_chunk in ipairs(candidate_chunks) do
      if not used[i] then
        local score = score_code_chunk_match(query_chunk, candidate_chunk)
        if score and (not best_score or score > best_score or (score == best_score and #candidate_chunk < #candidate_chunks[best_idx])) then
          best_idx, best_score = i, score
        end
      end
    end
    if not best_idx then return nil end
    used[best_idx] = true
    indexes[#indexes + 1] = best_idx
    total = total + best_score
  end

  local inversions = 0
  for i = 2, #indexes do
    if indexes[i] < indexes[i - 1] then inversions = inversions + 1 end
  end
  total = total - inversions * 180
  local average = total / #query_chunks
  if average < 700 then return nil end
  return total
end

local function fuzzy_match_with_scores(items, query)
  local fuzzy = native_fuzzy_module()
  if not fuzzy or not fuzzy.filter then
    local out = {}
    for _, item in ipairs(common.fuzzy_match(items, query, false) or {}) do out[#out + 1] = { item = item, score = 0 } end
    return out
  end

  local texts = {}
  for i, item in ipairs(items or {}) do texts[i] = suggestion_text(item) end
  local ok, matches = pcall(function()
    return fuzzy.filter(texts, query, { mode = "generic", limit = #texts, spans = false })
  end)
  if not ok or not matches then return {} end

  local out = {}
  for _, match in ipairs(matches) do
    local item = items[match.index]
    if item then out[#out + 1] = { item = item, score = match.score or 0 } end
  end
  return out
end

local desc_view
local desc_view_text
local desc_view_font
-- The description as the last frame drew it, or nil.
local desc_rect
local desc_box = {}
-- The list as the last frame drew it, for pointer input: its card, its rows and its Editor (`view`).
local list_rect = {}
-- The mouse button whose press began on the popup. Its release can choose a suggestion.
local pressed_button
-- Wheel movement, in rows, that has not scrolled the list yet.
local wheel_rows = 0
local desc_font_size = config.plugins.autocomplete.desc_font_size
local previous_scale = SCALE
local desc_font = style.code_font:copy(desc_font_size * SCALE)

local DescriptionView = View:extend()

function DescriptionView:new(text, font)
  DescriptionView.super.new(self)
  self.text = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  self.font = font
  self.scrollable = true
  self.layout = nil
end

local function split_description_word(font, word, max_width)
  if font:get_width(word) <= max_width then return { word } end
  local chunks, chunk = {}, ""
  for char in common.utf8_chars(word) do
    local candidate = chunk .. char
    if chunk ~= "" and font:get_width(candidate) > max_width then
      chunks[#chunks + 1] = chunk
      chunk = char
    else
      chunk = candidate
    end
  end
  if chunk ~= "" then chunks[#chunks + 1] = chunk end
  return chunks
end

function DescriptionView:get_layout(width)
  width = math.max(1, width or self.size.x)
  local scrollbar_width = style.expanded_scrollbar_size or 0
  local text_width = math.max(1, width - style.padding.x * 2 - scrollbar_width)
  if self.layout and self.layout.width == width then return self.layout end

  local lines, used_width = {}, 0
  local function append(text)
    lines[#lines + 1] = text
    used_width = math.max(used_width, self.font:get_width(text))
  end
  for source_line in (self.text .. "\n"):gmatch("(.-)\n") do
    local current = ""
    local had_word = false
    for word in source_line:gmatch("%S+") do
      had_word = true
      for _, chunk in ipairs(split_description_word(self.font, word, text_width)) do
        local candidate = current == "" and chunk or (current .. " " .. chunk)
        if current ~= "" and self.font:get_width(candidate) > text_width then
          append(current)
          current = chunk
        else
          current = candidate
        end
      end
    end
    if had_word then append(current) else append("") end
  end

  local font_height = self.font:get_height()
  local line_height = math.max(
    common.round(font_height * config.line_height), font_height
  )
  self.layout = {
    width = width,
    lines = lines,
    line_height = line_height,
    content_width = used_width + style.padding.x * 2,
    height = #lines * line_height + style.padding.y * 2,
  }
  return self.layout
end

function DescriptionView:get_rendered_size(width)
  local layout = self:get_layout(width)
  return math.min(width, layout.content_width), layout.height
end

function DescriptionView:get_scrollable_size()
  return self:get_layout(self.size.x).height
end

function DescriptionView:get_h_scrollable_size()
  return self.size.x
end

function DescriptionView:draw_at(x, y, width, height, background, show_scrollbars)
  self.position.x, self.position.y = x, y
  self.size.x, self.size.y = width, height
  local layout = self:get_layout(width)
  self:clamp_scroll_position()
  self.scroll.y = common.clamp(
    self.scroll.y, 0, math.max(0, layout.height - height)
  )
  self:sync_scrollbar_geometry()
  if background then renderer.draw_rect(x, y, width, height, background) end

  core.push_clip_rect(x, y, width, height)
  local text_x = x + style.padding.x
  local text_y = y + style.padding.y - self.scroll.y
  for index, line in ipairs(layout.lines) do
    local line_y = text_y + (index - 1) * layout.line_height
    if line_y + layout.line_height >= y and line_y <= y + height then
      renderer.draw_text(self.font, line, text_x, line_y, style.text)
    end
  end
  core.pop_clip_rect()
  if show_scrollbars and layout.height > height then self:draw_scrollbar() end
end


local function cancel_project_completion()
  if not project_completion then return end
  for _, query in ipairs(project_completion.queries) do
    if query.request then query.request:cancel() end
  end
  project_completion = nil
end

local function project_completion_current(view)
  local state = project_completion
  if not state or view ~= state.view or view.buffer ~= state.buffer then return false end
  local line, col = view.buffer:get_selection()
  return state.change_id == view.buffer:get_change_id() and state.line == line and state.col == col
    and state.paths_generation == project_paths.generation()
    and state.language_id == (view.buffer.treesitter and view.buffer.treesitter.language_id)
end

local function wake_project_completion()
  if project_completion_thread then return end
  project_completion_thread = core.add_thread(function()
    while project_completion and not project_completion.published do
      for _, query in ipairs(project_completion.queries) do
        if query.request and query.request.done and not query.done then
          core.redraw = true
          break
        end
      end
      coroutine.yield(0.005)
    end
    project_completion_thread = nil
  end)
end

local function prepare_project_completion(buffer, language_ids)
  if not language_ids then cancel_project_completion(); return end
  if project_completion_current(core.active_view) then return end
  local previous = project_completion
  cancel_project_completion()
  local line, col = buffer:get_selection()
  local receiver = member_completion_receiver(buffer)
  local language = buffer.treesitter and buffer.treesitter.language
  local language_id = buffer.treesitter and buffer.treesitter.language_id
  if previous and (previous.view ~= core.active_view or previous.buffer ~= buffer
    or previous.paths_generation ~= project_paths.generation() or previous.language_id ~= language_id) then
    previous = nil
  end
  local state = {
    view = core.active_view, buffer = buffer, change_id = buffer:get_change_id(),
    line = line, col = col, paths_generation = project_paths.generation(), queries = {},
    receiver = receiver, language_id = language_id,
  }
  local function add(query, parent_names, kinds, prior)
    -- These rows are provisional. Always search the new query, even if they still match.
    local entry = { query = query, results = prior and prior.results, opts = {
      kind = "autocomplete", language_ids = language_ids, parent_names = parent_names,
      symbol_kinds = kinds, limit = math.max(20, config.plugins.autocomplete.max_suggestions * 2),
      allow_stale = true,
    } }
    state.queries[#state.queries + 1] = entry
    return entry
  end
  if receiver then
    state.members = add(partial, { receiver }, nil,
      previous and previous.receiver == receiver and previous.members)
  end
  if partial ~= "" then
    local kinds = language and language.bare_completion_symbol_kinds
    state.direct = add(partial, nil, kinds, previous and previous.direct)
    local chunk_query = code_symbol_chunk_query(partial)
    if chunk_query and chunk_query ~= partial then
      state.chunks = add(chunk_query, nil, kinds, previous and previous.chunks)
    end
  end
  project_completion = state
end

local function reset_suggestions(skip_close)
  cancel_project_completion()
  suggestions_offset = 1
  suggestions_idx = 1
  suggestions = {}
  selection_highlight:reset()
  desc_rect = nil
  list_rect.view = nil
  wheel_rows = 0
  desc_view = nil
  desc_view_text = nil
  desc_view_font = nil

  triggered_manually = false
  manual_position = nil
  force_basic_suggestions = true
  pending_deletion_buffer = nil
  pending_tree_sitter_completion = nil
  provider_completion = nil
  reset_lsp_completion_items()

  if not skip_close then
    local buffer = core.active_view and core.active_view.buffer
    if autocomplete.on_close then
      autocomplete.on_close(buffer, suggestions[suggestions_idx])
      autocomplete.on_close = nil
    end
    autocomplete.map_manually = {}
  end
end

function update_suggestions()
  local buffer = core.active_view.buffer
  local filename = buffer and buffer.filename or ""
  pending_tree_sitter_completion = nil

  local previous = suggestions
  suggestions = {}
  desc_rect = nil

  if provider_completion then
    cancel_project_completion()
    for i, item in ipairs(provider_completion.items) do
      if i > config.plugins.autocomplete.max_suggestions then break end
      suggestions[i] = annotate_match(item, provider_completion.query)
    end
    suggestions_idx, suggestions_offset = 1, 1
    return 0
  end

  local assigned_sym = {}
  local contextual_member_count = 0

  local lsp_available = has_lsp_completion(buffer)
  local markdown = require("core.markdown.live_render").is_markdown_buffer(buffer)
  local prose_words = is_prose_buffer(buffer) and {} or nil
  prepare_project_completion(buffer, not provider_completion and not lsp_available and force_basic_suggestions
    and not markdown and project_completion_language_ids(buffer))

  -- get all relevant suggestions for given filename
  local items = {}

  local function item_richness(item)
    if type(item) ~= "table" then return 0 end
    local score = 0
    if item.preview_text and item.preview_text ~= "" then score = score + 8 end
    if item.source_line and item.source_col then score = score + 4 end
    if item.autocomplete_priority then score = score + 1 end
    return score
  end

  local function add_candidate_item(item, replace_if_richer)
    if not suggestion_within_length(item) then return false end
    local key = suggestion_text(item)
    if key == "" then return false end
    local existing = assigned_sym[key]
    if existing then
      if replace_if_richer and item_richness(item) > item_richness(existing.item) then
        items[existing.index] = item
        assigned_sym[key] = { item = item, index = existing.index }
        return true
      end
      return false
    end
    items[#items + 1] = item
    assigned_sym[key] = { item = item, index = #items }
    return true
  end

  if not lsp_available and force_basic_suggestions then
    for _, v in pairs(autocomplete.map) do
      if common.match_pattern(filename, v.files) then
        for _, item in pairs(v.items) do
          add_candidate_item(item, false)
        end
      end
    end
  end

  local manual_items = {}
  if triggered_manually then
    for _, v in pairs(autocomplete.map_manually) do
      if common.match_pattern(filename, v.files) then
        for _, item in pairs(v.items) do
          if suggestion_within_length(item) then
            table.insert(manual_items, item)
          end
        end
      end
    end
  end
  if lsp_available then
    local allow_private = partial:sub(1, 1) == "_"
    for _, item in ipairs(lsp_completion_items or {}) do
      local label = suggestion_text(item):gsub("^%s+", "")
      if #label <= max_symbol_length() and (allow_private or label:sub(1, 1) ~= "_") then
        table.insert(manual_items, item)
      end
    end
  end

  -- Append the global, local or related text symbols if applicable
  local scope = config.plugins.autocomplete.suggestions_scope
  if markdown then scope = "local" end

  if not lsp_available and force_basic_suggestions then
    local function source_location_fields(symbol, source_buffer)
      if type(symbol) ~= "table" then return nil end
      local name_start = symbol.name_range and symbol.name_range.start
      local name_end = symbol.name_range and symbol.name_range["end"]
      local path = symbol.path or symbol.abs_filename or (source_buffer and (source_buffer.abs_filename or source_buffer.filename))
      local line = name_start and name_start.line or symbol.start_line
      local col = name_start and name_start.col or symbol.start_col
      if not line or not col then return nil end
      return {
        source_buffer = source_buffer,
        source_path = path,
        source_line = line,
        source_col = col,
        source_end_line = name_end and name_end.line or symbol.end_line or line,
        source_end_col = name_end and name_end.col or symbol.end_col or col,
      }
    end

    local function add_text_symbol(name, info, icon, priority, preview_text, preview_name_span, no_icon, source)
      if name and name ~= "" and #name <= max_symbol_length() then
        local item = {
          text = name,
          info = info or "normal",
          icon = icon,
          autocomplete_priority = priority,
          preview_text = preview_text,
          preview_name_span = preview_name_span,
          no_icon = no_icon,
        }
        for k, v in pairs(source or {}) do item[k] = v end
        add_candidate_item(setmetatable(item, mt), item_richness(item) > 0)
      end
    end

    local function add_cache_symbols(symbols)
      for name in pairs(symbols or {}) do
        if name and name ~= "" and #name <= max_symbol_length() then
          if prose_words then
            local key = name:ulower()
            local previous_name = prose_words[key]
            -- Prefer a lowercase occurrence; otherwise keep a stable original spelling.
            if not previous_name or name == key or previous_name ~= key and name < previous_name then
              prose_words[key] = name
            end
          else
            add_candidate_item(setmetatable({
              text = name,
              info = "normal",
              autocomplete_source = "buffer_word",
            }, mt), false)
          end
        end
      end
    end

    -- Markdown headings belong in link completion, not prose completion.
    local locals = not markdown and tree_sitter_locals_module()
    local symbols, visible_symbols = nil, false
    if locals and locals.get_visible_buffer_symbols then
      local _, line1, col1, line2, col2 = autocomplete.get_partial_symbol()
      local reason
      symbols, reason = locals.get_visible_buffer_symbols(buffer, line1, col1, line2, col2)
      visible_symbols = symbols ~= nil and reason == nil
      if reason == "not-ready" then
        pending_tree_sitter_completion = {
          view = core.active_view,
          buffer = buffer,
          change_id = buffer:get_change_id(),
          line = line2,
          col = col2,
        }
        -- An edit makes the parse stale for a moment. The open list keeps its matching items until the
        -- parse ends. Without such items, the list waits for the parse: Buffer words would show for a
        -- few frames, and the parse can remove them. Members after a receiver come from the Project
        -- index, which does not wait for the parse.
        local kept = {}
        for _, item in ipairs(match_completion_items(previous, partial) or {}) do
          if suggestion_text(item) ~= partial then kept[#kept + 1] = item end
        end
        if not member_completion_receiver(buffer) then
          if #kept == 0 or not project_completion or not project_completion.published then
            suggestions = annotate_matches(kept, partial)
            suggestions_idx, suggestions_offset = 1, 1
            return 0
          end
          for _, item in ipairs(kept) do add_candidate_item(item, false) end
          -- Keep semantic rows while the new parse is pending, without suppressing a Project result.
          visible_symbols = true
        end
      end
    end
    if not visible_symbols and locals and locals.get_buffer_symbols then
      symbols = locals.get_buffer_symbols(buffer)
    end

    for _, symbol in ipairs(symbols or {}) do
      add_text_symbol(
        symbol.name,
        symbol.kind or "symbol",
        symbol.kind,
        symbol.autocomplete_priority,
        symbol.completion_preview,
        symbol.completion_preview_name_span,
        false,
        source_location_fields(symbol, buffer)
      )
    end

    local text_symbols = nil

    if scope == "global" then
      if visible_symbols then
        for _, d in ipairs(core.buffers) do
          if d ~= buffer and cache[d] and cache[d].symbols then add_cache_symbols(cache[d].symbols) end
        end
      else
        text_symbols = global_symbols
      end
    elseif scope == "local" and not visible_symbols and cache[buffer] and cache[buffer].symbols then
      text_symbols = cache[buffer].symbols
    elseif scope == "related" then
      for _, d in ipairs(core.buffers) do
        if buffer.syntax == d.syntax and (d ~= buffer or not visible_symbols) then
          if cache[d] and cache[d].symbols then add_cache_symbols(cache[d].symbols) end
        end
      end
    end

    add_cache_symbols(text_symbols)

    if prose_words then
      for key, name in pairs(prose_words) do
        add_candidate_item(setmetatable({
          text = name,
          info = "normal",
          autocomplete_source = "buffer_word",
          autocomplete_word_key = key,
        }, mt), false)
      end
    end

    local symbol_index = tree_sitter_symbol_index_module()
    if symbol_index and project_completion then
      local function project_item(symbol)
        local name = symbol.name
        if not name or name == "" or #name > max_symbol_length() then return nil end
        local preview_text, preview_name_span, preview_show_info, preview_context, preview_detail =
          project_symbol_preview(symbol)
        local language = tree_sitter_registry.get_by_id(symbol.language_id)
          or tree_sitter_registry.get(symbol.path or symbol.abs_filename or "", "")
        local enum_separator = language and language.enum_completion_separator
        local item = {
          text = name,
          info = preview_show_info and human_symbol_kind(symbol.kind) or (symbol.kind or "project symbol"),
          preview_text = preview_text,
          preview_name_span = preview_name_span,
          preview_show_info = preview_show_info,
          preview_context = preview_context,
          preview_detail = preview_detail,
          completion_prefix = symbol.kind == "enum_member" and preview_context and preview_context ~= ""
            and type(enum_separator) == "string" and enum_separator ~= ""
            and preview_context .. enum_separator or nil,
          icon = symbol.kind,
        }
        for k, v in pairs(source_location_fields(symbol) or {}) do item[k] = v end
        return setmetatable(item, mt)
      end

      local contextual_names = {}
      local receiver = member_completion_receiver(buffer)
      if receiver then
        local contextual_symbols = {}
        if symbol_index.current_buffer_symbols then
          local current_symbols = symbol_index.current_buffer_symbols(buffer, partial, {
            parent_names = { receiver },
            limit = math.max(20, config.plugins.autocomplete.max_suggestions * 2),
          })
          for _, symbol in ipairs(current_symbols or {}) do contextual_symbols[#contextual_symbols + 1] = symbol end
        end
        for _, symbol in ipairs(project_completion.members and project_completion.members.results or {}) do
          contextual_symbols[#contextual_symbols + 1] = symbol
        end
        local active_path = common.normalize_path(buffer.abs_filename or buffer.filename or "")
        local active_dir = active_path ~= "" and common.dirname(active_path) or ""
        local function locality(symbol)
          local path = common.normalize_path(symbol.path or symbol.abs_filename or "")
          if path ~= "" and active_path ~= "" and common.path_equals(path, active_path) then return 2 end
          if path ~= "" and active_dir ~= "" and common.path_equals(common.dirname(path), active_dir) then return 1 end
          return 0
        end
        table.sort(contextual_symbols, function(a, b)
          local al, bl = locality(a), locality(b)
          if al ~= bl then return al > bl end
          if tostring(a.name) ~= tostring(b.name) then return tostring(a.name) < tostring(b.name) end
          return tostring(a.path or a.file or "") < tostring(b.path or b.file or "")
        end)
        for _, symbol in ipairs(contextual_symbols) do
          local name = tostring(symbol.name or "")
          if name ~= "" and not contextual_names[name] then
            local item = project_item(symbol)
            if item then
              item.autocomplete_priority = 10000 + locality(symbol)
              contextual_names[name] = true
              manual_items[#manual_items + 1] = item
              contextual_member_count = contextual_member_count + 1
            end
          end
        end
      end

      local function add_project_symbols(query)
        for _, symbol in ipairs(query and query.results or {}) do
          if not contextual_names[tostring(symbol.name or "")] then
            local item = project_item(symbol)
            if item then add_candidate_item(item, item_richness(item) > 0) end
          end
        end
      end
      add_project_symbols(project_completion.direct)
      add_project_symbols(project_completion.chunks)
    end
  end

  -- when triggered manually and first character is a punctuation, it causes
  -- none of the items to match if they don't also start with the punctuation,
  -- we remove the punctuations to ensure results with plugins like lsp
  if triggered_manually then partial = partial:gsub("^%p+", "") end

  -- Do not display a completion that is already exactly under the caret. It
  -- can happen when the generic symbol scanner finds the current word in the
  -- buffer (including ordinary prose), but accepting it would not change
  -- the buffer.
  local function is_noop_completion(item)
    if type(item) == "table" and item.onselect then return false end
    if suggestion_text(item) ~= partial then return false end

    local prefix = type(item) == "table" and item.completion_prefix
    if not prefix or prefix == "" then return true end

    local av = core.active_view
    if not av or not av.buffer then return false end
    local _, line1, col1 = autocomplete.get_partial_symbol()
    local prefix_line, prefix_col = av.buffer:position_offset(line1, col1, -#prefix)
    return prefix_line == line1
      and av.buffer:get_text(prefix_line, prefix_col, line1, col1) == prefix
  end

  local si = 0 -- suggestions index
  local max_items = config.plugins.autocomplete.max_suggestions

  -- we prioritize the manually added symbols
  if #manual_items > 0 then
    local matched = match_completion_items(manual_items, partial)
    local filtered = {}
    for _, item in ipairs(matched or {}) do
      if not is_noop_completion(item) then filtered[#filtered + 1] = item end
    end
    manual_items = annotate_matches(filtered, partial)
    for i = 1, max_items do
      suggestions[i] = manual_items[i]
    end
    max_items = #suggestions >= max_items and 0 or max_items - #suggestions
    si = #suggestions
  end

  -- Match word prefixes, remove duplicates and store. If the partial looks like
  -- a code symbol with separators or camel-case chunks, append a lower-priority
  -- pass that searches those chunks independently; for example, `text_draw`
  -- also tries `text draw`, which can find `draw_text` after the direct matches.
  if max_items > 0 then
    local ordered, seen = {}, {}
    for _, item in ipairs(suggestions) do seen[suggestion_text(item)] = item end
    local matchable_items = items
    -- Automatic Buffer Word Completion is deliberately conservative. A
    -- manual invocation also allows substrings and short words.
    if not triggered_manually then
      matchable_items = {}
      for _, item in ipairs(items) do
        if automatic_buffer_word_match(item, partial) then
          matchable_items[#matchable_items + 1] = item
        end
      end
    end
    local capitalized, uppercase = false, false
    if prose_words then
      -- One capital starts a sentence. Two or more capitals request an uppercase word.
      local first = partial:usub(1, 1)
      capitalized = first ~= first:ulower()
      if capitalized and partial == partial:uupper() then
        local letters = 0
        for char in partial:ugmatch(".") do
          if char:ulower() ~= char:uupper() then letters = letters + 1 end
        end
        uppercase = letters >= 2
      end
    end
    local function append_matches(matches, query)
      for _, item in ipairs(matches or {}) do
        -- Change only matched Buffer words, never code or provider completions.
        local word = type(item) == "table" and item.autocomplete_word_key
        if word and uppercase then
          item.text = word:uupper()
        elseif word and capitalized then
          item.text = word:usub(1, 1):uupper() .. word:usub(2)
        end
        local key = suggestion_text(item)
        if key ~= "" and not is_noop_completion(item) and not seen[key] then
          annotate_match(item, query)
          seen[key] = item
          ordered[#ordered + 1] = item
        elseif key ~= "" and seen[key] and type(seen[key]) == "table" and type(item) == "table" then
          seen[key].info = seen[key].info or item.info
        end
      end
    end

    append_matches(match_completion_items(matchable_items, partial), partial)

    local chunk_query, query_chunks = code_symbol_chunk_query(partial)
    if chunk_query and chunk_query ~= partial then
      local scored = {}
      for _, match in ipairs(fuzzy_match_with_scores(matchable_items, chunk_query)) do
        local chunk_score = code_symbol_chunk_match_score(suggestion_text(match.item), query_chunks)
        if chunk_score then
          scored[#scored + 1] = {
            item = match.item,
            score = (match.score or 0) + chunk_score - 900,
          }
        end
      end
      table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return completion_sort_text(a.item) < completion_sort_text(b.item)
      end)
      local chunk_matches = {}
      for _, match in ipairs(scored) do chunk_matches[#chunk_matches + 1] = match.item end
      append_matches(chunk_matches, chunk_query)
    end

    for i = 1, math.min(max_items, #ordered) do
      suggestions[si+i] = ordered[i]
    end
  end

  suggestions_idx = 1
  suggestions_offset = 1
  return contextual_member_count
end

local function get_active_view()
  local view = core.active_view
  if view and view:extends(Editor) and not view.completion_disabled then return view end
end

local function request_lsp_completion(av, opts)
  opts = opts or {}
  local buffer = av and av.buffer
  local completion = buffer and lsp_completion_module()
  if not completion or not completion.has_available_client or not completion.has_available_client(buffer) then return false end
  local line, col = buffer:get_selection()
  local key = completion_context_key(buffer, line, col)
  if lsp_completion_context and lsp_completion_context.key == key and lsp_completion_context.pending then return true end
  lsp_completion_context = { key = key, pending = true }
  lsp_completion_items = nil
  local trigger_character = opts.trigger_character
  completion.request(buffer, {
    show = false,
    manual = opts.manual,
    trigger_character = trigger_character,
    trigger_kind = trigger_character and 2 or 1,
    on_items = function(items)
      if lsp_completion_context and lsp_completion_context.key == key then
        lsp_completion_context.pending = false
      end
      set_lsp_completion_items(buffer, line, col, items)
    end,
  })
  return true
end

local function get_suggestions_rect(av)
  if #suggestions == 0 then
    return 0, 0, 0, 0, 0, 0
  end

  local _, partial_line, partial_col, caret_line, caret_col = autocomplete.get_partial_symbol()
  local rect_x, partial_y = av:get_line_screen_position(partial_line, partial_col)
  local caret_x, caret_y = av:get_caret_screen_position(caret_line, caret_col)
  if partial_y ~= caret_y then rect_x = caret_x end
  -- The highlight can include an image below the text. Use the drawn caret.
  local _, row_y, _, row_height = av:get_caret_rect(caret_x, caret_y, caret_line, caret_col)
  row_y = row_y or caret_y
  row_height = row_height or av:get_position_caret_height(
    caret_line, caret_col,
    linewrapping.has_wrapped_line_end_affinity(av, caret_line, caret_col)
  )
  local font = av:get_font()
  local th = font:get_height()
  local lh = th + style.padding.y
  local icon_column_width = 0
  local hide_icons = config.plugins.autocomplete.hide_icons

  local bx, by, bw, bh = popup.bounds(core.root_panel)
  local view_left = math.max(bx + style.padding.x, av.position.x + style.padding.x)
  local view_right = math.min(bx + bw - style.padding.x, av.position.x + av.size.x - style.padding.x)
  local view_top = math.max(by, av.position.y)
  local view_bottom = math.min(by + bh - style.padding.y, av.position.y + av.size.y)
  if view_right <= view_left or view_bottom <= view_top
    or row_y >= view_bottom or row_y + row_height <= view_top
  then
    return 0, 0, 0, 0, 0, 0
  end

  local content_width = 0
  local has_details = false
  for _, s in ipairs(suggestions) do
    -- Names determine the width. Clip signatures and other details to fit.
    local label_font = s.preview_text and style.get_small_font(font) or font
    local w = label_font:get_width(tostring(s.text or ""))
    if not hide_icons then
      local icon_width = display_icon_width(s, lh)
      if icon_width > 0 then
        icon_column_width = math.max(icon_column_width, icon_width + style.padding.x * 3 / 8)
      end
    end
    content_width = math.max(content_width, w)
    has_details = has_details or s.preview_text ~= nil
      or (not config.plugins.autocomplete.hide_info and display_info(s) ~= nil)
  end

  local below_rect_y = math.max(view_top, row_y + row_height)
  local above_bottom = math.min(view_bottom, row_y)
  local item_limit = math.min(#suggestions, MAX_POPUP_ROWS)

  local function visible_count_for(available_height)
    return math.max(0, math.min(item_limit, math.floor((available_height - style.padding.y) / lh)))
  end

  local below_count = visible_count_for(view_bottom - below_rect_y)
  local above_count = visible_count_for(above_bottom - view_top)
  local max_items = below_count
  local rect_y = below_rect_y
  if below_count < item_limit and above_count > below_count then
    max_items = above_count
    rect_y = above_bottom - (max_items * lh + style.padding.y)
  end
  if max_items == 0 then return 0, 0, 0, 0, 0, 0 end

  local desired_width = math.ceil(
    content_width + icon_column_width + style.padding.x * 2 + TEXT_FIT_RESERVE
  )
  local column_width = font:get_width("M")
  local max_width = math.min(view_right - view_left, column_width * MAX_POPUP_COLUMNS)
  -- Rows with details get a fixed width. Plain words fit their text.
  local min_width = has_details and column_width * MIN_POPUP_COLUMNS or 0
  local rect_width = math.min(math.max(min_width, desired_width), max_width)
  -- Keep the natural width near the right edge, but never leave this Editor.
  rect_x = common.clamp(rect_x, view_left, view_right - rect_width)

  return
    rect_x,
    rect_y,
    rect_width,
    max_items * lh + style.padding.y,
    icon_column_width,
    max_items
end

local function log_popup_layout(av)
  local x, y, w, h, _, visible = get_suggestions_rect(av)
  core.log_quiet(
    "Autocomplete: %d suggestions, %d visible; popup=(%.1f,%.1f,%.1f,%.1f) Editor=(%.1f,%.1f,%.1f,%.1f)",
    #suggestions, visible, x, y, w, h, av.position.x, av.position.y, av.size.x, av.size.y
  )
end

local function get_visible_suggestion_count(av)
  if #suggestions == 0 then return 0 end
  av = av or get_active_view()
  if not av then return #suggestions end
  local _, _, _, _, _, visible_count = get_suggestions_rect(av)
  return math.max(1, math.min(#suggestions, visible_count or #suggestions))
end

-- The popup and its description box are cards with these corner radii.
local function popup_radius() return 6 * SCALE end
local function row_radius() return 4 * SCALE end

local function get_description_view(text)
  local font_size = config.plugins.autocomplete.desc_font_size
  if previous_scale ~= SCALE or desc_font_size ~= font_size then
    desc_font = style.code_font:copy(font_size * SCALE)
    desc_font_size = font_size
    previous_scale = SCALE
  end

  if
    not desc_view
    or desc_view_text ~= text
    or desc_view_font ~= desc_font
  then
    desc_view = DescriptionView(text, desc_font)
    desc_view_text = text
    desc_view_font = desc_font
  end
  return desc_view
end

local function draw_matched_text(font, base_color, match_color, item, x, y, w, h, text)
  text = text or display_text(item and item.text or "")
  local matches = item and item.autocomplete_matches
  local draw_x = x
  local run_text = ""
  local run_color = nil
  local function flush()
    if run_text == "" then return end
    common.draw_text(font, run_color or base_color, run_text, "left", draw_x, y, w, h)
    draw_x = draw_x + font:get_width(run_text)
    run_text = ""
  end
  for i = 1, #text do
    local name = item and item.name_span
    local color = matches and matches[i] and match_color
      or name and (i < name[1] or i > name[2]) and style.dim or base_color
    if run_color ~= color then
      flush()
      run_color = color
    end
    run_text = run_text .. text:sub(i, i)
  end
  flush()
  return draw_x
end

local function draw_matched_text_direct(font, base_color, match_color, item, x, y, text)
  text = tostring(text or "")
  local matches = item and item.autocomplete_matches
  local cx = x
  local run_text = ""
  local run_color = nil
  local function flush()
    if run_text == "" then return end
    cx = renderer.draw_text(font, run_text, cx, y, run_color or base_color)
    run_text = ""
  end
  for i = 1, #text do
    local color = matches and matches[i] and match_color or base_color
    if run_color ~= color then
      flush()
      run_color = color
    end
    run_text = run_text .. text:sub(i, i)
  end
  flush()
  return cx
end

local function fit_prefix(font, text, width)
  if text == "" or width <= 0 then return "" end
  if font:get_width(text) <= width then return text end
  local lo, hi = 0, #text
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    local last = mid
    while last > 0 and last < #text and common.is_utf8_cont(text, last + 1) do last = last - 1 end
    if font:get_width(text:sub(1, last)) <= width then lo = mid else hi = mid - 1 end
  end
  while lo > 0 and lo < #text and common.is_utf8_cont(text, lo + 1) do lo = lo - 1 end
  return text:sub(1, lo)
end

local function fit_suffix(font, text, width)
  if text == "" or width <= 0 then return "" end
  if font:get_width(text) <= width then return text end
  local lo, hi = 1, #text + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    local first = mid
    while first <= #text and common.is_utf8_cont(text, first) do first = first + 1 end
    if font:get_width(text:sub(first)) <= width then hi = mid else lo = mid + 1 end
  end
  while lo <= #text and common.is_utf8_cont(text, lo) do lo = lo + 1 end
  return text:sub(lo)
end

local function clipped_preview_around_name(font, text, span, width)
  text = tostring(text or "")
  if text == "" or width <= 0 then return "", nil, 1, 0, 0 end
  if font:get_width(text) <= width + TEXT_OVERFLOW_TOLERANCE then return text, span, 1, #text, 0 end
  span = span or { 1, math.min(#text, #(tostring(text):match("%S+") or text)) }
  local name_start = common.clamp(tonumber(span[1]) or 1, 1, #text)
  local name_end = common.clamp(tonumber(span[2]) or name_start, name_start, #text)
  local before = text:sub(1, name_start - 1)
  local name = text:sub(name_start, name_end)
  local after = text:sub(name_end + 1)
  local ellipsis = "..."
  local ellipsis_w = font:get_width(ellipsis)
  local name_w = font:get_width(name)
  if name_w > width then
    local prefix = fit_prefix(font, name, math.max(0, width - ellipsis_w))
    local clipped_name = prefix .. fit_prefix(font, ellipsis, width - font:get_width(prefix))
    return clipped_name, { 1, #prefix }, name_start, name_start + #prefix - 1, 0
  end
  local marker_width = (before ~= "" and ellipsis_w or 0) + (after ~= "" and ellipsis_w or 0)
  if name_w + marker_width > width then
    return name, { 1, #name }, name_start, name_end, 0
  end

  local remaining = width - name_w
  local before_budget = remaining / 2
  local after_budget = remaining - before_budget
  if before ~= "" then before_budget = math.max(0, before_budget - ellipsis_w) end
  if after ~= "" then after_budget = math.max(0, after_budget - ellipsis_w) end

  local clipped_before = fit_suffix(font, before, before_budget)
  local clipped_after = fit_prefix(font, after, after_budget)
  local before_used = font:get_width(clipped_before)
  local after_used = font:get_width(clipped_after)
  local spare = math.max(0, width - name_w - before_used - after_used
    - (clipped_before ~= before and ellipsis_w or 0)
    - (clipped_after ~= after and ellipsis_w or 0))
  if spare > 0 then
    if #clipped_before == #before and #clipped_after < #after then
      clipped_after = fit_prefix(font, after, after_budget + spare)
    elseif #clipped_after == #after and #clipped_before < #before then
      clipped_before = fit_suffix(font, before, before_budget + spare)
    end
  end

  local leading = clipped_before ~= before and ellipsis or ""
  local trailing = clipped_after ~= after and ellipsis or ""
  local clipped = leading .. clipped_before .. name .. clipped_after .. trailing
  while #clipped > 0
    and font:get_width(clipped) > width + TEXT_OVERFLOW_TOLERANCE
    and clipped_after ~= ""
  do
    clipped_after = clipped_after:usub(1, -2)
    trailing = clipped_after ~= after and ellipsis or ""
    clipped = leading .. clipped_before .. name .. clipped_after .. trailing
  end
  while #clipped > 0
    and font:get_width(clipped) > width + TEXT_OVERFLOW_TOLERANCE
    and clipped_before ~= ""
  do
    clipped_before = clipped_before:usub(2)
    leading = clipped_before ~= before and ellipsis or ""
    clipped = leading .. clipped_before .. name .. clipped_after .. trailing
  end
  local clipped_name_start = #leading + #clipped_before + 1
  return clipped, { clipped_name_start, clipped_name_start + #name - 1 },
    name_start - #clipped_before, name_end + #clipped_after, #leading
end

local function draw_label(font, item, x, y, width, height)
  local text = tostring(item.text or "")
  if text == "" then return x end
  local name = item.name_span or { 1, #text }
  local focus, offset = name, 0
  if font:get_width(text:sub(name[1], name[2])) > width then
    -- Remove parent context before shortening the name itself.
    offset = name[1] - 1
    text = text:sub(name[1], name[2])
    local first, last
    for i in pairs(item.autocomplete_matches or {}) do
      if i >= name[1] and i <= name[2] then
        first, last = math.min(first or i, i), math.max(last or i, i)
      end
    end
    focus = first and { first - offset, last - offset } or { 1, #text }
  end
  local clipped, _, first, last, leading = clipped_preview_around_name(font, text, focus, width)
  local draw_item = { autocomplete_matches = {} }
  for i in pairs(item.autocomplete_matches or {}) do
    if i - offset >= first and i - offset <= last then
      draw_item.autocomplete_matches[i - offset - first + leading + 1] = true
    end
  end
  if item.name_span then
    draw_item.name_span = { name[1] - offset - first + leading + 1, name[2] - offset - first + leading + 1 }
  end
  return draw_matched_text(font, style.text, style.accent, draw_item, x, y, width, height, clipped)
end

local function fit_info(info, width)
  if not info or info == "" or width <= 0 then return "" end
  if style.font:get_width(info) <= width then return info end
  local dots = fit_prefix(style.font, "...", width)
  return dots .. fit_suffix(style.font, info, width - style.font:get_width(dots))
end

local function draw_preview_text(font, item, x, y, w, h)
  local text, span = clipped_preview_around_name(font, item.preview_text, item.preview_name_span, w)
  if text == "" then return x end
  span = span or { 1, 0 }
  local before = text:sub(1, span[1] - 1)
  local name = text:sub(span[1], span[2])
  local after = text:sub(span[2] + 1)
  local cx = x
  if before ~= "" then cx = renderer.draw_text(font, before, cx, y, style.dim) end
  if name ~= "" then cx = draw_matched_text_direct(font, style.text, style.accent, item, cx, y, name) end
  if after ~= "" then cx = renderer.draw_text(font, after, cx, y, style.dim) end
  return cx
end

local function preferred_description_width(text, max_width)
  max_width = math.max(1, max_width or 1)
  local min_width = math.min(max_width, 160 * SCALE)
  local width = math.min(max_width, 360 * SCALE)
  text = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local line_width = desc_font:get_width(line)
    if line_width > 0 then
      width = math.max(width, math.min(max_width, line_width + style.padding.x * 4))
    end
  end
  return math.max(min_width, math.min(width, max_width))
end

-- The description goes right of the list, or left of it when it does not fit there, like a Context Menu's
-- submenu. A wide list, or a list without room beside it, has the description below it.
-- It stays in the Root Panel: in a hosted shell, the Sidebar covers the Project's surface left of it.
local function draw_description_box(text, sx, sy, sw, sh)
  local host = core.root_panel
  local bx, by, bw, bh = popup.bounds(host)
  local margin = style.padding.x
  local gap = style.padding.x / 4
  local max_width = math.max(360 * SCALE, bw * 0.65)
  local view = get_description_view(text)
  local beside = math.max(bx + bw - margin - (sx + sw + gap), sx - gap - (bx + margin))
  local x, y, flip_x, available_width
  if sw > (bw - margin * 2) * 0.5 or beside < math.min(160 * SCALE, bw - margin * 2) then
    x, y, available_width = sx, sy + sh + gap, bw - margin * 2
  else
    x, y, flip_x, available_width = sx + sw + gap, sy, sx - gap, beside
  end

  local width = preferred_description_width(text, math.min(max_width, available_width))
  local _, content_height = view:get_rendered_size(width)
  local max_height = math.max(120 * SCALE, bh * 0.55)
  local height = math.min(content_height, max_height, math.max(by + bh - margin - y, 1))
  x, y, width = popup.place(host, x, y, width, height, flip_x, margin)

  card.draw(x, y, width, height, popup_radius())
  view:draw_at(x, y, width, height, nil, true)
  desc_rect = desc_box
  desc_rect.x, desc_rect.y, desc_rect.w, desc_rect.h = x, y, width, height
end

local function draw_suggestion_row(font, suggestion, rx, y, rw, lh, icon_column_width)
  local icon_l_padding, icon_r_padding = 0, 0
  if icon_column_width > 0 then
    if config.plugins.autocomplete.icon_position == "left" then
      draw_display_icon(suggestion, rx + style.padding.x * 0.75, y, icon_column_width - style.padding.x * 3 / 8, lh)
      icon_l_padding = icon_column_width
    else
      local icon_x = rx + rw - style.padding.x - icon_column_width + style.padding.x * 3 / 8
      draw_display_icon(suggestion, icon_x, y, icon_column_width - style.padding.x * 3 / 8, lh)
      icon_r_padding = icon_column_width
    end
  end

  local hide_info = config.plugins.autocomplete.hide_info
  local info = not hide_info and display_info(suggestion) or nil
  local text_width = rw - icon_l_padding - icon_r_padding - style.padding.x * 2
  local text_padding = rx + icon_l_padding + style.padding.x

  if text_width <= 0 then return end
  core.push_clip_rect(text_padding, y, text_width, lh)
  if suggestion.preview_text then
    local preview_font = style.get_small_font(font)
    local preview_y = y + math.max(0, math.floor((lh - preview_font:get_height()) / 2))
    local preview_info = suggestion.preview_show_info and not hide_info and display_info(suggestion) or nil
    local name_width = preview_font:get_width(tostring(suggestion.text or ""))
    local info_budget = math.max(0, math.min(text_width * 0.4, text_width - name_width - style.padding.x))
    preview_info = fit_info(preview_info, info_budget)
    local info_width = preview_info and preview_info ~= "" and style.font:get_width(preview_info) or 0
    local info_gap = info_width > 0 and style.padding.x or 0
    local preview_width = math.max(0, text_width - info_width - info_gap)
    draw_preview_text(preview_font, suggestion, text_padding, preview_y, preview_width, lh)
    if info_width > 0 then
      common.draw_text(
        style.font, style.dim, preview_info, "right",
        text_padding, y, text_width, lh
      )
    end
  else
    local basename = info and info:match("[^/\\]+$") or ""
    local info_budget = math.max(
      math.min(style.font:get_width(basename), text_width * 0.4),
      text_width - font:get_width(suggestion.text) - style.padding.x
    )
    info = fit_info(info, info_budget)
    local info_width = style.font:get_width(info)
    local gap = info_width > 0 and style.padding.x or 0
    local label_width = math.max(0, text_width - info_width - gap)
    draw_label(font, suggestion, text_padding, y, label_width, lh)
    if info and info ~= "" then
      common.draw_text(
        style.font, style.dim, info, "right",
        text_padding, y, text_width, lh
      )
    end
  end
  core.pop_clip_rect()
end

---Draw the current completion rows for an Editor.
function autocomplete.draw(av)
  if #suggestions <= 0 then
    return
  end

  local rx, ry, rw, rh, icon_column_width, visible_count = get_suggestions_rect(av)
  desc_rect = nil
  list_rect.view = nil
  if visible_count == 0 then return end
  card.draw(rx, ry, rw, rh, popup_radius())

  local font = av:get_font()
  local lh = font:get_height() + style.padding.y
  local y = ry + style.padding.y / 2
  local show_count = math.min(#suggestions, visible_count)
  local list = list_rect
  list.view, list.x, list.y, list.w, list.h = av, rx, ry, rw, rh
  list.row_y, list.row_h, list.rows = y, lh, show_count
  local start_index = suggestions_offset
  local selected_item, selected_desc

  -- The selected row is a pill inset from the card's edges.
  local shown = suggestions_idx - start_index
  if shown >= 0 and shown < show_count then selection_highlight:step(shown * lh, lh) else selection_highlight:step() end
  local inset = 4 * SCALE
  selection_highlight:draw(rx + inset, y, rw - 2 * inset, row_radius(), style.card_selection)

  for i=start_index, start_index+show_count-1, 1 do
    local s = suggestions[i]
    if not s then break end
    draw_suggestion_row(font, s, rx, y, rw, lh, icon_column_width)
    if suggestions_idx == i then
      selected_item = s
      selected_desc = s.desc
      if s.onhover then
        s.onhover(suggestions_idx, s)
        s.onhover = nil
      end
    end
    y = y + lh
  end

  if selected_item and selected_desc and #selected_desc > 0 then
    draw_description_box(selected_desc, rx, ry, rw, rh)
  end
end

local function show_autocomplete(opts)
  opts = opts or {}
  local av = get_active_view()
  if av then
    local was_open = #suggestions > 0
    refresh_providers(av)
    -- update partial symbol and suggestions
    partial = autocomplete.get_partial_symbol()

    local buffer = av.buffer
    local completion = lsp_completion_module()
    local lsp_available = completion and completion.has_available_client and completion.has_available_client(buffer)
    local trigger_character = nil
    if lsp_available and opts.text and completion.is_trigger_character and completion.is_trigger_character(buffer, opts.text) then
      trigger_character = opts.text:sub(-1)
    end
    local member_receiver = member_completion_receiver(buffer)
    local should_open_normally = triggered_manually
      or provider_completion ~= nil
      or #partial >= config.plugins.autocomplete.min_len
      or (opts.keep_open and #partial > 0)
      or trigger_character ~= nil
    local should_open = should_open_normally or member_receiver ~= nil

    if should_open then
      if lsp_available and not provider_completion then
        request_lsp_completion(av, { manual = triggered_manually, trigger_character = trigger_character })
      end
      local contextual_member_count = update_suggestions()
      if member_receiver and not should_open_normally and contextual_member_count == 0 then
        if pending_tree_sitter_completion or (project_completion and not project_completion.published) then
          suggestions = {}
        else
          reset_suggestions()
        end
      end

      if not triggered_manually then
        last_line, last_col = av.buffer:get_selection()
        last_buffer = av.buffer
      else
        local line, col = av.buffer:get_selection()
        local char = av.buffer:get_char(line, col-1, line, col-1)

        if not provider_completion and (char:match("%s") or (char:match("%p") and col ~= last_col and not lsp_available)) then
          reset_suggestions()
        end
      end
    else
      reset_suggestions()
    end
    if not was_open and #suggestions > 0 then log_popup_layout(av) end
  end
end

--
-- Patch event logic into RootPanel and Buffer
--
local on_text_input = RootPanel.on_text_input
local on_buffer_close = Buffer.on_close
local on_mouse_pressed = RootPanel.on_mouse_pressed
local on_mouse_released = RootPanel.on_mouse_released
local on_mouse_moved = RootPanel.on_mouse_moved
local on_mouse_wheel = RootPanel.on_mouse_wheel
local on_focus_lost = RootPanel.on_focus_lost
local update = RootPanel.update
local draw = RootPanel.draw

RootPanel.on_text_input = function(self, text, ...)
  on_text_input(self, text, ...)
  show_autocomplete({ text = text })
end

-- Pointer input follows the Context Menu: hover selects a row, and a release on a row chooses it after a press
-- on the popup. Unlike the menu, the popup does not hold input: a press elsewhere closes it and goes on to the
-- View under it, and the wheel scrolls a long list.

-- The suggestion under the point as the last frame drew it: its index, or false on the list's card outside a
-- row. Nil off the list.
local function list_hit(x, y)
  local list = list_rect
  if not list.view or list.view ~= get_active_view() or not popup.contains(list, x, y) then return nil end
  local row = math.floor((y - list.row_y) / list.row_h)
  local index = suggestions_offset + row
  return row >= 0 and row < list.rows and suggestions[index] ~= nil and index
end

local function hover(index)
  if index and index ~= suggestions_idx then
    suggestions_idx = index
    core.redraw = true
  end
end

-- Scrolls the list by wheel movement. Whole rows scroll; the rest waits for more movement.
local function scroll_list(amount)
  wheel_rows = wheel_rows - amount * config.mouse_wheel_scroll / list_rect.row_h
  local rows = wheel_rows < 0 and math.ceil(wheel_rows) or math.floor(wheel_rows)
  wheel_rows = wheel_rows - rows
  local last = math.max(1, #suggestions - list_rect.rows + 1)
  local offset = common.clamp(suggestions_offset + rows, 1, last)
  if offset == suggestions_offset then
    wheel_rows = 0
  else
    suggestions_offset = offset
    core.redraw = true
  end
end

RootPanel.on_mouse_pressed = function(self, button, x, y, clicks)
  local on_list = list_hit(x, y) ~= nil
  if on_list or (desc_view and popup.contains(desc_rect, x, y)) then
    -- The Editor under the popup does not get the press, so its caret stays where a suggestion goes.
    self.mouse.x, self.mouse.y = x, y
    pressed_button = button
    if not on_list then desc_view:on_mouse_pressed(button, x, y, clicks) end
    return true
  end
  if #suggestions > 0 then
    core.log_quiet("Autocomplete: closed for a %s press outside the popup", button)
    reset_suggestions()
  end
  return on_mouse_pressed(self, button, x, y, clicks)
end

RootPanel.on_mouse_released = function(self, button, x, y, ...)
  if desc_view then
    desc_view:on_mouse_released(button, x, y)
  end
  if pressed_button == button then
    pressed_button = nil
    local index = button == "left" and list_hit(x, y)
    if index then
      suggestions_idx = index
      core.log_quiet("Autocomplete: pointer chose suggestion %d", index)
      command.perform("autocomplete:complete")
    end
    return true
  end
  return on_mouse_released(self, button, x, y, ...)
end

-- The pointer is over the popup: the View under it gets no hover.
local function cover_view(root, x, y)
  root.mouse.x, root.mouse.y = x, y
  local view = root.overlapping_view
  root.overlapping_view = nil
  if view then view:on_mouse_left() end
end

RootPanel.on_mouse_moved = function(self, x, y, dx, dy)
  local scrolling = desc_view and desc_view:scrollbar_dragging()
  local index
  if not (self.grab or scrolling) then index = list_hit(x, y) end
  if index ~= nil then
    cover_view(self, x, y)
    hover(index)
    if desc_view then desc_view:on_mouse_left() end
    core.request_cursor("arrow")
    return true
  end
  if desc_view and (scrolling or (not self.grab and popup.contains(desc_rect, x, y))) then
    cover_view(self, x, y)
    desc_view:on_mouse_moved(x, y, dx, dy)
    core.request_cursor(desc_view.cursor)
    core.redraw = true
    return true
  elseif desc_view then
    desc_view:on_mouse_left()
  end
  return on_mouse_moved(self, x, y, dx, dy)
end

-- Like a Context Menu, the popup closes when the Project loses the keyboard, such as for a click on the Sidebar.
RootPanel.on_focus_lost = function(self, ...)
  if #suggestions > 0 then
    core.log_quiet("Autocomplete: closed because the Window lost focus")
    reset_suggestions()
  end
  return on_focus_lost(self, ...)
end

RootPanel.on_mouse_wheel = function(self, y, x)
  local mx, my = self.mouse.x, self.mouse.y
  if list_hit(mx, my) ~= nil then
    if y and y ~= 0 then
      scroll_list(y)
      hover(list_hit(mx, my))
    end
    return true
  end
  if desc_view and popup.contains(desc_rect, mx, my) then
    if keymap.modkeys["shift"] then
      x = y
      y = 0
    end
    if y and y ~= 0 then
      desc_view.scroll.to.y = desc_view.scroll.to.y + y * -config.mouse_wheel_scroll
    end
    if x and x ~= 0 then
      desc_view.scroll.to.x = desc_view.scroll.to.x + x * -config.mouse_wheel_scroll
    end
    core.redraw = true
    return true
  end
  return on_mouse_wheel(self, y, x)
end

Buffer.register_text_transaction_handler("autocomplete", function(buffer, transaction)
  if transaction and transaction.type == "paste" then pending_paste_buffer = buffer end
  if buffer ~= last_buffer or (#suggestions == 0 and not project_completion) then return end

  local deleted = transaction and transaction.edits and #transaction.edits > 0
  for _, edit in ipairs(transaction and transaction.edits or {}) do
    if edit.text ~= "" or edit.old_text == "" then
      deleted = false
      break
    end
  end
  pending_deletion_buffer = deleted and buffer or nil
end)

Buffer.on_close = function(self)
  if project_completion and project_completion.buffer == self then cancel_project_completion() end
  on_buffer_close(self)
  if cache[self] then cache[self] = nil end
end

RootPanel.update = function(...)
  update(...)

  if desc_view then
    desc_view:update()
  end

  local av = get_active_view()
  if av then
    local line, col = av.buffer:get_selection()
    local deleted = pending_deletion_buffer == av.buffer and (#suggestions > 0 or project_completion ~= nil)
    pending_deletion_buffer = nil
    -- A paste opens completion only where a provider owns the caret, such as a Markdown link target.
    local pasted = pending_paste_buffer == av.buffer
    pending_paste_buffer = nil
    if pasted then
      refresh_providers(av)
      pasted = provider_completion ~= nil
      if pasted then core.log_quiet("Autocomplete: opening provider completion after paste in %s", av.buffer:get_name()) end
    end

    if pasted then
      show_autocomplete()
    elseif deleted and line == last_line and col <= last_col then
      show_autocomplete({ keep_open = true })
    elseif not triggered_manually then
      if line ~= last_line or col ~= last_col then
        reset_suggestions()
      end
    else
      if line ~= last_line or col < last_col then
        reset_suggestions()
      end
    end
  end

  local refresh = false
  local state = project_completion
  if state and not project_completion_current(av) then
    reset_suggestions()
    state = nil
  end
  -- Start only the final input context in this frame. A burst must not queue obsolete searches.
  if state and not state.published then
    wake_project_completion()
    local complete = true
    local index = tree_sitter_symbol_index_module()
    for _, query in ipairs(state.queries) do
      if not query.done then
        local request = query.request
        if request and request.done then
          query.request = nil
          if request.status == "fresh" or request.status == "stale" then
            query.results, query.done = request.results, true
          elseif request.status ~= "stale-cancelled" then
            query.results, query.done = nil, true
            core.log_quiet("Autocomplete: Project query failed: %s", tostring(request.reason))
          end
        end
        if not query.done and not query.request then
          local reason, status
          query.request, reason, status = index.workspace_symbols_async(query.query, query.opts)
          if not query.request and status ~= "pending" then
            query.results, query.done = nil, true
            core.log_quiet("Autocomplete: Project query unavailable: %s", tostring(reason))
          end
        end
        if not query.done then complete = false end
      end
    end
    if complete then state.published, refresh = true, true end
  end

  local pending = pending_tree_sitter_completion
  if pending then
    local buffer = pending.buffer
    local line, col = buffer:get_selection()
    if av ~= pending.view or av.buffer ~= buffer or buffer:get_change_id() ~= pending.change_id
      or line ~= pending.line or col ~= pending.col then
      reset_suggestions()
      return
    end
    refresh = refresh or (buffer.treesitter and buffer.treesitter.status == "ready")
  end
  if refresh then
    local selected = suggestions[suggestions_idx]
    local offset = suggestions_offset
    show_autocomplete({ keep_open = #suggestions > 0 })
    -- Keep the user's selected name when a symbol replaces its Buffer word.
    if selected then
      for i, item in ipairs(suggestions) do
        if suggestion_text(item) == suggestion_text(selected) then
          suggestions_idx = i
          suggestions_offset = common.clamp(offset, math.max(1, i - get_visible_suggestion_count(av) + 1), i)
          break
        end
      end
    end
    core.redraw = true
    core.log_quiet("Autocomplete: refreshed %d suggestion(s) in %s", #suggestions, av.buffer:get_name())
  end
end

RootPanel.draw = function(...)
  draw(...)

  local av = get_active_view()
  if av then
    -- draw suggestions box after everything else
    core.root_panel:defer_draw(autocomplete.draw, av)
  end
end

--
-- Public functions
--

---Manually invoke the completion list using already registered symbols.
---@param on_close? plugins.autocomplete.onclose
---@param opts? table
function autocomplete.open(on_close, opts)
  opts = opts or {}
  triggered_manually = true

  if on_close then
    if autocomplete.on_close then
      local current_on_close = autocomplete.on_close
      autocomplete.on_close = function (buffer, item)
        current_on_close(buffer, item)
        on_close(buffer, item)
      end
    else
      autocomplete.on_close = on_close
    end
  end

  local av = get_active_view()
  if av then
    local line, col = av.buffer:get_selection()
    manual_position = { av.buffer, line, col }
    if opts.force_basic ~= false then refresh_providers(av) end
    partial = autocomplete.get_partial_symbol()
    if opts.force_basic ~= nil then
      force_basic_suggestions = opts.force_basic == true
    else
      force_basic_suggestions = at_word_completion_position() or member_completion_receiver(av.buffer) ~= nil
    end
    last_line, last_col = av.buffer:get_selection()
    last_buffer = av.buffer
    if not provider_completion then request_lsp_completion(av, { manual = true }) end
    update_suggestions()
    if #suggestions > 0 then log_popup_layout(av) end
  end
end

function autocomplete.trigger()
  autocomplete.open()
end

---Show the completion again, as typing does, after a provider's data arrives later.
function autocomplete.refresh()
  show_autocomplete()
end

---Manually close the completions list.
function autocomplete.close()
  reset_suggestions()
end

---Check if the completion lists is visible.
---@return boolean
function autocomplete.is_open()
  return #suggestions > 0
end

---Check whether completion is waiting for parsing or a search result.
function autocomplete.is_pending()
  return pending_tree_sitter_completion ~= nil
    or (project_completion ~= nil and not project_completion.published)
    or (lsp_completion_context ~= nil and lsp_completion_context.pending == true)
end

---Return the currently selected completion item, if any.
---@return plugins.autocomplete.symbolinfo?
function autocomplete.get_selected_suggestion()
  return suggestions[suggestions_idx]
end

---Manually invoke the completion list using the provided symbols.
---@param completions plugins.autocomplete.symbols
---@param on_close? plugins.autocomplete.onclose
function autocomplete.complete(completions, on_close)
  reset_suggestions(true)

  autocomplete.add(completions, true)

  autocomplete.open(on_close, { force_basic = false })
end

---Check if autocomplete can be triggered by checking if current
---partial symbol meets the required minimum autocompletion len.
---@return boolean
function autocomplete.can_complete()
  if #partial >= config.plugins.autocomplete.min_len then
    return true
  end
  return false
end

---Register a font icon that can be assigned to completion items.
---@param name string
---@param character string
---@param font? renderer.font
---@param color? string | renderer.color A style.syntax[] name or specific color
function autocomplete.add_icon(name, character, font, color)
  local color_type = type(color)
  assert(
    not color or color_type == "table"
      or (color_type == "string" and style.syntax[color]),
    "invalid icon color given"
  )
  autocomplete.icons[name] = {
    char = character,
    font = font or style.code_font,
    color = color or "keyword"
  }
end

--
-- Register built-in syntax symbol types icon
--
for name, _ in pairs(style.syntax) do
  autocomplete.add_icon(name, "M", style.icon_font, name)
end

--
-- Commands
--
local function quiet_log(...)
  if core.log_quiet then core.log_quiet(...) end
end

local function source_range(item)
  if not item or not item.source_line or not item.source_col then return nil end
  local line1 = item.source_line
  local col1 = item.source_col
  return line1, col1, item.source_end_line or line1, item.source_end_col or col1
end

local function select_source_range(view, line1, col1, line2, col2)
  if not view or not view.buffer then return false end
  local function select_range()
    if view.expand_folds_covering_range then
      view:expand_folds_covering_range(line1, col1, line2, col2, "autocomplete-source")
    end
    view.buffer:set_selection(line1, col1, line2, col2)
    return true
  end
  if view.with_selection_state then return view:with_selection_state(select_range) end
  return select_range()
end

local function open_completion_source_view(item, target_opposite, line1, col1, line2, col2, restore_focus)
  local path = item.source_path
  local panes = require "core.panes"
  local active_textview = get_active_view()
  local source_pane = panes.pane_for_view(active_textview) or panes.active()
  local opts = {
    pane = source_pane,
    placement = target_opposite and "split" or "current",
    direction = target_opposite and "right" or nil,
    line = line1,
    col = col1,
    line2 = line2,
    col2 = col2,
    focus = true,
  }
  if path and path ~= "" then return core.open_file(path, opts) end
  if item.source_buffer and (target_opposite or not active_textview or active_textview.buffer ~= item.source_buffer) then
    local Editor = require "core.editor"
    return panes.place(function() return Editor(item.source_buffer) end, opts)
  end
  return active_textview
end

local function reveal_completion_source(target_opposite)
  local item = suggestions[suggestions_idx]
  local line1, col1, line2, col2 = source_range(item)
  if not line1 then
    quiet_log("Autocomplete source navigation ignored item without source location")
    return true
  end

  local restore_focus = get_active_view()
  reset_suggestions()
  local view = open_completion_source_view(item, target_opposite, line1, col1, line2, col2, restore_focus)
  if not view or not view.buffer then
    quiet_log("Autocomplete source navigation could not open source for %s", tostring(item.text or item))
    return true
  end

  if not target_opposite then select_source_range(view, line1, col1, line2, col2) end
  return true
end

local function textview_predicate()
  local active_textview = get_active_view()
  return active_textview ~= nil, active_textview
end

local function predicate()
  local active_textview = get_active_view()
  return active_textview and active_textview.buffer == last_buffer and #suggestions > 0, active_textview
end

command.add(textview_predicate, {
  ["autocomplete:trigger"] = function()
    autocomplete.trigger()
  end,
})

command.add(predicate, {
  ["autocomplete:complete"] = function(dv)
    if dv.can_edit and not dv:can_edit("autocomplete", { warn = true }) then return end
    local buffer = dv.buffer
    local item = suggestions[suggestions_idx]
    local inserted = false
    if item.onselect then
      inserted = item.onselect(suggestions_idx, item)
    end
    if not inserted then
      local current_partial = autocomplete.get_partial_symbol()
      local sz = #current_partial

      local edits = {}
      local final_by_idx = {}
      for idx, line1, col1, line2, col2 in buffer:get_selections(true) do
        local n = col1 - 1
        local line = buffer.lines[line1]
        local replace_line1, replace_col1 = line1, col1
        for i = 1, sz + 1 do
          local j = sz - i
          local subline = line:sub(n - j, n)
          local subpartial = current_partial:sub(i, -1)
          if subpartial == subline then
            replace_col1 = n - j
            break
          end
        end
        edits[#edits + 1] = {
          line1 = replace_line1,
          col1 = replace_col1,
          line2 = line2,
          col2 = col2,
          text = item.completion_prefix
            and line:sub(replace_col1 - #item.completion_prefix, replace_col1 - 1) ~= item.completion_prefix
            and item.completion_prefix .. item.text
            or item.text,
          idx = idx,
        }
        final_by_idx[idx] = "end"
      end

      if #edits > 0 then
        buffer:apply_edits(edits, {
          type = "insert",
          selections = buffer:selections_after_edits(edits, final_by_idx),
          last_selection = buffer.last_selection,
          merge_cursors = false,
        })
      end
    end
    reset_suggestions()
  end,

  ["autocomplete:previous"] = function(dv)
    suggestions_idx = (suggestions_idx - 2) % #suggestions + 1

    local ah = get_visible_suggestion_count(dv)
    if suggestions_offset > suggestions_idx then
      suggestions_offset = suggestions_idx
    elseif suggestions_offset + ah < suggestions_idx + 1 then
      suggestions_offset = suggestions_idx - ah + 1
    end
  end,

  ["autocomplete:next"] = function(dv)
    suggestions_idx = (suggestions_idx % #suggestions) + 1

    local ah = get_visible_suggestion_count(dv)
    if suggestions_offset + ah < suggestions_idx + 1 then
      suggestions_offset = suggestions_idx - ah + 1
    elseif suggestions_offset > suggestions_idx then
      suggestions_offset = suggestions_idx
    end
  end,

  ["autocomplete:cycle"] = function()
    local newidx = suggestions_idx + 1
    suggestions_idx = newidx > #suggestions and 1 or newidx
  end,

  ["autocomplete:go_to_declaration"] = function()
    return reveal_completion_source(false)
  end,

  ["autocomplete:go_to_declaration_opposite"] = function()
    return reveal_completion_source(true)
  end,
})

command.add(function()
  return predicate() or (pending_tree_sitter_completion and pending_tree_sitter_completion.view == get_active_view())
    or (project_completion and project_completion.view == get_active_view())
end, {
  ["autocomplete:cancel"] = function()
    reset_suggestions()
  end,
})

poi.add_activation_provider("autocomplete-source", {
  priority = 200,
  point_at_caret = function()
    local active_textview = get_active_view()
    if not active_textview or active_textview.buffer ~= last_buffer or #suggestions == 0 then return nil end
    local line, col = active_textview.buffer:get_selection()
    return {
      kind = "completion-source",
      line = line,
      col = col,
      line2 = line,
      col2 = col + 1,
      text_bounds = true,
      activate = function(_, _, opts)
        return reveal_completion_source(opts and opts.placement == "split")
      end,
    }
  end,
})

--
-- Keymaps
--
pcall(require, "core.commands.language")
keymap.add {
  ["alt+space"]    = "autocomplete:trigger",
  ["tab"]          = "autocomplete:complete",
  ["up"]           = "autocomplete:previous",
  ["down"]         = "autocomplete:next",
  ["escape"]       = "autocomplete:cancel",
}

keymap.add_direct {
  ["ctrl+space"] = "autocomplete:trigger",
}

autocomplete._test = {
  code_symbol_chunk_query = code_symbol_chunk_query,
  code_symbol_chunk_match_score = code_symbol_chunk_match_score,
  get_suggestions_rect = get_suggestions_rect,
}

return autocomplete
