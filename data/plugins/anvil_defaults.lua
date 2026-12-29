-- mod-version:3 priority:1
-- Anvil first-party defaults, promoted from the old ~/.config/anvil/init.lua.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local panes = require "core.panes"
local style = require "core.style"
local startup = package.loaded["core.startup"]

config.wallpaper = "image1"

local function startup_measure(name, fn)
  if startup then return startup.measure(name, fn) end
  return fn()
end

local function plugin_defaults(name, defaults)
  if config.plugins[name] ~= false then
    config.plugins[name] = common.merge(defaults, config.plugins[name] or {})
  end
end

local core_plugins = {
  bookmarks = true,
  centered_editor = true,
  document_format = true,
  file_types = true,
  filetree = true,
  project_paths = true,
  sql_server = true,
  global_prompt_bar_sanitize = true,
  intellij_actions = true,
  intellij_find = true,
  keyboard_input_checker = true,
  keyboard_map = true,
  external_agents = true,
  pi_conversation = true,
  project_board = true,
  anvil_language_json = true,
  anvil_language_rust = true,
  selection_surround = true,
  smart_indent_rules = true,
  tabular_data_preview = true,
  theme_editor = true,
  terminal = true,
  untitled_recovery = true,
  untitled_tabs = true,
  updater = true,
}
core.first_party_core_plugins = core_plugins

local function assert_core_plugin_enabled(name)
  assert(
    config.plugins[name] ~= false,
    string.format('First-party core plugin "%s" cannot be disabled', name)
  )
end

local function require_core_plugin(name)
  assert_core_plugin_enabled(name)
  return require("plugins." .. name)
end

local function reload_core_plugin(name)
  assert_core_plugin_enabled(name)
  return core.reload_module("plugins." .. name)
end

plugin_defaults("autoreload", {
  always_show_nagview = false,
})
plugin_defaults("reload_diff_flash", {
  enabled = true,
  duration = 2.0,
  max_diff_cells = 2 * 1000 * 1000,
  max_diff_lines = 50000,
})
plugin_defaults("autorestart", {
  reload_type = "ask",
})
plugin_defaults("updater", {
  check_automatically = true,
})
plugin_defaults("autosave_fast", {
  enabled = true,
  timeout = 3,
  max_delay = 30,
  hide_dirty_markers = true,
})
plugin_defaults("untitled_recovery", {
  delay = 0.25,
  max_delay = 5,
  large_delay = 1.0,
  large_max_delay = 10,
  large_buffer_threshold = 1024 * 1024,
})
plugin_defaults("autocomplete", {
  min_len = 3,
  max_suggestions = 20,
  max_symbols = 10000,
  max_symbol_length = 40,
  suggestions_scope = "local",
  desc_font_size = 14,
  hide_icons = false,
  icon_position = "left",
  hide_info = false,
})
plugin_defaults("column_guides", {
  enabled = true,
  columns = { 100, 150 },
})
plugin_defaults("navigation_history", {
  enabled = true,
  sample_interval = 5,
  dwell_time = 10,
  far_lines = 40,
  far_columns = 80,
  near_lines = 8,
  near_columns = 20,
  edit_debounce = 1,
  edit_near_lines = 1,
  feedback = false,
  feedback_duration = 0.25,
})
plugin_defaults("centered_editor", {
  enabled = true,
  max_width = 1300,
  markdown_live_max_width = 800,
  scale_width = true,
  min_margin = 0,
  pane_views_only = true,
})
plugin_defaults("terminal", {
  prepare_session = true,
  prepare_pi = true,
  open_pi_as_conversation = false,
  shell = nil,
  cwd_mode = "project",
  scrollback_lines = 10000,
})
plugin_defaults("diffview", {
  layout = "unified",
  whitespace_mode = "trim",
  log_times = false,
  plain_text = false,
  plain_text_color = style.diffview_plain_text,
  fold_unchanged_by_default = false,
  fold_context_lines = 6,
  fold_min_lines = 16,
})
-- The Keyboard Map shows Alt chords as the keys that Alt Navigation, or the same AutoHotkey script, types.
plugin_defaults("keyboard_map", { alt_navigation = true })
-- The file types in the File Types Dialog. Each one registers its extensions together.
plugin_defaults("file_types", {
  types = {
    { name = "Markdown", extensions = { "md", "markdown" } },
    { name = "Text", extensions = { "txt" } },
    { name = "Log", extensions = { "log" } },
    { name = "CSV", extensions = { "csv" } },
    { name = "JSON", extensions = { "json", "jsonc" } },
    { name = "YAML", extensions = { "yaml", "yml" } },
    { name = "TOML", extensions = { "toml" } },
    { name = "INI", extensions = { "ini", "cfg", "conf" } },
    { name = "XML", extensions = { "xml" } },
    { name = "HTML", extensions = { "html", "htm" } },
    { name = "CSS", extensions = { "css" } },
    { name = "JavaScript", extensions = { "js", "mjs", "cjs" } },
    { name = "TypeScript", extensions = { "ts", "tsx" } },
    { name = "Lua", extensions = { "lua" } },
    { name = "Python", extensions = { "py" } },
    { name = "C", extensions = { "c", "h" } },
    { name = "C++", extensions = { "cpp", "cc", "cxx", "hpp", "hh" } },
    { name = "Rust", extensions = { "rs" } },
    { name = "Kotlin", extensions = { "kt", "kts" } },
    { name = "Odin", extensions = { "odin" } },
    { name = "SQL", extensions = { "sql" } },
    { name = "PowerShell", extensions = { "ps1", "psm1" } },
    { name = "Shell", extensions = { "sh" } },
  },
})
plugin_defaults("filetree", {
  show_hidden = true,
  delete_to_trash = PLATFORM == "Windows",
  folder_color = nil,
  folder_row_background = style.filetree_folder_row_background,
  show_line_hints = true,
})
plugin_defaults("git", {
  git_path = "git",
  log_page_size = 500,
  max_output = 16 * 1024 * 1024,
})
plugin_defaults("gitdiff_highlight", {
  local_diff_debounce_ms = 200,
  max_file_size = 2 * 1024 * 1024,
  max_diff_lines = 50000,
  overview = true,
  gutter = true,
})
if config.single_instance == nil then config.single_instance = true end
config.worker_pool_drain_budget_ms = config.worker_pool_drain_budget_ms or 1.0
config.worker_pool_drain_max_messages = config.worker_pool_drain_max_messages or 64
config.lsp = common.merge({
  enabled = false,
  -- Navigation waits longer than the old eager fallback so busy language servers
  -- such as clangd can finish Project-index-backed answers before Anvil falls
  -- back to local Tree-sitter results.
  navigation_timeout = 10,
}, config.lsp or {})

