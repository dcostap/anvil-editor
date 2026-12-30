local common = require "core.common"
local core = require "core"
local Editor = require "core.editor"
local ImageView = require "core.imageview"
local command = require "core.command"
local config = require "core.config"
local fs = require "core.fs"
local machine_folders = require "core.machine_folders"
local machine_server = dofile("tests/fixtures/machine_server.lua")
local panes = require "core.panes"
local Project = require "core.project"
local project_files = require "core.project_files"
local filetree = require "plugins.filetree"
local test = require "core.test"

-- Seam: the File Tree in a Project process that uses a Machine. The Machine keeps its files under a private
-- folder (`--test-root`). The Client has other files at the same path, and the Machine guard refuses raw reads
-- of them.
test.describe("File Tree on a Machine", function()
  local raw_open, raw_list_dir = io.open, system.list_dir

  local function write_file(path, text)
    common.mkdirp(common.dirname(path))
    local file = assert(raw_open(path, "wb"))
    file:write(text)
    file:close()
  end

  local function machine_copy(context, path)
    return context.store .. PATHSEP .. path:gsub("^(%a):", "%1")
  end

  -- The File Tree shown in the test. Each wait updates it, as each frame does.
  local shown

  local function open_tree(context)
    shown = assert(filetree.new(context.project))
    panes.create { factory = function() return shown end }
    core.active_view = shown
    return shown
  end

  local function wait_until(condition)
    local deadline = system.get_time() + 15
    while not condition() and system.get_time() < deadline do
      if shown then shown:update() end
      coroutine.yield(0.02)
    end
    return condition()
  end

  local function text(tree) return table.concat(tree.buffer.lines) end

  test.before_each(function(context)
    -- The mapped path holds this folder twice, so a short name stays within the Windows path limit.
    context.root = system.absolute_path(USERDIR) .. PATHSEP .. "mt" .. math.floor(system.get_time() * 1000) % 1000000
    context.user = context.root .. PATHSEP .. "user"
    context.store = context.root .. PATHSEP .. "machine"
    context.project = context.root .. PATHSEP .. "project"
    test.ok(common.mkdirp(context.user))
    write_file(context.project .. PATHSEP .. "client-only.md", "Client\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "notes.md"), "Notes\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "sub" .. PATHSEP .. "plan.md"), "Plan\n")
    context.projects, context.active = core.projects, core.active_view
    core.projects = { Project(context.project) }
    context.server = machine_server.start(context.user, { "--test-root", context.store, context.project })
    fs.use_machine(machine_server.discovery_path(context.user), { context.project })
  end)

  test.after_each(function(context)
    if context.restore then context.restore() end
    core.nag_view.queue = {}
    if core.nag_view.visible then core.nag_view:next() end
    panes.reset_for_tests()
    shown = nil
    core.active_view = context.active
    machine_folders.clear()
    project_files.invalidate(context.project)
    fs.use_local()
    core.projects = context.projects
    machine_server.stop(context.server)
    test.ok(test.remove_tree(context.root))
  end)

  test.it("lists the Machine's folders and shows a change on the Machine", function(context)
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("notes.md", 1, true) ~= nil end), text(tree))
    test.ok(text(tree):find("sub/", 1, true), text(tree))
    test.is_nil(text(tree):find("client-only.md", 1, true))

    write_file(machine_copy(context, context.project .. PATHSEP .. "new.md"), "New\n")
    test.ok(wait_until(function() return text(tree):find("new.md", 1, true) ~= nil end), text(tree))
    -- A file command, such as New Directory, reports its Machine path to the File Tree.
    local synced, err = pcall(tree.sync_path, tree, context.project .. PATHSEP .. "new.md", "command")
    test.ok(synced, err)

    -- Up Directory stays in the Machine's Project. The folder above it is a folder of this PC.
    test.ok(tree:change_directory(context.project .. PATHSEP .. "sub"))
    tree:up_dir()
    test.ok(common.path_equals(tree.current_dir, context.project), tree.current_dir)
    tree:up_dir()
    test.ok(common.path_equals(tree.current_dir, context.project), tree.current_dir)
  end)

  test.it("adds a Machine folder as a Vendored Project Path, and refuses a folder of this PC", function(context)
    local paths = require "plugins.project_paths"
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("sub/", 1, true) ~= nil end), text(tree))
    local local_folder = context.root .. PATHSEP .. "local"
    test.ok(common.mkdirp(local_folder))
    local ok, err = pcall(function()
      local entry, message = paths.add(context.project .. PATHSEP .. "sub")
      test.equal(entry and entry.role, "vendored", message)
      entry, message = paths.add(local_folder)
      test.is_nil(entry)
      test.ok(message)
    end)
    require("core.project_paths").configure_workspace {}
    test.ok(ok, err)
  end)

  test.it("opens a file that the Project's ignore rules hide from File Search", function(context)
    write_file(machine_copy(context, context.project .. PATHSEP .. ".ignore"), "ignored.md\n")
    write_file(machine_copy(context, context.project .. PATHSEP .. "ignored.md"), "Ignored\n")
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("ignored.md", 1, true) ~= nil end), text(tree))
    for _, entry in ipairs(tree:build_entries(false)) do
      if entry.text == "ignored.md" then tree.buffer:set_selection(entry.line, 1) end
    end
    test.ok(tree:open_item(), "The ignored file did not open")
    local path = context.project .. PATHSEP .. "ignored.md"
    test.ok(wait_until(function()
      local buffer = core.buffer_registry:find(path)
      return buffer and not buffer:is_loading() and table.concat(buffer.lines) == "Ignored\n"
    end), "The ignored file did not load the Machine's text")
  end)

  -- Opens a Machine file whose name does not tell its type, and returns the actions of the question.
  local function ask(context, name, bytes)
    write_file(machine_copy(context, context.project .. PATHSEP .. name), bytes)
    -- A Terminal link names its file with forward slashes.
    core.open_file(((context.project .. PATHSEP .. name):gsub("\\", "/")))
    test.ok(wait_until(function() return core.nag_view.visible end), "Anvil did not ask how to open the file")
    local actions = {}
    for _, option in ipairs(core.nag_view.options) do actions[option.action] = true end
    return actions
  end

  local function choose(action)
    for i, option in ipairs(core.nag_view.options) do
      if option.action == action then
        core.nag_view:change_hovered(i)
        return command.perform("core:select_dialog_entry")
      end
    end
    error("The question has no option " .. action)
  end

  -- Downloads go to a folder of the test. `context.shown` and `context.opened` name what Windows got.
  local function capture_downloads(context)
    local download = require "core.machine_download"
    local folder, show, open = download.folder, system.show_in_folder, common.open_in_system
    context.downloads = context.root .. PATHSEP .. "downloads"
    download.folder = function() return context.downloads end
    system.show_in_folder = function(path) context.shown = path return true end
    common.open_in_system = function(path) context.opened = path return true end
    context.restore = function()
      download.folder, system.show_in_folder, common.open_in_system = folder, show, open
    end
  end

  local function read_file(path)
    local file = assert(raw_open(path, "rb"))
    local bytes = file:read("*a")
    file:close()
    return bytes
  end

  test.it("asks how to open a Machine's program, and downloads it to show it in File Explorer", function(context)
    capture_downloads(context)
    -- Longer than one part and than the limit of a whole file read.
    local bytes = "MZ\0" .. string.rep("0123456789abcdef", 1100000) .. "end"
    local actions = ask(context, "tool.exe", bytes)
    test.equal(panes.count(), 0)
    test.ok(actions.download and actions.text)
    test.not_ok(actions.download_open, "The question must not offer to run a program away from its folder")
    choose("download")
    test.ok(wait_until(function() return context.shown end), "The download did not finish")
    test.equal(context.shown, context.downloads .. PATHSEP .. "tool.exe")
    test.ok(read_file(context.shown) == bytes, "The download changed the file")
    test.is_nil(context.opened)

    -- A second download keeps the first file.
    context.shown = nil
    require("core.machine_download").start(((context.project .. PATHSEP .. "tool.exe"):gsub("\\", "/")))
    test.ok(wait_until(function() return context.shown end), "The second download did not finish")
    test.equal(context.shown, context.downloads .. PATHSEP .. "tool (1).exe")
    test.equal(#system.list_dir(context.downloads), 2, "A partial file stayed")
  end)

  test.it("opens a downloaded document with its app, or the Machine's file as text", function(context)
    capture_downloads(context)
    ask(context, "report.pdf", "%PDF\0body")
    choose("download_open")
    test.ok(wait_until(function() return context.opened end), "The download did not open")
    test.equal(read_file(context.opened), "%PDF\0body")
    test.is_nil(context.shown)

    core.open_file(context.project .. PATHSEP .. "report.pdf")
    test.ok(wait_until(function() return core.nag_view.visible end))
    choose("text")
    test.equal(panes.count(), 1)
    local buffer = panes.active().current_view.buffer
    test.ok(common.path_equals(buffer.abs_filename, context.project .. PATHSEP .. "report.pdf"))
    test.ok(wait_until(function() return not buffer:is_loading() end))
    core.buffer_registry:remove(buffer, true)
  end)

  test.it("opens a Machine's text file with an unknown name without a question", function(context)
    write_file(machine_copy(context, context.project .. PATHSEP .. "LICENCE.unknown"), "Text\n")
    core.open_file(context.project .. PATHSEP .. "LICENCE.unknown")
    test.ok(wait_until(function() return panes.count() == 1 end), "The file did not open")
    test.not_ok(core.nag_view.visible)
    local buffer = panes.active().current_view.buffer
    test.ok(wait_until(function() return not buffer:is_loading() end))
    test.equal(buffer.lines[1], "Text\n")
    core.buffer_registry:remove(buffer, true)
  end)

  test.it("keeps the View that replaced a Pane's View while the Machine answered", function(context)
    write_file(machine_copy(context, context.project .. PATHSEP .. "slow.unknown"), "Text\n")
    local tree = open_tree(context)
    panes.focus(panes.pane_for_view(tree))
    core.open_file(context.project .. PATHSEP .. "slow.unknown")
    local other = assert(core.open_text("other", { placement = "current" }))
    -- A later request gets its reply after the read of the file.
    test.is_nil(fs.wait(fs.stat, { context.project }))
    test.equal(panes.active().current_view, other)
    test.is_nil(core.buffer_registry:find(context.project .. PATHSEP .. "slow.unknown"))
  end)

  test.it("removes the partial file of a failed download", function(context)
    capture_downloads(context)
    local errors, error_log = {}, core.error
    core.error = function(fmt, ...) errors[#errors + 1] = string.format(fmt, ...) end
    local ok, err = pcall(function()
      require("core.machine_download").start(context.project .. PATHSEP .. "gone.exe")
      test.ok(wait_until(function() return #errors > 0 end), "The failed download showed no error")
      write_file(machine_copy(context, context.project .. PATHSEP .. "big.bin"), string.rep("\0", 12 * 1024 * 1024))
      require("core.machine_download").start(context.project .. PATHSEP .. "big.bin")
      local part = context.downloads .. PATHSEP .. "big.bin.part"
      test.ok(wait_until(function() return system.get_file_info(part) end), "The download did not start")
      machine_server.stop(context.server)
      test.ok(wait_until(function() return #errors > 1 end), "The lost connection showed no error")
      test.same(system.list_dir(context.downloads), {})
    end)
    core.error = error_log
    test.ok(ok, err)
    test.is_nil(context.shown)
  end)

  test.it("restores its folders before the Machine's listings arrive", function(context)
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("sub/", 1, true) ~= nil end), text(tree))
    for _, entry in ipairs(tree:build_entries(false)) do
      if entry.text == "sub" then tree.buffer:set_selection(entry.line, 1) end
    end
    test.ok(tree:open_item(), "The folder did not expand")
    test.ok(wait_until(function() return text(tree):find("plan.md", 1, true) ~= nil end), text(tree))
    local state = tree:get_state()
    local sub = context.project .. PATHSEP .. "sub"

    -- A Workspace restore runs before the Project process has the Machine's file list or listings.
    for _, saved in ipairs({ state, { root = sub, current_dir = sub } }) do
      machine_folders.clear()
      project_files.invalidate(context.project)
      local restored = test.not_nil(filetree.from_state(saved), "The File Tree was not restored: " .. saved.root)
      shown = restored
      panes.create { factory = function() return restored end }
      -- The restore replaces the tree's text, so the tree takes no edits until it ends.
      local before = text(restored)
      restored.buffer:set_selection(1, 1)
      restored:on_text_input("x")
      test.equal(text(restored), before, "A typed edit reached the tree during the restore")
      test.ok(wait_until(function() return text(restored):find("plan.md", 1, true) ~= nil end), text(restored))
      test.ok(wait_until(function() return restored:can_edit("text input") end), "The tree stayed read-only")
    end
  end)

  test.it("opens the Machine's image", function(context)
    local path = context.project .. PATHSEP .. "picture.png"
    test.ok(canvas.new(8, 6, { 40, 100, 180, 255 }, true):save_image(machine_copy(context, path)))
    local view = test.not_nil(core.open_file(path))
    shown = view
    test.ok(wait_until(function() return view.image ~= nil end), tostring(view.errmsg))
    test.same({ view.image:get_size() }, { 8, 6 })

    -- A Workspace restore makes the View before the Machine's file list and bytes arrive.
    project_files.invalidate(context.project)
    local restored = test.not_nil(ImageView.from_state({ path = path, zoom_mode = "fixed", zoom_scale = 4,
      scroll = { x = 10, y = 5, to = { x = 10, y = 5 } } }))
    test.ok(wait_until(function() return restored.image ~= nil end), tostring(restored.errmsg))
    test.same({ -restored.image_x, -restored.image_y }, { 10, 5 })
  end)

  test.it("makes a folder, and renames and deletes an open file, with the file commands", function(context)
    local path = context.project .. PATHSEP .. "notes.md"
    local buffer = core.open_buffer(path)
    shown = Editor(buffer)
    panes.focus(panes.create { factory = function() return shown end })
    test.ok(wait_until(function() return not buffer:is_loading() end), "The Machine's file did not open")
    buffer:insert(1, 1, "Renamed ")

    test.ok(command.perform("editor:rename"), "Rename did not run")
    core.global_prompt_bar:set_text("renamed.md")
    core.global_prompt_bar:submit()
    local renamed = context.project .. PATHSEP .. "renamed.md"
    test.ok(wait_until(function()
      return common.path_equals(buffer.abs_filename, renamed) and not buffer:is_dirty()
    end), "The file was not renamed and saved: " .. tostring(buffer.abs_filename))
    local file = assert(raw_open(machine_copy(context, renamed), "rb"))
    test.equal(file:read("*a"), "Renamed Notes\n")
    file:close()
    test.is_nil(system.get_file_info(machine_copy(context, path)))

    command.perform("editor:delete")
    test.ok(wait_until(function() return system.get_file_info(machine_copy(context, renamed)) == nil end),
      "The Machine's file was not deleted")

    command.perform("core:create_directory")
    core.global_prompt_bar:set_text("made" .. PATHSEP .. "deep")
    core.global_prompt_bar:submit()
    test.ok(wait_until(function()
      local info = system.get_file_info(machine_copy(context, context.project .. PATHSEP .. "made" .. PATHSEP .. "deep"))
      return info and info.type == "dir"
    end), "The Machine has no new folder")
    test.same(raw_list_dir(context.project), { "client-only.md" })
  end)

  test.it("saves a new Buffer as a Machine file, and asks before it overwrites one", function(context)
    local show = core.nag_view.show
    local prompt
    core.nag_view.show = function(_, title, _, _, callback) prompt = { title = title, choose = callback } end
    local function save_as(name)
      local buffer = core.open_buffer()
      shown = Editor(buffer)
      panes.focus(panes.create { factory = function() return shown end })
      buffer:insert(1, 1, "Fresh")
      test.ok(command.perform("editor:save_as"), "Save As did not run")
      core.global_prompt_bar:set_text(name)
      core.global_prompt_bar:submit()
      return buffer
    end
    local ok, err = pcall(function()
      local fresh = save_as("fresh.md")
      test.ok(wait_until(function() return not fresh:is_dirty() end), "The new file was not saved")
      local file = assert(raw_open(machine_copy(context, context.project .. PATHSEP .. "fresh.md"), "rb"))
      test.equal((file:read("*a"):gsub("\r\n", "\n")), "Fresh\n")
      file:close()

      save_as("notes.md")
      test.ok(wait_until(function() return prompt ~= nil end), "The overwrite choice did not show")
      test.equal(prompt.title, "Overwrite Existing File")
    end)
    core.nag_view.show = show
    test.ok(ok, err)
  end)

  test.it("uploads a file from this PC into a note's attachment folder", function(context)
    local path = context.project .. PATHSEP .. "notes.md"
    local buffer = core.open_buffer(path)
    shown = Editor(buffer)
    panes.focus(panes.create { factory = function() return shown end })
    test.ok(wait_until(function() return not buffer:is_loading() end), "The Machine's file did not open")
    local source = context.root .. PATHSEP .. "pasted.png"
    write_file(source, "image bytes")

    local ok, result = require("core.markdown.attachments").import_file(shown, source)
    test.ok(ok, result)
    test.ok(common.path_belongs_to(result.path, context.project), result.path)
    local file = assert(raw_open(machine_copy(context, result.path), "rb"))
    test.equal(file:read("*a"), "image bytes")
    file:close()
    test.ok(table.concat(buffer.lines):find(result.text, 1, true), table.concat(buffer.lines))
    test.same(raw_list_dir(context.project), { "client-only.md" })

    -- The upload waits for the Machine. The test holds its first reply, and acts on the note meanwhile.
    local function upload_while(act)
      local stat, held = fs.stat, nil
      fs.stat = function(paths, done)
        if held == nil then held = function() stat(paths, done) end else stat(paths, done) end
      end
      local finished, upload_ok, upload_result
      core.add_thread(function()
        upload_ok, upload_result = require("core.markdown.attachments").import_file(shown, source)
        finished = true
      end)
      local waited = wait_until(function() return held ~= nil end)
      fs.stat = stat
      test.ok(waited, "The upload did not ask the Machine")
      act()
      held()
      test.ok(wait_until(function() return finished end), "The upload did not finish")
      return upload_ok, upload_result
    end

    -- A selection that moves during the upload keeps its text. The link goes where the user pasted it.
    local before = table.concat(buffer.lines)
    shown:set_selection_state({ selections = { 1, 1, 1, 1 }, last_selection = 1 })
    ok, result = upload_while(function()
      shown:set_selection_state({ selections = { 1, 1, 1, 3 }, last_selection = 1 })
    end)
    test.ok(ok, result)
    test.equal(table.concat(buffer.lines), result.text .. before)

    -- Text typed during the upload stays, and gets no link. The upload keeps the file.
    before = table.concat(buffer.lines)
    ok, result = upload_while(function() buffer:insert(1, 1, "Typed ") end)
    test.not_ok(ok)
    test.equal(table.concat(buffer.lines), "Typed " .. before)

    -- A note that gets a new name during the upload gets no link. A Markdown link is relative to the note's folder.
    before = table.concat(buffer.lines)
    local name, path = buffer.filename, buffer.abs_filename
    ok, result = upload_while(function()
      buffer:set_filename("sub/renamed.md", context.project .. PATHSEP .. "sub" .. PATHSEP .. "renamed.md")
    end)
    buffer:set_filename(name, path)
    test.not_ok(ok)
    test.equal(table.concat(buffer.lines), before)
  end)

  local function find_entry(tree, name)
    for _, entry in ipairs(tree:build_entries(false)) do
      if entry.text == name then return entry end
    end
    error("Missing entry: " .. name)
  end

  test.it("creates, renames and deletes the Machine's files", function(context)
    config.plugins.filetree.delete_to_trash, context.trash = false, config.plugins.filetree.delete_to_trash
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("notes.md", 1, true) ~= nil end), text(tree))
    local notes = find_entry(tree, "notes.md")
    tree.buffer:insert(notes.line, 1, "renamed-")
    tree:sync_meta()
    local sub = find_entry(tree, "sub")
    tree.buffer:remove(sub.line, 1, sub.line + 1, 1)
    tree:sync_meta()
    local last = #tree.buffer.lines
    tree.buffer:insert(last, #tree.buffer.lines[last], "\nmade/new.md")
    tree:sync_meta()
    local plan, err = tree:plan_changes()
    test.not_nil(plan, err)
    local done
    tree:apply_plan(plan, function(changed) done = changed end)
    test.ok(wait_until(function() return done ~= nil end), "the File Tree did not finish its changes")
    config.plugins.filetree.delete_to_trash = context.trash
    test.ok(done)

    local function on_machine(name) return system.get_file_info(machine_copy(context, context.project .. PATHSEP .. name)) end
    test.ok(on_machine("renamed-notes.md"))
    test.is_nil(on_machine("notes.md"))
    test.equal(on_machine("made" .. PATHSEP .. "new.md").type, "file")
    test.is_nil(on_machine("sub"))
    -- The Client's copy at the same path does not change.
    test.same(raw_list_dir(context.project), { "client-only.md" })
    test.ok(wait_until(function() return text(tree):find("renamed-notes.md", 1, true) ~= nil end), text(tree))
    test.is_nil(text(tree):find("sub/", 1, true))
  end)

  test.it("takes no edits while it applies its changes on the Machine", function(context)
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("notes.md", 1, true) ~= nil end), text(tree))
    local notes = find_entry(tree, "notes.md")
    tree.buffer:insert(notes.line, 1, "renamed-")
    tree:sync_meta()
    local plan, err = tree:plan_changes()
    test.not_nil(plan, err)
    local done, second
    tree:apply_plan(plan, function(changed) done = changed end)
    tree:apply_plan(plan, function(changed) second = changed end)
    local before = text(tree)
    tree.buffer:set_selection(1, 1)
    tree:on_text_input("x")
    test.equal(text(tree), before, "A typed edit reached the tree during the apply")
    test.ok(wait_until(function() return done ~= nil end), "the File Tree did not finish its changes")
    test.ok(done)
    test.is_nil(second, "A second apply ran during the first")
    test.ok(tree:can_edit("text input"), "The tree stayed read-only")
  end)

  test.it("reports a delete that cannot reach the Machine", function(context)
    local tree = open_tree(context)
    test.ok(wait_until(function() return text(tree):find("notes.md", 1, true) ~= nil end), text(tree))
    local notes = find_entry(tree, "notes.md")
    tree.buffer:remove(notes.line, 1, notes.line + 1, 1)
    tree:sync_meta()
    local plan, err = tree:plan_changes()
    test.not_nil(plan, err)
    machine_server.stop(context.server)
    test.ok(wait_until(function() return fs.machine.state == "waiting" end), "The Client did not see the disconnect")

    local errors, error_fn = {}, core.error
    core.error = function(...) errors[#errors + 1] = string.format(...) end
    local done
    tree:apply_plan(plan, function(changed) done = changed end)
    local finished = wait_until(function() return done ~= nil end)
    core.error = error_fn
    test.ok(finished, "the File Tree did not finish its changes")
    test.equal(done, false)
    test.equal(#errors, 1, table.concat(errors, "\n"))
    test.is_nil(text(tree):find("notes.md", 1, true), "The tree lost the user's edit")
  end)
end)
