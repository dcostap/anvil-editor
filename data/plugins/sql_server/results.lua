local core = require "core"
local common = require "core.common"
local command = require "core.command"
local style = require "core.style"
local ui = require "core.ui"
local footer = require "plugins.tabular_data_preview.footer"
local Preview = require "plugins.tabular_data_preview"
local CellEditor = require "plugins.sql_server.cell_editor"

local Results = Preview:extend()
local empty = { headers = {}, rows = {}, column_count = 0, distinct_values = {} }
function Results:__tostring() return "SQLResults" end

local function show_messages(view)
  local text = view:messages_text()
  return require("core.panes").place(function()
    return require("core.textview").from_text(text, { name = "SQL Messages" })
  end, { placement = "current", focus = true })
end

function Results:new(connection_name)
  self.connection_name = connection_name
  self.message = "Running SQL…"
  self.title = "SQL Results · " .. connection_name
  Preview.new(self, nil, nil, empty)
end

function Results:get_name() return self.title end
function Results:get_state() return nil end

function Results:begin_run(cancel, explain, text)
  self.cancel_query = cancel
  self.data = nil
  self.run_text = text
  self.kind = explain and "Explain Plan" or "SQL Results"
  self.message = explain and "Reading plan…" or "Running SQL…"
  self.title = self.kind .. " · " .. self.connection_name
  self.tab_cache = nil
  self:publish_model(empty, 0)
end

