local style = require "core.style"
local common = require "core.common"

-- Anvil Dark theme.
-- Exposed to users as "dark" while remaining the internal default style schema.
-- Promoted from the personal OneDark defaults; this file is the complete
-- first-party style schema. Other themes may override any of these keys, but
-- first-party plugins should be able to rely on these values existing.

local function c(hex)
  return { common.color("#" .. hex) }
end

local C = {
  -- editor/UI colors
  text_fg = "bcc9d9",
  text_bg = "1c1e26",
  caret_row = "2D2D33",
  gutter_bg = "313338",
  ignored = "938B8C",
  scrollbar_thumb = "3C3F41",
  scrollbar_thumb_hover = "5a5f63",
  scrollbar_thumb_active = "74797d",
  tearline = "3e4045",
  whitespace = "46494B",

  -- attributes
  ctrl_clickable = "59a0fa",
  ctrl_clickable_effect = "589df6",
  block_comment = "858585",
  class_name = "7dba83",
  constant = "ac88bf",
  doc_comment = "339c9c",
  doc_comment_tag = "218dcb",
  doc_comment_tag_effect = "3b8bb4",
  doc_comment_tag_value = "8a9fa8",
  doc_markup = "52c77e",
  function_call = "e7d0c3",
  function_declaration = "e9b379",
  identifier = "bccbd9",
  instance_field = "d7a7f1",
  interface_name = "75c37b",
  interface_effect = "47755e",
  invalid_string_escape = "769765",
  invalid_string_escape_effect = "ff0000",
  keyword = "e0905c",
  metadata = "bbb529",
  number = "e7a270",
  semicolon = "5697d9",
  static_field = "d3a5ec",
  static_method = "ffcd8a",
  string = "59a577",
  deleted_fg = "c0c0c0",
  deleted_bg = "450505",
  folded_fg = "9a9a9c",
  folded_bg = "2c3539",
  folded_effect = "416383",
  followed_hyperlink = "297de2",
  identifier_under_caret_bg = "274324",
  identifier_under_caret_stripe = "036b13",
  info_effect = "72775f",
  java_keyword = "68b0e6",
  kotlin_annotation = "c08c8f",
  kotlin_constructor = "aae381",
  kotlin_dynamic_function_call = "ead6b3",
  kotlin_dynamic_property_call = "decaaa",
  kotlin_extension_function_call = "e9d5bd",
  kotlin_instance_property = "d29ed2",
  kotlin_mutable_variable_effect = "626669",
  kotlin_parameter = "a9b7c6",
  kotlin_type_parameter = "4fa799",
  kotlin_wrapped_into_ref = "b0c0cf",
  not_used = "94959c",
  not_used_effect = "56595c",
  warning_effect = "717b7b",
  warning_stripe = "eeb217",
  write_identifier_under_caret_bg = "503653",
  write_identifier_under_caret_stripe = "b56277",
}

