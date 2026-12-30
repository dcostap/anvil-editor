-- mod-version:3 priority:99
-- Deterministic, low-overhead performance scenario runner.
-- Inert unless ANVIL_PERF_BENCHMARK is enabled by the isolated harness.
local function truthy(value)
  if not value or value == "" then return false end
  value = tostring(value):lower():match("^%s*(.-)%s*$")
  return value ~= "0" and value ~= "false" and value ~= "no" and value ~= "off"
end

if not truthy(os.getenv("ANVIL_PERF_BENCHMARK")) then return {} end

-- A private Win32 desktop cannot own the foreground. Measure frames as if Anvil were in front, not at the
-- background frame rate.
system.app_has_focus = function() return true end

local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local Editor = require "core.editor"
local View = require "core.view"
local linewrapping = require "core.linewrapping"
local perf = require "core.perf"
local blocking_calls = require "core.blocking_calls"
local style = require "core.style"

-- In the shell every Project process loads this plugin. Only the named Project runs the benchmark.
local benchmark_project = os.getenv("ANVIL_PERF_BENCHMARK_PROJECT")
if benchmark_project and benchmark_project ~= "" then
  local project = core.root_project()
  if not (project and common.path_equals(project.path, benchmark_project)) then return {} end
end

local function env_string(name, default)
  local value = os.getenv(name)
  return value and value ~= "" and value or (default or "")
end

local function env_number(name, default)
  return tonumber(os.getenv(name) or "") or default
end

local SCROLL_SETTLE_EPSILON = 1e-8

local benchmark = {
  scenario = env_string("ANVIL_PERF_BENCHMARK_SCENARIO", "wrapped-document-steady"),
  mode = env_string("ANVIL_PERF_BENCHMARK_MODE", "metrics"),
  fixture = env_string("ANVIL_PERF_BENCHMARK_FILE"),
  tab_dir = env_string("ANVIL_PERF_BENCHMARK_TAB_DIR"),
  result_file = env_string("ANVIL_PERF_BENCHMARK_RESULT"),
  metrics_file = env_string("ANVIL_PERF_BENCHMARK_METRICS"),
  actions_file = env_string("ANVIL_PERF_BENCHMARK_ACTIONS"),
  details_file = env_string("ANVIL_PERF_BENCHMARK_DETAILS"),
  -- Records each raw file call that the UI thread makes while the scene measures.
  blocking_calls_file = env_string("ANVIL_PERF_BENCHMARK_BLOCKING_CALLS"),
  -- Each recorded call first waits this long, as on a busy disk.
  slow_io_ms = math.max(0, env_number("ANVIL_PERF_BENCHMARK_SLOW_IO_MS", 0)),
  heap_file = env_string("ANVIL_PERF_BENCHMARK_HEAP"),
  details = {},
  workload_file = env_string("ANVIL_PERF_BENCHMARK_WORKLOAD"),
  profile_dir = env_string("ANVIL_PERF_BENCHMARK_PROFILE_DIR"),
  action_timeout = env_number("ANVIL_PERF_BENCHMARK_ACTION_TIMEOUT", 30),
  heartbeat_file = env_string("ANVIL_PERF_BENCHMARK_HEARTBEAT"),
  lifecycle_file = env_string("ANVIL_PERF_BENCHMARK_LIFECYCLE"),
  screenshot_file = env_string("ANVIL_PERF_BENCHMARK_SCREENSHOT"),
  capture_actions = truthy(os.getenv("ANVIL_PERF_BENCHMARK_CAPTURE_ACTIONS")),
  video_dir = env_string("ANVIL_PERF_BENCHMARK_VIDEO_DIR"),
  raster_metadata_file = env_string("ANVIL_PERF_BENCHMARK_RASTER_METADATA"),
  image_metadata_file = env_string("ANVIL_PERF_BENCHMARK_IMAGE_METADATA"),
  capture_frames = math.max(1, math.floor(env_number("ANVIL_PERF_BENCHMARK_CAPTURE_FRAMES", 3))),
  capture_settle_frames = math.max(0, math.floor(env_number("ANVIL_PERF_BENCHMARK_CAPTURE_SETTLE_FRAMES", 5))),
  warmup_frames = math.max(1, math.floor(env_number("ANVIL_PERF_BENCHMARK_WARMUP_FRAMES", 120))),
  measured_frames = math.max(2, math.floor(env_number("ANVIL_PERF_BENCHMARK_FRAMES", 600))),
  state_settle_max_frames = math.max(1, math.floor(env_number(
    "ANVIL_PERF_BENCHMARK_STATE_SETTLE_MAX_FRAMES", 180
  ))),
  start_line = math.max(1, math.floor(env_number("ANVIL_PERF_BENCHMARK_START_LINE", 1))),
  scroll_lines = math.max(1, math.floor(env_number("ANVIL_PERF_BENCHMARK_SCROLL_LINES", 1))),
  tab_count = math.max(1, math.floor(env_number("ANVIL_PERF_BENCHMARK_TAB_COUNT", 40))),
  theme = env_string("ANVIL_PERF_BENCHMARK_THEME"),
  window_width = math.max(320, math.floor(env_number("ANVIL_PERF_BENCHMARK_WINDOW_WIDTH", 1400))),
  window_height = math.max(240, math.floor(env_number("ANVIL_PERF_BENCHMARK_WINDOW_HEIGHT", 900))),
  rows = {},
  action_rows = {},
  action_count = 0,
  phase = "setup",
  warmup_count = 0,
  measure_count = 0,
  pending_action_ms = 0,
  measure_start = nil,
  measure_end = nil,
  finished = false,
  capture_index = 0,
  capture_settle_count = 0,
  state_settle_count = 0,
  started_at = system.get_time(),
  first_redraw_recorded = false,
  lifecycle = {},
  last_heartbeat_at = 0,
}

local metric_fields = {
  "completion_ms", "action_id", "action_age_ms", "action_ms", "event_ms", "update_ms", "pre_draw_ms",
  "draw_emit_ms", "renderer_end_ms", "frame_ms", "present_ms", "core_step_ms",
  "total_ms", "sleep_actual_ms", "draw_calls", "quad_instances", "texture_batch_breaks",
  "quad_batches", "unique_batch_srvs", "repeated_batch_srvs", "texture_uploads", "texture_upload_bytes",
  "rencache_commands", "rencache_text_commands", "rencache_command_bytes",
  "display_packet_replays", "display_packet_commands_replayed",
  "display_packet_frame_bytes_copied", "display_packet_replay_ms",
  "text_render_calls", "text_render_glyphs", "text_render_hb_shape_ms", "text_render_hb_shapes",
  "rencache_command_replay_ms", "d3d11_glyph_push_ms",
  "text_render_glyph_bitmap_cache_misses", "text_render_glyph_bitmap_cache_miss_ms",
  "textview_line_packet_builds", "textview_line_packet_build_ms",
  "textview_line_packet_hits", "textview_line_packet_misses",
  "rootpanel_initial_layout_ms", "textview_body_ms", "textview_gutter_ms",
  "lua_heap_kib", "gc_atomic_steps", "run_threads_ms", "gc_ms", "text_width_calls",
  "text_width_bytes", "text_render_shaped_cache_hits", "text_render_shaped_cache_misses",
}

local function write_atomic(path, contents)
  if path == "" then return true end
  local tmp = path .. ".tmp"
  local fp, err = io.open(tmp, "wb")
  if not fp then return nil, err end
  fp:write(contents)
  fp:close()
  os.remove(path)
  local ok, rename_err = os.rename(tmp, path)
  if not ok then
    os.remove(tmp)
    return nil, rename_err
  end
  return true
end