plugin_defaults("language_lua", {
  annotations = true,
})
plugin_defaults("lineguide", {
  enabled = false,
  width = 2,
  rulers = { config.line_limit },
  use_custom_color = false,
  custom_color = style.selection,
})
plugin_defaults("linewrapping", {
  mode = "letter",
  width_override = nil,
  guide = true,
  guide_color = nil,
  indent = true,
  wrapping_indent = 0,
  continuation_indicator = "↪",
  enable_by_default = false,
  max_default_file_size = 2 * 1024 * 1024,
  require_tokenization = false,
})
plugin_defaults("scale", {
  autodetect = true,
  default_scale = DEFAULT_SCALE,
  use_mousewheel = true,
})
-- IntelliJ-style navigation, custom actions/keybindings, and local workflow plugins.
require_core_plugin "intellij_actions"
reload_core_plugin "global_prompt_bar_sanitize"
require_core_plugin "intellij_find"
require_core_plugin "anvil_language_rust"
require_core_plugin "document_format"
require_core_plugin "untitled_recovery"
require_core_plugin "untitled_tabs"
require_core_plugin "selection_surround"
require_core_plugin "smart_indent_rules"
require_core_plugin "tabular_data_preview"
require_core_plugin "centered_editor"
require_core_plugin "theme_editor"
require_core_plugin "keyboard_input_checker"
-- With no Panes, Alt+Left reopens the last closed Pane instead of navigating
-- through Navigation History. Fuzzy Searcher installs a higher-priority
-- picker-local binding immediately below this one.
keymap.add({
  ["alt+left"] = function(...)
    if panes.count() > 0 then return false end
    return command.perform("core:reopen_last_closed_pane", ...)
  end,
})
if core.fuzzy_searcher_install_picker_keymaps then
  core.fuzzy_searcher_install_picker_keymaps()
end
if core.fuzzy_searcher_install_global_keymaps then
  core.fuzzy_searcher_install_global_keymaps()
end
local default_monospace_font_path = DATADIR .. "/fonts/JetBrainsMono-Regular.ttf"
local view_text_font_path = DATADIR .. "/fonts/FiraSans-Regular.ttf"
local prose_font_path = DATADIR .. "/fonts/CrimsonPro-Regular.ttf"
local prose_strong_font_path = DATADIR .. "/fonts/CrimsonPro-Bold.ttf"
local prose_emphasis_font_path = DATADIR .. "/fonts/CrimsonPro-Italic.ttf"
local prose_strong_emphasis_font_path = DATADIR .. "/fonts/CrimsonPro-SemiBoldItalic.ttf"
local prose_heading_font_path = DATADIR
  .. "/fonts/Merriweather_24pt-SemiBold.ttf"