-- Keep named colors as shared values. A rule can refer to one without
-- changing another rule that happens to have the same RGB value.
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
-- Other themes match the image detail visible on this dark theme.
style.wallpaper_reference_visibility = 0.04
style.wallpaper_surface_opacity = 0.50
style.background = p("text_bg")
style.wallpaper_reference_background = style.background
style.background2 = c("26282b")
style.tab_background = style.background
style.titlebar = c("30343a")
style.background3 = p("text_bg")
style.card_selection = { common.color "rgba(126, 174, 235, 0.20)" }
style.text = p("text_fg")
style.caret = c("ffffff")
style.caret_trail = { common.color "rgba(143, 199, 255, 0.35)" }
style.navigation_history_feedback = { common.color "rgba(87, 196, 127, 0.10)" }
style.bookmark = p("ctrl_clickable")
style.accent = p("ctrl_clickable")
style.focus_feedback = {style.accent[1], style.accent[2], style.accent[3], 120}
style.dim = p("ignored")
style.divider = p("tearline")
style.selection = c("214283")
style.row_selection = { common.color "rgba(126, 174, 235, 0.20)" }
style.row_selection_inactive = { common.color "rgba(126, 174, 235, 0.13)" }
style.row_hover = { 255, 255, 255, 14 }
style.line_number = c("606366")
style.line_number2 = c("b2b6bc")
style.line_highlight = p("caret_row")
style.update_wallpaper_line_highlight()
style.scrollbar = p("scrollbar_thumb")
style.scrollbar_hover = p("scrollbar_thumb_hover")
style.scrollbar_active = p("scrollbar_thumb_active")
style.scrollbar_track = p("gutter_bg")
-- Floating cards: dialogs, prompts and popups. card_text is their secondary text,
-- and card_field fills their input fields.
style.card = c("2f3237")
style.card_text = c("a3aebb")
style.dialog_dim = { common.color "rgba(0, 0, 0, 0.45)" }
style.card_border = { 255, 255, 255, 20 }
style.card_shadow = { 0, 0, 0, 120 }
style.card_field = { 0, 0, 0, 50 }
style.button = { 255, 255, 255, 16 }
style.button_hover = { 255, 255, 255, 14 }
style.button_pressed = { 0, 0, 0, 50 }
style.button_primary_text = c("ffffff")
-- Dialogs and their controls (core.ui). Text has four strengths, from strong to dim.
style.dialog_text = c("c9d1dc")
style.dialog_text_strong = c("eef2f7")
style.dialog_text_muted = c("8d95a3")
style.dialog_text_dim = c("666d7a")
style.dialog_placeholder = c("737b89")
style.dialog_focus_ring = c("8aa4ff")
style.dialog_line = { 255, 255, 255, 20 }
style.dialog_danger = c("f2625b")
-- The colors of Badges and Status Dots, for each tone other than neutral.
style.dialog_tones = { success = c("3fb950"), warning = c("d29922"), danger = c("f2625b"), info = c("8aa4ff") }
-- Avatar colors of agents in Project Chat. Each agent keeps one color.
style.agent_avatar_colors = { c("e5735f"), c("e0a347"), c("a3c35a"), c("4fbf8f"), c("4fb3d9"), c("7f9cf5"), c("b385f0"), c("e070b0") }
-- A surface has a fill and a 1 px rim, each a gradient from `top` to `bottom`, and a text color.
-- `shadow` falls `shadow_y` pixels below the surface and fades over `shadow_blur` pixels, at scale 1.
style.dialog_surfaces = {
  dialog = { fill = c("21232a"), fill_bottom = c("1d1f25"), rim = { 255, 255, 255, 20 }, rim_bottom = { 255, 255, 255, 3 },
    shadow = { 0, 0, 0, 160 }, shadow_y = 16, shadow_blur = 40 },
  group = { fill = c("25272f"), fill_bottom = c("23252c"), rim = { 255, 255, 255, 20 }, rim_bottom = { 255, 255, 255, 20 } },
  raised = { fill = c("2b2d35"), rim = { 255, 255, 255, 56 }, rim_bottom = { 255, 255, 255, 5 }, text = c("c9d1dc"),
    shadow = { 0, 0, 0, 70 }, shadow_y = 1, shadow_blur = 2 },
  raised_hover = { fill = c("31333c"), rim = { 255, 255, 255, 77 }, rim_bottom = { 255, 255, 255, 10 }, text = c("eef2f7"),
    shadow = { 0, 0, 0, 70 }, shadow_y = 1, shadow_blur = 3 },
  lit = { fill = c("e8ecf2"), rim = { 255, 255, 255, 255 }, rim_bottom = { 255, 255, 255, 0 }, text = c("15171c"),
    shadow = { 0, 0, 0, 56 }, shadow_y = 1, shadow_blur = 2 },
  lit_hover = { fill = c("f4f6f9"), rim = { 255, 255, 255, 255 }, rim_bottom = { 255, 255, 255, 0 }, text = c("15171c"),
    shadow = { 0, 0, 0, 63 }, shadow_y = 1, shadow_blur = 3 },
  danger_hover = { fill = c("352529"), rim = { 242, 98, 91, 110 }, rim_bottom = { 242, 98, 91, 20 }, text = c("f2625b"),
    shadow = { 0, 0, 0, 70 }, shadow_y = 1, shadow_blur = 3 },
  danger_primary = { fill = c("e5484d"), rim = c("ffb3ae"), rim_bottom = { 229, 72, 77, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 56 }, shadow_y = 1, shadow_blur = 2 },
  danger_primary_hover = { fill = c("ec5a5e"), rim = c("ffb3ae"), rim_bottom = { 229, 72, 77, 0 }, text = c("ffffff"),
    shadow = { 0, 0, 0, 63 }, shadow_y = 1, shadow_blur = 3 },
  ghost_hover = { fill = { 255, 255, 255, 20 }, fill_bottom = { 255, 255, 255, 8 }, text = c("eef2f7") },
  selected = { fill = { 255, 255, 255, 18 }, fill_bottom = { 255, 255, 255, 8 }, text = c("eef2f7") },
  well = { fill = c("17191e"), fill_bottom = c("1a1c21"), rim = { 255, 255, 255, 30 }, rim_bottom = { 255, 255, 255, 52 },
    text = c("c9d1dc"), shadow = { 0, 0, 0, 98 }, shadow_y = 1, shadow_blur = 2 },
  well_hover = { fill = c("1a1c22"), fill_bottom = c("1d1f25"), rim = { 255, 255, 255, 46 }, rim_bottom = { 255, 255, 255, 74 },
    text = c("c9d1dc"), shadow = { 0, 0, 0, 98 }, shadow_y = 1, shadow_blur = 2 },
  switch_off = { fill = c("121419"), fill_bottom = c("1d1f25"), rim = { 255, 255, 255, 30 }, rim_bottom = { 255, 255, 255, 52 },
    shadow = { 0, 0, 0, 98 }, shadow_y = 1, shadow_blur = 2 },
  switch_off_hover = { fill = c("16181d"), fill_bottom = c("21232a"), rim = { 255, 255, 255, 46 }, rim_bottom = { 255, 255, 255, 74 },
    shadow = { 0, 0, 0, 98 }, shadow_y = 1, shadow_blur = 2 },
  switch_on = { fill = c("e8ecf2"), rim = { 255, 255, 255, 255 }, rim_bottom = { 255, 255, 255, 0 }, text = c("15171c"),
    shadow = { 0, 0, 0, 56 }, shadow_y = 1, shadow_blur = 2 },
  switch_on_hover = { fill = c("f4f6f9"), rim = { 255, 255, 255, 255 }, rim_bottom = { 255, 255, 255, 0 }, text = c("15171c"),
    shadow = { 0, 0, 0, 63 }, shadow_y = 1, shadow_blur = 3 },
  thumb_on = { fill = c("1a1c21") },
  thumb_off = { fill = c("e8ecf2"), shadow = { 0, 0, 0, 90 }, shadow_y = 1, shadow_blur = 2 },
  -- Menus, such as a Select's list, and tooltips.
  popover = { fill = c("272930"), fill_bottom = c("23252b"), rim = { 255, 255, 255, 26 }, rim_bottom = { 255, 255, 255, 6 },
    shadow = { 0, 0, 0, 120 }, shadow_y = 8, shadow_blur = 24 },
  -- Key caps.
  kbd = { fill = c("34363e"), fill_bottom = c("2c2e35"), rim = { 255, 255, 255, 20 }, rim_bottom = { 255, 255, 255, 4 },
    shadow = { 0, 0, 0, 90 }, shadow_y = 1 },
}
style.drag_overlay = { common.color "rgba(255, 255, 255, 0.08)" }
style.drag_overlay_tab = p("ctrl_clickable")
style.interactive_hover_background = { common.color "rgba(89, 160, 250, 0.18)" }
style.interactive_hover_overlay = { common.color "rgba(89, 160, 250, 0.12)" }
style.interactive_hover_border = c("b8f5ff")
style.good = p("string")
style.warn = p("warning_stripe")
style.error = c("c56a6a")
style.tab_file_missing = style.error
style.modified = p("ctrl_clickable")