local function write_result(fields)
  local keys = {}
  for key in pairs(fields) do keys[#keys + 1] = key end
  table.sort(keys)
  local lines = {}
  for _, key in ipairs(keys) do
    local value = tostring(fields[key] == nil and "" or fields[key]):gsub("[\r\n]", " ")
    lines[#lines + 1] = key .. "=" .. value
  end
  return write_atomic(benchmark.result_file, table.concat(lines, "\n") .. "\n")
end

local function elapsed_ms()
  return math.max(0, (system.get_time() - benchmark.started_at) * 1000)
end

local function write_lifecycle()
  if benchmark.lifecycle_file == "" then return true end
  local lines = { "milestone,elapsed_ms" }
  for _, row in ipairs(benchmark.lifecycle) do
    lines[#lines + 1] = string.format("%s,%.6f", row.milestone, row.elapsed_ms)
  end
  return write_atomic(benchmark.lifecycle_file, table.concat(lines, "\n") .. "\n")
end

local function mark_lifecycle(milestone)
  benchmark.lifecycle[#benchmark.lifecycle + 1] = {
    milestone = tostring(milestone):gsub("[^%w_.-]", "_"),
    elapsed_ms = elapsed_ms(),
  }
  local ok, err = write_lifecycle()
  if not ok and core.log_quiet then
    core.log_quiet("Performance lifecycle write failed: %s", tostring(err))
  end
end

local function heartbeat(force)
  if benchmark.heartbeat_file == "" then return true end
  local now = system.get_time()
  if not force and now - benchmark.last_heartbeat_at < 0.20 then return true end
  benchmark.last_heartbeat_at = now
  local fields = {
    phase = benchmark.phase,
    elapsed_ms = string.format("%.6f", elapsed_ms()),
    warmup_frames = benchmark.warmup_count,
    measured_frames = benchmark.measure_count,
    action_count = benchmark.action_count,
    state_settle_frames = benchmark.state_settle_count,
    state_settle_max_frames = benchmark.state_settle_max_frames,
  }
  local keys, lines = {}, {}
  for key in pairs(fields) do keys[#keys + 1] = key end
  table.sort(keys)
  for _, key in ipairs(keys) do lines[#lines + 1] = key .. "=" .. tostring(fields[key]) end
  return write_atomic(benchmark.heartbeat_file, table.concat(lines, "\n") .. "\n")
end

local function set_phase(phase, milestone)
  benchmark.phase = phase
  if milestone then mark_lifecycle(milestone) end
  heartbeat(true)
end

mark_lifecycle("plugin_loaded")
heartbeat(true)

-- Publish a startup marker immediately so the harness can distinguish a load
-- failure from a scenario failure or an unexpected process exit.
write_result {
  done = 0,
  scenario = benchmark.scenario,
  mode = benchmark.mode,
  error = "benchmark did not complete",
}

-- A heap run writes a Heap Census after the measured frames.
local function write_heap()
  if benchmark.heap_file == "" or benchmark.heap_written then return end
  benchmark.heap_written = true
  local heap_census = require "core.heap_census"
  write_atomic(benchmark.heap_file, heap_census.format(heap_census.run()))
end

local function write_metrics()
  write_heap()
  if benchmark.mode == "throughput" or benchmark.mode == "visual" then return true end
  if benchmark.metrics_file == "" then return true end
  local lines = { table.concat(metric_fields, ",") }
  for _, row in ipairs(benchmark.rows) do
    local values = {}
    for i, key in ipairs(metric_fields) do
      values[i] = string.format("%.6f", tonumber(row[key]) or 0)
    end
    lines[#lines + 1] = table.concat(values, ",")
  end
  return write_atomic(benchmark.metrics_file, table.concat(lines, "\n") .. "\n")
end

local function add_detail(key, value)
  local detail = benchmark.details[key]
  if not detail then
    detail = { total = 0, frames = 0, max = 0 }
    benchmark.details[key] = detail
  end
  detail.total, detail.frames = detail.total + value, detail.frames + 1
  if value > detail.max then detail.max = value end
end

-- Sums every per-frame detail timer and counter, which attributes frame cost to its code.
local function add_frame_details()
  if benchmark.details_file == "" then return end
  -- Scheduler threads add their run time by the location that started them.
  local thread_times = core.thread_time_stats
  if thread_times then
    for loc, seconds in pairs(thread_times) do
      local name = loc:gsub("^.-[/\\]share[/\\]anvil[/\\]", ""):gsub(",", ";")
      add_detail("thread " .. name .. "_ms", seconds * 1000)
    end
    core.thread_time_stats = {}
  end
  local stats = core.perf_frame_stats
  if not stats then return end
  -- Scripted input runs after the preceding snapshot. Count it with the next frame,
  -- as metric_row already does for dispatch time.
  for key, value in pairs(benchmark.pending_action_details or {}) do
    if type(value) == "number" then stats[key] = (stats[key] or 0) + value end
  end
  benchmark.pending_action_details = nil
  for key, value in pairs(stats) do
    if type(value) == "number" and value ~= 0 then add_detail(key, value) end
  end
end

local function write_details()
  if benchmark.details_file == "" then return true end
  local keys = {}
  for key in pairs(benchmark.details) do keys[#keys + 1] = key end
  table.sort(keys)
  local lines = { "key,total,frames,max,measured_frames" }
  for _, key in ipairs(keys) do
    local detail = benchmark.details[key]
    lines[#lines + 1] = string.format("%s,%.6f,%d,%.6f,%d", key, detail.total, detail.frames,
      detail.max, benchmark.measure_count)
  end
  return write_atomic(benchmark.details_file, table.concat(lines, "\n") .. "\n")
end

-- The harness's own files and the scene's setup are not the editor's calls.
local HARNESS_SOURCES = {
  "perf_benchmark%.lua$", "perf_actions%.lua$", "perf_scene%.lua$", "[/\\]tests[/\\]scenes[/\\]",
}

local function start_blocking_calls()
  if benchmark.blocking_calls_file == "" then return end
  blocking_calls.start { delay = benchmark.slow_io_ms / 1000, ignore = HARNESS_SOURCES }
end

-- The recording covers the measured frames only.
local function stop_blocking_calls()
  if not blocking_calls.active() or benchmark.blocking_call_rows then return end
  benchmark.blocking_call_rows = blocking_calls.callers()
  blocking_calls.stop()
end

local function write_blocking_calls()
  if benchmark.blocking_calls_file == "" then return true end
  stop_blocking_calls()
  local lines = { "name,calls,at,stack" }
  for _, row in ipairs(benchmark.blocking_call_rows or {}) do
    local values = {}
    for i, field in ipairs({ "name", "calls", "at", "stack" }) do
      values[i] = '"' .. tostring(row[field]):gsub('"', '""') .. '"'
    end
    lines[#lines + 1] = table.concat(values, ",")
  end
  return write_atomic(benchmark.blocking_calls_file, table.concat(lines, "\n") .. "\n")
end

local function write_actions()
  if benchmark.actions_file == "" then return true end
  local fields = { "id", "name", "start_ms", "dispatch_ms", "ready_ms", "latency_ms", "visible_ms", "redraws", "result", "blocking_calls" }
  local lines = { table.concat(fields, ",") }
  for _, row in ipairs(benchmark.action_rows) do
    local values = {}
    for i, field in ipairs(fields) do
      values[i] = '"' .. tostring(row[field] or ""):gsub('"', '""') .. '"'
    end
    lines[#lines + 1] = table.concat(values, ",")
  end
  return write_atomic(benchmark.actions_file, table.concat(lines, "\n") .. "\n")
end

local function active_textview()
  local view = core.active_view
  if view and view:is(Editor) and view.buffer then return view end
end

local function activate_view(view)
  local panes = require "core.panes"
  local pane = panes.pane_for_view(view)
  if pane then panes.present(view, { pane = pane, focus = true }) else core.set_active_view(view) end
  return view
end

local function open_file(path)
  return activate_view(assert(core.open_file(path, { placement = "current", focus = true, background = false })))
end

local function set_position(view, line)
  line = math.max(1, math.min(#view.buffer.lines, line))
  view.buffer:set_selection(line, 1)
  -- Each scripted position has one target. Visibility during the previous
  -- animation must not decide whether this action sets a new target.
  view:scroll_to_line(line, false)
end

local function setup_tabs(primary)
  if benchmark.scenario ~= "tab-heavy-titlebar"
    and benchmark.scenario ~= "titlebar-file-drop" and benchmark.scenario ~= "titlebar-simple-menu" then return end
  assert(benchmark.tab_dir ~= "", "tab-heavy-titlebar requires a tab fixture directory")
  local panes = require "core.panes"
  for i = 1, benchmark.tab_count do
    local path = benchmark.tab_dir .. PATHSEP .. string.format("benchmark-tab-%03d.lua", i)
    panes.create { factory = function() return Editor(assert(core.open_buffer(path))) end, focus = false }
  end
  activate_view(primary)
end

local PrimitiveRenderView = View:extend()

function PrimitiveRenderView:new()
  PrimitiveRenderView.super.new(self)
  self.scrollable = false
end

function PrimitiveRenderView:get_name()
  return "Renderer Primitives"
end

function PrimitiveRenderView:draw()
  local x, y, w, h = self.position.x, self.position.y, self.size.x, self.size.y
  renderer.draw_rect(x, y, w, h, { 18, 20, 28, 255 })

  local pad = 36 * SCALE
  local left, top = x + pad, y + pad
  renderer.draw_rect(left, top, 360 * SCALE, 190 * SCALE, { 210, 62, 75, 210 })
  renderer.draw_rect(left + 90 * SCALE, top + 45 * SCALE, 360 * SCALE, 190 * SCALE,
    { 45, 155, 225, 175 })
  renderer.draw_rect(left + 180 * SCALE, top + 90 * SCALE, 360 * SCALE, 190 * SCALE,
    { 72, 200, 125, 145 })

  if renderer.draw_rounded_rect then
    renderer.draw_rounded_rect(
      left + 580 * SCALE, top, 310 * SCALE, 150 * SCALE, 24 * SCALE,
      { 127, 92, 220, 220 }
    )
  end

  local clip_x, clip_y = left, top + 330 * SCALE
  renderer.draw_rect(clip_x, clip_y, 520 * SCALE, 160 * SCALE, { 32, 36, 48, 255 })
  core.push_clip_rect(clip_x + 35 * SCALE, clip_y + 25 * SCALE, 330 * SCALE, 90 * SCALE)
  renderer.draw_rect(clip_x - 40 * SCALE, clip_y + 45 * SCALE,
    470 * SCALE, 55 * SCALE, { 245, 183, 65, 225 })
  renderer.draw_text(style.code_font,
    "clipped office -> affine éλ漢字 0123456789",
    clip_x - 15 * SCALE, clip_y + 52 * SCALE, { 235, 240, 250, 255 })
  core.pop_clip_rect()

  local text_y = clip_y + 220 * SCALE
  local samples = {
    { "Regular text and punctuation: ()[]{} <> /\\", style.text },
    { "Ligatures: office affine -> => != ===", style.syntax.keyword },
    { "Fallback glyphs: é λ 漢字 Ελληνικά", style.syntax.string },
    { "Alpha/order must remain stable across D3D batches", style.syntax.comment },
  }
  for _, sample in ipairs(samples) do
    renderer.draw_text(style.code_font, sample[1], left, text_y, sample[2])
    text_y = text_y + style.code_font:get_height() * 1.45
  end

  local grid_y = math.min(y + h - 150 * SCALE, text_y + 45 * SCALE)
  for row = 0, 5 do
    for col = 0, 17 do
      local tint = (row * 18 + col) % 255
      renderer.draw_rect(
        left + col * 34 * SCALE, grid_y + row * 18 * SCALE,
        28 * SCALE, 12 * SCALE,
        { 40 + tint % 150, 70 + (tint * 3) % 140, 90 + (tint * 7) % 130, 210 }
      )
    end
  end
end

local function open_primitive_view()
  local view = PrimitiveRenderView()
  require("core.panes").place(function() return view end, {
    placement = "current", focus = true, reason = "perf-primitives",
  })
  return view
end

local function open_glyph_cache_view()
  local view = View()
  view.fonts, view.references, view.reset_fonts = {}, {}, {}
  local modes = { "none", "grayscale", "subpixel" }
  local cold_fallbacks, warm_fallbacks = {}, {}
  for index, mode in ipairs(modes) do
    cold_fallbacks[index], warm_fallbacks[index] = {}, {}
    for fallback = 2, math.min(3, #style.code_font) do
      local options = { antialiasing = mode, ligatures = true }
      local cold = style.code_font[fallback]:copy(14 / SCALE, options)
      cold_fallbacks[index][#cold_fallbacks[index] + 1] = cold
      warm_fallbacks[index][#warm_fallbacks[index] + 1] =
        style.code_font[fallback]:copy(14 / SCALE, options)
      view.reset_fonts[#view.reset_fonts + 1] = cold
    end
  end
  for row = 1, 18 do
    local index = (row - 1) % 3 + 1
    local options = { antialiasing = modes[index], ligatures = true }
    local cold = style.code_font[1]:copy(14 / SCALE, options)
    local fonts = { cold }
    local references = { style.code_font[1]:copy(14 / SCALE, options) }
    for fallback, font in ipairs(cold_fallbacks[index]) do
      fonts[#fonts + 1] = font
      references[#references + 1] = warm_fallbacks[index][fallback]
    end
    view.fonts[row] = renderer.font.group(fonts)
    view.references[row] = renderer.font.group(references)
    view.reset_fonts[#view.reset_fonts + 1] = cold
  end
  local samples = {
    "office->affine!=012345",
    "é λ 漢字 é العربية",
    "😀 🚀 🦊 ❤ □ ┌──┐",
  }
  view.step = 0
  function view:get_name() return "Glyph Cache Growth" end
  function view:draw()
    renderer.draw_rect(self.position.x, self.position.y, self.size.x, self.size.y,
      { 0, 0, 0, 255 })
    local measuring = benchmark.phase == "warmup" or benchmark.phase == "measure"
    local stage = 3
    if measuring then
      self.step = self.step + 1
      stage = (self.step - 1) % 3 + 1
      if stage == 1 then
        for _, font in ipairs(self.reset_fonts) do font:set_size(14 / SCALE) end
      end
    end
    -- Independent warm fonts draw the same content. Cold fonts append new
    -- glyphs across frames. Eighteen groups also force texture-slot flushes.
    for row = 1, 18 do
      local top = self.position.y + (20 + (row - 1) * 40) * SCALE
      local phase = modes[(row - 1) % 3 + 1] == "subpixel"
        and (math.floor((row - 1) / 3) % 3) / 3 or 0
      local color = { 255, 255, 255, 255 }
      for column, fonts in ipairs { self.fonts, self.references } do
        local left = self.position.x + (24 + (column - 1) * 640) * SCALE
        core.push_clip_rect(left, top, 580 * SCALE, 32 * SCALE)
        for part = 1, stage do
          local text_x = left + ((part - 1) * 190 + phase) * SCALE
          renderer.draw_text_known_bounds(fonts[row], samples[part], text_x, top,
            left, top, 580 * SCALE, 32 * SCALE, color)
        end
        core.pop_clip_rect()
      end
    end
    if not self.metadata_written then
      local ok, err = write_atomic(benchmark.image_metadata_file,
        string.format("x,y,reference_x,w,h\n%d,%d,%d,%d,%d\n",
          (self.position.x + 24 * SCALE) * SCALE,
          (self.position.y + 20 * SCALE) * SCALE,
          (self.position.x + 664 * SCALE) * SCALE,
          580 * SCALE * SCALE, 712 * SCALE * SCALE))
      self.metadata_written = ok
      if not ok then core.log_quiet("Glyph cache metadata write will retry: %s", err) end
    end
  end
  require("core.panes").place(function() return view end, {
    placement = "current", focus = true, reason = "perf-glyph-cache",
  })
  return view
end

local FontRasterView = View:extend()

local function sample_image()
  local image = canvas.new(1200, 800, { 0, 0, 0, 0 }, true)
  image:draw_rect(80, 80, 680, 440, { 45, 140, 220, 255 }, true)
  image:draw_rect(480, 260, 620, 460, { 245, 160, 70, 180 }, true)
  for i = 0, 15 do
    image:draw_rect(120 + i * 24, 130, 12, 300, { 245, 250, 255, 255 }, true)
  end
  return image
end

local function open_image_viewer_scene()
  local ImageView = require "core.imageview"
  local scene = View()
  local image = sample_image()
  scene.main = ImageView()
  scene.preview = ImageView()
  scene.main:set_image(image, "Image Zoom")
  scene.preview:set_image(image, "Image preview")
  function scene:get_name() return "Image Viewer" end
  function scene:update()
    local pad = style.padding.x * 2
    local gap = style.padding.x * 3
    local header = style.font:get_height() + style.padding.y * 2
    local available = self.size.x - pad * 2 - gap
    self.main.position.x, self.main.position.y = self.position.x + pad, self.position.y + header
    self.main.size.x, self.main.size.y = available * 0.65, self.size.y - header - pad
    self.preview.position.x = self.main.position.x + self.main.size.x + gap
    self.preview.position.y = self.main.position.y
    self.preview.size.x, self.preview.size.y = available * 0.35, self.main.size.y
    self.main:update()
    self.preview:update()
    if self.main.size.x > 0 and not self.ready then
      local transitions = config.transitions
      config.transitions = false
      self.main:zoom_reset()
      local x = self.main.position.x + self.main.size.x / 2
      local y = self.main.position.y + self.main.size.y / 2
      self.main:on_mouse_pressed("left", x, y, 1)
      self.main:on_mouse_moved(x + 70, y + 35, 70, 35)
      self.main:on_mouse_released("left", x + 70, y + 35)
      self.main:on_mouse_left()
      config.transitions = transitions
      self.ready = true
    end
  end
  function scene:draw()
    self:draw_background(style.background2)
    renderer.draw_text(style.font, "Actual size · panned and clipped", self.main.position.x, self.position.y, style.text)
    renderer.draw_text(style.font, "Preview · fit", self.preview.position.x, self.position.y, style.text)
    self.main:draw()
    self.preview:draw()
  end
  require("core.panes").place(function() return scene end, {
    placement = "current", focus = true, reason = "perf-image-viewer",
  })
  return scene
end

local function open_image_filtering_scene()
  local scene = View()
  local stripes = canvas.new(512, 512, { 255, 255, 255, 255 }, true)
  for x = 0, 510, 2 do stripes:draw_rect(x, 0, 1, 512, { 0, 0, 0, 255 }, true) end
  stripes:render()
  local colors = canvas.new(2, 1, { 255, 0, 0, 255 }, true)
  colors:draw_rect(1, 0, 1, 1, { 0, 0, 255, 255 }, true)
  colors:render()
  local alpha = canvas.new(2, 1, { 255, 0, 0, 255 }, true)
  alpha:draw_rect(1, 0, 1, 1, { 0, 0, 255, 0 }, true)
  alpha:render()
  function scene:get_name() return "Image Filtering" end
  function scene:draw()
    -- Wallpaper changes the expected blend at transparent image edges.
    renderer.draw_rect(self.position.x, self.position.y, self.size.x, self.size.y,
      { 255, 255, 255, 255 })
    renderer.draw_canvas_scaled(stripes, 80, 140, 64, 64)
    renderer.draw_canvas_scaled(colors, 200, 140, 129, 64)
    renderer.draw_canvas_scaled(alpha, 400, 140, 129, 64)
    renderer.draw_canvas(stripes, 80, 280)
    renderer.draw_text(style.font, "Reduced detail · color blend · transparent edge", 80, 100, { 0, 0, 0, 255 })
    renderer.draw_text(style.font, "Actual size keeps source pixels", 80, 240, { 0, 0, 0, 255 })
  end
  assert(write_atomic(benchmark.image_metadata_file,
    "name,x,y,r,g,b\n"
    .. "reduced-stripes,112,172,128,128,128\n"
    .. "color-blend,264,172,128,0,128\n"
    .. "transparent-edge,464,172,255,128,128\n"
    .. "source-black,100,300,0,0,0\n"
    .. "source-white,101,300,255,255,255\n"))
  require("core.panes").place(function() return scene end, {
    placement = "current", focus = true, reason = "perf-image-filtering",
  })
  return scene
end

local FONT_RASTER_PATH = DATADIR .. "/fonts/CaskaydiaCoveNerdFontMono-SemiLight.ttf"
local FONT_RASTER_REGULAR_PATH = DATADIR .. "/fonts/CaskaydiaCoveNerdFontMono-Regular.ttf"
local FONT_RASTER_RUN = string.rep("─", 36)
local FONT_RASTER_DARK = { 18, 20, 28, 255 }
local FONT_RASTER_LIGHT = { 242, 244, 248, 255 }
local FONT_RASTER_DARK_TEXT = { 220, 225, 235, 255 }
local FONT_RASTER_LIGHT_TEXT = { 35, 42, 55, 255 }

local function font_raster_font(size, antialiasing, ligatures, hinting, path)
  return renderer.font.load(path or FONT_RASTER_PATH, size / SCALE, {
    antialiasing = antialiasing,
    hinting = hinting or "slight",
    ligatures = ligatures,
  })
end

function FontRasterView:new()
  FontRasterView.super.new(self)
  self.scrollable = false
  self.fonts = {}
  for _, size in ipairs { 10, 12, 14, 15, 16, 18, 20, 24 } do
    self.fonts["subpixel-" .. size] = font_raster_font(size, "subpixel", true, "full")
  end
  self.fonts["subpixel-15-plain"] = font_raster_font(15, "subpixel", false, "full")
  self.fonts["subpixel-15-slight"] = font_raster_font(15, "subpixel", false, "slight")
  self.fonts["subpixel-15-full"] = font_raster_font(15, "subpixel", false, "full")
  self.fonts["grayscale-15"] = font_raster_font(15, "grayscale", false, "full")
  self.fonts["grayscale-24"] = font_raster_font(24, "grayscale", false, "full")
  self.fonts["regular-15-full"] = font_raster_font(
    15, "subpixel", false, "full", FONT_RASTER_REGULAR_PATH
  )
end

function FontRasterView:get_name()
  return "Font Raster Correctness"
end

local function font_raster_csv_escape(value)
  value = tostring(value)
  if value:find('[,"\r\n]') then
    return '"' .. value:gsub('"', '""') .. '"'
  end
  return value
end

function FontRasterView:write_metadata(rows)
  if self.metadata_written or benchmark.raster_metadata_file == "" then return end
  local fields = {
    "id", "kind", "renderer", "antialiasing", "hinting", "ligatures", "phase",
    "assert_continuity",
    "origin_x", "text_top", "baseline", "requested_size", "advance", "run_length",
    "background_r", "background_g", "background_b",
    "foreground_r", "foreground_g", "foreground_b",
  }
  local output = { table.concat(fields, ",") }
  for _, row in ipairs(rows) do
    local values = {}
    for index, field in ipairs(fields) do
      values[index] = font_raster_csv_escape(row[field])
    end
    output[#output + 1] = table.concat(values, ",")
  end
  local ok, err = write_atomic(benchmark.raster_metadata_file, table.concat(output, "\n") .. "\n")
  if not ok then error("font raster metadata write failed: " .. tostring(err)) end
  self.metadata_written = true
end

function FontRasterView:draw()
  local x, y, w, h = self.position.x, self.position.y, self.size.x, self.size.y
  renderer.draw_rect(x, y, w, h, FONT_RASTER_DARK)

  local gutter = 20 * SCALE
  local column_gap = 18 * SCALE
  local column_width = (w - gutter * 2 - column_gap) / 2
  local columns = {
    { id = "dark", x = x + gutter, background = FONT_RASTER_DARK, text = FONT_RASTER_DARK_TEXT },
    { id = "light", x = x + gutter + column_width + column_gap,
      background = FONT_RASTER_LIGHT, text = FONT_RASTER_LIGHT_TEXT },
  }
  for _, column in ipairs(columns) do
    renderer.draw_rect(column.x, y + gutter, column_width, h - gutter * 2, column.background)
  end

  local rows = {}
  local row_y = y + 28 * SCALE
  local row_step = 30 * SCALE
  local phases = {
    { "cached-0", 0 }, { "cached-1-3", 1 / 3 }, { "cached-2-3", 2 / 3 },
    { "below-1-6", 1 / 6 - 0.01 }, { "at-1-6", 1 / 6 }, { "above-1-6", 1 / 6 + 0.01 },
    { "below-1-2", 1 / 2 - 0.01 }, { "at-1-2", 1 / 2 }, { "above-1-2", 1 / 2 + 0.01 },
    { "below-5-6", 5 / 6 - 0.01 }, { "at-5-6", 5 / 6 }, { "above-5-6", 5 / 6 + 0.01 },
  }

  local function add_connected_row(
    id, font, requested_size, antialiasing, hinting, ligatures, phase, assert_continuity
  )
    for _, column in ipairs(columns) do
      local origin_x = column.x + 24 * SCALE + phase * SCALE
      if id:find("^negative%-origin") and column.id == "dark" then
        origin_x = phase * SCALE
      end
      renderer.draw_text(font, FONT_RASTER_RUN, origin_x, row_y, column.text)
      local baseline = row_y + math.floor((1900 / 2048) * (requested_size / SCALE)) * SCALE
      rows[#rows + 1] = {
        id = id .. "-" .. column.id,
        kind = "connected-line",
        renderer = env_string("ANVIL_RENDERER", "d3d11"),
        antialiasing = antialiasing,
        hinting = hinting,
        ligatures = ligatures and 1 or 0,
        phase = phase,
        assert_continuity = assert_continuity and 1 or 0,
        origin_x = origin_x * SCALE,
        text_top = row_y * SCALE,
        baseline = baseline * SCALE,
        requested_size = requested_size,
        advance = font:get_width(FONT_RASTER_RUN) * SCALE / 36,
        run_length = 36,
        background_r = column.background[1],
        background_g = column.background[2],
        background_b = column.background[3],
        foreground_r = column.text[1],
        foreground_g = column.text[2],
        foreground_b = column.text[3],
      }
    end
    row_y = row_y + row_step
  end

  for _, phase in ipairs(phases) do
    add_connected_row(
      "phase-" .. phase[1], self.fonts["subpixel-15-plain"], 15,
      "subpixel", "full", false, phase[2], true
    )
  end
  for _, size in ipairs { 10, 12, 14, 15, 16, 18, 20, 24 } do
    add_connected_row(
      "size-" .. size, self.fonts["subpixel-" .. size], size,
      "subpixel", "full", true, 0, size >= 14
    )
  end
  add_connected_row("grayscale-15", self.fonts["grayscale-15"], 15, "grayscale", "full", false, 0, true)
  add_connected_row("grayscale-24", self.fonts["grayscale-24"], 24, "grayscale", "full", false, 2 / 3, true)
  add_connected_row("subpixel-full-15", self.fonts["subpixel-15-full"], 15, "subpixel", "full", false, 0, true)
  add_connected_row("regular-full-15", self.fonts["regular-15-full"], 15, "subpixel", "full", false, 0, true)
  add_connected_row("slight-diagnostic-15", self.fonts["subpixel-15-slight"], 15, "subpixel", "slight", false, 0, false)
  add_connected_row("negative-origin", self.fonts["subpixel-15-plain"], 15, "subpixel", "full", false, -0.49, true)
  add_connected_row("negative-origin-plus-one", self.fonts["subpixel-15-plain"], 15, "subpixel", "full", false, 0.51, true)

  local sample_font = self.fonts["subpixel-15-plain"]
  for _, column in ipairs(columns) do
    renderer.draw_text(sample_font, "┌──────────────────────────────┐", column.x + 24 * SCALE, row_y, column.text)
    renderer.draw_text(sample_font, "iiiiiiiiiiiiiiiiiiiiiiii ========", column.x + 24 * SCALE, row_y + row_step, column.text)
    local stress_font = self.fonts["subpixel-10"]
    local stress_y = row_y + row_step * 2
    while stress_y + 10 * SCALE < y + h - gutter do
      renderer.draw_text(
        stress_font, FONT_RASTER_RUN, column.x + 24 * SCALE, stress_y, column.text
      )
      stress_y = stress_y + 8 * SCALE
    end
  end
  self:write_metadata(rows)
end

local function open_font_raster_view()
  local view = FontRasterView()
  require("core.panes").place(function() return view end, {
    placement = "current", focus = true, reason = "perf-font-raster",
  })
  return view
end

local function setup_scenario()
  set_phase("setup", "setup_started")
  if benchmark.mode == "diagnostic" then
    benchmark.profile = require("core.perf_profile").start(benchmark.profile_dir, function()
      local pending = benchmark.actions and benchmark.actions.pending
      return benchmark.phase, pending and pending.name or benchmark.scenario
    end)
  end
  assert(benchmark.fixture ~= "", "ANVIL_PERF_BENCHMARK_FILE is required")
  system.set_window_size(core.window, benchmark.window_width, benchmark.window_height, 0, 0)
  config.auto_fps = false
  config.disable_blink = true
  config.animated_caret = false
  config.draw_stats = false
  -- The visual replay has no scores. Without animations, each capture shows the end of its action.
  if benchmark.mode == "visual" then config.transitions = false end
  core.perf_capture_active = true
  -- Frame-work measurements stay uncapped. Response scenes select normal cadence below.
  core.perf_cadence_uncapped = true

  if core.status_bar then
    core.status_bar:display_messages(false)
    core.status_bar.message = nil
  end

  if benchmark.theme ~= "" then core.reload_module("colors." .. benchmark.theme) end
  if benchmark.workload_file ~= "" then
    local fp = assert(io.open(benchmark.workload_file, "rb"))
    local settings = require("core.json").decode(fp:read("*a"))
    fp:close()
    benchmark.normal_cadence = settings.cadence == "normal"
    if benchmark.normal_cadence then
      assert(settings.kind == "scene", "normal cadence requires a shared scene")
      core.perf_cadence_uncapped = false
    end
    benchmark.workload = require("core.perf_workloads").new(settings, settings.root)
    benchmark.actions = require("core.perf_actions")(system.get_time, benchmark.action_timeout)
    benchmark.view = benchmark.workload:setup()
    mark_lifecycle("fixture_opened")
    collectgarbage("collect")
    return
  end

  if benchmark.mode == "video" then
    config.markdown_live_editor = true
  end
  local view = open_file(benchmark.fixture)
  mark_lifecycle("fixture_opened")
  setup_tabs(view)
  if benchmark.scenario == "titlebar-file-drop" then
    core.root_panel:update_layout()
    core.title_bar:update()
    core.on_event("dropbegin")
    core.on_event("dropmoved", core.title_bar.position.x + 20 * SCALE,
      core.title_bar.position.y + core.title_bar.size.y / 2)
  end
  if benchmark.scenario == "titlebar-simple-menu" then
    -- Simple Mode's Menu Bar before the Tabs, with its File menu open.
    config.simple_mode = true
    core.root_panel:update_layout()
    core.title_bar:update()
    core.title_bar:open_menu(1)
  end
  if benchmark.scenario == "code-tour" then
    view = require("core.code_tour").open({title = "How the renderer handles rows", entries = {
      {path = benchmark.fixture, line = 5, end_line = 12, text = "These are the **inputs** for this section."},
      {path = benchmark.fixture, line = 30, end_line = 36, text = "The next section uses the same Buffer. Expand the fold to read the code between them."},
    }}, {placement = "current", focus = true}, function(_, err) assert(not err, err) end)
  elseif benchmark.scenario == "renderer-primitives" then
    view = open_primitive_view()
  elseif benchmark.scenario == "glyph-cache-growth" then
    view = open_glyph_cache_view()
  elseif benchmark.scenario == "image-viewer" then
    view = open_image_viewer_scene()
  elseif benchmark.scenario == "image-filtering" then
    view = open_image_filtering_scene()
  elseif benchmark.scenario == "image-overlay" then
    -- The Image Overlay over the fixture Editor, with a hovered action's tooltip and a toast.
    local overlay = require "core.image_overlay"
    config.transitions = false
    overlay.open_image(sample_image(), { label = "Overlay sample.png" })
    core.root_panel:update()
    local button = overlay.button_rect("copy")
    overlay.on_mouse_moved(button.x + button.w / 2, button.y + button.h / 2, 0, 0)
    -- The message fades after a short time. Show it again on each update, so every capture has it.
    local update = overlay.update
    function overlay.update()
      overlay.show_toast("Image copied")
      return update()
    end
  elseif benchmark.scenario == "context-menu" then
    -- The Editor's Context Menu over the fixture, with one row selected from the keyboard.
    config.transitions = false
    core.root_panel:update()
    local x, y = view.position.x + 260 * SCALE, view.position.y + 140 * SCALE
    require("core.context_menu").open(x, y, view:context_menu(x, y))
    core.on_event("keypressed", "c", {})
  elseif benchmark.scenario == "image-zoom" then
    -- The Image Overlay at a new zoom and pan on each frame, so each frame draws the whole image again.
    config.transitions = false
    require("core.image_overlay").open_image(sample_image(), { label = "Zoom sample.png" })
  elseif benchmark.scenario == "terminal-images" then
    view = require("core.terminal_image_scene")()
    require("core.panes").place(function() return view end, {
      placement = "current", focus = true, reason = "perf-terminal-images",
    })
  elseif benchmark.scenario == "font-raster-correctness" then
    view = open_font_raster_view()
  elseif benchmark.scenario == "terminal-blocks" then
    view = require("core.terminal_block_scene")()
    require("core.panes").place(function() return view end, {
      placement = "current", focus = true, reason = "perf-terminal-blocks",
    })
  elseif benchmark.scenario == "terminal-find" then
    -- A live Terminal with matches above and on the screen. scenario_is_ready opens its find card.
    view = require("plugins.terminal").open {
      focus = true, reason = "perf-terminal-find",
      shell = [[powershell.exe -NoLogo -NoProfile -Command "1..80 | ForEach-Object { if ($_ % 9 -eq 0) { 'row ' + $_ + ' has a needle in it' } else { 'row ' + $_ } }; Write-Output 'Needle at the end'; Start-Sleep -Seconds 600"]],
    }
  elseif benchmark.scenario == "focus-feedback" then
    view = require("core.focus_feedback_scene")()
    require("core.panes").place(function() return view end, {
      placement = "current", focus = true, reason = "perf-focus-feedback",
    })
  elseif benchmark.scenario:find("^project%-sidebar") then
    if benchmark.scenario == "project-sidebar-search" then core.title_bar.visible = false end
    view = require("core.sidebar_scene")(benchmark.scenario:match("^project%-sidebar%-(%a+)"))
    require("core.panes").place(function() return view end, {
      placement = "current", focus = true, reason = "perf-project-sidebar",
    })
  elseif benchmark.scenario:find("^git%-view") then
    local root = common.dirname(benchmark.fixture) .. PATHSEP .. "git-view-repo"
    local _, git_view = require("plugins.git_view").open_log({ path = root }, { focus = true })
    view = git_view
  elseif benchmark.scenario == "filetree-edit-repeat" then
    local root = common.dirname(benchmark.fixture) .. PATHSEP .. "editable-tree"
    view = require("plugins.filetree").new()
    view:change_directory(root)
    local folder_entry = assert(view:entry_for_line(2))
    assert(folder_entry.type == "dir")
    view:expand_folder(2, folder_entry, false)
    view:collapse_folder(2, folder_entry)
    assert(#view.buffer.lines == 425)
    require("core.panes").place(function() return view end, { placement = "current", focus = true })
    view:with_selection_state(function() view.buffer:set_selection(3, 1) end)
  else
    activate_view(view)
    set_position(view, benchmark.start_line)
  end
  benchmark.view = view
  if benchmark.scenario:find("^nag%-bar") then
    local message = "\"perf_benchmark.lua\" has unsaved changes. Quit anyway?"
    local options = {{text = "Yes", default_yes = true}, {text = "No", default_no = true}}
    if benchmark.scenario == "nag-bar-list" then
      message = {filetree_styled_nag_message = true, lines = {
        {{text = "File Tree will perform these filesystem operations:"}}, {},
        {{text = "MOVE", font = style.code_font, color = style.filetree_operation_move},
          {text = " src/old_name.lua -> src/new_name.lua", font = style.code_font}},
        {{text = "CREATE", font = style.code_font, color = style.filetree_operation_create},
          {text = " docs/notes.md", font = style.code_font}},
        {{text = "DELETE", font = style.code_font, color = style.filetree_operation_delete},
          {text = " build/cache.bin", font = style.code_font}},
      }}
      options = {{text = "Apply", default_yes = true}, {text = "Cancel", default_no = true}}
    elseif benchmark.scenario == "nag-bar-long" then
      -- More operations than the card can show, so the message scrolls.
      local lines = {{{text = "File Tree will perform these filesystem operations:"}}, {}}
      for i = 1, 60 do
        lines[#lines + 1] = {{text = "DELETE", font = style.code_font, color = style.filetree_operation_delete},
          {text = string.format(" file output/run_v1/checkpoint-%06d.safetensors", i), font = style.code_font}}
      end
      message = {filetree_styled_nag_message = true, lines = lines}
      options = {{text = "Apply", default_yes = true}, {text = "Cancel", default_no = true}}
    end
    core.nag_view:show("Render scene", message, options)
    if benchmark.scenario == "nag-bar-long" then
      -- Scrolled partway, so text lies beyond both edges.
      local scroll = core.nag_view.message_view.scroll
      scroll.y, scroll.to.y = 200 * SCALE, 200 * SCALE
    end
  end
  if benchmark.scenario:find("^autocomplete%-popup") then
    local autocomplete = require "plugins.autocomplete"
    local buffer = view.buffer
    view:with_selection_state(function() buffer:set_selection(benchmark.start_line, math.huge) end)
    command.perform "core:newline"
    for _, char in ipairs { "s", "e", "l", "f", ".", "v", "a" } do core.on_event("textinput", char) end
    local line, col = buffer:get_selection()
    local items = {
      { text = "values", info = "table", icon = "field", desc = "values: table\n\nCalculated rows, keyed by index." },
      { text = "value_count", info = "integer", icon = "property" },
      { text = "validate", info = "function(input)", icon = "method" },
      { text = "variant", info = "string", icon = "field" },
      { text = "VALUE_LIMIT", info = "constant", icon = "constant" },
    }
    autocomplete.add_provider("render-scene", function()
      return { query = "va", line = line, query_col = col - 2, items = items }
    end)
    -- The popup needs the Editor's laid-out size.
    core.add_thread(function()
      coroutine.yield(0.2)
      autocomplete.trigger()
    end)
  end
  if benchmark.scenario:find("^find%-bar") then
    command.perform(benchmark.scenario == "find-bar-replace" and "editor:replace" or "editor:find")
    for _, char in ipairs { "v", "a", "l", "u", "e" } do core.on_event("textinput", char) end
  end
  if benchmark.scenario:find("^prompt%-bar") then
    if benchmark.scenario ~= "prompt-bar" then
      local paths = { "fixtures/render-benchmark.lua", "fixtures/markdown-long-link.md",
        "fixtures/tabs/benchmark-tab-001.lua", "fixtures/tabs/benchmark-tab-002.lua" }
      core.global_prompt_bar:enter("Open File", {
        text = "fixtures/",
        suggest = function(text)
          local result = {}
          for _, path in ipairs(paths) do
            if path:find(text, 1, true) == 1 then result[#result + 1] = { text = path, info = "file" } end
          end
          return result
        end,
      })
    else
      command.perform "editor:go_to_line"
      for _, char in ipairs { "1", "7" } do core.on_event("textinput", char) end
    end
  end

  if benchmark.scenario:find("^fuzzy%-picker") then
    local query = ({ ["fuzzy-picker-text"] = "#value", ["fuzzy-picker-commands"] = ">editor",
      ["fuzzy-picker-projects"] = "@", ["fuzzy-picker-other-projects"] = "render-bench",
      ["fuzzy-picker-other-text"] = "#render-bench", ["fuzzy-picker-create"] = "./notes/new.md" })[benchmark.scenario]
      or "bench"
    if benchmark.scenario == "fuzzy-picker-projects" then
      -- The Project Sidebar's scene model, as the shell reports it.
      core.project_sidebar = require("core.sidebar_scene").model()
    elseif benchmark.scenario:find("^fuzzy%-picker%-other") then
      -- The ready Projects of the Sidebar's scene model answer File Search and Text Search. The shell carries their
      -- answers, so the scene answers each request here.
      core.project_sidebar = require("core.sidebar_scene").model()
      system.pane_request = function(_, path, text)
        local request = assert(load("return " .. text, "=request", "t", {}))()
        if request.action ~= "project_search" then return true end
        local rows = {}
        for _, label in ipairs { "src/bench_render.lua", "docs/benchmarks.md", "tools/bench.py" } do
          local first = label:find("bench", 1, true)
          rows[#rows + 1] = { label = label, abs_path = path .. "/" .. label, spans = { { first, first + 4 } } }
        end
        if request.mode == "text" then
          local text = "local render = require \"render-bench\""
          local first = text:find("render-bench", 1, true)
          for index, row in ipairs(rows) do
            row.line, row.col, row.text, row.exact = index * 12, first, text, true
            row.spans = { { first, first + 11 } }
          end
          local output = "PS> pi run render-bench"
          rows[#rows + 1] = { label = "PowerShell", line = 3, col = 11, text = output, spans = { { 12, 23 } },
            exact = true,
            terminal = { id = "scene", query = "render-bench", context = { first = 1, text = "\n\n" .. output },
              item = { name = "pwsh", terminal = { session = "scene", state = "running" } } } }
        end
        core.add_thread(function()
          require("core.pane_requests").perform(common.serialize({ action = "project_results", source = path,
            id = request.id, rows = rows, more = true }, { escape = true }))
        end)
        return true
      end
    end
    -- The picker needs the window's final layout.
    core.add_thread(function()
      coroutine.yield(0.2)
      local picker = require("plugins.fuzzy_searcher").open(query)
      local create = benchmark.scenario == "fuzzy-picker-create"
      if not create and benchmark.scenario ~= "fuzzy-picker-menu" then return end
      repeat coroutine.yield(0.05) until picker:selected_result() and not picker:search_running()
      if create then picker:confirm() else picker:show_result_menu(picker.selected) end
    end)
  end

  if benchmark.scenario:find("wrapped%-document", 1, false) then
    view:set_wrapping_enabled(true)
    linewrapping.update_textview_breaks(view)
  elseif benchmark.scenario == "markdown-file-drop" then
    assert(view.__markdown_live_attached, "Markdown Live Preview did not attach")
    core.on_event("dropbegin")
    -- Place the hover after the window reaches its final layout.
    core.add_thread(function()
      coroutine.yield(0.3)
      local x, y = view:get_line_screen_position(3, 10)
      core.on_event("dropmoved", x + 1, y + 1)
      local target = core.root_panel:get_external_drop_target()
      core.log_quiet("Benchmark drop hover: x=%.1f y=%.1f target=%s caret=%s", x + 1, y + 1,
        tostring(target and target.kind), tostring(target and target.caret ~= nil))
    end)
  elseif benchmark.scenario:find("^markdown%-footnotes") then
    assert(view.__markdown_live_attached, "Markdown Live Preview did not attach")
    view:set_wrapping_enabled(true)
    view.buffer:set_selection(#view.buffer.lines, 1)
    linewrapping.update_textview_breaks(view)
    if os.getenv("ANVIL_PERF_BENCHMARK_EDIT_NOTE") == "1" then
      view.active_window_has_focus = function() return true end
      core.add_thread(function()
        local footnotes = require "core.markdown.footnotes"
        local note
        repeat
          coroutine.yield(0.05)
          note = footnotes.notes_for_lines(view, 1, #view.buffer.lines)[1]
        until note
        local input = footnotes.begin_edit(view, note)
        input.active_window_has_focus = function() return true end
      end)
    end
  elseif benchmark.scenario == "markdown-selection" then
    assert(view.__markdown_live_attached, "Markdown Live Preview did not attach")
    view:set_wrapping_enabled(true)
    -- From inside the second list item to the end of the paragraph after the last heading.
    view.buffer:set_selection(28, 20, 4, 30)
    linewrapping.update_textview_breaks(view)
  elseif benchmark.scenario == "markdown-long-link-caret-repeat" then
    assert(view.__markdown_live_attached, "Markdown Live Preview did not attach")
    view:set_wrapping_enabled(true)
    view.buffer:set_selection(1, 1000)
    linewrapping.update_textview_breaks(view)
  elseif benchmark.mode == "video" then
    assert(view.__markdown_live_attached, "Markdown Live Preview did not attach")
    -- A private Win32 desktop cannot own foreground focus. Show the caret
    -- for this View without changing the user's desktop or input focus.
    view.active_window_has_focus = function() return true end
    view:set_wrapping_enabled(true)
    if benchmark.scenario == "markdown-task-overindent" then
      config.tab_type, config.indent_size = "soft", 4
      view.buffer:set_selection(2, 11)
    else
      view.buffer:set_selection(1, 1)
    end
    linewrapping.update_textview_breaks(view)
  elseif benchmark.scenario == "caret-repeat" then
    view:set_wrapping_enabled(false)
  elseif benchmark.scenario:find("specimen%-", 1, false) then
    view:set_wrapping_enabled(true)
    linewrapping.update_textview_breaks(view)
  end

  collectgarbage("collect")
  core.redraw = true
end

local function scenario_is_ready()
  if benchmark.scenario == "code-tour" then
    assert(not benchmark.view.error, benchmark.view.error)
    return benchmark.view:get_focus_view() ~= nil
  end
  if benchmark.workload then return benchmark.workload:setup_ready() end
  local view = benchmark.view
  if not view then return false end
  if benchmark.scenario:find("^fuzzy%-picker") then
    local picker = core.fuzzy_searcher_active_view
    if not (picker and picker.open_transition_complete and #picker.results > 0) then return false end
    if tostring(picker.status):find("…", 1, true) then return false end
  end
  if benchmark.scenario == "terminal-find" then
    if view.state ~= "running" then return false end
    if not view.find.visible then
      local capture = view.session:text_capture()
      if not (capture and capture.text:find("Needle at the end", 1, true)) then return false end
      command.perform("terminal:find")
      for _, char in ipairs { "n", "e", "e", "d", "l", "e" } do core.on_event("textinput", char) end
      return false
    end
    return view.find.delivered and not view.find.stale
  end
  if benchmark.scenario == "project-paths-dialog" then
    -- The Project Paths Dialog with an External, a Vendored and a missing Project Path.
    -- It opens after the Workspace restore, which replaces the Project Paths.
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local fixtures = common.dirname(benchmark.fixture)
    require("core.project_paths").configure_workspace {
      external = {
        { path = DATADIR .. PATHSEP .. "colors", label = "anvil-colors" },
        { path = fixtures .. PATHSEP .. "missing-sdk", label = "missing-sdk" },
      },
      vendored = { { path = fixtures .. PATHSEP .. "tabs", label = "tabs" } },
    }
    require("plugins.project_paths").open({ select = DATADIR .. PATHSEP .. "colors" })
    return false
  end
  if benchmark.scenario == "mcp-server-dialog" then
    if require("core.ui.dialog").current() then return true end
    -- The Machine server publishes Anvil's MCP server soon after Anvil starts.
    local state = require("core.control_runtime").status()
    if state == "unavailable" then return false end
    assert(state == "ready", state)
    config.transitions = false
    assert(command.perform("anvil:mcp_server"))
    return false
  end
  if benchmark.scenario:find("^ui%-gallery%-") then
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    -- A theme suffix, such as "-light", names the theme in the runner. An "-end" suffix scrolls to the page's end.
    local instance = require("plugins.ui_gallery").open(benchmark.scenario:match("^ui%-gallery%-(%a+)"))
    if benchmark.scenario:find("%-end$") then
      instance.page_scroll.scroll_to = math.huge
    end
    -- An "-open" suffix opens the Pickers page's first Select.
    if benchmark.scenario:find("%-open$") then
      instance:focus(instance.demo_select)
      instance.demo_select:open_list()
    end
    return false
  end
  if benchmark.scenario:find("^databases%-dialog") then
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local sql = require "plugins.sql_server"
    sql.load()
    if not sql.ready() then return false end
    if benchmark.scenario == "databases-dialog-empty" then
      require("plugins.sql_server.dialog").open()
      return false
    end
    local c = sql.connections[1] or sql.add_connection()
    sql.update(c.id, "name", "Development")
    sql.update(c.id, "server", "test-only.invalid")
    sql.update(c.id, "database", "Example")
    sql.update(c.id, "integrated", benchmark.scenario == "databases-dialog-windows")
    sql.update(c.id, "user", "reader")
    local open = require("plugins.sql_server.dialog").open()
    open.password:set_text("render-test-password")
    return false
  end
  if benchmark.scenario == "tabular-data-preview" then
    local Preview = require "plugins.tabular_data_preview"
    if view:extends(Preview) then return view.parse_status == "ready" end
    local buffer = core.open_buffer(common.dirname(benchmark.fixture) .. PATHSEP .. "table.csv")
    benchmark.view = Preview(buffer)
    require("core.panes").present(benchmark.view, { focus = true })
    return false
  end
  if benchmark.scenario == "sql-symbols" or benchmark.scenario == "sql-files" then
    -- Symbol Search lists columns and File Search lists objects. Each shows the selected row's definition.
    local picker = core.fuzzy_searcher_active_view
    if picker then
      for index, result in ipairs(picker.results) do
        if result.preview and not picker.picked_database_row then picker.selected, picker.picked_database_row = index, true end
      end
      return picker.preview_view ~= nil
    end
    local sql = require "plugins.sql_server"
    sql.load()
    if not sql.ready() then return false end
    local backend = require "plugins.sql_server.backend"
    backend.read_schema = function(_, done)
      done({ database = "Example", default_schema = "dbo", case_sensitive = false, objects = {
        { schema = "sales", name = "customers", kind = "table", columns = {
          { name = "id", type = "int", nullable = false }, { name = "name", type = "nvarchar(80)", nullable = false },
          { name = "city", type = "nvarchar(40)", nullable = true } } },
        { schema = "sales", name = "orders", kind = "table", columns = {
          { name = "customer_id", type = "int", nullable = false } } },
        { schema = "sales", name = "customer_names", kind = "view", columns = {
          { name = "customer_id", type = "int", nullable = false }, { name = "name", type = "nvarchar(80)", nullable = false } } },
        { schema = "sales", name = "list_customers", kind = "procedure", columns = {} },
      } })
      return { cancel = function() end }
    end
    backend.execute = function() error("SQL render scenes cannot execute SQL") end
    backend.read_definition = function(_, object, done)
      done({ source = "CREATE TABLE [sales].[" .. object.name .. "] (\n    [id] int NOT NULL,\n"
        .. "    [name] nvarchar(80) NOT NULL,\n    [city] nvarchar(40) NULL,\n"
        .. "    CONSTRAINT [PK_customers] PRIMARY KEY ([id])\n);" })
      return { cancel = function() end }
    end
    local c = sql.add_connection()
    sql.update(c.id, "server", "test-only.invalid")
    sql.update(c.id, "database", "Example")
    sql.connect(c.id)
    benchmark.view = sql.new_query(c.id)
    benchmark.view.buffer:text_input("SELECT * FROM sales.customers;")
    require("plugins.fuzzy_searcher").open(benchmark.scenario == "sql-files" and "cust" or "$customers")
    return false
  end
  if benchmark.scenario == "sql-results" or benchmark.scenario == "sql-results-edit"
      or benchmark.scenario == "sql-results-drag" then
    local ResultTabs = require "plugins.sql_server.result_tabs"
    if view:extends(ResultTabs) then
      if benchmark.scenario == "sql-results-drag" then
        -- The second result's Tab, dragged to the right edge of the results.
        if not view.tab_rects[3] then return false end
        if not view.drag then
          local x = view.position.x + view.size.x - 20 * SCALE
          local y = view.position.y + view.size.y / 2
          view.drag = { view = view.tabs[3], x = x, y = y }
          view.drag.target = view:drop_target(view.tabs[3], x, y)
        end
        return true
      end
      local host = view
      -- In sql-results, the pointer rests on the pin of the first result of the last run.
      if benchmark.scenario == "sql-results" then host.hovered, host.hovered_pin = 2, true end
      view = host:current()
      view:select_cell(2, 2, false)
      if benchmark.scenario == "sql-results-edit" and not view.cell_editor then
        -- A changed cell, a deleted row, and the cell editor with its value selected.
        view:apply_changes({ { row = view:source_row(1), column = 2, value = "Ada Lovelace" },
          { row = view:source_row(4), delete = true } })
        view.cell_editor = require("plugins.sql_server.cell_editor")(view, view:source_row(2), 2, 2, "Customer 2", true)
        -- The pointer rests on the Show Script button.
        for i, b in ipairs(view:footer_buttons()) do if b.id == "script" then view.footer_hover = i end end
      end
      return true
    end
    local model = { headers = { "id", "name", "city", "note" }, column_count = 4,
      column_kinds = { "number", "text", "text", "text" }, missing_label = "NULL", rows = {} }
    for i = 1, 100 do
      model.rows[i] = { cells = { tostring(i), "Customer " .. i, i % 3 == 0 and "Porto" or "Lisbon",
        i % 2 == 0 and "" or false },
        source_line1 = i, source_line2 = i }
    end
    model.distinct_values = require("plugins.tabular_data_preview.parser").distinct_values(model)
    local small = { headers = { "city", "customers" }, column_count = 2, column_kinds = { "text", "number" },
      missing_label = "NULL", rows = {
        { cells = { "Lisbon", "67" }, source_line1 = 1, source_line2 = 1 },
        { cells = { "Porto", "33" }, source_line1 = 2, source_line2 = 2 } } }
    small.distinct_values = require("plugins.tabular_data_preview.parser").distinct_values(small)
    -- A kept result of an earlier run, then the two results of the last run.
    local host = ResultTabs("Example SQL Server")
    local run = host:begin_run(nil, "Example SQL Server", function() end, false, "SELECT * FROM sales.customers;")
    host:complete(run, { results = { model }, affected_rows = {}, seconds = 0.0123 })
    run:set_kept(true)
    run = host:begin_run(nil, "Example SQL Server", function() end, false, "SELECT * FROM sales.customers;")
    host:complete(run, { results = { model, small }, affected_rows = {}, seconds = 0.0123 })
    run:toggle_filter_value(3, "Lisbon")
    benchmark.view = host
    require("core.panes").present(host, { focus = true })
    return false
  end
  if benchmark.scenario:find("^sql%-table%-design") then
    -- A fixed table design. The scene makes no connection and runs no SQL.
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local sql = require "plugins.sql_server"
    sql.load()
    if not sql.ready() then return false end
    local backend = require "plugins.sql_server.backend"
    backend.read_schema = function(_, done)
      done({ database = "Example", default_schema = "dbo", case_sensitive = false, objects = {
        { schema = "sales", name = "customers", kind = "table", columns = {
          { name = "id", type = "int", primary_key = true }, { name = "name", type = "nvarchar(80)" } } },
        { schema = "sales", name = "orders", kind = "table", columns = {} },
      } })
      return { cancel = function() end }
    end
    backend.execute = function() error("SQL render scenes cannot execute SQL") end
    local c = sql.add_connection()
    sql.update(c.id, "server", "test-only.invalid")
    sql.update(c.id, "database", "Example")
    sql.connect(c.id)
    local model = require "plugins.sql_server.table_design"
    local design = model.new_table("sales", "invoices")
    local function column(name, type, nullable, default)
      local item = { key = model.new_key(design), name = name, type = type, collation = "", nullable = nullable,
        default = default or "" }
      design.columns[#design.columns + 1] = item
      return item
    end
    local customer = column("customer_id", "int", false)
    column("issued_at", "datetime2(0)", false, "SYSUTCDATETIME()")
    column("total", "decimal(19,4)", false, "0")
    column("note", "nvarchar(400)", true)
    design.foreign_keys[1] = { key = model.new_key(design), name = "FK_invoices_customers", columns = { customer.key },
      ref_columns = { "id" }, ref_schema = "sales", ref_table = "customers", on_delete = "CASCADE", on_update = "NO ACTION" }
    design.checks[1] = { key = model.new_key(design), name = "CK_invoices_total", condition = "total >= 0" }
    local instance = require("plugins.sql_server.design_dialog").TableDesign(sql, c, design)
    instance:open(instance.nav)
    if benchmark.scenario == "sql-table-design-foreign" then instance:show_page("foreign") end
    instance.columns:select(3)
    return false
  end
  if benchmark.scenario == "update-dialog" then
    -- A fixed release offer. This scene makes no network request and cannot install anything.
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local updater = require "plugins.updater"
    config.plugins.updater.check_automatically = false
    updater.supported = function() return true end
    updater.install = function() error("The render scene cannot install updates") end
    updater.state, updater.message = "available", "Anvil 1.2.0 is available."
    updater.release = { version = "1.2.0", page = "https://github.com/dcostap/anvil-editor/releases/tag/v1.2.0" }
    updater.open()
    return false
  end
  if benchmark.scenario == "project-launcher" then
    -- The Project Launcher of an empty Project.
    local panes = require "core.panes"
    if panes.count() == 0 then return true end
    config.transitions = false
    for _, pane in ipairs(panes.ordered()) do panes.close(pane, { force = true }) end
    return false
  end
  if benchmark.scenario:find("^project%-board") then
    -- The Project Board with fixed sessions, replies and unmerged work. "-open" shows a Conversation beside the columns.
    -- The sessions are Views without a Terminal.
    if benchmark.board_open then return true end
    benchmark.board_open = true
    config.transitions = false
    local panes, View = require "core.panes", require "core.view"
    local board, now = require "plugins.project_board", os.time()
    for _, pane in ipairs(panes.ordered()) do panes.close(pane, { force = true }) end
    local Session = View:extend()
    function Session:get_name() return "\u{03C0} - " .. self.title .. " - garden" end
    function Session:get_cwd() return self.cwd or "D:\\Projects\\garden" end
    Session.reported_local_directory = Session.get_cwd
    function Session:get_activity() return now - 400 end
    function Session:record_project_path() return "D:\\Projects\\garden" end
    function Session:shell_machine() return nil end
    function Session:resume_deferred_session() end
    local opus, gpt = "Claude Opus 5.6", "GPT 6.3"
    local reply = "**Fixed.** The parser used `one_flag` for both quotes, so `it's` opened a string that never closed. "
      .. "Each quote now has its own state, and all 24 tests pass."
    local sessions = {
      {"Parser hangs on quotes", opus, "done", 2820, reply},
      {"Watering schedule", opus, "working", 415, nil, {"bash: make test FILTER=schedule", "edit: src/schedule.c", "read: docs/zones.md"}},
      {"Release the sensor firmware", opus, "blocked", 98, "Publish now, or wait for the next release?"},
      {"Greenhouse report export", gpt, "done", 79200, "Agreed. We leave the **moisture** column as an estimate for now, and revisit the editor later.", nil, true},
      {"Irrigation app: improve the zone list and its filters", opus, "working", 41, nil, {"bash: ./gradlew testDebugUnitTest"}, false, "android"},
      {"Offline mode", gpt, "done", 2419200, "I read the sync code and checked `ZoneStore`. **Two writes** can cross, so the last one wins.", nil, true, "android"},
      {"Pump outage recovery", gpt, "error", 518400, "The bridge did not answer after three tries.", nil, false, "pumps"},
      {"Missing readings in the export", gpt, "done", 691200, "## Result\nNo change as of today. **48 readings** are still open: 37 in the greenhouse and 11 outside.", nil, true, "pumps"},
      {"Supplier feedback", opus, "done", 86400, "Merged into `master` (`1c0e1029`), local, not pushed.", nil, true, "waiting"},
      {"Survey reminder", opus, "done", 86400, "Later.", nil, true, "waiting", 5400},
      {"Certificate renewal", gpt, "done", 86400, "Later.", nil, true, "waiting", 90000},
    }
    panes.tab_groups = {{id = "android", name = "Android", color = "green"}, {id = "pumps", name = "Pumps", color = "orange"},
      {id = "waiting", name = "Waiting on others", color = "purple", wake = {minute = 540, days = {2, 3, 4, 5, 6}}}}
    local records, times, real_time = {}, {seen = {}, snoozes = {}}, os.time
    require("core.pending_panes").times = function() return times end
    -- The seconds of a working session must not differ between two screenshots.
    os.time = function(value) return value and real_time(value) or now end
    for index, item in ipairs(sessions) do
      local view, id = Session(), "scene" .. index
      view.title, view.terminal_view, view.session_id, view.state = item[1], true, id, "running"
      view.agent_app, view.agent_model, view.agent_state = "pi", item[2], item[3]
      if index == 5 then view.cwd = "D:\\Projects\\garden-zones" end
      local pane = panes.place(function() return view end, {placement = "new", focus = false, reason = "benchmark"})
      pane = panes.pane_for_view(view) or pane
      pane.group.tab_group = item[8] or nil
      if item[9] then pane.group.snoozed, times.snoozes[id] = true, now + item[9] end
      if item[7] then times.seen[id] = now end
      records[index] = {id = id, state = "running", agent_state = item[3], agent_app = "pi", agent_model = item[2], agent_since = now - item[4],
        agent_message = item[3] == "blocked" and item[5] or item[1], agent_step = item[6] and item[6][1] or nil}
      board.replies[id] = {stamp = "scene", text = item[5], steps = item[6] or {}}
    end
    -- A new Pane goes before the older ones, so the first session goes first again.
    local groups = {}
    for i = #panes.groups, 1, -1 do groups[#groups + 1] = panes.groups[i] end
    if panes.ordered()[1].current_view.session_id ~= "scene1" then for i, group in ipairs(groups) do panes.groups[i] = group end end
    core.project_sidebar = {{path = require("core.machine_project").root_key(core.root_project().path), terminals = records}}
    board.read_git = function() end
    board.git = {main = "master", ahead = 10, behind = 0, items = {
      {name = "feature/zones", head = "a", ahead = 3, changes = 2, time = now - 7200, subject = "Filter zones by name", path = "D:/Projects/garden-zones"},
      {name = "perf/long-tables", head = "b", ahead = 12, changes = 0, time = now - 400000, subject = "Settle the scroll state before completion", path = "D:/Projects/garden-perf"},
      {name = "garden-try", detached = true, head = "c", ahead = 0, changes = 5, time = now - 900000, subject = "", path = "D:/Projects/garden-try"},
      {name = "fix/reconnect", head = "d", ahead = 1, changes = 0, time = now - 1200000, subject = "Finish a pending resume"},
      {name = "old-plan", head = "e", ahead = 4, changes = 0, time = now - 9000000, subject = "Plan", old = true}}}
    panes.show_launcher()
    if benchmark.scenario:find("open") then
      board.collect()
      board.open(board.cards[1])
      local conversation = board.panel.conversation
      conversation:receive({instance = "scene", active_turn = false, context = {tokens = 86000, window = 400000, percent = 21.5, auto = true},
        messages = {{id = "u1", role = "user", text = "Why does the parser hang on this file?"}, {id = "a1", role = "assistant", text = reply}}})
      conversation.loaded, conversation.model, conversation.thinking = true, {provider = "local", id = "claude-opus-5-6"}, "high"
      conversation.closed = true
    end
    return false
  end
  if benchmark.scenario == "keyboard-map" then
    -- The Keyboard Map on the Alt layer, where Alt Navigation chords show the keys that they type.
    local KeyboardMap = require "plugins.keyboard_map"
    if core.active_view and core.active_view:is(KeyboardMap) then return true end
    config.transitions = false
    command.perform("keyboard_map:open")
    core.active_view:show_key({ id = "j" }, 4)
    return false
  end
  if benchmark.scenario:find("^pi%-conversation") then
    -- Pi's Conversation with fixed messages. "-working" shows tools that run and a draft with the path of an image,
    -- "-commands" the command list, "-usage" the context details, "-edit" an answer that the user edits, and the other one an open
    -- run, a context that is nearly full, and a saved prompt that Tab completes. No scene has a Pi.
    if benchmark.conversation_open then return true end
    benchmark.conversation_open = true
    config.transitions = false
    local json = require "core.lsp.json"
    local working = benchmark.scenario:find("working") ~= nil
    local Conversation = require "plugins.pi_conversation.view"
    local view = Conversation {terminal = function() end, project = function() return "" end,
      client = function() return nil, "No Pi in this scene" end, cwd = function() return "D:\\Projects\\garden" end,
      shown = function() return false end, open_terminal = function() end,
      on_this_pc = function() return true end, add_box = function() end, remove_box = function() end}
    view.closed = true
    require("core.panes").place(function() return view end, {placement = "new", focus = true, reason = "benchmark"})
    local function call(name, arguments) return "\u{2192} " .. name .. " " .. json.encode(arguments) end
    view:receive({instance = "scene", active_turn = working, next_before = nil,
      context = {tokens = working and 86000 or 373000, window = 400000, percent = working and 21.5 or 93.2, auto = true,
        usage = {input = 1200, output = 48000, cache_read = 9400000, cache_write = 310000, cost = 0, cache_hit = 96.4},
        limits = {name = "Claude", session = 86, sessionResetAt = (os.time() + 11400) * 1000, weekly = 41, weeklyResetAt = (os.time() + 300000) * 1000}},
      background = working and {{id = "bg-1", title = "Full test run", elapsed_ms = 56000}} or nil,
      messages = {
        {id = "u1", role = "user", text = "Why does the parser hang on this file? Check `quotes.txt` too."},
        {id = "a1", role = "assistant", text = "I'll reproduce it first.\n" .. call("bash", {command = "make test FILTER=parser"}) .. "\n"
          .. call("read", {path = "D:\\Projects\\garden\\src\\parser.c"}), tool_call_ids = {"c1", "c2"}},
        {id = "r1", role = "toolResult", tool_name = "bash", tool_call_id = "c1", is_error = true, duration_ms = 12400,
          text = "parser: quotes.txt\n  expected 3 words, got 1\nFAIL 1 of 24"},
        {id = "r2", role = "toolResult", tool_name = "read", tool_call_id = "c2", text = "int parse(void);", duration_ms = 30},
        {id = "a2", role = "assistant", text = call("edit", {path = "src/parser.c", edits = {{oldText = "if (c == '\"') open = !open;",
          newText = "if (c == quote) quote = 0;\nelse if (!quote) quote = c;"}}}), tool_call_ids = {"c3"}},
        {id = "r3", role = "toolResult", tool_name = "edit", tool_call_id = "c3", text = "Edited src/parser.c", duration_ms = 20},
        {id = "a3", role = "assistant", text = "Fixed. The parser used **one flag** for both quotes, so `it's` opened a string that never closed.\n\n```c\nif (c == quote) quote = 0;\nelse if (!quote) quote = c;\n```\n\nAll 24 tests pass."},
        {id = "s1", role = "compaction_summary", tokens_before = 350000, text = "## Goal\nMake the parser accept each quote."},
        {id = "u2", role = "user", text = "Add a test for nested quotes."},
        {id = "a4", role = "assistant", text = call("bash", {command = "rg -n \"quotes\" tests/"}), tool_call_ids = {"c4"}},
        {id = "r4", role = "toolResult", tool_name = "bash", tool_call_id = "c4", text = "tests/parser.c:88: quotes", duration_ms = 90},
        {id = "a5", role = "assistant", text = call("bash", {command = "cd tests\nfor f in quotes nested empty; do\n  ./run.sh $f\ndone"}) .. "\n"
          .. call("read", {path = "tests/parser.c"}) .. "\n" .. call("grep", {pattern = "open_quote"}), tool_call_ids = {"c5", "c6", "c7"}},
        {id = "r6", role = "toolResult", tool_name = "read", tool_call_id = "c6", text = "int main", duration_ms = 40},
      }})
    view.loaded, view.model, view.thinking = true, {provider = "local", id = "claude-opus-5-6"}, "high"
    view.git, view.git_next, view.commands = {branch = "master", files = 3, added = 48, removed = 12}, math.huge, {
      {name = "mean", source = "prompt", text = "Get what I mean?"},
      {name = "review", source = "prompt", description = "Review the changes of this branch"},
      {name = "usage", source = "extension", description = "Show the usage of the account"}}
    if benchmark.scenario:find("commands") then
      view:on_text_input("/")
    elseif benchmark.scenario:find("usage") then
      view.setup = {models = {{provider = "local", id = "fast", name = "Fast"}}, compact_with_model = true}
      view:show_usage()
    elseif benchmark.scenario:find("edit") then
      view:edit_message("a3:0", function() return 1, 25 end)
      view:on_text_input("twice ")
    elseif working then
      view.phase, view.running = "running_tools", {c5 = {name = "bash"}, c7 = {name = "grep"}}
      view.files["D:\\shots\\quotes.png"] = {exists = true}
      view:on_text_input("Compare it with D:\\shots\\quotes.png and keep the **old** names.\nThen stop.")
    else
      view.open["a1:call:1:run"], view.open["a2:call:1"] = true, true
      view:on_text_input("Now the docs. Get w")
      view:changed()
    end
    return false
  end
  if benchmark.scenario == "external-agent-view" or benchmark.scenario == "project-chat" then
    -- An External Agent thread with fixed messages: a question with two lines, a Pi's question and its Markdown
    -- answer with a code block, a list and a long link that wraps, a late answer that quotes its question, a queued message, and a
    -- two-line draft. The scene reads no Machine.
    local external_agents = require "plugins.external_agents"
    if core.active_view and core.active_view:is(external_agents.View) then return true end
    config.transitions = false
    local project_chat = benchmark.scenario == "project-chat"
    local view = external_agents.open(project_chat and "Project Chat" or "agy")
    view.closed = true
    local now = os.time()
    if project_chat then
      local agent = {kind = "agent", name = "brave-otter", terminal = "example-terminal", instance = "example-conversation"}
      view:receive({seq = 3, cursor = 3, messages = {
        {seq = 1, request = "result1", time = now - 60, pi = true, from = agent,
          text = "The **Android build** passed. I tested pairing with a new Machine."},
        {seq = 2, time = now - 30, request = "question", reply_to = "result1", from = {kind = "user"}, to = agent,
          text = "What about reconnect?"},
        {seq = 3, time = now, request = "result2", reply_to = "question", pi = true, from = agent,
          text = "Reconnect works after locking the phone."},
      }})
      view:set_recipient(view.messages[1].profile)
      view:reply_to(view.messages[3])
      view.field:on_text("Did the draft survive?")
      return false
    end
    view:receive({ listening = true, read = 5, cursor = 6, seq = 6, messages = {
      { seq = 1, time = now - 600, from = { kind = "user", machine = "Laptop" }, request = "u1",
        text = "Check why the parser tests fail on Windows." },
      { seq = 2, time = now - 590, from = { kind = "user", machine = "Laptop" }, request = "u2",
        text = "They passed yesterday." },
      { seq = 3, time = now - 540, from = { kind = "agent", name = "brave-otter" }, request = "r1",
        text = "Which fixture compares the paths?" },
      { seq = 4, time = now - 500, from = { kind = "self" }, reply_to = "r1",
        text = "The **path test** builds its expected value with a slash:\n\n```lua\nlocal expected = root .. \"/src/main.c\"\n```\n\n- Use `PATHSEP` instead.\n- Run *both* suites after the fix.\n\nSee https://example.com/a-very-long-link-without-spaces-that-must-wrap-inside-the-word" },
      { seq = 5, time = now - 60, from = { kind = "self" }, reply_to = "u2", text = "Fixed. The suite is **green** again." },
      { seq = 6, time = now - 20, from = { kind = "user", machine = "Laptop" }, request = "u3",
        text = "Also check the release build." },
    } })
    view.field:on_text("And the installer.")
    view.field:on_text("\n")
    view.field:on_text("Then stop.")
    return false
  end
  if benchmark.scenario:find("^tab%-group%-dialog") then
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local group = assert(require("core.tab_groups").create {name = "Daily", color = "green",
      wake = {minute = 540, days = {2, 3, 4, 5, 6}},
      prompt = "Check the overnight builds and fix what broke.\nReport only what needs my decision."})
    require("core.tab_group_dialog").open(group.id)
    return false
  end
  if benchmark.scenario == "file-types-dialog" then
    -- The File Types Dialog with checked, clear and Another Anvil rows. The rows are fixed, so the scene
    -- does not read or change this machine's registry.
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    local file_types = require "plugins.file_types"
    local checked = { Markdown = true, Text = true, JSON = true, Lua = true, C = true }
    file_types.types = function()
      local rows = {}
      for _, file_type in ipairs(config.plugins.file_types.types) do
        rows[#rows + 1] = { name = file_type.name, extensions = file_type.extensions,
          checked = checked[file_type.name] == true, other = file_type.name == "YAML" }
      end
      return rows
    end
    file_types.open()
    return false
  end
  if benchmark.scenario == "machines-dialog" or benchmark.scenario == "machines-dialog-others"
      or benchmark.scenario == "machines-dialog-invites" then
    -- The Machines Dialog with fixed rows. The scene connects to no server and does not run Tailscale.
    if require("core.ui.dialog").current() then return true end
    config.transitions = false
    require("core.machine_access").run = function(_, on_done) on_done(nil, "missing") end
    local open = require("core.machine_dialog").open()
    open.owner:close()
    local function closed() end
    open.owner = { state = "ready", request = closed, close = closed }
    -- The one-second countdown must not change between the three static captures.
    local code = { code = "482913", level = "full", made = os.time(), pin = string.rep("ab", 32) }
    open.active_code = function() code.expires = system.get_time() + 271.5; return code end
    open.device_list:set_rows({
      { id = "a", name = "2412DPC0AG", level = "view", paired = os.time() - 86400 },
      { id = "b", name = "PC-035", level = "full", paired = os.time() - 3 * 86400 },
    })
    open.clients = { a = { state = "ready", close = closed }, b = { state = "waiting", error = "Offline", close = closed } }
    open.machine_list:set_rows({
      { machine = "a", host = "pc-035.tailf9fe20.ts.net", port = 7690 },
      { machine = "b", host = "laptop.tailf9fe20.ts.net", port = 7690 },
    })
    if benchmark.scenario == "machines-dialog-invites" then
      open.session_list:set_rows({ { id = "c", name = "PEDRO-PC", level = "guest", temporary = true } })
      open.invite_field:set_text("anvil:pc-035.tailf9fe20.ts.net/" .. string.rep("q6", 16))
      open.update_invites = function(self, _, found) getmetatable(self).update_invites(self, 3571.5, found) end
      open.invite, open.invite_left = { text = "", made = 0 }, system.get_time() + 3571.5
    end
    open:show_page(benchmark.scenario == "machines-dialog-others" and "others"
      or benchmark.scenario == "machines-dialog-invites" and "invites" or "this")
    open.access = { state = "on", address = "desktop-toros8f.tailf9fe20.ts.net:7690" }
    open:update_buttons()
    return false
  end
  if benchmark.scenario == "context-menu-markdown" then
    -- The Markdown Context Menu at a caret, with its Insert submenu open.
    local context_menu = require "core.context_menu"
    if context_menu.is_open() then return true end
    config.transitions = false
    local x, y = view.position.x + 420 * SCALE, view.position.y + 205 * SCALE
    context_menu.open(x, y, view:context_menu(x, y))
    context_menu.choose("Insert")
    return false
  end
  if benchmark.scenario == "context-menu-query" then
    -- The Markdown Context Menu filtered by a typed query, which also finds submenu items.
    local context_menu = require "core.context_menu"
    if context_menu.is_open() then return true end
    config.transitions = false
    local x, y = view.position.x + 420 * SCALE, view.position.y + 205 * SCALE
    context_menu.open(x, y, view:context_menu(x, y))
    for char in ("tab"):gmatch(".") do core.on_event("textinput", char) end
    return false
  end
  if benchmark.scenario:find("^git%-view") then
    -- The log and the selected commit's changed files load from Git in the background.
    local tab = view.model:log_tab()
    if tab.loading or #tab.commits == 0 then return false end
    local commit = view.model:selected_log_revision()
    return commit ~= nil and commit.changed_files_loaded == true
  end
  if benchmark.scenario == "find-bar-hover" then
    local layout = view:get_local_find_layout()
    if not layout then return false end
    if view:get_local_find_tooltip() then return true end
    local toggle = layout.toggles[#layout.toggles]
    core.root_panel:on_mouse_moved(toggle.x + toggle.w / 2, toggle.y + toggle.h / 2, 0, 0)
    return false
  end
  if not view.buffer then return true end
  if benchmark.scenario == "filetree-edit-repeat" then
    -- Workspace restore can refresh the File Tree during startup.
    local folder = assert(view:entry_for_line(2))
    if not folder.meta.draft then
      view:expand_folder(2, folder, false)
      view:collapse_folder(2, folder)
      view:with_selection_state(function() view.buffer:set_selection(3, 1) end)
      folder = assert(view:entry_for_line(2))
    end
    assert(#view:collect_rows(true) == 2225, "File Tree must retain its collapsed children")
    benchmark.filetree_draft = folder.meta.draft
    -- Fast frames must not finish measurement before metadata arrives.
    local git = require("plugins.file_git_status"):state_for(view.current_dir, true)
    if not git or not git.has_published then return false end
    local _, pending = require("plugins.folder_counts").get(
      folder.abs, folder.cached_info.modified, config.plugins.filetree.show_hidden)
    if pending then return false end
  end
  if view.__markdown_live_attached then
    local markdown_model = require "core.markdown.model"
    local instance = markdown_model.peek(view.buffer)
    if not (instance and instance.status == "ready"
      and instance.published_revision == view.buffer.text_revision)
    then
      return false
    end
  end
  return view.__async_wrap_reconstruction == nil
end

local function perform_action()
  if benchmark.workload then
    if benchmark.phase == "measure" then
      local index = benchmark.workload.completed + 1
      local frame_stats = core.perf_frame_stats
      if frame_stats and benchmark.details_file ~= "" then
        local dispatch_stats = {}
        for key, value in pairs(frame_stats) do
          dispatch_stats[key] = type(value) == "number" and 0 or value
        end
        core.perf_frame_stats = dispatch_stats
        benchmark.pending_action_details = dispatch_stats
      end
      benchmark.action_blocking_calls = blocking_calls.count()
      benchmark.actions:start(benchmark.workload:action_name(index), function()
        benchmark.workload:dispatch(index)
        benchmark.view = benchmark.workload.view
      end, function() return benchmark.workload:action_ready() end,
        benchmark.workload.action_visible and function() return benchmark.workload:action_visible() end,
        benchmark.workload.action_drawn and function() return benchmark.workload:action_drawn() end)
      core.perf_frame_stats = frame_stats
      benchmark.pending_action_ms = benchmark.actions.pending.dispatch_ms
      benchmark.action_count = index
    end
    if benchmark.phase ~= "measure" or not benchmark.normal_cadence then core.redraw = true end
    return
  end
  local view = benchmark.view or active_textview()
  if not view then return end
  local started = system.get_time()
  if benchmark.scenario == "filetree-edit-repeat" then
    assert(core.active_view == view, "File Tree must receive the edit")
    assert(view:entry_for_line(2).meta.draft == benchmark.filetree_draft,
      "File Tree lost its collapsed children")
    local line = view:with_selection_state(function() return view.buffer:get_selection() end)
    assert(line == 3, "File Tree caret left the edited row")
    if benchmark.action_count % 2 == 0 then
      core.on_event("textinput", "x")
    else
      assert(command.perform("core:backspace"))
    end
    benchmark.action_count = benchmark.action_count + 1
  elseif benchmark.scenario == "wrapped-document-scroll"
      or benchmark.scenario == "specimen-scroll"
  then
    local line = benchmark.start_line + benchmark.action_count * benchmark.scroll_lines
    if line > #view.buffer.lines then line = benchmark.start_line end
    set_position(view, line)
    benchmark.action_count = benchmark.action_count + 1
  elseif benchmark.scenario == "image-zoom" then
    -- Zoom from fit to the largest scale and back in 120 frames, at a point that moves across the image.
    local image_view = require("core.image_overlay").get_view()
    local phase = benchmark.action_count % 120 / 60
    if phase > 1 then phase = 2 - phase end
    local fit, max = image_view:get_fit_scale(), image_view:get_max_scale()
    local bx, by, bw, bh = image_view:get_box()
    image_view:set_zoom(fit * (max / fit) ^ phase,
      image_view.position.x + bx + bw * (0.25 + 0.5 * phase), image_view.position.y + by + bh * 0.4)
    benchmark.action_count = benchmark.action_count + 1
  elseif benchmark.scenario == "specimen-soak" then
    local span = math.max(1, #view.buffer.lines - benchmark.start_line)
    local offset = benchmark.action_count % (span * 2)
    if offset > span then offset = span * 2 - offset end
    set_position(view, benchmark.start_line + offset)
    benchmark.action_count = benchmark.action_count + 1
  elseif benchmark.scenario == "caret-repeat"
      or benchmark.scenario == "markdown-long-link-caret-repeat"
      or benchmark.scenario == "specimen-caret-repeat"
  then
    if benchmark.scenario == "markdown-long-link-caret-repeat" then
      local line = view.buffer:get_selection()
      if line ~= 1 then view.buffer:set_selection(1, 1000) end
    end
    if not command.perform("core:move_to_next_line") then
      error("text:move-to-next-line was unavailable")
    end
    benchmark.action_count = benchmark.action_count + 1
  end
  benchmark.pending_action_ms = (system.get_time() - started) * 1000
  core.redraw = true
end

local function metric_row(snapshot)
  local renderer_stats = renderer.get_last_frame_stats and renderer.get_last_frame_stats() or {}
  local row = {
    completion_ms = (system.get_time() - benchmark.measure_start) * 1000,
    action_ms = benchmark.pending_action_ms,
    lua_heap_kib = collectgarbage("count"),
    gc_atomic_steps = select(2, (snapshot.gc_atomic_phase or ""):gsub("[^+]+", "")),
    action_id = benchmark.actions and benchmark.actions.sequence or 0,
    action_age_ms = benchmark.actions and benchmark.actions.pending
      and (system.get_time() - benchmark.actions.pending.started) * 1000 or 0,
  }
  benchmark.pending_action_ms = 0
  for _, key in ipairs({
    "event_ms", "update_ms", "pre_draw_ms", "draw_emit_ms", "renderer_end_ms",
    "frame_ms", "present_ms", "core_step_ms", "total_ms", "sleep_actual_ms", "draw_calls",
    "quad_instances", "run_threads_ms", "gc_ms",
    "textview_line_packet_builds", "textview_line_packet_build_ms",
    "textview_line_packet_hits", "textview_line_packet_misses",
    "rootpanel_initial_layout_ms", "textview_body_ms", "textview_gutter_ms",
  }) do
    row[key] = tonumber(snapshot[key]) or 0
  end
  for _, key in ipairs({
    "texture_batch_breaks", "quad_batches", "unique_batch_srvs",
    "repeated_batch_srvs", "rencache_commands", "rencache_text_commands",
    "rencache_command_bytes", "display_packet_replays",
    "display_packet_commands_replayed", "display_packet_frame_bytes_copied",
    "display_packet_replay_ms", "text_render_calls", "text_render_glyphs",
    "text_render_hb_shape_ms", "text_width_calls", "text_width_bytes",
    "text_render_shaped_cache_hits", "text_render_shaped_cache_misses", "texture_uploads",
    "texture_upload_bytes", "text_render_hb_shapes",
    "rencache_command_replay_ms", "d3d11_glyph_push_ms",
    "text_render_glyph_bitmap_cache_misses", "text_render_glyph_bitmap_cache_miss_ms",
  }) do
    row[key] = tonumber(renderer_stats[key]) or 0
  end
  return row
end

local function scroll_value_is_settled(value, target)
  return math.abs((value or 0) - (target or 0)) < SCROLL_SETTLE_EPSILON
end

local function scroll_is_settled()
  local view = benchmark.view
  local scroll = view and view.scroll
  if not scroll then return true end
  local target = scroll.to or {}
  return scroll_value_is_settled(scroll.x, target.x)
    and scroll_value_is_settled(scroll.y, target.y)
end

-- Debounced decorations settle in time, not frames, so captures also get a
-- wall-clock allowance before a settle failure is reported.
local CAPTURE_DECORATION_TIMEOUT = 10

local function decorations_are_settled()
  -- Legacy scenes also draw file captions, including inactive tabs.
  if not require("core.perf_workloads").buffers_ready(core.buffers) then return false end
  local workload = benchmark.workload
  return not (workload and workload.capture_ready) or workload:capture_ready()
end

local function capture_is_ready()
  return scroll_is_settled() and decorations_are_settled()
end

local function capture_settle_expired(count, deadline)
  return count >= benchmark.state_settle_max_frames and system.get_time() >= deadline
end

local function begin_state_settle()
  stop_blocking_calls()
  -- The measurement has ended. Animations jump to their end, so the captures show one settled frame.
  if benchmark.screenshot_file ~= "" then config.transitions = false end
  benchmark.state_settle_count = 0
  benchmark.state_settle_scroll_frames = 0
  benchmark.state_settle_deadline = system.get_time() + CAPTURE_DECORATION_TIMEOUT
  set_phase("state_settle", "state_settle_started")
  core.redraw = true
end

local function finish_success()
  if benchmark.finished then return end
  benchmark.finished = true
  benchmark.measure_end = benchmark.measure_end or system.get_time()
  local elapsed = math.max(0.000001, benchmark.measure_end - benchmark.measure_start)
  local renderer_stats = renderer.get_last_frame_stats and renderer.get_last_frame_stats() or {}
  local selection_line, selection_col = 0, 0
  if benchmark.view and benchmark.view.buffer then
    selection_line, selection_col = benchmark.view.buffer:get_selection()
  end
  local metrics_ok, metrics_err = write_metrics()
  local actions_ok, actions_err = write_actions()
  local details_ok, details_err = write_details()
  local calls_ok, calls_err = write_blocking_calls()
  if not calls_ok then metrics_ok, metrics_err = nil, calls_err end
  if not details_ok then metrics_ok, metrics_err = nil, details_err end
  if not actions_ok then metrics_ok, metrics_err = nil, actions_err end
  local fields = {
    done = metrics_ok and 1 or 0,
    error = metrics_ok and "" or tostring(metrics_err),
    scenario = benchmark.scenario,
    mode = benchmark.mode,
    warmup_frames = benchmark.warmup_count,
    measured_frames = benchmark.measure_count,
    state_settle_frames = benchmark.state_settle_count,
    state_settle_max_frames = benchmark.state_settle_max_frames,
    elapsed_ms = string.format("%.6f", elapsed * 1000),
    clock_origin_seconds = string.format("%.9f", benchmark.started_at),
    measurement_origin_seconds = string.format("%.9f", benchmark.measure_start),
    active_fps = string.format("%.6f", benchmark.measure_count / elapsed),
    action_count = benchmark.action_count,
    renderer_path = renderer_stats.path or "unknown",
    sync_interval = renderer_stats.sync_interval or 0,
    target_fps = config.fps,
    scale = SCALE,
    window_width = benchmark.window_width,
    window_height = benchmark.window_height,
    screenshot = benchmark.screenshot_file,
    capture_frames = benchmark.capture_index,
    metrics_file = benchmark.metrics_file,
    lifecycle_file = benchmark.lifecycle_file,
    heartbeat_file = benchmark.heartbeat_file,
    buffer_lines = benchmark.view and benchmark.view.buffer and #benchmark.view.buffer.lines or 0,
    wrapped_rows = benchmark.view and benchmark.view.buffer
      and linewrapping.get_total_wrapped_lines(benchmark.view) or 0,
    text_revision = benchmark.view and benchmark.view.buffer
      and benchmark.view.buffer.text_revision or 0,
    selection_line = selection_line,
    selection_col = selection_col,
    scroll_x = benchmark.view and benchmark.view.scroll and benchmark.view.scroll.x or 0,
    scroll_y = benchmark.view and benchmark.view.scroll and benchmark.view.scroll.y or 0,
    scroll_to_x = benchmark.view and benchmark.view.scroll and benchmark.view.scroll.to
      and benchmark.view.scroll.to.x or 0,
    scroll_to_y = benchmark.view and benchmark.view.scroll and benchmark.view.scroll.to
      and benchmark.view.scroll.to.y or 0,
  }
  if benchmark.workload then
    for key, value in pairs(benchmark.workload:state()) do fields[key] = value end
  end
  if benchmark.mode == "video" then fields.video_reproduced = benchmark.video_reproduced == true end
  local result_ok, result_err = write_result(fields)
  if not result_ok then
    core.log_quiet("Performance benchmark result write failed: %s", tostring(result_err))
  end
  -- The harness can end the process tree at this phase, so every file is written first.
  set_phase("finished", "completed")
  core.log_quiet(
    "Performance benchmark complete: scenario=%s frames=%d fps=%.1f",
    benchmark.scenario, benchmark.measure_count, benchmark.measure_count / elapsed
  )
  core.add_thread(function()
    coroutine.yield()
    core.quit(true)
  end)
end

local function fail(err)
  if benchmark.finished then return end
  benchmark.finished = true
  if benchmark.profile then pcall(benchmark.profile.stop, benchmark.profile) end
  write_actions()
  write_metrics()
  write_blocking_calls()
  write_result {
    done = 0,
    scenario = benchmark.scenario,
    mode = benchmark.mode,
    error = tostring(err),
  }
  set_phase("failed", "failed")
  core.log_quiet("Performance benchmark failed: %s", tostring(err))
  core.add_thread(function()
    coroutine.yield()
    core.quit(true, 1)
  end)
end

-- Video scenarios that open a second note and capture its first frames.
local OPEN_SCENARIOS = { ["markdown-open"] = true, ["markdown-open-long"] = true }

local function record_video()
  assert(benchmark.video_dir ~= "", "video output directory is required")
  local view = assert(benchmark.view)
  local model = require "core.markdown.model"
  local renwindow = require "renwindow"
  local frame_count = 0
  local rows = { "frame,stage,semantic_status,sentinel_y,task_indent,view_width,callout_rows,callout_heights,blank_height,provenance,blank_render" }
  local software = os.getenv("ANVIL_RENDERER") == "software"
  local pending_y, ready_y

  local function capture(stage)
    local capture_started = system.get_time()
    frame_count = frame_count + 1
    local path = benchmark.video_dir .. PATHSEP .. string.format("frame-%04d.png", frame_count)
    if not software then
      local ok, err = renwindow.request_frame_capture(core.window, path)
      assert(ok, err)
    end
    local before = benchmark.video_draws or 0
    core.redraw = true
    repeat
      heartbeat(false)
      coroutine.yield()
    until (benchmark.video_draws or 0) > before
    if software then
      local ok, err = renwindow.request_frame_capture(core.window, path)
      assert(ok, err)
    end
    assert(system.get_file_info(path), "video frame was not saved: " .. path)
    if OPEN_SCENARIOS[benchmark.scenario] then
      core.log_quiet("Markdown open video: frame %d %s took %.1fms",
        frame_count, stage, (system.get_time() - capture_started) * 1000)
    end
    local status = model.peek(view.buffer).status
    local line = #view.buffer.lines
    local row = view.wrapped_line_to_idx and view.wrapped_line_to_idx[line] or line
    local y = view:get_visual_row_y_offset(row)
    local indent = view.buffer.lines[2]:match("^( *)")
    local callout_rows, callout_heights, blank_height, provenance, blank_render = 0, "", 0, "", ""
    if OPEN_SCENARIOS[benchmark.scenario] then
      provenance = (view:get_line_render(1) or {}).markdown_provenance or "raw"
    end
    if benchmark.scenario == "markdown-callout-shift" then
      local callout_line = stage == "before" and 1 or 2
      callout_rows = view:get_visual_row_count_for_line(callout_line)
      local first = view.wrapped_line_to_idx and view.wrapped_line_to_idx[callout_line]
        or callout_line
      local heights = {}
      for index = 0, callout_rows - 1 do
        heights[#heights + 1] = view:get_visual_row_height(first + index)
      end
      callout_heights = table.concat(heights, ":")
      local blank_line = callout_line + 1
      local blank_row = view.wrapped_line_to_idx and view.wrapped_line_to_idx[blank_line]
        or blank_line
      blank_height = view:get_visual_row_height(blank_row)
      provenance = (view:get_line_render(callout_line) or {}).markdown_provenance or ""
      local render = view:get_line_render(blank_line)
      blank_render = render and string.format("%s:%s",
        tostring(render.markdown_provenance), tostring(render.text_row_height)) or "raw"
    end
    rows[#rows + 1] = string.format("%d,%s,%s,%.6f,%d,%.2f,%d,%s,%d,%s,%s",
      frame_count, stage, status, y, #indent, view.size.x, callout_rows,
      callout_heights, blank_height, provenance, blank_render)
    if stage == "after-edit" and status == "pending" then pending_y = y end
    if stage == "published" and status == "ready" then ready_y = y end
    benchmark.measure_count = frame_count
  end

  if benchmark.scenario == "markdown-table-tour" then
    -- A fixed walk through Interactive Table Editing for visual review. It
    -- captures each stage without asserting pixels.
    local function settle_semantics()
      local deadline = system.get_time() + 5
      repeat
        heartbeat(false)
        coroutine.yield()
      until model.peek(view.buffer).status == "ready" or system.get_time() > deadline
      linewrapping.complete_async_reconstruction(view)
    end
    local function hover_fragment(line, predicate)
      local render = view:get_line_render(line)
      for _, fragment in ipairs(render and render.fragments or {}) do
        if predicate(fragment) then
          local line_x, line_y = view:get_line_screen_position(line)
          local width = fragment.hit_width or fragment.width or 0
          local height = fragment.widget and fragment.widget.height
            or render.table_row_height or view:get_line_height()
          local top = line_y + (render.first_row_content_y_offset or 0)
          view:on_mouse_moved(line_x + (fragment.layout_x or 0) + width / 2,
            top + (fragment.draw_y_offset or 0) + height / 2, 0, 0)
          return true
        end
      end
      return false
    end
    local function find_line(pattern)
      for line, text in ipairs(view.buffer.lines) do
        if text:find(pattern) then return line end
      end
      error("table tour line not found: " .. pattern)
    end
    for _ = 1, 3 do capture("idle") end
    do
      -- Extend a bottom-up cell drag through the header. Capture the first
      -- frames on each side of the partial-to-complete selection boundary.
      local function cell_center(line, column)
        local render = assert(view:get_line_render(line))
        for _, fragment in ipairs(render.fragments or {}) do
          if fragment.table_cell and fragment.table_column == column then
            local x, y = view:get_line_screen_position(line)
            return x + fragment.layout_x + fragment.width / 2,
              y + (render.first_row_content_y_offset or 0)
                + (render.table_content_height or render.table_row_height) / 2
          end
        end
        error("table tour cell not found")
      end
      local header, last = find_line("Task"), find_line("Ship")
      local start_x, start_y = cell_center(last, 4)
      local x, y = cell_center(header + 2, 1)
      assert(command.perform("core:set_cursor", start_x, start_y))
      view:on_mouse_moved(x, y, x - start_x, y - start_y)
      for _ = 1, 3 do capture("drag-selected-body") end
      local _, separator_y = view:get_line_screen_position(header + 1)
      local separator_height = view:get_position_visual_row_height(header + 1, 1)
      view:on_mouse_moved(x, separator_y + separator_height / 2, 0, 0)
      for _ = 1, 3 do capture("drag-across-table-separator") end
      local header_x, header_y = cell_center(header, 1)
      view:on_mouse_moved(header_x, header_y, header_x - x, header_y - y)
      for _ = 1, 5 do capture("drag-selected-table") end
      view:on_mouse_released("left", header_x, header_y)
      for _ = 1, 3 do capture("released-selected-table") end
    end
    local body = find_line("Write the parser")
    view.buffer:set_selection(body, view.buffer.lines[body]:find("parser") + 6)
    for _ = 1, 3 do capture("active-cell") end
    view:on_text_input(" fast")
    capture("typed")
    settle_semantics()
    for _ = 1, 2 do capture("typed-settled") end
    command.perform("markdown:table_next_cell")
    settle_semantics()
    for _ = 1, 2 do capture("next-cell") end
    hover_fragment(find_line("Draw the grid"), function(fragment)
      return fragment.table_handle == "row"
    end)
    for _ = 1, 2 do capture("hover-row-handle") end
    do
      -- Drag the hovered row handle below "Ship" and capture mid-drag.
      local from = find_line("Draw the grid")
      local render = view:get_line_render(from)
      for _, fragment in ipairs(render and render.fragments or {}) do
        if fragment.table_handle == "row" then
          local line_x, line_y = view:get_line_screen_position(from)
          local x = line_x + fragment.layout_x + fragment.hit_width / 2
          local y = line_y + fragment.widget.height / 2
          view:on_mouse_pressed("left", x, y, 1)
          local _, target_y = view:get_line_screen_position(find_line("Ship"))
          view:on_mouse_moved(x, target_y + 4, 0, 0)
          for _ = 1, 2 do capture("dragging-row") end
          view:on_mouse_released("left", x, target_y + 4)
          break
        end
      end
    end
    settle_semantics()
    for _ = 1, 2 do capture("dropped-row") end
    hover_fragment(find_line("Task"), function(fragment)
      return fragment.table_handle == "column" and fragment.table_handle_index == 3
    end)
    for _ = 1, 2 do capture("hover-column-handle") end
    do
      -- Carry the hovered column handle one column right, capture it, and
      -- bring it back so the drop leaves the table unchanged.
      local header = find_line("Task")
      local render = view:get_line_render(header)
      for _, fragment in ipairs(render and render.fragments or {}) do
        if fragment.table_handle == "column" and fragment.table_handle_index == 3 then
          local line_x, line_y = view:get_line_screen_position(header)
          local x = line_x + fragment.layout_x + fragment.hit_width / 2
          local y = line_y + render.first_row_content_y_offset + fragment.draw_y_offset
            + fragment.widget.height / 2
          view:on_mouse_pressed("left", x, y, 1)
          view:on_mouse_moved(x + fragment.hit_width * 0.8, y, 0, 0)
          for _ = 1, 2 do capture("dragging-column") end
          view:on_mouse_moved(x, y, 0, 0)
          view:on_mouse_released("left", x, y)
          break
        end
      end
    end
    do
      -- A rectangle of Table Cell Selections from "Owner" to "Status" over
      -- two body rows, then a whole column through its handle.
      local markdown_tables = require "core.markdown.tables"
      local first, second = find_line("Draw the grid"), find_line("Ship")
      markdown_tables.select_rectangle(
        view, first, view.buffer.lines[first]:find("Bo"),
        second, view.buffer.lines[second]:find("todo") + 1
      )
      settle_semantics()
      for _ = 1, 2 do capture("selected-cells") end
      markdown_tables.select_column(view, first, 4)
      settle_semantics()
      for _ = 1, 2 do capture("selected-column") end
      markdown_tables.select_row(view, first)
      settle_semantics()
      for _ = 1, 2 do capture("selected-row") end
      hover_fragment(first, function(fragment)
        return fragment.table_insert == "below" and fragment.layout_x
          and fragment.layout_x < 20
      end)
      for _ = 1, 2 do capture("hover-insert-button") end
    end
    view.buffer:set_selection(find_line("Task") + 2, 3)
    local last = find_line("Ship")
    view.buffer:set_selection(last, view.buffer.lines[last]:find("Ship") + 1)
    command.perform("markdown:table_cell_below")
    settle_semantics()
    for _ = 1, 2 do capture("appended-row") end
    view.buffer:set_selection(find_line("Text after"), 1)
    settle_semantics()
    for _ = 1, 2 do capture("final") end
    local after = find_line("Text after")
    view.buffer:set_selection(after, #view.buffer.lines[after])
    command.perform("markdown:insert_table")
    settle_semantics()
    for _ = 1, 2 do capture("inserted-table") end
    view:on_text_input("Item")
    command.perform("markdown:table_next_cell")
    view:on_text_input("Qty")
    command.perform("markdown:table_cell_below")
    view:on_text_input("3")
    settle_semantics()
    for _ = 1, 2 do capture("filled-table") end
    -- A table wider than the editor scrolls inside its own frame.
    local wide = find_line("Nelec 2026")
    view.buffer:set_selection(wide, view.buffer.lines[wide]:find("Nelec") + 1)
    view:scroll_to_make_visible(wide, view.buffer.lines[wide]:find("Nelec") + 1, true)
    settle_semantics()
    for _ = 1, 2 do capture("wide-table") end
    local comment = view.buffer.lines[wide]:find("revisar") + 2
    view.buffer:set_selection(wide, comment)
    view:scroll_to_make_visible(wide, comment, true)
    for _ = 1, 6 do capture("wide-revealed") end
    do
      local last_row = find_line("HeroA")
      local render = view:get_line_render(last_row)
      for _, fragment in ipairs(render and render.fragments or {}) do
        if fragment.table_scrollbar then
          local line_x, line_y = view:get_line_screen_position(last_row)
          view:on_mouse_moved(line_x + render.horizontal_scroll.x + 200,
            line_y + fragment.draw_y_offset + fragment.widget.height / 2, 0, 0)
        end
      end
    end
    for _ = 1, 2 do capture("wide-scrollbar-hover") end
    do
      -- File change previews of table rows, with the caret on the changed row.
      local gitdiff = require "plugins.gitdiff_highlight"
      local preview = require "core.poi_preview"
      local function preview_change(line, base_text, col)
        local base = {}
        for index, text in ipairs(view.buffer.lines) do
          base[index] = index == line and base_text or text
        end
        gitdiff._set_state_for_tests(view.buffer, {
          is_in_repo = true, base_lines = base, line_index = {},
          ranges = {{ type = "modification", current_start = line, current_end = line + 1,
            base_start = line, base_end = line + 1 }},
        })
        view.buffer:set_selection(line, col or 1)
        view:scroll_to_make_visible(line, col or 1, true)
        for _, point in ipairs(view:get_points_of_interest() or {}) do
          if point.kind == "file-change" then point.preview(view, point) end
        end
        settle_semantics()
      end
      view:on_mouse_moved(1, 1, 0, 0)
      local grid = find_line("Draw the grid")
      preview_change(grid, "| Draw the grid | *Bo* | blocked | 4 d |\n")
      for _ = 1, 2 do capture("file-change-row") end
      preview_change(find_line("^| Task "), "| Task | Lead | Status | Estimate |\n")
      for _ = 1, 2 do capture("file-change-header") end
      local hero = find_line("HeroA")
      preview_change(hero, "| 2025 | HeroA | 90 | 195.000 | 17.550.000 | 35 | 11.400.000 | ok |\n",
        view.buffer.lines[hero]:find("ok"))
      for _ = 1, 2 do capture("file-change-wide") end
      preview_change(grid, "| Draw the grid | Bo |\n")
      for _ = 1, 2 do capture("file-change-unfit") end
      preview.dismiss(view)
    end
    benchmark.action_count = 1
    benchmark.video_reproduced = true
  else
    for _ = 1, 5 do capture("before") end
  end
  if benchmark.scenario == "markdown-table-tour" then
    -- Captured above.
  elseif OPEN_SCENARIOS[benchmark.scenario] then
    -- Open a second note from this coroutine, like a click before the next
    -- frame. Its first frame should already show rendered Markdown.
    local opened = system.get_time()
    view = open_file(common.dirname(benchmark.fixture) .. PATHSEP .. "markdown-open-note.md")
    local open_ms = (system.get_time() - opened) * 1000
    view.active_window_has_focus = function() return true end
    benchmark.action_count = 1
    capture("opened")
    core.log_quiet(
      "Markdown open video: opened in %.1fms, first frame after %.1fms with semantics %s",
      open_ms, (system.get_time() - opened) * 1000, model.peek(view.buffer).status
    )
    benchmark.video_reproduced = (view:get_line_render(1) or {}).markdown_provenance ~= "current"
  elseif benchmark.scenario == "markdown-callout-shift" then
    -- Pause both publication paths so each pending capture sees the same state.
    local drain_limit = config.worker_pool_drain_max_messages
    local settle_pending = model.settle_pending
    config.worker_pool_drain_max_messages = 0
    model.settle_pending = function() end
    core.log_quiet("Markdown pending replay paused worker delivery and input-thread settling")
    assert(command.perform("core:newline"), "newline action failed")
    assert(view.buffer.lines[2] == "> [!NOTE] Callout words that wrap across several visual rows\n",
      "the callout did not move to line two")
    assert(model.peek(view.buffer).status == "pending", "Markdown did not enter pending state")
    benchmark.action_count = 1
    for _ = 1, 4 do
      capture("after-edit")
      assert(model.peek(view.buffer).status == "pending", "Markdown published during the pending capture")
    end
    config.worker_pool_drain_max_messages = drain_limit
    model.settle_pending = settle_pending
    core.log_quiet("Markdown pending replay resumed worker delivery and input-thread settling")
    local deadline = system.get_time() + 5
    while model.peek(view.buffer).status ~= "ready" and system.get_time() < deadline do
      capture("after-edit")
    end
    assert(model.peek(view.buffer).status == "ready", "Markdown did not publish")
    linewrapping.complete_async_reconstruction(view)
  elseif benchmark.scenario == "markdown-task-overindent" then
    assert(command.perform("core:indent"), "indent action failed")
    benchmark.action_count = 1
    benchmark.video_reproduced = view.buffer.lines[2] == "        - [ ] \n"
  else
    error("unknown video scenario: " .. benchmark.scenario)
  end
  if benchmark.scenario ~= "markdown-table-tour" then
    for _ = 1, 8 do capture("published") end
  end
  if benchmark.scenario == "markdown-task-overindent" then
    -- Move the caret off the task so Live Preview shows its new depth.
    view.buffer:set_selection(4, 1)
    for _ = 1, 5 do capture("inspect-result") end
    assert(command.perform("markdown:source_mode"), "Markdown Source Mode failed")
    for _ = 1, 5 do capture("source-result") end
  end
  if benchmark.scenario == "markdown-callout-shift" then
    benchmark.video_reproduced = pending_y and ready_y and pending_y ~= ready_y
  end
  local fp = assert(io.open(benchmark.video_dir .. PATHSEP .. "frames.csv", "wb"))
  fp:write(table.concat(rows, "\n"), "\n")
  fp:close()
  benchmark.capture_index = frame_count
  benchmark.measure_end = system.get_time()
  finish_success()
end

-- Check readiness after updates, before drawing. A later result needs another redraw.
-- Plugins that load later, such as autocomplete, wrap RootPanel.draw. Read it at call time to keep their drawing.
core.root_panel.draw = function(self, ...)
  if benchmark.actions and benchmark.phase == "measure" and not benchmark.finished then
    local ok, err = pcall(benchmark.actions.before_draw, benchmark.actions)
    if not ok then fail(err) end
  end
  return getmetatable(self).draw(self, ...)
end

local function request_screenshot()
  if benchmark.screenshot_file == "" then
    finish_success()
    return
  end
  benchmark.capture_index = benchmark.capture_index + 1
  local path = benchmark.screenshot_file
  if benchmark.capture_index > 1 then
    path = path:gsub("(%.[^./\\]+)$", string.format("-stability-%d%%1", benchmark.capture_index))
  end
  benchmark.current_capture_path = path
  local ok, reason = renwindow.request_frame_capture(core.window, path)
  if not ok then
    fail("frame capture request failed: " .. tostring(reason))
    return
  end
  set_phase("capture", benchmark.capture_index == 1 and "capture_started" or nil)
  core.redraw = true
end

local function prepare_screenshot()
  if benchmark.screenshot_file == "" then
    finish_success()
  elseif benchmark.capture_settle_frames == 0 then
    request_screenshot()
  else
    set_phase("capture_settle", "capture_settle_started")
    benchmark.capture_settle_count = 0
    core.redraw = true
  end
end

local old_on_frame = perf.on_frame
function perf.on_frame(snapshot)
  old_on_frame(snapshot)
  if benchmark.finished or not snapshot then return end
  if benchmark.mode == "video" then
    if snapshot.did_redraw then benchmark.video_draws = (benchmark.video_draws or 0) + 1 end
    heartbeat(false)
    return
  end
  if benchmark.actions then
    local ok, err = pcall(benchmark.actions.check_timeout, benchmark.actions)
    if not ok then fail(err); return end
  end
  if not snapshot.did_redraw then heartbeat(false); return end
  if not benchmark.first_redraw_recorded then
    benchmark.first_redraw_recorded = true
    mark_lifecycle("first_redraw")
  end
  heartbeat(false)
  local ok, err = xpcall(function()
    if benchmark.action_capture_waiting then
      if not capture_is_ready() then
        benchmark.action_capture_settle_count = benchmark.action_capture_settle_count + 1
        assert(not capture_settle_expired(
          benchmark.action_capture_settle_count, benchmark.action_capture_deadline
        ), scroll_is_settled() and "action capture decorations did not settle"
          or "action capture scroll did not settle")
        core.redraw = true
        return
      end
      local path = benchmark.action_capture_waiting
      local captured, reason = renwindow.request_frame_capture(core.window, path)
      assert(captured, "action capture request failed: " .. tostring(reason))
      benchmark.action_capture_waiting = nil
      benchmark.action_capture_pending = path
      core.redraw = true
      return
    end
    if benchmark.action_capture_pending then
      local pending = benchmark.action_capture_pending
      assert(system.get_file_info(pending), "action capture was not saved: " .. pending)
      benchmark.action_capture_pending = nil
      if benchmark.workload.completed >= benchmark.workload.settings.actions then
        benchmark.measure_end = system.get_time()
        begin_state_settle()
      else
        perform_action()
      end
      return
    end
    if benchmark.phase == "warmup" then
      benchmark.warmup_count = benchmark.warmup_count + 1
      if benchmark.warmup_count >= benchmark.warmup_frames then
        collectgarbage("collect")
        set_phase("measure", "measurement_started")
        if benchmark.details_file ~= "" then core.thread_time_stats = {} end
        benchmark.measure_start = system.get_time()
        if benchmark.actions then benchmark.actions.origin = benchmark.measure_start end
        start_blocking_calls()
        perform_action()
      else
        perform_action()
      end
    elseif benchmark.phase == "measure" then
      benchmark.measure_count = benchmark.measure_count + 1
      if benchmark.mode ~= "throughput" and benchmark.mode ~= "visual" then
        benchmark.rows[#benchmark.rows + 1] = metric_row(snapshot)
        add_frame_details()
      else
        benchmark.pending_action_ms = 0
      end
      local complete = benchmark.measure_count >= benchmark.measured_frames
      local next_action = true
      if benchmark.actions then
        local row = benchmark.actions:after_frame(true)
        next_action = row ~= nil
        if row then
          if blocking_calls.active() then
            row.blocking_calls = blocking_calls.count() - benchmark.action_blocking_calls
          end
          benchmark.action_rows[#benchmark.action_rows + 1] = row
          benchmark.workload.completed = benchmark.workload.completed + 1
        end
        complete = benchmark.workload.completed >= benchmark.workload.settings.actions
        local capture_checkpoint = false
        if row and benchmark.capture_actions then
          for _, checkpoint in ipairs(benchmark.workload.settings.capture_checkpoints or {}) do
            if checkpoint == benchmark.workload.completed then
              capture_checkpoint = true
              break
            end
          end
        end
        if capture_checkpoint then
          if complete then benchmark.measure_end = system.get_time() end
          benchmark.action_capture_waiting = common.dirname(benchmark.screenshot_file) .. PATHSEP
            .. string.format("action-%02d.png", benchmark.workload.completed)
          benchmark.action_capture_settle_count = 0
          benchmark.action_capture_deadline = system.get_time() + CAPTURE_DECORATION_TIMEOUT
          core.redraw = true
          return
        end
      end
      if complete then
        benchmark.measure_end = system.get_time()
        if benchmark.profile then benchmark.profile:stop() end
        begin_state_settle()
      elseif next_action then
        perform_action()
      elseif not benchmark.normal_cadence then
        core.redraw = true
      end
    elseif benchmark.phase == "capture_settle" then
      benchmark.capture_settle_count = benchmark.capture_settle_count + 1
      if benchmark.capture_settle_count >= benchmark.capture_settle_frames then
        request_screenshot()
      else
        core.redraw = true
      end
    elseif benchmark.phase == "state_settle" then
      benchmark.state_settle_count = benchmark.state_settle_count + 1
      -- Scroll gets its frame allowance from when it last moved, because a late
      -- layout change, such as an exact line width, can start a new animation.
      if scroll_is_settled() then
        benchmark.state_settle_scroll_frames = 0
      else
        benchmark.state_settle_scroll_frames = (benchmark.state_settle_scroll_frames or 0) + 1
      end
      if capture_is_ready() then
        mark_lifecycle("state_settled")
        prepare_screenshot()
      elseif scroll_is_settled()
      and capture_settle_expired(benchmark.state_settle_count, benchmark.state_settle_deadline) then
        fail(string.format(
          "decorations did not settle within %d seconds", CAPTURE_DECORATION_TIMEOUT
        ))
      elseif not scroll_is_settled()
      and benchmark.state_settle_scroll_frames >= benchmark.state_settle_max_frames then
        local view = benchmark.view
        local scroll = view and view.scroll or {}
        local target = scroll.to or {}
        fail(string.format(
          "scroll did not settle within %d frames (current=%.6f,%.6f target=%.6f,%.6f)",
          benchmark.state_settle_max_frames,
          scroll.x or 0, scroll.y or 0, target.x or 0, target.y or 0
        ))
      else
        core.redraw = true
      end
    elseif benchmark.phase == "capture" then
      local info = system.get_file_info(benchmark.current_capture_path)
      if not info then error("requested frame capture did not produce a file") end
      if benchmark.capture_index < benchmark.capture_frames then
        request_screenshot()
      else
        finish_success()
      end
    end
  end, debug.traceback)
  if not ok then fail(err) end
end

-- Setup can wait without redrawing. Keep it scheduled while the private
-- Window is idle and unfocused, as with the benchmark's background work.
core.add_background_thread(function()
  local ok, err = xpcall(setup_scenario, debug.traceback)
  if not ok then
    fail(err)
    return
  end
  -- Let resize, syntax setup, line packets, and font atlases settle before the
  -- fixed warmup begins, then require semantic and wrapped presentation to be
  -- current. The external heartbeat watchdog bounds this wait.
  set_phase("await_ready", "readiness_wait_started")
  local settle_frames = 0
  local function setup_ready()
    return scenario_is_ready() and decorations_are_settled()
  end
  repeat
    core.redraw = true
    heartbeat(false)
    coroutine.yield()
    settle_frames = settle_frames + 1
    if settle_frames >= 30 then
      local checked, ready = xpcall(setup_ready, debug.traceback)
      if not checked then fail(ready); return end
      if ready then break end
    end
  until false
  mark_lifecycle("scenario_ready")
  for _ = 1, 5 do
    core.redraw = true
    heartbeat(false)
    coroutine.yield()
  end
  mark_lifecycle("first_ready_frame")
  if benchmark.workload and benchmark.workload.runs_itself and benchmark.workload:runs_itself() then
    -- Another process can present this scene's results, so this process may stop redrawing.
    -- Background threads keep running in an unselected hosted Project.
    set_phase("run", "run_started")
    benchmark.measure_start = system.get_time()
    core.add_background_thread(function()
      while not benchmark.finished do
        heartbeat(true)
        coroutine.yield(1)
      end
    end)
    core.add_background_thread(function()
      local ran, reason = xpcall(function()
        benchmark.workload:run(function(row)
          local id = #benchmark.action_rows + 1
          benchmark.action_rows[id] = {
            id = id, name = row.name,
            start_ms = ((row.started or system.get_time()) - benchmark.measure_start) * 1000,
            dispatch_ms = 0, ready_ms = row.latency_ms, latency_ms = row.latency_ms,
            redraws = 1, result = row.result or "ok",
          }
          benchmark.action_count = id
        end)
      end, debug.traceback)
      if not ran then fail(reason); return end
      benchmark.measure_end = system.get_time()
      finish_success()
    end)
    return
  end
  if benchmark.mode == "video" then
    benchmark.measure_start = system.get_time()
    set_phase("video", "video_started")
    local recorded, reason = xpcall(record_video, debug.traceback)
    if not recorded then fail(reason) end
    return
  end
  set_phase("warmup", "warmup_started")
  perform_action()
end)

return benchmark
