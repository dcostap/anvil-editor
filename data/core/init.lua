require "core.strict"
local common = require "core.common"
local config
local style
local cli
local scale
local command
local keymap
local dirwatch
local ime
local RootPanel
local StatusBar
local TitleBar
local GlobalPromptBar
local NagView
local TextView
local ImageView
local Buffer
local BufferRegistry
local Project
local startup = package.loaded["core.startup"]

local function startup_measure(name, fn, detail)
  if startup then return startup.measure(name, fn, detail) end
  return fn()
end

---Core functionality.
---@class core
local core = {}

function core.current_pane()
  return require("core.panes").active()
end

function core.current_editor()
  return require("core.panes").current_editor()
end

-- True while this Project is hidden or another app is in front. Background pollers then poll slowly.
function core.in_background()
  return core.window ~= nil
    and (not system.window_should_render(core.window) or not system.app_has_focus(core.window))
end

-- A focus/restored/exposed event can arrive while Windows is still showing the
-- alt-tab/task-switcher transition.  The first D3D present may be accepted but
-- not become the visible DWM contents, so keep repainting briefly after window
-- reactivation instead of relying on one event-time frame.
local WINDOW_REACTIVATION_REPAINT_SECONDS = 0.35
local window_reactivation_repaint_until = 0

function core.request_window_reactivation_repaint(reason, duration)
  local seconds = duration or WINDOW_REACTIVATION_REPAINT_SECONDS
  if seconds <= 0 then seconds = WINDOW_REACTIVATION_REPAINT_SECONDS end
  local repaint_until = system.get_time() + seconds
  if repaint_until > window_reactivation_repaint_until then
    window_reactivation_repaint_until = repaint_until
  end
  core.redraw = true
  if core.log_quiet then
    core.log_quiet(
      "Window repaint burst: scheduled reason=%s until=%.3f",
      tostring(reason or "unknown"), window_reactivation_repaint_until
    )
  end
end

function core.window_reactivation_repaint_pending(now)
  return window_reactivation_repaint_until > (now or system.get_time())
end

local map_new_syntax_colors

local APP_STATE_FILENAME = "appstate.lua"
local LEGACY_SESSION_FILENAME = "session.lua"

local function load_app_state()
  local ok, t = pcall(dofile, USERDIR .. PATHSEP .. APP_STATE_FILENAME)
  if ok and type(t) == "table" then return t end

  -- Compatibility with older Anvil builds that stored global app state in
  -- "session.lua".  New saves write "appstate.lua".
  ok, t = pcall(dofile, USERDIR .. PATHSEP .. LEGACY_SESSION_FILENAME)
  return ok and type(t) == "table" and t or {}
end


local function sane_window_bounds(bounds)
  if type(bounds) ~= "table" then return false end
  local w, h, x, y = bounds[1], bounds[2], bounds[3], bounds[4]
  return type(w) == "number" and type(h) == "number"
     and w >= 160 and h >= 120
     and type(x) == "number" and type(y) == "number"
     and x > -30000 and y > -30000
end

local function normalize_project_path(path)
  if type(path) ~= "string" then return end
  if require("core.machine_project").is_key(path) then return path end
  -- A Machine's path is absolute, and the guard refuses a local lookup.
  if require("core.fs").on_machine(path) then return common.normalize_volume(path) end
  local abs_path = system.absolute_path(path)
  return common.normalize_volume(abs_path or path)
end


local function project_arg_path(project)
  if type(project) == "table" then return project.path end
  return project
end


local function find_open_project(project)
  local path = normalize_project_path(project_arg_path(project))
  if not path then return end
  for _, cproject in ipairs(core.projects or {}) do
    if cproject.path and common.path_equals(path, cproject.path) then
      return cproject
    end
  end
end


-- Each Project process loads the recent Projects once at startup. Other Projects save theirs while it runs, so a
-- save applies only this process's own changes to the saved list. An old copy then cannot drop a newer Project.
local recent_changes = {}

local function change_recents(recents, action, dirname)
  for i = #recents, 1, -1 do
    if common.path_equals(dirname, recents[i]) then
      table.remove(recents, i)
    end
  end
  if action == "add" then
    table.insert(recents, 1, dirname)
  end
end