-- Integrated terminal colors. Applications can override these per session
-- through VT control sequences. The Terminal View corrects low-contrast text
-- at display time without changing the program's stored colors.
style.terminal_foreground = p("text_fg")
style.terminal_background = p("text_bg")
style.terminal_cursor = c("ffffff")
style.terminal_minimum_contrast = 4.5
style.terminal_color_vividness = 0
style.terminal_palette = {
  c("1c1e26"), c("e05260"), c("59a577"), c("e9b379"),
  -- Normal ANSI blue is also a common background. Keep it dark enough
  -- for the default terminal foreground. Bright blue remains index 12.
  c("1f4f8f"), c("ac88bf"), c("339c9c"), c("bcc9d9"),
  c("5a6270"), c("f06a75"), c("70bd8b"), c("f2c47e"),
  c("7abcf2"), c("c69ada"), c("55b8b8"), c("f4f7fb"),
}
style.markdown_live_heading_marker = style.dim
style.markdown_live_link = p("ctrl_clickable")
style.markdown_live_link_error = style.error
style.markdown_live_inline_code_bg = { common.color "rgba(255, 255, 255, 0.10)" }
style.markdown_live_code_background = style.background2
style.markdown_live_code_header = style.dim
-- Keep this background separate from the brighter warning text color.
style.markdown_live_highlight_bg = c("be9117")
style.markdown_live_quote_bar = style.accent
style.markdown_live_quote_background = { 255, 255, 255, 13 }
style.markdown_live_callout_palette = {
  note     = { accent = c("5b9cf6"), background = c("202c3a") },
  abstract = { accent = c("55c2d8"), background = c("1d3035") },
  info     = { accent = c("4aa8ff"), background = c("1d2d3b") },
  todo     = { accent = c("4aa8ff"), background = c("1d2d3b") },
  tip      = { accent = c("45c6b7"), background = c("1c312f") },
  success  = { accent = c("63c174"), background = c("203226") },
  question = { accent = c("d6b84b"), background = c("35301e") },
  warning  = { accent = c("e39b45"), background = c("382a1d") },
  failure  = { accent = c("db6b76"), background = c("382225") },
  danger   = { accent = c("e05260"), background = c("3a2024") },
  bug      = { accent = c("d95c8a"), background = c("37212c") },
  example  = { accent = c("a779e8"), background = c("2d2439") },
  quote    = { accent = c("9299a3"), background = c("292b2f") },
}
style.markdown_live_list_marker = style.dim
style.markdown_live_task_checked = style.accent
style.markdown_live_task_unchecked = style.dim
style.markdown_live_task_completed_text = style.dim
style.markdown_live_task_background = style.background
style.markdown_live_task_checkmark = style.background
style.markdown_live_task_hover = { style.accent[1], style.accent[2], style.accent[3], 64 }
style.markdown_live_rule = style.dim
style.markdown_live_tag = style.accent
style.markdown_live_reference_definition = style.dim
style.markdown_live_math_background = style.background2
style.markdown_live_math = style.syntax.literal
style.markdown_live_footnote = style.accent
style.markdown_footnote_anchor_bg = { common.color "rgba(94, 182, 170, 0.22)" }
style.markdown_live_image_background = style.background2
style.markdown_live_image_selection = { common.color "rgba(89, 160, 250, 0.30)" }
style.markdown_live_image_loading = style.dim
style.markdown_live_image_blocked = p("warning_stripe")
style.markdown_live_image_error = style.error
style.markdown_live_attachment_bg = style.background2
style.markdown_live_table_background = style.background
style.markdown_live_table_header = style.text
style.markdown_live_table_cell = style.text
style.markdown_live_table_separator = style.divider
style.markdown_live_table_header_background = { common.color "rgba(255, 255, 255, 0.05)" }
style.markdown_live_table_active_cell = { common.color "rgba(89, 160, 250, 0.10)" }
style.markdown_live_table_cell_selection = { common.color "rgba(89, 160, 250, 0.14)" }
style.markdown_live_table_cell_selection_outline = style.accent
style.markdown_live_hidden_syntax = style.dim
-- Footnotes: cards beside the text, or below the paragraph when the margin is narrow.
style.markdown_footnote_card_bg = c("23413f")
style.markdown_footnote_card_active_bg = c("2c5250")
style.markdown_footnote_placeholder = style.dim

