local core = require "core"
local perf = require "core.perf"
local common = require "core.common"
local config = require "core.config"
local Editor = require "core.editor"
local file_icons = require "core.file_icons"
local attachments = require "core.markdown.attachments"
local callouts = require "core.markdown.callouts"
local images = require "core.markdown.images"
local image_controls = require "core.markdown.image_controls"
local image_animation = require "core.image_animation"
local fence_highlight = require "core.markdown.fence_highlight"
local link_completion = require "core.markdown.completion"
local footnotes = require "core.markdown.footnotes"
local heading_outline = require "core.markdown.heading_outline"
local live_fonts = require "core.markdown.live_fonts"
local linewrapping = require "core.linewrapping"
local markdown_links = require "core.markdown.links"
local markdown_model = require "core.markdown.model"
local edit_projection = require "core.markdown.edit_projection"
local markdown_tables = require "core.markdown.tables"
local presentation_snapshot = require "core.markdown.presentation_snapshot"
local table_presentation = require "core.markdown.table_presentation"
local tokenizer = require "core.tokenizer"
local vault_index = require "core.markdown.vault_index"
local style = require "core.style"

local live = {}
require "core.bit"
live._band = bit.band
live._LM = markdown_model.LINE_MASK or {
  HEADING = 1, PARAGRAPH = 2, QUOTE = 4, LIST = 8,
  CODE_FENCED = 16, RAW_BLOCK = 32, THEMATIC_BREAK = 64, TABLE = 128,
  COMMENT = 256, FORMATTING = 512, LINK = 1024, MATH = 2048,
  HARD_BREAK = 4096, FOOTNOTE = 8192, TAG = 16384, OTHER = 32768,
}
live._LM_SPECIAL = 65533 -- all bits except PARAGRAPH (2)
live._LM_BLOCK_FRAG = live._LM.QUOTE + live._LM.LIST + live._LM.THEMATIC_BREAK + live._LM.TABLE + live._LM.OTHER
live._LM_BG = live._LM.QUOTE + live._LM.CODE_FENCED + live._LM.RAW_BLOCK
live._LM_FOOTNOTE_OR_FMT = live._LM.FOOTNOTE + live._LM.FORMATTING
live._LM_FMT_OR_CMT = live._LM.FORMATTING + live._LM.COMMENT
live._compare_fragments = function(a, b) return (a.source_col1 or 1) < (b.source_col1 or 1) end
live._maybe_list_prefix = function(text)
  if not text or text == "" then return false end
  local idx = text:find("[^ \t]")
  if not idx then return false end
  local b = text:byte(idx)
  return b == 45 or b == 42 or b == 43 or (b >= 48 and b <= 57)
end
live._line_mask = function(view, line)
  local owner = view.__markdown_live_owner
  if owner and owner.presentation_snapshot then return nil end
  local instance = owner and owner.semantic_model
  if not instance or instance.status ~= "ready"
    or instance.published_revision ~= view.buffer.text_revision
  then
    return nil
  end
  return instance:line_mask(line)
end
live.view_icon = require("core.view_icons").register(
  "markdown", require("core.view_icons").file("view.md")
)
local edit_visual_projection = {}
local refresh_projected_reveal
local heading_render_line
local provider_generation_state

local PROVIDER_ID = "markdown-live"
local MARKDOWN_EXTENSIONS = { md = true, markdown = true, mdown = true }
local IMAGE_EXTENSIONS = { avif = true, bmp = true, gif = true, jpeg = true, jpg = true, png = true, svg = true, webp = true }
local AUDIO_EXTENSIONS = { flac = true, mp3 = true, ogg = true, wav = true }
local VIDEO_EXTENSIONS = { mov = true, mp4 = true, webm = true }
local PROSE_FONT_ROLE_NAMES = {
  "markdown_body_font", "prose_strong_font", "prose_emphasis_font",
  "prose_strong_emphasis_font", "prose_heading_font",
  "prose_heading_emphasis_font",
}

-- Strips a buffer line's newline. Copying a long line, such as an embedded
-- image, costs milliseconds, and render lookups strip the same line many
-- times per frame. Strings are interned, so a long raw line is a cheap key.
local LONG_SOURCE_LINE = 4096
local stripped_long_lines, stripped_long_count = {}, 0

local function source_line_text(view, line)
  local raw = view.buffer.lines[line] or ""
  local len = #raw
  if len == 0 or raw:byte(len) ~= 10 then return raw end
  if len < LONG_SOURCE_LINE then return raw:sub(1, len - 1) end
  local text = stripped_long_lines[raw]
  if text then return text end
  if stripped_long_count >= 8 then stripped_long_lines, stripped_long_count = {}, 0 end
  text = raw:sub(1, len - 1)
  stripped_long_lines[raw] = text
  stripped_long_count = stripped_long_count + 1
  return text
end

local function extension(path)
  return (path or ""):match("%.([^.\\/]+)$") and (path or ""):match("%.([^.\\/]+)$"):lower() or nil
end

function live.is_markdown_buffer(buffer)
  if not buffer then return false end
  local syntax_name = buffer.syntax and buffer.syntax.name
  if type(syntax_name) == "string" then
    return syntax_name:lower():find("markdown", 1, true) ~= nil
  end
  return MARKDOWN_EXTENSIONS[extension(buffer.abs_filename or buffer.filename or "") or ""] == true
end

local function line_is_wrapped(view, line)
  local idx = view.wrapped_settings and view.wrapped_line_to_idx and view.wrapped_line_to_idx[line]
  if not idx then return false end
  local next_idx = view.wrapped_line_to_idx[line + 1]
  local total = next_idx and (next_idx - idx)
    or (math.floor(#(view.wrapped_lines or {}) / 2) - idx + 1)
  return total > 1
end

local function fence_marker(line)
  local indent, ticks = line:match("^(%s*)(`+)")
  if ticks and #indent <= 3 and #ticks >= 3 then return "`", #ticks end
  local tildes
  indent, tildes = line:match("^(%s*)(~+)")
  if tildes and #indent <= 3 and #tildes >= 3 then return "~", #tildes end
end

local function closes_fence(line, marker, count)
  local indent, run, rest = line:match("^(%s*)(" .. (marker == "`" and "`+" or "~+") .. ")(%s*)$")
  return run and #indent <= 3 and #run >= count and rest ~= nil
end

local semantic_line
local indented_code_for_line
local semantic_line_background

local function raw_block_for_line(view, line)
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "code_fenced" or node.type == "code_indented"
      or node.type == "html" or node.type == "frontmatter"
    then
      return node
    end
  end
end

local function current_selection_state(view)
  if view.get_line_render_selection_state then return view:get_line_render_selection_state() end
  return view.selection_state or { selections = view.buffer.selections }
end

local function heading_for_line(line_text, line)
  local indent, marks = line_text:match("^(%s*)(#+)%s+")
  if not marks or #marks > 6 then return nil end
  local content_col1 = #indent + #marks + 1
  while line_text:sub(content_col1, content_col1):match("%s") do content_col1 = content_col1 + 1 end
  local content_col2 = #line_text + 1
  local before_closing = line_text:match("^(.-)%s+#+%s*$")
  if before_closing and #before_closing >= content_col1 then
    content_col2 = #before_closing + 1
  else
    while content_col2 > content_col1 and line_text:sub(content_col2 - 1, content_col2 - 1):match("%s") do
      content_col2 = content_col2 - 1
    end
  end
  return {
    level = #marks,
    line = line,
    marker_col1 = #indent + 1,
    content_col1 = content_col1,
    content_col2 = content_col2,
    text = line_text:sub(content_col1, content_col2 - 1),
  }
end

local function current_semantic_model(view)
  local instance = markdown_model.peek(view.buffer)
  if instance and instance.status == "ready"
    and instance.published_revision == view.buffer.text_revision
  then
    return instance
  end
end

local function render_semantic_model(view, line)
  local instance = current_semantic_model(view)
  if instance then return instance end
  instance = presentation_snapshot.semantic_line(view, line)
  if instance then return instance end
  local owner = view.__markdown_live_owner
  if owner and owner.semantic_pending_line and line >= owner.semantic_pending_line then return nil end
  instance = markdown_model.peek(view.buffer)
  if instance and instance.can_render_published_line
    and instance:can_render_published_line(line)
  then
    return instance
  end
end

semantic_line = function(view, line)
  local instance = render_semantic_model(view, line)
  if not instance then return nil end
  local projected_instance, query_line = presentation_snapshot.semantic_line(view, line)
  query_line = projected_instance == instance and query_line or line
  local cache = view.__markdown_live_semantic_line_cache
  if not cache or cache.generation ~= instance.generation
    or cache.revision ~= view.buffer.text_revision
  then
    cache = {
      generation = instance.generation,
      revision = view.buffer.text_revision,
      lines = {},
      projected_nodes = {},
      count = 0,
    }
    view.__markdown_live_semantic_line_cache = cache
  end
  if cache.lines[line] == nil then
    local max_entries = view.__async_wrap_background_pass and 256 or 512
    if (cache.count or 0) >= max_entries then
      cache.lines = {}
      cache.projected_nodes = {}
      cache.count = 0
    end
    local nodes, reason = instance:nodes_for_lines(query_line, query_line, {
      limit = 512, allow_pending_result = instance.status == "pending",
    })
    if reason == "limit" then
      core.log_quiet("Markdown semantic render query was truncated on line %d; using fallback", line)
      nodes = nil
    end
    if projected_instance == instance then
      local projected = {}
      for _, node in ipairs(nodes or {}) do
        local key = node.id
        local copy = key and cache.projected_nodes[key] or nil
        if copy == nil then
          copy = presentation_snapshot.semantic_node(view, node) or false
          if key then cache.projected_nodes[key] = copy end
        end
        if copy then projected[#projected + 1] = copy end
      end
      nodes = projected
    end
    cache.lines[line] = nodes or false
    cache.count = (cache.count or 0) + 1
  end
  local nodes = cache.lines[line]
  return nodes ~= false and nodes or nil, instance.generation
end

footnotes.nodes_for_line = function(view, line) return (semantic_line(view, line)) end

local function line_in_semantic_comment(view, line)
  local nodes = semantic_line(view, line)
  for _, node in ipairs(nodes or {}) do
    if node.type == "comment" and line >= node.source.line1 and line <= node.source.line2 then
      return true
    end
  end
  return false
end

local REVEAL_TYPES = {
  heading = true,
  strong = true,
  emphasis = true,
  strikethrough = true,
  highlight = true,
  code = true,
  escape = true,
  comment = true,
  link = true,
  image = true,
  wiki_link = true,
  embed = true,
  tag = true,
  hard_break = true,
  math = true,
  footnote_reference = true,
  footnote_inline = true,
}

local function list_marker_has_gap(line_text, marker)
  if not marker then return false end
  local raw = line_text:sub(marker.col1, marker.col2 - 1)
  return raw:match("[ \t]$") ~= nil
    or line_text:sub(marker.col2, marker.col2):match("[ \t]") ~= nil
end

local function list_marker_for_line(view, line)
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "list" or node.type == "list_item" then
      local marker = node.attributes and node.attributes.list
      if marker and marker.line1 == line then
        local text = source_line_text(view, line)
        if not list_marker_has_gap(text, marker) then return nil end
        local raw = text:sub(marker.col1, marker.col2 - 1)
        local _, token_end = raw:find("%S+")
        return marker, node, marker.col1 + (token_end or #raw)
      end
    end
  end
end

local function source_task_marker(line_text, marker)
  if not marker then return nil end
  local col = marker.col2
  while col <= #line_text and line_text:sub(col, col):match("[ \t]") do
    col = col + 1
  end
  if line_text:sub(col, col) ~= "[" then return nil end
  local state = line_text:sub(col + 1, col + 1)
  if (state ~= " " and state ~= "x" and state ~= "X")
    or line_text:sub(col + 2, col + 2) ~= "]"
  then
    return nil
  end
  local after = col + 3
  if after <= #line_text then
    local next_char = line_text:sub(after, after)
    if not next_char:match("[ \t\r\n]") then return nil end
  end
  return {
    line1 = marker.line1, line2 = marker.line1,
    col1 = col, col2 = after,
  }, state ~= " "
end

local function task_marker_for_line(view, line)
  for _, node in ipairs(semantic_line(view, line) or {}) do
    local attributes = node.attributes or {}
    local marker = attributes.task_checked or attributes.task_unchecked
    local source_checked
    if not marker then
      marker, source_checked = source_task_marker(
        view.buffer.lines[line] or "", attributes.list
      )
    end
    if marker and marker.line1 == line then
      return marker, node, source_checked
    end
  end
end

local function source_line_length(text)
  local length = #(text or "")
  if length > 0 and text:byte(length) == 10 then
    return length - 1
  end
  return length
end

local function has_task_source_affinity(view, line, col)
  local affinity = view.__markdown_task_source_affinity
  if not affinity then return false end
  if affinity.text_revision ~= (view.buffer.text_revision or 0)
    or affinity.selection_key ~= linewrapping.selection_state_key(view.buffer)
  then
    view.__markdown_task_source_affinity = nil
    return false
  end
  return affinity.positions[linewrapping.position_key(line, col)] == true
end

local function selection_snapshot_key(state)
  return table.concat(state and state.selections or {}, "\31")
    .. "\30" .. tostring(state and state.last_selection or 1)
    .. "\30" .. tostring(state and state.table_cell_selection or false)
end

local function node_line_range(node, line, line_length)
  if line < node.source.line1 or line > node.source.line2 then return nil end
  return line == node.source.line1 and node.source.col1 or 1,
    line == node.source.line2 and node.source.col2 or line_length + 1
end

local function position_before(line1, col1, line2, col2)
  return line1 < line2 or (line1 == line2 and col1 < col2)
end

local function ordered_selection(line1, col1, line2, col2)
  if position_before(line2, col2, line1, col1) then
    return line2, col2, line1, col1
  end
  return line1, col1, line2, col2
end

local function source_intersects_selection(source, line1, col1, line2, col2)
  line1, col1, line2, col2 = ordered_selection(line1, col1, line2, col2)
  return position_before(source.line1, source.col1, line2, col2)
    and position_before(line1, col1, source.line2, source.col2)
end

local function selection_touches_line(line, line_length, line1, col1, line2, col2)
  line1, col1, line2, col2 = ordered_selection(line1, col1, line2, col2)
  if line < line1 or line > line2 then return false end
  local from = line == line1 and col1 or 1
  local to = line == line2 and col2 or line_length + 1
  return from < to
end

live._empty_reveal_units = {}
live._empty_fragments = {}

local function reveal_units_for_line(view, line, state)
  state = state or current_selection_state(view)
  local selections = state and state.selections or view.buffer.selections or {}
  local sel_count = #selections
  if sel_count == 0 then return live._empty_reveal_units end
  -- Fast path for the common single collapsed caret: cache its reveal span
  -- once per (selection, semantic generation, text revision) so every line
  -- outside that span avoids scanning the caret's semantic nodes.
  if sel_count == 4 and selections[1] == selections[3] and selections[2] == selections[4]
    and config.markdown_live_reveal_mode ~= "line"
  then
    local caret_line, caret_col = selections[1], selections[2]
    local instance = render_semantic_model(view, caret_line)
    local generation = instance and instance.generation or 0
    local revision = view.buffer.text_revision or 0
    local affinity = view.__markdown_task_source_affinity
    local path_links = view.markdown_path_links == true
    local cache = view.__markdown_live_collapsed_reveal_cache
    if not cache or cache.line ~= caret_line or cache.col ~= caret_col
      or cache.generation ~= generation or cache.revision ~= revision
      or cache.affinity ~= affinity or cache.path_links ~= path_links
    then
      local cursor_length = source_line_length(view.buffer.lines[caret_line] or "")
      local best, best_size, best_contains, has_localized_reveal
      local headings_hit
      for _, node in ipairs(semantic_line(view, caret_line) or {}) do
        if REVEAL_TYPES[node.type] then
          if node.type ~= "heading" then has_localized_reveal = true end
          local node_col1, node_col2 = node_line_range(node, caret_line, cursor_length)
          local contains = node_col1 and caret_col >= node_col1 and caret_col < node_col2
          local inclusive_right_edge = node_col1 and caret_col == node_col2
          if node.type == "heading" and (contains or inclusive_right_edge) then
            headings_hit = headings_hit or {}
            headings_hit[#headings_hit + 1] = node
          elseif contains or inclusive_right_edge then
            local size = (node.source.end_byte or 0) - (node.source.start_byte or 0)
            if not best_size or size < best_size
              or size == best_size and contains and not best_contains
            then
              best, best_size, best_contains = node, size, contains
            end
          end
        end
      end
      local min_line, max_line = caret_line, caret_line
      if headings_hit then
        for _, h in ipairs(headings_hit) do
          if h.source.line1 < min_line then min_line = h.source.line1 end
          if h.source.line2 > max_line then max_line = h.source.line2 end
        end
      end
      if best then
        if best.source.line1 < min_line then min_line = best.source.line1 end
        if best.source.line2 > max_line then max_line = best.source.line2 end
      end
      cache = {
        line = caret_line, col = caret_col,
        generation = generation, revision = revision,
        affinity = affinity, path_links = path_links,
        min_line = min_line, max_line = max_line,
        headings_hit = headings_hit, best = best,
        has_localized_reveal = has_localized_reveal,
      }
      view.__markdown_live_collapsed_reveal_cache = cache
    end
    if line < cache.min_line or line > cache.max_line then
      return live._empty_reveal_units
    end
    local line_length = source_line_length(view.buffer.lines[line] or "")
    local units = {}
    if cache.headings_hit then
      for _, node in ipairs(cache.headings_hit) do
        local unit_col1, unit_col2 = node_line_range(node, line, line_length)
        if unit_col1 then
          units[#units + 1] = {
            type = node.type, id = node.id, col1 = unit_col1, col2 = unit_col2,
            line1 = node.source.line1, line2 = node.source.line2,
          }
        end
      end
    end
    local list_marker, list_node, list_marker_token_col2
    local task_marker, task_node
    if line == caret_line then
      list_marker, list_node, list_marker_token_col2 = list_marker_for_line(view, caret_line)
      task_marker, task_node = task_marker_for_line(view, caret_line)
    end
    local best = cache.best
    if line == caret_line and list_marker
      and caret_col >= list_marker.col1 and caret_col <= list_marker_token_col2
    then
      units[#units + 1] = {
        type = "list_marker", id = list_node.id,
        col1 = list_marker.col1, col2 = list_marker.col2,
        line1 = caret_line, line2 = caret_line,
      }
    elseif line == caret_line and task_marker
      and caret_col >= task_marker.col1 and caret_col <= task_marker.col2
      and not (
        caret_col == task_marker.col2
        and task_marker.col2 == line_length + 1
        and not has_task_source_affinity(view, caret_line, caret_col)
      )
    then
      units[#units + 1] = {
        type = "task_marker", id = task_node.id .. ":task",
        col1 = task_marker.col1, col2 = task_marker.col2,
        line1 = caret_line, line2 = caret_line,
      }
    elseif best and line >= best.source.line1 and line <= best.source.line2 then
      local unit_col1, unit_col2 = node_line_range(best, line, line_length)
      units[#units + 1] = {
        type = best.type, id = best.id, col1 = unit_col1, col2 = unit_col2,
        line1 = best.source.line1, line2 = best.source.line2,
      }
    elseif not best and line == caret_line and view.markdown_path_links and live._path_spans(view, line)[1] then
      for _, span in ipairs(live._path_spans(view, line)) do
        if caret_col > span.col1 and caret_col < span.col2 then
          units[#units + 1] = {
            type = "path", id = span.semantic_id, col1 = span.col1, col2 = span.col2, line1 = line, line2 = line,
          }
        end
      end
    elseif not best and not list_marker and not cache.has_localized_reveal and line == caret_line then
      units[#units + 1] = { type = "line", col1 = 1, col2 = line_length + 1, whole_line = true }
    end
    return units
  end
  local line_length = source_line_length(view.buffer.lines[line] or "")
  local units = {}
  for i = 1, sel_count, 4 do
    local line1, col1 = selections[i], selections[i + 1]
    local line2, col2 = selections[i + 2], selections[i + 3]
    if line1 and line2 then
      local collapsed = line1 == line2 and col1 == col2
      if not collapsed then
        local touches_line = selection_touches_line(
          line, line_length, line1, col1, line2, col2
        )
        local has_localized_reveal, added = false, {}
        for _, node in ipairs(semantic_line(view, line) or {}) do
          if REVEAL_TYPES[node.type] then
            -- Block reveal and inline reveal compose. A heading does not
            -- suppress the inline unit or reveal its unselected siblings.
            if node.type ~= "heading" then has_localized_reveal = true end
            local intersects = source_intersects_selection(
              node.source, line1, col1, line2, col2
            )
            if intersects and not added[node.id] then
              local unit_col1, unit_col2 = node_line_range(node, line, line_length)
              units[#units + 1] = {
                type = node.type, id = node.id, col1 = unit_col1, col2 = unit_col2,
                line1 = node.source.line1, line2 = node.source.line2,
              }
              added[node.id] = true
            end
          end
        end
        local list_marker, list_node, list_marker_token_col2 = list_marker_for_line(view, line)
        -- Selecting across items keeps their marker lanes unchanged. A local
        -- selection can still reveal a prefix for source editing.
        if list_marker and line1 == line2 then
          local marker_source = {
            line1 = line, col1 = list_marker.col1,
            line2 = line, col2 = list_marker_token_col2,
          }
          if source_intersects_selection(marker_source, line1, col1, line2, col2) then
            units[#units + 1] = {
              type = "list_marker", id = list_node.id,
              col1 = list_marker.col1, col2 = list_marker.col2,
              line1 = line, line2 = line,
            }
          end
        end
        local task_marker, task_node = task_marker_for_line(view, line)
        if task_marker and line1 == line2 and source_intersects_selection(
          task_marker, line1, col1, line2, col2
        ) then
          units[#units + 1] = {
            type = "task_marker", id = task_node.id .. ":task",
            col1 = task_marker.col1, col2 = task_marker.col2,
            line1 = line, line2 = line,
          }
        end
        if touches_line and not has_localized_reveal and not list_marker then
          units[#units + 1] = { type = "line", col1 = 1, col2 = line_length + 1, whole_line = true }
        end
      elseif config.markdown_live_reveal_mode == "line" then
        if line == line1 then
          units[#units + 1] = { type = "line", col1 = 1, col2 = line_length + 1, whole_line = true }
        end
      else
        local cursor_length = source_line_length(view.buffer.lines[line1] or "")
        local best, best_size, best_contains, has_localized_reveal
        for _, node in ipairs(semantic_line(view, line1) or {}) do
          if REVEAL_TYPES[node.type] then
            if node.type ~= "heading" then has_localized_reveal = true end
            local node_col1, node_col2 = node_line_range(node, line1, cursor_length)
            local contains = node_col1 and col1 >= node_col1 and col1 < node_col2
            local inclusive_right_edge = node_col1 and col1 == node_col2
            if node.type == "heading" and (contains or inclusive_right_edge) then
              local unit_col1, unit_col2 = node_line_range(node, line, line_length)
              if unit_col1 then
                units[#units + 1] = {
                  type = node.type, id = node.id, col1 = unit_col1, col2 = unit_col2,
                  line1 = node.source.line1, line2 = node.source.line2,
                }
              end
            elseif contains or inclusive_right_edge then
              local size = (node.source.end_byte or 0) - (node.source.start_byte or 0)
              if not best_size or size < best_size
                or size == best_size and contains and not best_contains
              then
                best, best_size, best_contains = node, size, contains
              end
            end
          end
        end
        local list_marker, list_node, list_marker_token_col2 = list_marker_for_line(view, line1)
        local task_marker, task_node = task_marker_for_line(view, line1)
        if line == line1 and list_marker
          and col1 >= list_marker.col1 and col1 <= list_marker_token_col2
        then
          units[#units + 1] = {
            type = "list_marker", id = list_node.id,
            col1 = list_marker.col1, col2 = list_marker.col2,
            line1 = line1, line2 = line1,
          }
        elseif line == line1 and task_marker
          and col1 >= task_marker.col1 and col1 <= task_marker.col2
          and not (
            col1 == task_marker.col2
            and task_marker.col2 == line_length + 1
            and not has_task_source_affinity(view, line1, col1)
          )
        then
          units[#units + 1] = {
            type = "task_marker", id = task_node.id .. ":task",
            col1 = task_marker.col1, col2 = task_marker.col2,
            line1 = line1, line2 = line1,
          }
        elseif best and line >= best.source.line1 and line <= best.source.line2 then
          local unit_col1, unit_col2 = node_line_range(best, line, line_length)
          units[#units + 1] = {
            type = best.type, id = best.id, col1 = unit_col1, col2 = unit_col2,
            line1 = best.source.line1, line2 = best.source.line2,
          }
        elseif not best and line == line1 and view.markdown_path_links and live._path_spans(view, line)[1] then
          -- A path shows its text only around the caret, so its link stays while the user types beside it.
          for _, span in ipairs(live._path_spans(view, line)) do
            if col1 > span.col1 and col1 < span.col2 then
              units[#units + 1] = {
                type = "path", id = span.semantic_id, col1 = span.col1, col2 = span.col2, line1 = line, line2 = line,
              }
            end
          end
        elseif not best and not list_marker and not has_localized_reveal and line == line1 then
          units[#units + 1] = { type = "line", col1 = 1, col2 = line_length + 1, whole_line = true }
        end
      end
    end
  end
  return units
end

local function reveal_unit_matches(units, semantic_id, col1, col2)
  for _, unit in ipairs(units or {}) do
    if unit.whole_line or unit.id == semantic_id
      or unit.col1 == col1 and unit.col2 == col2
    then
      return true
    end
  end
  return false
end

local function semantic_heading_for_line(view, line_text, line)
  local nodes, generation = semantic_line(view, line)
  for _, node in ipairs(nodes or {}) do
    if node.type == "heading" and node.source.line1 == line then
      local suppressed = false
      for _, comment in ipairs(nodes or {}) do
        if comment.type == "comment" and line >= comment.source.line1 and line <= comment.source.line2 then
          local col1 = line == comment.source.line1 and comment.source.col1 or 1
          local col2 = line == comment.source.line2 and comment.source.col2 or #line_text + 1
          if col1 <= node.source.col1 and col2 > node.source.col1 then suppressed = true break end
        end
      end
      if suppressed then return nil end
      local heading = heading_for_line(line_text, line)
      if not heading and node.source.line2 > node.source.line1 then
        local underline = source_line_text(view, line + 1)
        local indent, marks = underline:match("^( *)(=+)[ \t]*$")
        local level = 1
        if not marks then
          indent, marks = underline:match("^( *)(%-+)[ \t]*$")
          level = 2
        end
        if marks and #indent <= 3 then
          local content_col1 = line_text:find("%S") or 1
          local content_col2 = #line_text + 1
          while content_col2 > content_col1
            and line_text:sub(content_col2 - 1, content_col2 - 1):match("%s")
          do
            content_col2 = content_col2 - 1
          end
          heading = {
            level = level, line = line, marker_col1 = content_col1,
            content_col1 = content_col1, content_col2 = content_col2,
            text = line_text:sub(content_col1, content_col2 - 1), setext = true,
          }
        end
      end
      if heading then
        heading.semantic_id = node.id
        heading.semantic_generation = generation
        heading.source_col1 = node.source.col1
        heading.source_col2 = #line_text + 1
        return heading
      end
    end
  end
end

local function semantic_setext_marker_for_line(view, line_text, line)
  local indent, marks = line_text:match("^( *)(=+)[ \t]*$")
  if not marks then indent, marks = line_text:match("^( *)(%-+)[ \t]*$") end
  if not marks or #indent > 3 then return nil end
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "heading" and node.source.line1 < line and node.source.line2 >= line then
      return node
    end
  end
end

-- An inline footnote right after a `==highlight==` is a note on the
-- highlighted text. Returns the ids of those highlights and the start
-- columns of their footnotes. Their card edits them, so their syntax never
-- shows.
local function noted_highlights(nodes, line)
  local ends, highlights, notes = {}, {}, {}
  for _, node in ipairs(nodes) do
    if node.type == "highlight" and node.source.line1 == line and node.source.line2 == line then
      ends[node.source.col2] = node.id
    end
  end
  for _, node in ipairs(nodes) do
    local id = node.type == "footnote_inline" and node.source.line1 == line
      and ends[node.source.col1]
    if id then
      highlights[id] = true
      notes[node.source.col1] = true
    end
  end
  return highlights, notes
end

local FORMATTING_TYPES = {
  strong = true,
  emphasis = true,
  strikethrough = true,
  highlight = true,
  code = true,
}

local function semantic_formatting_spans(view, line_text, line)
  local nodes, generation = semantic_line(view, line)
  if not nodes then return nil end
  local spans = {}
  local noted = noted_highlights(nodes, line)
  for _, node in ipairs(nodes) do
    if FORMATTING_TYPES[node.type] and node.source.line1 == line and node.source.line2 == line then
      local markers = {}
      for _, marker in ipairs(node.marker_ranges or {}) do markers[#markers + 1] = marker end
      table.sort(markers, function(a, b) return a.col1 < b.col1 end)
      local content_col1, content_col2 = node.source.col1, node.source.col2
      local advanced = true
      while advanced do
        advanced = false
        for _, marker in ipairs(markers) do
          if marker.col1 == content_col1 and marker.col2 > content_col1 then
            content_col1, advanced = marker.col2, true
          end
        end
      end
      advanced = true
      while advanced do
        advanced = false
        for _, marker in ipairs(markers) do
          if marker.col2 == content_col2 and marker.col1 < content_col2 then
            content_col2, advanced = marker.col1, true
          end
        end
      end
      spans[#spans + 1] = {
        type = node.type,
        line = line,
        col1 = node.source.col1,
        col2 = node.source.col2,
        markers = markers,
        text = line_text:sub(content_col1, content_col2 - 1),
        content_ranges = { { line = line, col1 = content_col1, col2 = content_col2 } },
        semantic_id = node.id,
        semantic_generation = generation,
        footnote_anchor = noted[node.id] or nil,
      }
    end
  end
  return spans
end

local function normal_text_color()
  return style.text or style.syntax.normal
end

local function formatting_spans_share_delimiter_run(a, b)
  if a.type ~= b.type or a.line ~= b.line then return false end
  local outer, inner = a, b
  if inner.col1 < outer.col1 or inner.col2 > outer.col2 then
    outer, inner = inner, outer
  end
  if outer.col1 >= inner.col1 or outer.col2 <= inner.col2 then return false end
  local adjacent_open, adjacent_close = false, false
  for _, marker in ipairs(outer.markers or {}) do
    if marker.col1 == outer.col1 and marker.col2 == inner.col1 then
      adjacent_open = true
    elseif marker.col1 == inner.col2 and marker.col2 == outer.col2 then
      adjacent_close = true
    end
  end
  return adjacent_open and adjacent_close
end

local function semantic_formatting_fragments(view, line_text, line, reveal_units, opts)
  opts = opts or {}
  local spans = semantic_formatting_spans(view, line_text, line) or {}
  local nodes = semantic_line(view, line) or {}
  local specials = {}
  for _, node in ipairs(nodes) do
    if node.type == "escape" and node.source.line1 == line and node.source.line2 == line then
      specials[#specials + 1] = {
        type = "escape", id = node.id,
        col1 = node.source.col1, col2 = node.source.col2,
      }
    elseif node.type == "comment" and line >= node.source.line1 and line <= node.source.line2 then
      local markers = {}
      for _, marker in ipairs(node.marker_ranges or {}) do
        if marker.line1 == line then markers[#markers + 1] = marker end
      end
      local comment_col1 = line == node.source.line1 and node.source.col1 or 1
      local comment_col2 = line == node.source.line2 and node.source.col2 or #line_text + 1
      if line == node.source.line1 and line_text:sub(comment_col1, comment_col1 + 1) == "%%" then
        markers[#markers + 1] = { col1 = comment_col1, col2 = comment_col1 + 2 }
      end
      if line == node.source.line2 and line_text:sub(comment_col2 - 2, comment_col2 - 1) == "%%" then
        markers[#markers + 1] = { col1 = comment_col2 - 2, col2 = comment_col2 }
      end
      specials[#specials + 1] = {
        type = "comment", id = node.id, markers = markers,
        col1 = comment_col1, col2 = comment_col2,
      }
    end
  end
  if #spans == 0 and #specials == 0 then return {} end
  local revealed_spans = {}
  for _, span in ipairs(spans) do
    if not span.footnote_anchor
      and reveal_unit_matches(reveal_units, span.semantic_id, span.col1, span.col2)
    then
      revealed_spans[span] = true
    end
  end
  local expanded = true
  while expanded do
    expanded = false
    for _, revealed in ipairs(spans) do
      if revealed_spans[revealed] then
        for _, candidate in ipairs(spans) do
          if not revealed_spans[candidate]
            and formatting_spans_share_delimiter_run(revealed, candidate)
          then
            revealed_spans[candidate] = true
            expanded = true
          end
        end
      end
    end
  end
  local range_col1 = opts.col1 or 1
  local range_col2 = opts.col2 or #line_text + 1
  local boundaries = { [range_col1] = true, [range_col2] = true }
  for _, special in ipairs(specials) do
    boundaries[math.max(range_col1, special.col1)] = true
    boundaries[math.min(range_col2, special.col2)] = true
    for _, marker in ipairs(special.markers or {}) do
      boundaries[math.max(range_col1, marker.col1)] = true
      boundaries[math.min(range_col2, marker.col2)] = true
    end
    if special.type == "escape" then
      boundaries[math.max(range_col1, math.min(special.col2, special.col1 + 1))] = true
    end
  end
  for _, span in ipairs(spans) do
    local content = span.content_ranges[1]
    boundaries[math.max(range_col1, span.col1)] = true
    boundaries[math.min(range_col2, span.col2)] = true
    boundaries[math.max(range_col1, content.col1)] = true
    boundaries[math.min(range_col2, content.col2)] = true
    for _, marker in ipairs(span.markers or {}) do
      boundaries[math.max(range_col1, marker.col1)] = true
      boundaries[math.min(range_col2, marker.col2)] = true
    end
  end
  local cols = {}
  for col in pairs(boundaries) do
    if col >= range_col1 and col <= range_col2 then cols[#cols + 1] = col end
  end
  table.sort(cols)
  local fragments = {}
  for i = 1, #cols - 1 do
    local col1, col2 = cols[i], cols[i + 1]
    if col1 < col2 then
      local marker, marker_span, marker_revealed, active_spans = false, nil, false, {}
      local comment, comment_marker, escape_marker, escape_content
      for _, special in ipairs(specials) do
        if special.col1 <= col1 and special.col2 >= col2 then
          if special.type == "comment" then
            comment = special
            for _, range in ipairs(special.markers or {}) do
              if range.col1 <= col1 and range.col2 >= col2 then comment_marker = true break end
            end
          end
          if special.type == "escape" then
            if col2 <= special.col1 + 1 then escape_marker = special else escape_content = special end
          end
        end
      end
      for _, span in ipairs(spans) do
        for _, range in ipairs(span.markers or {}) do
          if range.col1 <= col1 and range.col2 >= col2 then
            marker = true
            marker_span = marker_span or span
            marker_revealed = marker_revealed or revealed_spans[span]
            break
          end
        end
        local content = span.content_ranges[1]
        if content.col1 <= col1 and content.col2 >= col2 then active_spans[#active_spans + 1] = span end
      end
      local function composed_fragment(extra_id)
        local bold, italic, strike, highlight, code = false, false, false, false, false
        local anchor = false
        local ids = {}
        for _, span in ipairs(active_spans) do
          bold = bold or span.type == "strong"
          italic = italic or span.type == "emphasis"
          strike = strike or span.type == "strikethrough"
          highlight = highlight or span.type == "highlight"
          anchor = anchor or span.footnote_anchor
          code = code or span.type == "code"
          ids[#ids + 1] = span.semantic_id
        end
        if extra_id then ids[#ids + 1] = extra_id end
        local font_type = bold and italic and "strong_emphasis"
          or bold and "strong" or italic and "emphasis" or "normal"
        return {
          source_col1 = col1, source_col2 = col2,
          text = line_text:sub(col1, col2 - 1),
          font = code and live_fonts.inline_style(
            view, "code", opts.base_font, opts.base_bold, opts.base_italic_font
          )
            or font_type ~= "normal"
              and live_fonts.inline_style(
                view, font_type, opts.base_font, opts.base_bold,
                opts.base_italic_font
              )
            or opts.base_font,
          color = opts.color or normal_text_color(),
          strikethrough = strike or nil,
          background = code and style.markdown_live_inline_code_bg
            or anchor and style.markdown_footnote_anchor_bg
            or highlight and style.markdown_live_highlight_bg or nil,
          background_under_selection = code or nil,
          semantic_id = table.concat(ids, "+"),
        }
      end
      local comment_revealed = comment
        and reveal_unit_matches(reveal_units, comment.id, comment.col1, comment.col2)
      local escape_revealed = (escape_marker or escape_content)
        and reveal_unit_matches(
          reveal_units, (escape_marker or escape_content).id,
          (escape_marker or escape_content).col1, (escape_marker or escape_content).col2
        )
      if comment then
        if comment_revealed then
          local fragment = composed_fragment(comment.id)
          if comment_marker then fragment.color = style.markdown_live_hidden_syntax end
          fragments[#fragments + 1] = fragment
        else
          fragments[#fragments + 1] = {
            source_col1 = col1, source_col2 = col2,
            hidden = true, semantic_id = comment.id,
            markdown_comment = true,
          }
        end
      elseif marker and not marker_revealed and marker_span.type == "code" then
        -- A hidden code delimiter leaves a small gap. The code background
        -- spreads over it, so the code stands apart from the prose beside it.
        fragments[#fragments + 1] = {
          source_col1 = col1, source_col2 = col2,
          text = "", width = math.max(1, math.floor(3 * SCALE)),
          text_source_col1 = col1, text_source_col2 = col1,
          font = opts.base_font,
          color = style.markdown_live_hidden_syntax,
          markdown_reveal_col1 = marker_span.col1,
          markdown_reveal_col2 = marker_span.col2,
          markdown_code_padding = math.max(1, math.floor(3 * SCALE)),
        }
      elseif marker or escape_marker then
        local revealed = marker_revealed or escape_revealed
        fragments[#fragments + 1] = {
          source_col1 = col1, source_col2 = col2,
          text = revealed and line_text:sub(col1, col2 - 1) or nil,
          hidden = not revealed,
          font = opts.base_font,
          color = style.markdown_live_hidden_syntax,
          escape = escape_marker ~= nil or nil,
          semantic_id = escape_marker and escape_marker.id or nil,
          markdown_reveal_col1 = marker_span and marker_span.col1 or nil,
          markdown_reveal_col2 = marker_span and marker_span.col2 or nil,
        }
      elseif #active_spans > 0 or escape_content then
        local fragment = composed_fragment(escape_content and escape_content.id)
        fragment.escape = escape_content ~= nil or nil
        fragments[#fragments + 1] = fragment
      end
    end
  end
  local merged = {}
  for _, fragment in ipairs(fragments) do
    local previous = merged[#merged]
    if previous and previous.source_col2 == fragment.source_col1
      and previous.hidden == fragment.hidden and previous.font == fragment.font
      and previous.color == fragment.color and previous.background == fragment.background
      and previous.background_under_selection == fragment.background_under_selection
      and previous.strikethrough == fragment.strikethrough
      and previous.overdraw == fragment.overdraw and previous.semantic_id == fragment.semantic_id
    then
      previous.source_col2 = fragment.source_col2
      previous.text = (previous.text or "") .. (fragment.text or "")
    else
      merged[#merged + 1] = fragment
    end
  end
  for index, fragment in ipairs(merged) do
    if fragment.markdown_code_padding then
      local before, after = merged[index - 1], merged[index + 1]
      if before and before.background == style.markdown_live_inline_code_bg then
        before.background_padding_right = fragment.markdown_code_padding
      end
      if after and after.background == style.markdown_live_inline_code_bg then
        after.background_padding_left = fragment.markdown_code_padding
      end
    end
  end
  return merged
end

local function target_extension(path)
  local ext = ((path or ""):match("^[^#?]+") or (path or "")):match("%.([^%.?#/\\]+)$")
  return ext and ext:lower() or nil
end

local function is_image_target(path)
  -- Check a data URI first; finding an extension copies the whole URI.
  return images.is_data_image(path)
    or IMAGE_EXTENSIONS[target_extension(path) or ""] == true
end

local function attachment_kind(path)
  local ext = target_extension(path)
  if ext == "pdf" then return "pdf", "▣" end
  if AUDIO_EXTENSIONS[ext or ""] then return "audio", "♪" end
  if VIDEO_EXTENSIONS[ext or ""] then return "video", "▶" end
end

local function image_vertical_padding()
  return math.max(1, math.floor(6 * SCALE))
end

---Describe the view widths that width-dependent lines are laid out for.
local function layout_width_key(view)
  local scrollbar_width = view.v_scrollbar.expanded_size or style.expanded_scrollbar_size
  -- The layout generation stays stable while a reading lane substitutes its
  -- draw geometry. The raw view width alternates between update and draw.
  -- Tables also change width when footnote cards appear beside them.
  return string.format("%s:%s:%s:%s:%s", view:get_presentation_viewport_width(),
    view:get_gutter_width(), scrollbar_width, tostring(view:get_presentation_layout_generation()),
    select(2, footnotes.table_span(view)))
end

local function image_available_width(view)
  -- Block images use the presentation viewport rather than the prose wrap
  -- column. A narrow prose guide must not shrink an image block or make its
  -- editable source occupy phantom rows above the image.
  view.__markdown_layout_width_read = true
  local scrollbar_width = view.v_scrollbar.expanded_size or style.expanded_scrollbar_size
  local width = view:get_presentation_viewport_width()
    - view:get_gutter_width() - scrollbar_width
  return math.max(1, math.floor(width))
end

local perf_frame_add = perf.frame_add
local perf_detail = perf.add_detail
local active_perf = perf.active

local function elapsed_ms(started)
  return started and (system.get_time() - started) * 1000 or 0
end

local function add_fragment(fragments, occupied, fragment)
  local col1 = fragment.source_col1 or 1
  local col2 = fragment.source_col2 or col1
  for _, range in ipairs(occupied) do
    if col1 < range[2] and range[1] < col2 then return false end
  end
  fragments[#fragments + 1] = fragment
  occupied[#occupied + 1] = { col1, col2 }
  return true
end

-- Formatting can span a link or another element placed before it. Its
-- source text keeps the formatting in the gaps beside that element.
local function add_fragment_around(fragments, occupied, fragment, line_text)
  if add_fragment(fragments, occupied, fragment) then return end
  local col1, col2 = fragment.source_col1, fragment.source_col2
  if not (col1 and col2) then return end
  if not fragment.hidden and fragment.text ~= line_text:sub(col1, col2 - 1) then return end
  local overlaps = {}
  for _, range in ipairs(occupied) do
    if col1 < range[2] and range[1] < col2 then overlaps[#overlaps + 1] = range end
  end
  table.sort(overlaps, function(a, b) return a[1] < b[1] end)
  local gaps, start = {}, col1
  for _, range in ipairs(overlaps) do
    if range[1] > start then gaps[#gaps + 1] = { start, range[1] } end
    start = math.max(start, range[2])
  end
  if start < col2 then gaps[#gaps + 1] = { start, col2 } end
  for _, gap in ipairs(gaps) do
    local piece = {}
    for key, value in pairs(fragment) do piece[key] = value end
    piece.source_col1, piece.source_col2 = gap[1], gap[2]
    if not piece.hidden then piece.text = line_text:sub(gap[1], gap[2] - 1) end
    add_fragment(fragments, occupied, piece)
  end
end

local resolve_live_link

local function remote_image_allowed(view, url, project)
  if not images.is_remote(url) then return false end
  if config.markdown_live_download_remote_images == true then return true end
  local owner = view.__markdown_live_owner
  if owner and owner.one_shot_remote_images and owner.one_shot_remote_images[url] then return true end
  local root = project and project.path
  local key = root and common.path_compare_key(common.normalize_path(root))
  return key and config.markdown_live_trusted_remote_image_projects
    and config.markdown_live_trusted_remote_image_projects[key] == true or false
end

---Forget the table layouts that hold `line`, because an image in one of its
---cells changed. Return the lines that the change can resize.
local function drop_table_layouts_at(view, line)
  local line1, line2 = line, line
  local cache = view.__markdown_live_table_layout_cache
  for _, buckets in ipairs({ cache and cache.buckets or {}, cache and cache.previous_buckets or {} }) do
    for _, bucket in pairs(buckets) do
      for id, layout in pairs(bucket.layouts) do
        if layout and line >= layout.line1 and line <= layout.line2 then
          line1, line2 = math.min(line1, layout.line1), math.max(line2, layout.line2)
          bucket.layouts[id], bucket.sources[id] = nil, nil
        end
      end
    end
  end
  return line1, line2
end

local function image_fragment(view, span, opts)
  perf_frame_add("markdown_live_image_fragment_calls", 1)
  opts = opts or {}
  if config.markdown_live_render_images ~= true then return nil end
  local link = span.link
  if not (link and (link.kind == "image" or link.kind == "embed") and is_image_target(link.path)) then return nil end
  view.__markdown_live_image_cache = view.__markdown_live_image_cache or {}
  view.__markdown_live_image_references = view.__markdown_live_image_references or {}
  local project = core.current_project(view.buffer.abs_filename)
  local owner = view.__markdown_live_owner
  local resolution = resolve_live_link(view, link)
  local image_source = resolution.status == "resolved" and resolution.kind == "attachment"
    and resolution.path or link.path
  local asset_opts = {
    alt = link.alias or link.alt,
    source_path = view.buffer.abs_filename,
    project_root = project and project.path,
    download_remote = remote_image_allowed(view, image_source, project),
    retry_generation = owner and owner.link_index and owner.link_index.generation or 0,
  }
  -- get_asset already resolves the source path while deriving its cache key.
  -- Reuse that key instead of repeating the filesystem/vault search here.
  local entry = images.get_asset(image_source, asset_opts)
  local key = entry.key or images.asset_key(image_source, asset_opts)
  local reference_id = link.semantic_id or table.concat({ span.line, span.col1, span.col2 }, ":")
  local old_key = view.__markdown_live_image_references[reference_id]
  if old_key and old_key ~= key then
    local old_record = view.__markdown_live_image_cache[old_key]
    if old_record then
      old_record.consumers[reference_id] = nil
      if not next(old_record.consumers) then
        images.unsubscribe(old_record.entry, view)
        view.__markdown_live_image_cache[old_key] = nil
      end
    end
  end
  view.__markdown_live_image_references[reference_id] = key

  local record = view.__markdown_live_image_cache[key]
  if not record or record.entry ~= entry then
    if record then images.unsubscribe(record.entry, view) end
    record = { entry = entry, consumers = {} }
    view.__markdown_live_image_cache[key] = record
    images.subscribe(entry, view, function()
      local lines = {}
      for _, line in pairs(record.consumers) do lines[line] = true end
      for line in pairs(lines) do
        local line1, line2 = drop_table_layouts_at(view, line)
        view:invalidate_line_render(PROVIDER_ID, line1, line2)
        view:invalidate_visual_metrics(PROVIDER_ID, line1, line2)
      end
      core.redraw = true
    end)
  end
  record.consumers[reference_id] = span.line

  if entry.status == "ready" and entry.image then
    local natural_w, natural_h = entry.image:get_size()
    local max_width = math.max(1, math.floor(opts.available_width or image_available_width(view)))
    local drag_width = image_controls.drag_width(view, reference_id)
    local resize = drag_width and { width = drag_width } or link.resize
    -- As in Obsidian, a width alone can make an image larger than its own size.
    local upscale = resize ~= nil and resize.width ~= nil and resize.height == nil
    local width, height = images.scale_size(
      natural_w, natural_h, (opts.block or resize) and max_width or 320 * SCALE, resize, upscale
    )
    local padding = image_vertical_padding()
    local embedded = images.is_data_image(image_source)
    local label = link.alias or link.alt
    if not label or label == "" then label = embedded and "Embedded image" or image_source end
    local widget = {
      type = "image",
      width = width,
      height = height + padding * 2,
      image_height = height,
      padding = padding,
      hover_outline_padding = 0,
      hover_outline_outside = true,
      hover_outline_color = style.dim,
      suppress_hover_background = true,
      cursor = "hand",
      draw = function(view, fragment, x, y, row_height)
        local image_x = x + (fragment.draw_x_offset or 0)
        local image_y
        if fragment.draw_y_offset then
          image_y = y + fragment.draw_y_offset
        else
          image_y = y + math.max(0, (row_height - height) / 2)
        end
        local frame = entry.animation_type and image_animation.frame(entry, {
          version = entry.image,
          open = images.open_animation,
          width = natural_w,
          height = natural_h,
        })
        if frame or drag_width then
          -- Frames change in place, and a drag changes the size each
          -- frame, so scale while drawing.
          renderer.draw_canvas_scaled(frame or entry.image, image_x, image_y, width, height)
        else
          local image = entry.image
          if width ~= natural_w or height ~= natural_h then
            if not entry.scaled_image or entry.scaled_width ~= width or entry.scaled_height ~= height then
              entry.scaled_image = image:scaled(width, height, "linear")
              entry.scaled_width, entry.scaled_height = width, height
            end
            image = entry.scaled_image
          end
          renderer.draw_canvas(image, image_x, image_y)
        end
        -- Use the live selection, not the frozen reveal state of a mouse drag.
        -- Images cover the ordinary selection background, so tint them last.
        -- Only a selection of the whole link selects the image.
        local spec = fragment.widget.image_controls
        if view:get_selection_background_color() then
          for _, line1, col1, line2, col2 in view.buffer:get_selections(true) do
            if line1 > spec.line then break end
            if (line1 < spec.line or col1 <= spec.col1)
              and (line2 > spec.line or line2 == spec.line and col2 >= spec.col2)
              and not view.buffer:is_search_selection(line1, col1, line2, col2)
            then
              renderer.draw_rect(image_x, image_y, width, height, style.markdown_live_image_selection)
              break
            end
          end
        end
        image_controls.draw(fragment.widget, view, image_x, image_y, width, height)
      end,
    }
    image_controls.attach(widget, {
      line = span.line,
      col1 = span.col1,
      col2 = span.col2,
      reference_id = reference_id,
      max_width = max_width,
      table_cell = opts.table_cell,
      image = entry.image,
      open = function(owner, hit)
        owner.buffer:set_selection(hit.line, 1)
        return require("core.image_overlay").open_image(entry.image, {
          label = label,
          path = not embedded and hit.fragment.image_path or nil,
          open_animation = entry.animation_type and function() return images.open_animation(entry) end,
        })
      end,
      invalidate = function(owner)
        local line1, line2 = span.line, span.line
        if opts.table_cell then line1, line2 = drop_table_layouts_at(owner, span.line) end
        owner:invalidate_line_render(PROVIDER_ID, line1, line2)
        owner:invalidate_visual_metrics(PROVIDER_ID, line1, line2)
        core.redraw = true
      end,
    })
    return {
      source_col1 = span.col1,
      source_col2 = span.col2,
      width = opts.width or width,
      image_path = entry.path,
      image_data = embedded or nil,
      widget = widget,
    }
  end

  local label = link.alias or link.alt
  if not label or label == "" then
    label = images.is_data_image(link.path) and "embedded image"
      or link.path or link.raw_target or ""
  end
  local status_text, color = "image unavailable", style.markdown_live_image_error
  -- Obsidian-style embeds depend on the vault index to find attachments by
  -- name. The local-path fallback may miss while that index is still being
  -- built, but that is not a failed image load: its ready notification will
  -- invalidate this row and retry resolution.
  local display_status = entry.status
  if display_status == "error" and resolution.status == "pending" then
    display_status = "loading"
  end
  if display_status == "loading" then
    status_text, color = "loading image", style.markdown_live_image_loading
  elseif display_status == "remote-disabled" then
    status_text, color = "remote image blocked", style.markdown_live_image_blocked
  end
  return {
    source_col1 = span.col1,
    source_col2 = span.col2,
    text = "[" .. status_text .. ": " .. label .. "]",
    color = color,
    image_status = display_status,
  }
end

local function semantic_range_text_from_buffer(view, range)
  if not range or range.line1 ~= range.line2 then return nil end
  local text = source_line_text(view, range.line1)
  return text:sub(range.col1, range.col2 - 1)
end

local function normalize_reference_label(value)
  value = (value or ""):gsub("^%[", ""):gsub("%]$", "")
  return value:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""):lower()
end

local function prepare_reference_definitions(view, instance)
  instance = instance or current_semantic_model(view)
  if not instance or instance.status ~= "ready" then return {} end
  local cache = view.__markdown_live_reference_cache
  if cache and cache.generation == instance.generation then return cache.definitions end
  local nodes, reason = instance:reference_definition_nodes_for_lines(1, #view.buffer.lines, { limit = 8192 })
  local definitions = {}
  if reason ~= "limit" then
    for _, node in ipairs(nodes or {}) do
      if node.type == "link_reference" then
        local attributes = node.attributes or {}
        local label = semantic_range_text_from_buffer(view, attributes.reference_label)
        local destination = semantic_range_text_from_buffer(view, attributes.reference_destination)
        local key = normalize_reference_label(label)
        if key ~= "" and destination and destination ~= "" and not definitions[key] then
          if destination:sub(1, 1) == "<" and destination:sub(-1) == ">" then
            destination = destination:sub(2, -2)
          end
          definitions[key] = {
            label = (label or ""):gsub("^%[", ""):gsub("%]$", ""),
            destination = destination,
            node = node,
          }
        end
      end
    end
  else
    core.log_quiet("Markdown reference definitions exceeded capture bound for %s", view.buffer:get_name())
  end
  cache = { generation = instance.generation, definitions = definitions }
  view.__markdown_live_reference_cache = cache
  return definitions
end

local function reference_definitions(view)
  local instance = current_semantic_model(view)
  if not instance then return {} end
  local cache = view.__markdown_live_reference_cache
  if cache and cache.generation == instance.generation then return cache.definitions end
  if not view.__markdown_live_reference_prepare_pending then
    local generation = instance.generation
    view.__markdown_live_reference_prepare_pending = generation
    core.add_thread(function()
      coroutine.yield(0)
      if view.__markdown_live_attached and current_semantic_model(view) == instance
        and instance.generation == generation
        and view.__markdown_live_reference_prepare_pending == generation
      then
        local definitions = prepare_reference_definitions(view, instance)
        -- The pending lookup already returns an empty set. With no old or new
        -- definitions, publication cannot change any reference presentation.
        if next(definitions) or (cache and next(cache.definitions)) then
          view:invalidate_line_render(PROVIDER_ID)
          core.redraw = true
        end
      end
      if view.__markdown_live_reference_prepare_pending == generation then
        view.__markdown_live_reference_prepare_pending = nil
      end
    end)
  end
  return {}
end

local function reference_link_from_node(view, line_text, line, node)
  local attributes = node.attributes or {}
  local label_source = semantic_range_text_from_buffer(view, attributes.reference_label)
  local text_source = semantic_range_text_from_buffer(view, attributes.link_text)
  local display = (text_source or label_source or ""):gsub("^%[", ""):gsub("%]$", "")
  local key = normalize_reference_label(label_source or text_source)
  if key:sub(1, 1) == "^" then return nil end
  local definition = reference_definitions(view)[key]
  if not definition then return nil end
  return markdown_links.from_target("reference", definition.destination, display, {
    source_line = line,
    source_col1 = node.source.col1,
    source_col2 = node.source.col2,
    semantic_id = node.id,
    reference_label = key,
  })
end

-- Parsing the links of a long line, such as an embedded image, takes
-- milliseconds, and a width change rebuilds that line's layout. The spans
-- depend only on the text and its semantic nodes, so reuse them.
local link_span_cache = { entries = {}, count = 0, pending_nodes = {} }
local build_semantic_link_spans

local function semantic_link_spans(view, line_text, line, allow_pending)
  local nodes = semantic_line(view, line) or allow_pending and link_span_cache.pending_nodes
  if #line_text < LONG_SOURCE_LINE then
    return build_semantic_link_spans(view, line_text, line, nodes)
  end
  local cached = link_span_cache.entries[line_text]
  if cached and cached.view == view and cached.line == line and cached.nodes == nodes then
    return cached.spans
  end
  local spans = build_semantic_link_spans(view, line_text, line, nodes)
  -- A reference link resolves against definitions elsewhere in the note.
  for _, node in ipairs(nodes or {}) do
    if node.type == "link_reference" then return spans end
  end
  if link_span_cache.count >= 8 then link_span_cache.entries, link_span_cache.count = {}, 0 end
  link_span_cache.entries[line_text] = { view = view, line = line, nodes = nodes, spans = spans }
  link_span_cache.count = link_span_cache.count + 1
  return spans
end

build_semantic_link_spans = function(view, line_text, line, nodes)
  local by_range = {}
  for _, node in ipairs(nodes or {}) do
    if node.type == "link" or node.type == "image" or node.type == "link_reference"
      or node.type == "wiki_link" or node.type == "embed"
    then
      local link = node.type == "link_reference"
        and reference_link_from_node(view, line_text, line, node)
        or markdown_links.from_semantic_node(line_text, line, node)
      if link then
        local key = node.source.col1 .. ":" .. node.source.col2
        local current = by_range[key]
        if not current or node.type == "embed" or current.type == "image" then
          by_range[key] = {
            type = node.type,
            line = line,
            col1 = node.source.col1,
            col2 = node.source.col2,
            link = link,
            text = link.display,
            semantic_id = node.id,
            attributes = node.attributes,
          }
        end
      end
    end
  end
  if nodes then
    for _, link in ipairs(markdown_links.find_links(line_text, line)) do
      local key = link.source_col1 .. ":" .. link.source_col2
      local source = {
        line1 = link.source_line, col1 = link.source_col1,
        line2 = link.source_line, col2 = link.source_col2,
      }
      local allowed = true
      for _, node in ipairs(nodes) do
        if node.type == "code" or node.type == "comment" or node.type == "html" then
          if source_intersects_selection(
            node.source, source.line1, source.col1, source.line2, source.col2
          ) then
            allowed = false
            break
          end
        elseif node.type == "math"
          and not position_before(source.line1, source.col1, node.source.line1, node.source.col1)
          and not position_before(node.source.line2, node.source.col2, source.line2, source.col2)
        then
          -- A link-like sequence inside an already-open math span is still
          -- math. If math starts inside the label or crosses into the
          -- destination, the link delimiters take precedence.
          allowed = false
          break
        end
      end
      if not by_range[key] and allowed then
        local link_type = link.kind == "image" and "image"
          or link.kind == "embed" and "embed"
          or link.kind == "wiki" and "wiki_link"
          or "link"
        by_range[key] = {
          type = link_type,
          line = line,
          col1 = link.source_col1,
          col2 = link.source_col2,
          link = link,
          text = link.display,
          semantic_id = table.concat({
            "fallback-link", line, link.source_col1, link.source_col2,
          }, ":"),
          attributes = {
            link_text = link.link_text_range,
            link_destination = link.link_destination_range,
          },
        }
      end
    end
  end
  local spans = {}
  for _, span in pairs(by_range) do spans[#spans + 1] = span end
  if nodes and view.markdown_path_links then live._add_path_spans(view, line_text, line, nodes, spans) end
  table.sort(spans, function(a, b) return a.col1 < b.col1 end)
  return spans
end

---A View with `markdown_path_links(path)` shows each absolute path in its prose as a link when the function accepts it.
---A click calls `markdown_open_path(path, x, y)`.
function live._add_path_spans(view, line_text, line, nodes, spans)
  local blocked = {}
  for _, span in ipairs(spans) do blocked[#blocked + 1] = { span.col1, span.col2 } end
  for _, node in ipairs(nodes) do
    if node.type == "code" or node.type == "comment" or node.type == "html" or node.type == "math" then
      local source = node.source
      blocked[#blocked + 1] = { line == source.line1 and source.col1 or 1, line == source.line2 and source.col2 or math.huge }
    end
  end
  for _, found in ipairs(require("core.path_links").find(line_text, view.markdown_path_links)) do
    local free = true
    for _, range in ipairs(blocked) do free = free and (found.col2 <= range[1] or found.col1 >= range[2]) end
    if free then
      spans[#spans + 1] = {
        type = "link", line = line, col1 = found.col1, col2 = found.col2, text = found.name,
        link = { kind = "path", path = found.path, raw_target = found.path, display = found.name },
        semantic_id = table.concat({ "path-link", line, found.col1, found.col2 }, ":"),
      }
    end
  end
end

function live._path_spans(view, line)
  local paths = {}
  for _, span in ipairs(semantic_link_spans(view, source_line_text(view, line), line)) do
    if span.link and span.link.kind == "path" then paths[#paths + 1] = span end
  end
  return paths
end

local function semantic_comment_overlaps(view, line, col1, col2)
  local nodes = semantic_line(view, line)
  for _, node in ipairs(nodes or {}) do
    if node.type == "comment" and line >= node.source.line1 and line <= node.source.line2 then
      local comment_col1 = line == node.source.line1 and node.source.col1 or 1
      local comment_col2 = line == node.source.line2 and node.source.col2 or math.huge
      if comment_col1 < col2 and comment_col2 > col1 then return true end
    end
  end
  return false
end

local function image_only_span(view, line_text, line)
  local trimmed_start = line_text:find("%S")
  if not trimmed_start then return nil end
  local trimmed_end = line_text:match("^.*%S()")
  for _, span in ipairs(semantic_link_spans(view, line_text, line)) do
    local link = span.link
    if link and (link.kind == "image" or link.kind == "embed") and is_image_target(link.path)
    and span.col1 == trimmed_start and span.col2 == trimmed_end
    and not semantic_comment_overlaps(view, line, span.col1, span.col2) then
      return span
    end
  end
end

local revealed_link_fragments

local function image_only_render_line(view, text, line, span, active)
  local body_font = live_fonts.body(view)
  local image = image_fragment(view, span, {
    block = true,
    width = active and 0 or nil,
  })
  if not image then return nil end
  image.semantic_id = span.semantic_id
  image.image_anchor = true
  if active then
    local fragments = revealed_link_fragments(view, text, line, span, {
      base_font = body_font,
    })
    if image.widget then
      image.source_col1 = #text + 1
      image.source_col2 = #text + 1
      image.widget.height = image.widget.height + live_fonts.body_line_height(view)
      -- The revealed source and the image are separate visual rows.  Keep the
      -- widget attached to the image block rather than letting the zero-width
      -- source anchor participate in ordinary selection geometry.
      image.image_block = true
      image.image_block_col1 = span.col1
      image.image_block_col2 = #text + 1
      image.image_block_active = true
      fragments[#fragments + 1] = image
    end
    return {
      source_text = text,
      caret_height = live_fonts.body_line_height(view),
      fragments = fragments,
    }
  end
  if image.widget then
    local link = live._image_attachment_link(view, line, span, { base_font = body_font })
    local hover_group = {}
    link.hover_group, image.hover_group = hover_group, hover_group
    image.source_col1, image.source_col2 = #text + 1, #text + 1
    image.width = 0
    image.image_block = true
    image.image_block_col1, image.image_block_col2 = span.col1, #text + 1
    image.image_block_active = true
    return {
      source_text = text,
      fragments = {
        link,
        image,
        { source_col1 = span.col2, source_col2 = #text + 1, hidden = true },
      },
    }
  end
  return {
    source_text = text,
    disable_wrapping = true,
    fragments = {
      { source_col1 = 1, source_col2 = span.col1, hidden = true },
      image,
      { source_col1 = span.col2, source_col2 = #text + 1, hidden = true },
    },
  }
end

resolve_live_link = function(view, link)
  if link.kind == "path" then
    return { status = "resolved", kind = "attachment", target = link.path, path = link.path }
  end
  local owner = view.__markdown_live_owner
  local index = owner and owner.link_index
  local target = link.raw_target or link.path or ""
  if not common.is_absolute_path(target) and target:match("^[%a][%w+.-]*:") then
    return { status = "external", target = target, path = target }
  elseif index and index:can_resolve() then
    return index:resolve(link, view.buffer.abs_filename)
  end
  if owner then owner.link_resolution_pending = true end
  return { status = "pending", target = target, reason = "indexing" }
end

live._link_on_mouse_pressed = function(self, owner, _, button, x, y)
  if button ~= "left" then return false end
  if self.link.kind == "path" then return owner.markdown_open_path(self.link.path, x, y) end
  local line = self._link_line
  local col1 = self._link_col1
  owner:set_selection_state({
    selections = { line, col1, line, col1 },
    last_selection = 1,
  })
  return live.open_link(owner, { link = self.link, x = x, y = y })
end

local function decorate_link_fragment(view, line, span, fragment, opts, formatted_label)
  opts = opts or {}
  if semantic_comment_overlaps(view, line, span.col1, span.col2) then return nil end
  local resolution = resolve_live_link(view, span.link)
  fragment.link = span.link
  fragment.link_resolution = resolution
  fragment.cursor = "hand"
  fragment._link_line = line
  fragment._link_col1 = span.col1
  fragment.on_mouse_pressed = live._link_on_mouse_pressed
  if not fragment.widget and not fragment.image_status then
    local missing = resolution.status == "missing" or resolution.subtarget_missing
    fragment.color = missing and style.markdown_live_link_error or style.markdown_live_link
    fragment.underline = true
  end
  if formatted_label then
    fragment.semantic_id = span.semantic_id .. "+" .. (fragment.semantic_id or "")
    return fragment
  end
  local bold, italic, strike, highlight, anchor = false, false, false, false, false
  local code = fragment.code_label or false
  local ids = { span.semantic_id }
  for _, formatting in ipairs(semantic_formatting_spans(view, "", line) or {}) do
    local content = formatting.content_ranges[1]
    if content.col1 <= span.col1 and content.col2 >= span.col2 then
      bold = bold or formatting.type == "strong"
      italic = italic or formatting.type == "emphasis"
      strike = strike or formatting.type == "strikethrough"
      highlight = highlight or formatting.type == "highlight"
      anchor = anchor or formatting.footnote_anchor
      code = code or formatting.type == "code"
      ids[#ids + 1] = formatting.semantic_id
    end
  end
  local font_type = bold and italic and "strong_emphasis"
    or bold and "strong" or italic and "emphasis" or "normal"
  fragment.font = code and live_fonts.inline_style(
    view, "code", opts.base_font, opts.base_bold, opts.base_italic_font
  )
    or font_type ~= "normal"
      and live_fonts.inline_style(
        view, font_type, opts.base_font, opts.base_bold, opts.base_italic_font
      )
    or opts.base_font or fragment.font
  fragment.strikethrough = strike or nil
  fragment.background = code and style.markdown_live_inline_code_bg
    or anchor and style.markdown_footnote_anchor_bg
    or highlight and style.markdown_live_highlight_bg or fragment.background
  fragment.background_under_selection = code or nil
  fragment.semantic_id = #ids > 0 and table.concat(ids, "+") or fragment.semantic_id
  return fragment
end

local function textual_link_label(link)
  if link.alias and link.alias ~= "" then return link.alias end
  if link.kind == "wiki" or link.kind == "embed" then
    return link.raw_target or link.display or ""
  end
  return link.display ~= "" and link.display or link.raw_target or ""
end

revealed_link_fragments = function(view, line_text, line, span, opts)
  local linked_col1, linked_col2
  if span.type == "wiki_link" or span.type == "embed" then
    local marker_width = line_text:sub(span.col1, span.col1) == "!" and 3 or 2
    linked_col1, linked_col2 = span.col1 + marker_width, span.col2 - 2
  else
    local attributes = span.attributes or {}
    local range = attributes.link_text or attributes.image_alt or attributes.reference_label
      or attributes.link_destination
    if range and range.line1 == line and range.line2 == line then
      linked_col1, linked_col2 = range.col1, range.col2
    end
  end
  if not linked_col1 or linked_col2 <= linked_col1 then
    linked_col1, linked_col2 = span.col1, span.col2
  end

  local fragments = {}
  local function marker(col1, col2)
    if col2 <= col1 then return end
    fragments[#fragments + 1] = {
      source_col1 = col1, source_col2 = col2,
      text = line_text:sub(col1, col2 - 1),
      color = style.markdown_live_hidden_syntax,
      font = opts and opts.base_font or nil,
      semantic_id = span.semantic_id .. ":syntax:" .. col1,
      markdown_link_syntax = true,
    }
  end
  marker(span.col1, linked_col1)
  local linked = decorate_link_fragment(view, line, span, {
    source_col1 = linked_col1, source_col2 = linked_col2,
    text = line_text:sub(linked_col1, linked_col2 - 1),
    semantic_id = span.semantic_id,
  }, opts)
  if linked then
    -- Revealed image source takes clicks and drags as text, not as a link.
    if span.link and (span.link.kind == "image" or span.link.kind == "embed")
      and is_image_target(span.link.path)
    then
      linked.on_mouse_pressed, linked.cursor = nil, nil
    end
    fragments[#fragments + 1] = linked
  end
  marker(linked_col2, span.col2)
  return fragments
end

local function link_text_source_range(line_text, span, label)
  if not label or label == "" then return nil end
  local attributes = span.attributes or {}
  local candidate_names = {
    "alias", "target", "link_text", "image_alt",
    "reference_label", "link_destination",
  }
  for _, name in ipairs(candidate_names) do
    local range = attributes[name]
    if range and (not range.line1 or range.line1 == span.line)
      and (not range.line2 or range.line2 == span.line)
    then
      local col1 = math.max(span.col1, range.col1 or span.col1)
      local col2 = math.min(span.col2, range.col2 or span.col2)
      local source = col2 > col1 and line_text:sub(col1, col2 - 1) or ""
      local offset = source:find(label, 1, true)
      if offset then
        local text_col1 = col1 + offset - 1
        return text_col1, text_col1 + #label
      end
    end
  end
end

---Return the content of a label that is one whole code span, as in
---[`path/`](path), or nil when the label is anything else.
local function code_span_label(label)
  local ticks, inner = label:match("^(`+)(.-)%1$")
  -- A run of the same ticks inside would close the span early.
  if not ticks or inner == "" or inner:find(ticks, 1, true) then return nil end
  if #inner > 2 and inner:match("^ .* $") and inner:find("%S") then
    inner = inner:sub(2, -2)
  end
  return inner
end

---Build the text fragment of a link that is not an attachment chip. A label
---that is one code span renders its content in the code style.
local function link_label_fragment(line_text, span, label)
  local code = code_span_label(label)
  local fragment = {
    source_col1 = span.col1,
    source_col2 = span.col2,
    text = code or label,
    color = style.markdown_live_link,
    code_label = code and true or nil,
  }
  fragment.text_source_col1, fragment.text_source_col2 =
    link_text_source_range(line_text, span, fragment.text)
  return fragment
end

function live._formatted_link_label_fragments(view, line_text, line, span, opts, reveal_units)
  local link = span.link
  if link.kind ~= "markdown" and link.kind ~= "reference" then return nil end
  -- Keep the source around comments, as for labels without formatting.
  if semantic_comment_overlaps(view, line, span.col1, span.col2) then return nil end
  local label = textual_link_label(link)
  local col1, col2 = span.col1 + 1, span.col1 + 1 + #label
  local nested = false
  for _, node in ipairs(semantic_line(view, line) or {}) do
    local source = node.source
    if (FORMATTING_TYPES[node.type] or node.type == "escape" or node.type == "comment")
      and source.line1 == line and source.line2 == line
      and source.col1 >= col1 and source.col2 <= col2
    then
      nested = true
      break
    end
  end
  if not nested then return nil end
  if attachment_kind(link.path or link.raw_target) then return nil end
  -- Keep the existing whole-code label's padding and source mapping.
  if code_span_label(label) then return nil end
  if line_text:sub(col1, col2 - 1) ~= label or line_text:sub(col2, col2) ~= "]" then
    return nil
  end
  opts = opts or {}
  local formatted = semantic_formatting_fragments(view, line_text, line, reveal_units or {}, {
    col1 = col1, col2 = col2, base_font = opts.base_font,
    base_bold = opts.base_bold, base_italic_font = opts.base_italic_font,
  })
  local fragments = { { source_col1 = span.col1, source_col2 = col1, hidden = true } }
  local function append(fragment)
    if not fragment.hidden then
      fragment = decorate_link_fragment(view, line, span, fragment, opts, true)
    end
    if fragment then fragments[#fragments + 1] = fragment end
  end
  local function plain(a, b)
    if a < b then
      append({ source_col1 = a, source_col2 = b,
        text = line_text:sub(a, b - 1), font = opts.base_font })
    end
  end
  local cursor = col1
  for _, fragment in ipairs(formatted) do
    plain(cursor, fragment.source_col1)
    append(fragment)
    cursor = fragment.source_col2
  end
  plain(cursor, col2)
  fragments[#fragments + 1] = { source_col1 = col2, source_col2 = span.col2, hidden = true }
  return fragments
end

live._image_attachment_on_mouse_pressed = function(self, owner, _, button, x, y)
  if button ~= "left" then return false end
  return image_controls.press_link(
    owner,
    { line = self._link_line, col1 = self._link_col1, col2 = self._link_col2 },
    x, y
  )
end

function live._image_attachment_link(view, line, span, opts)
  local link = span.link
  local embedded = images.is_data_image(link.path)
  local path = not embedded and ((link.path or ""):match("^[^?]+") or "") or ""
  local name = embedded and "Embedded image"
    or path:match("[^/\\]+$") or path
  if name == "" then name = link.alt or "image" end
  local label = link.kind == "embed" and link.alias and link.alias ~= ""
    and link.alias or name
  local fragment = {
    source_col1 = span.col1,
    source_col2 = span.col2,
    text = label,
    background = style.markdown_live_attachment_bg,
    attachment_chip = true,
    image_attachment_link = true,
    select_whole = true,
  }
  fragment = decorate_link_fragment(view, line, span, fragment, opts)
  if fragment then
    -- A click shows the source, as the image's edit button does. The image
    -- opens the Image Overlay.
    fragment._link_col2 = span.col2
    fragment.on_mouse_pressed = live._image_attachment_on_mouse_pressed
    live._add_file_icon(view, fragment, "image.png")
  end
  return fragment
end

function live._add_file_icon(view, fragment, filename)
  local label, font = fragment.text, fragment.font or live_fonts.body(view)
  local icon = file_icons.prepare(filename, font:get_height(), font:get_size())
  if not icon then return end
  local width = font:get_width(label)
  fragment.width = icon.width + width
  -- Separate runs keep all of the label's font fallbacks.
  fragment.text_lines = {{ runs = {
    { text = icon.glyph, font = icon.font, x = icon.x_offset, width = icon.width },
    { text = label, font = font, x = icon.width, width = width,
      underline = fragment.underline, strikethrough = fragment.strikethrough },
  } }}
end

-- A path in the prose shows as its file's name.
function live._path_link(view, line, span, opts)
  local fragment = decorate_link_fragment(view, line, span, {
    source_col1 = span.col1, source_col2 = span.col2, text = span.text,
    background = style.markdown_live_attachment_bg, attachment_chip = true, select_whole = true,
  }, opts)
  if fragment then live._add_file_icon(view, fragment, span.text) end
  return fragment
end

local function semantic_link_fragments(view, line_text, line, reveal_units, opts)
  local fragments = {}
  for _, span in ipairs(semantic_link_spans(view, line_text, line)) do
    local image_link = span.link
      and (span.link.kind == "image" or span.link.kind == "embed")
      and is_image_target(span.link.path)
    local revealed = not (image_link and images.is_data_image(span.link.path))
      and reveal_unit_matches(reveal_units, span.semantic_id, span.col1, span.col2)
    local label_fragments = not revealed
      and live._formatted_link_label_fragments(view, line_text, line, span, opts, reveal_units)
    if image_link and revealed then
      for _, fragment in ipairs(revealed_link_fragments(view, line_text, line, span, opts)) do
        fragments[#fragments + 1] = fragment
      end
      local image = image_fragment(view, span, { block = true, width = 0 })
      if image and image.widget then
        image.source_col1, image.source_col2 = span.col2, span.col2
        image.semantic_id = span.semantic_id
        image.image_anchor = true
        image.image_block = true
        image.image_block_col1, image.image_block_col2 = span.col1, span.col2
        image.image_block_active = true
        fragments[#fragments + 1] = image
      end
    elseif span.link and revealed then
      for _, fragment in ipairs(revealed_link_fragments(view, line_text, line, span, opts)) do
        fragments[#fragments + 1] = fragment
      end
    elseif label_fragments then
      for _, fragment in ipairs(label_fragments) do
        fragments[#fragments + 1] = fragment
      end
    elseif span.link and span.link.kind == "path" then
      fragments[#fragments + 1] = live._path_link(view, line, span, opts)
    elseif span.link then
      local fragment = image_fragment(view, span, image_link and { block = true } or nil)
      local image = image_link and fragment and fragment.widget and fragment
      if image then fragment = live._image_attachment_link(view, line, span, opts) end
      if not fragment then
        local link = span.link
        local kind, icon = attachment_kind(link.path or link.raw_target)
        local label = textual_link_label(link)
        if kind then
          fragment = {
            source_col1 = span.col1,
            source_col2 = span.col2,
            text = icon .. " " .. label,
            color = style.markdown_live_link,
            background = style.markdown_live_attachment_bg,
            attachment_chip = true,
            attachment_kind = kind,
          }
          fragment.text_source_col1, fragment.text_source_col2 =
            link_text_source_range(line_text, span, fragment.text)
        else
          fragment = link_label_fragment(line_text, span, label)
        end
      end
      if not image then fragment = decorate_link_fragment(view, line, span, fragment, opts) end
      if fragment then
        fragments[#fragments + 1] = fragment
        if image then
          local hover_group = {}
          fragment.hover_group, image.hover_group = hover_group, hover_group
          image.source_col1, image.source_col2 = span.col2, span.col2
          image.width = 0
          image.image_anchor = true
          image.image_block = true
          image.image_block_col1, image.image_block_col2 = span.col1, span.col2
          image.image_block_active = true
          fragments[#fragments + 1] = image
        end
      end
    end
  end
  return fragments
end

local function splice_inline_pieces(pieces, line_text, col1, col2, inserted)
  local result = {}
  for _, piece in ipairs(pieces) do
    local a, b = piece.source_col1, piece.source_col2
    if b <= col1 or a >= col2 then
      result[#result + 1] = piece
    elseif piece.hidden or piece.text == line_text:sub(a, b - 1) then
      local function part(part_col1, part_col2)
        local copy = {}
        for key, value in pairs(piece) do copy[key] = value end
        copy.source_col1, copy.source_col2 = part_col1, part_col2
        if not piece.hidden then copy.text = line_text:sub(part_col1, part_col2 - 1) end
        result[#result + 1] = copy
      end
      if a < col1 then part(a, col1) end
      if b > col2 then part(col2, b) end
    end
  end
  for _, piece in ipairs(inserted) do result[#result + 1] = piece end
  table.sort(result, function(a, b) return a.source_col1 < b.source_col1 end)
  return result
end

---Partition a table row into prose-style inline pieces for its cells.
---`reveal` is "none", "all" (formatting syntax visible, links collapsed), or a
---selection state whose spans show syntax.
---Return nil while the row has no semantic nodes to present.
table_presentation.inline_pieces = function(view, line_text, line, reveal, base, cells)
  local mask = live._line_mask(view, line)
  if mask
    and live._band(mask, live._LM.FORMATTING + live._LM.LINK + live._LM.TAG
      + live._LM.FOOTNOTE + live._LM.MATH) == 0
    and not view.markdown_path_links
    and not line_text:find("[", 1, true)
  then
    return nil
  end
  if not semantic_line(view, line) then return nil end
  local reveal_units
  if reveal == "all" then
    reveal_units = { { whole_line = true } }
  elseif type(reveal) == "table" then
    reveal_units = reveal_units_for_line(view, line, reveal)
  else
    reveal_units = {}
  end
  local opts = {
    base_font = base.base_font, base_bold = base.base_bold,
    base_italic_font = base.base_italic_font, color = base.color,
  }
  local formatting = semantic_formatting_fragments(view, line_text, line, reveal_units, opts)
  local link_spans = semantic_link_spans(view, line_text, line)
  if #formatting == 0 and #link_spans == 0 then return nil end
  local pieces, col = {}, 1
  local function plain(col1, col2)
    if col2 <= col1 then return end
    pieces[#pieces + 1] = {
      source_col1 = col1, source_col2 = col2, text = line_text:sub(col1, col2 - 1),
      font = base.base_font, color = base.color, plain = true,
    }
  end
  for _, fragment in ipairs(formatting) do
    plain(col, fragment.source_col1)
    pieces[#pieces + 1] = fragment
    col = math.max(col, fragment.source_col2)
  end
  plain(col, #line_text + 1)
  for _, span in ipairs(link_spans) do
    local inserted
    local link = span.link
    local image = link and (link.kind == "image" or link.kind == "embed") and is_image_target(link.path)
    -- Only a shown image supplies a separate open action below its edit link.
    local image_cell
    if image then
      for _, cell in ipairs(cells) do
        if cell and cell.image and cell.source_col1 == span.col1 and cell.source_col2 == span.col2 then
          image_cell = true
          break
        end
      end
    end
    -- Table layout sizes for "all" so revealed markers never resize a column.
    -- A revealed link destination is usually long, so it wraps inside the cell
    -- while it is edited instead of widening the column permanently.
    if reveal ~= "all"
      and not (image and images.is_data_image(link.path))
      and reveal_unit_matches(reveal_units, span.semantic_id, span.col1, span.col2)
    then
      inserted = revealed_link_fragments(view, line_text, line, span, opts)
    elseif image_cell then
      inserted = { live._image_attachment_link(view, line, span, opts) }
    else
      inserted = live._formatted_link_label_fragments(view, line_text, line, span, opts, reveal_units)
      if not inserted then
        local kind, icon = attachment_kind(link.path or link.raw_target)
        local label = textual_link_label(link)
        local fragment = kind and {
          source_col1 = span.col1, source_col2 = span.col2, text = icon .. " " .. label,
        } or link_label_fragment(line_text, span, label)
        fragment = decorate_link_fragment(view, line, span, fragment, opts)
        if fragment and kind then fragment.background = style.markdown_live_attachment_bg end
        inserted = fragment and { fragment } or nil
      end
    end
    if inserted then
      pieces = splice_inline_pieces(pieces, line_text, span.col1, span.col2, inserted)
    end
  end
  return pieces
end

---Return the drawn image of a table cell that holds only an image link, at
---most `width` wide, or nil.
table_presentation.cell_image = function(view, line_text, line, col1, col2, width)
  -- A resize edits only the link's size. Read its current source while the
  -- semantic parse is pending, so the image does not disappear on release.
  for _, span in ipairs(semantic_link_spans(view, line_text, line, true)) do
    local link = span.link
    if span.col1 == col1 and span.col2 == col2 and link
      and (link.kind == "image" or link.kind == "embed") and is_image_target(link.path)
    then
      local fragment = image_fragment(view, span, { block = true, available_width = width, table_cell = true })
      return fragment and fragment.widget and fragment or nil
    end
  end
end

local view_in_source_mode

local callout_runtime = {}

function callout_runtime.line_ranges(view, callout, line)
  local cached = callout.line_ranges[line]
  if cached ~= nil then return cached ~= false and cached or nil end
  local text = source_line_text(view, line)
  cached = callouts.line_ranges(text, callout.nesting_depth, line)
  if not cached then
    callout.line_ranges[line] = false
    return nil
  end
  callout.line_ranges[line] = cached
  return cached
end

function callout_runtime.from_quote(view, node)
  local instance = render_semantic_model(view, node.source.line1)
  local generation = instance and instance.generation
  local cache = view.__markdown_live_callout_cache
  if not cache or cache.generation ~= generation then
    cache = { generation = generation, records = {} }
    view.__markdown_live_callout_cache = cache
  end
  local key = tostring(node.id)
  if cache.records[key] ~= nil then
    return cache.records[key] ~= false and cache.records[key] or nil
  end
  local text = source_line_text(view, node.source.line1)
  local callout = callouts.parse_header(text, node.source.col1)
  if not callout then cache.records[key] = false return nil end
  local line2 = node.source.line2
  if node.source.col2 == 1 and line2 > node.source.line1 then line2 = line2 - 1 end
  while line2 > node.source.line1 do
    local end_text = source_line_text(view, line2)
    if callouts.line_ranges(end_text, callout.nesting_depth, line2) then break end
    line2 = line2 - 1
  end
  callout.line1, callout.line2 = node.source.line1, line2
  callout.block_range = {
    line1 = callout.line1, col1 = node.source.col1,
    line2 = line2, col2 = line2 == node.source.line2 and node.source.col2
      or #(view.buffer.lines[line2] or "") + 1,
  }
  callout.semantic_id = tostring(node.id) .. ":callout"
  callout.quote_node_id = node.id
  callout.line_ranges = {}
  for line = callout.line1, callout.line2 do
    local line_text = source_line_text(view, line)
    callout.line_ranges[line] = callouts.line_ranges(
      line_text, callout.nesting_depth, line
    ) or false
  end
  callout.palette = callouts.palette(style, callout.canonical_type)
  callout.marker_range.line1, callout.marker_range.line2 = callout.line1, callout.line1
  callout.title_range.line1, callout.title_range.line2 = callout.line1, callout.line1
  if callout.fold_range then
    callout.fold_range.line1, callout.fold_range.line2 = callout.line1, callout.line1
  end
  cache.records[key] = callout
  return callout
end

function callout_runtime.for_line(view, line)
  local mask = live._line_mask(view, line)
  if mask and live._band(mask, live._LM.QUOTE) == 0 then return nil end
  local best
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "quote" then
      local callout = callout_runtime.from_quote(view, node)
      if callout and line >= callout.line1 and line <= callout.line2
        and (not best or callout.nesting_depth > best.nesting_depth
          or callout.nesting_depth == best.nesting_depth
            and (callout.line2 - callout.line1) < (best.line2 - best.line1))
      then
        best = callout
      end
    end
  end
  if best then
    best.current_line_ranges = callout_runtime.line_ranges(view, best, line)
  end
  return best
end

function callout_runtime.padding_x()
  return math.max(4, math.floor(9 * SCALE))
end

function callout_runtime.content_inset(view, callout, control_text)
  local body_font = live_fonts.body(view)
  local card_offset = math.floor((8 + (callout.nesting_depth - 1) * 16) * SCALE)
  local rail_width = math.max(2, math.floor(3 * SCALE))
  local padding = callout_runtime.padding_x()
  if control_text == nil then
    control_text = (callout.icon or "") .. (callout.fold and callouts.fold_icons.expanded or "")
  end
  local lane = live_fonts.icon(view):get_width(control_text)
    + body_font:get_width("  ")
  return card_offset + rail_width + padding + lane,
    card_offset + rail_width + padding
end

function callout_runtime.fold_for_id(view, semantic_id)
  local owner = view and view.__markdown_live_owner
  return owner and owner.callout_folds and owner.callout_folds[semantic_id] or nil
end

function callout_runtime.toggle_fold(view, semantic_id)
  local fold = callout_runtime.fold_for_id(view, semantic_id)
  if not fold then return false end
  local changed
  if fold.collapsed then
    changed = view:expand_fold_region(fold, "markdown-callout-click")
  else
    changed = view:collapse_fold_region(fold, "markdown-callout-click")
  end
  if changed then
    view:invalidate_line_render(PROVIDER_ID, fold.line1, fold.line1)
    view:invalidate_visual_metrics(PROVIDER_ID, fold.line1, fold.line1)
    core.log_quiet(
      "Markdown Callout %s %s at line %d",
      semantic_id, fold.collapsed and "collapsed" or "expanded", fold.line1
    )
  end
  return changed == true
end

function callout_runtime.remove_folds(view, reason)
  local owner = view and view.__markdown_live_owner
  if not owner then return end
  for semantic_id, fold in pairs(owner.callout_folds or {}) do
    view:remove_fold_region(fold, reason or "markdown-callout-remove")
    owner.callout_folds[semantic_id] = nil
  end
end

function callout_runtime.publication_affects_folds(view, instance)
  local ranges = instance.changed_ranges
  -- An initial publication or an unknown range needs a complete reconciliation.
  if not ranges or #ranges == 0 then return true end
  for _, fold in pairs(view.__markdown_live_owner.callout_folds) do
    -- A removed marker can no longer report its old range.
    if not view:refresh_fold_region(fold) then return true end
    for _, range in ipairs(ranges) do
      if fold.line1 <= (range.line2 or range.line1)
        and fold.line2 >= range.line1
      then
        return true
      end
    end
  end
  for _, range in ipairs(ranges) do
    -- This includes new Callouts and quotes whose header became a Callout.
    -- Parser ranges also include semantic changes outside the edited line.
    local nodes, reason = instance:quote_nodes_for_lines(
      range.line1, range.line2 or range.line1, { limit = 1 }
    )
    if not nodes or reason == "limit" or #nodes > 0 then return true end
  end
  return false
end

function callout_runtime.reconcile_folds(view, reason)
  local owner = view and view.__markdown_live_owner
  if not (owner and view.__markdown_live_attached) then return end
  owner.callout_folds = owner.callout_folds or {}
  owner.callout_fold_states = owner.callout_fold_states or {}
  owner.callout_fold_position_states = owner.callout_fold_position_states or {}
  if view_in_source_mode(view) then
    callout_runtime.remove_folds(view, "markdown-callout-source-mode")
    return
  end
  local instance = current_semantic_model(view)
  if not instance then return end
  if reason == "published" and not callout_runtime.publication_affects_folds(view, instance) then
    core.log_quiet(
      "Markdown Callout fold reconciliation skipped for %s: publication does not touch quotes or folds",
      view.buffer:get_name()
    )
    return
  end
  local started = system.get_time()
  -- Callouts are quotes; querying only quotes avoids building every node.
  local nodes, query_reason = instance:quote_nodes_for_lines(1, #view.buffer.lines, {
    limit = 100000,
  })
  local query_ms = elapsed_ms(started)
  if not nodes or query_reason == "limit" then
    core.log_quiet(
      "Markdown Callout fold reconciliation skipped for %s: %s query=%.1fms",
      view.buffer:get_name(), tostring(query_reason or "semantic query unavailable"), query_ms
    )
    return
  end
  local phase_started = system.get_time()
  local wanted = {}
  local wanted_position_keys = {}
  for _, node in ipairs(nodes) do
    if node.type == "quote" then
      local callout = callout_runtime.from_quote(view, node)
      if callout and callout.fold and callout.line2 > callout.line1 then
        wanted[callout.semantic_id] = callout
      end
    end
  end
  local classify_ms = elapsed_ms(phase_started)
  local wanted_count = 0
  for _ in pairs(wanted) do wanted_count = wanted_count + 1 end
  phase_started = system.get_time()

  -- A header's padding follows its fold. Render it again after the fold is
  -- stored, so the render sees the fold.
  local changed_headers = {}
  view:begin_fold_batch()
  for semantic_id, fold in pairs(owner.callout_folds) do
    if not wanted[semantic_id] then
      view:remove_fold_region(fold, "markdown-callout-stale")
      owner.callout_folds[semantic_id] = nil
      if fold.collapsed then changed_headers[#changed_headers + 1] = fold.line1 end
    end
  end

  for semantic_id, callout in pairs(wanted) do
    local position_key = table.concat({
      callout.line1, callout.nesting_depth, callout.fold,
    }, ":")
    wanted_position_keys[position_key] = true
    local state = owner.callout_fold_states[semantic_id]
      or owner.callout_fold_position_states[position_key]
    if not state or state.declaration ~= callout.fold then
      state = {
        declaration = callout.fold,
        collapsed = callout.fold == "-",
      }
      owner.callout_fold_states[semantic_id] = state
    end
    owner.callout_fold_states[semantic_id] = state
    owner.callout_fold_position_states[position_key] = state
    local fold = owner.callout_folds[semantic_id]
    local valid = fold and view:refresh_fold_region(fold)
      and fold.line1 == callout.line1 and fold.line2 == callout.line2
    if not valid then
      if fold then view:remove_fold_region(fold, "markdown-callout-range-change") end
      if (fold and fold.collapsed) or state.collapsed then
        changed_headers[#changed_headers + 1] = callout.line1
      end
      local added, err = view:add_fold_region {
        id = "markdown-callout:" .. semantic_id,
        line1 = callout.line1,
        col1 = callout.block_range.col1,
        line2 = callout.line2,
        col2 = #(view.buffer.lines[callout.line2] or "") + 1,
        collapsed = state.collapsed,
        show_widget = false,
        allow_nested = true,
        invalidate_on_edit_overlap = false,
        kind = "markdown-callout",
        metadata = {
          semantic_id = semantic_id,
          canonical_type = callout.canonical_type,
          nesting_depth = callout.nesting_depth,
        },
      }
      if added then
        fold = added
        owner.callout_folds[semantic_id] = fold
      else
        owner.callout_folds[semantic_id] = nil
        core.log_quiet(
          "Markdown Callout fold unavailable at lines %d-%d: %s",
          callout.line1, callout.line2, tostring(err)
        )
      end
    else
      fold.metadata = {
        semantic_id = semantic_id,
        canonical_type = callout.canonical_type,
        nesting_depth = callout.nesting_depth,
      }
      if state.collapsed ~= fold.collapsed then
        if state.collapsed then
          view:collapse_fold_region(fold, "markdown-callout-reconcile")
        else
          view:expand_fold_region(fold, "markdown-callout-reconcile")
        end
      end
    end
  end
  for semantic_id in pairs(owner.callout_fold_states) do
    if not wanted[semantic_id] then owner.callout_fold_states[semantic_id] = nil end
  end
  for position_key in pairs(owner.callout_fold_position_states) do
    if not wanted_position_keys[position_key] then
      owner.callout_fold_position_states[position_key] = nil
    end
  end
  view:end_fold_batch("markdown-callout-reconcile")
  for _, line in ipairs(changed_headers) do
    view:invalidate_line_render(PROVIDER_ID, line, line)
    view:invalidate_visual_metrics(PROVIDER_ID, line, line)
  end
  local folds_ms = elapsed_ms(phase_started)
  phase_started = system.get_time()
  core.log_quiet(
    "Markdown Callout folds reconciled for %s: %d foldable callout(s), %d changed header(s), reason=%s",
    view.buffer:get_name(), wanted_count, #changed_headers, tostring(reason or "semantic publication")
  )
  local log_ms = elapsed_ms(phase_started)
  phase_started = system.get_time()
  callout_runtime.expand_folds_for_selection(
    view, current_selection_state(view), "markdown-callout-caret-already-in-body"
  )
  local selection_ms = elapsed_ms(phase_started)
  local total_ms = elapsed_ms(started)
  if total_ms >= 16 then
    core.log_quiet(
      "Markdown Callout slow reconciliation: total=%.1fms query=%.1fms classify=%.1fms folds=%.1fms log=%.1fms selection=%.1fms nodes=%d callouts=%d lines=%d generation=%d revision=%d active=%s listener=%s reason=%s path=%s",
      total_ms, query_ms, classify_ms, folds_ms, log_ms, selection_ms, #nodes,
      wanted_count, #view.buffer.lines, instance.generation,
      view.buffer.text_revision, tostring(core.active_view == view),
      tostring(owner.semantic_listener_id), tostring(reason), view.buffer:get_name()
    )
  end
end

function callout_runtime.expand_folds_for_selection(view, state, reason)
  local owner = view and view.__markdown_live_owner
  if not (owner and state and state.selections) then return false end
  local changed = false
  for i = 1, #state.selections, 4 do
    local line1, line2 = state.selections[i], state.selections[i + 2]
    if line1 and line2 then
      line1, line2 = math.min(line1, line2), math.max(line1, line2)
      for _, fold in pairs(owner.callout_folds or {}) do
        if fold.collapsed and line2 > fold.line1 and line1 <= fold.line2 then
          if view:expand_fold_region(fold, reason or "markdown-callout-selection") then
            local fold_state = owner.callout_fold_states
              and owner.callout_fold_states[fold.metadata.semantic_id]
            if fold_state then fold_state.collapsed = false end
            changed = true
          end
        end
      end
    end
  end
  return changed
end

local function table_for_line(view, line)
  local instance = render_semantic_model(view, line)
  local semantic_generation = instance and instance.generation or 0
  local revision = view.buffer.text_revision or 0
  local inv_gen = view.__line_render_invalidation_generation or 0
  local last = view.__markdown_live_last_table
  if last and last.revision == revision and last.generation == semantic_generation
    and last.inv_gen == inv_gen
    and line >= last.line1 and line <= last.line2
  then
    return last.node
  end
  local cache = view.__markdown_live_table_line_cache
  if not cache or cache.revision ~= revision or cache.generation ~= semantic_generation
    or cache.inv_gen ~= inv_gen
  then
    cache = { revision = revision, generation = semantic_generation, inv_gen = inv_gen, lines = {} }
    view.__markdown_live_table_line_cache = cache
  end
  local cached = cache.lines[line]
  if cached ~= nil then return cached ~= false and cached or nil end

  local nodes = semantic_line(view, line)
  local table_node
  for _, node in ipairs(nodes or {}) do
    if node.type == "table" then
      local line2 = node.source.line2
      if node.source.col2 == 1 and line2 > node.source.line1 then line2 = line2 - 1 end
      if line >= node.source.line1 and line <= line2 then
        table_node = node
        break
      end
    end
  end
  table_node = markdown_tables.extend_semantic_table(view, line, table_node)
  cache.lines[line] = table_node or false
  if table_node then
    local line2 = table_node.source.line2
    if table_node.source.col2 == 1 and line2 > table_node.source.line1 then line2 = line2 - 1 end
    local s_line1, s_line2 = markdown_tables.source_bounds(view, table_node.source.line1)
    if s_line1 == table_node.source.line1 and s_line2 == line2 then
      view.__markdown_live_last_table = {
        revision = revision, generation = semantic_generation, inv_gen = inv_gen,
        line1 = s_line1, line2 = s_line2, node = table_node,
      }
    end
  end
  return table_node
end

local function table_row_fragments(view, table_node, line, allow_pending)
  local instance = render_semantic_model(view, table_node.source.line1)
  if not instance and allow_pending then instance = markdown_model.peek(view.buffer) end
  if not instance then return nil end
  return table_presentation.row_fragments(
    view, table_node, line, instance, current_selection_state(view)
  )
end

live._thematic_break_draw = function(_, fragment, x, y, visual_row_height)
  local thickness = math.max(1, math.floor(SCALE))
  renderer.draw_rect(
    x, y + math.floor((visual_row_height - thickness) / 2),
    fragment.widget.width, thickness, style.markdown_live_rule
  )
end

function live.thematic_break_fragment(view, col1, col2, semantic_id)
  -- A rule spans the prose lane. Only tables use the free space beside it.
  local width = math.max(1, image_available_width(view) - style.padding.x)
  return {
    source_col1 = col1, source_col2 = col2,
    text = "", width = width,
    widget = {
      width = width,
      draw = live._thematic_break_draw,
    },
    semantic_id = semantic_id,
  }
end

live._quote_prefix_draw = function(_, _, x, y, visual_row_height)
  local thickness = math.max(2, math.floor(2 * SCALE))
  local padding = math.max(1, math.floor(2 * SCALE))
  local height = math.max(thickness, visual_row_height - padding * 2)
  renderer.draw_rounded_rect(
    x, y + padding, thickness, height, thickness / 2,
    style.markdown_live_quote_bar
  )
end

function live.quote_prefix_fragment(view, col1, col2, semantic_id)
  local width = math.max(
    math.floor(8 * SCALE), live_fonts.body(view):get_width("  ")
  )
  return {
    source_col1 = col1, source_col2 = col2,
    text = "", width = width,
    widget = {
      wrapping = "inline", width = width,
      draw = live._quote_prefix_draw,
    },
    semantic_id = semantic_id,
    quote_prefix = true,
  }
end

local function frontmatter_for_line(view, line)
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "frontmatter" then
      local line2 = node.source.line2
      if node.source.col2 == 1 and line2 > node.source.line1 then line2 = line2 - 1 end
      if line >= node.source.line1 and line <= line2 then return node, line2 end
    end
  end
end

local function semantic_math_overlaps_link_destination(math_node, nodes, line_text, line)
  for _, node in ipairs(nodes or {}) do
    local attributes = node.attributes
    local destination = attributes and (
      attributes.link_destination or attributes.reference_destination
    )
    if destination and source_intersects_selection(
      math_node.source,
      destination.line1, destination.col1,
      destination.line2, destination.col2
    ) then
      return true
    end
  end
  for _, link in ipairs(markdown_links.find_links(line_text or "", line)) do
    local destination = link.link_destination_range
    if destination and source_intersects_selection(
      math_node.source,
      destination.line1, destination.col1,
      destination.line2, destination.col2
    ) then
      return true
    end
  end
  return false
end

local function semantic_math_fragments(view, line_text, line, reveal_units)
  local fragments = {}
  local nodes = semantic_line(view, line) or {}
  for _, node in ipairs(nodes) do
    if node.type == "math" and line >= node.source.line1 and line <= node.source.line2
      and not semantic_math_overlaps_link_destination(node, nodes, line_text, line)
    then
      local col1 = line == node.source.line1 and node.source.col1 or 1
      local col2 = line == node.source.line2 and node.source.col2 or #line_text + 1
      if col2 > col1 and not reveal_unit_matches(reveal_units, node.id, col1, col2) then
        fragments[#fragments + 1] = {
          source_col1 = col1, source_col2 = col2,
          text = line_text:sub(col1, col2 - 1),
          font = live_fonts.inline_style(view, "code"),
          color = style.markdown_live_math,
          background = style.markdown_live_math_background,
          semantic_id = node.id, math_source = true,
        }
      end
    end
  end
  return fragments
end

local function semantic_break_fragments(view, line_text, line, reveal_units)
  local fragments = {}
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "hard_break" and node.source.line1 == line
      and not reveal_unit_matches(reveal_units, node.id, node.source.col1, #line_text + 1)
    then
      fragments[#fragments + 1] = {
        source_col1 = node.source.col1, source_col2 = #line_text + 1,
        text = "", hidden = true,
        semantic_id = node.id, hard_break = true,
      }
    end
  end
  return fragments
end

local FOOTNOTE_NUMBER_SCALE = 0.72

live._footnote_badge_draw = function(_, fragment, x, y, row_height)
  local w = fragment.widget
  local body = w._body
  -- The number's top rises a little above the line's capitals.
  local text_top = y + math.floor((row_height - body:get_height()) / 2)
  local top = text_top - math.floor(body:get_height() * 0.12)
  renderer.draw_text(w._font, w._label, x + w._gap, top, style.markdown_live_footnote)
end

live._footnote_badge_on_mouse_pressed = function(w, owner, _, button)
  if button ~= "left" then return false end
  local note = footnotes.note_at(owner, w._line, w._col1)
  if not note then return false end
  footnotes.begin_edit(owner, note)
  return true
end

-- A footnote's marker shows as its number in bold, raised like a
-- superscript. A click on it opens the footnote's card.
local function footnote_badge(view, node, line, number)
  local body = live_fonts.body(view)
  local font = live_fonts.scaled(view, style.prose_strong_font,
    math.floor(body:get_size() * FOOTNOTE_NUMBER_SCALE + 0.5))
  local label = tostring(number)
  local gap = math.max(1, math.floor(SCALE))
  -- The number keeps a hair of space from the word it follows. The source's
  -- own space separates it from the next word.
  local width = gap + font:get_width(label) + gap
  local col1 = node.source.col1
  return {
    source_col1 = col1, source_col2 = node.source.col2,
    text = "", width = width,
    color = style.markdown_live_footnote,
    semantic_id = node.id,
    footnote = label,
    suppress_bracketmatch = true,
    widget = {
      wrapping = "inline", width = width, cursor = "hand",
      _body = body, _font = font, _label = label, _gap = gap,
      _line = line, _col1 = col1,
      draw = live._footnote_badge_draw,
      on_mouse_pressed = live._footnote_badge_on_mouse_pressed,
    },
  }
end

-- Footnote markers show as numbered badges until the caret enters them. A
-- note on highlighted text shows only in its card. A definition line shows
-- only while its fold is open, and its label marker reads as a footnote.
local function semantic_footnote_fragments(view, line_text, line, reveal_units)
  local fragments = {}
  local nodes = semantic_line(view, line) or {}
  local _, noted = noted_highlights(nodes, line)
  for _, node in ipairs(nodes) do
    local attributes = node.attributes or {}
    local source = node.source
    if node.type == "footnote_inline" and source.line1 == line and noted[source.col1] then
      fragments[#fragments + 1] = {
        source_col1 = source.col1, source_col2 = source.col2,
        text = "", hidden = true, semantic_id = node.id,
      }
    elseif (node.type == "footnote_reference" or node.type == "footnote_inline")
      and source.line1 == line and source.line2 == line
      and not reveal_unit_matches(reveal_units, node.id, source.col1, source.col2)
    then
      local number = footnotes.number_at(view, line, source.col1)
      if number then fragments[#fragments + 1] = footnote_badge(view, node, line, number) end
    end
    local marker = node.type == "footnote_definition" and attributes.footnote_definition_open
    local label = attributes.footnote_label
    if marker and label and source.line1 == line then
      fragments[#fragments + 1] = {
        source_col1 = marker.col1, source_col2 = marker.col2,
        text = line_text:sub(marker.col1, marker.col2 - 1),
        color = style.markdown_live_footnote,
        semantic_id = node.id,
        footnote_definition = line_text:sub(label.col1, label.col2 - 1),
      }
    end
  end
  return fragments
end

local function semantic_tag_fragments(view, line_text, line, reveal_units)
  local fragments = {}
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "tag" and node.source.line1 == line and node.source.line2 == line
      and not reveal_unit_matches(reveal_units, node.id, node.source.col1, node.source.col2)
    then
      local content = node.attributes and node.attributes.tag
      fragments[#fragments + 1] = {
        source_col1 = node.source.col1, source_col2 = node.source.col2,
        text = line_text:sub(node.source.col1, node.source.col2 - 1),
        color = style.markdown_live_tag,
        semantic_id = node.id,
        tag = content and line_text:sub(content.col1, content.col2 - 1)
          or line_text:sub(node.source.col1 + 1, node.source.col2 - 1),
      }
    end
  end
  return fragments
end

local function markdown_indent_width(prefix)
  local width = 0
  for char in (prefix or ""):gmatch(".") do
    width = char == "\t" and width + (4 - width % 4) or width + 1
  end
  return width
end

local function markdown_visual_indent_width(source_width)
  local visual_step = math.max(4, math.floor(config.markdown_live_indent_spaces))
  return math.floor(source_width / 4) * visual_step + source_width % 4
end

local function ordered_list_markers(view)
  local revision = view.buffer.text_revision or view.buffer:get_change_id()
  local cache = view.__markdown_live_ordered_marker_cache
  if not cache or cache.revision ~= revision then
    cache = { revision = revision, lines = {} }
    local states = {}
    local function clear_from(indent, inclusive)
      for state_indent in pairs(states) do
        if state_indent > indent or inclusive and state_indent == indent then
          states[state_indent] = nil
        end
      end
    end
    for source_line, source in ipairs(view.buffer.lines) do
      local text = source:gsub("\n$", "")
      if not text:match("^%s*$") then
        local indent, number, delimiter = text:match("^([ \t]*)(%d+)([.)])%s+")
        local indent_width = markdown_indent_width(
          indent or text:match("^[ \t]*") or ""
        )
        if number then
          clear_from(indent_width, false)
          local state = states[indent_width]
          if not state or state.delimiter ~= delimiter then
            state = { delimiter = delimiter, number = tonumber(number) }
            states[indent_width] = state
          else
            state.number = state.number + 1
          end
          cache.lines[source_line] = tostring(state.number) .. delimiter
        else
          clear_from(indent_width, true)
        end
      end
    end
    view.__markdown_live_ordered_marker_cache = cache
  end
  return cache.lines
end

-- Prove the common prose case before re-reading document-wide inputs.
-- Unknown or source-sensitive contexts keep the full publication check.
local function line_has_publication_input(view, line)
  local nodes = semantic_line(view, line)
  if not nodes then return "unknown" end
  for _, node in ipairs(nodes) do
    local kind = node.type
    -- Setext headings and frontmatter can change the vault's targets.
    -- HTML changes exclusions. Quotes can contain nested list prefixes.
    -- Rebuild when the exact signature does not cover the context.
    if kind == "heading" or kind == "frontmatter" or kind == "html"
      or kind == "quote"
    then return "unknown" end
    if kind == "link_reference" or kind == "comment"
      or kind == "footnote_reference" or kind == "footnote_inline"
      or kind == "footnote_definition"
      or (kind == "list_item" or kind == "list"
        or kind == "code_fenced") and node.source.line1 == line
    then
      return true
    end
  end
  return false
end

local function ordered_list_display_marker(view, line, ordered)
  return ordered_list_markers(view)[line] or ordered
end

local function list_item_content_col(line_text, marker, task)
  local col = task and task.col2 or marker and marker.col2 or 1
  while col <= #line_text and line_text:sub(col, col):match("[ \t]") do
    col = col + 1
  end
  return col
end

local function draw_task_checkmark(box_x, box_y, box_size, color, font)
  local glyph = "✓"
  local ink_offset = math.max(1, math.floor(SCALE))
  renderer.draw_text(
    font, glyph,
    box_x + math.floor((box_size - font:get_width(glyph)) / 2) + ink_offset,
    box_y + math.floor((box_size - font:get_height()) / 2) + ink_offset,
    color
  )
end

live._task_checkbox_draw = function(_, fragment, x, y, visual_row_height)
  local w = fragment.widget
  local box_size = w._box_size
  local is_checked = fragment.checked
  local checkbox_color = is_checked and style.markdown_live_task_checked
    or style.markdown_live_task_unchecked
  local border = math.max(1, math.floor(SCALE))
  local box_x = x + w._box_area_x + math.floor((w._box_area_width - box_size) / 2)
  local box_y = y + math.floor((visual_row_height - box_size) / 2)
  local radius = math.max(border, math.floor(box_size * 0.22))
  if fragment.hovered then
    local hover_padding = math.max(2, math.floor(2 * SCALE))
    renderer.draw_rounded_rect(
      box_x - hover_padding, box_y - hover_padding,
      box_size + hover_padding * 2, box_size + hover_padding * 2,
      radius + hover_padding, style.markdown_live_task_hover
    )
    if not is_checked then
      checkbox_color = style.markdown_live_task_checked
    end
  end
  renderer.draw_rounded_rect(
    box_x, box_y, box_size, box_size, radius, checkbox_color
  )
  if is_checked then
    draw_task_checkmark(
      box_x, box_y, box_size, style.markdown_live_task_checkmark,
      w._checkmark_font
    )
  else
    local inner_size = math.max(1, box_size - border * 2)
    renderer.draw_rounded_rect(
      box_x + border, box_y + border,
      inner_size, inner_size, math.max(0, radius - border),
      style.markdown_live_task_background
    )
    if fragment.hovered then
      renderer.draw_rounded_rect(
        box_x + border, box_y + border,
        inner_size, inner_size, math.max(0, radius - border),
        style.markdown_live_task_hover
      )
    end
  end
end

local function task_checkbox_widget(
  width, height, box_size, checked, checkmark_font, box_area_x, box_area_width
)
  return {
    wrapping = "inline", cursor = "hand", width = width, height = height,
    suppress_hover_overlay = true,
    suppress_hover_background = true,
    checked = checked,
    _box_size = box_size,
    _checkmark_font = checkmark_font,
    _box_area_x = box_area_x or 0,
    _box_area_width = box_area_width or width,
    draw = live._task_checkbox_draw,
  }
end

live._list_bullet_draw = function(_, fragment, x, y, visual_row_height)
  local w = fragment.widget
  local marker_size = w._marker_size
  local bullet_x = x + w._indent_width
    + math.floor((w._marker_control_width - marker_size) / 2)
  local bullet_y = y + math.floor((visual_row_height - marker_size) / 2)
  renderer.draw_rounded_rect(
    bullet_x, bullet_y, marker_size, marker_size,
    marker_size / 2, style.markdown_live_list_marker
  )
end

local function list_bullet_widget(width, height, indent_width, marker_control_width, marker_size)
  return {
    wrapping = "inline", width = width, height = height,
    _indent_width = indent_width,
    _marker_control_width = marker_control_width,
    _marker_size = marker_size,
    draw = live._list_bullet_draw,
  }
end

local function semantic_block_fragments(view, line_text, line, reveal_units)
  local whole_line_reveal = false
  for _, unit in ipairs(reveal_units or {}) do
    if unit.whole_line then whole_line_reveal = true break end
  end
  local fragments, seen = {}, {}
  local callout = callout_runtime.for_line(view, line)
  local reveal_source = whole_line_reveal and not callout
  if reveal_source and not line_text:find("^[ \t]") then return fragments end
  local table_node = table_for_line(view, line)
  if table_node then
    if reveal_source or config.markdown_live_interactive_tables ~= true then return fragments end
    return table_row_fragments(view, table_node, line) or {}
  end
  local semantic_nodes = semantic_line(view, line) or {}
  if callout and callout.current_line_ranges then
    local ranges = callout.current_line_ranges
    local body_font = live_fonts.body(view)
    if whole_line_reveal then
      local accent = callout.palette and callout.palette.accent or style.accent
      local prefix = {
        source_col1 = ranges.quote_prefix_range.col1,
        source_col2 = ranges.quote_prefix_range.col2,
        text = line_text:sub(
          ranges.quote_prefix_range.col1,
          ranges.quote_prefix_range.col2 - 1
        ),
        color = accent,
        semantic_id = callout.semantic_id .. ":revealed-prefix:" .. line,
        callout_semantic_id = callout.semantic_id,
        markdown_callout_content_col = line == callout.line1
          and callout.title_range.col1 or ranges.content_range.col1,
        markdown_callout_line = line,
        markdown_callout_source_reveal = true,
        callout_title_col1 = line == callout.line1
          and callout.title_range.col1 or nil,
        callout_record = callout,
      }
      fragments[#fragments + 1] = prefix
      if line == callout.line1 then
        fragments[#fragments + 1] = {
          source_col1 = callout.marker_range.col1,
          source_col2 = callout.marker_range.col2,
          text = line_text:sub(
            callout.marker_range.col1, callout.marker_range.col2 - 1
          ),
          font = live_fonts.inline_style(view, "strong", body_font),
          color = accent,
          semantic_id = callout.semantic_id .. ":revealed-marker",
          callout_source_marker = true,
        }
        if callout.fold_range then
          fragments[#fragments + 1] = {
            source_col1 = callout.fold_range.col1,
            source_col2 = callout.fold_range.col2,
            text = callout.fold,
            font = live_fonts.inline_style(view, "strong", body_font),
            color = accent,
            semantic_id = callout.semantic_id .. ":revealed-fold",
            callout_source_fold = true,
          }
        end
      end
      seen.quote = true
    else
    local chevron = callout.fold and (
      (function()
        local owner = view.__markdown_live_owner
        local fold = owner and owner.callout_folds
          and owner.callout_folds[callout.semantic_id]
        local collapsed = fold and fold.collapsed or callout.fold == "-"
        return collapsed and callouts.fold_icons.collapsed or callouts.fold_icons.expanded
      end)()
    ) or nil
    local control_text = callout.icon .. (chevron or "")
    local content_width, control_x_offset = callout_runtime.content_inset(
      view, callout, control_text
    )
    local source_col1 = ranges.quote_prefix_range.col1
    local source_col2 = line == callout.line1
      and callout.col2 or ranges.content_range.col1
    local control = {
      source_col1 = source_col1,
      source_col2 = source_col2,
      text = line == callout.line1 and control_text or "",
      font = live_fonts.icon(view),
      width = content_width,
      text_x_offset = control_x_offset,
      color = callout.palette and callout.palette.accent or style.accent,
      semantic_id = callout.semantic_id .. (line == callout.line1 and ":header" or ":prefix:" .. line),
      callout_semantic_id = callout.semantic_id,
      markdown_callout_content_col = source_col2,
      markdown_callout_line = line,
      callout_title_col1 = line == callout.line1 and callout.title_range.col1 or nil,
      callout_record = callout,
    }
    if line == callout.line1 then
      control.callout_type = callout.type
      control.callout_canonical_type = callout.canonical_type
      control.callout_known_type = callout.known_type
      control.callout_icon = callout.icon
    end
    if line == callout.line1 and callout.fold then
      control.cursor = "hand"
      control.on_mouse_pressed = live._callout_fold_on_mouse_pressed
    end
    fragments[#fragments + 1] = control
    if line == callout.line1 and callout.title == "" then
      fragments[#fragments + 1] = {
        source_col1 = callout.col2, source_col2 = callout.col2,
        text = callout.display_type,
        font = live_fonts.inline_style(view, "strong", body_font),
        color = normal_text_color(),
        semantic_id = callout.semantic_id .. ":default-title",
        callout_default_title = true,
      }
    end
    seen.quote = true
    end
  end
  local continuation_indent
  local current_list_marker = list_marker_for_line(view, line) ~= nil
  local continuation_parent
  local leading = line_text:match("^[\t ]*") or ""
  for _, candidate in ipairs(semantic_nodes) do
    local candidate_marker = candidate.attributes and candidate.attributes.list
    if candidate.type == "list_item" and not candidate_marker then
      candidate_marker = list_marker_for_line(view, candidate.source.line1)
    end
    if candidate.type == "list_item"
      and candidate_marker and candidate_marker.line1 < line
      and candidate.source.line1 < line and candidate.source.line2 >= line
      -- A list range can end after the next block's leading spaces.
      -- Those spaces do not make that block a list continuation.
      and (candidate.source.line2 > line or candidate.source.col2 > #leading + 1)
      and (not continuation_parent
        or candidate_marker.line1 > continuation_parent.marker.line1)
    then
      continuation_parent = { node = candidate, marker = candidate_marker }
    end
  end
  if not current_list_marker and continuation_parent then
    local parent_render = view:get_line_render(continuation_parent.marker.line1)
    local target_x
    for _, fragment in ipairs(parent_render and parent_render.fragments or {}) do
      if fragment.markdown_list_content_col then
        target_x = view:get_line_render_col_x_offset(
          parent_render, fragment.markdown_list_content_col
        )
        break
      end
    end
    if target_x then
      local body_font = live_fonts.body(view)
      local source_leading_width = body_font:get_width(
        string.rep(" ", markdown_visual_indent_width(markdown_indent_width(leading)))
      )
      -- Keep unindented lazy continuations at their source margin.
      -- Caret reveal must not change their geometry.
      -- A blank separator has no list content to align. Keep its selection
      -- and caret at the source margin, even between two list items.
      if leading ~= "" and line_text:find("%S") and target_x > source_leading_width then
        continuation_indent = target_x
      end
    end
  end
  -- Source reveal changes the fragments, not the list's text margin.
  if reveal_source then return fragments, continuation_indent end
  for _, node in ipairs(semantic_nodes) do
    local attributes = node.attributes or {}
    if node.type == "link_reference" and attributes.reference_label
      and attributes.reference_destination and node.source.line1 == line
    then
      local label = semantic_range_text_from_buffer(view, attributes.reference_label) or ""
      local normalized_label = normalize_reference_label(label)
      local footnote = normalized_label:sub(1, 1) == "^"
      fragments[#fragments + 1] = {
        source_col1 = attributes.reference_label.col1,
        source_col2 = attributes.reference_label.col2,
        text = label,
        color = footnote and style.markdown_live_footnote
          or style.markdown_live_reference_definition,
        semantic_id = node.id .. ":definition-label",
        reference_definition = not footnote and normalized_label or nil,
        footnote_definition = footnote and normalized_label:sub(2) or nil,
      }
      if not footnote then
        fragments[#fragments + 1] = {
          source_col1 = attributes.reference_destination.col1,
          source_col2 = attributes.reference_destination.col2,
          text = semantic_range_text_from_buffer(view, attributes.reference_destination),
          color = style.markdown_live_link,
          underline = true,
          semantic_id = node.id .. ":definition-destination",
        }
      end
    elseif node.type == "thematic_break" and node.source.line1 == line then
      fragments[#fragments + 1] = live.thematic_break_fragment(
        view, node.source.col1, #line_text + 1, node.id
      )
    elseif node.type == "quote" and not seen.quote then
      local col1, col2 = line_text:find("^%s*>%s*")
      if col1 then
        seen.quote = true
        fragments[#fragments + 1] = live.quote_prefix_fragment(
          view, col1, col2 + 1, node.id
        )
      end
    elseif node.type == "list" or node.type == "list_item" then
      local task = attributes.task_checked or attributes.task_unchecked
      local marker = attributes.list
      local source_checked
      if not task then
        task, source_checked = source_task_marker(line_text, marker)
      end
      local body_font = live_fonts.body(view)
      local checkmark_font = live_fonts.scaled(
        view, style.prose_strong_font,
        math.max(1, math.floor(body_font:get_size() * 0.80))
      )
      local row_height = live_fonts.body_line_height(view)
      local checked = task and attributes.task_checked ~= nil
      if source_checked ~= nil then checked = source_checked end
      local task_semantic_id = task and (node.id .. ":task")
      local task_revealed = task and reveal_unit_matches(
        reveal_units, task_semantic_id, task.col1, task.col2
      )
      local task_raw = task and line_text:sub(task.col1, task.col2 - 1)
      local task_content_col = task and list_item_content_col(line_text, marker, task)
      local list_control_size = math.max(
        math.floor(SCALE * 12), math.floor(body_font:get_height() * 0.84)
      )
      local box_size = task and list_control_size
      local list_extra_gap = math.max(1, math.floor(4 * SCALE))
      local task_source_width = task and math.max(
        body_font:get_width("[ ]"), body_font:get_width("[x]"),
        body_font:get_width("[X]"), box_size + math.floor(SCALE * 2)
      ) + list_extra_gap
      local function toggle_task(_, owner, _, button)
        if button ~= "left" then return false end
        local selection = owner:get_selection_state()
        local source = (owner.buffer.lines[line] or ""):sub(task.col1, task.col2 - 1)
        local currently_checked = source:match("^%[[xX]%]$") ~= nil
        owner:with_selection_state(function()
          owner.buffer:set_selection(line, task.col1, line, task.col2)
          owner.buffer:text_input(currently_checked and "[ ]" or "[x]")
          owner:set_selection_state(selection)
        end)
        return true
      end

      local task_control_in_marker = false
      local marker_key = marker and table.concat({ marker.line1, marker.col1, marker.col2 }, ":")
      if marker and marker.line1 == line
        and list_marker_has_gap(line_text, marker) and not seen[marker_key]
      then
        seen[marker_key] = true
        local captured_raw = line_text:sub(marker.col1, marker.col2 - 1)
        local token_start = captured_raw:find("%S") or 1
        local token_col = marker.col1 + token_start - 1
        local indent = line_text:sub(1, token_col - 1):match("([ \t]*)$") or ""
        local marker_source_col1 = token_col - #indent
        if callout and callout.current_line_ranges then
          local callout_content_col = callout.current_line_ranges.content_range.col1
          if marker_source_col1 < callout_content_col then
            marker_source_col1 = callout_content_col
            indent = line_text:sub(callout_content_col, token_col - 1)
          end
        end
        local raw = line_text:sub(marker_source_col1, marker.col2 - 1)
        local ordered = raw:match("^%s*(%d+[.)])")
        local indent_width = body_font:get_width(
          string.rep(" ", markdown_visual_indent_width(markdown_indent_width(indent)))
        )
        local raw_width = body_font:get_width(raw)
        local marker_gap_width = body_font:get_width(" ") + list_extra_gap
        local marker_control_width = math.max(
          body_font:get_width("-"), list_control_size
        )
        local marker_lane_width = marker_control_width + marker_gap_width
        local marker_width = indent_width + marker_lane_width
        local marker_revealed = reveal_unit_matches(
          reveal_units, node.id, marker.col1, marker.col2
        )
        if (marker_revealed or task_revealed) and task then
          task_control_in_marker = true
          local prefix_raw = line_text:sub(token_col, task.col2 - 1)
          fragments[#fragments + 1] = {
            source_col1 = marker_source_col1,
            source_col2 = task_content_col,
            text_source_col1 = token_col,
            text_source_col2 = task.col2,
            text = prefix_raw,
            width = math.max(
              marker_width,
              indent_width + body_font:get_width(prefix_raw .. " ")
            ),
            text_x_offset = indent_width,
            color = style.markdown_live_list_marker,
            semantic_id = task_semantic_id,
            markdown_task_source_marker = true,
            unordered_list_source_marker = not ordered or nil,
            ordered_list_source_marker = ordered and true or nil,
            suppress_bracketmatch = true,
            markdown_list_content_col = task_content_col,
          }
        elseif ordered then
          local display_marker = ordered_list_display_marker(view, line, ordered)
          marker_width = math.max(
            marker_width, indent_width + body_font:get_width(display_marker .. " ")
          )
          if marker_revealed then
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1, source_col2 = marker.col2,
              text = raw, width = marker_width,
              color = style.markdown_live_list_marker,
              semantic_id = node.id .. ":marker",
              ordered_list_source_marker = true,
              markdown_list_content_col = list_item_content_col(line_text, marker, nil),
            }
          else
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1, source_col2 = marker.col2,
              text = display_marker, width = marker_width,
              text_x_offset = indent_width,
              color = style.markdown_live_list_marker,
              semantic_id = node.id .. ":marker",
              ordered_list_marker = true,
              markdown_list_content_col = list_item_content_col(line_text, marker, nil),
            }
          end
        else
          local marker_size = math.max(2, math.floor(body_font:get_height() * 0.24))
          if marker_revealed then
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1, source_col2 = marker.col2,
              text = raw, width = marker_width,
              text_x_offset = math.max(0, (marker_width - raw_width) / 2),
              color = style.markdown_live_list_marker,
              semantic_id = node.id .. ":marker",
              unordered_list_source_marker = true,
            }
          elseif task and task_revealed then
            task_control_in_marker = true
            local source_x_offset = indent_width
              + math.floor((marker_control_width - box_size) / 2)
            local source_width = body_font:get_width(task_raw .. " ")
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1,
              source_col2 = task_content_col,
              text_source_col1 = task.col1,
              text_source_col2 = task.col2,
              text = task_raw,
              width = math.max(marker_width, source_x_offset + source_width),
              text_x_offset = source_x_offset,
              color = style.markdown_live_list_marker,
              semantic_id = task_semantic_id,
              markdown_task_source_marker = true,
              suppress_bracketmatch = true,
              markdown_list_content_col = task_content_col,
            }
          elseif task then
            task_control_in_marker = true
            local checkbox_widget = task_checkbox_widget(
              marker_width, row_height, box_size, checked,
              checkmark_font, indent_width, marker_control_width
            )
            checkbox_widget.on_mouse_pressed = toggle_task
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1, source_col2 = task_content_col,
              text = "", width = marker_width,
              color = checked and style.markdown_live_task_checked
                or style.markdown_live_task_unchecked,
              semantic_id = task_semantic_id,
              markdown_task_checkbox = true, checked = checked,
              suppress_bracketmatch = true,
              markdown_list_content_col = task_content_col,
              draw_x_offset = indent_width
                + math.floor((marker_control_width - box_size) / 2),
              hit_width = box_size,
              widget = checkbox_widget,
            }
          else
            fragments[#fragments + 1] = {
              source_col1 = marker_source_col1, source_col2 = marker.col2,
              text = "", width = marker_width,
              color = style.markdown_live_list_marker,
              semantic_id = node.id .. ":marker",
            }
          end
          if not task then
            local fragment = fragments[#fragments]
            fragment.markdown_list_content_col = list_item_content_col(
              line_text, marker, nil
            )
            if not marker_revealed then
              fragment.unordered_list_marker = true
              fragment.widget = list_bullet_widget(
                marker_width, row_height, indent_width,
                marker_control_width, marker_size
              )
            end
          end
        end
      end
      if task and task.line1 == line then
        if task_control_in_marker then
          fragments[#fragments + 1] = {
            source_col1 = task.col1, source_col2 = task_content_col,
            text = "", width = 0, semantic_id = task_semantic_id,
            markdown_list_content_col = task_content_col,
          }
        elseif task_revealed then
          fragments[#fragments + 1] = {
            source_col1 = task.col1, source_col2 = task_content_col,
            text_source_col1 = task.col1, text_source_col2 = task.col2,
            text = task_raw, width = task_source_width,
            text_x_offset = math.max(
              0, (task_source_width - list_extra_gap
                - body_font:get_width(task_raw)) / 2
            ),
            color = style.markdown_live_list_marker,
            semantic_id = task_semantic_id,
            markdown_task_source_marker = true,
            suppress_bracketmatch = true,
            markdown_list_content_col = task_content_col,
          }
        else
          local checkbox_widget = task_checkbox_widget(
            task_source_width, row_height, box_size, checked, checkmark_font,
            0, task_source_width - list_extra_gap
          )
          checkbox_widget.on_mouse_pressed = toggle_task
          fragments[#fragments + 1] = {
            source_col1 = task.col1, source_col2 = task_content_col,
            text = "", width = task_source_width,
            color = checked and style.markdown_live_task_checked
              or style.markdown_live_task_unchecked,
            semantic_id = task_semantic_id,
            markdown_task_checkbox = true, checked = checked,
            suppress_bracketmatch = true,
            markdown_list_content_col = task_content_col,
            draw_x_offset = math.floor(
              (task_source_width - list_extra_gap - box_size) / 2
            ),
            hit_width = box_size,
            widget = checkbox_widget,
          }
        end
      end
    end
  end
  return fragments, continuation_indent
end

local function inline_fragments(line_text, line, view, reveal_units, mask)
  local fragments, occupied = {}, {}
  local band, LM = live._band, live._LM
  local continuation_indent
  if not mask or band(mask, live._LM_BLOCK_FRAG) ~= 0 or live._maybe_list_prefix(line_text) then
    local block_fragments
    block_fragments, continuation_indent = semantic_block_fragments(
      view, line_text, line, reveal_units
    )
    for _, fragment in ipairs(block_fragments) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, LM.LINK) ~= 0 or view.markdown_path_links or line_text:find("[", 1, true) then
    for _, fragment in ipairs(semantic_link_fragments(view, line_text, line, reveal_units)) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, LM.MATH) ~= 0 then
    for _, fragment in ipairs(semantic_math_fragments(view, line_text, line, reveal_units)) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, LM.HARD_BREAK) ~= 0 then
    for _, fragment in ipairs(semantic_break_fragments(view, line_text, line, reveal_units)) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, live._LM_FOOTNOTE_OR_FMT) ~= 0 then
    for _, fragment in ipairs(semantic_footnote_fragments(view, line_text, line, reveal_units)) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, LM.TAG) ~= 0 then
    for _, fragment in ipairs(semantic_tag_fragments(view, line_text, line, reveal_units)) do
      add_fragment(fragments, occupied, fragment)
    end
  end
  if not mask or band(mask, live._LM_FMT_OR_CMT) ~= 0 then
    for _, fragment in ipairs(semantic_formatting_fragments(view, line_text, line, reveal_units)) do
      add_fragment_around(fragments, occupied, fragment, line_text)
    end
  end
  if #fragments > 1 then
    table.sort(fragments, live._compare_fragments)
  end
  return fragments, continuation_indent
end

local function prose_render_line(view, line_text, render_line)
  local font = live_fonts.body(view)
  render_line.markdown_typography_generation = render_line.markdown_typography_generation
    or provider_generation_state(view).typography_generation
  for _, fragment in ipairs(render_line.fragments or {}) do
    if fragment.background_under_selection then
      render_line.under_selection_backgrounds = true
      break
    end
  end
  render_line.text_row_height = render_line.text_row_height
    or live_fonts.body_line_height(view)
  render_line.caret_height = render_line.caret_height or render_line.text_row_height
  local fragments, cursor = {}, 1
  local source_fragments = render_line.fragments or {}
  local leading = line_text:match("^[ \t]+") or ""
  -- Edits can retain several plain fragments across a new indent prefix.
  -- Replace only that source prefix; keep the following styled fragments.
  if leading ~= "" and not render_line.raw_passthrough then
    local prefix_end, index, next_col = #leading + 1, 1, 1
    while next_col < prefix_end do
      local fragment = source_fragments[index]
      local col2 = fragment and fragment.source_col2
      if not fragment or fragment.source_col1 ~= next_col
        or not col2 or col2 <= next_col
        or fragment.text ~= line_text:sub(next_col, col2 - 1)
        or fragment.hidden or fragment.widget or fragment.text_x_offset
        or fragment.text_source_col1 or fragment.markdown_list_content_col
        or fragment.markdown_callout_content_col
        or fragment.width and col2 > prefix_end
      then break end
      next_col = math.min(col2, prefix_end)
      if col2 <= prefix_end then index = index + 1 end
    end
    if next_col == prefix_end then
      local rest = {}
      local partial = source_fragments[index]
      if partial and partial.source_col1 < prefix_end then
        local suffix = {}
        for key, value in pairs(partial) do suffix[key] = value end
        suffix.source_col1 = prefix_end
        suffix.text = partial.text:sub(prefix_end - partial.source_col1 + 1)
        rest[#rest + 1] = suffix
        index = index + 1
      end
      for remaining = index, #source_fragments do
        rest[#rest + 1] = source_fragments[remaining]
      end
      source_fragments = rest
    end
  end
  local function append_source_text(from, to)
    if from >= to then return end
    if from == 1 then
      local leading = (line_text:match("^[ \t]+") or ""):sub(1, to - 1)
      if leading ~= "" then
        render_line.continuation_indent_col = #leading + 1
      end
      local previous_width, source_width = 0, 0
      local indent_width = render_line.markdown_list_indent_width
      local total = indent_width and markdown_visual_indent_width(markdown_indent_width(leading))
      for col = 1, #leading do
        local char = leading:sub(col, col)
        source_width = char == "\t"
          and source_width + 4 - source_width % 4 or source_width + 1
        local visual_width = markdown_visual_indent_width(source_width)
        -- Keep each source column addressable for caret and wrap mapping.
        fragments[#fragments + 1] = {
          source_col1 = col, source_col2 = col + 1,
          text = char, font = font,
          width = indent_width and indent_width * (visual_width - previous_width) / total
            or font:get_width(string.rep(" ", visual_width - previous_width)),
        }
        previous_width = visual_width
      end
      from = from + #leading
    end
    if from < to then
      fragments[#fragments + 1] = {
        source_col1 = from, source_col2 = to,
        text = line_text:sub(from, to - 1), font = font,
      }
    end
  end
  for _, fragment in ipairs(source_fragments) do
    local col1 = math.max(1, fragment.source_col1 or cursor)
    local col2 = math.max(col1, fragment.source_col2 or col1)
    if col1 > cursor then
      append_source_text(cursor, col1)
    end
    if not fragment.font then fragment.font = font end
    fragments[#fragments + 1] = fragment
    if fragment.markdown_list_content_col then
      render_line.continuation_indent_col = fragment.markdown_list_content_col
      render_line.continuation_indent_font = font
    end
    if fragment.markdown_callout_content_col then
      render_line.continuation_indent_col = fragment.markdown_callout_content_col
      render_line.continuation_indent_font = font
      render_line.callout_record = fragment.callout_record
      render_line.callout_semantic_id = fragment.callout_semantic_id
      render_line.callout_line = fragment.markdown_callout_line
      if fragment.markdown_callout_source_reveal then
        render_line.callout_source_reveal = true
      end
      if fragment.callout_title_col1 then
        render_line.callout_title_col1 = fragment.callout_title_col1
      end
    end
    cursor = math.max(cursor, col2)
  end
  if cursor <= #line_text then
    append_source_text(cursor, #line_text + 1)
  elseif #fragments == 0 then
    fragments[1] = {
      source_col1 = 1, source_col2 = 1, text = "", font = font,
    }
  end
  if not render_line.continuation_indent_font then
    for _, fragment in ipairs(fragments) do
      if not fragment.hidden and fragment.font then
        render_line.continuation_indent_font = fragment.font
        break
      end
    end
    render_line.continuation_indent_font = render_line.continuation_indent_font
      or font
  end
  render_line.source_text = line_text
  render_line.fragments = fragments
  local callout = render_line.callout_record
  if callout then
    if render_line.callout_source_reveal then
      local _, source_x_offset = callout_runtime.content_inset(
        view, callout, ""
      )
      render_line.x_offset = source_x_offset
    end
    if render_line.callout_title_col1 then
      local title_font = live_fonts.inline_style(view, "strong", font)
      for _, fragment in ipairs(fragments) do
        if not fragment.widget and not fragment.callout_type
          and (fragment.source_col2 or 1) > render_line.callout_title_col1
          and fragment.font == font
        then
          fragment.font = title_font
        end
      end
    end
    -- The card pads the top of its first row and the bottom of its last row.
    local padding_y = math.max(2, math.floor(6 * SCALE))
    local owner = view.__markdown_live_owner
    local fold = owner and owner.callout_folds
      and owner.callout_folds[callout.semantic_id]
    local effective_last = fold and fold.collapsed and callout.line1 or callout.line2
    local current_line = render_line.callout_line
    if current_line == callout.line1 then
      render_line.first_row_content_y_offset = padding_y
    end
    if current_line == effective_last then
      render_line.final_row_padding = padding_y
    end
    render_line.wrap_right_inset = callout_runtime.padding_x()
  end
  return render_line
end

local function set_render_line_task_completion(render_line, checked, content_col)
  if not (render_line and content_col) then return render_line end
  render_line.markdown_task_checked = checked == true
  render_line.markdown_task_content_col = content_col
  for _, fragment in ipairs(render_line.fragments or {}) do
    local col2 = fragment.source_col2 or fragment.source_col1 or 1
    if col2 > content_col and not fragment.widget and fragment.text ~= nil then
      if not fragment.markdown_task_base_style_saved then
        fragment.markdown_task_base_style_saved = true
        fragment.markdown_task_base_color = fragment.color
        fragment.markdown_task_base_strikethrough = fragment.strikethrough
      end
      if checked then
        fragment.color = style.markdown_live_task_completed_text
        fragment.strikethrough = true
      else
        fragment.color = fragment.markdown_task_base_color
        fragment.strikethrough = fragment.markdown_task_base_strikethrough
      end
    end
  end
  return render_line
end

local function apply_task_completion_presentation(view, line_text, line, render_line)
  local task, node, source_checked = task_marker_for_line(view, line)
  if not (task and node) then return render_line end
  local attributes = node.attributes or {}
  local content_col = list_item_content_col(line_text, attributes.list, task)
  local checked = source_checked
  if checked == nil then checked = attributes.task_checked ~= nil end
  set_render_line_task_completion(
    render_line, checked, content_col
  )
  if content_col == task.col2 and task.col2 == #line_text + 1 then
    render_line.markdown_task_implicit_gap = true
    render_line.on_text_input = function(owner, input)
      local line1, col1, line2, col2 = owner.buffer:get_selection()
      if line1 ~= line or line2 ~= line
        or col1 ~= task.col2 or col2 ~= task.col2
      then
        return false
      end
      owner.buffer:text_input(input:match("^[\t ]") and input or " " .. input)
      return true
    end
  end
  return render_line
end

local function layout_inline_image_rows(view, line_text, render_line)
  local blocks = {}
  for _, fragment in ipairs(render_line.fragments or {}) do
    if fragment.image_block and fragment.widget then blocks[#blocks + 1] = fragment end
  end
  if #blocks == 0 then return render_line end
  table.sort(blocks, function(a, b)
    return (a.image_block_col1 or 1) < (b.image_block_col1 or 1)
  end)

  local body_height = live_fonts.body_line_height(view)
  local wrap_width = image_available_width(view)
  local wrap_mode = config.plugins.linewrapping.mode
  -- Use the rendered text indent, including the space for a list marker.
  local indent_col = render_line.continuation_indent_col
  local indent = indent_col and indent_col > 1
    and view:get_line_render_col_x_offset(render_line, indent_col) or render_line.x_offset or 0
  local rows, y, segment_start = {}, 0, 1
  local function append_text_rows(col1, col2, highlight_full_layout)
    -- Retained image ranges can outlive their source during an edit.
    -- Never scan past the text: an empty character cannot advance the loop.
    col1 = math.max(1, col1)
    col2 = math.min(#line_text + 1, col2)
    if col2 <= col1 then return end
    -- Segments are scanned in increasing column order, so a cursor keeps the
    -- scan linear. Runs with a constant x offset, such as an embedded image's
    -- data URI behind its label, are skipped rather than scanned.
    local rendered_x, constant_x_until = view:get_line_render_col_x_cursor(render_line)
    local row_start, col, last_space = col1, col1, nil
    local row_start_x = rendered_x(col1)
    local last_space_next_x
    local function append_row(row_end)
      if row_end <= row_start then return end
      rows[#rows + 1] = {
        source_col1 = row_start,
        source_col2 = row_end,
        y_offset = y,
        height = body_height,
        highlight_full_layout = highlight_full_layout or nil,
      }
      y = y + body_height
      row_start = row_end
    end
    local col_x = row_start_x
    while col < col2 do
      local stop = math.min(constant_x_until(col), col2)
      while stop > col and (line_text:byte(stop) or 0) >= 0x80
        and line_text:byte(stop) < 0xc0
      do
        stop = stop - 1
      end
      if stop > col and (wrap_width == math.huge or col_x - row_start_x <= wrap_width) then
        local space = line_text:find(" ", col, true)
        while space and space < stop do
          last_space, last_space_next_x = space, col_x
          space = line_text:find(" ", space + 1, true)
        end
        rendered_x(stop)
        col = stop
      else
        local char = line_text:match("^[%z\1-\127\194-\244][\128-\191]*", col)
          or line_text:sub(col, col)
        local next_col = col + #char
        local next_x = rendered_x(next_col)
        if char == " " then last_space, last_space_next_x = col, next_x end
        local row_width = next_x - row_start_x
        if wrap_width ~= math.huge and row_width > wrap_width and col > row_start then
          local split, split_x = col, col_x
          if wrap_mode == "word" and last_space and last_space >= row_start then
            split, split_x = last_space + 1, last_space_next_x
          end
          append_row(split)
          row_start_x = split_x
          if last_space and last_space < row_start then last_space = nil end
        end
        col, col_x = next_col, next_x
      end
    end
    append_row(col2)
  end

  for block_index, block in ipairs(blocks) do
    local block_col1 = block.image_block_col1 or block.source_col1 or segment_start
    local block_col2 = block.image_block_col2 or block.source_col2 or block_col1
    local top_end = block.image_block_active and block_col2 or block_col1
    append_text_rows(segment_start, top_end, block_index == 1 and segment_start == 1)
    if block.image_block_active and rows[#rows]
    and rows[#rows].source_col2 == top_end then
      rows[#rows].end_inclusive = true
    end

    block.layout_x = indent + block.widget.width <= wrap_width and indent or 0
    block.draw_x_offset = 0
    block.draw_y_offset = y + (block.widget.padding or 0)
    y = y + block.widget.height
    segment_start = block_col2
  end

  if segment_start <= #line_text then
    append_text_rows(segment_start, #line_text + 1, false)
    if rows[#rows] and rows[#rows].source_col2 == #line_text + 1 then
      rows[#rows].end_inclusive = true
    end
  end

  render_line.position_rows = rows
  render_line.layout_height = math.max(body_height, y)
  for _, row in ipairs(rows) do
    row.highlight_y_offset = row.y_offset
    row.highlight_height = row.height
  end
  for _, row in ipairs(rows) do
    if row.highlight_full_layout then
      row.highlight_y_offset = 0
      row.highlight_height = render_line.layout_height
    end
  end
  -- Measuring the text segments above populates Editor's normalized-fragment
  -- cache before the image's final block offsets are assigned. Rebuild those
  -- copies so drawing and hit testing use the positioned image rather than
  -- vertically centering it across the whole multi-row layout.
  view:invalidate_line_render_fragment_normalization(render_line)
  render_line.disable_wrapping = true
  return render_line
end

local function clone_render_line(render_line)
  local clone = {}
  for key, value in pairs(render_line or {}) do clone[key] = value end
  -- A caller can change the copy, so it claims no geometry of its own.
  clone.layout_source = nil
  clone.on_mouse_selection = nil
  clone.on_text_input = nil
  clone.on_ime_text_editing = nil
  clone.on_table_source_changed = nil
  clone.on_table_structure_changed = nil
  clone.fragments = {}
  for _, fragment in ipairs(render_line and render_line.fragments or {}) do
    local copy = {}
    for key, value in pairs(fragment) do copy[key] = value end
    copy.on_mouse_pressed = nil
    if copy.widget then
      local widget = {}
      for key, value in pairs(copy.widget) do widget[key] = value end
      widget.on_mouse_pressed = nil
      copy.widget = widget
    end
    clone.fragments[#clone.fragments + 1] = copy
  end
  clone.hit_test_fragments = nil
  return clone
end

local function line_in_semantic_math(view, line)
  local nodes = semantic_line(view, line) or {}
  for _, node in ipairs(nodes) do
    if node.type == "math"
      and line >= node.source.line1 and line <= node.source.line2
      and not semantic_math_overlaps_link_destination(
        node, nodes, view.buffer.lines[line] or "", line
      )
    then
      return true
    end
  end
  return false
end

local function render_line_metric_height(view, render_line)
  local height = render_line and render_line.text_row_height
    or live_fonts.body_line_height(view)
  for _, fragment in ipairs(render_line and render_line.fragments or {}) do
    if not render_line.text_row_height and fragment.font then
      height = math.max(
        height, math.floor(fragment.font:get_height() * config.line_height)
      )
    end
    if fragment.widget and fragment.widget.height then
      height = math.max(height, fragment.widget.height)
    end
  end
  return height
end

local function apply_inline_edit_to_render(render_line, current_text, edit)
  -- Columns describe one captured line only. Multiline removals need the
  -- structural projection, even when both endpoint columns are equal.
  -- The replacement may contain newlines; split_pending_render handles them.
  if edit.line1 ~= edit.line2 then return nil end
  local start_col, end_col = edit.col1, edit.col2
  local replacement = edit.text or ""
  if not start_col or not end_col or start_col < 1
    or start_col > end_col or end_col > #current_text + 1
  then
    return nil
  end
  if current_text == "" and #(render_line.fragments or {}) == 0 then
    render_line.fragments = {
      { source_col1 = 1, source_col2 = 1, text = "" },
    }
  end

  local owner_index
  for i, fragment in ipairs(render_line.fragments or {}) do
    local col1 = fragment.source_col1 or 1
    local col2 = fragment.source_col2 or col1
    local contains
    if start_col == end_col then
      contains = col1 <= start_col and start_col < col2
      if not contains and start_col == #current_text + 1 and col2 == start_col then
        contains = i == #render_line.fragments
      end
    else
      contains = col1 <= start_col and end_col <= col2
    end
    if contains then owner_index = i break end
  end
  -- Text typed against a link's syntax marker belongs to the text before it.
  -- The parser publishes it there, so the pending frame must keep its style.
  if owner_index and owner_index > 1 and start_col == end_col then
    local owner = render_line.fragments[owner_index]
    local previous = render_line.fragments[owner_index - 1]
    if owner.markdown_link_syntax and (owner.source_col1 or 1) == start_col
      and previous.source_col2 == start_col
      and not (previous.hidden or previous.widget or previous.width
        or previous.text_x_offset)
    then
      owner_index = owner_index - 1
    end
  end
  local owner = owner_index and render_line.fragments[owner_index]
  if owner and owner.markdown_task_checkbox
    and replacement:match("^%[[ xX]%]$")
  then
    local delta = #replacement - (end_col - start_col)
    local updated_text = current_text:sub(1, start_col - 1)
      .. replacement .. current_text:sub(end_col)
    owner.checked = replacement:match("^%[[xX]%]$") ~= nil
    owner.color = owner.checked and style.markdown_live_task_checked
      or style.markdown_live_task_unchecked
    if owner.widget then
      local widget = {}
      for key, value in pairs(owner.widget) do widget[key] = value end
      widget.checked = owner.checked
      owner.widget = widget
    end
    owner.source_col2 = (owner.source_col2 or owner.source_col1 or 1) + delta
    for i = owner_index + 1, #render_line.fragments do
      local fragment = render_line.fragments[i]
      fragment.source_col1 = (fragment.source_col1 or 1) + delta
      fragment.source_col2 = (fragment.source_col2 or fragment.source_col1) + delta
    end
    render_line.source_text = updated_text
    render_line.markdown_pending_provenance = "active-source-reveal"
    set_render_line_task_completion(
      render_line, owner.checked, render_line.markdown_task_content_col
    )
    return updated_text
  end
  -- An edit in the source of a collapsed image, such as a new size from its
  -- resize corner, keeps the image until the parser publishes the edit.
  local image_owner = owner and (owner.image_attachment_link
    or owner.widget and owner.widget.type == "image")
  if (owner and owner.hidden and owner.markdown_comment) or image_owner then
    local delta = #replacement - (end_col - start_col)
    owner.source_col2 = (owner.source_col2 or owner.source_col1 or 1) + delta
    for i = owner_index + 1, #render_line.fragments do
      local fragment = render_line.fragments[i]
      fragment.source_col1 = (fragment.source_col1 or 1) + delta
      fragment.source_col2 = (fragment.source_col2 or fragment.source_col1) + delta
      if fragment.image_block_col2 then
        fragment.image_block_col2 = fragment.image_block_col2 + delta
      end
    end
    current_text = current_text:sub(1, start_col - 1)
      .. replacement .. current_text:sub(end_col)
    render_line.source_text = current_text
    render_line.markdown_pending_provenance = "retained"
    return current_text
  end
  if owner and owner.hidden and owner.markdown_reveal_col1
    and start_col == end_col and start_col == #current_text + 1
  then
    -- Text after a closing delimiter belongs outside the hidden source span.
    render_line.fragments[#render_line.fragments + 1] = {
      source_col1 = start_col, source_col2 = start_col + #replacement,
      text = replacement, font = owner.font, color = normal_text_color(),
    }
    render_line.source_text = current_text .. replacement
    render_line.markdown_pending_provenance = "active-source-reveal"
    return render_line.source_text
  end
  if not owner or owner.hidden or owner.widget or owner.width or owner.text_x_offset then return nil end
  local owner_col1 = owner.source_col1 or 1
  local owner_col2 = owner.source_col2 or owner_col1
  local old_span = current_text:sub(owner_col1, owner_col2 - 1)
  if owner.text ~= old_span then return nil end

  local delta = #replacement - (end_col - start_col)
  owner.text = old_span:sub(1, start_col - owner_col1)
    .. replacement .. old_span:sub(end_col - owner_col1 + 1)
  owner.source_col2 = owner_col2 + delta
  for i = owner_index + 1, #render_line.fragments do
    local fragment = render_line.fragments[i]
    local col1 = fragment.source_col1 or 1
    local col2 = fragment.source_col2 or col1
    fragment.source_col1 = col1 + delta
    fragment.source_col2 = col2 + delta
    -- Wrapping and drawing use the label range, not only the full link range.
    -- Move both ranges together while the parser processes the edit.
    if fragment.text_source_col1 then fragment.text_source_col1 = fragment.text_source_col1 + delta end
    if fragment.text_source_col2 then fragment.text_source_col2 = fragment.text_source_col2 + delta end
  end
  for _, fragment in ipairs(render_line.fragments) do
    if fragment.markdown_reveal_col1 then
      if fragment.markdown_reveal_col1 >= end_col then
        fragment.markdown_reveal_col1 = fragment.markdown_reveal_col1 + delta
      end
      if fragment.markdown_reveal_col2 >= end_col then
        fragment.markdown_reveal_col2 = fragment.markdown_reveal_col2 + delta
      end
    end
    -- Image rows split the line at these columns. Text typed at the end
    -- of the image source stays outside that source.
    if fragment.image_block_col1 and fragment.image_block_col1 >= end_col then
      fragment.image_block_col1 = fragment.image_block_col1 + delta
    end
    if fragment.image_block_col2 and fragment.image_block_col2 >= end_col
      and fragment.image_block_col2 > start_col
    then
      fragment.image_block_col2 = fragment.image_block_col2 + delta
    end
  end
  current_text = current_text:sub(1, start_col - 1)
    .. replacement .. current_text:sub(end_col)
  render_line.source_text = current_text
  render_line.markdown_pending_provenance = "active-source-reveal"
  return current_text
end

function edit_visual_projection.source_list_prefix(text)
  local indent, token, spaces, body = text:match(
    "^([\t ]*)([-%*%+])([\t ]+)(.*)$"
  )
  local ordered
  if not indent then
    local number, delimiter
    indent, number, delimiter, spaces, body = text:match(
      "^([\t ]*)(%d+)([.)])([\t ]+)(.*)$"
    )
    if not indent then return nil end
    token = number .. delimiter
    ordered = true
  end

  local marker_content_col = #indent + #token + #spaces + 1
  local task_state, task_spaces, task_body = body:match(
    "^%[([ xX])%]([\t ]*)(.*)$"
  )
  local task
  local content_col = marker_content_col
  if task_state then
    task = true
    content_col = marker_content_col + 3 + #task_spaces
    body = task_body
  end
  return {
    indent = indent,
    token = token,
    ordered = ordered == true,
    marker_content_col = marker_content_col,
    task = task,
    checked = task_state == "x" or task_state == "X",
    task_state = task_state,
    content_col = content_col,
    body = body,
  }
end

-- Show list-shaped source as an item even when Markdown treats it as prose
-- or indented code. Explicit raw blocks keep their source presentation.
function edit_visual_projection.preview_list_item_for_line(view, line, text)
  local prefix = edit_visual_projection.source_list_prefix(text)
  if not prefix then return nil end
  local raw = raw_block_for_line(view, line)
  if raw and raw.type ~= "code_indented" then return nil end
  local owner = view.__markdown_live_owner
  if owner and owner.fence_service and owner.fence_service:contains_line(line)
    or line_in_semantic_comment(view, line)
    or line_in_semantic_math(view, line)
  then
    return nil
  end
  return prefix
end

function edit_visual_projection.empty_list_prefix_transition(previous_text, current_text)
  local current = edit_visual_projection.source_list_prefix(current_text)
  if not current or current.body ~= "" then return false end
  local previous = edit_visual_projection.source_list_prefix(previous_text or "")
  if previous and previous.body ~= "" then return false end
  return not previous
    or previous.indent ~= current.indent
    or previous.token ~= current.token
    or previous.task_state ~= current.task_state
end

function edit_visual_projection.is_list_prefix_fragment(fragment)
  return fragment.markdown_task_checkbox
    or fragment.markdown_task_source_marker
    or fragment.unordered_list_marker
    or fragment.unordered_list_source_marker
    or fragment.ordered_list_marker
    or fragment.ordered_list_source_marker
end

function edit_visual_projection.has_list_prefix(render)
  for _, fragment in ipairs(render and render.fragments or {}) do
    if edit_visual_projection.is_list_prefix_fragment(fragment) then return true end
  end
  return false
end

function edit_visual_projection.selection_reveals_list_prefix(
  state, line, content_col, inclusive_right_edge
)
  for index = 1, #(state and state.selections or {}), 4 do
    local line1, col1 = state.selections[index], state.selections[index + 1]
    local line2, col2 = state.selections[index + 2], state.selections[index + 3]
    if line1 and col1 and line2 and col2 then
      line1, col1, line2, col2 = ordered_selection(line1, col1, line2, col2)
      if line >= line1 and line <= line2 then
        if line1 == line2 and col1 == col2 then
          if col1 >= 1 and (col1 < content_col
            or inclusive_right_edge and col1 == content_col)
          then
            return true
          end
        elseif line1 == line2 then
          if col1 < content_col and col2 > 1 then return true end
        end
      end
    end
  end
  return false
end

function edit_visual_projection.selection_reveals_line(state, line)
  for index = 1, #(state and state.selections or {}), 4 do
    local line1 = state.selections[index]
    local line2 = state.selections[index + 2]
    if line1 and line2 and line >= math.min(line1, line2)
      and line <= math.max(line1, line2)
    then
      return true
    end
  end
  return false
end

-- List prefixes are source-local and have stable presentation rules. Keep
-- that presentation while the semantic worker processes an edit instead of
-- replacing the complete row with raw Markdown source.
local raw_pending_source_render

function edit_visual_projection.pending_list_render(
  view, line, previous, current_text, selection_state
)
  local parsed = edit_visual_projection.source_list_prefix(current_text)
  if not parsed then return nil end
  local allow_list_reindent = previous and previous.markdown_allow_list_reindent

  local old_prefix = previous and edit_visual_projection.source_list_prefix(
    previous.source_text or ""
  )
  -- Callers retain semantic raw blocks before this builder runs.
  -- A raw prefix does not identify a raw block.
  -- An empty item needs its bullet when its first body character arrives.
  -- An empty marker can change meaning when its indentation changes.  In
  -- particular, `- test` followed by an indented `- ` can be a setext
  -- heading, not a nested list item.  Do not invent a list presentation for
  -- that transition.  A non-empty body will be checked by the semantic model
  -- soon; an empty body must stay conservative until then.
  local empty_list_reindent = allow_list_reindent and old_prefix
    and #old_prefix.indent > #parsed.indent
  if not empty_list_reindent and edit_visual_projection.empty_list_prefix_transition(
    previous and previous.source_text or nil, current_text
  ) then
    return nil
  end

  local body_font = live_fonts.body(view)
  local row_height = live_fonts.body_line_height(view)
  local indent_width = body_font:get_width(string.rep(
    " ", markdown_visual_indent_width(markdown_indent_width(parsed.indent))
  ))
  local control_size = math.max(
    math.floor(SCALE * 12), math.floor(body_font:get_height() * 0.84)
  )
  local marker_control_width = math.max(body_font:get_width("-"), control_size)
  local list_extra_gap = math.max(1, math.floor(4 * SCALE))
  local marker_gap_width = body_font:get_width(" ") + list_extra_gap
  local marker_width = indent_width + math.max(
    marker_control_width + marker_gap_width,
    parsed.ordered and body_font:get_width(parsed.token .. " ") or 0
  )
  local previous_revealed = false
  for _, fragment in ipairs(previous and previous.fragments or {}) do
    if fragment.markdown_task_source_marker
      or fragment.unordered_list_source_marker
      or fragment.ordered_list_source_marker
    then
      previous_revealed = true
      break
    end
  end
  -- A preview item's previous row is rebuilt from its current source, so the
  -- task prefix before the edit comes from the row's pre-edit source.
  local prior_prefix = old_prefix
  if previous and previous.prior_source_text then
    prior_prefix = edit_visual_projection.source_list_prefix(previous.prior_source_text)
  end
  local task_prefix_will_reveal = parsed.task and prior_prefix and prior_prefix.task
    and prior_prefix.indent ~= parsed.indent
    and edit_visual_projection.selection_reveals_list_prefix(
      selection_state, line, parsed.content_col
    )
  -- List commands can update source before they restore the body caret. Keep
  -- the prior task presentation instead of revealing that transient caret.
  local stable_task_prefix = parsed.task and prior_prefix and prior_prefix.task
    and prior_prefix.indent == parsed.indent
    and prior_prefix.token == parsed.token
    and prior_prefix.task_state == parsed.task_state
  local reveal = previous_revealed or (not parsed.task or stable_task_prefix)
    and edit_visual_projection.selection_reveals_list_prefix(
      selection_state, line, parsed.content_col
    )
  local render = clone_render_line(previous or {})
  render.source_text = current_text
  render.prior_source_text = nil
  render.x_offset = nil
  render.continuation_indent_col = parsed.content_col
  render.continuation_indent_font = body_font
  render.markdown_allow_list_reindent = nil
  render.markdown_pending_provenance = "retained-list-presentation"
  render.position_rows = nil
  render.layout_height = nil
  render.fragments = {}

  local function add(fragment)
    render.fragments[#render.fragments + 1] = fragment
    return fragment
  end

  if reveal then
    local prefix = current_text:sub(1, parsed.content_col - 1)
    local visible_prefix = parsed.task and prefix:gsub("[\t ]+$", "") or prefix
    add {
      source_col1 = 1,
      source_col2 = parsed.content_col,
      text = visible_prefix,
      width = math.max(marker_width, body_font:get_width(prefix)),
      text_x_offset = indent_width,
      color = style.markdown_live_list_marker,
      markdown_task_source_marker = parsed.task or nil,
      ordered_list_source_marker = parsed.ordered and not parsed.task or nil,
      unordered_list_source_marker = not parsed.ordered and not parsed.task or nil,
      markdown_list_content_col = parsed.content_col,
      suppress_bracketmatch = parsed.task or nil,
    }
  else
    if parsed.ordered then
      add {
        source_col1 = 1,
        source_col2 = parsed.marker_content_col,
        text = parsed.token,
        width = marker_width,
        text_x_offset = indent_width,
        color = style.markdown_live_list_marker,
        ordered_list_marker = true,
        markdown_list_content_col = parsed.content_col,
      }
    end

    if parsed.task then
      local checkbox_width = parsed.ordered and math.max(
        body_font:get_width("[ ]"), body_font:get_width("[x]"),
        body_font:get_width("[X]"), control_size + math.floor(SCALE * 2)
      ) + list_extra_gap or marker_width
      if task_prefix_will_reveal then
        local source_width = body_font:get_width(
          current_text:sub(1, parsed.content_col - 1)
        )
        checkbox_width = math.max(
          checkbox_width, source_width - (parsed.ordered and marker_width or 0)
        )
      end
      local box_area_x = parsed.ordered and 0 or indent_width
      local box_area_width = parsed.ordered
        and checkbox_width - list_extra_gap or marker_control_width
      local checkmark_font = live_fonts.scaled(
        view, style.prose_strong_font,
        math.max(1, math.floor(body_font:get_size() * 0.80))
      )
      add {
        source_col1 = parsed.ordered and parsed.marker_content_col or 1,
        source_col2 = parsed.content_col,
        text = "",
        width = checkbox_width,
        color = parsed.checked and style.markdown_live_task_checked
          or style.markdown_live_task_unchecked,
        markdown_task_checkbox = true,
        checked = parsed.checked,
        suppress_bracketmatch = true,
        markdown_list_content_col = parsed.content_col,
        draw_x_offset = box_area_x
          + math.floor((box_area_width - control_size) / 2),
        hit_width = control_size,
        widget = task_checkbox_widget(
          checkbox_width, row_height, control_size, parsed.checked,
          checkmark_font, box_area_x, box_area_width
        ),
      }
    elseif not parsed.ordered then
      local marker_size = math.max(2, math.floor(body_font:get_height() * 0.24))
      add {
        source_col1 = 1,
        source_col2 = parsed.marker_content_col,
        text = "",
        width = marker_width,
        color = style.markdown_live_list_marker,
        unordered_list_marker = true,
        markdown_list_content_col = parsed.content_col,
        widget = list_bullet_widget(
          marker_width, row_height, indent_width,
          marker_control_width, marker_size
        ),
      }
    end
  end

  local preserved_body = false
  if old_prefix and old_prefix.body == parsed.body then
    local delta = parsed.content_col - old_prefix.content_col
    for _, fragment in ipairs(previous.fragments or {}) do
      local col1 = fragment.source_col1 or 1
      if col1 >= old_prefix.content_col
        and not edit_visual_projection.is_list_prefix_fragment(fragment)
        -- Image blocks own the item's lower rows. Dropping one collapses
        -- the item until publication restores it.
        and (not fragment.widget or fragment.image_block)
      then
        local copy = {}
        for key, value in pairs(fragment) do copy[key] = value end
        for _, name in ipairs({
          "source_col1", "source_col2", "text_source_col1", "text_source_col2",
          "image_block_col1", "image_block_col2", "markdown_reveal_col1",
          "markdown_reveal_col2",
        }) do
          if copy[name] then copy[name] = copy[name] + delta end
        end
        copy.semantic_id = nil
        copy.link = nil
        copy.link_resolution = nil
        copy.on_mouse_pressed = nil
        add(copy)
        preserved_body = true
      end
    end
  end
  if not preserved_body and parsed.body ~= "" then
    add {
      source_col1 = parsed.content_col,
      source_col2 = #current_text + 1,
      text = parsed.body,
      font = body_font,
      color = style.text,
    }
  end
  if parsed.task then
    set_render_line_task_completion(render, parsed.checked, parsed.content_col)
  end
  return render
end

raw_pending_source_render = function(view, render_line, current_text, code)
  local font
  for _, fragment in ipairs(render_line and render_line.fragments or {}) do
    if fragment.font and fragment.text and fragment.text ~= "" then
      font = fragment.font
      break
    end
  end
  if code then
    font = style.syntax_fonts.normal or font
  else
    font = font or live_fonts.body(view)
  end
  local replacement = { source_text = current_text }
  local source_needs_semantics = not code
    and current_text:find("[\\`*_~%[%]!<>#|$]", 1) ~= nil
  replacement.markdown_pending_provenance = source_needs_semantics
    and "unavailable" or "active-source-reveal"
  if code then replacement.x_offset = view:get_font():get_width(" ") end
  replacement.fragments = {
    {
      source_col1 = 1,
      source_col2 = #current_text + 1,
      text = current_text,
      font = font,
      color = code and style.syntax.normal or nil,
    },
  }
  return code and replacement or prose_render_line(view, current_text, replacement)
end

local interactive_table_render_line
function edit_visual_projection.store_pending_render(state, line, entry)
  state.pending_lines = state.pending_lines or {}
  state.pending_lines[line] = entry
end

function edit_visual_projection.restore_edit_anchor(view, transaction)
  local owner = view.__markdown_live_owner
  local anchor = owner and owner.pre_edit_anchor
  if not anchor then return end
  owner.pre_edit_anchor = nil
  local line = edit_projection.map_unchanged_line(
    edit_projection.ordered_changed_ranges(transaction), anchor.line
  )
  if line then
    anchor.line = line
    view:restore_viewport_anchor(anchor)
  end
end

local function publish_pending_table_row(view, line, render_line)
  local state = view.__markdown_live_owner
  if not (state and render_line) then return false end
  local current = source_line_text(view, line)
  edit_visual_projection.store_pending_render(state, line, {
    revision = view.buffer.text_revision,
    source_text = current,
    render_line = render_line,
    table_geometry = table_presentation.geometry_signature(view),
  })
  return true
end

live._table_on_mouse_selection = function(owner, anchor_line, anchor_col, current_line, current_col)
  return markdown_tables.select_rectangle(
    owner, anchor_line, anchor_col, current_line, current_col
  )
end

live._table_on_text_input = function(owner, input)
  if not markdown_tables.text_input(owner, input) then return false end
  return true
end

live._table_on_ime_text_editing = function(owner, input, start, length)
  return markdown_tables.ime_text_editing(owner, input, start, length)
end

interactive_table_render_line = function(view, table_node, line, allow_pending)
  local text = source_line_text(view, line)
  if view.__async_wrap_background_pass and not allow_pending
    and #view.buffer.lines > 2500
  then
    local selection_state = current_selection_state(view)
    local selections = selection_state and selection_state.selections or {}
    local line_selected = false
    for i = 1, #selections, 4 do
      local l1, l2 = selections[i], selections[i + 2] or selections[i]
      if l1 and line >= math.min(l1, l2) and line <= math.max(l1, l2) then
        line_selected = true
        break
      end
    end
    if not line_selected then
      local instance = render_semantic_model(view, table_node.source.line1)
      if instance then
        local layout, metric_height, first_row_content_y_offset =
          table_presentation.row_metrics(view, table_node, line, instance)
        if layout then
          return {
            source_text = text,
            fragments = {},
            disable_wrapping = true,
            table_row = true,
            table_row_height = metric_height,
            layout_height = metric_height,
            first_row_content_y_offset = first_row_content_y_offset,
            markdown_table_node = table_node,
          }
        end
      end
    end
  end
  local fragments, layout, position_rows, interactive_row_height, frame =
    table_row_fragments(view, table_node, line, allow_pending)
  if not (fragments and layout) then return nil end
  local metric_height = interactive_row_height or layout.row_heights[line]
  if line == layout.delimiter_line then metric_height = math.max(1, math.floor(SCALE)) end

  local rebuild_pending = function(owner)
    local rebuilt = interactive_table_render_line(owner, table_node, line, true)
    return publish_pending_table_row(owner, line, rebuilt)
  end
  local on_structure_changed = function(owner, line1, line2)
    local adjusted = {}
    for key, value in pairs(table_node) do adjusted[key] = value end
    adjusted.source = {}
    for key, value in pairs(table_node.source or {}) do adjusted.source[key] = value end
    adjusted.id = "interactive-table:pending:" .. tostring(line1)
      .. ":" .. tostring(owner.buffer.text_revision) .. ":" .. tostring(line2)
    adjusted.source.line1 = line1
    adjusted.source.line2 = line2
    adjusted.source.col2 = #(owner.buffer.lines[line2] or "")
    local published = false
    for row_line = line1, line2 do
      local rebuilt = interactive_table_render_line(owner, adjusted, row_line, true)
      published = publish_pending_table_row(owner, row_line, rebuilt) or published
    end
    return published
  end

  return prose_render_line(view, text, {
    fragments = fragments,
    disable_wrapping = true,
    table_row = true,
    table_row_height = metric_height,
    position_rows = position_rows,
    position_rows_draw_full_line = true,
    under_selection_backgrounds = true,
    selection_preserves_metrics = layout.selection_stable_layout,
    layout_height = metric_height,
    markdown_table_node = table_node,
    on_mouse_selection = live._table_on_mouse_selection,
    on_text_input = live._table_on_text_input,
    on_ime_text_editing = live._table_on_ime_text_editing,
    on_table_source_changed = rebuild_pending,
    on_table_structure_changed = on_structure_changed,
    horizontal_scroll = frame and frame.horizontal_scroll,
    horizontal_clip = frame and frame.horizontal_clip,
    table_content_height = frame and frame.table_content_height,
    first_row_content_y_offset = frame and frame.first_row_content_y_offset,
  })
end

local function split_pending_render(view, render_line, text)
  local lines, line_start = {}, 1
  while true do
    local newline = text:find("\n", line_start, true)
    local line_end = newline or (#text + 1)
    local source = text:sub(line_start, line_end - 1)
    local line_render = clone_render_line(render_line)
    line_render.source_text = source
    line_render.fragments = {}
    -- Empty content does not remove its enclosing block's geometry.
    if source == "" and not render_line.markdown_code_block then
      line_render = prose_render_line(view, "", { source_text = "", fragments = {} })
    else
      for _, fragment in ipairs(render_line.fragments or {}) do
        local col1 = fragment.source_col1 or 1
        local col2 = fragment.source_col2 or col1
        local from, to = math.max(col1, line_start), math.min(col2, line_end)
        if from < to or (from == to and col1 == col2 and from == line_start)
          or fragment.image_anchor and col1 == col2 and col1 >= line_start
            and (col1 < line_end or not newline and col1 == line_end)
        then
          if fragment.widget and (from ~= col1 or to ~= col2) then return nil end
          local copy = {}
          for key, value in pairs(fragment) do copy[key] = value end
          copy.source_col1 = from - line_start + 1
          copy.source_col2 = to - line_start + 1
          if copy.text and not copy.widget then
            copy.text = copy.text:sub(from - col1 + 1, to - col1)
          end
          line_render.fragments[#line_render.fragments + 1] = copy
        end
      end
    end
    -- The pending frame must use the same indent widths as publication.
    if source:match("^[ \t]") and not line_render.raw_passthrough
      and not line_render.markdown_code_block
    then
      line_render = prose_render_line(view, source, line_render)
    end
    lines[#lines + 1] = line_render
    if not newline then break end
    line_start = newline + 1
  end
  return lines
end

local function join_projected_renders(view, pre_edit_lines, edit, source)
  if not edit or edit.line1 >= edit.line2 or (edit.text or "") ~= "" then
    return nil
  end
  local first = pre_edit_lines[edit.line1]
  local last = pre_edit_lines[edit.line2]
  if first and not first.render_line then
    first.render_line = raw_pending_source_render(
      view, nil, first.source_text or "", false
    )
  end
  if not (first and first.render_line and last and last.render_line) then
    core.log_quiet(
      "Markdown edit projection could not join lines %d-%d: first=%s last=%s",
      edit.line1, edit.line2,
      tostring(first and first.render_line ~= nil),
      tostring(last and last.render_line ~= nil)
    )
    return nil
  end

  local use_last_geometry = first.source_text == ""
    and edit.col1 == 1 and edit.col2 == 1
  local render = clone_render_line(
    use_last_geometry and last.render_line or first.render_line
  )
  render.source_text = source
  render.fragments = {}
  render.semantic_id = nil
  render.semantic_generation = nil
  render.markdown_pending_provenance = "retained"

  local function append(fragment, shift)
    if fragment.widget then return false end
    local copy = {}
    for key, value in pairs(fragment) do copy[key] = value end
    copy.source_col1 = (copy.source_col1 or 1) + shift
    copy.source_col2 = (copy.source_col2 or copy.source_col1) + shift
    for _, name in ipairs({
      "text_source_col1", "text_source_col2",
      "image_block_col1", "image_block_col2",
      "markdown_reveal_col1", "markdown_reveal_col2",
    }) do
      if copy[name] then copy[name] = copy[name] + shift end
    end
    render.fragments[#render.fragments + 1] = copy
    return true
  end

  for _, fragment in ipairs(first.render_line.fragments or {}) do
    if (fragment.source_col2 or fragment.source_col1 or 1) > edit.col1 then
      core.log_quiet("Markdown edit projection join crossed the first line fragment")
      return nil
    end
    if not append(fragment, 0) then return nil end
  end
  local shift = edit.col1 - edit.col2
  for _, fragment in ipairs(last.render_line.fragments or {}) do
    if (fragment.source_col1 or 1) < edit.col2 then
      core.log_quiet("Markdown edit projection join crossed the last line fragment")
      return nil
    end
    if not append(fragment, shift) then return nil end
  end
  render.text_row_height = math.max(
    render.text_row_height or 0,
    last.render_line.text_row_height or 0
  )
  return render
end

local function cached_render_line(view, line)
  local owner = view.__markdown_live_owner
  local pre_edit = owner and owner.pre_edit_lines and owner.pre_edit_lines[line]
  if pre_edit then return pre_edit.render_line end
  local cache = view.__line_render_cache
  local cached = cache and cache.lines and cache.lines[line]
  return cached and cached.render_line ~= false and cached.render_line or nil
end

-- Image completion callbacks are keyed by the line that was current when the
-- semantic render resolved the asset. A structural pending projection can
-- move that line before the callback fires, so rebase consumers immediately
-- instead of making completion invalidate an unrelated line (or no longer
-- invalidating the visible image at all).
edit_visual_projection.rebase_image_consumers = function(view, ranges)
  local references = view and view.__markdown_live_image_references
  local cache = view and view.__markdown_live_image_cache
  if not (references and cache and ranges and #ranges > 0) then return end
  for _, record in pairs(cache) do
    for reference_id, old_line in pairs(record.consumers or {}) do
      local new_line = edit_projection.map_unchanged_line(ranges, old_line)
      if new_line and view.buffer.lines[new_line] then
        record.consumers[reference_id] = new_line
      else
        record.consumers[reference_id] = nil
        -- Keep the key until the pending line is rendered again. A changed
        -- source line may still reuse the old image fragment, and that
        -- fragment needs the key to rebind its completion consumer.
      end
    end
  end
end

edit_visual_projection.rebind_image_consumers = function(view, render_line, line)
  local references = view and view.__markdown_live_image_references
  local cache = view and view.__markdown_live_image_cache
  if not (references and cache and render_line) then return end
  for _, fragment in ipairs(render_line.fragments or {}) do
    local widget_type = fragment.widget and fragment.widget.type
    if (fragment.image_path or fragment.image_status
      or widget_type == "image") and fragment.link
    then
      local reference_id = fragment.link.semantic_id
        or fragment.image_block_col1 and table.concat({
          line, fragment.image_block_col1, fragment.image_block_col2,
        }, ":")
        or table.concat({ line, fragment.source_col1, fragment.source_col2 }, ":")
      local key = reference_id and references[reference_id]
      local record = key and cache[key]
      if record then record.consumers[reference_id] = line end
    end
  end
end

local function pending_capture_visible_range(view, owner)
  local metric_cache = view.__visual_metric_cache
  if metric_cache
    and metric_cache.signature == view:get_visual_metric_signature()
    and not metric_cache.dirty_rows
  then
    return view:get_visible_line_range()
  end
  if owner.pending_visible_line1 and owner.pending_visible_line2 then
    return owner.pending_visible_line1, owner.pending_visible_line2
  end
  local state = current_selection_state(view)
  local line = state.selections[1] or 1
  local row_height = math.max(1, view:get_line_height())
  local rows = math.max(8, math.ceil((view.size.y or row_height) / row_height) + 8)
  local line1 = math.max(1, line - rows)
  local line2 = math.min(#view.buffer.lines, line + rows)
  core.log_quiet(
    "Markdown Live Preview approximated pre-edit viewport at lines %d-%d",
    line1, line2
  )
  return line1, line2
end

local function removes_block_source(view, transaction, node)
  local source = node and node.source
  if not source then return false end
  local line2, col2 = source.line2, source.col2
  for _, edit in ipairs(transaction and transaction.edits or {}) do
    if edit.text == ""
      and (edit.line1 < source.line1
        or edit.line1 == source.line1 and edit.col1 <= source.col1)
    then
      -- Query ranges can include trailing blank rows. They do not keep a raw
      -- construct alive after its complete nonblank source has been removed.
      while line2 >= source.line1 do
        local text = (view.buffer.lines[line2] or ""):sub(1, col2 - 1)
        local content = text:match("^(.-)%s*$")
        if content ~= "" then
          col2 = #content + 1
          break
        end
        line2 = line2 - 1
        col2 = #(view.buffer.lines[line2] or "") + 1
      end
      if edit.line2 > line2 or edit.line2 == line2 and edit.col2 >= col2 then
        return true
      end
    end
  end
  return false
end

local function capture_pre_edit_renders(view, change)
  local capture_started = system.get_time()
  local owner = view.__markdown_live_owner
  if not owner or view_in_source_mode and view_in_source_mode(view) then return end
  owner.pre_edit_anchor = view:capture_viewport_anchor()
  local lines = {}
  local transaction = change and change.transaction
  owner.pre_edit_transaction = transaction
  owner.pre_edit_revision = view.buffer.text_revision + 1
  if transaction and transaction.type == "load" then
    view.__presentation_reload_frozen = true
    view.__frozen_visual_metric_cache = view.__visual_metric_cache
  end
  if view.get_visible_line_range then
    owner.pending_visible_line1, owner.pending_visible_line2 =
      pending_capture_visible_range(view, owner)
    for line = owner.pending_visible_line1, owner.pending_visible_line2 do
      lines[line] = true
    end
  end
  local structural = false
  for _, edit in ipairs(transaction and transaction.edits or {}) do
    for line = edit.line1 or 1, edit.line2 or edit.line1 or 1 do lines[line] = true end
    if edit.line1 ~= edit.line2
      or (edit.text or ""):find("\n", 1, true)
    then
      structural = true
    end
  end
  local service = owner.fence_service
  local edit_touches_fence_opening = false
  for _, edit in ipairs(transaction and transaction.edits or {}) do
    if service and service:is_opening_line(edit.line1 or -1)
    then
      edit_touches_fence_opening = true
      break
    end
  end
  -- A body edit only needs the changed and visible lines. The fence service
  -- reparses its suffix separately. Copying every cached body row here made
  -- one character at the end of a large fence clone thousands of rows.
  if edit_touches_fence_opening then
    for cached_line in pairs(
      view.__line_render_cache and view.__line_render_cache.lines or {}
    ) do
      if service:contains_line(cached_line) then lines[cached_line] = true end
    end
  end
  if change and change.kind == "raw_insert" and change.line then lines[change.line] = true end
  if change and change.kind == "raw_remove" then
    for line = change.line1 or 1, change.line2 or change.line1 or 1 do lines[line] = true end
  end
  local visible_line1, visible_line2
  if structural and owner.pending_visible_line1 then
    visible_line1, visible_line2 =
      owner.pending_visible_line1, owner.pending_visible_line2
    local structural_shift = 0
    for _, range in ipairs(transaction and transaction.changed_ranges or {}) do
      structural_shift = structural_shift + math.abs(range.line_delta or 0)
    end
    if structural_shift == 0 then
      for _, edit in ipairs(transaction and transaction.edits or {}) do
        local inserted = 0
        for _ in (edit.text or ""):gmatch("\n") do inserted = inserted + 1 end
        local removed = math.max(0, (edit.line2 or edit.line1) - edit.line1)
        structural_shift = structural_shift + math.abs(inserted - removed)
      end
    end
    -- A structural edit can expose one or more previously off-screen lines
    -- at either edge of the viewport. Capture a bounded context around the
    -- old visible range so those shifted rows can keep their presentation
    -- while the semantic parser catches up.
    local visible_span = math.max(1, visible_line2 - visible_line1 + 1)
    local context = math.min(structural_shift, visible_span)
    local capture_line1 = math.max(1, visible_line1 - context)
    local capture_line2 = math.min(#view.buffer.lines, visible_line2 + context)
    for line = capture_line1, capture_line2 do lines[line] = true end
    visible_line1, visible_line2 = capture_line1, capture_line2
  end
  owner.pre_edit_lines = {}
  local captured, removed_raw_rows = 0, 0
  for line in pairs(lines) do
    local render = cached_render_line(view, line)
    local source_text = source_line_text(view, line)
    local indented_node, indented_end_line
    if not (owner.pending_indented_lines and owner.pending_indented_lines[line]) then
      indented_node, indented_end_line = indented_code_for_line(view, line)
    end
    local frontmatter_node, frontmatter_end_line =
      frontmatter_for_line(view, line)
    local pending = owner.pending_lines and owner.pending_lines[line]
    if pending and (pending.revision ~= view.buffer.text_revision
      or pending.source_text ~= source_text)
    then
      pending = nil
    end
    if not render and pending then render = pending.render_line end
    local background = semantic_line_background
      and semantic_line_background(view, line) or nil
    if not background and pending then background = pending.background end
    local fenced = service and service:contains_line(line) or false
    fenced = fenced or pending and pending.render_line
      and (pending.render_line.markdown_code_block
        or pending.render_line.markdown_pending_code_background)
      or false
    local raw_block = raw_block_for_line(view, line)
    -- A pending edit has no semantic blocks for this line yet. Its pending
    -- row already records whether the line belongs to a raw block.
    local pending_raw = pending and pending.render_line
      and pending.render_line.raw_passthrough == true
    local preview_item = not pending_raw
      and edit_visual_projection.preview_list_item_for_line(
        view, line, source_text
      ) ~= nil
    local raw_source_removed = not preview_item
      and removes_block_source(view, transaction, raw_block)
    if raw_source_removed then removed_raw_rows = removed_raw_rows + 1 end
    local raw_passthrough = not preview_item and (raw_block ~= nil
      or pending and pending.render_line
        and pending.render_line.raw_passthrough == true)
    if not render and raw_passthrough then
      if fenced and service:is_body_line(line) then
        render = raw_pending_source_render(view, nil, source_text, true)
        render.markdown_code_block = true
      else
        render = {
          source_text = source_text,
          raw_passthrough = true,
          markdown_code_block = fenced or nil,
        }
      end
    end
    owner.pre_edit_lines[line] = {
      source_line = line,
      source_text = source_text,
      render_line = render and clone_render_line(render) or nil,
      plan = render,
      publication_input = line_has_publication_input(view, line),
      raw_passthrough = raw_passthrough,
      raw_source_removed = raw_source_removed,
      fenced = fenced,
      indented = not preview_item and (owner.pending_indented_lines
        and owner.pending_indented_lines[line]
        or indented_node ~= nil),
      indented_line1 = indented_node and indented_node.source.line1 or nil,
      indented_line2 = indented_end_line,
      frontmatter = frontmatter_node ~= nil,
      frontmatter_line1 = frontmatter_node
        and frontmatter_node.source.line1 or nil,
      frontmatter_line2 = frontmatter_end_line,
      comment = line_in_semantic_comment(view, line),
      math = line_in_semantic_math(view, line),
      callout_record = callout_runtime.for_line(view, line),
      background = background,
    }
    captured = captured + 1
  end
  owner.pre_edit_capture = structural and {
    line1 = visible_line1,
    line2 = visible_line2,
    captured = captured,
  } or nil
  owner.last_pre_edit_capture_ms = (system.get_time() - capture_started) * 1000
  if removed_raw_rows > 0 then
    core.log_quiet(
      "Markdown pending presentation: removed raw source ownership from %d captured row(s)",
      removed_raw_rows
    )
  end
end

function edit_visual_projection.contains_retainable_presentation(render_line)
  if render_line and render_line.table_row then return false end
  if render_line and render_line.markdown_code_block then return true end
  -- These presentations are either source-local (tags, escapes, footnotes,
  -- hard breaks) or attached to a source-ranged link/asset. They can be
  -- carried across a structural pending edit when the raw block topology is
  -- unchanged; table rows have their own pending rebuild path.
  if render_line and render_line.callout_record then return true end
  for _, fragment in ipairs(render_line and render_line.fragments or {}) do
    if fragment.attachment_chip or fragment.image_status
      or fragment.hard_break or fragment.footnote
      or fragment.footnote_definition or fragment.tag
      or fragment.reference_definition or fragment.escape or fragment.math_source
      or fragment.widget and fragment.widget.type == "image"
    then
      return true
    end
  end
  return false
end

function edit_visual_projection.find_capture(view, pre_edit_lines, source, any_exact)
  -- Blank source carries no presentation identity. Its row can belong to a
  -- list, a fence, or ordinary prose. Keep the edit's own geometry instead.
  if source:match("^%s*$") then return nil end
  for _, captured in pairs(pre_edit_lines or {}) do
    if captured.source_text == source
      and (any_exact
        or edit_visual_projection.contains_retainable_presentation(captured.render_line))
    then
      return captured
    end
  end
  -- The pre-edit capture is deliberately bounded to the old viewport. The
  -- transaction hook still runs before Editor drops its old line cache, so a
  -- resident rendered visual can be adopted here even when that bounded
  -- capture missed its logical line.
  -- Cached Buffer lines keep their newline. Comparing interned strings avoids
  -- stripping every resident line on each edit.
  local source_line = source .. "\n"
  for _, cached in pairs(view.__line_render_cache
    and view.__line_render_cache.lines or {}) do
    local render = cached.render_line ~= false and cached.render_line or nil
    if (cached.source_line == source_line or cached.source_line == source)
      and (any_exact
        or edit_visual_projection.contains_retainable_presentation(render))
    then
      return {
        source_text = source,
        render_line = render,
        height = render.layout_height or render_line_metric_height(view, render),
      }
    end
  end
end

function edit_visual_projection.can_retain(view, line, render_line)
  return edit_visual_projection.contains_retainable_presentation(render_line)
end

local function pending_entry(view, render_line, source_text, provenance)
  if not render_line or render_line.source_text ~= source_text then return nil end
  return {
    revision = view.buffer.text_revision,
    source_text = source_text,
    render_line = render_line,
    provenance = provenance,
  }
end

local function build_edit_projection(view, transaction, pre_edit_lines)
  local owner = view.__markdown_live_owner
  if not owner or not transaction or transaction.type == "load" then return {} end
  pre_edit_lines = pre_edit_lines or {}
  local ranges = edit_projection.ordered_changed_ranges(transaction)
  local next_lines = {}
  local selection_state = current_selection_state(view)
  local projected_selection_state = selection_state
  if transaction.new_selections and core.active_view == view then
    projected_selection_state = {
      selections = transaction.new_selections,
      last_selection = transaction.new_last_selection,
      owner_id = transaction.selection_owner_id,
    }
  end

  local function list_prefix_reindented(previous_text, source)
    local previous = edit_visual_projection.source_list_prefix(previous_text or "")
    local current = edit_visual_projection.source_list_prefix(source)
    return previous and current
      and previous.token == current.token
      and previous.task_state == current.task_state
      and previous.body == current.body
      and previous.indent ~= current.indent
  end

  local function can_reindent_list_projection(captured, source)
    return captured
      and not captured.raw_passthrough
      and not captured.indented
      and list_prefix_reindented(captured.source_text, source)
  end

  local function retains_raw_list_source(captured)
    if not captured then return false end
    if captured.fenced or captured.frontmatter then
      return true
    end
    return captured.raw_passthrough or captured.indented or false
  end

  -- `measured_plan` is the plan that `render_line` copies. The copy has its
  -- geometry, so Text View keeps the rows that it measured for that plan.
  local function retain(old_line, render_line, fenced, background, measured_plan)
    local new_line = edit_projection.map_unchanged_line(ranges, old_line)
    if not new_line or next_lines[new_line] then return end
    if not render_line then
      render_line = cached_render_line(view, old_line)
      measured_plan = render_line
    end
    local source = source_line_text(view, new_line)
    if render_line and render_line.source_text == source then
      local retained_render = clone_render_line(render_line)
      retained_render.layout_source = measured_plan
        and (measured_plan.layout_source or measured_plan) or nil
      retained_render.markdown_pending_code_background =
        fenced or retained_render.markdown_code_block or nil
      local entry = pending_entry(
        view, retained_render, source, "retained"
      )
      if entry then
        entry.background = background
        edit_visual_projection.rebind_image_consumers(
          view, entry.render_line, new_line
        )
        next_lines[new_line] = entry
        return true
      end
    end
  end

  -- An edit inside one line leaves every other line in place. Such a line
  -- keeps its cached plan when it has no pending row. A pending copy gave
  -- every visible line a new plan, so each keystroke wrapped and measured
  -- them all again. If the line must rebuild before the publication, it
  -- projects from the published model like an uncaptured line. The
  -- publication checks the cross-line inputs before rebuilding kept lines.
  local kept_lines = {}
  for line in pairs(owner.kept_plan_lines or {}) do
    local new_line = edit_projection.map_unchanged_line(ranges, line)
    if new_line then kept_lines[new_line] = true end
  end
  owner.kept_plan_lines = kept_lines
  local projected_lines = {}
  for line in pairs(owner.projected_plan_lines or {}) do
    local new_line = edit_projection.map_unchanged_line(ranges, line)
    if new_line then projected_lines[new_line] = true end
  end
  owner.projected_plan_lines = projected_lines
  -- A line that an edit moves gets a retained copy instead. Its plan holds
  -- callbacks for its old line number, such as a task toggle.
  local targets_unchanged = owner.link_targets_changed_revision ~= view.buffer.text_revision
  local function in_place(line)
    return targets_unchanged and edit_projection.map_unchanged_line(ranges, line) == line
  end
  local previous_pending = owner.pending_lines or {}
  local line_cache = view.__line_render_cache
  local cached_lines = line_cache
    and line_cache.generation == (view.__line_render_generation or 0)
    and line_cache.lines or {}
  -- A kept line gets a pending entry that holds the same plan object. The
  -- entry supplies the line background and the plan when a fence or a
  -- selection change invalidates the line before the publication.
  local function kept_entry(line, captured)
    if not in_place(line) then return nil end
    local previous = previous_pending[line]
    if previous and not previous.kept then return nil end
    if owner.semantic_pending_line and line >= owner.semantic_pending_line then return nil end
    local cached = cached_lines[line]
    if not cached or cached.source_line ~= view.buffer.lines[line] or not cached.render_line then
      return nil
    end
    local entry = pending_entry(view, cached.render_line, source_line_text(view, line), "retained")
    if entry then
      entry.kept = true
      entry.background = captured.background
    end
    return entry
  end
  local kept = 0
  for old_line, captured in pairs(pre_edit_lines) do
    local entry = kept_entry(old_line, captured)
    if entry then
      kept = kept + 1
      kept_lines[old_line] = true
      next_lines[old_line] = entry
    else
      retain(
        old_line, captured.render_line, captured.fenced,
        captured.background, captured.plan
      )
    end
  end
  if kept > 0 then
    core.log_quiet("Markdown pending presentation: kept the cached plans of %d row(s) at revision %d",
      kept, view.buffer.text_revision)
  end
  -- Pending edits can outlive a viewport change. Keep their presentation
  -- until publication, even when the next pre-edit capture cannot see them.
  -- Prefer the capture above because it includes current selection reveal.
  local snapshot = owner.presentation_snapshot
  local retained_rows = 0
  for old_line, entry in pairs(snapshot and snapshot.rows or {}) do
    if retain(
      old_line, entry.render_line,
      entry.render_line and entry.render_line.markdown_pending_code_background,
      entry.background, entry.render_line
    ) then retained_rows = retained_rows + 1 end
  end
  if retained_rows > 0 then
    core.log_quiet(
      "Markdown pending presentation: retained %d row(s) outside the pre-edit capture at revision %d",
      retained_rows, view.buffer.text_revision
    )
  end
  local function publish(line, render, captured, provenance)
    if not render then return false end
    local source = source_line_text(view, line)
    local list_reindented = can_reindent_list_projection(captured, source)
    local previous_list = captured
      and edit_visual_projection.source_list_prefix(captured.source_text or "")
    local current_list = edit_visual_projection.source_list_prefix(source)
    local preview_item = not retains_raw_list_source(captured)
      and edit_visual_projection.preview_list_item_for_line(view, line, source) ~= nil
    local instance = current_list and not preview_item
      and markdown_model.peek(view.buffer)
    local list_markers = instance and instance:probe_list_markers()
    local confirmed_list = list_markers and list_markers[line]
    local edit = #(transaction.edits or {}) == 1 and transaction.edits[1]
    local parent = edit and pre_edit_lines[edit.line1]
    local parent_list = parent and edit_visual_projection.source_list_prefix(
      parent.source_text or ""
    )
    -- Enter created this marker from a presented list item. Its owner is
    -- known even when the bounded grammar probe cannot finish this frame.
    local generated_sibling = edit and parent_list and current_list
      and not retains_raw_list_source(parent)
      and edit_visual_projection.has_list_prefix(parent.render_line)
      and line == edit.line1 + 1
      and (edit.text or ""):match("\n([^\n]*)$") == source
      and parent_list.indent == current_list.indent
      and parent_list.token == current_list.token
    local empty_list_reindented = list_reindented and previous_list and current_list
      and previous_list.body == "" and current_list.body == ""
      and #previous_list.indent > #current_list.indent
    local suppress_list_projection = not empty_list_reindented and captured
      and captured.source_line == line
      and edit_visual_projection.empty_list_prefix_transition(
        captured.source_text, source
      )
    if suppress_list_projection and not preview_item then
      render = raw_pending_source_render(view, nil, source, false)
    end
    if captured and captured.raw_source_removed
      and not can_reindent_list_projection(captured, source)
    then
      -- Source ownership, not the old row's style, decides whether a deleted
      -- construct can keep raw geometry in the next revision.
      render = raw_pending_source_render(view, nil, source, false)
      captured = nil
    elseif captured and captured.raw_source_removed then
      captured.raw_source_removed = nil
      captured.raw_passthrough = nil
      captured.indented = nil
    end
    if list_reindented then
      render.markdown_allow_list_reindent = true
    end
    if not suppress_list_projection
      and (not render.raw_passthrough
        or list_reindented)
      and not retains_raw_list_source(captured)
    then
      if edit_visual_projection.source_list_prefix(source)
        and (not edit_visual_projection.has_list_prefix(render)
          or #(transaction.edits or {}) == 1
            and transaction.edits[1].line1 < transaction.edits[1].line2)
      then
        local list_render = edit_visual_projection.pending_list_render(
          view, line, render, source, projected_selection_state
        )
        if list_render then render = list_render end
      end
      local heading = heading_for_line(source, line)
      if heading and edit_visual_projection.selection_reveals_line(
        projected_selection_state, line
      ) then
        local retained_heading = false
        for _, fragment in ipairs(render.fragments or {}) do
          if fragment.markdown_reveal_col1 then
            retained_heading = true
            break
          end
        end
        if not retained_heading then
          render = heading_render_line(
            view, source, heading, { { whole_line = true } }
          )
        end
      end
    end
    if current_list and not preview_item and not list_markers
      and captured and captured.render_line
      and list_prefix_reindented(captured.source_text, source)
    then
      -- Keep one committed layout when grammar ownership is not ready.
      -- Map its source columns through the edit without moving its glyphs.
      render = clone_render_line(captured.render_line)
      render.source_text = source
      local delta = current_list.content_col - previous_list.content_col
      if render.continuation_indent_col then
        render.continuation_indent_col = render.continuation_indent_col + delta
      end
      if render.markdown_task_content_col then
        render.markdown_task_content_col = render.markdown_task_content_col + delta
      end
      for _, fragment in ipairs(render.fragments or {}) do
        for _, key in ipairs {
          "source_col1", "source_col2", "text_source_col1", "text_source_col2",
          "image_block_col1", "image_block_col2",
          "markdown_list_content_col", "markdown_reveal_col1", "markdown_reveal_col2",
        } do
          if fragment[key] and fragment[key] > 1 then
            fragment[key] = fragment[key] + delta
          end
        end
      end
      if not render.continuation_indent_col then
        local first = render.fragments and render.fragments[1]
        if first and first.source_col1 == 1 and first.text
          and not first.width and not first.widget
        then
          -- Keep the old whitespace width separate from the body.
          -- Wrap measurement uses this width, not the new source indentation.
          local indent_width = view:get_line_render_col_x_offset(
            captured.render_line, #previous_list.indent + 1
          ) - (render.x_offset or 0)
          first.text = first.text:sub(#previous_list.indent + 1)
          first.source_col1 = #current_list.indent + 1
          if first.text_source_col1 then first.text_source_col1 = first.source_col1 end
          table.insert(render.fragments, 1, {
            source_col1 = 1, source_col2 = first.source_col1,
            text = previous_list.indent, width = indent_width,
            font = first.font or live_fonts.body(view),
          })
          render.continuation_indent_col = first.source_col1
        end
      end
      core.log_quiet("Markdown retained list indentation until semantic publication: line=%d revision=%d",
        line, view.buffer.text_revision)
    elseif current_list and edit_visual_projection.has_list_prefix(render)
      and not preview_item
      and (list_markers and not confirmed_list
        or not list_markers and not generated_sibling
          and not edit_visual_projection.has_list_prefix(
            captured and captured.render_line
          ))
    then
      -- The source can still belong to a paragraph after a deeper indent.
      -- Replace only the prefix. Keep the body's projected inline formatting.
      local fragments = { {
        source_col1 = 1, source_col2 = current_list.content_col,
        text = source:sub(1, current_list.content_col - 1),
        font = live_fonts.body(view),
      } }
      for _, fragment in ipairs(render.fragments or {}) do
        if not edit_visual_projection.is_list_prefix_fragment(fragment) then
          fragments[#fragments + 1] = fragment
        end
      end
      render.fragments = fragments
      render.continuation_indent_col = nil
      if render.markdown_task_checked then
        set_render_line_task_completion(render, false, current_list.content_col)
      end
    end
    if preview_item then
      -- Preview-only list items use source-local geometry on every edit.
      -- Do not carry a paragraph's old continuation indent across frames.
      render = edit_visual_projection.pending_list_render(
        view, line, {
          source_text = source,
          fragments = render.fragments,
          prior_source_text = captured and captured.source_text or nil,
        },
        source, projected_selection_state
      ) or render
    end
    -- Typing on an empty continuation materializes its shown indentation
    -- before the parser can publish the new line's list membership.
    if not render.markdown_list_indent_width and not current_list and captured
      and source:find("^[ \t]") and line > 1
      and (captured.source_text:match("^[ \t]*$") or source:match("^[ \t]+$"))
    then
      local previous = next_lines[line - 1]
      local prior = previous and previous.render_line or cached_render_line(view, line - 1)
      if prior and prior.markdown_list_indent_width
        and source:match("^[ \t]+") == prior.source_text:match("^[ \t]+")
      then
        render.markdown_list_indent_width = prior.markdown_list_indent_width
        render = prose_render_line(view, source, render)
      end
    end
    if render.position_rows then
      render.position_rows = nil
      render.layout_height = nil
    end
    render = layout_inline_image_rows(view, source, render)
    render.markdown_pending_code_background = captured and captured.fenced
      or render.markdown_code_block or nil
    local entry = pending_entry(
      view, render, source,
      provenance or render.markdown_pending_provenance
    )
    if not entry then return false end
    entry.background = not preview_item and captured and captured.background or nil
    refresh_projected_reveal(view, line, projected_selection_state, entry)
    edit_visual_projection.rebind_image_consumers(view, entry.render_line, line)
    next_lines[line] = entry
    return true
  end

  if #ranges == 1 and #(transaction.edits or {}) == 1 then
    local range, edit = ranges[1], transaction.edits[1]
    local captured = pre_edit_lines[edit.line1]
    local new_line1 = range.new_line1 or edit.line1
    local new_line2 = range.new_line2 or new_line1
    if new_line1 == new_line2 then
      local source = source_line_text(view, new_line1)
      local joined = join_projected_renders(view, pre_edit_lines, edit, source)
      if joined then publish(new_line1, joined, captured, "retained") end
    end
    local old_render = captured and captured.render_line or cached_render_line(view, edit.line1)
    local transformed = old_render and clone_render_line(old_render)
    local combined = transformed and apply_inline_edit_to_render(
      transformed, transformed.source_text, edit
    )
    local split = combined and split_pending_render(view, transformed, combined)
    if split and #split == new_line2 - new_line1 + 1 then
      for index, render in ipairs(split) do
        local line = new_line1 + index - 1
        local source = source_line_text(view, line)
        local visual_capture = edit_visual_projection.find_capture(
          view, pre_edit_lines, source,
          index > 1 and (edit.text or ""):find("\n", 1, true) ~= nil
        )
        if visual_capture then
          publish(
            line, clone_render_line(visual_capture.render_line),
            visual_capture, "retained"
          )
        else
          if (not render.raw_passthrough
              or can_reindent_list_projection(captured, source))
            and not retains_raw_list_source(captured)
            and edit_visual_projection.source_list_prefix(source)
            and not edit_visual_projection.has_list_prefix(render)
          then
            render = edit_visual_projection.pending_list_render(
              view, line, render, source, projected_selection_state
            )
          -- A replacement that creates a line can include generated source,
          -- such as a new list marker. Do not copy presentation flags from
          -- the fragment before the newline onto that new source.
          elseif index > 1 and (edit.text or ""):find("\n", 1, true) then
            render = raw_pending_source_render(
              view, render, source, captured and captured.fenced
            )
          end
          publish(line, render, captured, "active-source-reveal")
        end
      end
    end
  end

  for _, range in ipairs(ranges) do
    local old_line1 = range.old_line1 or range.new_line1 or 1
    local old_line2 = range.old_line2 or old_line1
    local new_line1 = range.new_line1 or old_line1
    local new_line2 = range.new_line2 or new_line1
    local fallback = pre_edit_lines[old_line1] or pre_edit_lines[old_line2]
    for new_line = new_line1, new_line2 do
      if not next_lines[new_line] then
        local source = source_line_text(view, new_line)
        local exact
        for old_line = old_line1, old_line2 do
          local captured = pre_edit_lines[old_line]
          if captured and captured.render_line and captured.source_text == source then
            exact = captured
            break
          end
        end
        if exact then
          local render = clone_render_line(exact.render_line)
          if not retains_raw_list_source(exact)
            and edit_visual_projection.source_list_prefix(source)
            and not edit_visual_projection.has_list_prefix(render)
          then
            render = edit_visual_projection.pending_list_render(
              view, new_line, render, source, projected_selection_state
            ) or render
          end
          publish(new_line, render, exact, "retained")
        else
          local previous = fallback and fallback.render_line or nil
          local visual_capture = edit_visual_projection.find_capture(
            view, pre_edit_lines, source
          )
          if visual_capture and edit_visual_projection.can_retain(
            view, new_line, visual_capture.render_line
          ) then
            publish(
              new_line, clone_render_line(visual_capture.render_line),
              visual_capture, "retained"
            )
          else
            local render
            if fallback and retains_raw_list_source(fallback) then
              render = {
                source_text = source,
                raw_passthrough = true,
                markdown_code_block = fallback.indented or nil,
                markdown_edit_provenance = "retained",
              }
            else
              local list_capture = edit_visual_projection.source_list_prefix(source)
                and edit_visual_projection.find_capture(
                  view, pre_edit_lines, source, true
                ) or nil
              local list_previous = list_capture and list_capture.render_line
                or visual_capture and visual_capture.render_line
                or previous
              if edit_visual_projection.source_list_prefix(source) then
                for old_line = old_line1, old_line2 do
                  local candidate = pre_edit_lines[old_line]
                  if candidate and edit_visual_projection.has_list_prefix(
                    candidate.render_line
                  ) then
                    list_previous = candidate.render_line
                    break
                  end
                end
              end
              render = edit_visual_projection.pending_list_render(
                view, new_line, list_previous, source,
                projected_selection_state
              ) or raw_pending_source_render(
                view, previous, source,
                owner.fence_service and owner.fence_service:contains_line(new_line)
              )
            end
            publish(
              new_line, render, fallback,
              render.markdown_pending_provenance
            )
          end
        end
      end
    end
  end

  return next_lines
end

local function capture_edit_projection(view, transaction)
  local projection_started = system.get_time()
  local owner = view.__markdown_live_owner
  if not owner or not transaction or transaction.type == "load" then return end
  local pre_edit_lines = owner.pre_edit_lines or {}
  local previous_indented = owner.pending_indented_lines or {}
  local previous_indented_sources = owner.pending_indented_sources or {}
  local previous_callouts = owner.pending_callouts or {}
  local ranges = edit_projection.ordered_changed_ranges(transaction)
  edit_visual_projection.rebase_image_consumers(view, ranges)
  table_presentation.remap_scroll_states(view, ranges)
  owner.pending_lines = build_edit_projection(
    view, transaction, pre_edit_lines
  )
  local snapshot = owner.presentation_snapshot
  if snapshot then
    snapshot.revision = view.buffer.text_revision
    snapshot.rows = owner.pending_lines
  end
  local pending_indented = {}
  local pending_indented_sources = {}
  local function retain_indented(old_line, source_text)
    local new_line = edit_projection.map_unchanged_line(ranges, old_line)
    if not new_line then return end
    local current = source_line_text(view, new_line)
    if source_text ~= current then return end
    pending_indented[new_line] = true
    pending_indented_sources[new_line] = current
  end
  local function retain_indented_range(line1, line2)
    if not line1 or not line2 then return end
    for old_line = line1, line2 do
      local new_line = edit_projection.map_unchanged_line(ranges, old_line)
      if new_line then
        local current = source_line_text(view, new_line)
        pending_indented[new_line] = true
        pending_indented_sources[new_line] = current
      end
    end
  end
  for old_line, captured in pairs(pre_edit_lines) do
    if captured.indented then
      retain_indented_range(captured.indented_line1, captured.indented_line2)
      retain_indented(old_line, captured.source_text)
    end
  end
  for old_line in pairs(previous_indented) do
    local source = previous_indented_sources[old_line]
    if source then retain_indented(old_line, source) end
  end
  -- A changed range can create a second copy of an unchanged indented-code
  -- line. The pre-edit snapshot can retain that known presentation.
  for _, range in ipairs(ranges) do
    local new_line1 = range.new_line1 or range.old_line1 or 1
    local new_line2 = range.new_line2 or new_line1
    for new_line = new_line1, new_line2 do
      if not pending_indented[new_line] then
        local source = source_line_text(view, new_line)
        for _, captured in pairs(pre_edit_lines) do
          if captured.indented and captured.source_text == source then
            pending_indented[new_line] = true
            pending_indented_sources[new_line] = source
            break
          end
        end
      end
    end
  end
  owner.pending_indented_lines = pending_indented
  owner.pending_indented_sources = pending_indented_sources
  local pending_callouts = {}
  local function shifted_callout(record)
    if not record then return nil end
    local line1 = edit_projection.map_unchanged_line(ranges, record.line1)
    local line2 = edit_projection.map_unchanged_line(ranges, record.line2)
    if not line1 or not line2 then return nil end
    local copy = {}
    for key, value in pairs(record) do copy[key] = value end
    copy.line1, copy.line2 = line1, line2
    if record.block_range then
      copy.block_range = {}
      for key, value in pairs(record.block_range) do
        copy.block_range[key] = value
      end
      copy.block_range.line1 = line1
      copy.block_range.line2 = line2
      copy.block_range.col2 = #(view.buffer.lines[line2] or "") + 1
    end
    for _, range_name in ipairs({ "marker_range", "title_range", "fold_range" }) do
      if record[range_name] then
        copy[range_name] = {}
        for key, value in pairs(record[range_name]) do
          copy[range_name][key] = value
        end
        copy[range_name].line1 = line1
        copy[range_name].line2 = line1
      end
    end
    copy.line_ranges = {}
    return copy
  end
  local function retain_callout_range(record, extend_to)
    if not record then return end
    local shifted = shifted_callout(record)
    if not shifted then return end
    if extend_to and extend_to > shifted.line2 then
      shifted.line2 = extend_to
      if shifted.block_range then
        shifted.block_range.line2 = extend_to
        shifted.block_range.col2 = #(view.buffer.lines[extend_to] or "") + 1
      end
    end
    for old_line = record.line1, record.line2 do
      local new_line = edit_projection.map_unchanged_line(ranges, old_line)
      if new_line then pending_callouts[new_line] = shifted end
    end
    if extend_to then pending_callouts[extend_to] = shifted end
  end
  local seen_callouts = {}
  for _, captured in pairs(pre_edit_lines) do
    local record = captured.callout_record
      or captured.render_line and captured.render_line.callout_record
    if record and not seen_callouts[record] then
      seen_callouts[record] = true
      retain_callout_range(record)
    end
  end
  for _, record in pairs(previous_callouts) do
    if record and not seen_callouts[record] then
      seen_callouts[record] = true
      retain_callout_range(record)
    end
  end
  -- The same source line may be inserted into a still-contiguous callout.
  -- It has no old line to map, so use the captured callout record as the
  -- ownership witness and extend the provisional card through that line.
  for _, range in ipairs(ranges) do
    local new_line1 = range.new_line1 or range.old_line1 or 1
    local new_line2 = range.new_line2 or new_line1
    for new_line = new_line1, new_line2 do
      local source = source_line_text(view, new_line)
      for _, captured in pairs(pre_edit_lines) do
        local record = captured.callout_record
          or captured.render_line and captured.render_line.callout_record
        if record and captured.source_text == source then
          retain_callout_range(record, new_line)
          break
        end
      end
    end
  end
  owner.pending_callouts = pending_callouts
  if snapshot then snapshot.callouts = pending_callouts end
  owner.last_edit_projection_ms = (system.get_time() - projection_started) * 1000
  owner.pre_edit_lines = nil
  owner.pre_edit_transaction = nil
  owner.pre_edit_revision = nil
  local retained = 0
  for _ in pairs(owner.pending_lines) do retained = retained + 1 end
  local capture = owner.pre_edit_capture
  core.log_quiet(
    "Markdown Live Preview projection revision=%d visible=%s-%s captured=%d retained=%d capture_ms=%.2f projection_ms=%.2f",
    view.buffer.text_revision,
    tostring(capture and capture.line1), tostring(capture and capture.line2),
    capture and capture.captured or 0, retained,
    owner.last_pre_edit_capture_ms or 0, owner.last_edit_projection_ms or 0
  )
  owner.pre_edit_capture = nil
end

local function pending_render(view, line)
  local owner = view.__markdown_live_owner
  local frozen = owner and owner.reload_frozen_lines
    and owner.reload_frozen_lines[line]
  if frozen and frozen.render_line then
    return {
      revision = view.buffer.text_revision,
      source_text = frozen.source_text,
      render_line = frozen.render_line,
      provenance = "reload-frozen",
    }
  end
  local rows = owner and owner.presentation_snapshot
    and owner.presentation_snapshot.rows
    or owner and owner.pending_lines
  local entry = rows and rows[line]
  local text = source_line_text(view, line)
  if entry and entry.revision == view.buffer.text_revision and entry.source_text == text then
    if entry.render_line and entry.render_line.table_row
    and entry.table_geometry ~= table_presentation.geometry_signature(view)
    then
      local table_node = entry.render_line.markdown_table_node
      local rebuilt = table_node and interactive_table_render_line(
        view, table_node, line, true
      )
      if rebuilt then
        publish_pending_table_row(view, line, rebuilt)
        entry = owner.pending_lines[line]
      end
    end
    return entry
  end
  local function current_entry()
    local code = owner and not owner.reload_projection_revision
      and owner.fence_service and owner.fence_service:contains_line(line)
    code = code or owner and owner.pending_indented_lines
      and owner.pending_indented_lines[line] == true
    local render = raw_pending_source_render(view, nil, text, code == true)
    return pending_entry(
      view, render, text, render.markdown_pending_provenance
    )
  end
  if owner and owner.pre_edit_transaction
    and owner.pre_edit_revision == view.buffer.text_revision
  then
    return current_entry()
  end
end

local provider = {}
local poi_provider = {}
local decoration_provider = {}
local file_drop_provider = attachments.drop_provider()
local clipboard_paste_provider = attachments.paste_provider()

function poi_provider:points_of_interest(view)
  local instance = current_semantic_model(view)
  if not instance then return {} end
  local nodes, reason = instance:nodes_for_lines(1, #view.buffer.lines, { limit = 32768 })
  if reason == "limit" then
    core.log_quiet("Markdown POIs exceeded the 32768-capture bound for %s", view.buffer:get_name())
    return {}
  end
  local points, seen, seen_tasks = {}, {}, {}
  for _, node in ipairs(nodes or {}) do
    if node.type == "list" or node.type == "list_item" then
      local attributes = node.attributes or {}
      local marker = attributes.task_unchecked or attributes.task_checked
      if not marker then
        marker = source_task_marker(
          view.buffer.lines[node.source.line1] or "", attributes.list
        )
      end
      if marker then
        local line = marker.line1
        local text = view.buffer.lines[line] or ""
        local key = line .. ":" .. marker.col1
        if text:sub(marker.col1, marker.col2 - 1) == "[ ]" and not seen_tasks[key] then
          seen_tasks[key] = true
          points[#points + 1] = {
            line = line, col = marker.col1, kind = "markdown-task",
          }
        end
      end
    end
    if (node.type == "link" or node.type == "image" or node.type == "link_reference"
      or node.type == "wiki_link" or node.type == "embed")
      and node.source.line1 == node.source.line2 and not seen[node.id]
    then
      local line = node.source.line1
      local text = source_line_text(view, line)
      local link = node.type == "link_reference"
        and reference_link_from_node(view, text, line, node)
        or markdown_links.from_semantic_node(text, line, node)
      if link then
        seen[node.id] = true
        points[#points + 1] = {
          line = line,
          col = node.source.col1,
          line2 = line,
          col2 = node.source.col2,
          text_bounds = true,
          kind = "markdown-link",
          label = link.display,
          semantic_id = node.id,
          link = link,
          preview = function(owner, point)
            return live.preview_link(owner, point.link, point.line)
          end,
          activate = function(owner, point)
            return live.open_link(owner, { link = point.link })
          end,
        }
      end
    end
  end
  return points
end

view_in_source_mode = function(view)
  local owner = view.__markdown_live_owner
  return owner and owner.source_mode == true
end

footnotes.presents_formatting = function(view)
  return view.__markdown_live_attached == true and not view_in_source_mode(view)
end

local function fenced_code_for_line(view, line)
  local instance = render_semantic_model(view, line)
  local gen = instance and instance.generation or 0
  local rev = view.buffer.text_revision or 0
  local last = view.__markdown_live_last_fenced
  if last and last.generation == gen and last.revision == rev
    and line >= last.line1 and line <= last.line2
  then
    return last.node
  end
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "code_fenced" then
      local line2 = node.source.line2
      if node.source.col2 == 1 and line2 > node.source.line1 then line2 = line2 - 1 end
      if line >= node.source.line1 and line <= line2 then
        node.effective_line2 = line2
        view.__markdown_live_last_fenced = {
          generation = gen, revision = rev,
          line1 = node.source.line1, line2 = line2, node = node,
        }
        return node
      end
    end
  end
end

indented_code_for_line = function(view, line)
  for _, node in ipairs(semantic_line(view, line) or {}) do
    if node.type == "code_indented" then
      local line2 = node.source.line2
      if node.source.col2 == 1 and line2 > node.source.line1 then line2 = line2 - 1 end
      if line >= node.source.line1 and line <= line2 then return node, line2 end
    end
  end
end

local function fenced_code_delimiter_kind(view, fenced, line)
  if line == fenced.source.line1 then return "open" end
  if line ~= fenced.effective_line2 then return nil end
  local opening = source_line_text(view, fenced.source.line1)
  local closing = source_line_text(view, line)
  local marker, count = fence_marker(opening)
  return marker and closes_fence(closing, marker, count) and "close" or nil
end

local function fenced_code_line_height(view)
  local base_font = style.syntax_fonts.normal or view:get_font()
  local height = base_font:get_height()
  -- Keep every code row stable while lazy tokenization publishes new token
  -- categories with potentially different font metrics.
  for _, font in pairs(style.syntax_fonts) do
    if font and font.get_height then height = math.max(height, font:get_height()) end
  end
  return math.max(math.floor(height * config.line_height), height)
end

local function fenced_code_is_active(view, fenced, state)
  state = state or current_selection_state(view)
  for i = 1, #(state and state.selections or {}), 4 do
    local line1 = state.selections[i]
    local line2 = state.selections[i + 2] or line1
    if line1 and math.max(line1, line2) >= fenced.source.line1
      and math.min(line1, line2) <= fenced.effective_line2
    then
      return true
    end
  end
  return false
end

function live._markdown_code_block_id(fenced)
  local source = fenced and fenced.source or {}
  return fenced and (fenced.id
    or string.format("code:%s:%s", source.start_byte or source.line1 or 0,
      source.end_byte or source.line2 or 0))
end

function live._markdown_code_copy_text(view, fenced)
  if not (view and fenced and fenced.source) then return "" end
  local first_line = fenced.source.line1 + 1
  local last_line = fenced.effective_line2 or fenced.source.line2
  if fenced_code_delimiter_kind(view, fenced, last_line) == "close" then
    last_line = last_line - 1
  end
  if first_line > last_line then return "" end

  local opening = source_line_text(view, fenced.source.line1)
  local prefix = opening:sub(1, math.max(0, (fenced.source.col1 or 1) - 1))
  local lines = {}
  for line = first_line, math.min(last_line, #view.buffer.lines) do
    local text = source_line_text(view, line)
    if prefix ~= "" and text:sub(1, #prefix) == prefix then
      text = text:sub(#prefix + 1)
    end
    lines[#lines + 1] = text
  end
  return table.concat(lines, "\n")
end

function live._copy_fenced_code_block(view, fenced)
  local text = live._markdown_code_copy_text(view, fenced)
  system.set_clipboard(text)
  core.cursor_clipboard = {}
  core.cursor_clipboard_whole_line = {}
  local owner = view.__markdown_live_owner
  local feedback_token = {}
  local feedback_until = system.get_time() + 2
  owner.markdown_code_copy_feedback_token = feedback_token
  owner.markdown_code_copy_feedback_until = feedback_until
  owner.markdown_code_copy_feedback_block_id = live._markdown_code_block_id(fenced)
  core.add_thread(function()
    while owner.markdown_code_copy_feedback_token == feedback_token
      and system.get_time() < feedback_until
    do
      core.redraw = true
      coroutine.yield(0.05)
    end
    if owner.markdown_code_copy_feedback_token == feedback_token then
      owner.markdown_code_copy_feedback_token = nil
      owner.markdown_code_copy_feedback_until = nil
      owner.markdown_code_copy_feedback_block_id = nil
      core.redraw = true
    end
  end)
  if core.status_bar then
    core.status_bar:show_message("i", style.text, "Copied code block")
  end
  core.log_quiet(
    "Markdown Live Preview: copied fenced code block from %s",
    view.buffer:get_name()
  )
  return true
end

live._callout_fold_on_mouse_pressed = function(self, owner, _, button)
  if button ~= "left" then return false end
  return callout_runtime.toggle_fold(owner, self.callout_semantic_id)
end

live._code_copy_button_draw = function(view, fragment, x, y, row_height)
  local w = fragment.widget
  local block_id = w._block_id
  local owner = view.__markdown_live_owner
  if not owner or owner.markdown_code_copy_hover_id ~= block_id then return end
  local button_x = x + w._hit_padding
  local button_y = y + math.max(0, (row_height - w._button_height) / 2)
  local feedback = owner.markdown_code_copy_feedback_token
    and owner.markdown_code_copy_feedback_until
    and owner.markdown_code_copy_feedback_block_id == block_id
    and system.get_time() < owner.markdown_code_copy_feedback_until
  if fragment.hovered then
    renderer.draw_rounded_rect(
      button_x, button_y, w._button_width, w._button_height,
      4 * SCALE, style.interactive_hover_background
    )
  end
  local font = w._font
  local label = feedback and "Copied" or "Copy"
  renderer.draw_text(
    font, label,
    button_x + math.floor((w._button_width - font:get_width(label)) / 2),
    button_y + math.floor((w._button_height - font:get_height()) / 2),
    feedback and style.good or fragment.hovered and style.text
      or style.markdown_live_code_header
  )
end

live._code_copy_button_on_mouse_pressed = function(w, owner, _, button)
  if button ~= "left" then return false end
  return live._copy_fenced_code_block(owner, w._fenced)
end

function live._markdown_code_copy_button_fragment(view, fenced)
  local block_id = live._markdown_code_block_id(fenced)
  local line_height = fenced_code_line_height(view)
  local font = style.get_small_font(style.font)
  local button_width = math.max(font:get_width("Copy"), font:get_width("Copied"))
    + 14 * SCALE
  local button_height = math.min(line_height, font:get_height() + 5 * SCALE)
  local hit_padding = 3 * SCALE
  local hit_width = button_width + hit_padding * 2

  -- The button sits at the right edge of the viewport.
  view.__markdown_layout_width_read = true
  return {
    source_col1 = 1,
    source_col2 = 1,
    text = "",
    width = 0,
    hit_width = hit_width,
    layout_x = math.max(
      0,
      view:get_presentation_viewport_width() - view:get_gutter_width()
        - hit_width - 8 * SCALE
    ),
    markdown_code_copy_button = true,
    markdown_code_block_id = block_id,
    widget = {
      width = hit_width,
      height = line_height,
      cursor = "hand",
      suppress_hover_overlay = true,
      _block_id = block_id,
      _fenced = fenced,
      _hit_padding = hit_padding,
      _button_width = button_width,
      _button_height = button_height,
      _font = font,
      draw = live._code_copy_button_draw,
      on_mouse_pressed = live._code_copy_button_on_mouse_pressed,
    },
  }
end

function live._update_code_copy_hover(view, x, y)
  local owner = view.__markdown_live_owner
  if not owner then return end
  local block_id
  if not view_in_source_mode(view)
    and view.render_content_interactions_enabled ~= false
    and not view.mouse_selecting
    and not view.hovering_gutter
    and not view:scrollbar_hovering()
    and not view:scrollbar_dragging()
  then
    local ok, line = pcall(view.resolve_screen_position, view, x, y)
    if ok and line then
      local fenced = fenced_code_for_line(view, line)
      if fenced and fenced.effective_line2 > fenced.source.line1
      then
        block_id = live._markdown_code_block_id(fenced)
      end
    end
  end
  if owner.markdown_code_copy_hover_id ~= block_id then
    owner.markdown_code_copy_hover_id = block_id
    core.redraw = true
  end
end

local function fenced_code_fragments(text, entry)
  local fragments = {}
  local col = 1
  if entry then
    for _, syntax_type, token_text in tokenizer.each_token(entry.tokens) do
      if col > #text then break end
      token_text = token_text:sub(1, #text - col + 1)
      if token_text ~= "" then
        fragments[#fragments + 1] = {
          source_col1 = col,
          source_col2 = col + #token_text,
          text = token_text,
          font = style.syntax_fonts[syntax_type],
          color = style.syntax[syntax_type] or style.syntax.normal,
        }
        col = col + #token_text
      end
    end
  end
  if col <= #text then
    fragments[#fragments + 1] = {
      source_col1 = col,
      source_col2 = #text + 1,
      text = text:sub(col),
      font = style.syntax_fonts.normal,
      color = style.syntax.normal,
    }
  end
  return fragments
end

local function fenced_code_content_render_line(view, line, text, fenced)
  local owner = view.__markdown_live_owner
  local service = owner and owner.fence_service
  -- Offscreen sliced wrapping only needs monospace geometry; keep syntax
  -- highlighting demand-driven for visible fences instead of queueing every
  -- code block in a long document and thrashing the cache.
  local entry
  if service then
    if view.__async_wrap_background_pass then
      entry = service:peek_line_tokens(fenced, line)
    else
      entry = service:line_tokens(fenced, line, 100)
    end
  end
  local opening = view.buffer.lines[fenced.source.line1]
  local retained = owner and owner.fence_presentations and owner.fence_presentations[line]
  local retained_render = retained and retained.render_line
  local fragments
  if not entry and retained_render and retained.source_text == text
    and retained_render.markdown_fence_source == opening
  then
    -- Semantic readiness does not imply token readiness. Keep display colors
    -- until the tokenizer can replace them, without exposing stale tokens.
    fragments = retained_render.fragments
  elseif retained then
    owner.fence_presentations[line] = nil
  end
  local render = {
    source_text = text,
    x_offset = view:get_font():get_width(" "),
    text_row_height = fenced_code_line_height(view),
    markdown_code_block = true,
    markdown_fence_source = opening,
    fragments = fragments or fenced_code_fragments(text, entry),
  }
  local callout = callout_runtime.for_line(view, line)
  if callout then
    render.x_offset = callout_runtime.content_inset(view, callout)
    render.callout_record = callout
    render.callout_semantic_id = callout.semantic_id
  end
  return render
end

function decoration_provider:line_background_descriptor(view, line)
  if view_in_source_mode(view) then return nil end
  local owner = view.__markdown_live_owner
  local callout = callout_runtime.for_line(view, line)
  local pending_callouts = owner and owner.presentation_snapshot
    and owner.presentation_snapshot.callouts
    or owner and owner.pending_callouts
  if not callout and pending_callouts and pending_callouts[line] then
    callout = pending_callouts[line]
  end
  if not callout then return nil end
  local palette = callout.palette or callouts.palette(style, callout.canonical_type)
  if not palette then return nil end
  local fold = owner and owner.callout_folds
    and owner.callout_folds[callout.semantic_id]
  local line2 = fold and fold.collapsed and callout.line1 or callout.line2
  local x_offset = math.floor((8 + (callout.nesting_depth - 1) * 16) * SCALE)
  local background = palette.background
  local fenced = fenced_code_for_line(view, line)
  if fenced then
    local owner = view.__markdown_live_owner
    local service = owner and owner.fence_service
    if service and not fenced_code_delimiter_kind(view, fenced, line)
      and not service:peek_line_tokens(fenced, line)
    then
      service:line_tokens(fenced, line, 100)
    end
    background = style.markdown_live_code_background
  elseif indented_code_for_line(view, line) then
    background = style.markdown_live_code_background
  end
  return {
    kind = "markdown-callout-card",
    semantic_id = callout.semantic_id,
    canonical_type = callout.canonical_type,
    nesting_depth = callout.nesting_depth,
    color = background,
    rail_color = palette.accent,
    rail_width = math.max(2, math.floor(3 * SCALE)),
    radius = math.max(3, math.floor(6 * SCALE)),
    x_offset = x_offset,
    -- The card ends at the wrap width. Its text wraps `padding_x` before that.
    width = math.max(1, math.min(
      image_available_width(view),
      view.wrapped_settings and view.wrapped_settings.width or math.huge
    ) - x_offset),
    first = line == callout.line1,
    last = line == line2,
  }
end

function edit_visual_projection.blank_after_preview_item_in_code(view, line)
  -- Indented-code ranges can include blanks after a preview-only list item.
  -- Those blanks follow the item's presentation, not the code background.
  local source = view.buffer.lines[line] or ""
  if source:find("%S") then return false end
  local owner = view.__markdown_live_owner
  local code = indented_code_for_line(view, line)
  if not code and not (owner and owner.pending_indented_lines
    and owner.pending_indented_lines[line])
  then return false end

  local first = code and code.source.line1 or 1
  local previous = line - 1
  while previous >= first and not (view.buffer.lines[previous] or ""):find("%S") do
    previous = previous - 1
  end
  if previous < first then return false end
  local prior_source = source_line_text(view, previous)
  if not edit_visual_projection.preview_list_item_for_line(
    view, previous, prior_source
  ) then return false end
  local prior_code = indented_code_for_line(view, previous)
  return prior_code ~= nil or owner and owner.pending_indented_lines
    and owner.pending_indented_lines[previous] == true or false
end

semantic_line_background = function(view, line)
  local mask = live._line_mask(view, line)
  if mask and live._band(mask, live._LM_BG) == 0 then return nil end
  local text = source_line_text(view, line)
  if edit_visual_projection.blank_after_preview_item_in_code(view, line) then return nil end
  if edit_visual_projection.preview_list_item_for_line(view, line, text) then
    return nil
  end
  if line_in_semantic_comment(view, line) then
    return nil
  end
  local fenced = fenced_code_for_line(view, line)
  if fenced then
    local owner = view.__markdown_live_owner
    local service = owner and owner.fence_service
    if service and not fenced_code_delimiter_kind(view, fenced, line)
      and not service:peek_line_tokens(fenced, line)
    then
      service:line_tokens(fenced, line, 100)
    end
    if callout_runtime.for_line(view, line) then return nil end
    return style.markdown_live_code_background
  end
  if indented_code_for_line(view, line) then
    if callout_runtime.for_line(view, line) then return nil end
    return style.markdown_live_code_background
  end
  if not callout_runtime.for_line(view, line) then
    for _, node in ipairs(semantic_line(view, line) or {}) do
      if node.type == "quote" then
        return style.markdown_live_quote_background
      end
    end
  end
  return nil
end

function decoration_provider:line_background(view, line)
  if view_in_source_mode(view) then return nil end
  local mask = live._line_mask(view, line)
  if mask and live._band(mask, live._LM_BG) == 0 then return nil end
  if edit_visual_projection.blank_after_preview_item_in_code(view, line) then return nil end
  local owner = view.__markdown_live_owner
  local model = owner and owner.semantic_model
  local semantics_pending = model and (
    model.status == "pending" or model.published_revision ~= view.buffer.text_revision
  )
  if semantics_pending then
    local pending = pending_render(view, line)
    if pending and pending.background then return pending.background end
    if pending and (pending.render_line.markdown_pending_code_background
      or pending.render_line.markdown_code_block)
    then
      return style.markdown_live_code_background
    end
    if pending and pending.provenance == "retained"
      and owner.fence_service and owner.fence_service:contains_line(line)
    then
      return style.markdown_live_code_background
    end
    if not pending and not owner.reload_projection_revision
      and owner.fence_service and owner.fence_service:contains_line(line)
    then
      return style.markdown_live_code_background
    end
    if owner.pending_indented_lines and owner.pending_indented_lines[line] then
      return style.markdown_live_code_background
    end
  end
  return semantic_line_background(view, line)
end

function decoration_provider:line_number_visible(view)
  if view_in_source_mode(view) then return nil end
  return false
end

function decoration_provider:line_number_gutter_visible(view)
  if view_in_source_mode(view) then return nil end
  return false
end

provider_generation_state = function(view)
  -- Wrapped-row topology is tracked by Editor's metric signature. It is not
  -- a Markdown presentation change: coupling it to this generation made a
  -- local wrap splice look like a buffer-wide metric invalidation.
  local owner = view.__markdown_live_owner
  local semantic_pending_line = owner and owner.semantic_pending_line
  local semantic_adoption_generation = owner and owner.semantic_adoption_generation
  local cache = view.__markdown_live_provider_generation_state
  local snapshot_kind = core.render_frame_active and "frame"
    or core.ui_snapshot_active and "ui"
    or (view.__async_wrap_background_pass and "wrap-slice") or nil
  local snapshot_id = snapshot_kind == "frame" and core.render_frame_id
    or snapshot_kind == "ui" and core.ui_snapshot_id
    or (snapshot_kind == "wrap-slice" and view.__async_wrap_slice_id) or nil
  if cache and snapshot_id
    and cache.snapshot_kind == snapshot_kind
    and cache.snapshot_id == snapshot_id
    and cache.presentation_generation == view:get_presentation_layout_generation()
    and cache.theme_generation == (core.color_theme_generation or 0)
    and cache.scale == SCALE
    and cache.interactive_tables == (config.markdown_live_interactive_tables == true)
    and cache.semantic_pending_line == semantic_pending_line
    and cache.semantic_adoption_generation == semantic_adoption_generation
  then
    return cache
  end
  local presentation_generation = view:get_presentation_layout_generation()
  local theme_generation = core.color_theme_generation or 0
  local body_font = style.markdown_body_font
  local body_font_size = view:get_font():get_size()
  local scrollbar_width = view.v_scrollbar.expanded_size or style.expanded_scrollbar_size
  local padding_x = style.padding.x
  local prose_typography_unchanged = cache and cache.prose_fonts ~= nil
  if prose_typography_unchanged then
    for _, name in ipairs(PROSE_FONT_ROLE_NAMES) do
      local font = style[name]
      local cached = cache.prose_fonts[name]
      if not cached or cached.font ~= font or cached.size ~= font:get_size() then
        prose_typography_unchanged = false
        break
      end
    end
  end
  if cache
    and cache.presentation_generation == presentation_generation
    and cache.theme_generation == theme_generation
    and cache.body_font == body_font
    and prose_typography_unchanged
    and cache.body_font_size == body_font_size
    and cache.scrollbar_width == scrollbar_width
    and cache.padding_x == padding_x
    and cache.interactive_tables == (config.markdown_live_interactive_tables == true)
    and cache.scale == SCALE
    and cache.line_height == config.line_height
    and cache.heading_line_height == config.markdown_live_heading_line_height
    and cache.semantic_pending_line == semantic_pending_line
    and cache.semantic_adoption_generation == semantic_adoption_generation
  then
    cache.snapshot_kind = snapshot_kind
    cache.snapshot_id = snapshot_id
    return cache
  end
  local prose_fonts = {}
  local prose_typography = {}
  for _, name in ipairs(PROSE_FONT_ROLE_NAMES) do
    local font = style[name]
    local size = font:get_size()
    prose_fonts[name] = { font = font, size = size }
    prose_typography[#prose_typography + 1] = tostring(font)
    prose_typography[#prose_typography + 1] = tostring(size)
  end
  cache = {
    snapshot_kind = snapshot_kind,
    snapshot_id = snapshot_id,
    presentation_generation = presentation_generation,
    theme_generation = theme_generation,
    body_font = body_font,
    prose_fonts = prose_fonts,
    prose_typography_signature = table.concat(prose_typography, ":"),
    body_font_size = body_font_size,
    scrollbar_width = scrollbar_width,
    padding_x = padding_x,
    interactive_tables = config.markdown_live_interactive_tables == true,
    scale = SCALE,
    line_height = config.line_height,
    heading_line_height = config.markdown_live_heading_line_height,
    semantic_pending_line = semantic_pending_line,
    semantic_adoption_generation = semantic_adoption_generation,
  }
  cache.typography_generation = cache.prose_typography_signature
    .. ":code-size:" .. tostring(body_font_size)
    .. ":scale:" .. tostring(SCALE)
    .. ":line-height:" .. tostring(config.line_height)
    .. ":heading-line-height:" .. tostring(config.markdown_live_heading_line_height)
  view.__markdown_live_provider_generation_state = cache
  return cache
end

function provider:generation_seed(view)
  return provider_generation_state(view)
end

local function provider_metric_generation(view)
  perf_frame_add("markdown_live_provider_generation_requests", 1)
  local state = provider_generation_state(view)
  if state.metric_generation then
    perf_frame_add("markdown_live_provider_generation_cache_hits", 1)
    return state.metric_generation
  end
  local font = live_fonts.body(view)
  local geometry_context = view.__centered_editor_in_geometry and "centered" or "host"
  perf_frame_add("markdown_live_provider_generation_calls", 1)
  perf_frame_add(
    geometry_context == "centered"
      and "markdown_live_provider_generation_centered_calls"
      or "markdown_live_provider_generation_host_calls",
    1
  )
  perf_detail(string.format(
    "markdown_live_provider_geometry:%s:view_width=%d",
    geometry_context, math.floor(tonumber(view.size and view.size.x) or 0)
  ), 1)
  -- `live_fonts.body()` may return a fresh size-adjusted copy. Keying
  -- by that temporary object's identity makes an unchanged layout look new
  -- whenever wrapping is locally refreshed.
  -- The view width is not part of this generation. A width change rebuilds
  -- only the lines laid out for a width; see `provider:line_render_current`.
  state.metric_generation = state.typography_generation .. ":" .. tostring(font:get_size())
    .. ":interactive-tables:" .. tostring(state.interactive_tables)
  return state.metric_generation
end

function provider:metric_generation(view)
  -- A wrapped view remeasures its rows after every width change. An
  -- unwrapped view must remeasure tables and images, whose height follows
  -- the width.
  if view.wrapped_settings then return provider_metric_generation(view) end
  return provider_metric_generation(view) .. ":width:" .. layout_width_key(view)
end

function provider:generation(view)
  local state = provider_generation_state(view)
  if state.generation then return state.generation end
  state.generation = provider_metric_generation(view)
    -- Text transactions and semantic publications invalidate their changed
    -- lines directly. Model status and revision are not global layout state.
    -- Including them here rebuilt every row for a one-character task toggle.
    .. ":semantic-pending-line:" .. tostring(state.semantic_pending_line)
    .. ":semantic-adoption-generation:" .. tostring(state.semantic_adoption_generation)
  return state.generation
end

function provider:line_generation(view, line)
  if view_in_source_mode(view) then return "source" end
  local owner = view.__markdown_live_owner
  local pending
  if owner and (owner.reload_frozen_lines or owner.presentation_snapshot
    or (owner.pending_lines and next(owner.pending_lines))
    or owner.pre_edit_transaction)
  then
    pending = pending_render(view, line)
  end
  local fence_generation = ""
  local mask = live._line_mask(view, line)
  local fenced
  if not mask or live._band(mask, live._LM.CODE_FENCED) ~= 0 then
    fenced = fenced_code_for_line(view, line)
    if fenced and owner and owner.fence_service then
      fence_generation = ":fence:" .. tostring(owner.fence_service:line_generation(fenced, line))
    end
  end
  local semantic_state = ""
  if owner and not pending and owner.semantic_pending_line
    and line >= owner.semantic_pending_line
  then
    semantic_state = ":semantic-pending:" .. tostring(view.buffer.text_revision)
  elseif owner and owner.semantic_adoption_line
    and line >= owner.semantic_adoption_line
  then
    semantic_state = ":semantic-adopt:" .. tostring(owner.semantic_adoption_generation or 0)
  end
  local context = view.__markdown_live_line_generation_context or {}
  view.__markdown_live_line_generation_context = context
  context.line = line
  context.pending = pending or false
  context.owner = owner or false
  context.fenced = fenced or false
  local table_source = (not mask or live._band(mask, live._LM.TABLE) ~= 0)
    and markdown_tables.shows_source(view, line)
  if fence_generation == "" and semantic_state == "" and not table_source
    and not (pending and not pending.kept)
  then
    local state = provider_generation_state(view)
    if not state.default_line_generation then
      state.default_line_generation = "font:" .. self:generation(view)
    end
    return state.default_line_generation
  end
  return "font:" .. self:generation(view)
    .. fence_generation
    .. semantic_state
    .. (table_source and ":table-source" or "")
    .. (pending and not pending.kept and ":pending:" .. tostring(pending.revision) or "")
end

function provider:on_text_transaction(view, transaction, line1, line2)
  if not line1 then return nil end
  local table_line1, table_line2
  local table_cache = view.__markdown_live_table_layout_cache
  for id, layout in pairs(table_cache and table_cache.layouts or {}) do
    if layout then
      for _, range in ipairs(transaction and transaction.changed_ranges or {}) do
        local old_line1 = range.old_line1 or range.new_line1 or line1
        local old_line2 = range.old_line2 or old_line1
        if old_line2 >= layout.line1 and old_line1 <= layout.line2 then
          table_line1 = math.min(table_line1 or layout.line1, layout.line1)
          table_line2 = math.max(table_line2 or layout.line2, layout.line2)
          table_cache.layouts[id] = nil
          break
        end
      end
    end
  end
  local owner = view.__markdown_live_owner
  local external_reload = transaction and transaction.type == "load"
  if owner and not external_reload then
    presentation_snapshot.begin(view, transaction)
  end
  if owner and external_reload then
    -- Keep the visible presentation frozen while the replacement semantic
    -- model is pending. The frozen rows are display-only snapshots with all
    -- edit and mouse callbacks removed by clone_render_line().
    owner.reload_frozen_lines = owner.pre_edit_lines
    owner.pending_lines = {}
    owner.pending_indented_lines = {}
    owner.pending_indented_sources = {}
    owner.pending_callouts = {}
    owner.semantic_pending_line = 1
    owner.semantic_pending_wrap_line = 1
    owner.pre_edit_lines = nil
    owner.pre_edit_transaction = nil
    owner.pre_edit_revision = nil
    owner.pre_edit_capture = nil
    local reload_anchor = owner.pre_edit_anchor
    owner.pre_edit_anchor = nil
    owner.reload_viewport_anchor = reload_anchor
    owner.pending_visible_line1, owner.pending_visible_line2 =
      pending_capture_visible_range(view, owner)
    owner.reload_projection_revision = view.buffer.text_revision
    local frozen_count = 0
    for _ in pairs(owner.reload_frozen_lines or {}) do
      frozen_count = frozen_count + 1
    end
    core.log_quiet(
      "Markdown Live Preview froze %d visible line(s) for loaded revision %d",
      frozen_count, view.buffer.text_revision
    )
  elseif owner and owner.reload_projection_revision then
    owner.reload_projection_revision = view.buffer.text_revision
  end
  local pre_edit_lines = owner and owner.pre_edit_lines
  if owner then
    owner.link_targets_changed_revision =
      edit_projection.transaction_changes_link_targets(
        view.buffer, transaction, pre_edit_lines
      ) and view.buffer.text_revision or nil
    owner.publication_link_targets_changed = owner.publication_link_targets_changed
      or owner.link_targets_changed_revision ~= nil
    -- A letter edit outside a shared input cannot change its signature.
    -- Check both boundaries: removing a letter can join two delimiters.
    for _, range in ipairs(transaction and transaction.changed_ranges or {}) do
      local line = range.old_line1
      local previous = pre_edit_lines and pre_edit_lines[line]
      if previous and previous.publication_input == "unknown" then
        owner.publication_inputs_uncertain = true
      end
      local current = line and source_line_text(view, range.new_line1 or line)
      local local_input = previous and not previous.publication_input
        and owner.link_targets_changed_revision == nil
        and range.old_line2 == line and (range.line_delta or 0) == 0
        and #previous.source_text < LONG_SOURCE_LINE and #current < LONG_SOURCE_LINE
      if local_input then
        local old = previous.source_text
        local first, last_old, last_new = 1, #old, #current
        while first <= last_old and first <= last_new
          and old:byte(first) == current:byte(first) do first = first + 1 end
        while last_old >= first and last_new >= first
          and old:byte(last_old) == current:byte(last_new)
        do last_old, last_new = last_old - 1, last_new - 1 end
        local boundary = old:sub(math.max(1, first - 1), last_old + 1)
          .. current:sub(math.max(1, first - 1), last_new + 1)
        -- Only space and tab are plain whitespace. Other whitespace can
        -- change ordered numbering without matching a source list prefix.
        local_input = not boundary:find("[^%w \t%.,!?;:'\"%-]")
          and old:match("^[ \t]*") == current:match("^[ \t]*")
          and not old:match("^%s*$") and not current:match("^%s*$")
          and not edit_visual_projection.source_list_prefix(old)
          and not edit_visual_projection.source_list_prefix(current)
          and not current:match("^%s*%[")
      end
      if not local_input then
        owner.publication_inputs_dirty = true
        if not previous or previous.publication_input ~= true then
          owner.publication_inputs_uncertain = true
        end
      end
    end
    if not (transaction and next(transaction.changed_ranges or {})) then
      owner.publication_inputs_dirty = true
      owner.publication_inputs_uncertain = true
    end
  end
  local line_structure_changed = false
  for _, edit in ipairs(transaction and transaction.edits or {}) do
    if edit.line1 ~= edit.line2 or (edit.text or ""):find("\n", 1, true) then
      line_structure_changed = true
      break
    end
  end
  if not line_structure_changed then
    for _, range in ipairs(transaction and transaction.changed_ranges or {}) do
      if (range.line_delta or 0) ~= 0 then
        line_structure_changed = true
        break
      end
    end
  end
  capture_edit_projection(view, transaction)
  owner = view.__markdown_live_owner
  local fence_line1, fence_line2
  if owner and owner.fence_service then
    local cached_fence_lines = {}
    local opening_changed = false
    for _, edit in ipairs(transaction and transaction.edits or {}) do
      if owner.fence_service:is_opening_line(edit.line1 or -1) then
        opening_changed = true
        break
      end
    end
    fence_line1, fence_line2 = owner.fence_service:on_text_transaction(transaction)
    if not opening_changed and fence_line1 then
      for cached_line, captured in pairs(pre_edit_lines or {}) do
        local source = source_line_text(view, cached_line)
        if captured.fenced and captured.render_line and captured.source_text == source then
          cached_fence_lines[cached_line] = {
            revision = view.buffer.text_revision,
            source_text = source,
            render_line = captured.render_line,
          }
        end
      end
      local cached_lines = view.__line_render_cache and view.__line_render_cache.lines or {}
      for cached_line = fence_line1, fence_line2 or fence_line1 do
        local cached = cached_lines[cached_line]
        local render = cached and cached.render_line or nil
        if render and render.markdown_code_block
          and owner.fence_service:contains_line(cached_line)
        then
          local source = source_line_text(view, cached_line)
          if render and render.source_text == source then
            cached_fence_lines[cached_line] = {
              revision = view.buffer.text_revision,
              source_text = source,
              render_line = render,
            }
          end
        end
      end
    end
    if fence_line1 then
      owner.pending_lines = owner.pending_lines or {}
      for cached_line, cached in pairs(cached_fence_lines) do
        if cached_line >= fence_line1 and cached_line <= (fence_line2 or fence_line1)
          and not owner.pending_lines[cached_line]
        then
          cached.render_line = clone_render_line(cached.render_line)
          edit_visual_projection.store_pending_render(owner, cached_line, cached)
        end
      end
    end
  end
  if table_line1 then
    local owner = view.__markdown_live_owner
    for line, entry in pairs(owner and owner.pending_lines or {}) do
      if entry.render_line and entry.render_line.table_row then
        owner.pending_lines[line] = nil
      end
    end
    local source_line1, source_line2 = markdown_tables.source_bounds(
      view, table_line1
    )
    if source_line1 then
      local pending_node = {
        id = "interactive-table:transaction:" .. tostring(source_line1)
          .. ":" .. tostring(view.buffer.text_revision),
        source = {
          line1 = source_line1, col1 = 1,
          line2 = source_line2,
          col2 = #(view.buffer.lines[source_line2] or ""),
        },
      }
      local published = 0
      for row_line = source_line1, source_line2 do
        local rebuilt = interactive_table_render_line(
          view, pending_node, row_line, true
        )
        if publish_pending_table_row(view, row_line, rebuilt) then
          published = published + 1
        end
      end
      core.log_quiet(
        "Markdown Interactive Table Editing retained %d rendered row(s) through revision %d",
        published, view.buffer.text_revision
      )
    end
  end
  local structural_change = transaction and transaction.type == "load"
    or line_structure_changed
  -- Fence token state can change through the rest of one fenced block. It
  -- does not change Markdown structure after that block. Keep its invalidation
  -- in the bounded provider range returned below.
  local suffix_changed = structural_change
  if not suffix_changed then
    local affected_line1 = math.min(table_line1 or math.huge, fence_line1 or math.huge)
    local affected_line2 = math.max(table_line2 or -math.huge, fence_line2 or -math.huge)
    core.log_quiet(
      "Markdown Live Preview transaction revision=%d type=%s structural=false changed=%s-%s provider=%s-%s pending=%d",
      view.buffer.text_revision, tostring(transaction and transaction.type),
      tostring(line1), tostring(line2),
      tostring(affected_line1 ~= math.huge and affected_line1 or nil),
      tostring(affected_line2 ~= -math.huge and affected_line2 or nil),
      (function()
        local count = 0
        for _ in pairs(owner and owner.pending_lines or {}) do count = count + 1 end
        return count
      end)()
    )
    edit_visual_projection.restore_edit_anchor(view, transaction)
    return affected_line1 ~= math.huge and affected_line1 or nil,
      affected_line2 ~= -math.huge and affected_line2 or nil,
      true
  end
  local context_line1 = math.min(line1, fence_line1 or line1)
  if owner then
    owner.semantic_pending_line = math.min(
      owner.semantic_pending_line or context_line1, context_line1
    )
    owner.semantic_pending_wrap_line = math.min(
      owner.semantic_pending_wrap_line or context_line1, context_line1
    )
  end
  local affected_line1 = math.min(
    context_line1, table_line1 or context_line1, fence_line1 or context_line1
  )
  local affected_line2 = math.max(line1, table_line2 or line1, fence_line2 or line1)
  local pending_count = 0
  for _ in pairs(owner and owner.pending_lines or {}) do pending_count = pending_count + 1 end
  core.log_quiet(
    "Markdown Live Preview transaction revision=%d type=%s structural=%s changed=%s-%s provider=%s-%s pending=%d pending_from=%s",
    view.buffer.text_revision, tostring(transaction and transaction.type),
    tostring(structural_change),
    tostring(line1), tostring(line2),
    tostring(affected_line1), tostring(affected_line2), pending_count,
    tostring(owner and owner.semantic_pending_line)
  )
  edit_visual_projection.restore_edit_anchor(view, transaction)
  return affected_line1,
    affected_line2,
    true
end

local function heading_content_fragments(view, text, heading, font, reveal_units, mask)
  if mask == live._LM.HEADING and not view.markdown_path_links
    and not text:find("[", 1, true)
  then
    if heading.content_col1 < heading.content_col2 then
      return {
        {
          source_col1 = heading.content_col1,
          source_col2 = heading.content_col2,
          text = heading.text,
          font = font,
          color = style.text,
        },
      }
    end
    return {}
  end
  local fragments, occupied = {}, {}
  local italic_font = live_fonts.heading_italic(view, heading.level)
  for _, fragment in ipairs(semantic_link_fragments(view, text, heading.line, reveal_units, {
    base_font = font,
    base_bold = true,
    base_italic_font = italic_font,
  })) do
    if fragment.source_col1 >= heading.content_col1 and fragment.source_col2 <= heading.content_col2 then
      add_fragment(fragments, occupied, fragment)
    end
  end
  for _, fragment in ipairs(semantic_formatting_fragments(view, text, heading.line, reveal_units, {
    col1 = heading.content_col1,
    col2 = heading.content_col2,
    base_font = font,
    base_bold = true,
    base_italic_font = italic_font,
    color = style.text,
  })) do
    add_fragment(fragments, occupied, fragment)
  end
  table.sort(fragments, function(a, b) return a.source_col1 < b.source_col1 end)
  local normalized, cursor = {}, heading.content_col1
  for _, fragment in ipairs(fragments) do
    if cursor < fragment.source_col1 then
      normalized[#normalized + 1] = {
        source_col1 = cursor, source_col2 = fragment.source_col1,
        text = text:sub(cursor, fragment.source_col1 - 1), font = font, color = style.text,
      }
    end
    normalized[#normalized + 1] = fragment
    cursor = math.max(cursor, fragment.source_col2)
  end
  if cursor < heading.content_col2 then
    normalized[#normalized + 1] = {
      source_col1 = cursor, source_col2 = heading.content_col2,
      text = text:sub(cursor, heading.content_col2 - 1), font = font, color = style.text,
    }
  end
  return normalized
end

local function heading_fragments(view, text, heading, font, reveal_units, revealed, mask)
  revealed = revealed or heading.text == ""
  local fragments = {}
  local function marker(col1, col2)
    return {
      source_col1 = col1, source_col2 = col2,
      text = revealed and text:sub(col1, col2 - 1) or nil,
      hidden = not revealed or nil,
      font = font, color = style.markdown_live_heading_marker,
      -- Retained fragments use the same reveal range as semantic rendering.
      -- An empty heading keeps its marker visible even without a selection.
      markdown_reveal_col1 = heading.text ~= "" and 1 or nil,
      markdown_reveal_col2 = heading.text ~= "" and #text + 1 or nil,
    }
  end
  if heading.content_col1 > 1 then
    fragments[#fragments + 1] = marker(1, heading.content_col1)
  end
  for _, fragment in ipairs(heading_content_fragments(view, text, heading, font, reveal_units, mask)) do fragments[#fragments + 1] = fragment end
  if heading.content_col2 < #text + 1 then
    fragments[#fragments + 1] = marker(heading.content_col2, #text + 1)
  end
  return fragments
end

heading_render_line = function(view, text, heading, reveal_units, mask)
  local font = live_fonts.heading(view, heading.level)
  local text_row_height = math.max(
    live_fonts.body_line_height(view),
    live_fonts.heading_text_row_height(view, heading.level)
  )
  local heading_revealed = reveal_unit_matches(
    reveal_units, heading.semantic_id, heading.source_col1, heading.source_col2
  )
  return prose_render_line(view, text, {
    source_text = text,
    markdown_heading_level = heading.level,
    text_row_height = text_row_height,
    first_row_content_y_offset = live_fonts.block_gap(view),
    highlight_height = text_row_height,
    caret_height = text_row_height,
    semantic_id = heading.semantic_id,
    semantic_generation = heading.semantic_generation,
    fragments = heading_fragments(view, text, heading, font, reveal_units, heading_revealed, mask),
  })
end

local function block_spacing_after(view, line)
  local mask = live._line_mask(view, line)
  if mask and live._band(mask, live._LM.TABLE) == 0 then return 0 end
  local text = source_line_text(view, line)
  local next_text = source_line_text(view, line + 1)
  if text:match("^%s*$") or next_text == "" or next_text:match("^%s*$") then
    return 0
  end
  local table_node = table_for_line(view, line)
  if table_node then
    local next_table = table_for_line(view, line + 1)
    if not next_table or next_table.id ~= table_node.id then
      return live_fonts.block_gap(view)
    end
  end
  return 0
end

local function final_visual_row_for_line(view, line, entry)
  if not view.wrapped_settings then return true end
  return entry and entry.row_in_line == view:get_visual_row_count_for_line(line)
end

local function with_block_spacing(view, line, entry, height, render_line)
  if not height then return height end
  local leading_spacing = tonumber(render_line.first_row_content_y_offset) or 0
  if leading_spacing and leading_spacing > 0
    and (not entry or entry.row_in_line == 1)
  then
    height = height + leading_spacing
  end
  if final_visual_row_for_line(view, line, entry) then
    height = height + (render_line.final_row_spacing or 0)
      + (render_line.final_row_padding or 0)
  end
  return height
end

local function compute_line_height(view, line, entry)
  if view_in_source_mode(view) then return nil end
  local wrapped = line_is_wrapped(view, line)
  -- Resolve the presentation once through Editor's line cache. Metrics and
  -- drawing now consume the same fragment/widget/layout plan instead of
  -- independently rebuilding headings, images, tables, and inline spans.
  local render_line = view:get_line_render(line)
  if not render_line then return view:get_line_height() end
  if render_line.metric_height then return render_line.metric_height end
  local body_height = render_line.text_row_height
    or live_fonts.body_line_height(view)
  if wrapped then
    local final_row = entry and entry.row_in_line
      and entry.row_in_line == view:get_visual_row_count_for_line(line)
    local height = body_height
    if final_row then
      height = math.max(height, render_line_metric_height(view, render_line))
    end
    return with_block_spacing(view, line, entry, height, render_line)
  end
  if render_line.layout_height then
    return with_block_spacing(
      view, line, entry, render_line.layout_height, render_line
    )
  end
  if render_line.table_row_height then
    return with_block_spacing(
      view, line, entry, render_line.table_row_height, render_line
    )
  end
  local height = math.max(body_height, render_line_metric_height(view, render_line))
  return with_block_spacing(view, line, entry, height, render_line)
end

function provider:line_height(view, line, entry)
  return compute_line_height(view, line, entry)
end

---Resolve one logical line once for a visual-metric pass. Wrapped body rows
---share a height; only the final row can add widgets or block spacing.
---TextView owns the measurement cache. Pending edits retain render plans,
---not a second height cache that can override the plan used for drawing.
function provider:line_metrics_for_render_line(view, render_line, row_count)
  if view_in_source_mode(view) then return nil end
  if not render_line then
    local h = view:get_line_height()
    return h, h, h
  end
  if render_line.metric_height then
    local h = render_line.metric_height
    return h, h, h
  end
  local body_height = render_line.text_row_height or live_fonts.body_line_height(view)
  local leading = tonumber(render_line.first_row_content_y_offset) or 0
  if leading < 0 then leading = 0 end
  local trailing = (render_line.final_row_spacing or 0) + (render_line.final_row_padding or 0)
  if (row_count or 1) > 1 then
    local first_h = body_height + leading
    local final_h = math.max(body_height, render_line_metric_height(view, render_line)) + trailing
    return first_h, body_height, final_h
  end
  local base = render_line.layout_height
    or render_line.table_row_height
    or math.max(body_height, render_line_metric_height(view, render_line))
  local h = base + leading + trailing
  return h, h, h
end

function provider:line_metrics(view, line, row_count)
  if view_in_source_mode(view) then return nil end
  row_count = math.max(1, row_count or 1)
  local render_line = view:get_line_render(line)
  local first_h, mid_h, final_h = self:line_metrics_for_render_line(view, render_line, row_count)
  if not first_h then return nil end
  return row_count == 1 and { row_count = 1, height = first_h } or {
    row_count = row_count,
    first_height = first_h,
    height = mid_h,
    final_height = final_h,
  }
end

local sparse_metric_node_types = {
  heading = true,
  frontmatter = true,
  quote = true,
  code_fenced = true,
  code_indented = true,
  html = true,
  link_reference = true,
  table = true,
  table_header = true,
  table_row = true,
  table_cell = true,
  thematic_break = true,
  image = true,
  embed = true,
  math = true,
}

---Describe the small set of unwrapped lines whose Markdown presentation can
---differ from the body-row height. Editor can initialize every ordinary
---prose row from the default and ask line_height only for these exceptions.
function provider:sparse_line_metrics(view)
  if view_in_source_mode(view) or view.wrapped_settings then return nil end
  local instance = current_semantic_model(view)
  local owner = view.__markdown_live_owner
  if not instance then
    local snapshot = owner and owner.presentation_snapshot
    if snapshot and snapshot.sparse_lines then
      for line in pairs(owner.pending_lines or {}) do
        snapshot.sparse_lines[line] = true
      end
      return {
        complete = true,
        default_height = live_fonts.body_line_height(view),
        lines = snapshot.sparse_lines,
      }
    end
    local projected = markdown_model.peek(view.buffer)
    if projected and projected.result and projected.status == "pending"
      and presentation_snapshot.changes(view)
    then
      local nodes, reason = projected:nodes_for_lines(
        1, projected.published_line_count or #view.buffer.lines,
        { limit = 100000, allow_pending_result = true }
      )
      if nodes and reason ~= "limit" then
        local lines = {}
        for _, node in ipairs(nodes) do
          if sparse_metric_node_types[node.type] then
            local source = node.source
            local line1 = source and presentation_snapshot.map_published_line(
              view, source.line1
            )
            local line2 = source and presentation_snapshot.map_published_line(
              view, source.line2
            )
            if line1 and line2
              and line1 - source.line1 == line2 - source.line2
            then
              line1 = math.max(1, line1)
              line2 = math.min(#view.buffer.lines, line2)
              for line = line1, line2 do lines[line] = true end
            end
          end
        end
        for line in pairs(owner.pending_lines or {}) do lines[line] = true end
        if snapshot then snapshot.sparse_lines = lines end
        return {
          complete = true,
          default_height = live_fonts.body_line_height(view),
          lines = lines,
        }
      end
    end
    return nil
  end
  local nodes, reason = instance:nodes_for_lines(1, #view.buffer.lines, {
    limit = 100000,
  })
  if not nodes or reason == "limit" then return nil end
  local lines = {}
  for _, node in ipairs(nodes) do
    if sparse_metric_node_types[node.type] then
      local line1 = math.max(1, node.source.line1 or 1)
      local line2 = math.min(#view.buffer.lines, node.source.line2 or line1)
      for line = line1, line2 do lines[line] = true end
    end
  end
  return {
    complete = true,
    default_height = live_fonts.body_line_height(view),
    lines = lines,
  }
end

local function record_raw_fallback(view, line, reason)
  local owner = view.__markdown_live_owner
  if not owner then return end
  local revision = view.buffer.text_revision
  local record = owner.raw_fallback_record
  if not record or record.revision ~= revision then
    record = { revision = revision, lines = {}, count = 0, line1 = line, line2 = line }
    owner.raw_fallback_record = record
  end
  if record.lines[line] then return end
  record.lines[line] = reason or true
  record.count = record.count + 1
  record.line1 = math.min(record.line1, line)
  record.line2 = math.max(record.line2, line)
  if record.count == 1 or record.count == 10 or record.count % 50 == 0 then
    local instance = markdown_model.peek(view.buffer)
    core.log_quiet(
      "Markdown Live Preview RAW FALLBACK revision=%d line=%d reason=%s count=%d range=%d-%d model=%s published_revision=%s pending_from=%s pending=%s",
      revision, line, tostring(reason), record.count, record.line1, record.line2,
      tostring(instance and instance.status),
      tostring(instance and instance.published_revision),
      tostring(owner.semantic_pending_line),
      tostring(pending_render(view, line) ~= nil)
    )
  end
end

local function remeasure_projected_line(view, line, entry)
  local previous = entry.render_line
  local text = entry.source_text
  local render = clone_render_line(previous)
  local function current_font(font)
    local measurement = view.__markdown_live_font_measurements
      and view.__markdown_live_font_measurements[font]
    if not measurement then return font end
    local anchor_size = measurement.anchor == "scale" and SCALE
      or measurement.anchor == "code" and view:get_font():get_size()
      or live_fonts.body(view):get_size()
    local size = render.markdown_heading_level
      and live_fonts.heading(view, render.markdown_heading_level):get_size()
      or measurement.factor * anchor_size
    local current = live_fonts.scaled(view, measurement.source, size)
    if current ~= measurement.source then
      view.__markdown_live_font_measurements[current] = measurement
    end
    return current
  end
  for _, fragment in ipairs(render.fragments or {}) do
    fragment.font = current_font(fragment.font)
  end
  render.continuation_indent_font = current_font(render.continuation_indent_font)
  render.text_row_height = previous.markdown_code_block and fenced_code_line_height(view) or nil
  render.caret_height = nil
  render.metric_height = nil
  render.position_rows = nil
  render.layout_height = nil
  render.first_row_content_y_offset = nil
  render.final_row_padding = nil
  render.wrap_right_inset = nil
  if render.markdown_code_block then
    render.caret_height = render.text_row_height
    render.metric_height = previous.metric_height and view:get_line_height() or nil
    if render.x_offset then render.x_offset = view:get_font():get_width(" ") end
    return render
  end
  if render.markdown_heading_level then
    render.text_row_height = math.max(
      live_fonts.body_line_height(view),
      live_fonts.heading_text_row_height(view, render.markdown_heading_level)
    )
    render.caret_height = render.text_row_height
    render.highlight_height = render.text_row_height
    render.first_row_content_y_offset = live_fonts.block_gap(view)
  end
  render = prose_render_line(view, text, render)
  if edit_visual_projection.has_list_prefix(render) then
    render = edit_visual_projection.pending_list_render(
      view, line, render, text, current_selection_state(view)
    ) or render
  end
  return layout_inline_image_rows(view, text, render)
end

local function build_render_line(view, line, _context)
  if view_in_source_mode(view) or markdown_tables.shows_source(view, line) then
    return { raw_passthrough = true }
  end
  local generation_context = view.__markdown_live_line_generation_context
  if not generation_context or generation_context.line ~= line then generation_context = nil end
  local pending
  if generation_context then
    pending = generation_context.pending ~= false
      and generation_context.pending or nil
  else
    pending = pending_render(view, line)
  end
  local owner
  if generation_context then
    owner = generation_context.owner ~= false and generation_context.owner or nil
  else
    owner = view.__markdown_live_owner
  end
  if pending and not current_semantic_model(view) then
    -- Raw source rows draw with the current Editor font and carry no Markdown
    -- measurements to remeasure.
    if pending.render_line.raw_passthrough
      or pending.render_line.markdown_typography_generation
        == provider_generation_state(view).typography_generation
    then
      return pending.render_line
    end
    -- Unchanged source still has published Markdown data. Rebuild its whole
    -- layout, including widgets, instead of reusing old measurements.
    if not render_semantic_model(view, line) then
      pending.render_line = remeasure_projected_line(view, line, pending)
      core.log_quiet("Markdown remeasured edited presentation after typography change: line=%d revision=%d",
        line, view.buffer.text_revision)
      return pending.render_line
    end
  end
  if not render_semantic_model(view, line) then
    local semantic_model = owner and owner.semantic_model
    local semantic_pending = owner and (
      owner.semantic_pending_line ~= nil
      or semantic_model and (
        semantic_model.status == "pending"
        or semantic_model.published_revision ~= view.buffer.text_revision
      )
    )
    if semantic_pending
      and (not owner.semantic_pending_line or line >= owner.semantic_pending_line)
    then
      local text = source_line_text(view, line)
      local code = not owner.reload_projection_revision
        and owner.fence_service and owner.fence_service:contains_line(line)
      code = code or owner and owner.pending_indented_lines
        and owner.pending_indented_lines[line] == true
      return raw_pending_source_render(view, nil, text, code == true)
    end
    record_raw_fallback(view, line, "semantic-unavailable")
    return { raw_passthrough = true }
  end
  local mask = live._line_mask(view, line)
  local band, LM = live._band, live._LM
  local text = source_line_text(view, line)
  if mask and band(mask, live._LM_SPECIAL) == 0
    and not view.markdown_path_links
    and not text:find("[", 1, true)
  then
    local b1 = text:byte(1)
    if b1 ~= 32 and b1 ~= 9 and b1 ~= 45 and b1 ~= 42 and b1 ~= 43
      and not (b1 and b1 >= 48 and b1 <= 57)
    then
      local body_font = live_fonts.body(view)
      local body_lh = live_fonts.body_line_height(view)
      return {
        source_text = text,
        text_row_height = body_lh,
        caret_height = body_lh,
        continuation_indent_font = body_font,
        markdown_typography_generation = provider_generation_state(view).typography_generation,
        fragments = #text > 0 and {
          { source_col1 = 1, source_col2 = #text + 1, text = text, font = body_font },
        } or {
          { source_col1 = 1, source_col2 = 1, text = "", font = body_font },
        },
      }
    end
  end
  local in_comment = (not mask or band(mask, LM.COMMENT) ~= 0)
    and line_in_semantic_comment(view, line) or false
  local fenced
  if not in_comment and (not mask or band(mask, LM.CODE_FENCED) ~= 0) then
    if generation_context then
      fenced = generation_context.fenced ~= false and generation_context.fenced or nil
    else
      fenced = fenced_code_for_line(view, line)
    end
  end
  if fenced then
    local delimiter_kind = fenced_code_delimiter_kind(view, fenced, line)
    if delimiter_kind then
      local active = fenced_code_is_active(view, fenced)
      local fragments = {
        {
          source_col1 = 1, source_col2 = #text + 1,
          hidden = not active,
          text = active and text or nil,
          font = active and style.syntax_fonts.normal or nil,
          color = active and style.syntax.normal or nil,
          semantic_id = fenced.id .. ":" .. delimiter_kind,
        },
      }
      if delimiter_kind == "open"
        and fenced.effective_line2 > fenced.source.line1
      then
        fragments[#fragments + 1] =
          live._markdown_code_copy_button_fragment(view, fenced)
      end
      local fenced_model = render_semantic_model(view, line)
      return {
        source_text = text,
        metric_height = view:get_line_height(),
        markdown_code_block = true,
        semantic_generation = fenced_model and fenced_model.generation or nil,
        fragments = fragments,
      }
    end
    return fenced_code_content_render_line(view, line, text, fenced)
  end
  local table_node = (not mask or band(mask, LM.TABLE) ~= 0)
    and table_for_line(view, line) or nil
  local preview_item = edit_visual_projection.preview_list_item_for_line(view, line, text)
  if not in_comment and not table_node
    and (not mask or band(mask, LM.RAW_BLOCK) ~= 0)
    and raw_block_for_line(view, line)
    and not preview_item
  then
    return { raw_passthrough = true }
  end

  local reveal_units = reveal_units_for_line(view, line)
  if not mask or band(mask, LM.HEADING) ~= 0 then
    if mask == LM.HEADING and #reveal_units == 0
      and view.__async_wrap_background_pass and #view.buffer.lines > 2500
      and not view.markdown_path_links and not text:find("[", 1, true)
    then
      local atx = heading_for_line(text, line)
      if atx then return heading_render_line(view, text, atx, reveal_units, mask) end
    end
    local setext_marker = semantic_setext_marker_for_line(view, text, line)
    if setext_marker then
      if reveal_unit_matches(reveal_units, setext_marker.id, 1, #text + 1) then
        return prose_render_line(view, text, { fragments = {} })
      end
      return prose_render_line(view, text, {
        source_text = text,
        semantic_id = setext_marker.id .. ":setext-marker",
        fragments = { { source_col1 = 1, source_col2 = #text + 1, hidden = true } },
      })
    end
    local heading = semantic_heading_for_line(view, text, line)
    if heading then return heading_render_line(view, text, heading, reveal_units, mask) end
  end

  local interactive_table = config.markdown_live_interactive_tables == true
  if table_node and not interactive_table then return { raw_passthrough = true } end
  if table_node and interactive_table then
    local rendered = interactive_table_render_line(view, table_node, line, false)
    if rendered then return rendered end
  end

  if not mask or band(mask, LM.LINK) ~= 0 or text:find("[", 1, true) then
    local image_span = image_only_span(view, text, line)
    if image_span then
      local image_revealed = not images.is_data_image(image_span.link.path)
        and reveal_unit_matches(
          reveal_units, image_span.semantic_id, image_span.col1, image_span.col2
        )
      local render_line = image_only_render_line(view, text, line, image_span, image_revealed)
      if render_line then
        for _, fragment in ipairs(render_line.fragments or {}) do
          if fragment.image_anchor then
            decorate_link_fragment(view, line, image_span, fragment)
          end
        end
        render_line = prose_render_line(view, text, render_line)
        render_line = layout_inline_image_rows(view, text, render_line)
        return render_line
      end
    end
  end

  local fragments, continuation_indent = inline_fragments(text, line, view, reveal_units, mask)
  if preview_item and not edit_visual_projection.has_list_prefix({
    fragments = fragments,
  }) then
    local previous = prose_render_line(view, text, {
      source_text = text, fragments = fragments,
    })
    return edit_visual_projection.pending_list_render(
      view, line, previous, text, current_selection_state(view)
    ) or previous
  end
  if #fragments > 0 or continuation_indent then
    local _, semantic_generation = semantic_line(view, line)
    local render_line = layout_inline_image_rows(view, text, prose_render_line(view, text, {
      source_text = text,
      semantic_generation = semantic_generation,
      fragments = fragments,
      markdown_list_indent_width = continuation_indent,
    }))
    return apply_task_completion_presentation(view, text, line, render_line)
  end
  return prose_render_line(view, text, { fragments = {} })
end

function provider:render_line(view, line, context)
  local raw_line = view.buffer.lines[line]
  if (raw_line == "\n" or raw_line == "") and not view_in_source_mode(view) then
    local current_model = current_semantic_model(view)
    if current_model and current_model:line_mask(line) == 0 then
      local gen_state = provider_generation_state(view)
      local rev = view.buffer.text_revision or 0
      local pub_rev = current_model.published_revision
      local body_font = live_fonts.body(view)
      local body_lh = live_fonts.body_line_height(view)
      local blank = view.__markdown_live_blank_prose_plan
      if not blank or blank.markdown_typography_generation ~= gen_state.typography_generation
        or blank.markdown_buffer_revision ~= rev
        or blank.markdown_semantic_revision ~= pub_rev
        or blank.text_row_height ~= body_lh
        or blank.continuation_indent_font ~= body_font
      then
        blank = {
          source_text = "",
          text_row_height = body_lh,
          caret_height = body_lh,
          continuation_indent_font = body_font,
          markdown_typography_generation = gen_state.typography_generation,
          markdown_projected = false,
          markdown_provenance = "current",
          markdown_buffer_revision = rev,
          markdown_semantic_revision = pub_rev,
          fragments = {
            { source_col1 = 1, source_col2 = 1, text = "", font = body_font },
          },
        }
        view.__markdown_live_blank_prose_plan = blank
      end
      return blank
    end
  end
  -- Building a line can resolve another line, so keep the caller's mark.
  local outer_width_read = view.__markdown_layout_width_read
  view.__markdown_layout_width_read = false
  local render_line = build_render_line(view, line, context)
  local width_read = view.__markdown_layout_width_read
  view.__markdown_layout_width_read = outer_width_read or width_read
  if not render_line then return render_line end
  -- A reused pending plan reads no width here. Its build path decides that
  -- it is current, as `pending_render` does for a table row.
  if width_read or render_line.markdown_layout_width or render_line.table_row then
    render_line.markdown_layout_width = layout_width_key(view)
  end
  -- Record the publication this plan came from. A plan built before the
  -- current revision published uses projected semantics.
  local current_model = current_semantic_model(view)
  local published = current_model or markdown_model.peek(view.buffer)
  render_line.markdown_projected = not view_in_source_mode(view)
    and current_model == nil
  if render_line.markdown_projected then
    local owner = view.__markdown_live_owner
    if owner then
      owner.projected_plan_lines = owner.projected_plan_lines or {}
      owner.projected_plan_lines[line] = true
    end
  end
  render_line.markdown_semantic_revision = published and published.published_revision or nil
  if render_line.raw_passthrough then return render_line end
  render_line.markdown_typography_generation = render_line.markdown_typography_generation
    or provider_generation_state(view).typography_generation

  local revision = view.buffer.text_revision or 0
  local semantic = current_model or render_semantic_model(view, line)
  local pending = current_model == nil and pending_render(view, line) or nil
  if pending and not current_model then
    pending.render_line = render_line
  end
  local provenance
  if current_model then
    provenance = "current"
  elseif pending and pending.render_line == render_line then
    provenance = pending.provenance
      or render_line.markdown_pending_provenance
      or "retained"
  elseif semantic then
    provenance = "retained"
  elseif render_line.markdown_pending_provenance then
    provenance = render_line.markdown_pending_provenance
  else
    provenance = "unavailable"
  end
  render_line.markdown_provenance = provenance
  render_line.markdown_buffer_revision = revision
  local snapshot = semantic or published
  render_line.markdown_semantic_revision = snapshot and snapshot.published_revision or nil

  if provenance == "unavailable" then
    local owner = view.__markdown_live_owner
    local diagnostic = owner and owner.unavailable_projection_record
    if owner and (not diagnostic or diagnostic.revision ~= revision) then
      owner.unavailable_projection_record = {
        revision = revision,
        first_line = line,
        count = 1,
      }
      core.log_quiet(
        "Markdown Live Preview unavailable projection revision=%d line=%d semantic_revision=%s",
        revision, line, tostring(render_line.markdown_semantic_revision)
      )
    elseif diagnostic then
      diagnostic.count = diagnostic.count + 1
    end
  end

  local source = source_line_text(view, line)
  if render_line.source_text ~= source and provenance ~= "reload-frozen" then
    core.log_quiet(
      "Markdown Live Preview rejected mismatched render provenance=%s line=%d buffer_revision=%d semantic_revision=%s",
      provenance, line, revision,
      tostring(render_line.markdown_semantic_revision)
    )
    local owner = view.__markdown_live_owner
    local code = owner and not owner.reload_projection_revision
      and owner.fence_service and owner.fence_service:contains_line(line)
    code = code or owner and owner.pending_indented_lines
      and owner.pending_indented_lines[line] == true
    local safe = raw_pending_source_render(view, nil, source, code == true)
    safe.markdown_provenance = "unavailable"
    safe.markdown_buffer_revision = revision
    safe.markdown_semantic_revision = render_line.markdown_semantic_revision
    safe.markdown_projected = render_line.markdown_projected
    return safe
  end
  -- Spacing belongs to the render plan too. Do not query newer semantics
  -- while measuring a plan retained by a sliced wrapped-layout rebuild.
  local spacing = block_spacing_after(view, line)
  if (render_line.final_row_spacing or 0) ~= spacing then
    local copy = {}
    for key, value in pairs(render_line) do copy[key] = value end
    copy.final_row_spacing = spacing
    copy.layout_source = nil
    render_line = copy
  end
  return render_line
end

---A projected plan is valid only until its publication is replaced.
---Publication invalidates the lines the parser changed. A projected plan
---elsewhere can still differ from the published semantics, so rebuild it.
function provider:line_render_current(view, _line, render_line)
  if render_line.markdown_layout_width
    and render_line.markdown_layout_width ~= layout_width_key(view)
  then
    return false
  end
  if not render_line.markdown_projected then return true end
  if current_semantic_model(view) then return false end
  local published = markdown_model.peek(view.buffer)
  return published ~= nil
    and published.published_revision == render_line.markdown_semantic_revision
end

function live.image_at_position(view, x, y)
  if not (view and view.__markdown_live_attached and view.get_render_widget_at_position) then return nil end
  local hit = view:get_render_widget_at_position(x, y)
  if not (hit and hit.fragment and hit.fragment.image_path) then return nil end
  hit.path = hit.fragment.image_path
  return hit
end

local owner_serial = 0

local function apply_source_mode(view, enabled, reason)
  local owner = view and view.__markdown_live_owner
  if not owner then return false end
  enabled = enabled == true
  if owner.source_mode == enabled then return false end
  owner.source_mode = enabled
  owner.markdown_code_copy_hover_id = nil
  view.view_icon = live.view_icon
  if enabled then view.view_icon = nil end
  if enabled then
    callout_runtime.remove_folds(view, "markdown-callout-source-mode")
  else
    callout_runtime.reconcile_folds(view, "leave-source-mode")
  end
  view:invalidate_line_render(PROVIDER_ID)
  view:invalidate_visual_metrics(PROVIDER_ID)
  core.redraw = true
  core.log_quiet(
    "Markdown Live Preview switched %s for %s: %s",
    enabled and "to Source Mode" or "to Live Preview",
    view.buffer:get_name(), tostring(reason or "request")
  )
  return true
end

local function prune_image_references(view, line1, line2)
  for key, record in pairs(view and view.__markdown_live_image_cache or {}) do
    for reference_id, line in pairs(record.consumers or {}) do
      if not line1 or (line >= line1 and line <= line2) then
        record.consumers[reference_id] = nil
        if view.__markdown_live_image_references then
          view.__markdown_live_image_references[reference_id] = nil
        end
      end
    end
    if not next(record.consumers or {}) then
      images.unsubscribe(record.entry, view)
      view.__markdown_live_image_cache[key] = nil
    end
  end
end

local function clear_image_cache(view)
  for _, record in pairs(view and view.__markdown_live_image_cache or {}) do
    if record.entry then images.unsubscribe(record.entry, view) end
  end
  if view then
    view.__markdown_live_image_cache = nil
    view.__markdown_live_image_references = nil
  end
end

local function invalidate_metadata_caches(view, event)
  if not view then return end
  if not event or event.filename_changed or event.syntax_changed then
    clear_image_cache(view)
  end
  if view.invalidate_line_render then view:invalidate_line_render(PROVIDER_ID) end
  if view.invalidate_visual_metrics then view:invalidate_visual_metrics(PROVIDER_ID) end
  core.redraw = true
end

---Draws the text of `view` again after something outside of it changed, such as a path that it links to.
function live.refresh(view) invalidate_metadata_caches(view) end

local function ensure_owner(view)
  if not (view and view.extends and view:extends(Editor) and view.buffer) then return false end
  local owner = view.__markdown_live_owner
  if owner and owner.buffer == view.buffer then return true end
  if owner then view:remove_owned_feature(PROVIDER_ID, "buffer-replaced") end
  owner_serial = owner_serial + 1
  owner = {
    buffer = view.buffer,
    listener_id = "markdown-live-render:" .. tostring(owner_serial),
    get_state = function(self)
      return self.source_mode and { source_mode = true } or nil
    end,
    set_state = function(_, owner_view, state)
      apply_source_mode(owner_view, state and state.source_mode == true, "workspace-restore")
    end,
    on_release = function(self, owner_view, reason)
      if self.buffer and self.buffer.remove_metadata_listener then
        self.buffer:remove_metadata_listener(self.listener_id)
      end
      if self.buffer and self.buffer.remove_text_change_listener then
        self.buffer:remove_text_change_listener(self.text_listener_id)
      end
      live.detach(owner_view)
      if owner_view.__markdown_live_owner == self then owner_view.__markdown_live_owner = nil end
      core.log_quiet(
        "Markdown Live Preview released lifecycle ownership: %s", reason or "release"
      )
    end,
  }
  view.__markdown_live_owner = owner
  owner.text_listener_id = owner.listener_id .. ":pre-edit"
  view:add_owned_feature(PROVIDER_ID, owner)
  if owner.buffer.add_text_change_listener then
    owner.buffer:add_text_change_listener(owner.text_listener_id, {
      before_change = function(_, change)
        if view.__markdown_live_owner == owner and view.__markdown_live_attached then
          if change.kind == "load" then
            markdown_tables.hide_source(view)
          else
            markdown_tables.move_source(view, change.transaction and change.transaction.edits)
          end
          capture_pre_edit_renders(view, change)
        end
      end,
    })
  end
  if owner.buffer.add_metadata_listener then
    owner.buffer:add_metadata_listener(owner.listener_id, function(_, event)
      if view.__markdown_live_owner ~= owner then return end
      if event and event.kind == "close" then
        live.release(view, "buffer-close")
      else
        invalidate_metadata_caches(view, event)
        live.refresh_view(view)
      end
    end)
  end
  core.log_quiet("Markdown Live Preview now owns lifecycle for %s", owner.buffer:get_name())
  return true
end

-- These inputs can change a plan outside the parser's changed ranges.
-- Keep values, not generations: a new publication need not change a plan.
local function publication_input_key(view, instance)
  if instance.status ~= "ready" then return nil end
  -- Measuring a full gallery signature cost more than rebuilding its kept
  -- rows. Bound this check; uncertain large edits keep the old rebuild rule.
  if #view.buffer.lines > 512 or instance.published_byte_len > 65536 then
    core.log_quiet("Markdown publication input check uses conservative rebuild: lines=%d bytes=%d",
      #view.buffer.lines, instance.published_byte_len)
    return nil
  end
  local parts, seen = {}, {}
  local function add(...)
    local values = {}
    for index = 1, select("#", ...) do
      local value = tostring(select(index, ...))
      values[#values + 1] = #value .. ":" .. value
    end
    local record = table.concat(values)
    if not seen[record] then
      seen[record] = true
      parts[#parts + 1] = record
    end
  end
  for label, line in pairs(instance:footnote_definitions()) do
    add("definition", label, view.buffer.lines[line])
  end
  for _, line in ipairs(instance:footnote_lines()) do
    local nodes, reason = instance:nodes_for_lines(line, line, { limit = 512 })
    if not nodes or reason then return nil end
    for _, node in ipairs(nodes) do
      if node.type == "footnote_reference" or node.type == "footnote_inline" then
        add("number", line, node.source.col1,
          footnotes.number_at(view, line, node.source.col1))
      end
    end
  end
  -- Prepare this generation before rebuilding any reference line. Otherwise
  -- the asynchronous lookup temporarily returns an empty definition set.
  for label, definition in pairs(prepare_reference_definitions(view, instance)) do
    add("reference", label, definition.destination)
  end
  for line, marker in pairs(ordered_list_markers(view)) do
    add("ordered", line, marker)
  end
  for line, raw in ipairs(view.buffer.lines) do
    local prefix = edit_visual_projection.source_list_prefix(raw)
    if prefix then
      -- A continuation reads its parent's measured marker and task prefix.
      add("list-prefix", line, raw:sub(1, prefix.content_col - 1))
    end
    if raw:find("%%", 1, true) or raw:find("[!", 1, true) then
      local nodes, reason = instance:nodes_for_lines(line, line, { limit = 512 })
      if not nodes or reason then return nil end
      for _, node in ipairs(nodes) do
        if node.type == "comment" then
          -- Extension comments cross CommonMark parser regions. A delimiter
          -- edit can change a distant line without a parser range there.
          local source = node.source
          add("comment", source.line1, source.col1, source.line2, source.col2)
        elseif node.type == "quote" then
          local callout = callout_runtime.from_quote(view, node)
          if callout then
            add("callout", callout.line1, callout.line2, callout.col1, callout.nesting_depth,
              source_line_text(view, callout.line1))
          end
        end
      end
    end
  end
  table.sort(parts)
  return table.concat(parts)
end

local function invalidate_semantic_publication(view, instance, reason)
  local owner = view.__markdown_live_owner
  local viewport_anchor = owner and owner.reload_viewport_anchor
    or view:capture_viewport_anchor()
  view.__presentation_reload_frozen = nil
  view.__frozen_visual_metric_cache = nil
  local perf = active_perf()
  local publication_started = system.get_time()
  local reset_started = system.get_time()
  local fence_reconcile_ms = 0
  perf_frame_add("markdown_live_semantic_publications", 1)
  local previous_table_cache = view.__markdown_live_table_layout_cache
  view.__markdown_live_semantic_line_cache = nil
  view.__markdown_live_last_fenced = nil
  view.__markdown_live_last_table = nil
  view.__markdown_live_reference_prepare_pending = nil
  local input_started = system.get_time()
  local pending_line = owner and owner.semantic_pending_line
  local input_key = owner and owner.publication_input_key
  local inputs_changed = not owner
  if not owner or owner.publication_inputs_dirty then
    -- A moved suffix already rebuilds through its adoption generation.
    -- Do not read global inputs when that result cannot retain kept plans.
    input_key = not pending_line and not (owner and owner.publication_inputs_uncertain)
      and publication_input_key(view, instance) or nil
    inputs_changed = input_key == nil or not owner or owner.publication_input_key ~= input_key
  elseif view.__markdown_live_reference_cache
    and view.__markdown_live_reference_cache.generation == instance.generation - 1
  then
    -- The definitions and their positions did not change. Keep resolution
    -- ready instead of scheduling an empty-set lookup and a full refresh.
    view.__markdown_live_reference_cache.generation = instance.generation
  end
  inputs_changed = inputs_changed or owner and owner.publication_link_targets_changed == true
  if owner then
    owner.publication_input_key = input_key
    owner.publication_link_targets_changed = nil
    owner.publication_inputs_dirty = nil
    owner.publication_inputs_uncertain = nil
  end
  perf_frame_add("markdown_live_publication_inputs_ms", elapsed_ms(input_started))
  local pending_wrap_line = owner and owner.semantic_pending_wrap_line
  local kept_lines = owner and owner.kept_plan_lines
  local projected_lines = owner and owner.projected_plan_lines or {}
  if owner then
    local fence_presentations = {}
    for line, pending in pairs(owner.pending_lines or {}) do
      if pending.render_line and pending.render_line.markdown_fence_source then
        fence_presentations[line] = pending
      end
    end
    owner.fence_presentations = fence_presentations
    if next(fence_presentations) then
      core.log_quiet("Markdown kept code presentation until replacement tokens are ready: revision=%d",
        view.buffer.text_revision)
    end
    local raw = owner.raw_fallback_record
    if raw and raw.revision == view.buffer.text_revision and raw.count > 0 then
      core.log_quiet(
        "Markdown Live Preview publication revision=%d generation=%d recovered_raw_lines=%d range=%d-%d pending_from=%s pending_wrap_from=%s",
        view.buffer.text_revision, instance.generation, raw.count, raw.line1, raw.line2,
        tostring(pending_line), tostring(pending_wrap_line)
      )
    end
    owner.raw_fallback_record = nil
    owner.unavailable_projection_record = nil
    owner.reload_projection_revision = nil
    owner.reload_frozen_lines = nil
    owner.reload_viewport_anchor = nil
    if owner.fence_service then
      local reconcile_started = system.get_time()
      owner.fence_service:reconcile(instance)
      fence_reconcile_ms = elapsed_ms(reconcile_started)
    end
    owner.pending_lines = nil
    owner.kept_plan_lines = nil
    owner.projected_plan_lines = nil
    owner.pending_indented_lines = nil
    owner.pending_indented_sources = nil
    owner.pending_callouts = nil
    owner.pending_visible_line1 = nil
    owner.pending_visible_line2 = nil
    owner.presentation_snapshot = nil
  end
  if owner and reason ~= "pending" then
    owner.semantic_pending_line = nil
    owner.semantic_pending_wrap_line = nil
    if pending_line then
      owner.semantic_adoption_line = pending_line
      owner.semantic_adoption_generation = instance.generation
    end
  end
  local reset_ms = math.max(0, elapsed_ms(reset_started) - fence_reconcile_ms)
  local range_expand_started = system.get_time()
  local ranges
  if reason == "published" then
    -- The text transaction already shifted wrapping and cached rows. The
    -- snapshot rebased unchanged semantics. Invalidate only parser changes.
    ranges = instance.changed_ranges
  end
  if ranges and #ranges > 0 then
    local expanded = {}
    for _, range in ipairs(ranges) do
      local line1 = range.line1 or 1
      local line2 = range.line2 or line1
      for _, layout in pairs(previous_table_cache and previous_table_cache.layouts or {}) do
        if layout and line2 >= layout.line1 and line1 <= layout.line2 then
          line1, line2 = math.min(line1, layout.line1), math.max(line2, layout.line2)
        end
      end
      local nodes = instance:nodes_for_lines(line1, line2, { limit = 4096 })
      for _, node in ipairs(nodes or {}) do
        if node.type == "table" then
          local table_line2 = node.source.line2
          if node.source.col2 == 1 and table_line2 > node.source.line1 then
            table_line2 = table_line2 - 1
          end
          line1 = math.min(line1, node.source.line1)
          line2 = math.max(line2, table_line2)
        end
      end
      expanded[#expanded + 1] = { line1 = line1, line2 = line2 }
    end
    ranges = expanded
  end
  local publication_lines = 0
  for _, range in ipairs(ranges or {}) do
    publication_lines = publication_lines
      + math.max(0, (range.line2 or range.line1 or 1) - (range.line1 or 1) + 1)
  end
  perf_frame_add("markdown_live_semantic_publication_ranges", #(ranges or {}))
  perf_frame_add("markdown_live_semantic_publication_lines", publication_lines)
  perf_detail(string.format(
    "markdown_live_semantic_publication:reason=%s:ranges=%d:lines=%d",
    tostring(reason), #(ranges or {}), publication_lines
  ), 1)
  local range_expand_ms = elapsed_ms(range_expand_started)
  local prune_images_ms, line_invalidate_ms, metric_invalidate_ms = 0, 0, 0
  local global_invalidation = not (ranges and #ranges > 0)
  local deferred_wrapped_invalidation = ranges and #ranges > 0
    and view.wrapped_settings ~= nil
    and publication_lines > 128
  -- The sync path rebuilds kept plans only when cross-line inputs changed.
  -- The other paths rebuild every line. Kept lines are
  -- visible lines, so they do not count toward the deferred threshold.
  -- After a line change, the new adoption generation changes the signature
  -- of every line. Each kept line then rebuilds when a frame reads it.
  if pending_line and next(kept_lines or {}) then
    core.log_quiet("Markdown publication rebuilds kept lines on read after a line change: revision=%d pending_from=%d",
      view.buffer.text_revision, pending_line)
  end
  -- A projected row can have different geometry even outside parser changes.
  -- Restore its published measurement when the pending presentation ends.
  if next(projected_lines) then
    core.log_quiet("Markdown publication restores projected row geometry: revision=%d",
      view.buffer.text_revision)
  end
  if ranges and #ranges > 0 and not deferred_wrapped_invalidation then
    local covered, kept = {}, {}
    for _, range in ipairs(ranges) do
      for line = range.line1 or 1, range.line2 or range.line1 or 1 do covered[line] = true end
    end
    if not pending_line and inputs_changed then
      for line in pairs(kept_lines or {}) do projected_lines[line] = true end
    end
    local reused = 0
    for line in pairs(kept_lines or {}) do
      if not pending_line and not covered[line] and not projected_lines[line] then
        reused = reused + 1
      end
    end
    perf_frame_add("markdown_live_publication_kept_lines_reused", reused)
    core.log_quiet("Markdown publication kept plans: revision=%d reused=%d inputs_changed=%s",
      view.buffer.text_revision, reused, tostring(inputs_changed))
    for line in pairs(projected_lines) do
      if line <= #view.buffer.lines and not covered[line] then kept[#kept + 1] = line end
    end
    table.sort(kept)
    for _, line in ipairs(kept) do
      local last = ranges[#ranges]
      if last.kept and last.line2 + 1 == line then
        last.line2 = line
      else
        ranges[#ranges + 1] = { line1 = line, line2 = line, kept = true }
      end
    end
  end
  view:restore_viewport_anchor(viewport_anchor)
  if ranges and #ranges > 0 and not deferred_wrapped_invalidation then
    for _, range in ipairs(ranges) do
      local line1 = common.clamp(range.line1 or 1, 1, #view.buffer.lines)
      local line2 = common.clamp(range.line2 or line1, line1, #view.buffer.lines)
      local phase_started = system.get_time()
      prune_image_references(view, line1, line2)
      prune_images_ms = prune_images_ms + elapsed_ms(phase_started)
      phase_started = system.get_time()
      view:invalidate_line_render(PROVIDER_ID, line1, line2)
      line_invalidate_ms = line_invalidate_ms + elapsed_ms(phase_started)
      phase_started = system.get_time()
      view:invalidate_visual_metrics(PROVIDER_ID, line1, line2)
      metric_invalidate_ms = metric_invalidate_ms + elapsed_ms(phase_started)
    end
  else
    if global_invalidation then
      perf_frame_add("markdown_live_semantic_global_invalidations", 1)
    else
      perf_frame_add("markdown_live_semantic_deferred_wrap_invalidations", 1)
      core.log_quiet(
        "Markdown Live Preview deferred wrapped publication layout: ranges=%d lines=%d",
        #ranges, publication_lines
      )
    end
    local phase_started = system.get_time()
    prune_image_references(view)
    prune_images_ms = elapsed_ms(phase_started)
    phase_started = system.get_time()
    view:invalidate_line_render(PROVIDER_ID, nil, nil, {
      defer_wrapped_reconstruction = true,
      update_visible = true,
      on_wrapped_reconstructed = function()
        if view.__markdown_live_attached then
          view:invalidate_visual_metrics(PROVIDER_ID)
        end
      end,
    })
    line_invalidate_ms = elapsed_ms(phase_started)
    phase_started = system.get_time()
    view:invalidate_visual_metrics(PROVIDER_ID)
    metric_invalidate_ms = elapsed_ms(phase_started)
  end
  local publication_ms = elapsed_ms(publication_started)
  if perf then
    perf.frame_add("markdown_live_publication_listener_ms", publication_ms)
    perf.frame_add("markdown_live_publication_reset_ms", reset_ms)
    perf.frame_add("markdown_live_publication_fence_reconcile_ms", fence_reconcile_ms)
    perf.frame_add("markdown_live_publication_range_expand_ms", range_expand_ms)
    perf.frame_add("markdown_live_publication_prune_images_ms", prune_images_ms)
    perf.frame_add("markdown_live_publication_line_invalidate_ms", line_invalidate_ms)
    perf.frame_add("markdown_live_publication_metric_invalidate_ms", metric_invalidate_ms)
    local panes = require "core.panes"
    local pane = panes.pane_for_view(view)
    perf.record_markdown_view_publication({
      time = system.get_time(),
      elapsed_ms = publication_ms,
      path = view.buffer.abs_filename or view.buffer.filename or view.buffer:get_name(),
      bytes = instance.published_byte_len or 0,
      lines = instance.published_line_count or #view.buffer.lines,
      reason = reason,
      generation = instance.generation,
      wrapped = view.wrapped_settings ~= nil,
      active = core.active_view == view,
      visible = not pane or (panes.is_visible(pane) and pane.current_view == view),
      view_width = view.size and view.size.x or 0,
      range_count = #(ranges or {}),
      publication_lines = publication_lines,
      global_invalidation = global_invalidation,
      reset_ms = reset_ms,
      fence_reconcile_ms = fence_reconcile_ms,
      range_expand_ms = range_expand_ms,
      prune_images_ms = prune_images_ms,
      line_invalidate_ms = line_invalidate_ms,
      metric_invalidate_ms = metric_invalidate_ms,
    })
  end
  local callout_started = system.get_time()
  callout_runtime.reconcile_folds(view, reason)
  local callout_ms = elapsed_ms(callout_started)
  local callback_ms = elapsed_ms(publication_started)
  if callback_ms >= 16 then
    core.log_quiet(
      "Markdown Live Preview slow publication callback: total=%.1fms publication=%.1fms callouts=%.1fms reset=%.1fms fence=%.1fms expand=%.1fms render_invalidate=%.1fms metric_invalidate=%.1fms ranges=%d lines=%d generation=%d revision=%d active=%s listener=%s reason=%s path=%s",
      callback_ms, publication_ms, callout_ms, reset_ms, fence_reconcile_ms,
      range_expand_ms, line_invalidate_ms, metric_invalidate_ms,
      #(ranges or {}), publication_lines, instance.generation,
      view.buffer.text_revision, tostring(core.active_view == view),
      tostring(owner and owner.semantic_listener_id), tostring(reason),
      view.buffer:get_name()
    )
  end
  core.redraw = true
end

local function bind_fence_service(view, instance)
  local owner = view.__markdown_live_owner
  if not owner then return end
  local service = fence_highlight.get(view.buffer)
  if owner.fence_service and owner.fence_service ~= service then
    owner.fence_service:remove_listener(owner.fence_listener_id)
  end
  owner.fence_service = service
  owner.fence_listener_id = owner.listener_id .. ":fences"
  service:reconcile(instance)
  service:add_listener(owner.fence_listener_id, function(_, line1, line2)
    if view.__markdown_live_owner ~= owner or not view.__markdown_live_attached then return end
    line1 = common.clamp(line1 or 1, 1, #view.buffer.lines)
    line2 = common.clamp(line2 or line1, line1, #view.buffer.lines)
    -- A visible fence line reads its new tokens at the next draw. Off-screen
    -- fences wait for the coalesced invalidation below, so a long note does
    -- not redraw for each batch that the fence worker finishes. The shown
    -- range does not resolve pending row changes in this callback.
    local visible1, visible2 = view:get_committed_visible_line_range()
    if not visible1 or (line1 <= visible2 and line2 >= visible1) then core.redraw = true end
    owner.fence_invalidation_ranges = owner.fence_invalidation_ranges or {}
    local ranges = owner.fence_invalidation_ranges
    ranges[#ranges + 1] = { line1 = line1, line2 = line2 }
    owner.fence_invalidation_count = (owner.fence_invalidation_count or 0) + 1
    owner.fence_invalidation_serial = (owner.fence_invalidation_serial or 0) + 1
    local serial = owner.fence_invalidation_serial
    core.add_thread(function()
      coroutine.yield(0.05)
      if view.__markdown_live_owner ~= owner or not view.__markdown_live_attached then return end
      if owner.fence_invalidation_serial ~= serial then return end
      local pending = owner.fence_invalidation_ranges
      local count = owner.fence_invalidation_count or 0
      owner.fence_invalidation_ranges = nil
      owner.fence_invalidation_count = nil
      if not pending then return end
      table.sort(pending, function(a, b) return a.line1 < b.line1 end)
      local merged = {}
      for _, range in ipairs(pending) do
        local previous = merged[#merged]
        if previous and range.line1 <= previous.line2 + 1 then
          previous.line2 = math.max(previous.line2, range.line2)
        else
          merged[#merged + 1] = range
        end
      end
      -- Separate fences do not change the prose between them. Keep those gaps
      -- out of wrapping work instead of invalidating one whole-Buffer span.
      view:invalidate_line_render_ranges(PROVIDER_ID, merged)
      for _, range in ipairs(merged) do
        view:invalidate_visual_metrics(PROVIDER_ID, range.line1, range.line2)
      end
      core.log_quiet(
        "Markdown Live Preview coalesced %d fence refresh(es) into %d range(s)",
        count, #merged
      )
      core.redraw = true
    end)
  end)
end

local function unbind_fence_service(view)
  local owner = view.__markdown_live_owner
  if not (owner and owner.fence_service) then return end
  owner.fence_service:remove_listener(owner.fence_listener_id)
  owner.fence_service = nil
  owner.fence_listener_id = nil
  owner.fence_invalidation_ranges = nil
  owner.fence_invalidation_count = nil
  owner.fence_invalidation_serial = (owner.fence_invalidation_serial or 0) + 1
end

local function bind_semantic_model(view)
  local owner = view.__markdown_live_owner
  if not owner then return end
  local instance = markdown_model.get(view.buffer)
  if not instance then return end
  local listener_id = owner.listener_id .. ":semantic"
  if owner.semantic_model and owner.semantic_model ~= instance then
    owner.semantic_model:remove_listener(listener_id)
  end
  owner.semantic_model = instance
  owner.semantic_listener_id = listener_id
  bind_fence_service(view, instance)
  if instance.status == "pending" then
    -- This view did not necessarily observe the edit that made the shared model pending.
    owner.semantic_pending_line = 1
  end
  instance:add_listener(listener_id, function(published, reason)
    if view.__markdown_live_owner ~= owner or not view.__markdown_live_attached then return end
    if reason == "pending" then return end
    invalidate_semantic_publication(view, published, reason)
  end)
  if instance.status == "ready" then
    owner.publication_input_key = publication_input_key(view, instance)
    callout_runtime.reconcile_folds(view, "bind-semantic-model")
  end
end

local function unbind_semantic_model(view)
  local owner = view.__markdown_live_owner
  if not (owner and owner.semantic_model) then return end
  owner.semantic_model:remove_listener(owner.semantic_listener_id)
  owner.semantic_model = nil
  owner.semantic_listener_id = nil
  view.__markdown_live_semantic_line_cache = nil
end

-- The lowercase names a link can use for a note: its file name without the
-- extension, then its aliases. Links match names without regard to case.
local function note_link_names(index, path)
  local file_name = common.basename(path or "")
  local names = { (file_name:match("^(.*)%.[^.]+$") or file_name):lower() }
  local entry = path and index:note(path)
  for _, alias in ipairs(entry and entry.aliases or {}) do names[#names + 1] = alias:lower() end
  return names
end

-- Markdown links may percent-encode a name, such as `My%20Note.md`.
local function mentions_link_name(source, names)
  source = source:lower()
  if source:find("%", 1, true) then
    source = source:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  end
  for _, name in ipairs(names) do
    if name ~= "" and source:find(name, 1, true) then return true end
  end
  return false
end

local function bind_link_index(view)
  local owner = view.__markdown_live_owner
  local path = view.buffer.abs_filename or view.buffer.filename
  if not (owner and path) then return end
  -- The vault index reads the Project's files. A Machine's Project needs the Machine's Index service (step 9).
  if require("core.fs").on_machine(path) then return end
  local index = vault_index.index_for_path(path)
  local listener_id = owner.listener_id .. ":links"
  if owner.link_index == index and owner.link_listener_id == listener_id then return end
  if owner.link_index and owner.link_index ~= index then
    owner.link_index:remove_listener(listener_id)
    owner.link_index:release(listener_id)
  end
  owner.link_resolution_pending = nil
  owner.link_index = index
  owner.link_listener_id = listener_id
  index:acquire(listener_id)
  index:add_listener(listener_id, function(_, reason, detail)
    if view.__markdown_live_owner ~= owner or not view.__markdown_live_attached then return end
    if reason == "indexing" then
      -- Starting a rebuild does not change any resolved target. Invalidating
      -- here caused wrapped layout to restart once for every dependent range,
      -- only to repeat the work when the new snapshot was published.
      core.log_quiet("Markdown Live Preview deferred link refresh until vault publication")
      return
    end
    local buffer_update = reason == "buffer-updated"
    -- Links reach a note by its name, an alias, a heading or a block ID. An
    -- edit that keeps all of them cannot change where any link resolves.
    -- The edited note's own lines refresh through its semantic publication.
    if buffer_update and not detail.aliases_changed and not detail.subtargets_changed then
      core.log_quiet(
        "Markdown Live Preview skipped vault update without new link targets: %s",
        tostring(detail.path)
      )
      return
    end
    local own_update = buffer_update and detail.buffer == view.buffer
    local had_pending_resolution = owner.link_resolution_pending == true
    if reason == "ready" then owner.link_resolution_pending = nil end
    if reason == "ready" and detail and (detail.notes_rebuilt or 0) == 0
      and not had_pending_resolution
    then
      core.log_quiet(
        "Markdown Live Preview skipped unchanged vault snapshot link refresh"
      )
      return
    end
    -- Another note's edit only changes links that reach that note. They
    -- name it by file name or alias, unless its aliases changed.
    local names = buffer_update and not own_update and not detail.aliases_changed
      and note_link_names(index, detail.path)
    -- A heading or block change only reaches links with a `#` fragment.
    local fragments_only = buffer_update and not detail.aliases_changed
    local function depends(source)
      if fragments_only and not source:find("#", 1, true) then return false end
      return not names or mentions_link_name(source, names)
    end
    -- A reference use names only its label. Its definition names the target.
    local labels = {}
    local reference_cache = view.__markdown_live_reference_cache
    for label, definition in pairs(reference_cache and reference_cache.definitions or {}) do
      if depends(definition.destination) then labels[#labels + 1] = "[" .. label .. "]" end
    end
    local function uses_label(source)
      if #labels == 0 then return false end
      source = source:lower()
      for _, label in ipairs(labels) do
        if source:find(label, 1, true) then return true end
      end
      return false
    end
    local refresh_started = system.get_time()
    perf_frame_add("markdown_live_link_index_invalidations", 1)
    perf_detail(
      "markdown_live_link_index_invalidation:" .. tostring(reason or "unknown"), 1
    )
    -- Vault changes can alter link resolution and image targets, but ordinary
    -- prose and code rows do not depend on the vault.
    -- Invalidating the entire Buffer here made every heading keystroke
    -- synchronously reconstruct wrapping for large notes.
    local ranges = {}
    local line1, line2
    local function flush()
      if line1 then ranges[#ranges + 1] = { line1 = line1, line2 = line2 } end
      line1, line2 = nil, nil
    end
    for line, source in ipairs(view.buffer.lines or {}) do
      local dependent = source:find("[", 1, true) ~= nil
        or source:find("](", 1, true) ~= nil
        or source:find("<http", 1, true) ~= nil
      if dependent and (depends(source) or uses_label(source)) then
        if line2 and line == line2 + 1 then
          line2 = line
        else
          flush()
          line1, line2 = line, line
        end
      else
        flush()
      end
    end
    flush()
    for _, range in ipairs(ranges) do
      prune_image_references(view, range.line1, range.line2)
    end
    -- Wrap a few dependent lines in this frame. When a long note has many,
    -- such as at the first vault publication, update the visible rows now
    -- and wrap the rest in slices.
    local dependent_lines = 0
    for _, range in ipairs(ranges) do
      dependent_lines = dependent_lines + range.line2 - range.line1 + 1
    end
    local invalidate_opts = dependent_lines > linewrapping.MAX_SYNC_WRAP_LINES
      and { defer_wrapped_reconstruction = true, update_visible = true } or nil
    -- Keep the committed rows for unrelated text. A full wrapped rebuild
    -- made each edited heading reconstruct the complete document when its
    -- vault target changed.
    view:invalidate_line_render_ranges(PROVIDER_ID, ranges, invalidate_opts)
    view:invalidate_visual_metric_ranges(PROVIDER_ID, ranges)
    core.log_quiet(
      "Markdown Live Preview refreshed %d link-dependent range(s) after vault %s%s in %.1fms",
      #ranges, tostring(reason or "change"),
      names and (" of " .. tostring(detail.path)) or "",
      (system.get_time() - refresh_started) * 1000
    )
    core.redraw = true
  end)
  index:track_buffer(view.buffer)
  index:ensure("live-preview")
end

local function unbind_link_index(view)
  local owner = view.__markdown_live_owner
  if not (owner and owner.link_index) then return end
  owner.link_index:remove_listener(owner.link_listener_id)
  owner.link_index:release(owner.link_listener_id)
  owner.link_index = nil
  owner.link_listener_id = nil
end

local function selection_reveals_projected_range(state, line, col1, col2)
  for index = 1, #(state and state.selections or {}), 4 do
    local line1, selection_col1 = state.selections[index], state.selections[index + 1]
    local line2, selection_col2 = state.selections[index + 2], state.selections[index + 3]
    if line1 and line2 then
      line1, selection_col1, line2, selection_col2 = ordered_selection(
        line1, selection_col1, line2, selection_col2
      )
      if line1 == line2 and selection_col1 == selection_col2 then
        if line == line1 and selection_col1 >= col1 and selection_col1 <= col2 then
          return true
        end
      elseif source_intersects_selection(
        { line1 = line, col1 = col1, line2 = line, col2 = col2 },
        line1, selection_col1, line2, selection_col2
      ) then
        return true
      end
    end
  end
  return false
end

refresh_projected_reveal = function(view, line, state, projected_entry)
  local owner = view.__markdown_live_owner
  local entry = projected_entry
    or owner and owner.pending_lines and owner.pending_lines[line]
  if not entry then return false end
  local changed = false
  local render = clone_render_line(entry.render_line)
  local whole_line = config.markdown_live_reveal_mode == "line"
    and edit_visual_projection.selection_reveals_line(state, line)
  for _, fragment in ipairs(render.fragments or {}) do
    if fragment.markdown_reveal_col1 and fragment.markdown_reveal_col2 then
      local reveal = whole_line or selection_reveals_projected_range(
          state, line, fragment.markdown_reveal_col1,
          fragment.markdown_reveal_col2
        )
      local source = entry.source_text:sub(fragment.source_col1, fragment.source_col2 - 1)
      if fragment.markdown_code_padding then
        -- A hidden code delimiter is a gap rather than hidden source.
        if reveal == (fragment.text == "") then changed = true end
        fragment.text = reveal and source or ""
        fragment.width = not reveal and fragment.markdown_code_padding or nil
        fragment.text_source_col1 = not reveal and fragment.source_col1 or nil
        fragment.text_source_col2 = not reveal and fragment.source_col1 or nil
      else
        if reveal == (fragment.hidden == true) then changed = true end
        fragment.hidden = not reveal or nil
        fragment.text = reveal and source or nil
      end
    end
  end
  if not changed then return false end
  entry.render_line = render
  return true
end

local function invalidate_selection_lines(view, new_state, old_state)
  -- A table that shows its source shows as a table again when the caret
  -- leaves it. Each selection is line, column, line, column.
  local source_line1, source_line2 = markdown_tables.source_lines(view)
  if source_line1 then
    local inside = false
    for index = 1, #(new_state and new_state.selections or {}), 2 do
      local line = new_state.selections[index]
      inside = inside or line >= source_line1 and line <= source_line2
    end
    if not inside then
      markdown_tables.hide_source(view)
      view:invalidate_line_render(PROVIDER_ID, source_line1, source_line2)
      view:invalidate_visual_metrics(PROVIDER_ID, source_line1, source_line2)
      core.log_quiet("Markdown table at %s:%d shows as a table again",
        view.buffer:get_name(), source_line1)
    end
  end
  local lines = {}
  local states = { old_state, new_state }
  local table_cells_by_state = { {}, {} }
  local touched_by_state = { {}, {} }
  local fenced_by_state = { {}, {} }
  local reveal_candidates = {}
  local reveal_units_by_state = { {}, {} }
  local reveal_units_known = { {}, {} }
  local function state_reveal_units(state_index, line)
    if not reveal_units_known[state_index][line] then
      reveal_units_by_state[state_index][line] = reveal_units_for_line(
        view, line, states[state_index]
      )
      reveal_units_known[state_index][line] = true
    end
    return reveal_units_by_state[state_index][line]
  end
  local function add_reveal_candidates(state_index, line)
    reveal_candidates[line] = true
    for _, unit in ipairs(state_reveal_units(state_index, line)) do
      if unit.line1 and unit.line2 then
        for unit_line = unit.line1, unit.line2 do
          reveal_candidates[unit_line] = true
        end
      end
    end
  end
  local function same_reveal_unit(left, right)
    return left.type == right.type
      and left.id == right.id
      and left.col1 == right.col1
      and left.col2 == right.col2
      and left.line1 == right.line1
      and left.line2 == right.line2
      and (left.whole_line == true) == (right.whole_line == true)
  end
  local function same_reveal_units(left, right)
    if #left ~= #right then return false end
    local matched = {}
    for _, left_unit in ipairs(left) do
      local found
      for index, right_unit in ipairs(right) do
        if not matched[index] and same_reveal_unit(left_unit, right_unit) then
          matched[index] = true
          found = true
          break
        end
      end
      if not found then return false end
    end
    return true
  end
  for state_index = 1, 2 do
    local state = states[state_index]
    local touched = touched_by_state[state_index]
    for i = 1, #(state and state.selections or {}), 4 do
      local line1 = state.selections[i]
      local col1 = state.selections[i + 1]
      local line2 = state.selections[i + 2] or line1
      local col2 = state.selections[i + 3] or col1
      if line1 then
        for _, endpoint in ipairs({ { line1, col1 }, { line2, col2 } }) do
          local endpoint_line, endpoint_col = endpoint[1], endpoint[2]
          local render = view:get_line_render(endpoint_line)
          if render and render.table_row then
            for _, fragment in ipairs(render.fragments or {}) do
              if fragment.table_cell
              and endpoint_col >= (fragment.source_col1 or 1)
              and endpoint_col <= (fragment.source_col2 or fragment.source_col1 or 1)
              then
                -- The cells at the ends of a Table Cell Selection show no
                -- source, so a change between text and cells redraws them.
                local node = render.markdown_table_node
                local source = node and node.source
                local selects_cells = source and markdown_tables.selection_rectangle(
                  view.buffer, source.line1,
                  source.col2 == 1 and source.line2 > source.line1 and source.line2 - 1 or source.line2,
                  line1, col1, line2, col2, state.table_cell_selection
                ) ~= nil
                table_cells_by_state[state_index][table.concat({
                  source and source.line1 or endpoint_line,
                  endpoint_line, fragment.table_column, tostring(selects_cells),
                }, ":")] = endpoint_line
                break
              end
            end
          end
        end
        for line = math.min(line1, line2), math.max(line1, line2) do
          local line_length = source_line_length(view.buffer.lines[line] or "")
          if not fenced_code_for_line(view, line)
            and selection_touches_line(line, line_length, line1, col1, line2, col2)
          then
            touched[line] = true
          end
        end
        for _, endpoint in ipairs({ line1, line2 }) do
          local fenced = fenced_code_for_line(view, endpoint)
          if fenced then
            fenced_by_state[state_index][fenced.id] = fenced
          else
            add_reveal_candidates(state_index, endpoint)
          end
        end
        local selection_line1, selection_line2 = math.min(line1, line2), math.max(line1, line2)
        local instance = render_semantic_model(view, selection_line1)
        local nodes = instance and instance:nodes_for_lines(
          selection_line1, selection_line2,
          { limit = 4096, allow_pending_result = instance.status == "pending" }
        ) or {}
        for _, node in ipairs(nodes or {}) do
          if node.type == "code_fenced" then
            local effective_line2 = node.source.line2
            if node.source.col2 == 1 and effective_line2 > node.source.line1 then
              effective_line2 = effective_line2 - 1
            end
            if selection_line1 <= effective_line2
              and selection_line2 >= node.source.line1
            then
              node.effective_line2 = effective_line2
              fenced_by_state[state_index][node.id or tostring(node)] = node
            end
          end
        end
      end
    end
  end
  local changed_touch_lines = {}
  for line in pairs(touched_by_state[1]) do
    if not touched_by_state[2][line] then changed_touch_lines[line] = true end
  end
  for line in pairs(touched_by_state[2]) do
    if not touched_by_state[1][line] then changed_touch_lines[line] = true end
  end
  for line in pairs(changed_touch_lines) do
    add_reveal_candidates(1, line)
    add_reveal_candidates(2, line)
  end
  for state_index = 1, 2 do
    local other = fenced_by_state[3 - state_index]
    for id, fenced in pairs(fenced_by_state[state_index]) do
      if not other[id] then
        for line = fenced.source.line1, fenced.effective_line2 do lines[line] = true end
      end
    end
  end
  for line in pairs(reveal_candidates) do
    if refresh_projected_reveal(view, line, new_state) then lines[line] = true end
    if not same_reveal_units(
      state_reveal_units(1, line), state_reveal_units(2, line)
    ) then
      lines[line] = true
    end
  end
  for state_index = 1, 2 do
    local other = table_cells_by_state[3 - state_index]
    for key, line in pairs(table_cells_by_state[state_index]) do
      if not other[key] or new_state.table_cell_selection ~= old_state.table_cell_selection then
        lines[line] = true
      end
    end
  end
  local ordered = {}
  for line in pairs(lines) do ordered[#ordered + 1] = line end
  table.sort(ordered)
  local line1, line2
  local function invalidate_range()
    if not line1 then return end
    local preserves_metrics = true
    for line = line1, line2 do
      local render = view:get_line_render(line)
      if not (render and render.selection_preserves_metrics) then
        preserves_metrics = false
        break
      end
    end
    view:invalidate_line_render(PROVIDER_ID, line1, line2)
    if not preserves_metrics then
      view:invalidate_visual_metrics(PROVIDER_ID, line1, line2)
    end
  end
  for _, line in ipairs(ordered) do
    if not line1 then
      line1, line2 = line, line
    elseif line == line2 + 1 then
      line2 = line
    else
      invalidate_range()
      line1, line2 = line, line
    end
  end
  invalidate_range()
end

function provider:on_selection_interaction_end(view, new_state, old_state)
  view.__markdown_task_source_affinity = nil
  invalidate_selection_lines(view, new_state, old_state)
  return true
end

function live._install_code_copy_hover(view)
  local previous_render_hover_updated = view.on_render_hover_updated
  local previous_mouse_left = view.on_mouse_left
  view.__markdown_live_previous_render_hover_updated = previous_render_hover_updated
  view.__markdown_live_previous_mouse_left = previous_mouse_left
  view.on_render_hover_updated = function(owner, x, y)
    if previous_render_hover_updated then
      previous_render_hover_updated(owner, x, y)
    end
    live._update_code_copy_hover(owner, x, y)
  end
  view.on_mouse_left = function(owner, ...)
    local result = previous_mouse_left(owner, ...)
    local markdown_owner = owner.__markdown_live_owner
    if markdown_owner and markdown_owner.markdown_code_copy_hover_id then
      markdown_owner.markdown_code_copy_hover_id = nil
      core.redraw = true
    end
    return result
  end
end

function live._remove_code_copy_hover(view)
  if view.__markdown_live_previous_render_hover_updated then
    view.on_render_hover_updated = view.__markdown_live_previous_render_hover_updated
  else
    view.on_render_hover_updated = nil
  end
  if view.__markdown_live_previous_mouse_left then
    view.on_mouse_left = view.__markdown_live_previous_mouse_left
  else
    view.on_mouse_left = nil
  end
  view.__markdown_live_previous_render_hover_updated = nil
  view.__markdown_live_previous_mouse_left = nil
end

function live.attach(view)
  if not (view and view.extends and view:extends(Editor)) then return false end
  if view.__markdown_live_attached then return false end
  ensure_owner(view)
  live._install_code_copy_hover(view)
  footnotes.attach(view)
  heading_outline.attach(view)
  -- All providers must observe the reading lane during their installation.
  view.__markdown_live_attached = true
  view:add_visual_metric_provider(PROVIDER_ID, provider)
  view:add_decoration_provider(PROVIDER_ID, decoration_provider)
  -- Install gutter policy before the render provider reconstructs soft-wrap
  -- breaks so wrapping immediately uses the Live Preview content width.
  view:add_line_render_provider(PROVIDER_ID, provider)
  view:add_clipboard_paste_provider(PROVIDER_ID, clipboard_paste_provider)
  view:add_file_drop_provider(PROVIDER_ID, file_drop_provider)
  view:add_poi_provider(PROVIDER_ID, poi_provider)
  view:add_fold_listener(PROVIDER_ID, function(owner, event, fold)
    if not (fold and fold.kind == "markdown-callout") then return end
    local markdown_owner = owner.__markdown_live_owner
    local semantic_id = fold.metadata and fold.metadata.semantic_id
    local state = markdown_owner and semantic_id
      and markdown_owner.callout_fold_states
      and markdown_owner.callout_fold_states[semantic_id]
    if state and (event == "collapse" or event == "expand") then
      state.collapsed = fold.collapsed == true
      local metadata = fold.metadata or {}
      local position_key = table.concat({
        fold.line1, metadata.nesting_depth or 1, state.declaration or "",
      }, ":")
      markdown_owner.callout_fold_position_states[position_key] = state
    end
    if event == "collapse" or event == "expand" then
      owner:invalidate_line_render(PROVIDER_ID, fold.line1, fold.line1)
      owner:invalidate_visual_metrics(PROVIDER_ID, fold.line1, fold.line1)
    end
  end)
  view:add_selection_listener(PROVIDER_ID, function(owner, new_state, old_state)
    -- During mouse drag and IME interactions the renderer deliberately uses
    -- the frozen selection captured at interaction start. Rebuilding rows for
    -- every transient selection is therefore both expensive and ineffective;
    -- the interaction-end hook invalidates the final old/new ranges once.
    -- The initial click has the new selection in its interaction snapshot, so
    -- publish that state before the mouse drag starts.
    local interaction = owner.__line_render_interaction_state
    if interaction
      and selection_snapshot_key(interaction.selection_state)
        ~= selection_snapshot_key(new_state)
    then
      return
    end
    local affinity = owner.__markdown_task_source_affinity
    if affinity and affinity.selection_key ~= selection_snapshot_key(new_state) then
      owner.__markdown_task_source_affinity = nil
    end
    callout_runtime.expand_folds_for_selection(
      owner, new_state, "markdown-callout-caret-entered-body"
    )
    invalidate_selection_lines(owner, new_state, old_state)
  end)
  -- Live Preview needs soft wraps to keep prose inside its reading lane.
  -- Ordinary Editors may still keep the global unwrapped default.
  if not view.__wrapping_user_override then
    view:set_wrapping_enabled(true)
  end
  view.view_icon = live.view_icon
  if view_in_source_mode(view) then view.view_icon = nil end
  bind_semantic_model(view)
  bind_link_index(view)
  link_completion.ensure_provider()
  core.log_quiet("Markdown Live Preview attached to %s", view.buffer and view.buffer:get_name() or tostring(view))
  return true
end

function live.detach(view)
  if not (view and view.__markdown_live_attached) then return false end
  heading_outline.detach(view)
  live._remove_code_copy_hover(view)
  footnotes.detach(view)
  unbind_link_index(view)
  unbind_fence_service(view)
  unbind_semantic_model(view)
  clear_image_cache(view)
  callout_runtime.remove_folds(view, "markdown-callout-detach")
  view:remove_fold_listener(PROVIDER_ID)
  view:remove_visual_metric_provider(PROVIDER_ID)
  -- Restore ordinary gutter policy before removing rendered wrapping so the
  -- reconstruction returns directly to the Source/standard Editor width.
  view:remove_decoration_provider(PROVIDER_ID)
  view:remove_line_render_provider(PROVIDER_ID)
  view:remove_clipboard_paste_provider(PROVIDER_ID)
  view:remove_file_drop_provider(PROVIDER_ID)
  view:remove_poi_provider(PROVIDER_ID)
  view:remove_selection_listener(PROVIDER_ID)
  markdown_tables.hide_source(view)
  view.__markdown_task_source_affinity = nil
  view.__markdown_live_attached = nil
  view.view_icon = nil
  core.log_quiet("Markdown Live Preview detached from %s", view.buffer and view.buffer:get_name() or tostring(view))
  return true
end

---Show the caret's table as Markdown source until the caret leaves it.
function live.show_table_source(view)
  local line1, line2 = markdown_tables.show_source(view)
  if not line1 then return false end
  view:invalidate_line_render(PROVIDER_ID, line1, line2)
  view:invalidate_visual_metrics(PROVIDER_ID, line1, line2)
  core.log_quiet("Markdown table at %s:%d shows its source", view.buffer:get_name(), line1)
  core.redraw = true
  return true
end

function live.release(view, reason)
  if not (view and view.__markdown_live_owner) then return false end
  return view:remove_owned_feature(PROVIDER_ID, reason or "release")
end

function live.link_at_caret(view)
  if not (view and view.buffer and current_semantic_model(view)) then return nil end
  local state = current_selection_state(view)
  local line = state and state.selections and state.selections[1]
  local col = state and state.selections and state.selections[2]
  if not (line and col) then return nil end
  local text = source_line_text(view, line)
  local best, best_size
  for _, span in ipairs(semantic_link_spans(view, text, line)) do
    if col >= span.col1 and col < span.col2 then
      local size = span.col2 - span.col1
      if not best_size or size < best_size then best, best_size = span, size end
    end
  end
  if not best then return nil end
  return { line = line, col1 = best.col1, col2 = best.col2, link = best.link,
    resolution = resolve_live_link(view, best.link) }
end

function live.preview_link(view, link, source_line)
  local owner = view.__markdown_live_owner
  local index = owner and owner.link_index
  local resolution = index and index:resolve_preview(link, view.buffer.abs_filename)
    or resolve_live_link(view, link)
  if resolution.status ~= "resolved" or not resolution.path then return false, resolution.status end
  if resolution.subtarget_missing then
    core.log_quiet("Markdown preview skipped missing target: %s (%s)", link.raw_target, resolution.reason)
    return false, "missing"
  end
  return require("core.poi_preview").location(view, {
    line = source_line, path = resolution.path, target_line = resolution.line or 1,
  })
end

---Present baseline `texts` as rows of the presented table at `line`.
---`pairs[i]` is the current line that text i replaces, if any. Return nil
---outside a presented table. Otherwise return the table's lines, its rows
---when every text fits the grid, and the changed cells of lines
---`current_line1` to `current_line2`.
function live.table_baseline_preview(view, line, texts, pairs, current_line1, current_line2)
  if not live.is_live_mode(view) or not table_for_line(view, line) then return nil end
  local function layout_of()
    local table_node = table_for_line(view, line)
    if not table_node then return nil end
    local instance = render_semantic_model(view, table_node.source.line1)
      or markdown_model.peek(view.buffer)
    return instance and table_presentation.layout(view, table_node, instance)
  end
  local layout = layout_of()
  if not layout then return nil end
  local rows, current_cells = table_presentation.baseline_rows(
    view, layout_of, texts, pairs, current_line1, current_line2
  )
  core.log_quiet("Markdown table baseline preview at %s:%d: %s", view.buffer:get_name(),
    line, rows and "in grid" or "after table")
  return {
    line1 = layout.line1, line2 = layout.line2,
    rows = rows, current_cells = current_cells,
    -- Row heights follow the table's column widths.
    generation = function()
      return table_presentation.geometry_signature(view) .. ":"
        .. tostring(view.buffer.text_revision or 0)
    end,
  }
end

local function record_navigation_origin()
  require("core.panes").record_location()
end

local function open_link_resolution(resolution, target)
  if resolution.status == "external" then
    record_navigation_origin()
    return require("core.system_link").open(resolution.path)
  end
  if resolution.status ~= "resolved" then return false end
  if resolution.subtarget_missing then
    core.warn("Markdown link target not found: %s (%s)", target, resolution.reason)
    return false
  end
  local info = resolution.path and system.get_file_info(resolution.path)
  if (not info or info.type ~= "file") and not (resolution.entry and resolution.entry.buffer) then
    core.log_quiet("Markdown link target disappeared before activation: %s", tostring(resolution.path))
    return false
  end
  record_navigation_origin()
  if resolution.kind == "attachment" then
    return require("core.system_link").open(resolution.path)
  end
  local target_view = core.open_file(resolution.path, { line = resolution.line, col = 1 })
  return target_view ~= nil
end

function live.link_request(view)
  local request = {}
  view.__markdown_link_waiting = request
  local buffer, revision = view.buffer, view.buffer.text_revision
  local selections = view:get_selection_state().selections
  local selection = table.concat(selections, ":")
  -- Apply the click's caret reveal before recording the scroll that cancels this request.
  if view.size.y > 0 then view:scroll_to_make_visible(selections[1], selections[2]) end
  local scroll = view.scroll.to.y
  return function()
    if view.__markdown_link_waiting ~= request or core.active_view ~= view
      or view.buffer ~= buffer or buffer.text_revision ~= revision
      or view.scroll.to.y ~= scroll
      or table.concat(view:get_selection_state().selections, ":") ~= selection then
      core.log_quiet("Markdown link wait cancelled after source navigation: %s", buffer:get_name())
      return false
    end
    return true
  end
end

-- Wait only for file discovery. Destination facts come from the loaded Buffer.
local function open_when_indexed(view, link, index)
  core.log_quiet("Markdown link waits for the note index: %s", tostring(link.raw_target))
  local current = live.link_request(view)
  core.add_thread(function()
    local deadline = system.get_time() + 30
    while true do
      if not current() then return end
      if index:can_resolve() then
        live.open_link(view, { link = link })
        return
      end
      if system.get_time() >= deadline or index.status == "error" then break end
      coroutine.yield(0.05)
    end
    view.__markdown_link_waiting = nil
    core.warn("Markdown link not opened because the note index is not ready: %s", tostring(link.raw_target))
  end)
  return true
end

function live.open_buffer_subtarget(view, link, index, resolution)
  local info = system.get_file_info(resolution.path)
  if not (info and info.type == "file") and not core.buffer_registry:find(resolution.path) then return false end
  local current = live.link_request(view)
  local buffer = core.open_buffer(resolution.path, { background = true })
  local opened, status = true, "pending"
  index:resolve_buffer_subtarget(buffer, link.subtarget, current, function(target, reason)
    view.__markdown_link_waiting = nil
    if not target then
      opened, status = false, "missing"
      core.warn("Markdown link target not found: %s (%s)", link.raw_target, reason)
      return
    end
    resolution.line = target.line
    opened, status = open_link_resolution(resolution, link.raw_target), "resolved"
  end)
  return opened, status
end

function live.open_link(view, opts)
  opts = opts or live.link_at_caret(view)
  if not opts then return false, "no link at caret" end
  view.__markdown_link_waiting = nil
  local link = opts.link
  local owner = view.__markdown_live_owner
  local index = owner and owner.link_index
  -- The index chooses the file. Only the loaded Buffer determines its destination line.
  local resolution = resolve_live_link(view, link)
  if index and resolution.status ~= "external" then
    resolution = index:resolve_file(link, view.buffer.abs_filename)
  end
  if resolution.status == "pending" and index then
    return open_when_indexed(view, link, index), "pending"
  end
  if resolution.status == "missing" then
    local offered, reason = live.create_link_target(view, { link = link, resolution = resolution }, true)
    if not offered then
      core.warn("Markdown link target not found: %s (%s)", tostring(link.path), tostring(reason))
    end
    return offered, reason
  end
  if resolution.status ~= "resolved" and resolution.status ~= "external" then
    core.log_quiet("Markdown link not opened: status=%s target=%s", resolution.status, tostring(resolution.target))
    return false, resolution.status
  end
  if index and resolution.kind == "note" and link.subtarget then
    return live.open_buffer_subtarget(view, link, index, resolution)
  end
  -- A click on a link to another file asks how to open it, as a Terminal link does.
  if opts.x and resolution.status == "resolved" and resolution.kind ~= "note" then
    local items = require("core.file_link_menu").items(resolution.path)
    if items then return require("core.context_menu").open(opts.x, opts.y, items), "menu" end
  end
  return open_link_resolution(resolution, link.raw_target),
    resolution.subtarget_missing and "missing" or resolution.status
end

function live.allow_remote_image_once(view)
  local target = live.link_at_caret(view)
  local link = target and target.link
  if not (link and (link.kind == "image" or link.kind == "embed")
    and images.is_remote(link.path))
  then
    return false, "no remote image at caret"
  end
  local owner = view.__markdown_live_owner
  if not owner then return false, "Live Preview unavailable" end
  owner.one_shot_remote_images = owner.one_shot_remote_images or {}
  owner.one_shot_remote_images[link.path] = true
  clear_image_cache(view)
  view:invalidate_line_render(PROVIDER_ID, target.line, target.line)
  view:invalidate_visual_metrics(PROVIDER_ID, target.line, target.line)
  core.redraw = true
  core.log_quiet("Markdown remote image allowed once: %s", link.path)
  return true
end

function live.set_project_remote_image_trust(view, trusted)
  local project = view and view.buffer and core.current_project(view.buffer.abs_filename)
  if not project then return false, "Project unavailable" end
  local key = common.path_compare_key(common.normalize_path(project.path))
  config.markdown_live_trusted_remote_image_projects =
    config.markdown_live_trusted_remote_image_projects or {}
  config.markdown_live_trusted_remote_image_projects[key] = trusted and true or nil
  clear_image_cache(view)
  local owner = view.__markdown_live_owner
  local index = owner and owner.link_index
  if index then
    index.generation = index.generation + 1
    index:notify("remote-image-policy", trusted)
  else
    view:invalidate_line_render(PROVIDER_ID)
    view:invalidate_visual_metrics(PROVIDER_ID)
  end
  core.redraw = true
  core.log_quiet("Markdown remote image Project trust %s: %s", trusted and "enabled" or "disabled", project.path)
  return true
end

function live.remote_image_allowed(view, url)
  local project = view and view.buffer and core.current_project(view.buffer.abs_filename)
  return remote_image_allowed(view, url, project)
end

function live.create_link_target(view, target, confirm)
  target = target or live.link_at_caret(view)
  if not target then return false, "no link at caret" end
  local resolution = target.resolution
  if resolution.status ~= "missing" then return false, resolution.status end
  local link_path = (target.link.path or ""):match("^[^#?]*") or ""
  if target.link.kind == "image" then return false, "not a note" end
  if link_path == "" or link_path:match("^[%a][%w+.-]*:")
    or (common.is_absolute_path(link_path) and not link_path:match("^/[^/]"))
  then
    return false, "unsupported target"
  end
  local owner = view.__markdown_live_owner
  local index = owner and owner.link_index
  if not index then return false, "index unavailable" end
  -- A standard link names a file, with its extension. A Wikilink names a note.
  local kind = target.link.kind
  local abs, reason = index:new_note_path(link_path, view.buffer.abs_filename,
    { keep_extension = kind == "markdown" or kind == "reference" })
  if not abs then return false, reason end
  local function create()
    local info = system.get_file_info(abs)
    if info and info.type ~= "file" then return false, "target is not a file" end
    if not info then
      local parent = common.dirname(abs)
      local parent_info = system.get_file_info(parent)
      if not (parent_info and parent_info.type == "dir") then
        local ok, err = common.mkdirp(parent)
        if not ok then return false, err end
      end
      local file, err = io.open(abs, "wb")
      if not file then return false, err end
      local closed, close_err = file:close()
      if not closed then return false, close_err end
      core.log_quiet("Markdown link created file: %s", abs)
      index:update_path(abs)
    end
    record_navigation_origin()
    core.open_file(abs)
    if target.link.subtarget then
      core.warn("Markdown link target not found in note: %s", tostring(target.link.raw_target))
    end
    return true, abs
  end
  if not confirm then return create() end
  local note = vault_index.is_markdown(abs)
  core.nag_view:show(note and "Create Markdown Note" or "Create File",
    (note and "Create note?\n" or "Create file?\n") .. abs, {
    { text = "Create Note", default_yes = true },
    { text = "Cancel", default_no = true },
  }, function(item)
    if item.text ~= "Create Note" then return end
    local ok, err = create()
    if not ok then core.error("Could not create %s: %s", abs, tostring(err)) end
  end)
  return true, "confirmation"
end

function live.is_source_mode(view)
  return view_in_source_mode(view)
end

function live.is_live_mode(view)
  return view and view.__markdown_live_attached == true
    and not view_in_source_mode(view)
end

function live.set_source_mode(view, enabled, reason)
  if not (view and view.buffer and live.is_markdown_buffer(view.buffer)) then return false end
  ensure_owner(view)
  live.refresh_view(view)
  return apply_source_mode(view, enabled, reason or "command")
end

function live.toggle_source_mode(view, reason)
  return live.set_source_mode(view, not view_in_source_mode(view), reason or "toggle")
end

function live.refresh_view(view)
  if not (view and view.buffer) then return false end
  ensure_owner(view)
  if config.markdown_live_editor and live.is_markdown_buffer(view.buffer) then
    if view.__markdown_live_attached then
      bind_link_index(view)
      return false
    end
    return live.attach(view)
  else
    return live.detach(view)
  end
end

local function refresh_open_views()
  local panes = require "core.panes"
  local seen = {}
  for _, pane in ipairs(panes.ordered()) do
    for _, view in ipairs(panes.views(pane)) do
      if not seen[view] then seen[view] = true; live.refresh_view(view) end
    end
  end
end

function live.install()
  if live.__installed then return end
  live.__installed = true
  local old_set_active_view = core.set_active_view
  core.set_active_view = function(view, focus_context)
    focus_context = focus_context or core.focus_change_context(2)
    local result = old_set_active_view(view, focus_context)
    live.refresh_view(view)
    return result
  end


  refresh_open_views()
end

return live