function core.update_recent_projects(action, dir_path_abs)
  local dirname = normalize_project_path(dir_path_abs)
  if not dirname then return end
  local recents = {table.unpack(core.recent_projects)}
  change_recents(recents, action, dirname)
  recent_changes[#recent_changes + 1] = {action = action, path = dirname}
  core.set_recent_projects(recents)
end


function core.save_app_state()
  if core.wait_window then return end
  local path = USERDIR .. PATHSEP .. APP_STATE_FILENAME
  local saved = load_app_state().recents
  local recents = {}
  if type(saved) == "table" then
    for _, project in ipairs(saved) do
      if type(project) == "string" then recents[#recents + 1] = project end
    end
    for _, change in ipairs(recent_changes) do change_recents(recents, change.action, change.path) end
  else
    -- No readable saved list: this process's list is the only one.
    recents = {table.unpack(core.recent_projects)}
  end
  local window = core.window_mode ~= "fullscreen"
    and table.pack(system.get_window_size(core.window)) or core.window_size
  if not sane_window_bounds(window) then window = core.window_size end
  if not sane_window_bounds(window) then window = {800, 600, 0, 0} end
  local app_state = {
    recents = recents,
    window = window,
    window_mode = core.window_mode ~= "fullscreen"
      and core.window_mode or core.prev_window_mode,
    previous_find = core.previous_find,
    previous_replace = core.previous_replace
  }
  -- Other processes read the file while this one saves, so a replace publishes it complete.
  local tmp = path .. ".tmp-" .. system.get_process_id()
  local fp = io.open(tmp, "wb")
  if not fp then return false end
  local written = fp:write("return " .. common.serialize(app_state, {pretty = true}))
  local closed = fp:close()
  local replaced, err = written and closed and system.replace_file(tmp, path)
  if not replaced then
    os.remove(tmp)
    core.log_quiet("App State save failed: %s", tostring(err))
    return false
  end
  core.log_quiet("App State saved: recent Projects=%d own changes=%d", #recents, #recent_changes)
  recent_changes = {}
  return true
end


function core.add_project(project)
  project = type(project) == "string" and Project(normalize_project_path(project) or project) or project
  local duplicate = false
  for _, cproject in ipairs(core.projects) do
    if common.path_equals(project.path, cproject.path) then
      duplicate = true
      project = cproject
      core.warn("The project '%s' is already loaded.", common.basename(project.path))
      break
    end
  end
  if not duplicate then
    table.insert(core.projects, project)
    core.redraw = true
  end
  return project
end


function core.remove_project(project, force)
  local project_path = project_arg_path(project)
  for i = (force and 1 or 2), #core.projects do
    if project == core.projects[i] or common.path_equals(project_path, core.projects[i].path) then
      local project = core.projects[i]
      table.remove(core.projects, i)
      if
        core.projects[1]
        and
        common.path_equals(system.getcwd(), project.path)
      then
        system.chdir(core.projects[1].path)
      end
      return project
    end
  end
  return false
end


function core.set_project(project)
  core.visited_files = {}
  while #core.projects > 0 do core.remove_project(core.projects[#core.projects], true) end
  local project_object = core.add_project(project)
  -- A Project on a Machine has no local folder to change to.
  if not require("core.fs").on_machine(project_object.path) then system.chdir(project_object.path) end
  return project_object
end


function core.open_project_in_same_window(project)
  if system.is_hosted_surface() then
    local machine_project = require "core.machine_project"
    local path = machine_project.folder_key(type(project) == "table" and project.path or project)
    -- The shell checks a Machine Project's key itself.
    if not machine_project.is_key(path) then
      path = type(path) == "string" and system.absolute_path(path)
      local info = path and system.get_file_info(path)
      if not info or info.type ~= "dir" then return false end
    end
    core.log_quiet("Request Project selection without closing this Workspace: %s", path)
    return system.select_project(path)
  end
  local project = core.set_project(project)
  if not project then return false end
  core.root_panel:close_all_textviews()
  core.update_recent_projects("add", project.path)
  command.perform("core:restart")
  return true
end

function core.unload_project(project)
  if not system.is_hosted_surface() then return false end
  local path = project or require("core.machine_project").root_key(core.root_project().path)
  if type(path) == "table" then path = path.path end
  if type(path) ~= "string" or path == "" then return false end
  core.log_quiet("Request Project unload with the normal Close policy: %s", path)
  return system.unload_project(path)
end

local function launch_anvil_window(arguments, description)
  local exe = EXEFILE or (EXEDIR and (EXEDIR .. PATHSEP .. "anvil.exe")) or "anvil"
  local process_ok, process = pcall(require, "core.process")
  local command_args = { exe }
  for _, argument in ipairs(arguments) do command_args[#command_args + 1] = argument end

  -- Launch directly instead of going through system.exec's legacy
  -- WinExec -> cmd /c path. On Windows that shell handoff can stall for several
  -- seconds before the Anvil process even enters SDL_AppInit. The child is a
  -- GUI executable, so it does not need background console suppression; grant
  -- its PID explicit foreground permission before its first window is shown.
  if PLATFORM == "Windows" then
    if process_ok and process and process.start then
      local proc, start_error = process.start(command_args, {
        detach = true,
        background = false,
        stdin = process.REDIRECT_DISCARD,
        stdout = process.REDIRECT_DISCARD,
        stderr = process.REDIRECT_DISCARD,
      })
      if proc then
        local pid = proc:pid()
        local foreground_allowed = pid and pid > 0
          and system.allow_process_foreground
          and system.allow_process_foreground(pid)
        core.log_quiet(
          "Started Anvil window process pid=%s foreground_allowed=%s target=%s",
          tostring(pid), tostring(not not foreground_allowed), description
        )
        return true
      end
      core.log_quiet(
        "Direct Anvil window launch failed for %s; falling back to system.exec: %s",
        description, tostring(start_error)
      )
    end

    local quoted = {}
    for _, argument in ipairs(command_args) do quoted[#quoted + 1] = string.format("%q", argument) end
    system.exec(table.concat(quoted, " "))
    return true
  end

  if process_ok and process and process.start then
    local proc = process.start(command_args, {
      detach = true,
      stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD,
      stderr = process.REDIRECT_DISCARD,
    })
    if proc then return true end
  end
  local quoted = {}
  for _, argument in ipairs(command_args) do quoted[#quoted + 1] = string.format("%q", argument) end
  system.exec(table.concat(quoted, " "))
  return true
end

function core.open_new_window()
  if system.is_hosted_surface() then
    core.log_quiet("Request an empty Window from the native shell")
    return system.new_anvil_window()
  end
  return launch_anvil_window({ "--new-window" }, "empty window")
end

function core.open_project_in_new_window(project)
  if system.is_hosted_surface() then
    local machine_project = require "core.machine_project"
    local path = machine_project.folder_key(type(project) == "table" and project.path or project)
    if type(path) ~= "string" or path == "" then return false end
    if not machine_project.is_key(path) then path = system.absolute_path(path) or path end
    core.log_quiet("Request Project in a Window through shell identity rules: %s", path)
    return system.open_project_window(path)
  end
  local existing_project = find_open_project(project)
  if existing_project then
    core.log_quiet(
      "Project %q is already open in the current window; raising instead of opening another window",
      existing_project.path
    )
    if core.window then system.raise_window(core.window) end
    return true
  end

  return launch_anvil_window({ project }, string.format("Project %q", tostring(project)))
end

-- Compatibility alias for existing plugins/user configs.
function core.open_project(project)
  return core.open_project_in_same_window(project)
end


---Get project for currently opened TextView or given filename path.
---If the given path does not belongs to any of the opened projects a new
---project object will be created and returned using the directory of the
---given filename path.
---@param filename? string
---@return core.project? project
---@return boolean is_open The returned project is open
---@return boolean belongs The file belongs to the returned project
function core.current_project(filename)
  if not filename then
    if
      core.active_view
      and core.active_view:extends(TextView)
      and
      core.active_view.buffer and core.active_view.buffer.abs_filename
    then
      filename = core.active_view.buffer.abs_filename
    else
      return core.projects[1], true, false
    end
  end
  if #core.projects > 1 then
    for _, project in ipairs(core.projects) do
      if project:path_belongs_to(filename) then
        return project, true, true
      end
    end
  end
  if core.projects[1] and core.projects[1]:path_belongs_to(filename) then
    return core.projects[1], true, true
  end
  if not system.get_file_info(filename) then
    return core.projects[1], true, false
  end
  local dirname = common.dirname(filename)
  if dirname then
    return Project(dirname), false, true
  end
end


local function strip_trailing_slash(filename)
  if filename:match("[^:]["..PATHSEP.."]$") then
    return filename:sub(1, -2)
  end
  return filename
end


-- create a directory using mkdir but may need to create the parent
-- directories as well.
local function create_user_directory()
  local user_info = system.get_file_info(USERDIR)
  if user_info and user_info.type ~= "dir" then
    error("user directory is not a directory: \"" .. USERDIR .. "\"")
  end
  if not user_info then
    local success, err = common.mkdirp(USERDIR)
    if not success and not system.get_file_info(USERDIR) then
      error("cannot create directory \"" .. USERDIR .. "\": " .. err)
    end
  end
  for _, modname in ipairs {'plugins', 'colors', 'fonts'} do
    local subdirname = USERDIR .. PATHSEP .. modname
    local sub_info = system.get_file_info(subdirname)
    if sub_info and sub_info.type ~= "dir" then
      error("user subdirectory is not a directory: \"" .. subdirname .. "\"")
    elseif not sub_info and not system.mkdir(subdirname) then
      error("cannot create directory: \"" .. subdirname .. "\"")
    end
  end
end


local function write_user_init_file(init_filename)
  local init_file = io.open(init_filename, "w")
  if not init_file then error("cannot create file: \"" .. init_filename .. "\"") end
  init_file:write([[
-- put user settings here
-- this module will be loaded after everything else when the application starts
-- it will be automatically reloaded when saved

local core = require "core"
local keymap = require "core.keymap"
local config = require "core.config"
local style = require "core.style"

------------------------------ Themes ----------------------------------------

-- light theme:
-- core.reload_module("colors.summer")

--------------------------- Key bindings -------------------------------------

-- key binding:
-- keymap.add { ["ctrl+escape"] = "core:close_current_window" }

-- pass 'true' for second parameter to overwrite an existing binding

------------------------------- Fonts ----------------------------------------

-- customize fonts:
-- style.font = renderer.font.load(DATADIR .. "/fonts/FiraSans-Regular.ttf", 14 * SCALE)
-- style.code_font = renderer.font.load(DATADIR .. "/fonts/JetBrainsMono-Regular.ttf", 14 * SCALE)
--
-- DATADIR is the location of the installed Anvil Lua code, default color
-- schemes and fonts.
-- USERDIR is the location of the Anvil configuration directory.
--
-- font names used by anvil:
-- style.font          : user interface
-- style.big_font      : large interface text
-- style.icon_font     : icons
-- style.icon_big_font : toolbar icons
-- style.code_font     : code
--
-- the function to load the font accept a 3rd optional argument like:
--
-- {antialiasing="grayscale", hinting="full", bold=true, italic=true, underline=true, smoothing=true, strikethrough=true}
--
-- possible values are:
-- antialiasing: grayscale, subpixel
-- hinting: none, slight, full
-- bold: true, false
-- italic: true, false
-- underline: true, false
-- smoothing: true, false
-- strikethrough: true, false

------------------------------ Plugins ----------------------------------------

-- disable plugin loading setting config entries:

-- disable plugin detectindent, otherwise it is enabled by default:
-- config.plugins.detectindent = false

]])
  init_file:close()
end


function core.write_init_project_module(init_filename)
  local init_file = io.open(init_filename, "w")
  if not init_file then error("cannot create file: \"" .. init_filename .. "\"") end
  init_file:write([[
-- Put project's module settings here.
-- This module will be loaded when opening a project, after the user module
-- configuration.
-- It will be automatically reloaded when saved.

local config = require "core.config"

-- You may activate some plugins on a per-project basis to override the user's settings.
-- config.plugins.trimwitespace = true
]]):close()
end


function core.ensure_user_directory()
  return core.try(function()
    create_user_directory()
    local init_filename = USERDIR .. PATHSEP .. "init.lua"
    if not system.get_file_info(init_filename) then
      write_user_init_file(init_filename)
    end
  end)
end


function core.refresh_display_timing(reason)
  local hz = core.window and core.window:get_refresh_rate() or DEFAULT_FPS
  if hz and hz >= 30 then
    if hz ~= DEFAULT_FPS and core.log_quiet then
      core.log_quiet("Display refresh rate %.2f Hz -> %.2f Hz (%s)", DEFAULT_FPS, hz, tostring(reason))
    end
    DEFAULT_FPS = hz
    if config.auto_fps then config.fps = DEFAULT_FPS end
    core.fps = config.fps
    core.co_max_time = math.max(0.001, math.min(0.004, (1 / config.fps) * 0.25))
  end
  return DEFAULT_FPS
end

function core.configure_borderless_window()
  local using_native_frame = false
  if PLATFORM == "Windows" and system.set_window_native_frame then
    if config.borderless then
      using_native_frame = system.set_window_native_frame(core.window, true) or false
    else
      system.set_window_native_frame(core.window, false)
    end
  end
  if not using_native_frame then
    system.set_window_bordered(core.window, not config.borderless)
  end
  core.title_bar:configure_hit_test(config.borderless)
  core.title_bar.visible = config.borderless
end


function core.init()
  local core_init_stage = startup and startup.stage_begin("core_init", "restarted=" .. tostring(RESTARTED)) or nil
  if startup then
    core.startup_trace_active = startup.active()
    startup.mark("core_init_enter", string.format(
      "restarted=%s cwd=%s", tostring(RESTARTED), tostring(system.getcwd())
    ))
  end
  startup_measure("display_info_and_scale", function()
    local display_fps
    DEFAULT_SCALE, display_fps = system.get_display_info()
    -- Headless and some virtual displays report 0 Hz; keep the start-up rate then.
    if display_fps and display_fps >= 30 then DEFAULT_FPS = display_fps end
    SCALE = tonumber(os.getenv("ANVIL_SCALE")) or DEFAULT_SCALE
  end)

  -- load config after scale detection for flags that depend on it
  config = startup_measure("load_core_config", function() return require "core.config" end)
  if startup then startup.mark("config_loaded", string.format(
    "fps=%s draw_stats=%s borderless=%s", tostring(config.fps),
    tostring(config.draw_stats), tostring(config.borderless)
  )) end

  -- log functions depend on config so initialize after loading config
  local session_log_error
  startup_measure("initialize_session_log", function()
    core.log_items = {}
    local loaded_session_log, SessionLog = pcall(require, "core.session_log")
    if loaded_session_log then
      -- A thread writes the log, so a slow disk cannot stop the UI.
      local started, logger, err = pcall(SessionLog.start, USERDIR .. PATHSEP .. "logs", { background = true })
      if started then
        core.session_log, session_log_error = logger, err
        -- CLI commands end with os.exit. Write the queued lines first.
        local exit = os.exit
        os.exit = function(...)
          local log = core.session_log
          core.session_log = nil
          if log then pcall(log.close, log) end
          return exit(...)
        end
      else
        session_log_error = logger
      end
    else
      session_log_error = SessionLog
    end
    core.startup_trace_path = startup and startup.path() or nil
    core.log_quiet("Startup trace: %s", tostring(core.startup_trace_path or "unavailable"))
  end)
  core.log_quiet("Anvil version %s - mod-version %s", VERSION, MOD_VERSION_STRING)
  if core.session_log then
    core.log_quiet("Session log started: %s", core.session_log.path)
  else
    core.log_quiet("Session log unavailable: %s", tostring(session_log_error or "unknown error"))
  end
  if config.single_instance == false and system.set_native_single_instance_enabled then
    system.set_native_single_instance_enabled(false)
    core.log_quiet("Native single-instance handoff disabled by config.single_instance=false")
  end

  style = startup_measure("load_default_colors", function() return require "colors.default" end)
  core.color_theme_module = "colors.default"
  cli = startup_measure("load_core_cli", function() return require "core.cli" end)
  command = startup_measure("load_core_command", function() return require "core.command" end)
  keymap = startup_measure("load_core_keymap", function() return require "core.keymap" end)
  dirwatch = startup_measure("load_core_dirwatch", function() return require "core.dirwatch" end)
  ime = startup_measure("load_core_ime", function() return require "core.ime" end)
  RootPanel = startup_measure("load_core_rootpanel", function() return require "core.rootpanel" end)
  StatusBar = startup_measure("load_core_statusbar", function() return require "core.statusbar" end)
  TitleBar = startup_measure("load_core_titlebar", function() return require "core.titlebar" end)
  GlobalPromptBar = startup_measure("load_core_global_prompt_bar", function() return require "core.global_prompt_bar" end)
  NagView = startup_measure("load_core_nagview", function() return require "core.nagview" end)
  Project = startup_measure("load_core_project", function() return require "core.project" end)
  TextView = startup_measure("load_core_textview", function() return require "core.textview" end)
  ImageView = startup_measure("load_core_imageview", function() return require "core.imageview" end)
  Buffer = startup_measure("load_core_buffer", function() return require "core.buffer" end)
  BufferRegistry = startup_measure("load_core_buffer_registry", function() return require "core.buffer_registry" end)
  core.treesitter = startup_measure("load_core_treesitter", function() return require "core.treesitter" end)

  -- apply to default color scheme
  startup_measure("map_syntax_colors", map_new_syntax_colors)

  startup_measure("normalize_windows_paths", function()
    if PATHSEP == '\\' then
      USERDIR = common.normalize_volume(USERDIR)
      DATADIR = common.normalize_volume(DATADIR)
      EXEDIR  = common.normalize_volume(EXEDIR)
    end
  end)

  local app_state = startup_measure("load_app_state", load_app_state)
  core.set_recent_projects(app_state.recents or {})
  core.previous_find = app_state.previous_find or {}
  core.previous_replace = app_state.previous_replace or {}
  if not sane_window_bounds(app_state.window) then
    app_state.window = {800, 600, 0, 0}
    if app_state.window_mode == "normal" then app_state.window_mode = nil end
  end
  core.window_mode = app_state.window_mode or "normal"
  core.prev_window_mode = core.window_mode
  core.window_size = app_state.window or {800, 600, 0, 0}

  -- remove projects that don't exist any longer and collapse path-identity
  -- duplicates such as Windows paths that differ only by case.
  local recent_projects = startup_measure("clean_recent_projects", function()
    local projects, seen = {}, {}
    for _, project_dir in ipairs(core.recent_projects) do
      local normalized_project_dir = normalize_project_path(project_dir)
      local key = common.path_compare_key(normalized_project_dir)
      if normalized_project_dir and not seen[key] then
        if require("core.machine_project").is_key(normalized_project_dir)
          or system.get_file_info(normalized_project_dir)
        then
          projects[#projects + 1] = normalized_project_dir
          seen[key] = true
        else
          recent_changes[#recent_changes + 1] = {action = "remove", path = normalized_project_dir}
        end
      end
    end
    return projects
  end)
  core.set_recent_projects(recent_projects)

  local project_dir = core.recent_projects[1] or "."
  local project_dir_explicit = false
  local files = {}
  core.wait_window = ARGS[2] == "--wait"
  startup_measure("parse_startup_arguments", function()
    if not RESTARTED or system.is_hosted_surface() then
      for i = 2, #ARGS do
        if ARGS[i] == "--new-window" then
          core.empty_window_request = true
        end
      end
      for _, argument in ipairs(system.get_startup_path_arguments(ARGS)) do
        local arg_filename = strip_trailing_slash(argument)
        local machine_key = require("core.machine_project").is_key(argument)
        local info = not machine_key and system.get_file_info(arg_filename) or {}
        if machine_key then
          project_dir = argument
          project_dir_explicit = true
        elseif info.type == "dir" then
          project_dir = arg_filename
          project_dir_explicit = true
        else
          local filename = common.normalize_path(arg_filename)
          local abs_filename = system.absolute_path(filename or "")
          local file_abs
          if common.path_equals(filename, abs_filename) then
            file_abs = abs_filename
          else
            file_abs = system.absolute_path(".") .. PATHSEP .. filename
          end
          -- A folder argument names the Project, as the native shell decides. Otherwise the last file's folder does.
          if file_abs then
            table.insert(files, file_abs)
            if not project_dir_explicit then project_dir = file_abs:match("^(.+)[/\\].+$") end
          end
        end
      end
    end
  end)
  -- Ensure that we have a user directory.
  startup_measure("ensure_user_directory", core.ensure_user_directory)

  startup_measure("initialize_core_state", function()
    --Set the maximum fps from display refresh rate.
    config.fps = DEFAULT_FPS

    ---The process exit status used when the application quits.
    ---@type integer
    core.exit_status = 0

    ---The actual maximum frames per second that can be rendered.
    ---@type number
    core.fps = config.fps

    ---The maximum time coroutines have to run on a per frame iteration basis.
    ---This value is automatically updated on each core.step().
    ---@type number
    core.co_max_time = 1 / config.fps - 0.004

    core.frame_start = 0
    core.clip_rect_stack = {{ 0,0,0,0 }}
    core.buffers = {}
    core.buffer_registry = BufferRegistry(core.buffers)
    core.projects = {}
    core.cursor_clipboard = {}
    core.cursor_clipboard_whole_line = {}
    core.threads = setmetatable({}, { __mode = "k" })
    core.background_threads = 0
    core.blink_start = system.get_time()
    core.blink_timer = core.blink_start
    core.active_file_dialogs = {}
    core.redraw = true
    core.visited_files = {}
    core.restart_request = false
    core.quit_request = false
    core.init_working_dir = system.getcwd()
    core.collect_garbage = false
  end)

  -- We load core views before plugins that may need them.
  ---@type core.rootpanel
  core.root_panel = startup_measure("construct_root_panel", function() return RootPanel() end)
  ---@type core.global_prompt_bar
  core.global_prompt_bar = startup_measure("construct_global_prompt_bar", function() return GlobalPromptBar() end)
  ---@type core.statusbar
  core.status_bar = startup_measure("construct_status_bar", function() return StatusBar() end)
  ---@type core.nagview
  core.nag_view = startup_measure("construct_nag_view", function() return NagView() end)
  ---@type core.titlebar
  core.title_bar = startup_measure("construct_title_bar", function() return TitleBar() end)

  -- Load default commands first so plugins/core features can override them.
  startup_measure("load_default_commands", command.add_defaults)

  -- Pane 1 is created only by restored state or an explicit open request.
  startup_measure("load_core_panes", function() return require "core.panes" end)

  -- Shared Point of Interest navigation commands/keymaps are loaded before
  -- plugins so providers can attach themselves during plugin initialization.
  startup_measure("load_core_poi", function() return require "core.poi" end)

  local project_dir_abs = startup_measure("resolve_initial_project_path", function()
    -- A Project on another Machine reads its files through core.fs from here on.
    local machine_project = require "core.machine_project"
    if machine_project.is_key(project_dir) then return machine_project.use(project_dir) end
    return system.absolute_path(project_dir)
  end, "project_dir=" .. tostring(project_dir))
  -- We prevent set_project below to effectively add and scan the directory because the
  -- project module and its ignore files is not yet loaded.
  local project_set = startup_measure("set_initial_project", function()
    return project_dir_abs and pcall(core.set_project, project_dir_abs)
  end, "path=" .. tostring(project_dir_abs))
  if startup then startup.mark("initial_project_result", string.format(
    "path=%s explicit=%s success=%s", tostring(project_dir_abs),
    tostring(project_dir_explicit), tostring(project_set)
  )) end
  if project_set then
    if project_dir_explicit then
      core.update_recent_projects("add", require("core.machine_project").root_key(project_dir_abs))
    end
  else
    if not project_dir_explicit then
      core.update_recent_projects("remove", project_dir)
    end
    project_dir_abs = system.absolute_path(".")
    startup_measure("set_fallback_project", function()
      local status, err = pcall(core.set_project, project_dir_abs)
      return status, err
    end, "path=" .. tostring(project_dir_abs))
  end

  -- Load core and user plugins giving preference to user ones with same name.
  local plugins_success, plugins_refuse_list = startup_measure("load_all_plugins", core.load_plugins)
  if startup then startup.mark("plugins_complete", string.format(
    "success=%s loaded=%d refused_user=%d refused_data=%d",
    tostring(plugins_success), #core.plugin_list,
    #plugins_refuse_list.userdir.plugins, #plugins_refuse_list.datadir.plugins
  )) end

  -- Parse commandline arguments
  startup_measure("parse_cli_arguments", function() cli.parse(ARGS) end)

  -- Update the files to open
  if cli.last_command ~= "default" then
    startup_measure("resolve_cli_files", function()
      files = {}
      system.chdir(core.init_working_dir)
      for _, argument in ipairs(cli.unhandled_arguments) do
        local arg_filename = strip_trailing_slash(argument)
        local info = system.get_file_info(arg_filename) or {}
        if info.type ~= "dir" then
          local filename = common.normalize_path(arg_filename)
          local abs_filename = system.absolute_path(filename or "")
          local file_abs
          if common.path_equals(filename, abs_filename) then
            file_abs = abs_filename
          else
            file_abs = system.absolute_path(".") .. PATHSEP .. filename
          end
          if file_abs then
            table.insert(files, file_abs)
          end
        end
      end
    end)
  end

  local restored_window = core.window
    or startup_measure("restore_window", renwindow._restore)
  if restored_window then
    startup_measure("adopt_restored_window", function() core.window = restored_window end)
  else
    core.window = startup_measure("create_window", function()
      return renwindow.create("", table.unpack(app_state.window or {}))
    end)
  end
  startup_measure("activate_window", function() core.active_window = core.window end)
  if startup then startup.mark("window_ready", string.format(
    "restored=%s window=%s size=%s", tostring(not not restored_window),
    tostring(core.window), tostring(core.window_size)
  )) end

  -- Refresh-rate detection before the window exists only sees the primary
  -- display. Re-query from the real window so high-refresh secondary displays
  -- do not stay capped at the primary display rate.
  startup_measure("refresh_display_timing", function()
    core.refresh_display_timing("window_create")
  end)

  -- Maximizing the window makes it lose the hidden attribute on Windows
  -- so we delay this to keep window hidden until args parsed. Also, on
  -- Wayland we have issues applying the mode before showing the window
  -- so we delay it on all platforms, except macOS. On macOS setting the
  -- mode to maximized seems to cause issues resetting its size so setting
  -- the size is all we need on that platform.
  -- A hosted Project's Anvil Window belongs to the shell, which restores its own placement.
  local apply_saved_window = not restored_window and not system.is_hosted_surface()
  if app_state.window_mode == "maximized" and PLATFORM ~= "Mac OS X" and apply_saved_window then
    core.add_thread(function()
      startup_measure("apply_maximized_window_mode", function()
        system.set_window_mode(core.window, "maximized")
      end)
    end)
  end


  startup_measure("log_project_start", function()
    local pdir, pname = project_dir_abs:match("(.*)[/\\\\](.*)")
    core.log_quiet("Opening project %q from directory %s", pname, pdir)
  end)

  if #files > 0 then
    -- defer file loading to ensure all plugins are loaded first,
    -- fixes issues like with linewrapping been enabled by default
    -- but not applied when opening editor with "open with"
    -- see: https://github.com/dcostap/anvil-editor/issues/423
    core.add_thread(function()
      -- allow workspace plugin to do its thing first to prevent duplicate files
      coroutine.yield()
      for _, filename in ipairs(files) do
        startup_measure("open_startup_file", function()
          local view, err = core.open_file(filename, core.wait_window and { as_text = true } or nil)
          if core.wait_window and not view then
            core.error("Cannot open %s: %s", filename, tostring(err))
            core.quit(true, 1)
          end
          return view
        end, "path=" .. tostring(filename))
      end
    end)
  end

  if not plugins_success then
    -- Open the Log View after startup finishes.
    core.add_thread(function()
      command.perform("log:open")
    end)
  end

  startup_measure("configure_window_frame", core.configure_borderless_window)

  -- On Windows with Anvil's custom native frame, saved bounds must be applied
  -- after the frame is enabled. Applying them before borderless setup treats the
  -- saved outer HWND height as SDL client height, which can push the titlebar
  -- above the monitor when restoring a screen-height window.
  if app_state.window and apply_saved_window then
    startup_measure("apply_saved_window_bounds", function()
      system.set_window_size(core.window, table.unpack(app_state.window))
    end)
  end

  if #plugins_refuse_list.userdir.plugins > 0 or #plugins_refuse_list.datadir.plugins > 0 then
    local opt = {
      { text = "Exit", default_no = true },
      { text = "Continue", default_yes = true }
    }
    local msg = {}
    for _, entry in pairs(plugins_refuse_list) do
      if #entry.plugins > 0 then
        local msg_list = {}
        for _, p in pairs(entry.plugins) do
          table.insert(msg_list, string.format("%s[%s]", p.file, p.version_string))
        end
        msg[#msg + 1] = string.format("Plugins from directory \"%s\":\n%s", common.home_encode(entry.dir), table.concat(msg_list, "\n"))
      end
    end
    startup_measure("show_refused_plugins_notice", function()
      core.nag_view:show(
        "Refused Plugins",
        string.format(
          "Some plugins are not loaded due to version mismatch. Expected version %s.\n\n%s.\n\n" ..
          "Please update or disable those plugins.",
          MOD_VERSION_STRING, table.concat(msg, ".\n\n")),
        opt, function(item)
          if item.text == "Exit" then os.exit(1) end
        end)
    end)
  end
  if startup then
    startup.mark("core_init_complete", "files=" .. tostring(#files))
    startup.stage_end(core_init_stage, "ok", "files=" .. tostring(#files))
  end
  if system.is_hosted_surface() then
    local ok = core.publish_project_sidebar()
    core.log_quiet("Project Sidebar recent source submitted: %s", tostring(ok))
  end
  if cli.last_command == "default" then require("core.control_runtime").start() end
end

local published_sidebar_recents
function core.set_recent_projects(paths)
  core.recent_projects = {table.unpack(paths)}
  if core.window then core.publish_project_sidebar() end
end
function core.publish_project_sidebar()
  if not system.is_hosted_surface() then return false end
  local source = {}
  for i = 1, math.min(#core.recent_projects, 256) do source[i] = core.recent_projects[i] end
  local unchanged = published_sidebar_recents and #source == #published_sidebar_recents
  for i = 1, #source do
    if not unchanged or source[i] ~= published_sidebar_recents[i] then unchanged = false; break end
  end
  if unchanged then return true end
  if not system.publish_project_sidebar(USERDIR, common.serialize(source)) then return false end
  published_sidebar_recents = source
  return true
end


function core.request_project_sidebar(refresh)
  if not system.is_hosted_surface() then return false end
  if core.project_sidebar_request and system.get_time() - core.project_sidebar_request.started < 5 then
    return false
  end
  core.project_sidebar_request = {items = {}, started = system.get_time(), offset = 0}
  if system.request_project_sidebar(0, refresh == true) then return true end
  core.project_sidebar_request = nil
  return false
end

function core.begin_quit()
  if core.quit_pending then return false end
  core.quit_pending = true
  system.project_close_decision("pending")
  core.log_quiet("Project close decision: pending")
  return true
end

function core.cancel_quit()
  if not core.quit_pending then return end
  core.quit_pending = false
  system.project_close_decision("cancelled")
  core.log_quiet("Project close decision: cancelled")
end

function core.wait_for_quit_choice()
  if not core.quit_pending then return end
  system.project_close_decision("waiting")
  core.log_quiet("Project close decision: waiting for user")
end

function core.confirm_close_buffers(buffers, close_fn, cancel_fn, ...)
  local dirty_count = 0
  local dirty_name
  for _, buffer in ipairs(buffers or core.buffers) do
    if buffer:is_dirty() then
      dirty_count = dirty_count + 1
      dirty_name = buffer:get_name()
    end
  end
  if dirty_count > 0 then
    core.wait_for_quit_choice()
    local text
    if dirty_count == 1 then
      text = string.format("\"%s\" has unsaved changes. Quit anyway?", dirty_name)
    else
      text = string.format("%d buffers have unsaved changes. Quit anyway?", dirty_count)
    end
    local args = {...}
    local opt = {
      { text = "Yes", default_yes = true },
      { text = "No", default_no = true }
    }
    core.nag_view:show("Unsaved Changes", text, opt, function(item)
      if item.text == "Yes" then close_fn(table.unpack(args))
      elseif cancel_fn then cancel_fn() end
    end)
  else
    close_fn(...)
  end
end

local temp_uid = math.floor(system.get_time() * 1000) % 0xffffffff
local temp_file_prefix = string.format(".anvil_temp_%08x", tonumber(temp_uid))
local temp_file_counter = 0

function core.delete_temp_files(dir)
  dir = type(dir) == "string" and common.normalize_path(dir) or USERDIR
  for _, filename in ipairs(system.list_dir(dir) or {}) do
    if filename:find(temp_file_prefix, 1, true) == 1 then
      os.remove(dir .. PATHSEP .. filename)
    end
  end
end

function core.temp_filename(ext, dir)
  dir = type(dir) == "string" and common.normalize_path(dir) or USERDIR
  temp_file_counter = temp_file_counter + 1
  return dir .. PATHSEP .. temp_file_prefix
      .. string.format("%06x", temp_file_counter) .. (ext or "")
end


function core.begin_shutdown_diagnostics()
  if core.shutdown_log_started then return end
  core.shutdown_log_started = true
  local logger = core.session_log
  if not logger then return end
  local path = logger.root .. PATHSEP .. logger.session_id .. "-shutdown.log"
  local ok, err = system.set_shutdown_log(path)
  core.log_quiet("Shutdown diagnostics: %s", ok and path or tostring(err))
  logger:flush()
  system.log_shutdown("exit accepted project=" .. tostring(core.root_project() and core.root_project().path))
end


function core.exit(quit_fn, force)
  if force then
    if core.quit_pending then
      core.quit_pending = false
      system.project_close_decision("accepted")
      core.log_quiet("Project close decision: accepted")
    end
    core.begin_shutdown_diagnostics()
    system.log_shutdown("temporary file cleanup begin")
    core.delete_temp_files()
    system.log_shutdown("temporary file cleanup end; Project removal begin")
    while #core.projects > 1 do core.remove_project(core.projects[#core.projects]) end
    system.log_shutdown("Project removal end; App State save begin")
    core.save_app_state()
    system.log_shutdown("App State save end; exit callback begin")
    quit_fn()
    -- An exit from a background coroutine must leave background-only scheduling.
    core.redraw = true
    system.log_shutdown("exit callback end")
  else
    core.confirm_close_buffers(core.buffers, core.exit, nil, quit_fn, true)
  end
end


function core.quit(force, exit_code)
  if not force then
    if not core.begin_quit() then return end
    core.confirm_close_buffers(core.buffers, core.quit, core.cancel_quit, true, exit_code)
    return
  end
  core.log_quiet("Shutdown requested: quit force=%s time=%.6f", tostring(force), system.get_time())
  if core.session_log then core.session_log:flush() end
  if type(exit_code) == "number" then
    core.exit_status = exit_code
  end
  core.exit(function() core.quit_request = true end, force)
  core.cancel_quit()
end


function core.restart()
  core.log_quiet("Shutdown requested: restart time=%.6f", system.get_time())
  if core.session_log then core.session_log:flush() end
  core.exit(function()
    core.restart_request = true
    core.window:_persist()
  end)
end

function core.prepare_update()
  core.log_quiet("Update requested: save Workspace and keep Terminal Sessions")
  -- Use Workspace exit without the normal Terminal quit confirmation.
  if not core.begin_quit() then return end
  core.confirm_close_buffers(core.buffers, core.exit, core.cancel_quit, function()
    core.window:_persist()
    core.quit_request = true
  end, true)
end


local function require_lua_plugin(plugin)
  return require("plugins." .. plugin.name)
end


local function load_lua_plugin_if_exists(plugin)
  -- A Project module on a Machine does not run on this PC.
  if require("core.fs").on_machine(plugin.file) then
    core.log_quiet("Skipped the Project module of a Project on a Machine: %s", plugin.file)
    return
  end
  if system.get_file_info(plugin.file) then
    return dofile(plugin.file)
  end
end


function core.parse_plugin_details(path, file, mod_version_regex, priority_regex)
  local f = io.open(file, "r")
  if not f then return false end
  local priority = false
  local version_match = false
  local major, minor, patch

  for line in f:lines() do
    local header_found = false

    major, minor, patch = mod_version_regex:match(line)
    major = tonumber(major)
    if major then
      minor, patch = tonumber(minor) or 0, tonumber(patch) or 0

      if
        major == MOD_VERSION_MAJOR
        and
        minor <= MOD_VERSION_MINOR
        and
        (minor < MOD_VERSION_MINOR or patch <= MOD_VERSION_PATCH)
      then
        version_match = true
      end

      priority = priority_regex:match(line)
      if priority then priority = tonumber(priority) end

      header_found = true
    end

    if header_found then
      break
    end
  end
  f:close()
  local version = major and {major, minor, patch} or {}
  return {
    name = common.basename(path),
    file = file,
    version_match = version_match,
    version = version,
    priority = priority or 100,
    version_string = major and table.concat(version, ".") or "unknown"
  }
end


local mod_version_regex =
  regex.compile([[--.*mod-version:\s*(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:$|\s)]])
local priority_regex = regex.compile([[\-\-.*priority\s*:\s*(\-?[\d\.]+)]])
function core.get_plugin_details(path)
  return startup_measure("inspect_plugin", function()
    local info = system.get_file_info(path)
    local file = path
    if info ~= nil and info.type == "dir" then
      file = path .. PATHSEP .. "init.lua"
      info = system.get_file_info(file)
    end
    local details = info and core.parse_plugin_details(path:gsub("%.lua$", ""), file, mod_version_regex, priority_regex)
    if details then details.load = require_lua_plugin end
    return details
  end, "path=" .. tostring(path))
end


core.plugin_list = {}
-- Can be called from within plugins; don't insert things lower than your own priority.
function core.add_plugins(plugins)
  for i,v in ipairs(plugins) do table.insert(core.plugin_list, v) end

  -- sort by priority or name for plugins that have same priority
  table.sort(core.plugin_list, function(a, b)
    if a.priority ~= b.priority then
      return a.priority < b.priority
    end
    return a.name < b.name
  end)
end


local function env_disabled_plugin_names()
  local value = os.getenv("ANVIL_DISABLE_PLUGINS") or os.getenv("ANVIL_TEST_DISABLE_PLUGINS")
  if not value or value == "" then return {} end
  local disabled = {}
  for name in value:gmatch("[^,;]+") do
    name = name:lower():match("^%s*(.-)%s*$")
    if name ~= "" then disabled[name] = true end
  end
  return disabled
end

function core.load_plugins()
  local no_errors = true
  local env_disabled_plugins = env_disabled_plugin_names()
  local refused_list = {
    userdir = {dir = USERDIR, plugins = {}},
    datadir = {dir = DATADIR, plugins = {}},
  }
  local defaults_plugin = core.get_plugin_details(
    DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "anvil_defaults.lua"
  )
  local files, ordered = {}, {
    { priority = -2, load = load_lua_plugin_if_exists, version_match = true, file = USERDIR .. PATHSEP .. "init.lua", name = "User Module" },
    { priority = -1, load = load_lua_plugin_if_exists, version_match = true, file = core.root_project().path .. PATHSEP .. ".anvil_project.lua", name = "Project Module" }
  }
  for _, root_dir in ipairs {DATADIR, USERDIR} do
    local plugin_dir = root_dir .. PATHSEP .. "plugins"
    local plugin_names = startup_measure("scan_plugin_directory", function()
      return system.list_dir(plugin_dir) or {}
    end, "path=" .. plugin_dir)
    for _, filename in ipairs(plugin_names) do
      if not files[filename] then
        local details = core.get_plugin_details(plugin_dir .. PATHSEP .. filename)
        if details and details.name ~= "anvil_defaults" then table.insert(ordered, details) end
      end
      -- user plugins will always replace system plugins
      files[filename] = plugin_dir
    end
  end
  startup_measure("order_plugins", function() core.add_plugins(ordered) end,
    "count=" .. tostring(#ordered))

  local function reject_plugin_version(plugin)
    core.log_quiet(
      "Version mismatch for plugin %q[%s] from %s",
      plugin.name,
      plugin.version_string,
      common.dirname(plugin.file)
    )
    local rlist = plugin.file:find(USERDIR, 1, true) == 1
      and 'userdir' or 'datadir'
    table.insert(refused_list[rlist].plugins, plugin)
    if startup then startup.mark("plugin_refused", "name=" .. tostring(plugin.name)) end
  end

  local function load_plugin(plugin, plugin_config)
    local start = system.get_time()
    local ok, loaded_plugin = startup_measure(
      "load_plugin_" .. tostring(plugin.name),
      function()
        return core.try(plugin.load, plugin)
      end,
      string.format("file=%s priority=%s", tostring(plugin.file), tostring(plugin.priority))
    )
    if ok then
      local plugin_version = ""
      if plugin.version_string and  plugin.version_string ~= MOD_VERSION_STRING then
        plugin_version = "["..plugin.version_string.."]"
      end
      core.log_quiet(
        "Loaded plugin %q%s from %s in %.1fms",
        plugin.name,
        plugin_version,
        common.dirname(plugin.file),
        (system.get_time() - start) * 1000
      )
      if plugin_config and plugin_config.onload then
        startup_measure(
          "plugin_onload_" .. tostring(plugin.name),
          function() return core.try(plugin_config.onload, loaded_plugin) end
        )
      end
    else
      no_errors = false
      if startup then startup.mark("plugin_load_failed", "name=" .. tostring(plugin.name)) end
    end
    return ok, loaded_plugin
  end

  local function load_defaults_plugin()
    if not defaults_plugin then
      if startup then startup.mark("mandatory_plugin_missing", "name=anvil_defaults") end
      core.error("Mandatory first-party defaults plugin is missing: %s", DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "anvil_defaults.lua")
      no_errors = false
      return false
    end
    if not defaults_plugin.version_match then
      reject_plugin_version(defaults_plugin)
      if startup then startup.mark("mandatory_plugin_incompatible", "name=anvil_defaults") end
      core.error("Mandatory first-party defaults plugin has an incompatible mod-version")
      no_errors = false
      return false
    end

    defaults_plugin.load = load_lua_plugin_if_exists
    local ok, loaded_plugin = load_plugin(defaults_plugin)
    if ok then
      package.loaded["plugins.anvil_defaults"] = loaded_plugin or true
    else
      core.error("Mandatory first-party defaults plugin failed to load")
    end
    return ok
  end

  local load_start = system.get_time()
  local defaults_loaded = false
  for i = 1, #core.plugin_list do
    local plugin = core.plugin_list[i]
    if not defaults_loaded and plugin.priority >= 0 then
      if not load_defaults_plugin() then return false, refused_list end
      defaults_loaded = true
    end

    if not plugin.version_match then
      reject_plugin_version(plugin)
    elseif env_disabled_plugins[plugin.name:lower()] then
      core.log_quiet("Skipped plugin %q from ANVIL_DISABLE_PLUGINS", plugin.name)
      if startup then startup.mark("plugin_disabled", "name=" .. tostring(plugin.name) .. " reason=environment") end
    else
      local plugin_config = config.plugins[plugin.name]
      if plugin_config ~= false then
        load_plugin(plugin, plugin_config)
      elseif startup then
        startup.mark("plugin_disabled", "name=" .. tostring(plugin.name) .. " reason=config")
      end
    end
  end
  if not defaults_loaded and not load_defaults_plugin() then return false, refused_list end
  core.log_quiet(
    "Loaded all plugins in %.1fms",
    (system.get_time() - load_start) * 1000
  )
  return no_errors, refused_list
end


---Map newly introduced syntax symbols when missing from current color scheme.
---@param clear_new? boolean Only perform removal of new syntax symbols
map_new_syntax_colors = function(clear_new)
  ---Syntax hierarchy for detailed semantic token names.
  ---
  ---Keys are intentionally canonical and dotted from broad to granular:
  ---`type.class.default_library` falls back to `type.class`, then `type`.
  ---Themes can therefore color a broad parent once or override any child.
  local symbols_map = {
    -- symbols related to buffer comments and attributes
    ["annotation"]                 = { alt = "keyword",  dec = 30 },
    ["annotation.decorator"]       = { alt = "annotation" },
    ["annotation.function"]        = { alt = "function", dec = 30 },
    ["annotation.keyword2"]        = { alt = "keyword2", dec = 30 },
    ["annotation.literal"]         = { alt = "literal",  dec = 30 },
    ["annotation.number"]          = { alt = "number",   dec = 30 },
    ["annotation.operator"]        = { alt = "operator", dec = 30 },
    ["annotation.param"]           = { alt = "symbol",   dec = 30 },
    ["annotation.string"]          = { alt = "string",   dec = 30 },
    ["annotation.type"]            = { alt = "type",     dec = 30 },
    ["attribute"]                  = { alt = "annotation" },

    -- literals and constants
    ["boolean"]                    = { alt = "literal" },
    ["character"]                  = { alt = "string" },
    ["character.special"]          = { alt = "character" },
    ["constant"]                   = { alt = "number" },
    ["constant.builtin"]           = { alt = "constant" },
    ["constant.enum_member"]       = { alt = "constant" },
    ["constant.macro"]             = { alt = "constant" },
    ["float"]                      = { alt = "number" },

    -- keyword subgroups
    ["conditional"]                = { alt = "keyword" },
    ["conditional.ternary"]        = { alt = "operator" },
    ["debug"]                      = { alt = "comment" },
    ["define"]                     = { alt = "keyword" },
    ["error"]                      = { alt = style.error },
    ["exception"]                  = { alt = "keyword" },
    ["include"]                    = { alt = "keyword" },
    ["keyword.function"]           = { alt = "keyword" },
    ["keyword.modifier"]           = { alt = "keyword2" },
    ["keyword.operator"]           = { alt = "keyword" },
    ["keyword.return"]             = { alt = "keyword" },
    ["preproc"]                    = { alt = "keyword" },
    ["repeat"]                     = { alt = "keyword" },
    ["storageclass"]               = { alt = "keyword" },
    ["storageclass.lifetime"]      = { alt = "storageclass" },
    ["warning"]                    = { alt = style.warn },

    -- functions and callable things
    ["constructor"]                = { alt = "function" },
    ["function.abstract"]          = { alt = "function" },
    ["function.async"]             = { alt = "function" },
    ["function.call"]              = { alt = "function" },
    ["function.constructor"]       = { alt = "function" },
    ["function.declaration"]       = { alt = "function" },
    ["function.definition"]        = { alt = "function" },
    ["function.deprecated"]        = { alt = "function" },
    ["function.documentation"]     = { alt = "function" },
    ["function.event"]             = { alt = "function" },
    ["function.label"]             = { alt = "function" },
    ["function.macro"]             = { alt = "function" },
    ["function.method"]            = { alt = "function" },
    ["function.method.abstract"]   = { alt = "function.method" },
    ["function.method.async"]      = { alt = "function.method" },
    ["function.method.call"]       = { alt = "function.method" },
    ["function.method.declaration"] = { alt = "function.method" },
    ["function.method.definition"] = { alt = "function.method" },
    ["function.method.deprecated"] = { alt = "function.method" },
    ["function.method.static"]     = { alt = "function.method" },
    ["function.special"]           = { alt = "function" },
    ["method"]                     = { alt = "function.method" },
    ["method.call"]                = { alt = "function.method.call" },

    -- markup and tags
    ["doc_comment"]                = { alt = "comment" },
    ["doccomment"]                 = { alt = "comment" },
    ["markup"]                     = { alt = "keyword2" },
    ["markup.heading"]             = { alt = "markup" },
    ["metadata"]                   = { alt = "annotation" },
    ["markup.link"]                = { alt = "function" },
    ["markup.raw"]                 = { alt = "string" },
    ["tag"]                        = { alt = "markup" },
    ["tag.attribute"]              = { alt = "tag" },
    ["tag.delimiter"]              = { alt = "punctuation.delimiter" },

    -- punctuation
    ["punctuation"]                = { alt = "normal" },
    ["punctuation.bracket"]        = { alt = "punctuation" },
    ["punctuation.brackets"]       = { alt = "punctuation.bracket" },
    ["punctuation.delimiter"]      = { alt = "operator" },
    ["punctuation.special"]        = { alt = "operator" },

    -- strings
    ["string.escape"]              = { alt = "string" },
    ["string.regexp"]              = { alt = "string" },
    ["escape"]                     = { alt = "string.escape" },

    -- diff pseudo syntax
    ["text.diff.add"]              = { alt = style.good },
    ["text.diff.delete"]           = { alt = style.error },

    -- types
    ["type"]                       = { alt = "keyword2" },
    ["type.abstract"]              = { alt = "type" },
    ["type.builtin"]               = { alt = "type" },
    ["type.class"]                 = { alt = "type" },
    ["type.class.abstract"]        = { alt = "type.class" },
    ["type.class.declaration"]     = { alt = "type.class" },
    ["type.class.default_library"] = { alt = "type.class" },
    ["type.class.deprecated"]      = { alt = "type.class" },
    ["type.definition"]            = { alt = "type" },
    ["type.enum"]                  = { alt = "type" },
    ["type.enum.declaration"]      = { alt = "type.enum" },
    ["type.enum.default_library"]  = { alt = "type.enum" },
    ["type.enum.deprecated"]       = { alt = "type.enum" },
    ["type.interface"]             = { alt = "type" },
    ["type.interface.abstract"]    = { alt = "type.interface" },
    ["type.interface.declaration"] = { alt = "type.interface" },
    ["type.interface.deprecated"]  = { alt = "type.interface" },
    ["type.namespace"]             = { alt = "type" },
    ["type.parameter"]             = { alt = "type" },
    ["type.qualifier"]             = { alt = "keyword.modifier" },
    ["type.struct"]                = { alt = "type" },
    ["type.struct.declaration"]    = { alt = "type.struct" },
    ["type.struct.default_library"] = { alt = "type.struct" },
    ["type.struct.deprecated"]     = { alt = "type.struct" },

    -- variables and object members
    ["field"]                      = { alt = "variable.field" },
    ["parameter"]                  = { alt = "variable.parameter" },
    ["property"]                   = { alt = "variable.property" },
    ["variable"]                   = { alt = "normal" },
    ["variable.builtin"]           = { alt = "variable" },
    ["variable.declaration"]       = { alt = "variable" },
    ["variable.definition"]        = { alt = "variable" },
    ["variable.field"]             = { alt = "variable.property" },
    ["variable.modification"]      = { alt = "variable" },
    ["variable.parameter"]         = { alt = "variable" },
    ["variable.property"]          = { alt = "variable" },
    ["variable.property.declaration"] = { alt = "variable.property" },
    ["variable.property.deprecated"] = { alt = "variable.property" },
    ["variable.property.modification"] = { alt = "variable.property" },
    ["variable.property.readonly"] = { alt = "variable.property" },
    ["variable.property.static"]   = { alt = "variable.property" },
    ["variable.readonly"]          = { alt = "variable" },
    ["variable.static"]            = { alt = "variable" },
  }

  local clear_names = {
    "class", "class_name", "interface", "label", "namespace",
  }

  if clear_new then
    for symbol_name in pairs(symbols_map) do
      style.syntax[symbol_name] = nil
    end
    for _, symbol_name in ipairs(clear_names) do
      style.syntax[symbol_name] = nil
    end
    return
  end

  local function copy_color(color)
    if type(color) ~= "table" then return nil end
    local copy = {}
    for i, value in ipairs(color) do copy[i] = value end
    return copy
  end

  local function fallback_parent(type_name)
    local entry = symbols_map[type_name]
    if entry and entry.alt then return entry, entry.alt end
    if type(type_name) == "string" then
      local parent = type_name:match("^(.+)%.[^.]+$")
      if parent then return nil, parent end
    end
  end

  local function resolve_syntax_color(syntax, type_name, seen)
    if type(type_name) ~= "string" then return rawget(syntax, type_name) end
    local existing = rawget(syntax, type_name)
    if existing then return existing end
    seen = seen or {}
    if seen[type_name] then return nil end
    seen[type_name] = true

    local entry, parent = fallback_parent(type_name)
    if not parent then return nil end

    local color
    if type(parent) == "table" then
      color = parent
    elseif type(parent) == "string" then
      color = resolve_syntax_color(syntax, parent, seen)
    end
    if not color then return nil end

    if entry and entry.dec then
      color = common.darken_color(copy_color(color), entry.dec)
    elseif entry and entry.inc then
      color = common.lighten_color(copy_color(color), entry.inc)
    end
    return color
  end

  setmetatable(style.syntax, {
    __index = function(syntax, type_name)
      return resolve_syntax_color(syntax, type_name)
    end
  })
end


function core.bump_render_style_generation(reason)
  core.render_style_generation = (core.render_style_generation or 0) + 1
  core.redraw = true
  core.last_render_style_generation_reason = reason
  return core.render_style_generation
end


function core.reload_module(name, options)
  local old = package.loaded[name]
  local is_color_scheme = name:match("^colors%..*")

  -- Every color scheme is layered over colors.default so first-party style
  -- keys always have baseline values when users switch themes.
  if is_color_scheme then
    for key in pairs(core.theme_edit_custom_syntax or {}) do style.syntax[key] = nil end
    core.theme_edit_custom_syntax = {}
    setmetatable(style.syntax, nil)
    map_new_syntax_colors(true)
    if name ~= "colors.default" then
      package.loaded["colors.default"] = nil
      require "colors.default"
    end
  end

  package.loaded[name] = nil
  local new = require(name)
  if type(old) == "table" then
    for k, v in pairs(new) do old[k] = v end
    package.loaded[name] = old
  end
  -- map colors that may be missing on the new color scheme
  if is_color_scheme then
    local theme_name = name:sub(8)
    if theme_name == "default" then theme_name = "dark" end
    local theme_edits = require "core.theme_edits"
    local draft, err = options and options.theme_draft or theme_edits.load(theme_name)
    if err then core.error("%s", err) end
    local base = theme_edits.capture(style)
    theme_edits.apply(style, base, draft)
    core.color_theme_module = name
    core.theme_edit_custom_syntax = theme_edits.custom_syntax_keys(base, draft)
    map_new_syntax_colors()
    core.color_theme_generation = (core.color_theme_generation or 0) + 1
    core.bump_render_style_generation("color-theme-reload")
    if core.log_quiet then
      core.log_quiet(
        "Color theme generation %d after reloading %s",
        core.color_theme_generation,
        name
      )
    end
  end
end


function core.reload_absolute_module(filename)
  if system.get_file_info(filename) then
    return core.try(function()
      local fn, err = loadfile(filename)
      if not fn then error("Error when loading file:\n\t" .. err) end
      fn()
      core.project_module_loaded = true
      if filename:match("%.anvil_project") then
        core.log_quiet("Reloaded project module")
      elseif common.path_equals(filename, USERDIR .. PATHSEP .. "init.lua") then
        core.log_quiet("Reloaded user module")
      else
        core.log_quiet("Reloaded module '%s'", filename)
      end
    end)
  end
  return true
end


local function normalize_visited_filename(filename)
  if type(filename) == "table" then
    filename = filename.path
  end
  if type(filename) ~= "string" or filename == "" then return nil end
  local normalized = common.normalize_path(filename)
  if not normalized or normalized == "" then return nil end
  if not common.is_absolute_path(normalized) then
    normalized = system.absolute_path(normalized)
    if not normalized or normalized == "" then return nil end
    normalized = common.normalize_path(normalized)
  end
  return normalized
end

local function recent_file_entry(value, fallback_viewed)
  local filename = normalize_visited_filename(value)
  if not filename then return nil end
  local last_edited = tonumber(type(value) == "table" and value.last_edited)
  local info = not last_edited and require("core.project_files").info(filename) or nil
  return {
    path = filename,
    last_viewed = tonumber(type(value) == "table" and value.last_viewed) or fallback_viewed or os.time(),
    last_edited = last_edited or tonumber(info and info.modified),
  }
end

function core.recent_file_path(value)
  return normalize_visited_filename(value)
end

function core.prune_visited_files()
  local max_files = math.max(0, tonumber(config.max_visited_files) or 0)
  if max_files == 0 then
    core.visited_files = {}
    return core.visited_files
  end
  local pruned, seen = {}, {}
  local now = os.time()
  for index, value in ipairs(core.visited_files or {}) do
    local normalized = normalize_visited_filename(value)
    local key = normalized and common.path_compare_key(normalized)
    if key and not seen[key] then
      pruned[#pruned + 1] = recent_file_entry(value, now - index + 1)
      seen[key] = #pruned
      if #pruned >= max_files then break end
    elseif key and seen[key] and type(value) == "table" then
      local existing = pruned[seen[key]]
      existing.last_viewed = math.max(existing.last_viewed or 0, tonumber(value.last_viewed) or 0)
      local duplicate_last_edited = tonumber(value.last_edited)
      if duplicate_last_edited and (not existing.last_edited or duplicate_last_edited > existing.last_edited) then
        existing.last_edited = duplicate_last_edited
      end
    end
  end
  core.visited_files = pruned
  return pruned
end

function core.set_visited(filename, when)
  filename = normalize_visited_filename(filename)
  if not filename then return end
  local key = common.path_compare_key(filename)
  local visited = core.visited_files or {}
  local previous
  for i = #visited, 1, -1 do
    local path = normalize_visited_filename(visited[i])
    if path and common.path_compare_key(path) == key then
      previous = recent_file_entry(visited[i]) or previous
      table.remove(visited, i)
    end
  end
  local info = not (previous and previous.last_edited) and require("core.project_files").info(filename) or nil
  table.insert(visited, 1, {
    path = filename,
    last_viewed = tonumber(when) or os.time(),
    last_edited = previous and previous.last_edited or tonumber(info and info.modified),
  })
  core.visited_files = visited
  core.prune_visited_files()
end

function core.set_recent_file_edited(filename, when)
  filename = normalize_visited_filename(filename)
  if not filename then return end
  local key = common.path_compare_key(filename)
  for _, entry in ipairs(core.visited_files or {}) do
    local path = normalize_visited_filename(entry)
    if path and common.path_compare_key(path) == key and type(entry) == "table" then
      entry.last_edited = tonumber(when) or os.time()
      return entry
    end
  end

  core.prune_visited_files()
  for _, entry in ipairs(core.visited_files or {}) do
    if common.path_compare_key(entry.path) == key then
      entry.last_edited = tonumber(when) or os.time()
      return entry
    end
  end

  local timestamp = tonumber(when) or os.time()
  table.insert(core.visited_files, 1, {
    path = filename,
    last_viewed = timestamp,
    last_edited = timestamp,
  })
  core.prune_visited_files()
  return core.visited_files[1]
end


local function focus_view_label(view)
  if not view then return "nil" end
  local label_ok, label = pcall(tostring, view)
  label = label_ok and label or "unprintable-view"
  local type_name = tostring(view.type_name or "unknown")
  if label == "" then label = type_name end
  local buffer_name
  if view.buffer and view.buffer.get_name then
    local name_ok, name = pcall(view.buffer.get_name, view.buffer)
    if name_ok then buffer_name = name end
  end
  return string.format("%s<%s%s>", label, type_name,
    buffer_name and " buffer=" .. tostring(buffer_name) or "")
end

function core.focus_change_context(stack_level)
  local info = debug.getinfo((stack_level or 1) + 1, "Sl")
  return {
    source = info and string.format("%s:%d", info.short_src, info.currentline) or "unknown"
  }
end

local function focus_source(context)
  if context and context.source then return context.source end
  local info = debug.getinfo(3, "Sl")
  return info and string.format("%s:%d", info.short_src, info.currentline) or "unknown"
end

function core.set_active_view(view, focus_context)
  assert(view, "Tried to set active view to nil")
  local feedback_kind = focus_context and focus_context.feedback or core.focus_feedback_source
  local view_changed = view ~= core.active_view
  -- Reset the IME even if the focus didn't change. Clear composition on
  -- the previous input window before moving focus to another native window.
  local previous_window = core.active_window or core.window
  local input_window = core.event_window or core.window
  local previous_event_window = core.event_window
  core.event_window = previous_window
  ime.stop()
  core.event_window = previous_event_window
  if previous_window and previous_window ~= input_window then
    system.text_input(previous_window, false)
  end
  local input_window_changed = input_window and input_window ~= core.active_window
  if input_window_changed then
    core.active_window = input_window
    system.text_input(input_window, view:supports_text_input())
  end
  if view ~= core.active_view then
    core.active_window = input_window
    if input_window and not input_window_changed then system.text_input(input_window, view:supports_text_input()) end
    if core.active_view and core.active_view.force_focus then
      core.next_active_view = view
      return
    end
    core.next_active_view = nil
    local old_active_view = core.active_view
    if old_active_view and old_active_view.extends and old_active_view:extends(TextView)
    and old_active_view.buffer and old_active_view.owns_buffer_selection_mirror
    and old_active_view:owns_buffer_selection_mirror()
    and not old_active_view.buffer.bound_selection_view then
      old_active_view:capture_selection_state()
    end
    if view.buffer and view.buffer.abs_filename then
      core.set_visited(view.buffer.abs_filename)
    end
    core.last_active_view = old_active_view
    core.active_view = view
    if view.buffer and view.buffer.check_machine_file_on_focus then view.buffer:check_machine_file_on_focus() end
    if core.blink_reset then
      core.blink_reset()
    else
      core.blink_start = system.get_time()
      core.blink_timer = core.blink_start
    end
    core.log_quiet(
      "Focus change: from=%s to=%s source=%s event=%s window=%s",
      focus_view_label(old_active_view), focus_view_label(view),
      focus_source(focus_context),
      core.current_event_context or "none",
      tostring(core.event_window or core.window)
    )
    if view.extends and view:extends(TextView) and view.buffer and view.become_selection_mirror_owner then
      view:become_selection_mirror_owner()
    end
  end
  -- Focus return to the same View must keep a pending numbered request.
  if core.root_panel and (view_changed or feedback_kind) then
    core.root_panel.focus_feedback_kind = feedback_kind
  end
  if
    core.active_view:extends(TextView)
    and
    core.active_view.buffer and core.active_view.buffer.abs_filename
  then
    local project = core.current_project(
      core.active_view.buffer.abs_filename
    )
    -- A Project on a Machine has no local folder to change to.
    if project and not require("core.fs").on_machine(project.path) then system.chdir(project.path) end
  end
end


function core.show_title_bar(show)
  core.title_bar.visible = show
end

local next_thread_id = 0

local function add_thread(f, weak_ref, background, ...)
  local key = weak_ref
  if not key then
    -- Returned scheduler keys are public handles (for example, wake_thread
    -- accepts one). Never derive them from the array length: removing an
    -- earlier coroutine must not shift the identity of every later thread.
    repeat
      next_thread_id = next_thread_id + 1
      key = next_thread_id
    until core.threads[key] == nil
  end
  local args = {...}
  local fn = function() return core.try(f, table.unpack(args)) end
  local info = debug.getinfo(2, "Sl")
  local loc = string.format("%s:%d", info.short_src, info.currentline)
  core.threads[key] = {
    cr = coroutine.create(fn), wake = 0, background = background, loc = loc
  }
  if background then
    core.background_threads = core.background_threads + 1
  end
  if core.startup_trace_active and startup then
    startup.thread_scheduled(key, loc, background)
  end
  return key
end

function core.add_thread(f, weak_ref, ...)
  return add_thread(f, weak_ref, nil, ...)
end

function core.add_background_thread(f, weak_ref, ...)
  return add_thread(f, weak_ref, true, ...)
end

---Make an existing scheduler thread eligible to run immediately.
---@param key any The key returned by core.add_thread or core.add_background_thread.
---@return boolean woke True when the thread still exists.
function core.wake_thread(key)
  local thread = core.threads[key]
  if not thread then return false end
  thread.wake = 0
  return true
end


function core.push_clip_rect(x, y, w, h)
  local x2, y2, w2, h2 = table.unpack(core.clip_rect_stack[#core.clip_rect_stack])
  local r, b, r2, b2 = x+w, y+h, x2+w2, y2+h2
  x, y = math.max(x, x2), math.max(y, y2)
  b, r = math.min(b, b2), math.min(r, r2)
  w, h = r-x, b-y
  table.insert(core.clip_rect_stack, { x, y, w, h })
  renderer.set_clip_rect(x, y, w, h)
end


function core.pop_clip_rect()
  table.remove(core.clip_rect_stack)
  local x, y, w, h = table.unpack(core.clip_rect_stack[#core.clip_rect_stack])
  renderer.set_clip_rect(x, y, w, h)
end

-- legacy interface
function core.root_project() return core.projects[1] end
function core.normalize_to_project_dir(path) return core.root_project():normalize_path(path) end
function core.project_absolute_path(path) return core.root_project():absolute_path(path) end

-- Whether `path` is the Scratch Project's folder. The shell makes it and lists it in every Project Sidebar.
function core.is_scratch_project(path)
  return common.path_equals(path, USERDIR .. PATHSEP .. "scratch")
end

local function close_buffer_view(buffer)
  core.add_thread(function()
    local panes = require "core.panes"
    for _, pane in ipairs(panes.ordered()) do
      if pane.current_view.buffer == buffer then panes.close(pane) end
    end
  end)
end

function core.clear_active_view(view)
  if view and core.active_view ~= view then return false end
  local old = core.active_view
  if not old then return false end
  if core.window then system.text_input(core.window, false) end
  core.last_active_view = old
  core.active_view = nil
  core.next_active_view = nil
  core.redraw = true
  core.log_quiet("Focus diagnostics: cleared active View")
  return true
end

local function filename_has_control_chars(filename)
  return type(filename) == "string" and filename:find("[%z\1-\31]") ~= nil
end

local function file_open_begin(path, source)
  local perf = package.loaded["core.perf"]
  return perf and perf.file_open_begin and perf.file_open_begin(path, source)
end

local function file_open_stage_begin(name)
  local perf = package.loaded["core.perf"]
  return perf and perf.file_open_stage_begin and perf.file_open_stage_begin(name)
end

local function file_open_stage_end(token)
  if not token then return end
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_stage_end then perf.file_open_stage_end(token) end
end

local function file_open_mark(name, detail)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_mark then perf.file_open_mark(name, detail) end
end

local function file_open_attach_view(view)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_attach_view then perf.file_open_attach_view(view) end
end

local function file_open_fail(reason)
  local perf = package.loaded["core.perf"]
  if perf and perf.file_open_fail then perf.file_open_fail(reason) end
end

function core.open_buffer(filename, opts)
  opts = opts or {}
  local function loaded(ok, err, request)
    if not ok and request.status == "failed" then
      core.error("Cannot load %s: %s", filename, err)
    end
  end
  local operation = filename and file_open_begin(filename, "core.open_buffer")
  local total_stage = operation and file_open_stage_begin("core_open_buffer")
  local machine = require("core.fs").machine ~= nil
  local new_file = true
  local abs_filename
  local close_textview = false
  local file_size = 0
  if filename then
    if filename_has_control_chars(filename) then
      core.log_quiet("Refusing to open filename with control characters: %q", filename)
      error(string.format("invalid filename: %q", filename))
    end
    -- normalize filename and set absolute filename then
    -- try to find existing buffer for filename
    local path_stage = file_open_stage_begin("buffer_path_resolution")
    filename = core.root_project():normalize_path(filename)
    abs_filename = core.root_project():absolute_path(filename)
    file_open_stage_end(path_stage)
    if filename_has_control_chars(filename) or filename_has_control_chars(abs_filename) then
      core.log_quiet("Refusing to open normalized filename with control characters: %q", abs_filename or filename)
      error(string.format("invalid filename: %q", abs_filename or filename))
    end
    local stat_stage = file_open_stage_begin("buffer_file_stat")
    -- The Machine has the file. Its load finds out if the file exists.
    local file_info = not machine and system.get_file_info(abs_filename)
    file_open_stage_end(stat_stage)
    file_size = file_info and file_info.size or 0
    new_file = not file_info and not machine
    if file_info and file_info.size > config.file_size_limit * 1e6 then
      local size = file_info.size / 1024 / 1024
      core.error(
        "File '%s' with size %0.2fMB exceeds config.file_size_limit of %sMB",
        filename, size, config.file_size_limit
      )
      close_textview = true
      filename = nil
      abs_filename = nil
      new_file = true
    end
    local existing = core.buffer_registry:find(abs_filename)
    if existing then
      if existing.load_error or (existing:is_loading() and not opts.background and not machine) then
        if opts.background or machine then
          existing:load_async(abs_filename, loaded)
        else
          existing:load(abs_filename)
          existing.new_file = false
          existing:clean()
        end
      end
      if close_textview then close_buffer_view(existing) end
      file_open_mark("existing_buffer", abs_filename)
      file_open_stage_end(total_stage)
      return existing
    end
  end
  -- no existing buffer for filename; create new
  local construct_stage = file_open_stage_begin("buffer_construct")
  -- Ordinary UI opens can prepare large files without blocking input. Callers
  -- that need immediate contents keep the synchronous Buffer contract.
  -- A Machine file always loads in the background, because the network can be slow.
  local background = machine and filename ~= nil
    or opts.background == true and not new_file and file_size >= 16 * 1024 * 1024
  local buffer = Buffer(filename, abs_filename, new_file or background)
  file_open_stage_end(construct_stage)
  core.buffer_registry:register(buffer, abs_filename)
  if background then
    buffer.new_file = false
    buffer.loaded_file_size = file_size
    buffer:load_async(abs_filename, loaded)
  end
  core.log_quiet(filename and "Opened buffer \"%s\"" or "Opened new buffer", filename)
  if close_textview then close_buffer_view(buffer) end
  if operation then
    file_open_mark("buffer_created", string.format("lines=%d bytes=%d", #buffer.lines, file_size))
  end
  file_open_stage_end(total_stage)
  return buffer
end


---Open generated text in a named read-only Text View.
---@param text string Text to present
---@param opts? table View name and Pane placement options
---@return core.textview? view
---@return core.pane|string? pane_or_error
function core.open_text(text, opts)
  opts = opts or {}
  local view, pane_or_error = require("core.panes").place(function()
    return TextView.from_text(text, opts)
  end, opts)
  if view then
    core.log_quiet("Opened read-only text %q", view:get_name())
  end
  return view, pane_or_error
end


function core.get_views_referencing_buffer(buffer)
  local res = {}
  local seen = {}
  local pane_manager = require "core.panes"
  for _, pane in ipairs(pane_manager.ordered()) do
    for _, view in ipairs(pane_manager.views(pane)) do
      if view.buffer == buffer and not seen[view] then
        seen[view] = true
        table.insert(res, view)
      end
    end
  end
  return res
end


---@param filename string
---@param opts? table
---@return core.imageview? image_view
function core.open_image(filename, opts)
  ---@cast ImageView core.imageview
  if ImageView.is_supported(filename) then
    local abs_filename = core.root_project():absolute_path(filename)
    -- A Machine's image loads after the View opens.
    local remote = require("core.fs").on_machine(abs_filename)
    if not remote then
      local file = io.open(abs_filename)
      if not file then return false end
      file:close()
    end

    local view, err = require("core.panes").place(function()
      local image = ImageView(abs_filename)
      if not image.image and not image.loading then error(image.errmsg or "image load failed") end
      return image
    end, opts or {})
    if not view then core.error("Image could not be loaded: %s", tostring(err)) end
    return view
  end
end


local executable_extensions = { exe = true, com = true, msi = true, scr = true }

---Ask how to open a binary file. The default app runs a program.
---This PC's apps cannot reach a Machine's file, so they get a downloaded copy. A program stays closed, because it
---can need the other files of its folder.
local function ask_binary_open(abs_filename, opts)
  local extension = (abs_filename:match("%.([^%.\\/]+)$") or ""):lower()
  core.log_quiet("Binary file: asking how to open %s", abs_filename)
  local options
  if require("core.fs").on_machine(abs_filename) then
    options = { { text = "Download and Show in Explorer", action = "download" } }
    if not require("core.system_link").can_run_program(abs_filename) then
      table.insert(options, 1, { text = "Download and Open", action = "download_open" })
    end
    options[#options + 1] = { text = "Open as Text", action = "text" }
  else
    options = {
      { text = executable_extensions[extension] and "Run" or "Open with Default App", action = "system" },
      { text = "Open as Text", action = "text" },
      { text = "Show in File Explorer", action = "show_in_folder" },
    }
  end
  options[1].default_yes = true
  options[#options + 1] = { text = "Cancel", action = "cancel", default_no = true }
  core.nag_view:show(
    "Binary File",
    string.format("How do you want to open \"%s\"?", common.basename(abs_filename)),
    options,
    function(option)
      core.log_quiet("Binary file: chose %s for %s", option.action, abs_filename)
      if option.action == "download" or option.action == "download_open" then
        require("core.machine_download").start(abs_filename, option.action == "download_open")
      elseif option.action == "system" then
        if not common.open_in_system(abs_filename) then core.error("Could not open %s", abs_filename) end
      elseif option.action == "text" then
        core.open_file(abs_filename, common.merge(opts, { as_text = true }))
      elseif option.action == "show_in_folder" then
        if not common.show_in_folder(abs_filename) then
          core.error("Could not show the file in its folder: %s", abs_filename)
        end
      end
    end
  )
end


-- Reads the start of a Machine's file, then opens it as text or asks how to open it.
local function open_unknown_machine_file(abs_filename, opts)
  local panes = require "core.panes"
  opts = common.merge(opts)
  local current = (opts.placement or "current") == "current"
  local active = panes.active()
  local pane = opts.pane and panes.find(opts.pane) or active
  local view = pane and pane.current_view
  local keeps_focus = opts.focus == false or opts.preserve_focus
  require("core.fs").read_part(abs_filename, 0, 8000, function(err, bytes)
    -- The user went on during the wait. Do not replace another View or take focus back.
    if current and (pane and (panes.find(pane.id) ~= pane or pane.current_view ~= view)
        or not keeps_focus and panes.active() ~= active) then
      core.log_quiet("Machine file open discarded after navigation: %s", abs_filename)
      return
    end
    if bytes and common.is_binary(bytes) then return ask_binary_open(abs_filename, opts) end
    -- The load of the Buffer reports an error of the Machine.
    if err then core.log_quiet("Machine file type is unknown: %s: %s", abs_filename, tostring(err.message or err.code)) end
    core.open_file(abs_filename, common.merge(opts, { pane = current and pane or opts.pane, as_text = true }))
  end)
end


---Opens the given file path in its appropriate View in the Root Panel.
---A binary file opens a dialog that asks how to open it, and the result is false.
---The result is also false for a Machine's file whose name does not tell its type. It opens after the Machine answers.
---`opts.as_text` opens a binary file as text without the dialog.
---`opts.as_table` opens a delimited file in Tabular Data Preview instead of the Editor.
---@param filename string Path to the file to open
---@param opts? table
---@return core.view|false|nil
function core.open_file(filename, opts)
  local operation = file_open_begin(filename, "core.open_file")
  local total_stage = operation and file_open_stage_begin("core_open_file")
  local path_stage = file_open_stage_begin("open_file_stat")
  local abs_filename = core.root_project():absolute_path(filename)
  local remote = require("core.fs").on_machine(abs_filename)
  local info = require("core.project_files").info(abs_filename)
  -- Before the Machine's file list arrives, a path counts as a file. A wrong path fails its load.
  if remote and not info then info = { type = "file" } end
  file_open_stage_end(path_stage)
  if info and info.type == "dir" then
    file_open_stage_end(total_stage)
    file_open_fail("directory")
    return nil, "cannot open a directory as a file"
  end
  -- A new image cannot start as text. Opening the path before its file exists is an error.
  if not info and ImageView.is_supported(abs_filename) then
    core.error("Image file not found: %s", abs_filename)
    file_open_stage_end(total_stage)
    file_open_fail("missing_image")
    return nil, "image file not found"
  end
  if info and ImageView.is_supported(abs_filename) then
    core.log_quiet("Opening image in Image View: %s", abs_filename)
    local view = core.open_image(abs_filename, opts)
    file_open_stage_end(total_stage)
    if view then file_open_attach_view(view) else file_open_fail("image_load") end
    return view
  end
  if info and not remote and not (opts and opts.as_text) and common.is_binary_file(abs_filename) then
    ask_binary_open(abs_filename, opts)
    file_open_stage_end(total_stage)
    file_open_fail("binary")
    return false
  end
  if remote and not (opts and (opts.as_text or opts.as_table)) and not core.buffer_registry:find(abs_filename)
      and not require("core.file_link_menu").is_text(abs_filename) then
    open_unknown_machine_file(abs_filename, opts)
    file_open_stage_end(total_stage)
    file_open_fail("machine_probe")
    return false
  end
  local result
  if opts and opts.as_table and not opts.as_text then
    result = table.pack(require("plugins.tabular_data_preview").open_file(filename, opts))
  else
    result = table.pack(core.root_panel:open_file(filename, opts))
  end
  local view = result[1]
  file_open_stage_end(total_stage)
  if view then file_open_attach_view(view) else file_open_fail("no_view") end
  return table.unpack(result, 1, result.n)
end


-- An Open with no explicit destination can select another Project. Use the live Sidebar model, including Dormant
-- Projects, and let the shell open the file when that Project is ready. False means the caller should open locally.
function core.try_open_file_in_project(filename, opts)
  if not core.project_sidebar then return false end
  local root = core.root_project()
  local file = root:absolute_path(filename)
  if require("core.fs").machine_file(file) then return false end

  local best, depth = nil, common.path_belongs_to(file, root.path) and #common.path_compare_key(root.path) or 0
  for _, project in ipairs(core.project_sidebar) do
    if project.exists and project.state ~= "closing" and project.state ~= "failed"
      and common.is_absolute_path(project.path) and common.path_belongs_to(file, project.path) then
      local length = #common.path_compare_key(project.path)
      if length > depth then best, depth = project.path, length end
    end
  end
  if not best then return false end
  return system.pane_request("select", best, common.serialize({
    action = "open_file", file = file, line = opts and opts.line, col = opts and opts.col,
    placement = opts and opts.placement,
  }, {escape = true}))
end


function core.custom_log(level, show, backtrace, fmt, ...)
  local ok, text = pcall(string.format, fmt, ...)
  if not ok then
    local parts = { tostring(fmt) }
    for i = 1, select("#", ...) do
      parts[#parts + 1] = tostring(select(i, ...))
    end
    text = table.concat(parts, " ") .. " (log format error: " .. tostring(text) .. ")"
  end
  if show then
    local s = style.log[level]
    if core.status_bar then
      core.status_bar:show_message(s.icon, s.color, text)
    end
  end

  local info = debug.getinfo(2, "Sl")
  local at = string.format("%s:%d", info.short_src, info.currentline)
  local item = {
    level = level,
    text = text,
    time = os.time(),
    at = at,
    info = backtrace and debug.traceback("", 2):gsub("\t", "")
  }
  local session_log = core.session_log
  if session_log then
    local ok, written = pcall(session_log.write, session_log, level, text, at)
    if not ok or not written then
      pcall(session_log.close, session_log)
      core.session_log = nil
    end
  end
  table.insert(core.log_items, item)
  if #core.log_items > config.max_log_items then
    table.remove(core.log_items, 1)
  end
  return item
end


function core.log(...)
  return core.custom_log("INFO", true, false, ...)
end


function core.log_quiet(...)
  return core.custom_log("INFO", false, false, ...)
end

function core.warn(...)
  return core.custom_log("WARN", true, true, ...)
end

function core.error(...)
  return core.custom_log("ERROR", true, true, ...)
end


function core.get_log(i)
  if i == nil then
    local r = {}
    for _, item in ipairs(core.log_items) do
      table.insert(r, core.get_log(item))
    end
    return table.concat(r, "\n")
  end
  local item = type(i) == "number" and core.log_items[i] or i
  local text = string.format("%s [%s] %s at %s", os.date(nil, item.time), item.level, item.text, item.at)
  if item.info then
    text = string.format("%s\n%s\n", text, item.info)
  end
  return text
end


function core.try(fn, ...)
  local err
  local ok, res = xpcall(fn, function(msg)
    local item = core.error("%s", msg)
    item.info = debug.traceback("", 2):gsub("\t", "")
    if core.session_log then
      pcall(core.session_log.write, core.session_log, "TRACE", item.info, item.at)
    end
    if core.startup_trace_active and startup then
      startup.mark("core_try_error", "message=" .. tostring(msg) .. " at=" .. tostring(item.at))
    end
    err = msg
  end, ...)
  if ok then
    return true, res
  end
  return false, err
end

local function modifier_summary(event)
  if type(event) ~= "table" then return "none" end
  local modifiers = {}
  for _, name in ipairs { "ctrl", "shift", "alt", "gui", "altgr" } do
    if event[name] then modifiers[#modifiers + 1] = name end
  end
  return #modifiers > 0 and table.concat(modifiers, "+") or "none"
end

local function event_summary(type, ...)
  if type == "keypressed" or type == "keyreleased" then
    local key, event = ...
    return string.format("%s key=%s modifiers=%s", type, tostring(key), modifier_summary(event))
  elseif type == "mousepressed" or type == "mousereleased" then
    local button, x, y, clicks = ...
    local target = core.root_panel and core.root_panel:view_at(x, y)
    return string.format("%s button=%s x=%s y=%s clicks=%s target=%s",
      type, tostring(button), tostring(x), tostring(y), tostring(clicks), focus_view_label(target))
  elseif type == "mousewheel" then
    local y, x = ...
    return string.format("mousewheel x=%s y=%s", tostring(x), tostring(y))
  elseif type == "textinput" then
    return string.format("textinput bytes=%d", #tostring((...)))
  end
  return tostring(type)
end

local function dispatch_modal_input(event, ...)
  local root = core.root_panel
  if not (root and root.dispatch_modal_input) then return false end
  return root:dispatch_modal_input(event, ...)
end

local input_window_has_focus

local function reset_input_modifiers(reason)
  if not (keymap and keymap.clear_modkeys) then return end
  if keymap.clear_modkeys() then
    core.log_quiet("Input focus: cleared stale modifiers reason=%s", tostring(reason))
  end
end

local function record_input_window_focus(has_focus, reason, force_reset)
  local changed = input_window_has_focus ~= nil and input_window_has_focus ~= has_focus
  input_window_has_focus = has_focus
  if changed or force_reset then reset_input_modifiers(reason) end
end

local function record_focus_input_event(type, ...)
  if type ~= "focusgained" and type ~= "keypressed" and type ~= "textinput" then return end
  local state = core.focus_diagnostics_event_state
  if not state then
    state = {
      focus_generation = 0,
      keypressed_since_focusgained = 0,
      textinput_since_focusgained = 0,
    }
    core.focus_diagnostics_event_state = state
  end

  if type == "focusgained" then
    state.focus_generation = state.focus_generation + 1
    state.last_focusgained_time = system.get_time()
    state.keypressed_since_focusgained = 0
    state.textinput_since_focusgained = 0
    state.last_key = nil
    state.last_textinput_bytes = nil
  elseif type == "keypressed" then
    local key = ...
    state.keypressed_since_focusgained = state.keypressed_since_focusgained + 1
    state.last_key = tostring(key)
  elseif type == "textinput" then
    local text = ...
    state.textinput_since_focusgained = state.textinput_since_focusgained + 1
    state.last_textinput_bytes = #tostring(text or "")
  end
end

function core.on_shell_lost()
  if core.shell_lost then return end
  core.shell_lost = true
  -- Save first, so a Project that no shell adopts keeps what a plain shell loss keeps.
  local ok, err = pcall(core.save_workspace)
  if not ok then core.log_quiet("Shell lost: Workspace save failed: %s", tostring(err)) end
  core.save_app_state()
  if system.await_shell_adoption() then
    core.log_quiet("Shell lost: Workspace saved; wait for the next shell to adopt this Project")
    return
  end
  core.on_shell_gone()
end

function core.on_shell_gone()
  core.log_quiet("Shell lost: save Workspace, detach Terminal Sessions, and exit now; named unsaved contents may be lost")
  -- Bypass interactive quit policy. Workspace exit saves and detaches Views.
  core.exit(function() core.quit_request = true end, true)
end

-- The adopting shell starts with none of this Project's shell-side state.
function core.on_shell_adopted()
  core.shell_lost = false
  core.log_quiet("Shell adopted this Project: shell pid=%s Window=%s", tostring(system.get_window_process_id()),
    tostring(system.get_anvil_window_id()))
  core.publish_project_sidebar()
  core.redraw = true
end

function core.on_event(type, ...)
  if type == "shelllost" then core.on_shell_lost(); return true end
  if type == "shellgone" then core.on_shell_gone(); return true end
  if type == "prepareupdate" then core.prepare_update(); return true end
  if type == "shelladopted" then core.on_shell_adopted(); return true end
  if type == "imagedecoded" then
    if require("core.wallpapers").receive() then core.redraw = true end
    return true
  end
  if core.shell_lost and (type == "quit" or type == "windowclosed") then return true end
  core.current_event_context = event_summary(type, ...)
  local button = ...
  core.focus_feedback_source = (type == "mousepressed" or type == "mousereleased")
    and button ~= "x" and button ~= "y" and "pointer" or nil
  record_focus_input_event(type, ...)
  local did_keymap = false
  local active = core.active_view
  local active_type = active and active.type_name
  local fuzzy_input_debug = active_type == "plugins.fuzzy_searcher"
  -- Diagnostic owners read keyboard events before keymap and IME processing.
  local owner = core.root_panel and core.root_panel:modal_input_owner()
  if owner and owner.on_raw_keyboard_event and
      (type == "keypressed" or type == "keyreleased"
        or type == "textinput" or type == "textediting") then
    owner:on_raw_keyboard_event(type, ...)
    core.current_event_context = nil
    core.focus_feedback_source = nil
    -- Do not discard the separate SDL textinput event after a captured key.
    return false
  end
  if type == "textinput" then
    if fuzzy_input_debug then
      local text = (...)
      core.log_quiet("Fuzzy input event: textinput active=%s supports_text_input=%s bytes=%d", tostring(active_type), tostring(active and active:supports_text_input()), #tostring(text or ""))
    end
    local modal, action = dispatch_modal_input("text_input", ...)
    if not modal or action == "target" then core.root_panel:on_text_input(...) end
  elseif type == "textediting" then
    if fuzzy_input_debug then
      local text, start, len = ...
      core.log_quiet("Fuzzy input event: textediting active=%s supports_text_input=%s bytes=%d start=%s len=%s", tostring(active_type), tostring(active and active:supports_text_input()), #tostring(text or ""), tostring(start), tostring(len))
    end
    local modal, action = dispatch_modal_input("ime_text_editing", ...)
    if not modal or action == "target" then ime.on_text_editing(...) end
  elseif type == "keypressed" then
    -- In some cases during IME composition input is still sent to us
    -- so we just ignore it.
    if ime.editing then
      core.current_event_context = nil
      core.focus_feedback_source = nil
      return false
    end
    local key, event = ...
    local modal, action = dispatch_modal_input("key_pressed", key, event)
    if modal and action ~= "keymap" then
      if action == "target" then core.root_panel:on_key_pressed(key, event) end
      -- SDL emits printable text separately through textinput only when the
      -- keypressed event remains unconsumed. "text" keeps the key from the
      -- target, but lets its text through to the modal owner.
      did_keymap = action ~= "target" and action ~= "text"
    else
      local modifier_key = key == "left ctrl" or key == "right ctrl"
        or key == "left shift" or key == "right shift"
        or key == "left alt" or key == "right alt"
        or key == "left gui" or key == "right gui"
        or key == "left windows" or key == "right windows"
      if not (event and event.altgr) or modifier_key then
        did_keymap = keymap.on_key_pressed(...)
      end
      if not did_keymap then
        did_keymap = core.root_panel:on_key_pressed(...) == true
      end
    end
  elseif type == "keyreleased" then
    keymap.on_key_released(...)
    local modal = dispatch_modal_input("key_released", ...)
    if not modal then core.root_panel:on_key_released(...) end
  elseif type == "mousemoved" then
    local modal = dispatch_modal_input("mouse_moved", ...)
    if not modal then core.root_panel:on_mouse_moved(...) end
  elseif type == "mousepressed" then
    local button = ...
    -- Pointer placement is immediate. Auxiliary buttons run navigation commands.
    if button ~= "x" and button ~= "y" then
      core.root_panel.caret_renderer:reset()
    end
    local modal = dispatch_modal_input("mouse_pressed", ...)
    if modal then
      did_keymap = true
    elseif button == "x" or button == "y" then
      did_keymap = keymap.on_mouse_pressed(...)
    elseif not core.root_panel:on_mouse_pressed(...) then
      did_keymap = keymap.on_mouse_pressed(...)
    end
  elseif type == "mousereleased" then
    local button = ...
    local modal = dispatch_modal_input("mouse_released", ...)
    if not modal and button ~= "x" and button ~= "y" then
      core.root_panel:on_mouse_released(...)
    end
  elseif type == "mouseleft" then
    local modal = dispatch_modal_input("mouse_left")
    if not modal then core.root_panel:on_mouse_left() end
  elseif type == "mousewheel" then
    local modal, action = dispatch_modal_input("mouse_wheel", ...)
    if modal then
      did_keymap = action == "keymap" and keymap.on_mouse_wheel(...) or true
    else
      local control_wheel = keymap.modkeys.ctrl or keymap.modkeys.cmd
      if control_wheel then
        did_keymap = keymap.on_mouse_wheel(...)
        if not did_keymap then core.root_panel:on_mouse_wheel(...) end
      elseif not core.root_panel:on_mouse_wheel(...) then
        did_keymap = keymap.on_mouse_wheel(...)
      end
    end
  elseif type == "touchpressed" then
    local modal = dispatch_modal_input("touch_pressed", ...)
    if not modal then core.root_panel:on_touch_pressed(...) end
  elseif type == "touchreleased" then
    local modal = dispatch_modal_input("touch_released", ...)
    if not modal then core.root_panel:on_touch_released(...) end
  elseif type == "touchmoved" then
    local modal = dispatch_modal_input("touch_moved", ...)
    if not modal then core.root_panel:on_touch_moved(...) end
  elseif type == "resized" then
    -- A hosted Project renders each configured size immediately. Uncapped frames would only delay the next size.
    if not system.is_hosted_surface() then core.window_resizing_until = system.get_time() + 0.20 end
    local window_mode = system.get_window_mode(core.window)
    if window_mode ~= "fullscreen" and window_mode ~= "maximized" then
      core.window_size = table.pack(system.get_window_size(core.window))
    -- check needed because fullscreen can be triggered twice
    elseif core.window_mode ~= "fullscreen" then
      core.prev_window_mode = core.window_mode
    end
    core.window_mode = window_mode
  elseif type == "minimized" or type == "maximized" or type == "restored" then
    local window_mode = system.get_window_mode(core.window)
    core.window_mode = window_mode
    if window_mode == "normal" then
      core.window_size = table.pack(system.get_window_size(core.window))
    end
    if type == "restored" then core.request_window_reactivation_repaint("restored") end
  elseif type == "exposed" then
    core.request_window_reactivation_repaint("exposed")
  elseif type == "dropbegin" then
    core.root_panel:on_drop_begin()
  elseif type == "dropmoved" then
    core.root_panel:on_drop_moved(...)
  elseif type == "dropcomplete" then
    core.root_panel:on_drop_complete()
  elseif type == "textdropped" then
    local modal = dispatch_modal_input("text_dropped", ...)
    if not modal then core.root_panel:on_text_dropped(...) end
  elseif type == "filedropped" then
    local modal = dispatch_modal_input("file_dropped", ...)
    if not modal then core.root_panel:on_file_dropped(...) end
  elseif type == "singleinstanceopen" then
    local filename, secondary_elapsed_ms, transport_ms = ...
    core.log_quiet("Native single-instance open: file=%s sender_elapsed=%.1fms transport=%.1fms", tostring(filename), tonumber(secondary_elapsed_ms) or -1, tonumber(transport_ms) or -1)
    if filename and system.get_file_info(filename) then
      system.raise_window(core.window)
      core.open_file(filename)
    end
  elseif type == "altnavigation" then
    core.log((...) and "Alt Navigation is on" or "Alt Navigation is off")
  elseif type == "projectsidebarchanged" then
    -- The selected Project uses the same live state as the Sidebar for numbered Pane commands.
    if core.request_project_sidebar() then
      core.log_quiet("Project Sidebar changed: refreshing numbered Pane state")
    end
  elseif type == "projectsidebar" then
    local request = core.project_sidebar_request
    if not request then return end
    local chunk, err = load(..., "=Project Sidebar", "t", {})
    local ok, page = pcall(chunk or function() error(err) end)
    if not ok or _G.type(page) ~= "table" or page.error then
      core.log_quiet("Project Sidebar snapshot rejected: %s", tostring(ok and page.error or page))
      core.project_sidebar_request = nil
      return
    end
    if request.revision and request.revision ~= page.revision then
      if system.get_time() - request.started >= 5 then core.project_sidebar_request = nil; return end
      request.items, request.offset, request.revision = {}, 0, nil
      system.request_project_sidebar(0)
      return
    end
    if page.offset ~= request.offset then return end
    request.revision = page.revision
    request.windows = page.windows
    for _, item in ipairs(page.items) do request.items[#request.items + 1] = item end
    if page.next < page.total then
      request.offset = page.next
      if not system.request_project_sidebar(page.next) then core.project_sidebar_request = nil end
    else
      local projects, by_id, closed = {}, {}, {}
      for _, item in ipairs(request.items) do
        if item.kind == "project" then
          item.terminals = {}
          -- The Project's own Pane report. A report that does not load shows no Tabs.
          local panes_chunk = _G.type(item.panes) == "string" and item.panes ~= ""
            and load("return " .. item.panes, "=Pane report", "t", {})
          local panes_ok, panes = pcall(panes_chunk or function() return {} end)
          item.panes = panes_ok and _G.type(panes) == "table" and panes or {}
          if _G.type(item.panes.closed) == "table" then
            closed[item.row_id] = {}
            for _, id in ipairs(item.panes.closed) do closed[item.row_id][id] = true end
          end
          projects[#projects + 1], by_id[item.row_id] = item, item
        elseif item.kind == "terminal" and by_id[item.row_id]
          and not (closed[item.row_id] and closed[item.row_id][item.id]) then
          local terminals = by_id[item.row_id].terminals
          terminals[#terminals + 1] = item
        end
      end
      -- A Project on a Machine reports its Machine's Terminal Sessions. This PC has no records of them.
      for _, project in ipairs(projects) do
        local listed = _G.type(project.panes.terminals) == "table" and project.panes.terminals or {}
        local known = {}
        for _, terminal in ipairs(project.terminals) do known[terminal.id] = true end
        for _, terminal in ipairs(listed) do
          if _G.type(terminal) == "table" and _G.type(terminal.id) == "string" and not known[terminal.id] then
            known[terminal.id] = true
            terminal.kind, terminal.row_id = "terminal", project.row_id
            project.terminals[#project.terminals + 1] = terminal
          end
        end
      end
      projects.status_limited, projects.revision = page.status_limited, page.revision
      projects.windows = request.windows
      core.project_sidebar, core.project_sidebar_request = projects, nil
      core.redraw = true
    end
  elseif type == "panerequest" then
    local text, x, y, request = ...
    require("core.pane_requests").perform(text, x, y)
    -- A rejected request also releases the shell's wait for the next frame.
    system.complete_pane_request(request)
    -- Publish the completed request even when it keeps the same Pane or fails.
    if request > 0 then require("core.pane_report").publish(false, true) end
    core.redraw = true
  elseif type == "dialogfinished" then
    local id, status, result, filter = ...
    local callback = core.active_file_dialogs[id]
    if not callback then
      core.error("Invalid dialog id %d", id)
    else
      core.active_file_dialogs[id] = nil
      callback(status, result, filter)
    end
  elseif type == "focusgained" then
    record_input_window_focus(true, "focusgained", true)
    require("core.machine_invite").offer()
    core.log_quiet(
      "Focus diagnostics: received focusgained event active=%s window_has_focus=%s",
      tostring(core.active_view), tostring(core.window and system.window_has_focus(core.window))
    )
    local function restore_focus_child(view)
      if not (view and view.get_focus_view) then return view end
      return view:get_focus_view() or view
    end
    local function activate_for_main_window(view)
      local focus = restore_focus_child(view)
      if not focus then return false end
      local previous_event_window = core.event_window
      core.event_window = core.window
      core.set_active_view(focus)
      core.event_window = previous_event_window
      if focus ~= view then
        core.log_quiet("Focus diagnostics: restored nested focus active=%s focus=%s", tostring(view), tostring(focus))
      end
      return true
    end
    if core.active_window ~= core.window then
      local pane = core.panes and core.panes.active()
      if pane and pane.current_view then
        activate_for_main_window(pane.current_view)
      else
        core.active_window = core.window
      end
    else
      activate_for_main_window(core.active_view)
    end
    core.blink_reset()
    core.log_quiet("Focus diagnostics: reset caret blink on focusgained")
    core.request_window_reactivation_repaint("focusgained")
    local buffer = core.active_view and core.active_view.buffer
    if buffer and buffer.check_machine_file_on_focus then buffer:check_machine_file_on_focus() end
  elseif type == "focuslost" then
    ime.stop()
    record_input_window_focus(false, "focuslost", true)
    core.log_quiet(
      "Focus diagnostics: received focuslost event active=%s window_has_focus=%s",
      tostring(core.active_view), tostring(core.window and system.window_has_focus(core.window))
    )
    core.root_panel:on_focus_lost(...)
  elseif type == "windowconfiguration" then
    core.log_quiet("Hosted window configuration changed: reset composition and Title Bar regions")
    ime.stop()
    ime.last_location = nil
    core.title_bar:on_window_configuration()
    core.redraw = true
  elseif type == "windowclose" then
    if not (owner and owner.on_window_close and owner:on_window_close()) then
      core.quit()
    end
  elseif type == "quit" then
    core.quit()
  end
  core.current_event_context = nil
  core.focus_feedback_source = nil
  return did_keymap
end


function core.get_view_title(view)
  local title = ""
  local project = core.projects[1]
  if view.get_filename and view:get_filename() then
    if view.buffer.abs_filename then
      local prj, is_open, belongs = core.current_project(view.buffer.abs_filename)
      if prj and is_open and belongs then
        project = prj
        title = common.relative_path(project.path, view.buffer.abs_filename)
        if view.buffer:should_show_dirty_marker() then title = title .. "*" end
      else
        title = view:get_filename()
      end
    else
      title = view:get_filename()
    end
  else
    project = {path = ""}
    title = view:get_name()
  end
  if title and title ~= "---" then
    if project.path == "" then return title end
    local machine = require "core.machine_project"
    return title .. " - " .. (machine.label(machine.folder_key(project.path)) or common.basename(project.path))
  end
  return ""
end


---Return the label supplied to the operating system for the Anvil window.
function core.get_window_title()
  local project = core.root_project and core.root_project()
  if project and project.path and project.path ~= "" then
    local machine = require "core.machine_project"
    return machine.label(machine.current) or common.basename(project.path)
  end
  return "Anvil"
end

local draw_stats_fps = 0
local draw_stats_avg = "0"
local draw_stats_co_max = "0"
local draw_stats_co_count = 0
local draw_stats_frames = {}
local draw_stats_cotimes = {}
local draw_stats_last_time = system.get_time()
local draw_stats_overlay_width = 0

---Draw some stats useful for troubleshooting.
---Called when config.draw_stats is enabled.
local function draw_stats()
  local x, y = 20 * SCALE, 30 * SCALE
  local font = style.font
  local c1, c2 = style.syntax.keyword, style.syntax.string
  local h = font:get_height()
  local color = {table.unpack(style.background)} color[4] = 200
  renderer.draw_rect(0, y - (10*SCALE), draw_stats_overlay_width, h * 4 + y, color)
  local x2 = renderer.draw_text(font, "FPS: ", x, y, c1)
  renderer.draw_text(font, draw_stats_fps, x2, y, c2)
  y = y + h + 3 * SCALE
  x2 = renderer.draw_text(font, "AVG: ", x, y, c1)
  renderer.draw_text(font, draw_stats_avg, x2, y, c2)
  y = y + h
  x2 = renderer.draw_text(font, "COTIME: ", x, y, c1)
  x2 = renderer.draw_text(font, draw_stats_co_max, x2, y, c2)
  y = y + h + 3 * SCALE
  draw_stats_overlay_width = x2 + x
  x2 = renderer.draw_text(font, "COCOUNT: ", x, y, c1)
  renderer.draw_text(font, draw_stats_co_count, x2, y, c2)
end

---Time it takes to render a single frame (value will be cap to 1000fps).
---@type number
local rendering_speed = 0.004

---End of the current run loop cycle. The loop polls window focus once per cycle.
---@type number
local cycle_end_time = 0

---Keep track of frame drops in order to decide if we should adjust the timings.
---@type integer
local fps_drops = 0

local function env_truthy(name)
  local value = os.getenv(name)
  if not value or value == "" then return false end
  value = value:lower():match("^%s*(.-)%s*$")
  return value ~= "0" and value ~= "false" and value ~= "no" and value ~= "off"
end

local function rad_frame_pacing_enabled()
  if env_truthy("ANVIL_NO_POST_PRESENT_SLEEP") then return true end

  local value = os.getenv("ANVIL_RAD_PACING")
  if not value or value == "" then return true end
  value = value:lower():match("^%s*(.-)%s*$")
  return value ~= "0" and value ~= "false" and value ~= "no" and value ~= "off"
end

local function renderer_present_paced()
  return renderer.is_present_paced and renderer.is_present_paced() or false
end

local last_core_step_stats = {}

-- LuaJIT runs the atomic phase of each GC cycle in one step. That phase clears
-- weak references to unmarked objects, so a fresh table held only through a
-- weak reference disappears in it. A check at each main loop phase boundary
-- names the phase that contains the atomic step.
local gc_sentinel = setmetatable({ {} }, { __mode = "v" })
local gc_atomic_phases = {}
local function gc_phase_end(phase)
  if gc_sentinel[1] then return end
  gc_atomic_phases[#gc_atomic_phases + 1] = phase
  gc_sentinel[1] = {}
end

-- A hosted Project draws nothing while the shell hides it. Its first frame after that is logged.
local render_resume_pending = false

local function perf_stats_enabled()
  local perf = package.loaded["core.perf"]
  return os.getenv("ANVIL_DOCVIEW_STATS") or (perf and perf.is_recording and perf.is_recording())
end

local perf_diagnostic_keys = {
  "textview_update_ms",
  "textview_update_cache_ms",
  "textview_update_selection_ms",
  "textview_scroll_to_make_visible_ms",
  "textview_update_blink_ms",
  "textview_update_active_focus_ms",
  "textview_update_ime_ms",
  "textview_update_super_ms",
  "ime_set_location_calls",
  "ime_set_location_ms",
  "ime_set_location_changed",
  "ime_set_location_system_ms",
  "linewrapping_update_textview_breaks_calls",
  "linewrapping_update_textview_breaks_ms",
  "linewrapping_update_textview_breaks_width_changed",
  "linewrapping_reconstruct_breaks_calls",
  "linewrapping_reconstruct_breaks_ms",
  "linewrapping_reconstruct_breaks_lines",
  "linewrapping_update_breaks_calls",
  "linewrapping_update_breaks_ms",
  "linewrapping_update_breaks_lines",
  "linewrapping_compute_line_breaks_calls",
  "linewrapping_compute_line_breaks_ms",
  "linewrapping_compute_line_breaks_bytes",
  "linewrapping_compute_line_breaks_splits",
  "linewrapping_draw_line_text_calls",
  "linewrapping_draw_line_text_ms",
  "linewrapping_draw_line_text_rows",
  "linewrapping_draw_line_text_segments",
  "linewrapping_draw_line_text_bytes",
  "linewrapping_draw_line_text_known_bounds_segments",
  "textview_line_packet_hits",
  "textview_line_packet_misses",
  "textview_line_packet_builds",
  "textview_line_packet_build_ms",
  "textview_line_packet_replay_ms",
  "textview_line_packet_evictions",
  "textview_line_packet_resident_packets",
  "textview_line_packet_resident_bytes",
  "textview_line_packet_frame_failures",
  "core_root_panel_update_ms",
  "rootpanel_update_ms",
  "rootpanel_copy_position_ms",
  "rootpanel_initial_layout_ms",
  "rootpanel_node_update_ms",
  "rootpanel_final_layout_ms",
  "rootpanel_drag_overlay_ms",
  "rootpanel_defer_open_buffers_ms",
  "node_update_layout_calls",
  "node_update_layout_leaf_calls",
  "node_update_layout_split_calls",
  "node_update_layout_ms",
  "node_update_calls",
  "node_update_leaf_calls",
  "node_update_split_calls",
  "node_update_ms",
  "node_scroll_tabs_to_visible_ms",
  "node_active_view_update_ms",
  "node_tab_hover_update_ms",
  "node_tab_animation_ms",
}

local function new_perf_frame_stats()
  return {
    draw_ms = 0,
    prepare_ms = 0,
    prepare_highlight_ms = 0,
    prepare_caret_ms = 0,
    prepare_selection_ms = 0,
    prepare_merge_ms = 0,
    gutter_ms = 0,
    body_ms = 0,
    text_ms = 0,
    overlay_ms = 0,
    highlighter_get_line_ms = 0,
    token_loop_ms = 0,
    renderer_draw_text_ms = 0,
    line_hint_calls = 0,
    line_hint_drawn = 0,
    line_hint_ms = 0,
    line_hint_get_ms = 0,
    line_hint_normalize_ms = 0,
    line_hint_layout_ms = 0,
    line_hint_measure_ms = 0,
    line_hint_truncate_ms = 0,
    line_hint_draw_ms = 0,
    line_hint_draw_text_calls = 0,
    line_hint_draw_text_ms = 0,
    line_hint_skip_no_hint = 0,
    line_hint_skip_no_space = 0,
    line_hint_skip_truncated = 0,
    filetree_line_hint_calls = 0,
    filetree_line_hint_ms = 0,
    filetree_line_hint_get_file_info_calls = 0,
    filetree_line_hint_get_file_info_ms = 0,
    filetree_line_hint_format_ms = 0,
    filetree_line_hint_git_ms = 0,
    filetree_line_hint_segments = 0,
    filetree_line_hint_cache_hits = 0,
    filetree_line_hint_cache_misses = 0,
    filetree_line_hint_folder_count_hits = 0,
    filetree_line_hint_folder_count_pending = 0,
    filetree_line_hint_entry_calls = 0,
    filetree_line_hint_entry_ms = 0,
    filetree_entry_snapshot_hits = 0,
    filetree_entry_snapshot_builds = 0,
    filetree_entry_snapshot_rows = 0,
    filetree_entry_snapshot_build_ms = 0,
    filetree_folder_row_background_calls = 0,
    filetree_folder_row_background_rects = 0,
    filetree_folder_row_background_ms = 0,
    filetree_line_is_dir_calls = 0,
    filetree_line_is_dir_ms = 0,
    filetree_draw_line_body_calls = 0,
    filetree_draw_line_body_ms = 0,
    filetree_draw_line_text_calls = 0,
    filetree_draw_line_text_ms = 0,
    filetree_draw_line_text_git_ms = 0,
    filetree_draw_line_text_colored_calls = 0,
    filetree_draw_line_text_plain_calls = 0,
    lsp_render_tokens_calls = 0,
    lsp_render_tokens_ms = 0,
    lsp_render_tokens_matching_ms = 0,
    lsp_render_tokens_capability_ms = 0,
    lsp_render_tokens_latest_ms = 0,
    lsp_render_tokens_cache_hits = 0,
    lsp_render_tokens_cache_misses = 0,
    lsp_render_tokens_line_offsets_ms = 0,
    lsp_render_tokens_line_offsets_lines = 0,
    lsp_render_tokens_scan_ms = 0,
    lsp_render_tokens_scan_tokens = 0,
    lsp_render_tokens_spans = 0,
    lsp_render_tokens_base_ms = 0,
    lsp_render_tokens_overlay_ms = 0,
    lsp_render_tokens_schedule_calls = 0,
    visible_lines = 0,
    text_lines = 0,
    tokens = 0,
    draw_text_calls = 0,
    caret_draw_calls = 0,
    selection_rect_calls = 0,
    prepare_highlight_iters = 0,
    prepare_caret_scan_count = 0,
    visible_carets = 0,
    prepare_selection_iters = 0,
    visible_selection_ranges = 0,
    selection_cache_lines = 0,
    selection_cache_ranges = 0,
    selection_cache_merged_ranges = 0,
    buffer_get_selections_calls = 0,
    buffer_get_selections_iters = 0,
    buffer_set_selections_calls = 0,
    buffer_set_selections_ms = 0,
    buffer_add_selection_calls = 0,
    buffer_add_selection_ms = 0,
    buffer_merge_cursors_calls = 0,
    buffer_merge_cursors_ms = 0,
    buffer_sanitize_selection_calls = 0,
    buffer_sanitize_selection_ms = 0,
    buffer_apply_edits_calls = 0,
    buffer_apply_edits_ms = 0,
    command_calls = 0,
    command_total_ms = 0,
    command_predicate_ms = 0,
    command_body_ms = 0,
    slowest_command_ms = 0,
    slowest_command_name = "",
    statusbar_selection_ms = 0,
    statusbar_selection_cache_hits = 0,
    statusbar_selection_cache_misses = 0,
  }
end


function core.step(next_frame_time, options, frame_stats)
  options = options or {}
  local session_log = core.session_log
  if session_log and session_log.flush_if_due then pcall(session_log.flush_if_due, session_log) end
  core.ui_snapshot_id = (core.ui_snapshot_id or 0) + 1
  core.ui_snapshot_active = true
  local step_stats = {
    event_ms = 0,
    update_ms = 0,
    pre_draw_ms = 0,
    draw_emit_ms = 0,
    renderer_end_ms = 0,
    frame_time_ms = 0,
    event_count = 0,
  }
  last_core_step_stats = step_stats
  core.perf_frame_stats = frame_stats or (perf_stats_enabled() and new_perf_frame_stats() or nil)
  core.textview_frame_stats = nil
  core.render_frame_active = false

  -- handle events
  local did_keymap = false

  local event_start_time = system.get_time()
  local startup_event_stage = core.startup_trace_active and startup
    and startup.stage_begin("first_frame_events") or nil
  local event_received = false
  local event_type_counts = {}
  local event_type_order = {}
  local function note_event(event_type, event_item_start)
    if not event_type_counts[event_type] then
      event_type_order[#event_type_order + 1] = event_type
      event_type_counts[event_type] = 0
    end
    event_type_counts[event_type] = event_type_counts[event_type] + 1
    local elapsed = (system.get_time() - event_item_start) * 1000
    if elapsed > (step_stats.slowest_event_ms or 0) then
      step_stats.slowest_event_ms = elapsed
      step_stats.slowest_event_type = event_type
    end
    if core.startup_trace_active and startup then startup.event(event_type) end
  end
  for type, a,b,c,d in system.poll_event do
    local event_item_start = system.get_time()
    step_stats.event_count = step_stats.event_count + 1
    local event_window_id = system.get_last_event_window_id and system.get_last_event_window_id()
    local main_window_id = core.window and system.get_window_id and system.get_window_id(core.window)
    local owner = core.root_panel:modal_input_owner()
    if owner and owner.on_raw_keyboard_event then
      -- A diagnostic owner must also see text after a handled mouse or command event.
      did_keymap = false
    end
    if type == "textinput" and did_keymap then
      did_keymap = false
    elseif type == "mousemoved" then
      core.try(core.on_event, type, a, b, c, d)
    elseif type == "enteringforeground" then
      -- to break our frame refresh in two if we get entering/entered at the same time.
      -- required to avoid flashing and refresh issues on mobile
      event_received = type
      note_event(type, event_item_start)
      break
    elseif type == "displaychanged" then
      core.refresh_display_timing("displaychanged")
    elseif type == "moved" then
      core.refresh_display_timing("moved")
    elseif type == "scalechanged" then
      scale.set_display_scale(a)
      core.refresh_display_timing("scalechanged")
    else
      local _, res = core.try(core.on_event, type, a, b, c, d)
      did_keymap = res or did_keymap
    end
    core.current_event_context = nil
    core.focus_feedback_source = nil
    note_event(type, event_item_start)
    event_received = type
  end
  step_stats.event_ms = (system.get_time() - event_start_time) * 1000
  gc_phase_end("events")
  if #event_type_order > 0 then
    local event_types = {}
    for i, event_type in ipairs(event_type_order) do
      event_types[i] = string.format("%s:%d", event_type, event_type_counts[event_type])
    end
    step_stats.event_types = table.concat(event_types, " ")
  end
  if core.startup_trace_active and startup then startup.stage_end(startup_event_stage, "ok",
    "count=" .. tostring(step_stats.event_count)) end

  -- Publish quick Markdown parses for this frame's edits before layout, so
  -- the frame draws real semantics rather than a provisional projection.
  local markdown_model = package.loaded["core.markdown.model"]
  if markdown_model then core.try(markdown_model.settle_pending) end
  gc_phase_end("markdown_settle")

  local width, height = core.window:get_size()

  -- update
  local update_start_time = system.get_time()
  local startup_update_stage = core.startup_trace_active and startup
    and startup.stage_begin("first_frame_update") or nil
  local stats_config = config.draw_stats
  local uncapped = stats_config == "uncapped" or core.perf_cadence_uncapped
  local priority_event = event_received and event_received ~= "mousemoved"
  local resizing = options.live_resize or (core.window_resizing_until and core.window_resizing_until > system.get_time())
  local render_enabled = system.window_should_render(core.window)
  -- A hosted Project's surface spans the window. Its UI starts right of the shell's Sidebar.
  local content_x = system.get_window_content_x()
  core.root_panel.position.x = content_x
  core.root_panel.size.x, core.root_panel.size.y = width - content_x, height
  if uncapped or resizing or priority_event or options.immediate or next_frame_time < system.get_time() then
    core.ui_snapshot_id = core.ui_snapshot_id + 1
    local stats = core.perf_frame_stats
    local perf = stats and package.loaded["core.perf"]
    local phase_start = stats and system.get_time()
    if render_enabled then
      core.root_panel:update()
      -- Settle any quick Markdown parses scheduled during update() before drawing.
      local md_model = package.loaded["core.markdown.model"]
      if md_model then core.try(md_model.settle_pending) end
    else
      core.root_panel:update_suspended()
    end
    if stats then
      local elapsed = (system.get_time() - phase_start) * 1000
      if perf and perf.frame_add then perf.frame_add("core_root_panel_update_ms", elapsed)
      else stats.core_root_panel_update_ms = (stats.core_root_panel_update_ms or 0) + elapsed end
    end
  end
  step_stats.update_ms = (system.get_time() - update_start_time) * 1000
  gc_phase_end("update")
  if core.redraw or event_received then require("core.pane_report").publish(not render_enabled) end

  if not render_enabled then
    render_resume_pending = true
    if core.startup_trace_active and startup then
      startup.stage_end(startup_update_stage, "ok", "rendering disabled")
      -- A background Project does not draw until the user selects it.
      startup.finish("ready", "background")
    end
    core.ui_snapshot_active = false
    return false
  end

  -- Keep an input redraw pending when the frame limit defers it. The event
  -- queue is already empty when the next frame becomes due.
  if event_received then core.redraw = true end
  if
    not uncapped and not resizing and not options.immediate and (not core.redraw or
      -- time left before next frame so we can skip
      next_frame_time > system.get_time()
    )
  then
    if core.startup_trace_active and startup then startup.stage_end(startup_update_stage, "ok", "redraw=false") end
    core.ui_snapshot_active = false
    return false
  end
  core.redraw = false
  if core.startup_trace_active and startup then startup.stage_end(startup_update_stage, "ok", "redraw=true") end

  local pre_draw_start_time = system.get_time()

  -- Let the Buffer Registry close clean Buffers with no live or retained owner.
  if core.buffer_registry:collect() > 0 then
    core.collect_garbage = true
    if #core.buffers == 0 and not require("core.fs").on_machine(core.projects[1].path) then
      system.chdir(core.projects[1].path)
    end
  end

  -- update window title
  local current_title = core.get_window_title()
  if current_title ~= core.window_title then
    system.set_window_title(core.window, current_title)
    core.window_title = current_title
  end

  -- draw
  step_stats.pre_draw_ms = (system.get_time() - pre_draw_start_time) * 1000
  gc_phase_end("pre_draw")
  local start_time = system.get_time()
  local startup_draw_stage = core.startup_trace_active and startup
    and startup.stage_begin("first_frame_draw") or nil
  renderer.begin_frame(core.window)
  core.clip_rect_stack[1] = { 0, 0, width, height }
  renderer.set_clip_rect(table.unpack(core.clip_rect_stack[1]))
  local draw_emit_start_time = system.get_time()
  core.textview_frame_stats = core.perf_frame_stats
  core.ui_snapshot_id = core.ui_snapshot_id + 1
  core.render_frame_id = (core.render_frame_id or 0) + 1
  core.render_frame_active = true
  local draw_perf = package.loaded["core.perf"]
  local root_draw_scope
  if draw_perf and draw_perf.is_recording and draw_perf.is_recording() then
    draw_perf.begin_draw_frame()
    root_draw_scope = draw_perf.scope_begin("root_panel_draw", true)
  end
  core.root_panel:draw()
  if root_draw_scope then
    draw_perf.scope_end(root_draw_scope)
    draw_perf.finish_draw_frame()
  end
  core.render_frame_active = false
  step_stats.draw_emit_ms = (system.get_time() - draw_emit_start_time) * 1000
  gc_phase_end("draw")
  if renderer.frame_failed and renderer.frame_failed() then
    core.redraw = true
  end
  local renderer_end_start_time = system.get_time()
  renderer.end_frame()
  step_stats.renderer_end_ms = (system.get_time() - renderer_end_start_time) * 1000
  gc_phase_end("renderer_end")
  if core.startup_trace_active and startup then
    local renderer_stats = renderer.get_last_frame_stats and renderer.get_last_frame_stats() or {}
    startup.stage_end(startup_draw_stage, "ok", string.format(
      "renderer_end_ms=%.3f path=%s present_ms=%.3f device_init_ms=%.3f "
        .. "common_pipeline_ms=%.3f vertex_shader_compile_ms=%.3f "
        .. "pixel_shader_compile_ms=%.3f quad_pipeline_resources_ms=%.3f "
        .. "swapchain_create_ms=%.3f backbuffer_get_ms=%.3f "
        .. "render_target_create_ms=%.3f command_replay_ms=%.3f "
        .. "glyph_bitmap_cache_misses=%d glyph_bitmap_cache_miss_ms=%.3f "
        .. "glyph_push_ms=%.3f flush_quads_ms=%.3f dwm_flush_ms=%.3f "
        .. "clear_state_ms=%.3f texture_uploads=%d texture_upload_bytes=%d",
      step_stats.renderer_end_ms,
      tostring(renderer_stats.path or "unknown"),
      renderer_stats.present_ms or 0,
      renderer_stats.d3d11_device_init_ms or 0,
      renderer_stats.d3d11_common_pipeline_ms or 0,
      renderer_stats.d3d11_vertex_shader_compile_ms or 0,
      renderer_stats.d3d11_pixel_shader_compile_ms or 0,
      renderer_stats.d3d11_quad_pipeline_resources_ms or 0,
      renderer_stats.d3d11_swapchain_create_ms or 0,
      renderer_stats.d3d11_backbuffer_get_ms or 0,
      renderer_stats.d3d11_render_target_create_ms or 0,
      renderer_stats.rencache_command_replay_ms or 0,
      renderer_stats.text_render_glyph_bitmap_cache_misses or 0,
      renderer_stats.text_render_glyph_bitmap_cache_miss_ms or 0,
      renderer_stats.d3d11_glyph_push_ms or 0,
      renderer_stats.d3d11_flush_quads_ms or 0,
      renderer_stats.d3d11_dwm_flush_ms or 0,
      renderer_stats.d3d11_clear_state_ms or 0,
      renderer_stats.texture_uploads or 0,
      renderer_stats.texture_upload_bytes or 0
    ))
  end

  local frame_time = system.get_time() - start_time
  step_stats.frame_time_ms = frame_time * 1000
  if render_resume_pending then
    render_resume_pending = false
    core.log_quiet(
      "Rendering resumed: first frame=%.1fms events=%.1fms update=%.1fms draw=%.1fms renderer_end=%.1fms",
      step_stats.frame_time_ms, step_stats.event_ms, step_stats.update_ms,
      step_stats.draw_emit_ms, step_stats.renderer_end_ms
    )
  end
  rendering_speed = math.max(0.001, frame_time)
  if draw_perf and draw_perf.file_open_on_present then
    draw_perf.file_open_on_present()
  end

  if rad_frame_pacing_enabled() and renderer_present_paced() then
    -- D3D/SDL vsync present time is already the active frame clock. Do not
    -- treat that wait as CPU render cost and downshift the animation target.
    local frame_budget = 1 / config.fps
    core.co_max_time = math.max(0.001, math.min(0.004, frame_budget * 0.25))
    core.fps = config.fps
    fps_drops = 0
  else
    local meets_fps = rendering_speed * config.fps < 1

    if meets_fps or fps_drops < 3 then
      -- Calculate max allowed coroutines run time based on rendering speed.
      -- verbose formula: (1s - (rendering_speed * config.fps)) / config.fps
      core.co_max_time = 1 / config.fps - rendering_speed
      core.fps = config.fps

      if meets_fps then
        fps_drops = math.max(fps_drops - 1, 0)
      else
        fps_drops = fps_drops + 1
        core.co_max_time = rendering_speed / 3
      end
    else
      -- If fps rendering dropped from config target we set the max time to
      -- to consume a fourth of the time that would be spent rendering.
      -- For example, if fps dropped from 60 to 25 then we use 1/4 of that time
      -- to run coroutines, which leaves us with a total of 18.75fps and a
      -- maximum time for coroutines of 0.013333333333333 per iteration.
      -- verbose formula: (rendering_speed * (fps / 4)) / (fps - (fps / 4))
      core.co_max_time = rendering_speed / 3

      -- current frames per second substracting portion given to coroutines
      core.fps = 1 / (rendering_speed + core.co_max_time)

      -- reset cycle end time
      cycle_end_time = 0
    end
  end

  if stats_config then
    table.insert(draw_stats_frames, frame_time)
    table.insert(draw_stats_cotimes, core.co_max_time)
    if system.get_time() - draw_stats_last_time >= 1 then
      draw_stats_fps = #draw_stats_frames
      local sumftime = 0
      local sumctime = 0
      for i, time in ipairs(draw_stats_frames) do
        sumftime = sumftime + time
        sumctime = sumctime + draw_stats_cotimes[i]
      end
      local average = sumftime / draw_stats_fps
      local average_co = sumctime / draw_stats_fps
      draw_stats_avg = tostring(math.floor(
        (average * 1000) * 100 + 0.5) / 100
      ) .. "ms"
      draw_stats_co_max = tostring(math.floor(
        (average_co * 1000) * 100 + 0.5) / 100
      ) .. "ms"
      draw_stats_co_count = 0
      for _, _ in pairs(core.threads) do
        draw_stats_co_count = draw_stats_co_count + 1
      end
      draw_stats_last_time = system.get_time()
      draw_stats_frames = {}
      draw_stats_cotimes = {}
    end
    core.root_panel:defer_draw(draw_stats)
  end

  core.ui_snapshot_active = false
  return true
end

---Flag that indicates which coroutines should be ran by run_threads().
---@type "all" | "background"
local run_threads_mode = "all"
local last_run_threads_slowest_loc = ""
local last_run_threads_slowest_ms = 0
local last_run_threads_runs = 0
-- Idle work since the last unfocused heartbeat: run steps, core steps, and coroutine resumes by place.
local idle_diag = { steps = 0, core_steps = 0, wakes = {} }

local run_threads = coroutine.wrap(function()
  while true do
    -- Absolute deadline of the earliest scheduler thread seen in this pass.
    -- Keeping this absolute avoids subtracting the pass duration twice from
    -- already-relative sleeping-thread deadlines.
    local earliest_wake = math.huge
    -- a count on the amount of threads that ran
    local runs = 0
    local slowest_loc = ""
    local slowest_time = 0
    for k, thread in pairs(core.threads) do
      -- run thread
      local end_time = 0
      if run_threads_mode == "all" or thread.background then
        if thread.wake < system.get_time() then
          local start_time = system.get_time()
          if core.startup_trace_active and startup then
            startup.thread_started(k, thread.loc, thread.background)
          end
          local _, wait = assert(coroutine.resume(thread.cr))
          end_time = system.get_time() - start_time
          if core.startup_trace_active and startup then
            startup.thread_finished(
              k, thread.loc, thread.background, end_time * 1000,
              coroutine.status(thread.cr) == "dead"
            )
          end
          runs = runs + 1
          idle_diag.wakes[thread.loc] = (idle_diag.wakes[thread.loc] or 0) + 1
          local thread_times = core.thread_time_stats
          if thread_times then thread_times[thread.loc] = (thread_times[thread.loc] or 0) + end_time end
          if end_time > slowest_time then
            slowest_time = end_time
            slowest_loc = thread.loc or ""
          end
          if coroutine.status(thread.cr) == "dead" then
            -- A terminating coroutine may install its replacement under the
            -- same stable key. Only remove the entry if it still identifies
            -- the coroutine we just resumed.
            if core.threads[k] == thread then
              core.threads[k] = nil
            end
            if thread.background then
              core.background_threads = core.background_threads - 1
            end
          else
            -- Honor the requested delay. The frame budget check below keeps
            -- slow threads from delaying the UI; when the UI is idle, sliced
            -- work that yields 0 continues at once.
            if not wait or wait < 0 then wait = 0.002 end
            thread.wake = system.get_time() + wait
            earliest_wake = math.min(earliest_wake, thread.wake)
            if config.log_slow_threads and end_time > core.co_max_time then
              core.log_quiet(
                "Slow co-routine took %fs of max %fs at: \n%s",
                end_time, core.co_max_time, thread.loc
              )
            end
          end
        else
          earliest_wake = math.min(earliest_wake, thread.wake)
        end
      end

      -- The frame's thread budget is the only limit. Continue this traversal
      -- in the next loop iteration, so each due thread gets its turn.
      if system.get_time() - core.frame_start > core.co_max_time then
        last_run_threads_slowest_loc = slowest_loc
        last_run_threads_slowest_ms = slowest_time * 1000
        last_run_threads_runs = runs
        coroutine.yield(0)
        runs, slowest_loc, slowest_time = 0, "", 0
      end
    end

    last_run_threads_slowest_loc = slowest_loc
    last_run_threads_slowest_ms = slowest_time * 1000
    last_run_threads_runs = runs

    coroutine.yield(math.max(0, earliest_wake - system.get_time()))
  end
end)

-- Increase garbage collection frequency to make collections smaller
-- in order to improves editor responsiveness.
if LUA_VERSION < 5.4 then
  collectgarbage("setpause", 150)
  collectgarbage("setstepmul", 150)
end

-- Override default collectgarbage function to prevent users from performing
-- a system stalling garbage collection, instead a new forcecollect option
-- can be used.
local collectgarbage_lua = collectgarbage

---This function is a generic interface to the garbage collector.
---It performs different functions according to its first argument, `opt`.
---@param opt? gcoptions | "forcecollect"
---@param ... any
---@return any
function collectgarbage(opt, ...)
  local ret
  if not opt or opt == "collect" then
    ret = collectgarbage_lua("step", 10*1024)
  elseif opt == "forcecollect" then
    ret = collectgarbage_lua("collect")
  else
    ret = collectgarbage_lua(opt, ...)
  end
  return ret
end

local resize_stats_file = nil
local resize_stats_seq = 0
local resize_stats_enabled = not not (
  os.getenv("ANVIL_RESIZE_STATS") or os.getenv("ANVIL_LIVE_RESIZE_STATS") or os.getenv("ANVIL_LUA_RESIZE_STATS")
)

local function csv_field(value)
  value = tostring(value or "")
  return '"' .. value:gsub('"', '""') .. '"'
end

local function resize_stats_log(fields)
  if not resize_stats_enabled then return end
  if not resize_stats_file then
    local path = os.getenv("ANVIL_LUA_RESIZE_STATS_FILE")
    if not path or path == "" then
      local tmp = os.getenv("TEMP") or os.getenv("TMP") or "."
      path = tmp .. PATHSEP .. "anvil_lua_resize_stats.csv"
    end
    resize_stats_file = io.open(path, "wb")
    if not resize_stats_file then
      resize_stats_enabled = false
      return
    end
    resize_stats_file:write("time,seq,immediate,reason,live_resizing,did_redraw,pending_events,run_threads_ms,core_step_ms,sleep_requested_ms,sleep_actual_ms,total_ms,run_mode\n")
    resize_stats_file:flush()
  end
  resize_stats_seq = resize_stats_seq + 1
  resize_stats_file:write(table.concat({
    string.format("%.6f", system.get_time()),
    tostring(resize_stats_seq),
    fields.immediate and "1" or "0",
    csv_field(fields.reason),
    fields.live_resizing and "1" or "0",
    fields.did_redraw and "1" or "0",
    fields.pending_events and "1" or "0",
    string.format("%.3f", fields.run_threads_ms or 0),
    string.format("%.3f", fields.core_step_ms or 0),
    string.format("%.3f", fields.sleep_requested_ms or 0),
    string.format("%.3f", fields.sleep_actual_ms or 0),
    string.format("%.3f", fields.total_ms or 0),
    csv_field(fields.run_mode)
  }, ",") .. "\n")
  if os.getenv("ANVIL_RESIZE_STATS_FLUSH") or os.getenv("ANVIL_LUA_RESIZE_STATS_FLUSH") then
    resize_stats_file:flush()
  end
end

local frame_pacing_stats_file = nil
local frame_pacing_stats_seq = 0
local frame_pacing_stats_enabled = not not os.getenv("ANVIL_FRAME_PACING_STATS")

local function frame_pacing_stats_log(fields)
  if not frame_pacing_stats_enabled then return end
  if not frame_pacing_stats_file then
    local path = os.getenv("ANVIL_FRAME_PACING_STATS_FILE")
    if not path or path == "" then
      local tmp = os.getenv("TEMP") or os.getenv("TMP") or "."
      path = tmp .. PATHSEP .. "anvil_frame_pacing_stats.csv"
    end
    frame_pacing_stats_file = io.open(path, "wb")
    if not frame_pacing_stats_file then
      frame_pacing_stats_enabled = false
      return
    end
    frame_pacing_stats_file:write("time,seq,rad_pacing,immediate,reason,target_fps,core_fps,present_paced,active_present_paced,did_redraw,pending_events,queue_depth,event_count,event_ms,update_ms,pre_draw_ms,draw_emit_ms,renderer_end_ms,frame_time_ms,run_threads_ms,core_step_ms,present_ms,sync_interval,renderer_path,draw_calls,quad_instances,texture_quads,texture_uploads,texture_upload_bytes,d3d11_glyph_push_ms,d3d11_flush_quads_ms,d3d11_dwm_flush_ms,d3d11_clear_state_ms,rencache_commands,rencache_text_commands,rencache_rect_commands,rencache_set_clip_commands,rencache_command_bytes,rencache_text_bytes,rencache_draw_text_ms,rencache_draw_text_width_ms,display_packet_replays,display_packet_commands_replayed,display_packet_text_commands_replayed,display_packet_rect_commands_replayed,display_packet_source_bytes,display_packet_frame_bytes_copied,display_packet_replay_ms,display_packet_frame_allocation_failures,rencache_frame_failed,textview_draw_ms,textview_gutter_ms,textview_body_ms,textview_text_ms,textview_highlighter_get_line_ms,textview_token_loop_ms,textview_renderer_draw_text_ms,textview_visible_lines,textview_text_lines,textview_tokens,textview_draw_text_calls,sleep_requested_ms,sleep_actual_ms,skipped_post_present_sleep,total_ms,run_mode\n")
    frame_pacing_stats_file:flush()
  end
  frame_pacing_stats_seq = frame_pacing_stats_seq + 1
  frame_pacing_stats_file:write(table.concat({
    string.format("%.6f", system.get_time()),
    tostring(frame_pacing_stats_seq),
    fields.rad_pacing and "1" or "0",
    fields.immediate and "1" or "0",
    csv_field(fields.reason),
    string.format("%.3f", fields.target_fps or 0),
    string.format("%.3f", fields.core_fps or 0),
    fields.present_paced and "1" or "0",
    fields.active_present_paced and "1" or "0",
    fields.did_redraw and "1" or "0",
    fields.pending_events and "1" or "0",
    tostring(fields.queue_depth or 0),
    tostring(fields.event_count or 0),
    string.format("%.3f", fields.event_ms or 0),
    string.format("%.3f", fields.update_ms or 0),
    string.format("%.3f", fields.pre_draw_ms or 0),
    string.format("%.3f", fields.draw_emit_ms or 0),
    string.format("%.3f", fields.renderer_end_ms or 0),
    string.format("%.3f", fields.frame_time_ms or 0),
    string.format("%.3f", fields.run_threads_ms or 0),
    string.format("%.3f", fields.core_step_ms or 0),
    string.format("%.3f", fields.present_ms or 0),
    tostring(fields.sync_interval or 0),
    csv_field(fields.renderer_path),
    tostring(fields.draw_calls or 0),
    tostring(fields.quad_instances or 0),
    tostring(fields.texture_quads or 0),
    tostring(fields.texture_uploads or 0),
    tostring(fields.texture_upload_bytes or 0),
    string.format("%.3f", fields.d3d11_glyph_push_ms or 0),
    string.format("%.3f", fields.d3d11_flush_quads_ms or 0),
    string.format("%.3f", fields.d3d11_dwm_flush_ms or 0),
    string.format("%.3f", fields.d3d11_clear_state_ms or 0),
    tostring(fields.rencache_commands or 0),
    tostring(fields.rencache_text_commands or 0),
    tostring(fields.rencache_rect_commands or 0),
    tostring(fields.rencache_set_clip_commands or 0),
    tostring(fields.rencache_command_bytes or 0),
    tostring(fields.rencache_text_bytes or 0),
    string.format("%.3f", fields.rencache_draw_text_ms or 0),
    string.format("%.3f", fields.rencache_draw_text_width_ms or 0),
    tostring(fields.display_packet_replays or 0),
    tostring(fields.display_packet_commands_replayed or 0),
    tostring(fields.display_packet_text_commands_replayed or 0),
    tostring(fields.display_packet_rect_commands_replayed or 0),
    tostring(fields.display_packet_source_bytes or 0),
    tostring(fields.display_packet_frame_bytes_copied or 0),
    string.format("%.3f", fields.display_packet_replay_ms or 0),
    tostring(fields.display_packet_frame_allocation_failures or 0),
    fields.rencache_frame_failed and "1" or "0",
    string.format("%.3f", fields.textview_draw_ms or 0),
    string.format("%.3f", fields.textview_gutter_ms or 0),
    string.format("%.3f", fields.textview_body_ms or 0),
    string.format("%.3f", fields.textview_text_ms or 0),
    string.format("%.3f", fields.textview_highlighter_get_line_ms or 0),
    string.format("%.3f", fields.textview_token_loop_ms or 0),
    string.format("%.3f", fields.textview_renderer_draw_text_ms or 0),
    tostring(fields.textview_visible_lines or 0),
    tostring(fields.textview_text_lines or 0),
    tostring(fields.textview_tokens or 0),
    tostring(fields.textview_draw_text_calls or 0),
    string.format("%.3f", fields.sleep_requested_ms or 0),
    string.format("%.3f", fields.sleep_actual_ms or 0),
    fields.skipped_post_present_sleep and "1" or "0",
    string.format("%.3f", fields.total_ms or 0),
    csv_field(fields.run_mode)
  }, ",") .. "\n")
  if os.getenv("ANVIL_FRAME_PACING_STATS_FLUSH") then
    frame_pacing_stats_file:flush()
  end
end

-- Run-loop state shared between core.run() (setup) and core.run_step() (per-frame).
local run_next_step       = nil
local run_skip_no_focus   = 0
local run_burst_events    = 0
local run_has_focus       = true
local run_next_frame_time = 0
-- While another app is in front and the user gives no input, draw at most this many frames each second.
local BACKGROUND_FPS = 4
local run_last_draw_time = 0
local perf_last_redraw_time = nil
local perf_smoothed_fps = 0
local focus_diag_last_state = nil
local focus_diag_last_anomaly_key = nil
local focus_diag_unfocused_since = nil
local focus_diag_next_native_poll = 0
local focus_diag_next_heartbeat = 0
local focus_diag_last_native_key = nil
local FOCUS_DIAG_NATIVE_POLL_SECONDS = 0.5
local FOCUS_DIAG_HEARTBEAT_SECONDS = 10
local MAIN_LOOP_STALL_MS = 250

local function focus_native_diagnostics()
  if not (system.window_focus_diagnostics and core.window) then return "unavailable" end
  return system.window_focus_diagnostics(core.window)
end

local function focus_native_state_key(diagnostics)
  -- Window titles can contain timers and progress spinners. Ignore only the
  -- title while detecting native focus changes, but keep it in each log line.
  return tostring(diagnostics):gsub(
    "foreground_title='.-' foreground_class=",
    "foreground_title=<dynamic> foreground_class="
  )
end

local function focus_runtime_diagnostics(active_view)
  local root = core.root_panel
  local modal_inputs = root and root.modal_inputs or {}
  local modal = modal_inputs[#modal_inputs]
  local events = core.focus_diagnostics_event_state or {}
  local supports_text_input = false
  if active_view and active_view.supports_text_input then
    local ok, result = pcall(active_view.supports_text_input, active_view)
    supports_text_input = ok and result or false
  end
  return string.format(
    "active_window_is_main=%s active_window=%s event_window=%s supports_text_input=%s " ..
    "modal_depth=%d modal_owner=%s focus_generation=%s keys_since_gain=%s textinputs_since_gain=%s " ..
    "last_key=%s last_textinput_bytes=%s",
    tostring(core.active_window == core.window), tostring(core.active_window),
    tostring(core.event_window), tostring(supports_text_input), #modal_inputs,
    tostring(modal and modal.label or "none"), tostring(events.focus_generation or 0),
    tostring(events.keypressed_since_focusgained or 0),
    tostring(events.textinput_since_focusgained or 0), tostring(events.last_key or "none"),
    tostring(events.last_textinput_bytes or "none")
  )
end

---Set up the run-loop state.  Called once from C (SDL_AppInit → init_lua_state)
---via the init_code that also calls core.init().  SDL_AppIterate then drives the
---loop by calling core.run_step() on every frame.
function core.run()
  startup_measure("load_scale_plugin", function()
    scale = require "plugins.scale"
  end)
  startup_measure("initialize_run_loop", function()
    run_next_step       = nil
    run_skip_no_focus   = 0
    run_burst_events    = 0
    run_has_focus       = true
    run_next_frame_time = system.get_time() + 1 / config.fps
  end)
  if startup then startup.mark("core_run_ready") end
  if system.is_hosted_surface() then
    core.add_thread(function()
      -- Restore can yield. Pane requests must not open Views that restore then replaces.
      while core.workspace_restored == false do coroutine.yield() end
      core.log_quiet("Project runtime ready after Workspace restore")
      system.notify_runtime_ready()
    end)
  end
end

---Report whether the window is being resized. A hosted Project receives
---each size as an immediate frame; a direct window reports resize events.
---@return boolean
function core.live_resize_active()
  local now = system.get_time()
  return core.in_live_resize_frame == true
    or (core.window_resizing_until or 0) > now
    or (core.last_live_resize_frame_at or -math.huge) + 0.2 > now
end

---Execute one frame of the main loop.
---
---Called by C's SDL_AppIterate on every frame.
---
---@return boolean  true to keep running, false to quit or restart.
function core.run_step(options)
  options = options or {}
  local immediate = not not options.immediate
  local immediate_reason = options.reason or ""
  local previous_live_resize_frame = core.in_live_resize_frame
  core.in_live_resize_frame = immediate and options.live_resize or false
  if core.in_live_resize_frame then core.last_live_resize_frame_at = system.get_time() end
  local run_step_start = system.get_time()
  -- Work after the previous iteration's report, such as the shell event callback, ends here.
  for i = #gc_atomic_phases, 1, -1 do gc_atomic_phases[i] = nil end
  gc_phase_end("between_steps")
  -- Worker callbacks and coroutine work belong to this frame, before core.step.
  core.perf_frame_stats = perf_stats_enabled() and new_perf_frame_stats() or nil
  local startup_run_step = startup and startup.run_step_begin(options) or nil
  local sleep_requested_ms = 0
  local sleep_actual_ms = 0
  local worker_pool_frame_stats = {}
  core.worker_pool_frame_stats = worker_pool_frame_stats
  local worker_pool_drain_wall_ms = 0
  local worker_pool_drain_ms = 0
  local worker_pool_drain_messages = 0
  local worker_pool_dispatch_ms = 0
  local worker_pool_callback_ms = 0
  local worker_pool_callbacks = 0
  local worker_pool_slowest_dispatch_ms = 0
  local worker_pool_slowest_message_type = ""
  local worker_pool_slowest_callback_ms = 0
  local worker_pool_slowest_callback_name = ""
  local pending_events_at_start = system.has_pending_events()
  local now     = run_step_start
  local uncapped = config.draw_stats == "uncapped" or core.perf_cadence_uncapped
  local rad_pacing = rad_frame_pacing_enabled()
  local present_paced = renderer_present_paced()
  local active_present_paced = false
  local skipped_post_present_sleep = false
  local reactivation_repaint_active = core.window_reactivation_repaint_pending(now)
  if reactivation_repaint_active then
    core.redraw = true
    run_next_step = nil
    if run_burst_events < window_reactivation_repaint_until then
      run_burst_events = window_reactivation_repaint_until
    end
  end
  core.frame_start = now
  idle_diag.steps = idle_diag.steps + 1

  -- Win32 focus is authoritative in system.window_has_focus(). Poll it before
  -- input dispatch because SDL can omit both events during an Alt-Tab cycle.
  if core.window then
    record_input_window_focus(system.window_has_focus(core.window), "native-focus-transition", false)
  end
  -- Input over an unfocused Window, such as a wheel scroll, starts a burst and draws at full rate.
  local background_frames = core.window ~= nil and run_burst_events <= now and not system.app_has_focus(core.window)

  local function run_step_sleep(seconds)
    seconds = seconds or 0
    if seconds <= 0 then return end
    -- Tiny SDL_Delay values truncate or fall below practical timer precision
    -- on Windows and create clusters of callbacks around staggered coroutine
    -- deadlines. Coalesce deadlines within 2 ms; active 10 ms polling and UI
    -- frame deadlines remain comfortably more precise than this floor.
    seconds = math.max(seconds, 0.002)
    sleep_requested_ms = sleep_requested_ms + seconds * 1000
    if immediate then return end
    local sleep_start = system.get_time()
    -- A hosted Project wakes early for shell input, so a live-resize size never waits out a frame slot.
    system.idle(seconds)
    sleep_actual_ms = sleep_actual_ms + (system.get_time() - sleep_start) * 1000
    gc_phase_end("sleep")
  end

  -- start a new 1s cycle
  if core.frame_start >= cycle_end_time then
    cycle_end_time  = core.frame_start + (core.co_max_time * core.fps)
    local had_focus = run_has_focus
    run_has_focus   = system.window_has_focus(core.window)
    if had_focus and not run_has_focus then
      -- Keep background work responsive briefly after focus is lost without
      -- defeating the focused idle scheduler on every loop iteration.
      run_skip_no_focus = core.frame_start + 5
      core.log_quiet("Run loop: window lost focus; retaining foreground scheduling for 5s")
    elseif not had_focus and run_has_focus then
      run_next_step = nil
      core.log_quiet("Run loop: window regained focus; scheduling an immediate UI step")
    end
  end

  -- run all coroutine tasks. Immediate resize frames are inside the Win32
  -- modal sizing loop, so skip background coroutine work and draw the latest
  -- layout without adding scheduler latency.
  local render_enabled = system.window_should_render(core.window)
  if not render_enabled then run_threads_mode = "all" end
  local threads_start = system.get_time()
  local time_to_wake = 0
  local threads_end_time = 0
  if not immediate then
    time_to_wake = run_threads()
    threads_end_time = system.get_time() - threads_start
    now = now + threads_end_time
    gc_phase_end("threads")
  end
  local run_threads_ms = threads_end_time * 1000

  local worker_pool_module = package.loaded["core.worker_pool"]
  if worker_pool_module and worker_pool_module.open_pools then
    local pools = worker_pool_module.open_pools()
    if #pools > 0 then
      local drain_started = system.get_time()
      worker_pool_drain_ms, worker_pool_drain_messages = 0, 0
      worker_pool_dispatch_ms, worker_pool_callback_ms, worker_pool_callbacks = 0, 0, 0
      worker_pool_slowest_dispatch_ms, worker_pool_slowest_message_type = 0, ""
      worker_pool_slowest_callback_ms, worker_pool_slowest_callback_name = 0, ""
      for _, pool in ipairs(pools) do
        local pool_started = system.get_time()
        local _, drain_stats = pool:drain({
          max_ms = config.worker_pool_drain_budget_ms or 1.0,
          max_messages = config.worker_pool_drain_max_messages or 64,
        })
        drain_stats = drain_stats or pool.last_drain_stats or {}
        worker_pool_drain_ms = worker_pool_drain_ms
          + (drain_stats.elapsed_ms or (system.get_time() - pool_started) * 1000)
        worker_pool_drain_messages = worker_pool_drain_messages + (drain_stats.messages or 0)
        worker_pool_dispatch_ms = worker_pool_dispatch_ms + (drain_stats.dispatch_ms or 0)
        worker_pool_callback_ms = worker_pool_callback_ms + (drain_stats.callback_ms or 0)
        worker_pool_callbacks = worker_pool_callbacks + (drain_stats.callbacks or 0)
        if (drain_stats.slowest_dispatch_ms or 0) > worker_pool_slowest_dispatch_ms then
          worker_pool_slowest_dispatch_ms = drain_stats.slowest_dispatch_ms
          worker_pool_slowest_message_type = drain_stats.slowest_message_type or ""
        end
        if (drain_stats.slowest_callback_ms or 0) > worker_pool_slowest_callback_ms then
          worker_pool_slowest_callback_ms = drain_stats.slowest_callback_ms
          worker_pool_slowest_callback_name = drain_stats.slowest_callback_name or ""
        end
      end
      worker_pool_drain_wall_ms = (system.get_time() - drain_started) * 1000
      gc_phase_end("worker_callbacks")
      if worker_pool_drain_wall_ms > 20 then
        core.log_quiet(
          "Worker pool drain slow: wall=%.1fms drain=%.1fms messages=%d dispatch=%.1fms callback=%.1fms slow_dispatch=%.1fms/%s slow_callback=%.1fms/%s",
          worker_pool_drain_wall_ms, worker_pool_drain_ms, worker_pool_drain_messages,
          worker_pool_dispatch_ms, worker_pool_callback_ms,
          worker_pool_slowest_dispatch_ms, tostring(worker_pool_slowest_message_type),
          worker_pool_slowest_callback_ms, tostring(worker_pool_slowest_callback_name)
        )
      end
    end
  end

  -- A coroutine redraw request invalidates the next scheduled UI deadline.
  -- Focus by itself is not work: clearing run_next_step merely because the
  -- window is focused makes every scheduler wake run a full core.step().
  -- detect events that arrived via SDL_AppEvent before this iteration
  -- and use them to enable burst-rendering mode
  if system.has_pending_events() then
    run_next_step     = nil
    run_burst_events  = now + 3
    background_frames = false
  end
  -- Input and a return to the front draw at once, not at the last background frame deadline.
  if not background_frames and run_next_frame_time > now + 1 / core.fps then
    run_next_frame_time = now
    run_next_step = nil
  end

  if core.redraw then
    run_skip_no_focus = core.frame_start + 5
    run_next_step     = background_frames
      and math.min(run_next_step or math.huge, run_last_draw_time + 1 / BACKGROUND_FPS) or nil
  end

  active_present_paced = render_enabled and rad_pacing and present_paced and (
    immediate or pending_events_at_start or core.redraw or run_burst_events > now
  )

  -- set the run mode
  if immediate or not render_enabled then
    run_threads_mode = "all"
  elseif
    not run_has_focus
    and run_skip_no_focus < core.frame_start
    and core.background_threads > 0
  then
    run_threads_mode = "background"
  else
    run_threads_mode = "all"
  end

  local did_redraw = false
  local did_core_step = false
  local core_step_ms = 0

  if run_threads_mode == "background" then
    -- run background threads, no drawing or events processing
    run_next_step = nil
    -- Cap sleep to 100 ms so focus / event changes are noticed quickly
    run_step_sleep(math.min(time_to_wake, 0.1))
    -- allow normal rendering when the mouse moves over the window
    if system.has_pending_events() then
      run_skip_no_focus = now + 5
    end
  else
    -- listen events and perform drawing as needed
    if immediate or not run_next_step or now >= run_next_step then
      local core_step_start = system.get_time()
      did_core_step = true
      idle_diag.core_steps = idle_diag.core_steps + 1
      did_redraw    = core.step(run_next_frame_time, options, core.perf_frame_stats)
      core_step_ms  = (system.get_time() - core_step_start) * 1000
      gc_phase_end("step_other")
      now           = system.get_time()
      -- Input can wake us before the next frame's update is due. Keep that
      -- deadline; otherwise an unchanged pointer event replaces a pending
      -- animation frame with the much later caret-blink deadline.
      run_next_step = not did_redraw and now < run_next_frame_time
        and run_next_frame_time or nil
    end
    if startup_run_step then
      startup.run_step_end(startup_run_step, did_redraw)
      if did_redraw then startup.on_present() end
      startup_run_step = nil
    end
    if core.restart_request or core.quit_request then
      core.begin_shutdown_diagnostics()
      system.log_shutdown("main loop shutdown begin")
      if startup and startup.active() then
        startup.finish("stopped", core.restart_request and "restart" or "quit")
      end
      local worker_pool_module = package.loaded["core.worker_pool"]
      if worker_pool_module and worker_pool_module.shutdown_all then
        system.log_shutdown("worker pools shutdown begin")
        worker_pool_module.shutdown_all({ cancel_running = true, timeout_ms = 1000 })
        system.log_shutdown("worker pools shutdown end")
      end
      core.worker_pool_frame_stats = nil
      if core.session_log then
        system.log_shutdown("session log close begin")
        pcall(core.session_log.close, core.session_log)
        core.session_log = nil
        system.log_shutdown("session log close end")
      end
      core.in_live_resize_frame = previous_live_resize_frame
      system.log_shutdown("main loop shutdown end")
      return false
    end
    if not did_redraw then
      if run_has_focus or core.background_threads > 0 or run_skip_no_focus > now then
        if not run_next_step then -- compute the time until the next blink
          local t  = now - core.blink_start
          local h  = config.blink_period / 2
          local dt = math.ceil(t / h) * h - t
          local cursor_time_to_wake = dt + 1 / core.fps
          run_next_step = now + cursor_time_to_wake
        end
        local nframe = run_next_frame_time - system.get_time()
        -- SDL3 main callbacks cannot block in SDL_WaitEvent, so a focused
        -- idle window still polls often enough to notice input promptly. Do
        -- not inherit a high-refresh monitor's full render cadence here: an
        -- expired frame deadline otherwise turns 165 Hz into 165 empty Lua
        -- callbacks per second even though no UI work is scheduled.
        -- A hidden Project draws nothing, and another app in front sends no input. Both wake on shell input and
        -- coroutine deadlines, so a slow poll is sufficient.
        local idle_event_poll = (background_frames or not render_enabled) and 0.1 or 1 / math.min(core.fps, 60)
        nframe = nframe > 0 and math.min(nframe, idle_event_poll) or idle_event_poll
        local b = (uncapped and run_burst_events > now) and rendering_speed or nframe
        -- Sleep instead of SDL_WaitEvent: SDL3 callbacks prohibit blocking waits
        -- inside SDL_AppIterate.  Any events that arrive during this sleep will
        -- be delivered via SDL_AppEvent on the next callback iteration.
        local sleep_time = math.min(run_next_step - now, time_to_wake, b)
        if sleep_time > 0 then
          run_step_sleep(sleep_time)
        end
      else
        -- No focus and nothing to do: sleep briefly to avoid spinning.
        -- SDL will call SDL_AppEvent when input arrives.
        run_step_sleep(0.1)
        -- allow normal rendering for up to 5 seconds after receiving event
        -- to let any animations render smoothly
        run_skip_no_focus = system.get_time() + 5
        -- perform a step when we're not in focus in case we get an event
        run_next_step = nil
      end
    else -- if we redrew, then make sure we only draw at most FPS/sec
      run_last_draw_time = now
      if active_present_paced and not background_frames then
        -- A present-paced renderer already waited for vsync inside
        -- renderer.end_frame(). Do not add SDL_Delay jitter after it.
        run_next_frame_time = now
        run_next_step = nil
        skipped_post_present_sleep = true
      else
        local elapsed    = now - core.frame_start
        local next_frame = math.max(0, 1 / (background_frames and BACKGROUND_FPS or core.fps) - elapsed)
        run_next_frame_time = now + next_frame
        run_next_step = run_next_step or run_next_frame_time
        run_step_sleep(math.min(uncapped and 0 or 1, next_frame, time_to_wake))
      end
    end
  end

  if startup_run_step then
    startup.run_step_end(startup_run_step, false)
  end

  -- run the garbage collector on request
  local gc_ms = 0
  if core.collect_garbage then
    local gc_start = system.get_time()
    collectgarbage("collect")
    gc_ms = (system.get_time() - gc_start) * 1000
    core.collect_garbage = false
  end
  gc_phase_end("run_step_other")
  local gc_atomic_phase = table.concat(gc_atomic_phases, "+")
  local lua_heap_kb = collectgarbage("count")

  local renderer_stats = renderer.get_last_frame_stats and renderer.get_last_frame_stats() or {}
  local step_stats = did_core_step and last_core_step_stats or {}
  step_stats.event_count = step_stats.event_count or 0
  step_stats.event_ms = step_stats.event_ms or 0
  step_stats.update_ms = step_stats.update_ms or 0
  step_stats.pre_draw_ms = step_stats.pre_draw_ms or 0
  step_stats.draw_emit_ms = step_stats.draw_emit_ms or 0
  step_stats.renderer_end_ms = step_stats.renderer_end_ms or 0
  step_stats.frame_time_ms = step_stats.frame_time_ms or 0
  local live_resizing = core.window_resizing_until and core.window_resizing_until > system.get_time()
  resize_stats_log {
    immediate = immediate,
    reason = immediate_reason,
    live_resizing = live_resizing,
    did_redraw = did_redraw,
    pending_events = pending_events_at_start,
    run_threads_ms = run_threads_ms,
    core_step_ms = core_step_ms,
    sleep_requested_ms = sleep_requested_ms,
    sleep_actual_ms = sleep_actual_ms,
    total_ms = (system.get_time() - run_step_start) * 1000,
    run_mode = run_threads_mode,
  }
  -- Each iteration has fresh counters, including iterations without a UI step.
  local textview_stats = core.perf_frame_stats or {}
  local total_ms = (system.get_time() - run_step_start) * 1000
  if did_redraw then
    local t = system.get_time()
    if perf_last_redraw_time and t > perf_last_redraw_time then
      local instant_fps = 1 / (t - perf_last_redraw_time)
      perf_smoothed_fps = perf_smoothed_fps > 0
        and (perf_smoothed_fps * 0.85 + instant_fps * 0.15)
        or instant_fps
    end
    perf_last_redraw_time = t
  end
  local active_view = core.active_view
  local active_buffer = active_view and active_view.buffer
  local active_view_name = active_view and tostring(active_view) or ""
  local active_view_is_textview = active_view and active_view.extends and active_view:extends(TextView) or false
  local window_has_focus = core.window and system.window_has_focus(core.window) or false
  local queue_depth = system.pending_event_count and system.pending_event_count() or (system.has_pending_events() and 1 or 0)
  local selection_count = active_buffer and active_buffer.selections and (#active_buffer.selections / 4) or 0
  local search_selection_count = 0
  if active_buffer and active_buffer.search_selections then
    for _ in pairs(active_buffer.search_selections) do
      search_selection_count = search_selection_count + 1
    end
  end

  local work_ms = math.max(0, total_ms - sleep_actual_ms)
  -- Background Projects log only work stalls. Windows can delay their sleeps.
  if total_ms >= MAIN_LOOP_STALL_MS and (window_has_focus or work_ms >= MAIN_LOOP_STALL_MS) then
    local sleep_overrun_ms = math.max(0, sleep_actual_ms - sleep_requested_ms)
    local source = work_ms >= MAIN_LOOP_STALL_MS and "application" or "scheduler"
    core.log_quiet(
      "Main loop stall: source=%s total_ms=%.1f work_ms=%.1f sleep_requested_ms=%.1f sleep_actual_ms=%.1f sleep_overrun_ms=%.1f threads_ms=%.1f slowest_thread_ms=%.1f slowest_thread=%s core_step_ms=%.1f event_count=%d event_ms=%.1f slowest_event=%s slowest_event_ms=%.1f update_ms=%.1f pre_draw_ms=%.1f draw_ms=%.1f renderer_end_ms=%.1f present_ms=%.1f gc_ms=%.1f gc_atomic=%s lua_heap_mb=%.1f pending=%s queue=%d active=%s focus=%s",
      source, total_ms, work_ms, sleep_requested_ms, sleep_actual_ms,
      sleep_overrun_ms, run_threads_ms, last_run_threads_slowest_ms,
      last_run_threads_slowest_loc, core_step_ms, step_stats.event_count,
      step_stats.event_ms, tostring(step_stats.slowest_event_type or ""),
      step_stats.slowest_event_ms or 0, step_stats.update_ms,
      step_stats.pre_draw_ms, step_stats.draw_emit_ms,
      step_stats.renderer_end_ms, renderer_stats.present_ms or 0, gc_ms,
      gc_atomic_phase ~= "" and gc_atomic_phase or "none", lua_heap_kb / 1024,
      tostring(pending_events_at_start), queue_depth, active_view_name, tostring(window_has_focus)
    )
  end

  local focus_diag_now = system.get_time()
  local native_diagnostics
  local function current_native_diagnostics()
    if native_diagnostics == nil then native_diagnostics = focus_native_diagnostics() end
    return native_diagnostics
  end

  if focus_diag_last_state == nil or focus_diag_last_state ~= window_has_focus then
    local unfocused_ms = focus_diag_unfocused_since
      and math.max(0, (focus_diag_now - focus_diag_unfocused_since) * 1000)
      or 0
    local events = core.focus_diagnostics_event_state or {}
    local focusgained_after_loss = focus_diag_unfocused_since
      and events.last_focusgained_time
      and events.last_focusgained_time >= focus_diag_unfocused_since
      or false
    local native = current_native_diagnostics()
    core.log_quiet(
      "Focus diagnostics: window_has_focus=%s transition=true unfocused_ms=%.1f focusgained_after_loss=%s " ..
      "active=%s textview=%s redraw=%s event_count=%d pending=%s queue=%d run_mode=%s runtime={%s} native={%s}",
      tostring(window_has_focus), unfocused_ms, tostring(focusgained_after_loss),
      active_view_name, tostring(active_view_is_textview), tostring(did_redraw),
      step_stats.event_count, tostring(pending_events_at_start), queue_depth,
      tostring(run_threads_mode), focus_runtime_diagnostics(active_view), native
    )
    focus_diag_last_state = window_has_focus
    focus_diag_last_native_key = focus_native_state_key(native)
    if window_has_focus then
      focus_diag_unfocused_since = nil
      focus_diag_next_native_poll = 0
      focus_diag_next_heartbeat = 0
    else
      focus_diag_unfocused_since = focus_diag_now
      focus_diag_next_native_poll = focus_diag_now + FOCUS_DIAG_NATIVE_POLL_SECONDS
      focus_diag_next_heartbeat = focus_diag_now + FOCUS_DIAG_HEARTBEAT_SECONDS
    end
  end

  if window_has_focus then
    focus_diag_last_anomaly_key = nil
  else
    if not focus_diag_unfocused_since then
      focus_diag_unfocused_since = focus_diag_now
      focus_diag_next_native_poll = focus_diag_now
      focus_diag_next_heartbeat = focus_diag_now + FOCUS_DIAG_HEARTBEAT_SECONDS
      idle_diag.steps, idle_diag.core_steps, idle_diag.wakes = 0, 0, {}
    end
    if focus_diag_now >= focus_diag_next_native_poll then
      local native = current_native_diagnostics()
      local native_key = focus_native_state_key(native)
      local native_changed = focus_diag_last_native_key ~= native_key
      local heartbeat = focus_diag_now >= focus_diag_next_heartbeat
      if native_changed or heartbeat then
        core.log_quiet(
          "Focus diagnostics: still_unfocused=true reason=%s unfocused_ms=%.1f active=%s textview=%s " ..
          "event_count=%d pending=%s queue=%d run_mode=%s runtime={%s} native={%s}",
          native_changed and "native-state-change" or "heartbeat",
          math.max(0, (focus_diag_now - focus_diag_unfocused_since) * 1000),
          active_view_name, tostring(active_view_is_textview), step_stats.event_count,
          tostring(pending_events_at_start), queue_depth, tostring(run_threads_mode),
          focus_runtime_diagnostics(active_view), native
        )
        focus_diag_last_native_key = native_key
        if heartbeat then
          focus_diag_next_heartbeat = focus_diag_now + FOCUS_DIAG_HEARTBEAT_SECONDS
          local wakes = {}
          for loc, count in pairs(idle_diag.wakes) do wakes[#wakes + 1] = { loc = loc, count = count } end
          table.sort(wakes, function(a, b) return a.count > b.count end)
          for i = 1, math.min(3, #wakes) do wakes[i] = string.format("%s=%d", wakes[i].loc, wakes[i].count) end
          core.log_quiet("Idle work: steps=%d core_steps=%d coroutine_wakes={%s}", idle_diag.steps,
            idle_diag.core_steps, table.concat(wakes, " ", 1, math.min(3, #wakes)))
          idle_diag.steps, idle_diag.core_steps, idle_diag.wakes = 0, 0, {}
        end
      end
      focus_diag_next_native_poll = focus_diag_now + FOCUS_DIAG_NATIVE_POLL_SECONDS
    end
  end

  if not window_has_focus and active_view_is_textview then
    local anomaly_key = string.format(
      "%s:%s",
      tostring(active_view),
      tostring(active_buffer and (active_buffer.abs_filename or active_buffer.filename) or "")
    )
    if focus_diag_last_anomaly_key ~= anomaly_key then
      local line1, col1, line2, col2
      if active_buffer then
        line1, col1, line2, col2 = active_buffer:get_selection()
      end
      core.log_quiet(
        "Focus diagnostics: active TextView while window_has_focus=false file=%s selection_count=%s " ..
        "selection=%s,%s-%s,%s redraw=%s blink=%.3f event_count=%d pending=%s queue=%d runtime={%s}",
        tostring(active_buffer and (active_buffer.abs_filename or active_buffer.filename) or ""),
        tostring(selection_count), tostring(line1), tostring(col1), tostring(line2), tostring(col2),
        tostring(did_redraw), core.blink_timer or 0, step_stats.event_count,
        tostring(pending_events_at_start), queue_depth, focus_runtime_diagnostics(active_view)
      )
      focus_diag_last_anomaly_key = anomaly_key
    end
  end

  core.performance_snapshot = {
    next_frame_due_ms = (run_next_frame_time - system.get_time()) * 1000,
    next_step_due_ms = run_next_step and (run_next_step - system.get_time()) * 1000 or 0,
    redraw_pending = core.redraw,
    scroll_y = active_view and active_view.scroll and active_view.scroll.y or 0,
    scroll_target_y = active_view and active_view.scroll and active_view.scroll.to.y or 0,
    time = system.get_time(),
    rad_pacing = rad_pacing,
    immediate = immediate,
    reason = immediate_reason,
    target_fps = config.fps,
    core_fps = core.fps,
    fps = perf_smoothed_fps,
    present_paced = present_paced,
    active_present_paced = active_present_paced,
    did_redraw = did_redraw,
    window_has_focus = window_has_focus,
    active_view_name = active_view_name,
    active_view_is_textview = active_view_is_textview,
    selection_count = selection_count,
    search_selection_count = search_selection_count,
    pending_events = pending_events_at_start,
    queue_depth = queue_depth,
    event_count = step_stats.event_count,
    event_ms = step_stats.event_ms,
    event_types = step_stats.event_types,
    slowest_event_type = step_stats.slowest_event_type,
    slowest_event_ms = step_stats.slowest_event_ms,
    update_ms = step_stats.update_ms,
    pre_draw_ms = step_stats.pre_draw_ms,
    draw_emit_ms = step_stats.draw_emit_ms,
    renderer_end_ms = step_stats.renderer_end_ms,
    frame_ms = step_stats.frame_time_ms,
    frame_time_ms = step_stats.frame_time_ms,
    run_threads_ms = run_threads_ms,
    run_threads_runs = last_run_threads_runs,
    run_threads_slowest_ms = last_run_threads_slowest_ms,
    run_threads_slowest_loc = last_run_threads_slowest_loc,
    worker_pool_drain_wall_ms = worker_pool_drain_wall_ms,
    worker_pool_drain_ms = worker_pool_drain_ms,
    worker_pool_drain_messages = worker_pool_drain_messages,
    worker_pool_dispatch_ms = worker_pool_dispatch_ms,
    worker_pool_callback_ms = worker_pool_callback_ms,
    worker_pool_callbacks = worker_pool_callbacks,
    worker_pool_slowest_dispatch_ms = worker_pool_slowest_dispatch_ms,
    worker_pool_slowest_message_type = worker_pool_slowest_message_type,
    worker_pool_slowest_callback_ms = worker_pool_slowest_callback_ms,
    worker_pool_slowest_callback_name = worker_pool_slowest_callback_name,
    core_step_ms = core_step_ms,
    gc_ms = gc_ms,
    gc_atomic_phase = gc_atomic_phase,
    lua_heap_kb = lua_heap_kb,
    present_ms = renderer_stats.present_ms,
    sync_interval = renderer_stats.sync_interval,
    renderer_path = renderer_stats.path,
    draw_calls = renderer_stats.draw_calls,
    quad_instances = renderer_stats.quad_instances,
    texture_quads = renderer_stats.texture_quads,
    texture_uploads = renderer_stats.texture_uploads,
    texture_upload_bytes = renderer_stats.texture_upload_bytes,
    d3d11_glyph_push_ms = renderer_stats.d3d11_glyph_push_ms,
    d3d11_flush_quads_ms = renderer_stats.d3d11_flush_quads_ms,
    d3d11_dwm_flush_ms = renderer_stats.d3d11_dwm_flush_ms,
    d3d11_clear_state_ms = renderer_stats.d3d11_clear_state_ms,
    textview_draw_ms = textview_stats.draw_ms,
    textview_prepare_ms = textview_stats.prepare_ms,
    textview_prepare_highlight_ms = textview_stats.prepare_highlight_ms,
    textview_prepare_caret_ms = textview_stats.prepare_caret_ms,
    textview_prepare_selection_ms = textview_stats.prepare_selection_ms,
    textview_prepare_merge_ms = textview_stats.prepare_merge_ms,
    textview_gutter_ms = textview_stats.gutter_ms,
    textview_body_ms = textview_stats.body_ms,
    textview_text_ms = textview_stats.text_ms,
    textview_overlay_ms = textview_stats.overlay_ms,
    textview_highlighter_get_line_ms = textview_stats.highlighter_get_line_ms,
    textview_token_loop_ms = textview_stats.token_loop_ms,
    textview_renderer_draw_text_ms = textview_stats.renderer_draw_text_ms,
    textview_line_hint_calls = textview_stats.line_hint_calls,
    textview_line_hint_drawn = textview_stats.line_hint_drawn,
    textview_line_hint_ms = textview_stats.line_hint_ms,
    textview_line_hint_get_ms = textview_stats.line_hint_get_ms,
    textview_line_hint_normalize_ms = textview_stats.line_hint_normalize_ms,
    textview_line_hint_layout_ms = textview_stats.line_hint_layout_ms,
    textview_line_hint_measure_ms = textview_stats.line_hint_measure_ms,
    textview_line_hint_truncate_ms = textview_stats.line_hint_truncate_ms,
    textview_line_hint_draw_ms = textview_stats.line_hint_draw_ms,
    textview_line_hint_draw_text_calls = textview_stats.line_hint_draw_text_calls,
    textview_line_hint_draw_text_ms = textview_stats.line_hint_draw_text_ms,
    textview_line_hint_skip_no_hint = textview_stats.line_hint_skip_no_hint,
    textview_line_hint_skip_no_space = textview_stats.line_hint_skip_no_space,
    textview_line_hint_skip_truncated = textview_stats.line_hint_skip_truncated,
    filetree_line_hint_calls = textview_stats.filetree_line_hint_calls,
    filetree_line_hint_ms = textview_stats.filetree_line_hint_ms,
    filetree_line_hint_get_file_info_calls = textview_stats.filetree_line_hint_get_file_info_calls,
    filetree_line_hint_get_file_info_ms = textview_stats.filetree_line_hint_get_file_info_ms,
    filetree_line_hint_format_ms = textview_stats.filetree_line_hint_format_ms,
    filetree_line_hint_git_ms = textview_stats.filetree_line_hint_git_ms,
    filetree_line_hint_segments = textview_stats.filetree_line_hint_segments,
    filetree_line_hint_cache_hits = textview_stats.filetree_line_hint_cache_hits,
    filetree_line_hint_cache_misses = textview_stats.filetree_line_hint_cache_misses,
    filetree_line_hint_folder_count_hits = textview_stats.filetree_line_hint_folder_count_hits,
    filetree_line_hint_folder_count_pending = textview_stats.filetree_line_hint_folder_count_pending,
    filetree_line_hint_entry_calls = textview_stats.filetree_line_hint_entry_calls,
    filetree_line_hint_entry_ms = textview_stats.filetree_line_hint_entry_ms,
    filetree_entry_snapshot_hits = textview_stats.filetree_entry_snapshot_hits,
    filetree_entry_snapshot_builds = textview_stats.filetree_entry_snapshot_builds,
    filetree_entry_snapshot_rows = textview_stats.filetree_entry_snapshot_rows,
    filetree_entry_snapshot_build_ms = textview_stats.filetree_entry_snapshot_build_ms,
    filetree_folder_row_background_calls = textview_stats.filetree_folder_row_background_calls,
    filetree_folder_row_background_rects = textview_stats.filetree_folder_row_background_rects,
    filetree_folder_row_background_ms = textview_stats.filetree_folder_row_background_ms,
    filetree_line_is_dir_calls = textview_stats.filetree_line_is_dir_calls,
    filetree_line_is_dir_ms = textview_stats.filetree_line_is_dir_ms,
    filetree_draw_line_body_calls = textview_stats.filetree_draw_line_body_calls,
    filetree_draw_line_body_ms = textview_stats.filetree_draw_line_body_ms,
    filetree_draw_line_text_calls = textview_stats.filetree_draw_line_text_calls,
    filetree_draw_line_text_ms = textview_stats.filetree_draw_line_text_ms,
    filetree_draw_line_text_git_ms = textview_stats.filetree_draw_line_text_git_ms,
    filetree_draw_line_text_colored_calls = textview_stats.filetree_draw_line_text_colored_calls,
    filetree_draw_line_text_plain_calls = textview_stats.filetree_draw_line_text_plain_calls,
    lsp_render_tokens_calls = textview_stats.lsp_render_tokens_calls,
    lsp_render_tokens_ms = textview_stats.lsp_render_tokens_ms,
    lsp_render_tokens_matching_ms = textview_stats.lsp_render_tokens_matching_ms,
    lsp_render_tokens_capability_ms = textview_stats.lsp_render_tokens_capability_ms,
    lsp_render_tokens_latest_ms = textview_stats.lsp_render_tokens_latest_ms,
    lsp_render_tokens_cache_hits = textview_stats.lsp_render_tokens_cache_hits,
    lsp_render_tokens_cache_misses = textview_stats.lsp_render_tokens_cache_misses,
    lsp_render_tokens_line_offsets_ms = textview_stats.lsp_render_tokens_line_offsets_ms,
    lsp_render_tokens_line_offsets_lines = textview_stats.lsp_render_tokens_line_offsets_lines,
    lsp_render_tokens_scan_ms = textview_stats.lsp_render_tokens_scan_ms,
    lsp_render_tokens_scan_tokens = textview_stats.lsp_render_tokens_scan_tokens,
    lsp_render_tokens_spans = textview_stats.lsp_render_tokens_spans,
    lsp_render_tokens_base_ms = textview_stats.lsp_render_tokens_base_ms,
    lsp_render_tokens_overlay_ms = textview_stats.lsp_render_tokens_overlay_ms,
    lsp_render_tokens_schedule_calls = textview_stats.lsp_render_tokens_schedule_calls,
    textview_visible_lines = textview_stats.visible_lines,
    textview_text_lines = textview_stats.text_lines,
    textview_tokens = textview_stats.tokens,
    textview_draw_text_calls = textview_stats.draw_text_calls,
    textview_caret_draw_calls = textview_stats.caret_draw_calls,
    textview_selection_rect_calls = textview_stats.selection_rect_calls,
    textview_prepare_highlight_iters = textview_stats.prepare_highlight_iters,
    textview_prepare_caret_scan_count = textview_stats.prepare_caret_scan_count,
    textview_visible_carets = textview_stats.visible_carets,
    textview_prepare_selection_iters = textview_stats.prepare_selection_iters,
    textview_visible_selection_ranges = textview_stats.visible_selection_ranges,
    textview_selection_cache_lines = textview_stats.selection_cache_lines,
    textview_selection_cache_ranges = textview_stats.selection_cache_ranges,
    textview_selection_cache_merged_ranges = textview_stats.selection_cache_merged_ranges,
    buffer_get_selections_calls = textview_stats.buffer_get_selections_calls,
    buffer_get_selections_iters = textview_stats.buffer_get_selections_iters,
    buffer_set_selections_calls = textview_stats.buffer_set_selections_calls,
    buffer_set_selections_ms = textview_stats.buffer_set_selections_ms,
    buffer_add_selection_calls = textview_stats.buffer_add_selection_calls,
    buffer_add_selection_ms = textview_stats.buffer_add_selection_ms,
    buffer_merge_cursors_calls = textview_stats.buffer_merge_cursors_calls,
    buffer_merge_cursors_ms = textview_stats.buffer_merge_cursors_ms,
    buffer_sanitize_selection_calls = textview_stats.buffer_sanitize_selection_calls,
    buffer_sanitize_selection_ms = textview_stats.buffer_sanitize_selection_ms,
    buffer_apply_edits_calls = textview_stats.buffer_apply_edits_calls,
    buffer_apply_edits_ms = textview_stats.buffer_apply_edits_ms,
    command_calls = textview_stats.command_calls,
    command_total_ms = textview_stats.command_total_ms,
    command_predicate_ms = textview_stats.command_predicate_ms,
    command_body_ms = textview_stats.command_body_ms,
    slowest_command_ms = textview_stats.slowest_command_ms,
    slowest_command_name = textview_stats.slowest_command_name,
    statusbar_selection_ms = textview_stats.statusbar_selection_ms,
    statusbar_selection_cache_hits = textview_stats.statusbar_selection_cache_hits,
    statusbar_selection_cache_misses = textview_stats.statusbar_selection_cache_misses,
    sleep_requested_ms = sleep_requested_ms,
    sleep_actual_ms = sleep_actual_ms,
    skipped_post_present_sleep = skipped_post_present_sleep,
    total_ms = total_ms,
    over_budget = did_redraw and (total_ms > (1000 / config.fps)),
    run_mode = run_threads_mode,
  }
  for key, value in pairs(worker_pool_frame_stats) do
    core.performance_snapshot[key] = value
  end
  for _, key in ipairs(perf_diagnostic_keys) do
    core.performance_snapshot[key] = textview_stats[key]
  end
  local perf = package.loaded["core.perf"]
  if perf and perf.on_frame then perf.on_frame(core.performance_snapshot) end
  frame_pacing_stats_log {
    rad_pacing = rad_pacing,
    immediate = immediate,
    reason = immediate_reason,
    target_fps = config.fps,
    core_fps = core.fps,
    present_paced = present_paced,
    active_present_paced = active_present_paced,
    did_redraw = did_redraw,
    pending_events = pending_events_at_start,
    queue_depth = system.pending_event_count and system.pending_event_count() or (system.has_pending_events() and 1 or 0),
    event_count = step_stats.event_count,
    event_ms = step_stats.event_ms,
    update_ms = step_stats.update_ms,
    pre_draw_ms = step_stats.pre_draw_ms,
    draw_emit_ms = step_stats.draw_emit_ms,
    renderer_end_ms = step_stats.renderer_end_ms,
    frame_time_ms = step_stats.frame_time_ms,
    run_threads_ms = run_threads_ms,
    run_threads_runs = last_run_threads_runs,
    run_threads_slowest_ms = last_run_threads_slowest_ms,
    run_threads_slowest_loc = last_run_threads_slowest_loc,
    core_step_ms = core_step_ms,
    gc_ms = gc_ms,
    present_ms = renderer_stats.present_ms,
    sync_interval = renderer_stats.sync_interval,
    renderer_path = renderer_stats.path,
    draw_calls = renderer_stats.draw_calls,
    quad_instances = renderer_stats.quad_instances,
    texture_quads = renderer_stats.texture_quads,
    texture_uploads = renderer_stats.texture_uploads,
    texture_upload_bytes = renderer_stats.texture_upload_bytes,
    d3d11_glyph_push_ms = renderer_stats.d3d11_glyph_push_ms,
    d3d11_flush_quads_ms = renderer_stats.d3d11_flush_quads_ms,
    d3d11_dwm_flush_ms = renderer_stats.d3d11_dwm_flush_ms,
    d3d11_clear_state_ms = renderer_stats.d3d11_clear_state_ms,
    rencache_commands = renderer_stats.rencache_commands,
    rencache_text_commands = renderer_stats.rencache_text_commands,
    rencache_rect_commands = renderer_stats.rencache_rect_commands,
    rencache_set_clip_commands = renderer_stats.rencache_set_clip_commands,
    rencache_command_bytes = renderer_stats.rencache_command_bytes,
    rencache_text_bytes = renderer_stats.rencache_text_bytes,
    rencache_draw_text_ms = renderer_stats.rencache_draw_text_ms,
    rencache_draw_text_width_ms = renderer_stats.rencache_draw_text_width_ms,
    display_packet_replays = renderer_stats.display_packet_replays,
    display_packet_commands_replayed = renderer_stats.display_packet_commands_replayed,
    display_packet_text_commands_replayed = renderer_stats.display_packet_text_commands_replayed,
    display_packet_rect_commands_replayed = renderer_stats.display_packet_rect_commands_replayed,
    display_packet_source_bytes = renderer_stats.display_packet_source_bytes,
    display_packet_frame_bytes_copied = renderer_stats.display_packet_frame_bytes_copied,
    display_packet_replay_ms = renderer_stats.display_packet_replay_ms,
    display_packet_frame_allocation_failures = renderer_stats.display_packet_frame_allocation_failures,
    rencache_frame_failed = renderer_stats.rencache_frame_failed,
    textview_draw_ms = textview_stats.draw_ms,
    textview_gutter_ms = textview_stats.gutter_ms,
    textview_body_ms = textview_stats.body_ms,
    textview_text_ms = textview_stats.text_ms,
    textview_highlighter_get_line_ms = textview_stats.highlighter_get_line_ms,
    textview_token_loop_ms = textview_stats.token_loop_ms,
    textview_renderer_draw_text_ms = textview_stats.renderer_draw_text_ms,
    textview_visible_lines = textview_stats.visible_lines,
    textview_text_lines = textview_stats.text_lines,
    textview_tokens = textview_stats.tokens,
    textview_draw_text_calls = textview_stats.draw_text_calls,
    sleep_requested_ms = sleep_requested_ms,
    sleep_actual_ms = sleep_actual_ms,
    skipped_post_present_sleep = skipped_post_present_sleep,
    total_ms = (system.get_time() - run_step_start) * 1000,
    run_mode = run_threads_mode,
  }

  core.worker_pool_frame_stats = nil
  core.in_live_resize_frame = previous_live_resize_frame
  return true
end


function core.blink_reset()
  core.blink_start = system.get_time()
  core.blink_timer = core.blink_start
  core.redraw = true
end


local last_file_dialog_tag = 0
local function open_dialog(type, window, callback, options)
  local types = {
    ["openfile"] = system.open_file_dialog,
    ["opendirectory"] = system.open_directory_dialog,
    ["savefile"] = system.save_file_dialog,
  }

  local dialog_fn = types[type]
  assert(dialog_fn, "Invalid dialog type")

  last_file_dialog_tag = last_file_dialog_tag + 1
  core.wait_for_quit_choice()
  core.active_file_dialogs[last_file_dialog_tag] = callback
  dialog_fn(window, last_file_dialog_tag, options)
end

---Open the system file picker.
---
---Returns immediately.
---The callback will be called with the result.
---
---@param window renwindow
---@param callback fun(status: "accept"|"cancel"|"error"|"unknown", result: string[]|string|nil, filter?: integer)
---@param options? system.dialogoptions.openfile
function core.open_file_dialog(window, callback, options)
  return open_dialog("openfile", window, callback, options)
end

---Open the system directory picker.
---
---Returns immediately.
---The callback will be called with the result.
---
---@param window renwindow
---@param callback fun(status: "accept"|"cancel"|"error"|"unknown", result: string[]|string|nil, filter?: integer)
---@param options? system.dialogoptions.opendirectory
function core.open_directory_dialog(window, callback, options)
  return open_dialog("opendirectory", window, callback, options)
end

---Open the system save file picker.
---
---Returns immediately.
---The callback will be called with the result.
---
---@param window renwindow
---@param callback fun(status: "accept"|"cancel"|"error"|"unknown", result: string[]|string|nil, filter?: integer)
---@param options? system.dialogoptions.savefile
function core.save_file_dialog(window, callback, options)
  return open_dialog("savefile", window, callback, options)
end


function core.request_cursor(value)
  core.cursor_change_req = value
end


function core.on_error(err)
  core.custom_log("ERROR", false, false, "Fatal error: %s", tostring(err))
  if core.session_log then core.session_log:flush() end
  if startup and startup.active() then
    startup.finish("error", tostring(err))
  end
  -- write error to file
  local fp = io.open(USERDIR .. PATHSEP .. "error.txt", "wb")
  fp:write("Error: " .. tostring(err) .. "\n")
  fp:write(debug.traceback("", 4) .. "\n")
  fp:close()
  -- Save a copy of all unsaved Buffers.
  for _, buffer in ipairs(core.buffers) do
    if buffer:is_dirty() and buffer.filename then
      pcall(buffer.save, buffer, buffer.filename .. "~", buffer.abs_filename and (buffer.abs_filename .. "~"))
    end
  end
end


local alerted_deprecations = {}
---Show deprecation notice once per `kind`.
---
---@param kind string
function core.deprecation_log(kind)
  if alerted_deprecations[kind] then return end
  alerted_deprecations[kind] = true
  core.warn("Used deprecated functionality [%s]. Check if your plugins are up to date.", kind)
end


return core