-- Diff/search/selection-like colors
style.diff_delete = p("deleted_bg")
style.diff_insert = c("294436")
style.diff_modify = c("273444")
style.diff_delete_background = { common.color "rgba(64, 10, 10, 0.75)" }
style.diff_insert_background = { common.color "rgba(41, 68, 54, 0.65)" }
style.diff_modify_background = { common.color "rgba(39, 52, 68, 0.85)" }
style.diff_delete_inline = { common.color "rgba(123, 37, 43, 0.55)" }
style.diff_insert_inline = { common.color "rgba(62, 104, 72, 0.55)" }
style.diff_modify_inline = { common.color "rgba(60, 86, 120, 0.65)" }
style.diff_inline_marker_insert = { common.color "rgba(62, 104, 72, 0.70)" }
style.diff_marker_delete = { common.color "rgba(145, 45, 55, 0.72)" }
style.diff_marker_insert = { common.color "rgba(65, 125, 78, 0.68)" }
style.diff_marker_modify = { common.color "rgba(126, 164, 207, 0.68)" }
style.diff_header_delete = c("e8707a")
style.diff_header_insert = c("6fcf86")
style.diff_header_modify = c("6fa8e6")
style.diff_overview_delete = { common.color "rgba(210, 105, 115, 0.58)" }
style.diff_overview_insert = { common.color "rgba(105, 170, 120, 0.54)" }
style.diff_overview_modify = { common.color "rgba(100, 145, 195, 0.54)" }
style.search_selection = c("214283")
style.search_selection_text = nil
style.search_selection_outline = { common.color "rgba(143, 185, 245, 0.75)" }
style.search_selection_secondary = c("2c4a29")
style.search_overview = c("4674b5")
style.search_overview_secondary = { 96, 140, 90, 70 }
style.fuzzy_searcher_modifier = style.accent
style.fuzzy_searcher_recent_project_icon = c("ac88bf")
style.selectionhighlight = c("274324")
style.copy_feedback = { common.color "rgba(255, 255, 255, 0.13)" }
style.fuzzy_searcher_copy_feedback = style.copy_feedback
style.reload_diff_flash_line = { common.color "rgba(255, 220, 90, 0.22)" }
style.reload_diff_flash_inline = { common.color "rgba(255, 220, 90, 0.48)" }
style.reload_diff_flash_insert_inline = { common.color "rgba(105, 210, 130, 0.48)" }
style.reload_diff_flash_delete_anchor = { common.color "rgba(255, 120, 120, 0.28)" }
style.indent_guide = { common.color "rgba(255, 255, 255, 0.09)" }
style.indent_guide_active = { common.color "rgba(255, 255, 255, 0.24)" }
style.whitespace = { common.color "rgba(255, 255, 255, 0.13)" }
style.whitespace_trailing = { common.color "rgba(255, 255, 255, 0.16)" }
style.transparent = { common.color "#00000000" }