local prose_heading_emphasis_font_path = DATADIR
  .. "/fonts/Merriweather_24pt-SemiBoldItalic.ttf"
local font_size = 14 * SCALE
local font_fallbacks = require "core.font_fallbacks"

local function load_text_font(primary_path, options, fallbacks, size)
  size = size or font_size
  return font_fallbacks.group(
    renderer.font.load(primary_path, size, options or { ligatures = true }), fallbacks, options
  )
end
local interface_fallbacks, code_fallbacks, terminal_fallbacks

local function load_default_monospace_fonts()
  local interface_size = style.font:get_size()
  local code_size = style.code_font:get_size()
  local terminal_size = style.terminal_font:get_size()
  style.font = load_text_font(
    default_monospace_font_path, { ligatures = true, hinting = "full" },
    interface_fallbacks, interface_size
  )
  style.code_font = load_text_font(
    default_monospace_font_path, { ligatures = true, hinting = "full" },
    code_fallbacks, code_size
  )
  style.terminal_font = load_text_font(
    default_monospace_font_path, { ligatures = false, hinting = "full" },
    terminal_fallbacks, terminal_size
  )
  style.terminal_bold_font = style.terminal_font:copy(
    terminal_size, { ligatures = false, hinting = "full", bold = true }
  )
  style.terminal_italic_font = style.terminal_font:copy(
    terminal_size, { ligatures = false, hinting = "full", italic = true }
  )
  style.terminal_bold_italic_font = style.terminal_font:copy(
    terminal_size, {
      ligatures = false, hinting = "full", bold = true, italic = true,
    }
  )
end

interface_fallbacks = startup_measure(
  "font_interface_fallback_loading",
  function() return font_fallbacks.load(font_size, "interface") end
)
code_fallbacks = startup_measure(
  "font_code_fallback_loading",
  function() return font_fallbacks.load(font_size, "code") end
)
terminal_fallbacks = code_fallbacks

startup_measure("font_primary_loading", function()
  load_default_monospace_fonts()
end)
-- View text and Live Preview prose have independent font choices.
startup_measure("font_typography_construction", function()
  style.big_font = load_text_font(prose_heading_font_path, nil, interface_fallbacks, 46 * SCALE)
  style.view_text_font = load_text_font(view_text_font_path, nil, interface_fallbacks)
  style.markdown_body_font = load_text_font(
    prose_font_path, nil, interface_fallbacks, 15 * SCALE
  )
  -- Keep the wrap arrow on Inter's monochrome text glyph instead of allowing
  -- the code-font fallback group to select Segoe UI Emoji's boxed arrow.
  style.soft_wrap_indicator_font = load_text_font(
    DATADIR .. "/fonts/Inter-Regular.ttf", nil, interface_fallbacks
  )
  style.prose_strong_font = load_text_font(
    prose_strong_font_path, nil, interface_fallbacks
  )
  style.prose_emphasis_font = load_text_font(
    prose_emphasis_font_path, nil, interface_fallbacks
  )
  style.prose_strong_emphasis_font = load_text_font(
    prose_strong_emphasis_font_path, nil, interface_fallbacks
  )
  style.prose_heading_font = load_text_font(
    prose_heading_font_path, nil, interface_fallbacks
  )
  style.prose_heading_emphasis_font = load_text_font(
    prose_heading_emphasis_font_path, nil, interface_fallbacks
  )
  local font_categories = require "core.font_categories"
  font_categories.apply("view_text", "fira_sans")
  font_categories.apply("prose", "crimson_pro")
  font_categories.apply("headings", "merriweather")
end)
-- Keep scrollbars visible in a small/contracted form instead of expanding/fading.
-- Set this before constructing Views such as the File Tree.
config.force_scrollbar_status = "contracted"
-- First-party editable file tree.
require_core_plugin "bookmarks"
require_core_plugin "filetree"
require_core_plugin "project_paths"
config.plugins.sql_server = { max_rows = 1000, timeout_seconds = 0, run_generated_select = true, history_entries = 500,
  connect_on_open = true }
