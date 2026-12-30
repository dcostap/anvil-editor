local style = require "core.style"
local common = require "core.common"

-- Anvil Light2 theme: Light's syntax colors on yegge.ai's light paper.
-- Reference: https://yegge.ai/style.css (light palette, 2026-09-25).
-- The site selects white text on solid oxblood. Anvil does not recolor
-- selected syntax text, so selected backgrounds use translucent oxblood.

local function c(hex)
  return { common.color("#" .. hex) }
end

local C = {
  -- editor/UI colors from IntelliJ Light / ExpUI Light
  text_fg = "1a1814",
  text_bg = "f5ead7",
  caret_row = "ebdec5",
  gutter_bg = "ebdec5",
  ignored = "6b6257",
  scrollbar_thumb = "c9ccd6",
  scrollbar_thumb_hover = "aeb3c2",
  scrollbar_thumb_active = "8f96a8",
  tearline = "d6cfc1",
  whitespace = "b3a995",

  -- attributes from IntelliJ Light / ExpUI Light
  ctrl_clickable = "6b1d1d",
  ctrl_clickable_effect = "6b1d1d",
  block_comment = "8c8c8c",
  class_name = "174be6",
  constant = "871094",
  doc_comment = "8c8c8c",
  doc_comment_tag = "8c8c8c",
  doc_comment_tag_effect = "999999",
  doc_comment_tag_value = "3d3d3d",
  doc_markup = "008000",
  function_call = "080808",
  function_declaration = "00627a",
  identifier = "080808",
  instance_field = "871094",
  interface_name = "174be6",
  interface_effect = "3777e6",
  invalid_string_escape = "067d17",
  invalid_string_escape_effect = "ff0000",
  keyword = "0033b3",
  metadata = "9e880d",
  number = "1750eb",
  semicolon = "080808",
  static_field = "871094",
  static_method = "00627a",
  string = "067d17",
  deleted_fg = "6c707e",
  deleted_bg = "f0f0f0",
  folded_fg = "414d41",
  folded_bg = "e9f5e6",
  folded_effect = "add9c7",
  followed_hyperlink = "8552c6",
  identifier_under_caret_bg = "ebd3b4",
  identifier_under_caret_stripe = "d0a1ff",
  info_effect = "818594",
  java_keyword = "0033b3",
  kotlin_annotation = "9e880d",
  kotlin_constructor = "00627a",
  kotlin_dynamic_function_call = "00627a",
  kotlin_dynamic_property_call = "871094",
  kotlin_extension_function_call = "00627a",
  kotlin_instance_property = "871094",
  kotlin_mutable_variable_effect = "000000",
  kotlin_parameter = "080808",
  kotlin_type_parameter = "007e8a",
  kotlin_wrapped_into_ref = "494b57",
  not_used = "a8adbd",
  not_used_effect = "c9ccd6",
  warning_effect = "f2bf57",
  warning_stripe = "855000",
  write_identifier_under_caret_bg = "fce8f4",
  write_identifier_under_caret_stripe = "f0a8d2",
}

style.theme_palette = {}
local function p(name)
  local value = style.theme_palette[name]
  if not value then
    value = c(C[name])
    style.theme_palette[name] = value
  end
  return value
end
for name in pairs(C) do p(name) end

