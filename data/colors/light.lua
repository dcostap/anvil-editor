local style = require "core.style"
local common = require "core.common"

-- Anvil Light theme.
-- Based on JetBrains' bundled Experimental UI "Light" editor scheme
-- (`expUI_lightScheme.xml`) layered over the default IntelliJ light scheme and
-- paired with the first-party Anvil style schema from colors.default.

local function c(hex)
  return { common.color("#" .. hex) }
end

local C = {
  -- editor/UI colors from IntelliJ Light / ExpUI Light
  text_fg = "080808",
  text_bg = "ffffff",
  caret_row = "f0f5fd",
  gutter_bg = "ffffff",
  ignored = "5a5d6b",
  scrollbar_thumb = "c9ccd6",
  scrollbar_thumb_hover = "aeb3c2",
  scrollbar_thumb_active = "8f96a8",
  tearline = "dfdfdf",
  whitespace = "adadad",

  -- attributes from IntelliJ Light / ExpUI Light
  ctrl_clickable = "006dcc",
  ctrl_clickable_effect = "006dcc",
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
  identifier_under_caret_bg = "edebfc",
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
  warning_stripe = "925a00",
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
style.background2 = c("f7f8fa")
style.tab_background = style.background
style.titlebar = c("e8ebf0")
style.background3 = c("ffffff")
style.card_selection = c("e8f1ff")
style.text = p("text_fg")
style.caret = c("000000")
style.caret_trail = { common.color "rgba(53, 116, 240, 0.35)" }
style.accent = c("3574f0")
style.dim = p("ignored")
style.divider = p("tearline")
style.selection = c("a6d2ff")
style.row_selection = { common.color "rgba(55, 112, 185, 0.18)" }
style.row_selection_inactive = { common.color "rgba(55, 112, 185, 0.12)" }
style.row_hover = { 0, 0, 0, 12 }
style.line_number = c("aeb3c2")
style.line_number2 = c("767a8a")
style.line_highlight = p("caret_row")
style.update_wallpaper_line_highlight()
style.scrollbar = p("scrollbar_thumb")
style.scrollbar_hover = p("scrollbar_thumb_hover")
style.scrollbar_active = p("scrollbar_thumb_active")
style.scrollbar_track = p("gutter_bg")
style.card = c("ffffff")
style.card_text = c("4b4f5c")
style.dialog_dim = { common.color "rgba(0, 0, 0, 0.20)" }
style.card_border = { 0, 0, 0, 30 }
style.card_shadow = { 0, 0, 0, 40 }
style.card_field = { 0, 0, 0, 10 }
style.button = { 0, 0, 0, 10 }
style.button_hover = { 0, 0, 0, 10 }
style.button_pressed = { 0, 0, 0, 26 }
style.button_primary_text = c("ffffff")
-- Dialogs and their controls (core.ui). Text has four strengths, from strong to dim.
style.dialog_text = c("252525")
style.dialog_text_strong = c("111111")
style.dialog_text_muted = c("636363")
style.dialog_text_dim = c("8a8a8a")
style.dialog_placeholder = c("8f8f8f")
style.dialog_focus_ring = c("6f8cf5")
style.dialog_line = { 0, 0, 0, 20 }
style.dialog_danger = c("db3b4b")
-- The colors of Badges and Status Dots, for each tone other than neutral.
style.dialog_tones = { success = c("1a7f37"), warning = c("9a6700"), danger = c("db3b4b"), info = c("3d63dd") }
-- Avatar colors of agents in Project Chat. Each agent keeps one color.
style.agent_avatar_colors = { c("c2412d"), c("a15c00"), c("5a7f12"), c("1a7f5a"), c("1a6fa0"), c("3d5bd9"), c("8048c8"), c("b8327f") }
-- A surface has a fill and a 1 px rim, each a gradient from `top` to `bottom`, and a text color.
-- `shadow` falls `shadow_y` pixels below the surface and fades over `shadow_blur` pixels, at scale 1.
style.dialog_surfaces = {
  dialog = { fill = c("fafafa"), fill_bottom = c("f6f6f6"), rim = { 0, 0, 0, 24 }, rim_bottom = { 0, 0, 0, 8 },
    shadow = { 0, 0, 0, 40 }, shadow_y = 16, shadow_blur = 40 },
  group = { fill = c("ffffff"), fill_bottom = c("fdfdfd"), rim = { 0, 0, 0, 22 }, rim_bottom = { 0, 0, 0, 22 } },
  raised = { fill = c("ffffff"), rim = { 0, 0, 0, 40 }, rim_bottom = { 0, 0, 0, 14 }, text = c("252525"),
    shadow = { 0, 0, 0, 14 }, shadow_y = 1, shadow_blur = 2 },
  raised_hover = { fill = c("f7f7f7"), rim = { 0, 0, 0, 52 }, rim_bottom = { 0, 0, 0, 18 }, text = c("111111"),
    shadow = { 0, 0, 0, 16 }, shadow_y = 1, shadow_blur = 3 },
  lit = { fill = c("1b1b1b"), rim = { 255, 255, 255, 70 }, rim_bottom = { 0, 0, 0, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 28 }, shadow_y = 1, shadow_blur = 2 },
  lit_hover = { fill = c("090909"), rim = { 255, 255, 255, 70 }, rim_bottom = { 0, 0, 0, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 32 }, shadow_y = 1, shadow_blur = 3 },
  danger_hover = { fill = c("fff6f6"), rim = { 219, 59, 75, 90 }, rim_bottom = { 219, 59, 75, 30 }, text = c("db3b4b"),
    shadow = { 0, 0, 0, 16 }, shadow_y = 1, shadow_blur = 3 },
  danger_primary = { fill = c("e5484d"), rim = c("ffb3ae"), rim_bottom = { 229, 72, 77, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 28 }, shadow_y = 1, shadow_blur = 2 },
  danger_primary_hover = { fill = c("ec5a5e"), rim = c("ffb3ae"), rim_bottom = { 229, 72, 77, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 32 }, shadow_y = 1, shadow_blur = 3 },
  ghost_hover = { fill = { 0, 0, 0, 20 }, fill_bottom = { 0, 0, 0, 8 }, text = c("111111") },
  selected = { fill = { 0, 0, 0, 18 }, fill_bottom = { 0, 0, 0, 8 }, text = c("111111") },
  well = { fill = c("f2f2f2"), fill_bottom = c("f6f6f6"), rim = { 0, 0, 0, 69 }, rim_bottom = { 0, 0, 0, 25 },
    text = c("252525"), shadow = { 0, 0, 0, 20 }, shadow_y = 1, shadow_blur = 2 },
  well_hover = { fill = c("f5f5f5"), fill_bottom = c("f8f8f8"), rim = { 0, 0, 0, 96 }, rim_bottom = { 0, 0, 0, 38 },
    text = c("252525"), shadow = { 0, 0, 0, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_off = { fill = c("d4d4d4"), fill_bottom = c("e0e0e0"), rim = { 0, 0, 0, 69 }, rim_bottom = { 0, 0, 0, 25 },
    shadow = { 0, 0, 0, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_off_hover = { fill = c("cbcbcb"), fill_bottom = c("d8d8d8"), rim = { 0, 0, 0, 96 }, rim_bottom = { 0, 0, 0, 38 },
    shadow = { 0, 0, 0, 20 }, shadow_y = 1, shadow_blur = 2 },
  switch_on = { fill = c("1b1b1b"), rim = { 255, 255, 255, 70 }, rim_bottom = { 0, 0, 0, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 28 }, shadow_y = 1, shadow_blur = 2 },
  switch_on_hover = { fill = c("090909"), rim = { 255, 255, 255, 70 }, rim_bottom = { 0, 0, 0, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 32 }, shadow_y = 1, shadow_blur = 3 },
  thumb_on = { fill = c("ffffff") },
  thumb_off = { fill = c("ffffff"), shadow = { 0, 0, 0, 60 }, shadow_y = 1, shadow_blur = 2 },
  -- Menus, such as a Select's list, and tooltips.
  popover = { fill = c("ffffff"), fill_bottom = c("fcfcfc"), rim = { 0, 0, 0, 26 }, rim_bottom = { 0, 0, 0, 14 },
    shadow = { 0, 0, 0, 36 }, shadow_y = 8, shadow_blur = 24 },
  -- Key caps.
  kbd = { fill = c("f6f6f6"), fill_bottom = c("eeeeee"), rim = { 0, 0, 0, 30 }, rim_bottom = { 0, 0, 0, 18 },
    shadow = { 0, 0, 0, 18 }, shadow_y = 1 },
}
style.drag_overlay = { common.color "rgba(53, 116, 240, 0.12)" }
style.drag_overlay_tab = c("3574f0")
style.interactive_hover_background = { common.color "rgba(36, 112, 220, 0.14)" }
style.interactive_hover_overlay = { common.color "rgba(36, 112, 220, 0.09)" }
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
style.diff_delete = c("ffd9d9")
style.diff_insert = c("d3eed9")
style.diff_modify = c("dbe7fb")
style.diff_delete_background = { common.color "rgba(255, 217, 217, 0.6375)" }
style.diff_insert_background = { common.color "rgba(211, 238, 217, 0.6375)" }
style.diff_modify_background = { common.color "rgba(219, 231, 251, 0.6375)" }
style.diff_delete_inline = { common.color "rgba(255, 193, 193, 0.65)" }
style.diff_insert_inline = { common.color "rgba(184, 231, 194, 0.65)" }
style.diff_modify_inline = { common.color "rgba(191, 216, 248, 0.82225)" }
style.diff_inline_marker_insert = { common.color "rgba(184, 231, 194, 0.70)" }
style.diff_marker_delete = { common.color "rgba(207, 117, 125, 0.58)" }
style.diff_marker_insert = { common.color "rgba(98, 157, 112, 0.52)" }
style.diff_marker_modify = { common.color "rgba(106, 140, 181, 0.50)" }
style.diff_header_delete = c("d1242f")
style.diff_header_insert = c("1a7f37")
style.diff_header_modify = c("0969da")
style.diff_overview_delete = { common.color "rgba(196, 88, 99, 0.38)" }
style.diff_overview_insert = { common.color "rgba(65, 137, 82, 0.34)" }
style.diff_overview_modify = { common.color "rgba(76, 116, 164, 0.30)" }
style.search_selection = c("fcd47e")
style.search_selection_text = c("000000")
style.search_selection_outline = c("c47233")
style.search_selection_secondary = c("d9e8dc")
style.fuzzy_searcher_recent_project_icon = c("871094")
style.selectionhighlight = p("identifier_under_caret_bg")
style.copy_feedback = { common.color "rgba(255, 255, 255, 0.45)" }
style.fuzzy_searcher_copy_feedback = { common.color "rgba(166, 210, 255, 0.60)" }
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
style.titlebar_group_indicator = { common.color "rgba(53, 116, 240, 0.60)" }
style.sidebar_hover = { 0, 0, 0, 12 }
style.sidebar_selection = { 8, 8, 8, 26 }
style.sidebar_selection_behind = { 8, 8, 8, 13 }
style.sidebar_cursor = { 53, 116, 240, 46 }
-- The colors of Tab Groups. A group without a color takes the dim text color.
style.tab_group_colors = { blue = c("2f6fd6"), green = c("2e7d3a"), yellow = c("8a6a00"), orange = c("b3560f"),
  red = c("c23b3b"), pink = c("b03a80"), purple = c("7443c9"), cyan = c("11757c") }
-- The lines from a Project's main branch to its other branches. Opaque, because they overlap.
style.sidebar_branch_line = c("c1c5cc")
style.sidebar_card = c("ffffff")
style.sidebar_shadow = { 0, 0, 0, 36 }
style.image_grid_bright = c("ffffff")
style.image_grid_dark = c("dfe1e5")
style.fuzzy_searcher_preview_background = { 255, 255, 255, 235 }
style.fuzzy_searcher_overlay_background = { 0, 0, 0, 56 }
style.fuzzy_searcher_result_mark_background = { common.color "rgba(36, 112, 220, 0.13)" }
style.fuzzy_searcher_result_hover_background = { common.color "rgba(36, 112, 220, 0.07)" }
style.global_prompt_bar_overlay_background = { 0, 0, 0, 48 }
style.filetree_operation_create = { 32, 138, 60, 255 }
style.filetree_operation_copy = { 3, 155, 161, 255 }
style.filetree_operation_move = { 53, 116, 240, 255 }
style.filetree_operation_rename = { 131, 77, 240, 255 }
style.filetree_operation_delete = { 219, 59, 75, 255 }
style.filetree_folder_row_background = { common.color "rgba(0, 0, 0, 0.035)" }
style.diffview_plain_text = c("080808")

-- Git changed-line colors
style.git_change_addition = c("08a91f")
style.git_change_modification = {47, 169, 255, 255}
style.git_change_deletion = c("ff5065")
style.diff_inline_marker_delete = { common.color "rgba(255, 80, 101, 0.70)" }
style.gitdiff_width = common.round(2 * SCALE)
style.git_graph_colors = {
  c("0053ff"), c("08a91f"), c("7c3aed"), c("b66a00"), c("d82f55"), c("008c86"),
}
style.git_ref_head = c("087b19")
style.git_ref_branch = c("0053ff")
style.git_ref_remote = c("7c3aed")
style.git_ref_tag = c("9a5700")

-- File tree Git status and line-count colors
style.filetree_git_status_ignored = c("bd6b00")
style.filetree_git_status_untracked = c("db3b4b")
style.filetree_git_status_added = c("08a91f")
style.filetree_git_status_modified = c("2f6fbd")
style.filetree_git_status_deleted = c("db3b4b")
style.filetree_git_status_unmerged = style.error
style.filetree_git_line_additions = style.git_change_addition
style.filetree_git_line_deletions = style.git_change_deletion
style.filetree_folder = c("5c5f6b")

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
style.syntax["todo"] = c("006dcc")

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
style.markdown_live_table_cell_selection = { common.color "rgba(53, 116, 240, 0.09)" }
style.markdown_live_table_cell_selection_outline = style.accent
style.markdown_live_hidden_syntax = style.dim
style.markdown_footnote_card_bg = c("e2f2ee")
style.markdown_footnote_card_active_bg = c("d0e9e2")

style.log["INFO"] = { icon = "i", color = style.text }
style.log["WARN"] = { icon = "!", color = style.warn }
style.log["ERROR"] = { icon = "!", color = style.error }

return style