-- All server messages in order, as SSMS's Messages tab shows them.
function Results:messages_text()
  local data, lines = self.data or {}, {}
  for _, message in ipairs(data.messages or {}) do lines[#lines + 1] = message.text end
  if data.cancelled then lines[#lines + 1] = "SQL cancelled. Committed changes remain." end
  if data.error and not (data.messages and #data.messages > 0) then lines[#lines + 1] = data.error end
  if data.limited then lines[#lines + 1] = "A result limit cut the shown results. Later statements still ran." end
  if data.transaction_count and data.transaction_count > 0 then
    lines[#lines + 1] = string.format("Open transactions: %d. Commit or roll back.", data.transaction_count)
  end
  return #lines > 0 and table.concat(lines, "\n") or self.message
end

local function set_title(self)
  self.title = string.format("%s%s · %s", self.kept and "Kept " or "", self.kind or "SQL Results", self.connection_name)
  self.tab_cache = nil
end

-- Shows result `index` of the run. `state` gives its filter, sort, column widths and scroll; without it, the
-- result starts with fitted columns and no filter.
function Results:show_result(index, state)
  local model = self.data and self.data.results and self.data.results[index]
  if not model then return false end
  model.missing_label = "NULL"
  state = state or { filters = {}, column_widths = {}, x = 0, y = 0 }
  self.result_index = index
  self.filters, self.sort, self.column_widths = state.filters, state.sort, state.column_widths
  self.scroll.x, self.scroll.y, self.scroll.to.x, self.scroll.to.y = state.x, state.y, state.x, state.y
  self:publish_model(model, index)
  self.result_warning = self.data.error or (self.data.limited and "Result limit reached. Some results are cut.") or model.warning
  set_title(self)
  core.redraw = true
  return true
end

-- Shows result `index` (default 1) of the finished run. The result keeps the connection and the database of
-- its Query at this time, for its edits and scripts.
function Results:complete(data, index)
  self.cancel_query = nil
  if self.cell_editor then self.cell_editor:close(false) end
  self.data = data
  self.result_index = nil
  self.edits, self.deletes, self.edit_info, self.edit_error = {}, {}, nil, nil
  if self.source_buffer then
    local sql = require "plugins.sql_server"
    local c = sql.connection_for(self.source_buffer)
    self.connection_id, self.run_database = c and c.id, sql.other_database(self.source_buffer)
  end
  self.undo_steps, self.redo_steps = {}, {}
  local last = data.messages and data.messages[#data.messages]
  if data.cancelled then
    self.message = "SQL cancelled. Committed changes remain."
  elseif data.error then
    self.message = data.error
  elseif last then
    self.message = last.text
  else
    self.message = "SQL finished."
  end
  if not data.cancelled and data.transaction_count and data.transaction_count > 0 then
    self.message = self.message .. "  ·  Transaction open"
  end
  if not self:show_result(index or 1) then set_title(self); self:publish_model(empty, 0) end
  core.redraw = true
end

-- The result's Tab: its number in the run, unless it is kept, and its row count. A result without a table
-- shows the run's last message.
local ERROR_ICON = "\u{F0028}"
function Results:tab_item()
  local item = self.tab_cache
  if item then return item end
  item = {}
  if not self.kept then item.number = self.result_index end
  if self.cancel_query then
    item.name = "\u{280B} Running"
  elseif self.model.column_count > 0 then
    local rows = #self.model.rows
    item.name = rows == 1 and "1 row" or string.format("%d rows", rows)
  else
    item.name = self.message:gsub("\n.*", "")
    if self.data and self.data.error then
      item.icon = { kind = "ui", glyph = ERROR_ICON, font = ui.small_icon_font(), color = style.error }
    end
  end
  self.tab_cache = item
  return item
end

-- Pending edits show in their cells until the user scripts or discards them.
function Results:cell_value(display_row, column)
  local row = self:source_row(display_row)
  local edits = row and self.edits and self.edits[row]
  if edits and edits[column] ~= nil then return edits[column] end
  return Preview.cell_value(self, display_row, column)
end

local tints = setmetatable({}, { __mode = "k" })
local function tint(color)
  local t = tints[color]
  if not t then t = { color[1], color[2], color[3], 48 }; tints[color] = t end
  return t
end
function Results:cell_style(display_row, column)
  local row = self:source_row(display_row)
  if not row or not self.edits then return end
  if self.deletes[row] then return tint(style.error), style.dim, column == 1 and style.error or nil, true end
  local edits = self.edits[row]
  if edits and edits[column] ~= nil then return tint(style.accent), nil, style.accent end
end

function Results:draw_header()
  if self.model.column_count > 0 then Preview.draw_header(self) end
end

function Results:draw()
  Preview.draw(self)
  if self.cell_editor then self.cell_editor:draw() end
end

local function limit_label(buffer)
  local limit = require("plugins.sql_server").row_limit(buffer)
  if buffer.sql_row_limit == false then return "No Row Limit" end
  return "Limit " .. tostring(limit):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
end

function Results:add_footer_buttons(buttons)
  local changes = self.edits and require("plugins.sql_server.edit").change_count(self) or 0
  if self.cancel_query then footer.add(buttons, "cancel", "Cancel") end
  if changes > 0 then
    footer.add(buttons, "script", changes == 1 and "Show Script · 1 Change" or string.format("Show Script · %d Changes", changes))
    footer.add(buttons, "discard", "Discard")
  end
  if self.source_buffer then
    footer.add(buttons, "limit", limit_label(self.source_buffer), self.data and (self.data.limited
      or self.result_warning == self.model.warning and self.model.truncated))
  end
  Preview.add_footer_buttons(self, buttons)
  if self.data then footer.add(buttons, "messages", "Messages") end
  if self.kept then footer.add(buttons, "sql", "SQL") end
end

function Results:footer_summary()
  if self.cancel_query then return self.message, style.dim end
  if self.result_warning then return self.result_warning, style.warn end
  return footer.summary(self, self.data and self.data.seconds)
end

function Results:draw_status()
  if self.model.column_count > 0 then
    Preview.draw_status(self)
  else
    common.draw_text(style.font, style.dim, self.message, "center", self.position.x, self.position.y,
      self.size.x, self.size.y - self:footer_height())
  end
end

local LIMITS = { 100, 1000, 10000 }
function Results:press_footer_button(b)
  if b.id == "cancel" then
    if self.cancel_query then self.cancel_query() end
  elseif b.id == "messages" then
    show_messages(self)
  elseif b.id == "sql" then
    return self:open_script(self.run_text)
  elseif b.id == "script" then
    self:show_change_script()
  elseif b.id == "discard" then
    self:discard_changes()
  elseif b.id == "limit" then
    local items = {}
    for _, limit in ipairs(LIMITS) do
      items[#items + 1] = { label = limit_label({ sql_row_limit = limit }),
        command = "sql_server:set_row_limit", args = { self.source_buffer, limit } }
    end
    items[#items + 1] = { label = "No Row Limit", command = "sql_server:set_row_limit", args = { self.source_buffer, false } }
    return require("core.context_menu").open(b.x, b.y, items, { anchor = b })
  else
    return Preview.press_footer_button(self, b)
  end
  return true
end

function Results:activate_cell()
  return self:edit_cell()
end

function Results:cell_menu_items()
  local items = Preview.cell_menu_items(self)
  for _, item in ipairs {
    "-",
    { label = "Edit Cell", command = "sql_server:edit_cell" },
    { label = "Set to NULL", command = "sql_server:set_cell_null" },
    { label = "Revert Cells", command = "sql_server:revert_cells" },
    { label = "Delete Rows", command = "sql_server:delete_rows" },
    { label = "Script Rows as INSERT", command = "sql_server:script_rows_as_insert" },
    { label = "Script Rows as SELECT", command = "sql_server:script_rows_as_select" },
    { label = "Related Rows", command = "sql_server:related_rows" },
    "-",
    { label = "Undo Change", command = "sql_server:undo_change" },
    { label = "Redo Change", command = "sql_server:redo_change" },
    { label = "Show Change Script", command = "sql_server:show_change_script" },
    { label = "Discard Changes", command = "sql_server:discard_changes" },
    "-",
    { label = "Previous Result", command = "sql_server:previous_result" },
    { label = "Next Result", command = "sql_server:next_result" },
    { label = "Messages", command = "sql_server:messages" },
    { label = "Go to Error", command = "sql_server:results_go_to_error" },
    { label = "Cancel SQL", command = "sql_server:cancel" },
  } do items[#items + 1] = item end
  return items
end

-- Runs action(info) once SQL Server has described the result, or warns.
function Results:with_edit_info(action)
  local sql = require "plugins.sql_server"
  return require("plugins.sql_server.edit").prepare(sql, self, function(info)
    if not self.closed then action(info) end
  end)
end

-- A change names a cell (`row`, `column`, `value`) or a row's delete mark
-- (`row`, `delete`). A value equal to the row's own value, or nil, removes the
-- cell's edit. Each call is one step for Undo Change.
local function current(self, change)
  if change.column then
    local edits = self.edits[change.row]
    return edits and edits[change.column]
  end
  return self.deletes[change.row]
end
local function put(self, change, value)
  if change.column then
    local edits = self.edits[change.row] or {}
    if value == change.row.cells[change.column] then value = nil end
    edits[change.column] = value
    self.edits[change.row] = next(edits) and edits or nil
  else
    self.deletes[change.row] = value or nil
  end
end
local function apply_step(self, step, side)
  for _, change in ipairs(step) do put(self, change, change[side]) end
  self.edit_revision = (self.edit_revision or 0) + 1
  core.redraw = true
end
function Results:apply_changes(changes)
  local step = {}
  for _, change in ipairs(changes) do
    local before, value = current(self, change), change.delete
    if change.column then value = change.value end
    put(self, change, value)
    local after = current(self, change)
    if before ~= after then step[#step + 1] = { row = change.row, column = change.column, before = before, after = after } end
  end
  if #step == 0 then return false end
  self.undo_steps[#self.undo_steps + 1] = step
  self.redo_steps = {}
  self.edit_revision = (self.edit_revision or 0) + 1
  core.redraw = true
  return true
end
function Results:undo_change()
  local step = table.remove(self.undo_steps)
  if not step then return false end
  apply_step(self, step, "before")
  self.redo_steps[#self.redo_steps + 1] = step
  return true
end
function Results:redo_change()
  local step = table.remove(self.redo_steps)
  if not step then return false end
  apply_step(self, step, "after")
  self.undo_steps[#self.undo_steps + 1] = step
  return true
end
function Results:set_value(row, column, value)
  return self:apply_changes({ { row = row, column = column, value = value } })
end

-- True when Anvil keeps only the start of the cell's value (`row.cut`) and no
-- edit replaced it. Edits and scripts must not use such a value.
function Results:is_cut(row, column)
  local edits = self.edits and self.edits[row]
  return row.cut ~= nil and row.cut[column] == true and not (edits and edits[column] ~= nil)
end

function Results:cut_message(column)
  return string.format("Anvil has only the first 32,768 characters of a value in %s.", self.model.headers[column])
end

-- Opens the in-cell editor at the focused cell. Without `text`, it starts with
-- the value selected. A typed `text` replaces the value. The result's columns
-- can arrive after the editor opens; a column that cannot change closes it.
function Results:edit_cell(text)
  local row, column, display_row = self:focus_cell()
  if not row or not self.edits or self.cell_editor then return false end
  if self:is_cut(row, column) then core.warn("%s Change it with SQL.", self:cut_message(column)); return false end
  local value = self:cell_value(display_row, column)
  if not text and value and value:find("[\r\n]") then core.warn("Edit values with line breaks in a script."); return false end
  local editor = CellEditor(self, row, column, display_row, text or value or "", text == nil)
  self.cell_editor = editor
  local function check(info)
    if info.columns[column].editable then return true end
    core.warn("Column %s is not a column of %s that can change.", self.model.headers[column], info.table)
  end
  self:with_edit_info(function(info)
    if self.cell_editor == editor then
      if not check(info) then editor:close(false) end
    elseif editor.step and editor.step == self.undo_steps[#self.undo_steps] and not check(info) then
      self:undo_change()
      table.remove(self.redo_steps)
    end
  end)
  -- No columns and no read under way: the result cannot change.
  if self.cell_editor == editor and not self.edit_info and not self.describing then editor:close(false) end
  return true
end

function Results:end_cell_edit(editor, keep, row_delta, column_delta)
  if self.cell_editor ~= editor then return end
  self.cell_editor = nil
  if keep and self.edits then
    local info = self.edit_info
    if (not info or info.columns[editor.column].editable)
        and self:apply_changes({ { row = editor.row, column = editor.column, value = editor:text() } }) then
      editor.step = self.undo_steps[#self.undo_steps]
    end
  end
  if keep and (row_delta ~= 0 or column_delta ~= 0) then self:move_selection(row_delta, column_delta, false) end
end

-- Typing over a cell, or Backspace, starts the editor.
function Results:supports_text_input() return self.edits ~= nil end
function Results:on_text_input(text)
  if self.selection_focus and self.edits then return self:edit_cell(text) end
  return false
end
function Results:on_key_pressed(key, ...)
  if key == "backspace" and self.selection_focus and self.edits then return self:edit_cell("") end
  return Preview.on_key_pressed(self, key, ...)
end

-- Revert Cells puts back the values of the selected cells and keeps their rows.
function Results:revert_cells()
  local row1, column1, row2, column2 = self:selection_bounds()
  if not row1 then return false end
  local changes = {}
  for display_row = row1, row2 do
    local row = self:source_row(display_row)
    changes[#changes + 1] = { row = row, delete = nil }
    for column = column1, column2 do changes[#changes + 1] = { row = row, column = column, value = nil } end
  end
  return self:apply_changes(changes)
end

function Results:view_cell()
  local row, column = self:focus_cell()
  if not Preview.view_cell(self) then return false end
  if self:is_cut(row, column) then
    core.warn("SQL Server sent more of this value. Anvil keeps its first 32,768 characters.")
  end
  return true
end

function Results:set_cells_null()
  local row1, column1, row2, column2 = self:selection_bounds()
  if not row1 then return false end
  return self:with_edit_info(function(info)
    local changes = {}
    for display_row = row1, row2 do
      local row = self:source_row(display_row)
      for column = column1, column2 do
        if info.columns[column].editable then changes[#changes + 1] = { row = row, column = column, value = false } end
      end
    end
    self:apply_changes(changes)
  end)
end

function Results:delete_rows()
  local row1, _, row2 = self:selection_bounds()
  if not row1 then return false end
  return self:with_edit_info(function()
    local changes = {}
    for display_row = row1, row2 do
      local row = self:source_row(display_row)
      changes[#changes + 1] = { row = row, delete = not self.deletes[row] or nil }
    end
    self:apply_changes(changes)
  end)
end

-- The database of the result's Query when USE moved it, or nil.
function Results:database()
  return self.run_database
end

-- A script opens in a new SQL Query on the result's connection and runs nothing.
-- It starts with USE for a result of another database.
function Results:open_script(text)
  local sql = require "plugins.sql_server"
  local editor = sql.new_query(self.connection_id)
  if not editor then return false end
  editor.buffer:text_input(sql.in_database(sql.find(self.connection_id), self:database(), text))
  editor.buffer:set_selection(1, 1)
  return true
end

function Results:show_change_script()
  local edit = require "plugins.sql_server.edit"
  if not self.edit_info or edit.change_count(self) == 0 then return false end
  core.log_quiet("SQL Server: scripted %d result change(s)", edit.change_count(self))
  return self:open_script(edit.script(self))
end

-- Script Rows as INSERT or as SELECT, for the selected rows of the result's table.
function Results:script_rows(kind)
  local row1, column1, row2, column2 = self:selection_bounds()
  if not row1 then return false end
  return self:with_edit_info(function()
    local edit = require "plugins.sql_server.edit"
    local text, reason, note
    if kind == "insert" then text, reason = edit.insert_script(self, row1, row2)
    else text, reason, note = edit.select_script(self, row1, column1, row2, column2) end
    if not text then core.warn("%s", reason); return end
    core.log_quiet("SQL Server: scripted %d result row(s) as %s", row2 - row1 + 1, kind)
    self:open_script(text)
    if note then core.warn("%s", note) end
  end)
end

-- Lists the rows that foreign keys link to the selected rows. A choice opens
-- its SELECT in a new SQL Query, which runs at once like other generated SELECTs.
function Results:related_rows()
  local row1, column1, row2 = self:selection_bounds()
  if not row1 then return false end
  local sql = require "plugins.sql_server"
  local catalog = self.source_buffer and sql.catalog_for(self.source_buffer)
  if not catalog then core.warn("Wait for the database's foreign keys."); return false end
  return self:with_edit_info(function()
    local items, reason = require("plugins.sql_server.edit").related(self, catalog, row1, row2)
    if not items then core.warn("%s", reason); return end
    local menu = {}
    for i, item in ipairs(items) do
      menu[i] = { label = item.label, command = "sql_server:open_related_rows", args = { self, item.text } }
    end
    local anchor = self:cell_anchor(row1, column1)
    require("core.context_menu").open(anchor.x, anchor.y, menu, { anchor = anchor })
  end)
end

function Results:open_related_rows(text)
  local sql = require "plugins.sql_server"
  if not self:open_script(text) then return false end
  core.log_quiet("SQL Server: opened related rows")
  if require("core.config").plugins.sql_server.run_generated_select then sql.run(core.active_view, { whole_buffer = true }) end
  return true
end

-- Opens an export of the shown rows, and warns when it holds cut values.
function Results:export(mode)
  local opened = Preview.export(self, mode)
  for display_row = 1, self:row_count() do
    if self:source_row(display_row).cut then
      core.warn("Anvil has only the first 32,768 characters of some values.")
      break
    end
  end
  return opened
end

-- Discard Changes is one step for Undo Change.
function Results:discard_changes()
  local changes = {}
  for row, edits in pairs(self.edits) do
    for column in pairs(edits) do changes[#changes + 1] = { row = row, column = column, value = nil } end
  end
  for row in pairs(self.deletes) do changes[#changes + 1] = { row = row, delete = nil } end
  return self:apply_changes(changes)
end

local function copy_filters(filters)
  local copy = {}
  for column, selected in pairs(filters) do
    copy[column] = {}
    for value in pairs(selected) do copy[column][value] = true end
  end
  return copy
end

-- A Kept Result stays when the next run replaces the other results, like a pinned Tab. It keeps its SQL, its
-- connection and its edits. A released result goes with the next run.
function Results:can_keep()
  return self.data ~= nil and not self.cancel_query
end

function Results:set_kept(kept)
  if kept == (self.kept == true) or not self:can_keep() then return false end
  self.kept = kept or nil
  set_title(self)
  core.log_quiet("SQL Server: %s a result", kept and "kept" or "released")
  return true
end

-- A kept copy of the result with the same rows, filter, sort, column widths and scroll, without its edits.
function Results:copy()
  local copy = Results(self.connection_name)
  copy.kept, copy.kind, copy.run_text, copy.source_buffer = true, self.kind, self.run_text, self.source_buffer
  local widths = {}
  for i, width in ipairs(self.column_widths) do widths[i] = width end
  copy:complete(self.data, self.result_index or 1)
  copy.connection_id, copy.run_database, copy.message = self.connection_id, self.run_database, self.message
  if self.result_index then
    copy:show_result(self.result_index, { filters = copy_filters(self.filters), column_widths = widths,
      sort = self.sort and { column = self.sort.column, direction = self.sort.direction },
      x = self.scroll.to.x, y = self.scroll.to.y })
  end
  return copy
end

function Results:on_close()
  if self.cell_editor then self.cell_editor:close(false) end
  if self.cancel_query then self.cancel_query() end
  Preview.on_close(self)
end

command.add(function()
  local view = core.active_view
  return view and view:is(Results) and view:can_keep(), view
end, {
  ["sql_server:toggle_keep_result"] = function(view) return view:set_kept(not view.kept) end,
})
command.add(Results, {
  ["sql_server:messages"] = show_messages,
})
command.add(function()
  local view = core.active_view
  return view and view:is(Results) and view.edits ~= nil and view.selection_focus ~= nil, view
end, {
  ["sql_server:edit_cell"] = function(view) return view:edit_cell() end,
  ["sql_server:set_cell_null"] = function(view) return view:set_cells_null() end,
  ["sql_server:delete_rows"] = function(view) return view:delete_rows() end,
  ["sql_server:revert_cells"] = function(view) return view:revert_cells() end,
  ["sql_server:script_rows_as_insert"] = function(view) return view:script_rows("insert") end,
  ["sql_server:script_rows_as_select"] = function(view) return view:script_rows("select") end,
  ["sql_server:related_rows"] = function(view) return view:related_rows() end,
})
command.add(function(view, text)
  return view ~= nil and type(text) == "string" and not view.closed, view, text
end, {
  ["sql_server:open_related_rows"] = function(view, text) return view:open_related_rows(text) end,
})
command.add(function()
  local view = core.active_view
  return view and view:is(Results) and view.edits ~= nil
    and require("plugins.sql_server.edit").change_count(view) > 0, view
end, {
  ["sql_server:show_change_script"] = function(view) return view:show_change_script() end,
  ["sql_server:discard_changes"] = function(view) return view:discard_changes() end,
})
command.add(function()
  local view = core.active_view
  return view and view:is(Results) and view.undo_steps ~= nil and #view.undo_steps > 0, view
end, {
  ["sql_server:undo_change"] = function(view) return view:undo_change() end,
})
command.add(function()
  local view = core.active_view
  return view and view:is(Results) and view.redo_steps ~= nil and #view.redo_steps > 0, view
end, {
  ["sql_server:redo_change"] = function(view) return view:redo_change() end,
})
command.add(function()
  local view = core.active_view
  local buffer = view and view:is(Results) and view.source_buffer
  return buffer and require("plugins.sql_server").error_line(buffer) ~= nil, view, buffer
end, {
  ["sql_server:results_go_to_error"] = function(_, buffer)
    for _, editor in ipairs(core.get_views_referencing_buffer(buffer)) do
      local pane = require("core.panes").pane_for_view(editor)
      if pane then
        require("core.panes").present(editor, { focus = true })
        return command.perform("sql_server:go_to_error")
      end
    end
    return false
  end,
})

return Results