require_core_plugin "sql_server"
-- In a SQL Editor, Ctrl+Enter runs only the selection, as in DbVisualizer.
keymap.add({ ["ctrl+return"] = { "sql_server:run_selection" } })
keymap.add({ ["f2"] = "sql_server:edit_cell", ["return"] = "sql_server:edit_cell", ["delete"] = "sql_server:delete_rows",
  ["ctrl+z"] = "sql_server:undo_change", ["ctrl+y"] = "sql_server:redo_change", ["ctrl+shift+z"] = "sql_server:redo_change",
  ["ctrl+s"] = "sql_server:show_change_script" })
require_core_plugin "terminal"
-- Use hard tabs for indentation, displayed at 4 columns.
config.indent_size = 4
config.tab_type = "hard"
-- Match IntelliJ/VSCode-style occurrence selection.
config.select_add_next_no_case = true
-- Show enough Prompt Bar suggestions for quick scanning.
config.max_visible_commands = 20
-- Integrated app-owned titlebar. On Windows this uses native non-client
-- integration for shadow/resize/snap behavior while Lua draws the top bar.
if PLATFORM == "Windows" then
  config.borderless = true
end
-- Cleaner tabs: grow to fit titles between compact min/max widths.
style.tab_min_width = 110 * SCALE
style.tab_max_width = 250 * SCALE
style.tab_width = style.tab_min_width
-- Pane Tabs follow short labels closely while retaining a useful click target.
config.integrated_titlebar_tab_min_width = 48 * SCALE
-- Keep the official autosave plugin disabled if it ever gets installed later.
config.plugins.autosave = false
-- Re-apply local shortcuts after plugins that append their own bindings.
if core.intellij_find_install_shortcut_override then
  core.intellij_find_install_shortcut_override()
end
if core.fuzzy_searcher_install_global_keymaps then
  core.fuzzy_searcher_install_global_keymaps()
end
keymap.add_direct({
  ["ctrl+alt+f"] = "terminal:find",
})
keymap.add_direct({
  ["ctrl+shift+d"] = "editor:go_to_line",
  ["ctrl+shift+D"] = "editor:go_to_line",
  ["ctrl+pageup"] = "core:previous_point_of_interest",
  ["f6"] = "core:previous_point_of_interest",
  ["ctrl+pagedown"] = "core:next_point_of_interest",
  ["f7"] = "core:next_point_of_interest",
  ["alt+8"] = "core:previous_remote_point_of_interest",
  ["alt+9"] = "core:next_remote_point_of_interest",
})
-- Enable Markdown Live Preview by default while preserving an explicit
-- USERDIR/project-module override loaded before first-party defaults.
if config.markdown_live_editor == nil then config.markdown_live_editor = true end
-- Keep fuzzy searcher previews raw until live preview cost is addressed.
if config.fuzzy_searcher_markdown_preview == nil then
  config.fuzzy_searcher_markdown_preview = false
end
if config.markdown_live_reveal_mode == nil then config.markdown_live_reveal_mode = "construct" end
if config.markdown_live_interactive_tables == nil then
  config.markdown_live_interactive_tables = true
end
if config.markdown_live_heading_line_height == nil then
  config.markdown_live_heading_line_height = 1.08
end
-- Keep a smaller context around the caret in the Markdown Live Editor.
if config.markdown_live_scroll_context_lines == nil then
  config.markdown_live_scroll_context_lines = 14
end
if config.markdown_live_indent_spaces == nil then
  config.markdown_live_indent_spaces = 8
end
if config.markdown_live_link_path_policy == nil then
  config.markdown_live_link_path_policy = "shortest_unique"
end
config.markdown_live_render_images = true
config.markdown_live_download_remote_images = false
if config.markdown_live_trusted_remote_image_projects == nil then
  config.markdown_live_trusted_remote_image_projects = {}
end
if config.markdown_live_attachment_folder == nil then
  config.markdown_live_attachment_folder = "attachments"
end
if config.markdown_live_attachment_link_format == nil then
  config.markdown_live_attachment_link_format = "wikilink"
end
require "core.markdown"
-- Wrap long lines at word boundaries and visually indent continuations.
config.plugins.linewrapping.mode = "word"
config.plugins.linewrapping.indent = true
config.plugins.linewrapping.wrapping_indent = 6
-- Keep the current-line background visible even while text is selected.
config.highlight_current_line = true
-- Keep 28 lines of vertical context around the caret when moving/typing.
config.scroll_context_lines = 28
-- Use one short cubic transition for visible viewport movement.
config.transitions = true
config.disabled_transitions.scroll = false
config.scroll_animation_type = "cubic"
config.scroll_transition_duration = 0.08
config.animation_rate = 4
-- Mouse wheel step; default is 70 * SCALE.
config.mouse_wheel_scroll = 120 * SCALE