-- Core UI
style.background = p("text_bg")
style.background2 = c("ebdec5")
style.tab_background = style.background
style.titlebar = c("ebdec5")
style.background3 = c("faf2dd")
style.card_selection = c("f0e3dc")
style.text = p("text_fg")
style.caret = c("000000")
style.caret_trail = { common.color "rgba(107, 29, 29, 0.30)" }
style.accent = p("ctrl_clickable")
style.dim = p("ignored")
style.divider = p("tearline")
style.selection = { common.color "rgba(107, 29, 29, 0.18)" }
style.row_selection = { common.color "rgba(107, 29, 29, 0.16)" }
style.row_selection_inactive = { common.color "rgba(107, 29, 29, 0.10)" }
style.row_hover = { 107, 29, 29, 16 }
style.line_number = p("ignored")
style.line_number2 = c("4a4239")
style.line_highlight = p("caret_row")
style.update_wallpaper_line_highlight()
style.scrollbar = p("scrollbar_thumb")
style.scrollbar_hover = p("scrollbar_thumb_hover")
style.scrollbar_active = p("scrollbar_thumb_active")
style.scrollbar_track = p("gutter_bg")
style.card = c("faf2dd")
style.card_text = c("5a5148")
style.dialog_dim = { common.color "rgba(0, 0, 0, 0.20)" }
style.card_border = { 107, 29, 29, 46 }
style.card_shadow = { 70, 40, 10, 52 }
style.card_field = { 107, 29, 29, 14 }
style.button = { 107, 29, 29, 16 }
style.button_hover = { 107, 29, 29, 14 }
style.button_pressed = { 107, 29, 29, 32 }
style.button_primary_text = c("faf2dd")
-- Dialogs and their controls (core.ui). Text has four strengths, from strong to dim.
style.dialog_text = c("2a251f")
style.dialog_text_strong = c("1a1814")
style.dialog_text_muted = c("6b6257")
style.dialog_text_dim = c("8f857a")
style.dialog_placeholder = c("948a7e")
style.dialog_focus_ring = c("9c3b3b")
style.dialog_line = { 107, 29, 29, 30 }
style.dialog_danger = c("c42f3e")
-- The colors of Badges and Status Dots, for each tone other than neutral.
style.dialog_tones = { success = c("2f6b2a"), warning = c("8a5a00"), danger = c("c42f3e"), info = c("3b5ba5") }
-- Avatar colors of agents in Project Chat. Each agent keeps one color.
style.agent_avatar_colors = { c("c2412d"), c("a15c00"), c("5a7f12"), c("1a7f5a"), c("1a6fa0"), c("3d5bd9"), c("8048c8"), c("b8327f") }
-- A surface has a fill and a 1 px rim, each a gradient from `top` to `bottom`, and a text color.
-- `shadow` falls `shadow_y` pixels below the surface and fades over `shadow_blur` pixels, at scale 1.
style.dialog_surfaces = {
  dialog = { fill = c("fbf4e2"), fill_bottom = c("f7efdb"), rim = { 107, 29, 29, 40 }, rim_bottom = { 107, 29, 29, 14 },
    shadow = { 70, 40, 10, 50 }, shadow_y = 16, shadow_blur = 40 },
  group = { fill = c("fdf8ea"), fill_bottom = c("fbf5e5"), rim = { 107, 29, 29, 30 }, rim_bottom = { 107, 29, 29, 30 } },
  raised = { fill = c("fffaf0"), rim = { 70, 40, 10, 54 }, rim_bottom = { 70, 40, 10, 18 }, text = c("2a251f"),
    shadow = { 70, 40, 10, 18 }, shadow_y = 1, shadow_blur = 2 },
  raised_hover = { fill = c("fffdf7"), rim = { 70, 40, 10, 70 }, rim_bottom = { 70, 40, 10, 24 }, text = c("1a1814"),
    shadow = { 70, 40, 10, 22 }, shadow_y = 1, shadow_blur = 3 },
  lit = { fill = c("6b1d1d"), rim = { 255, 220, 200, 70 }, rim_bottom = { 107, 29, 29, 0 }, text = c("faf2dd"),
    shadow = { 70, 40, 10, 34 }, shadow_y = 1, shadow_blur = 2 },
  lit_hover = { fill = c("7a2626"), rim = { 255, 220, 200, 70 }, rim_bottom = { 107, 29, 29, 0 }, text = c("faf2dd"),
    shadow = { 70, 40, 10, 40 }, shadow_y = 1, shadow_blur = 3 },
  danger_hover = { fill = c("fff3ec"), rim = { 196, 47, 62, 90 }, rim_bottom = { 196, 47, 62, 30 }, text = c("c42f3e"),
    shadow = { 70, 40, 10, 22 }, shadow_y = 1, shadow_blur = 3 },
  danger_primary = { fill = c("c42f3e"), rim = c("f5a49b"), rim_bottom = { 196, 47, 62, 0 }, text = c("ffffff"),
    shadow = { 70, 40, 10, 34 }, shadow_y = 1, shadow_blur = 2 },
  danger_primary_hover = { fill = c("d13a49"), rim = c("f5a49b"), rim_bottom = { 196, 47, 62, 0 }, text = c("ffffff"),
    shadow = { 70, 40, 10, 40 }, shadow_y = 1, shadow_blur = 3 },
  ghost_hover = { fill = { 107, 29, 29, 22 }, fill_bottom = { 107, 29, 29, 10 }, text = c("1a1814") },
  selected = { fill = { 107, 29, 29, 20 }, fill_bottom = { 107, 29, 29, 9 }, text = c("1a1814") },
  well = { fill = c("f1e6cf"), fill_bottom = c("f5ecd8"), rim = { 70, 40, 10, 72 }, rim_bottom = { 70, 40, 10, 28 },
    text = c("2a251f"), shadow = { 70, 40, 10, 20 }, shadow_y = 1, shadow_blur = 2 },
  well_hover = { fill = c("f4eada"), fill_bottom = c("f8f0df"), rim = { 70, 40, 10, 100 }, rim_bottom = { 70, 40, 10, 42 },
    text = c("2a251f"), shadow = { 70, 40, 10, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_off = { fill = c("dccfb6"), fill_bottom = c("e7dbc4"), rim = { 70, 40, 10, 72 }, rim_bottom = { 70, 40, 10, 28 },
    shadow = { 70, 40, 10, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_off_hover = { fill = c("d4c6ab"), fill_bottom = c("e0d3ba"), rim = { 70, 40, 10, 100 }, rim_bottom = { 70, 40, 10, 42 },
    shadow = { 70, 40, 10, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_on = { fill = c("6b1d1d"), rim = { 255, 220, 200, 70 }, rim_bottom = { 107, 29, 29, 0 }, text = c("faf2dd"),
    shadow = { 70, 40, 10, 34 }, shadow_y = 1, shadow_blur = 2 },
  switch_on_hover = { fill = c("7a2626"), rim = { 255, 220, 200, 70 }, rim_bottom = { 107, 29, 29, 0 }, text = c("faf2dd"),
    shadow = { 70, 40, 10, 40 }, shadow_y = 1, shadow_blur = 3 },
  thumb_on = { fill = c("faf2dd") },
  thumb_off = { fill = c("fffaf0"), shadow = { 70, 40, 10, 70 }, shadow_y = 1, shadow_blur = 2 },
  -- Menus, such as a Select's list, and tooltips.
  popover = { fill = c("fffaf0"), fill_bottom = c("fdf6e8"), rim = { 107, 29, 29, 36 }, rim_bottom = { 107, 29, 29, 14 },
    shadow = { 70, 40, 10, 40 }, shadow_y = 8, shadow_blur = 24 },
  -- Key caps.
  kbd = { fill = c("f8f0dd"), fill_bottom = c("f0e7d1"), rim = { 70, 40, 10, 40 }, rim_bottom = { 70, 40, 10, 20 },
    shadow = { 70, 40, 10, 20 }, shadow_y = 1 },
}
style.drag_overlay = { common.color "rgba(107, 29, 29, 0.10)" }
style.drag_overlay_tab = style.accent
style.interactive_hover_background = { common.color "rgba(107, 29, 29, 0.12)" }
style.interactive_hover_overlay = { common.color "rgba(107, 29, 29, 0.07)" }
style.interactive_hover_border = p("ctrl_clickable")
style.good = c("067d17")
style.warn = p("warning_stripe")
style.error = c("db3b4b")
style.modified = c("003dd7")

-- Integrated terminal colors for a light terminal surface.
style.terminal_foreground = p("text_fg")
style.terminal_background = p("text_bg")
style.terminal_cursor = c("000000")
style.terminal_palette = {
  c("000000"), c("cd3131"), c("008000"), c("949800"),
  c("547da7"), c("a626a4"), c("007e8a"), c("555555"),
  c("666666"), c("db3b4b"), c("14a614"), c("b5a000"),
  c("3574f0"), c("bc05bc"), c("0598bc"), c("a5a5a5"),
}

-- Diff/search/selection-like colors
style.diff_delete = c("e7c4c5")
style.diff_insert = c("ceddce")
style.diff_modify = c("cbd8e6")
style.diff_delete_background = style.diff_delete
style.diff_insert_background = style.diff_insert
style.diff_modify_background = style.diff_modify
style.diff_delete_inline = { common.color "rgba(215, 143, 150, 0.55)" }
style.diff_insert_inline = { common.color "rgba(150, 192, 154, 0.55)" }
style.diff_modify_inline = { common.color "rgba(142, 175, 214, 0.55)" }
style.diff_inline_marker_insert = { common.color "rgba(150, 192, 154, 0.70)" }
style.diff_marker_delete = { common.color "rgba(182, 79, 92, 0.72)" }
style.diff_marker_insert = { common.color "rgba(63, 124, 80, 0.72)" }
style.diff_marker_modify = { common.color "rgba(66, 107, 154, 0.72)" }
style.diff_header_delete = c("b42335")
style.diff_header_insert = c("23743a")
style.diff_header_modify = c("2a5f9e")
style.diff_overview_delete = { common.color "rgba(182, 79, 92, 0.54)" }
style.diff_overview_insert = { common.color "rgba(63, 124, 80, 0.54)" }
style.diff_overview_modify = { common.color "rgba(66, 107, 154, 0.54)" }
style.search_selection = c("fff0c2")
style.search_selection_text = p("text_fg")
style.search_selection_outline = style.accent
style.search_selection_secondary = c("ecd2ac")
style.search_overview = style.accent
style.search_overview_secondary = p("ignored")
style.fuzzy_searcher_recent_project_icon = c("871094")
style.selectionhighlight = p("identifier_under_caret_bg")
style.copy_feedback = { common.color "rgba(255, 255, 255, 0.45)" }
style.fuzzy_searcher_copy_feedback = { common.color "rgba(107, 29, 29, 0.18)" }
style.reload_diff_flash_line = { common.color "rgba(194, 128, 0, 0.20)" }
style.reload_diff_flash_inline = { common.color "rgba(194, 128, 0, 0.42)" }
style.reload_diff_flash_insert_inline = { common.color "rgba(45, 145, 70, 0.38)" }
style.reload_diff_flash_delete_anchor = { common.color "rgba(210, 55, 70, 0.24)" }
style.indent_guide = c("ebecf0")
style.indent_guide_active = c("aeb3c2")
style.whitespace = { common.color "rgba(0, 0, 0, 0.18)" }
style.whitespace_trailing = { common.color "rgba(219, 59, 75, 0.55)" }
style.soft_wrap_indicator = style.whitespace
style.transparent = { common.color "#00000000" }

-- First-party plugin colors
style.bracketmatch_color = c("93d9d9")
style.bracketmatch_char_color = p("java_keyword")
style.bracketmatch_block_char_color = style.background
style.bracketmatch_block_color = c("6c707e")
style.bracketmatch_frame_color = c("7d8291")
style.line_wrapping_guide = { common.color "rgba(0, 0, 0, 0.15)" }
style.guide = style.line_wrapping_guide
style.performance_hud_background = { common.color "rgba(255, 255, 255, 0.92)" }
style.performance_hud_recording_background = { common.color "rgba(255, 235, 236, 0.95)" }
style.performance_hud_text = c("000000")
style.performance_hud_dim = c("5a5d6b")
style.textview_content_left_edge = style.line_wrapping_guide
style.line_hint = style.dim
style.fold_widget_background = c("f4f4f5")
style.fold_widget_text = p("folded_fg")
style.fold_widget_effect = p("folded_effect")
style.fold_widget_border = c("8ab4f8")
style.diagnostic_error_underline = { common.color "rgba(255, 0, 0, 0.75)" }
style.diagnostic_warning_underline = style.warn
style.titlebar_close_hover = { 196, 43, 28, 255 }
style.titlebar_close_pressed = { 196, 43, 28, 230 }
style.titlebar_control_hover = { 0, 0, 0, 13 }
style.titlebar_control_pressed = { 0, 0, 0, 29 }
style.titlebar_close_text = { 255, 255, 255, 255 }
style.titlebar_tab_active = style.background
style.titlebar_tab_hover = { 0, 0, 0, 12 }
style.titlebar_pane_number = style.dim
style.titlebar_group_indicator = { common.color "rgba(107, 29, 29, 0.60)" }
style.sidebar_hover = { 107, 29, 29, 16 }
style.sidebar_selection = { 26, 24, 20, 26 }
style.sidebar_selection_behind = { 26, 24, 20, 13 }
style.sidebar_cursor = { 107, 29, 29, 46 }
-- The colors of Tab Groups. A group without a color takes the dim text color.
style.tab_group_colors = { blue = c("2f6fd6"), green = c("2e7d3a"), yellow = c("8a6a00"), orange = c("b3560f"),
  red = c("c23b3b"), pink = c("b03a80"), purple = c("7443c9"), cyan = c("11757c") }
-- The lines from a Project's main branch to its other branches. Opaque, because they overlap.
style.sidebar_branch_line = c("c3b393")
style.sidebar_card = c("faf2dd")
style.sidebar_shadow = { 70, 40, 10, 44 }
style.image_grid_bright = style.background3
style.image_grid_dark = p("tearline")
style.fuzzy_searcher_preview_background = { 255, 255, 255, 235 }
style.fuzzy_searcher_overlay_background = { 0, 0, 0, 56 }
style.fuzzy_searcher_result_mark_background = { common.color "rgba(107, 29, 29, 0.13)" }
style.fuzzy_searcher_result_hover_background = { common.color "rgba(107, 29, 29, 0.07)" }
style.global_prompt_bar_overlay_background = { 0, 0, 0, 48 }
style.filetree_operation_create = { 32, 138, 60, 255 }
style.filetree_operation_copy = { 3, 155, 161, 255 }
style.filetree_operation_move = { 53, 116, 240, 255 }
style.filetree_operation_rename = { 131, 77, 240, 255 }
style.filetree_operation_delete = { 219, 59, 75, 255 }
style.filetree_folder_row_background = { common.color "rgba(0, 0, 0, 0.035)" }
style.diffview_plain_text = c("080808")

-- Git changed-line colors
style.git_change_addition = c("3f7c50")
style.git_change_modification = c("426b9a")
style.git_change_deletion = c("b64f5c")
style.diff_inline_marker_delete = { common.color "rgba(182, 79, 92, 0.70)" }
style.gitdiff_width = common.round(2 * SCALE)
style.git_graph_colors = {
  c("426b9a"), c("3f7c50"), c("795b9b"), c("926f35"), c("b64f5c"), c("397e7c"),
}
style.git_ref_head = style.git_change_addition
style.git_ref_branch = style.git_change_modification
style.git_ref_remote = c("795b9b")
style.git_ref_tag = c("926f35")

-- File tree Git status and line-count colors
style.filetree_git_status_ignored = c("8b8377")
style.filetree_git_status_untracked = c("655f58")
style.filetree_git_status_added = style.git_change_addition
style.filetree_git_status_modified = style.git_change_modification
style.filetree_git_status_deleted = style.git_change_deletion
style.filetree_git_status_unmerged = style.git_change_deletion
style.filetree_git_line_additions = style.git_change_addition
style.filetree_git_line_deletions = style.git_change_deletion
style.filetree_folder = p("ignored")

-- Anvil's common syntax slots.
style.syntax["normal"] = p("text_fg")
style.syntax["symbol"] = p("identifier")
style.syntax["comment"] = p("block_comment")
style.syntax["keyword"] = p("java_keyword")
style.syntax["keyword2"] = p("java_keyword")
style.syntax["number"] = p("number")
style.syntax["literal"] = p("java_keyword")
style.syntax["string"] = p("string")
style.syntax["operator"] = p("semicolon")
style.syntax["function"] = p("function_declaration")

-- Broad semantic roots. Detailed Tree-sitter/LSP child keys (for example
-- `type.class`, `variable.property.readonly`, or `function.method`) are resolved
-- through the syntax hierarchy unless a theme overrides them.
style.syntax["type"] = p("class_name")
style.syntax["variable"] = p("identifier")
style.syntax["constant"] = p("constant")
style.syntax["annotation"] = p("kotlin_annotation")
style.syntax["markup"] = p("doc_markup")
style.syntax["punctuation"] = p("semicolon")
style.syntax["error"] = p("invalid_string_escape_effect")
style.syntax["warning"] = p("warning_stripe")
style.syntax["todo"] = c("0065b8")

-- IntelliJ Light semantic refinements.
style.syntax["keyword.return"] = p("java_keyword")
style.syntax["keyword.function"] = p("java_keyword")
style.syntax["keyword.operator"] = p("java_keyword")
style.syntax["keyword.modifier"] = p("java_keyword")
style.syntax["function.declaration"] = p("function_declaration")
style.syntax["function.definition"] = p("function_declaration")
style.syntax["function.call"] = p("function_call")
style.syntax["function.method"] = p("function_declaration")
style.syntax["function.method.declaration"] = p("function_declaration")
style.syntax["function.method.definition"] = p("function_declaration")
style.syntax["function.method.call"] = p("function_call")
style.syntax["function.constructor"] = p("kotlin_constructor")
style.syntax["function.method.static"] = p("static_method")
style.syntax["function.macro"] = p("static_method")
style.syntax["type.class"] = p("class_name")
style.syntax["type.struct"] = p("class_name")
style.syntax["type.enum"] = p("class_name")
style.syntax["type.interface"] = p("interface_name")
style.syntax["type.parameter"] = p("kotlin_type_parameter")
style.syntax["type.builtin"] = p("java_keyword")
style.syntax["type.namespace"] = p("identifier")
style.syntax["variable.property"] = p("kotlin_instance_property")
style.syntax["variable.field"] = p("kotlin_instance_property")
style.syntax["variable.property.static"] = p("static_field")
style.syntax["variable.parameter"] = p("kotlin_parameter")
style.syntax["variable.readonly"] = p("constant")
style.syntax["constant.builtin"] = p("constant")
style.syntax["constant.enum_member"] = p("constant")
style.syntax["annotation.decorator"] = p("kotlin_annotation")
style.syntax["metadata"] = p("metadata")
style.syntax["doc_comment"] = p("doc_comment")
style.syntax["doccomment"] = p("doc_comment")
style.syntax["tag"] = p("doc_comment_tag")
style.syntax["string.escape"] = p("invalid_string_escape")
style.syntax["punctuation.delimiter"] = p("semicolon")
style.syntax["punctuation.bracket"] = p("semicolon")
style.syntax["diff.insert"] = style.diff_header_insert
style.syntax["diff.delete"] = style.diff_header_delete

-- Project path roles. These are assigned after the light semantic palette so
-- aliases do not retain the dark theme's color tables during theme changes.
style.project_path_external = style.accent
style.project_path_external_dim = style.dim
style.project_path_vendored = style.syntax.metadata
style.project_path_vendored_dim = style.dim
style.project_path_missing = style.warn
style.project_path_separator = style.dim

-- Markdown Live Preview. These must be rebound after the light palette and
-- syntax slots are installed; otherwise aliases inherited from colors.default
-- keep their dark-theme color tables when the theme changes at runtime.
style.markdown_live_heading_marker = style.dim
style.markdown_live_link = p("ctrl_clickable")
style.markdown_live_link_error = style.error
style.markdown_live_inline_code_bg = { common.color "rgba(0, 0, 0, 0.10)" }
style.markdown_live_code_background = style.background2
style.markdown_live_code_header = style.dim
style.markdown_live_highlight_bg = c("fff1b8")
style.markdown_live_quote_bar = style.accent
style.markdown_live_quote_background = { 0, 0, 0, 13 }
style.markdown_live_callout_palette = {
  note     = { accent = c("2878c8"), background = c("eaf3fc") },
  abstract = { accent = c("16869a"), background = c("e7f6f8") },
  info     = { accent = c("1f76b8"), background = c("e9f3fb") },
  todo     = { accent = c("1f76b8"), background = c("e9f3fb") },
  tip      = { accent = c("168878"), background = c("e7f6f2") },
  success  = { accent = c("39884a"), background = c("eaf6ec") },
  question = { accent = c("a77a13"), background = c("fbf5df") },
  warning  = { accent = c("b56516"), background = c("fff0df") },
  failure  = { accent = c("b64250"), background = c("fbeaec") },
  danger   = { accent = c("c52f3f"), background = c("fce7ea") },
  bug      = { accent = c("b63870"), background = c("f8e8ef") },
  example  = { accent = c("7650b5"), background = c("f1ebfa") },
  quote    = { accent = c("626872"), background = c("f0f1f3") },
}
style.markdown_live_list_marker = style.dim
style.markdown_live_task_checked = style.accent
style.markdown_live_task_unchecked = style.dim
style.markdown_live_task_background = style.background
style.markdown_live_task_checkmark = style.background
style.markdown_live_rule = style.dim
style.markdown_live_tag = style.accent
style.markdown_live_reference_definition = style.dim
style.markdown_live_math_background = style.background2
style.markdown_live_math = style.syntax.literal
style.markdown_live_footnote = style.accent
style.markdown_footnote_anchor_bg = { common.color "rgba(46, 140, 125, 0.16)" }
style.markdown_live_image_background = style.background2
style.markdown_live_image_loading = style.dim
style.markdown_live_image_blocked = c("9a6700")
style.markdown_live_image_error = style.error
style.markdown_live_attachment_bg = style.background2
style.markdown_live_table_background = style.background
style.markdown_live_table_header = style.text
style.markdown_live_table_cell = style.text
style.markdown_live_table_separator = style.divider
style.markdown_live_table_header_background = { common.color "rgba(0, 0, 0, 0.04)" }
style.markdown_live_table_active_cell = { common.color "rgba(9, 105, 218, 0.07)" }
style.markdown_live_table_cell_selection = { common.color "rgba(107, 29, 29, 0.09)" }
style.markdown_live_table_cell_selection_outline = style.accent
style.markdown_live_hidden_syntax = style.dim
style.markdown_footnote_card_bg = c("e2f2ee")
style.markdown_footnote_card_active_bg = c("d0e9e2")

style.log["INFO"] = { icon = "i", color = style.text }
style.log["WARN"] = { icon = "!", color = style.warn }
style.log["ERROR"] = { icon = "!", color = style.error }

return style