-- First-party plugin colors
style.bracketmatch_color = p("function_declaration")
style.bracketmatch_char_color = p("java_keyword")
style.bracketmatch_block_char_color = style.background
style.bracketmatch_block_color = style.line_number2
style.bracketmatch_frame_color = c("9da1a7")
style.line_wrapping_guide = { common.color "rgba(255, 255, 255, 0.15)" }
style.soft_wrap_indicator = style.whitespace
style.guide = style.line_wrapping_guide
style.sticky_scroll_shadow = { common.color "rgba(0, 0, 0, 0.10)" }
style.sticky_scroll_shadow_height = 10 * SCALE
style.poi_preview_shadow = { common.color "rgba(0, 0, 0, 0.07)" }
style.poi_preview_shadow_size = 4 * SCALE
style.performance_hud_background = { common.color "rgba(0, 0, 0, 0.70)" }
style.performance_hud_recording_background = { common.color "rgba(140, 0, 0, 0.75)" }
style.performance_hud_text = c("ffffff")
style.performance_hud_dim = c("c8c8c8")
style.textview_content_left_edge = style.line_wrapping_guide
style.line_hint = style.dim
style.fold_widget_background = p("folded_bg")
style.fold_widget_text = p("folded_fg")
style.fold_widget_effect = p("folded_effect")
style.fold_widget_border = p("ctrl_clickable_effect")
style.diagnostic_error_underline = style.error
style.diagnostic_warning_underline = style.warn
style.titlebar_close_hover = { 196, 43, 28, 255 }
style.titlebar_close_pressed = { 196, 43, 28, 230 }
style.titlebar_control_hover = { 255, 255, 255, 18 }
style.titlebar_control_pressed = { 255, 255, 255, 32 }
style.titlebar_close_text = { 255, 255, 255, 255 }
style.titlebar_tab_active = style.background
style.titlebar_tab_hover = { 255, 255, 255, 12 }
style.titlebar_pane_number = style.dim
style.titlebar_group_indicator = { common.color "rgba(89, 160, 250, 0.60)" }
style.drop_target_accent = p("ctrl_clickable")
style.drop_target_background = { common.color "rgba(89, 160, 250, 0.12)" }
-- Project Sidebar: a row under the pointer, and a dragged Tab with its shadow.
style.sidebar_hover = { 255, 255, 255, 14 }
-- Project Sidebar selection. Without the keyboard, the selected row is grey. With it, the cursor row is the only coloured row.
style.sidebar_selection = { 188, 201, 217, 33 }
style.sidebar_selection_behind = { 188, 201, 217, 15 }
style.sidebar_cursor = { 89, 160, 250, 56 }

-- The colors of Tab Groups. A group without a color takes the dim text color.
style.tab_group_colors = { blue = c("6aa6f8"), green = c("73bd79"), yellow = c("d9b658"), orange = c("e09553"),
  red = c("e8716f"), pink = c("df80b4"), purple = c("b08cf0"), cyan = c("5cbfc4") }
-- The lines from a Project's main branch to its other branches. Opaque, because they overlap.
style.sidebar_branch_line = c("55585d")
style.sidebar_card = c("313338")
style.sidebar_shadow = { 0, 0, 0, 110 }
style.image_grid_bright = c("34373D")
style.image_grid_dark = c("2B2E34")
style.image_overlay_background = { 0, 0, 0, 128 }
style.fuzzy_searcher_preview_background = { 0, 0, 0, 210 }
style.fuzzy_searcher_overlay_background = { 0, 0, 0, 89 }
style.fuzzy_searcher_result_mark_background = { common.color "rgba(89, 160, 250, 0.13)" }
style.fuzzy_searcher_result_hover_background = { common.color "rgba(89, 160, 250, 0.07)" }
style.global_prompt_bar_overlay_background = { 0, 0, 0, 72 }
style.fuzzy_searcher_result_row_padding = 2 * SCALE
style.filetree_operation_create = { 130, 220, 140, 255 }
style.filetree_operation_copy = { 105, 210, 230, 255 }
style.filetree_operation_move = { 130, 175, 255, 255 }
style.filetree_operation_rename = { 205, 170, 255, 255 }
style.filetree_operation_delete = { 255, 120, 120, 255 }
style.filetree_folder_row_background = { common.color "rgba(220, 220, 220, 0.05)" }
style.project_path_external = c("68b0e6")
style.project_path_external_dim = c("6f8aa3")
style.project_path_vendored = c("bbb529")
style.project_path_vendored_dim = c("8f8a48")
style.project_path_missing = style.warn
style.project_path_separator = style.dim
style.diffview_plain_text = c("ffffff")

-- Git changed-line colors
style.git_change_addition = c("587c0c")
style.git_change_modification = c("0c7d9d")
style.git_change_deletion = c("94151b")
style.diff_inline_marker_delete = { common.color "rgba(148, 21, 27, 0.70)" }
style.gitdiff_width = common.round(2 * SCALE)
style.git_graph_colors = {
  c("59a0fa"), c("6aab73"), c("c77dff"), c("d6a84b"), c("dc6b86"), c("54b8b0"),
}
style.git_ref_head = c("6aab73")
style.git_ref_branch = c("59a0fa")
style.git_ref_remote = c("c77dff")
style.git_ref_tag = c("d6a84b")

-- File tree Git status and line-count colors
style.filetree_git_status_ignored = c("5f6368")
style.filetree_git_status_untracked = c("c98282")
style.filetree_git_status_added = style.git_change_addition
style.filetree_git_status_modified = c("739bc0")
style.filetree_git_status_deleted = c("c98282")
style.filetree_git_status_unmerged = style.error
style.filetree_git_line_additions = style.git_change_addition
style.filetree_git_line_deletions = style.git_change_deletion
style.filetree_folder = style.dim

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
style.syntax["todo"] = style.syntax["warning"]

-- OneDark custom-specific semantic refinements.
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

style.log["INFO"] = { icon = "i", color = style.text }
style.log["WARN"] = { icon = "!", color = style.warn }
style.log["ERROR"] = { icon = "!", color = style.error }

return style
