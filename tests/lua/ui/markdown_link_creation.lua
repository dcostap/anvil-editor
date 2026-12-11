local core = require "core"
local common = require "core.common"
local Editor = require "core.editor"
local Project = require "core.project"
local panes = require "core.panes"
local test = require "core.test"
local markdown = require "core.markdown"
local live = require "core.markdown.live_render"
local links = require "core.markdown.links"

test.describe("Markdown missing link activation", function()
  test.before_each(function(c)
    panes.reset_for_tests()
    c.projects = core.projects
    c.root = USERDIR .. PATHSEP .. "link-create-" .. system.get_process_id()
      .. "-" .. math.floor(system.get_time() * 1000000)
    test.ok(common.mkdirp(c.root))
    c.source = c.root .. PATHSEP .. "Source.md"
    local file = assert(io.open(c.source, "wb")); file:write("# Source\n"); file:close()
    core.projects = { Project(c.root) }
    c.index = markdown.vault_index.get_index(c.root):rebuild("creation-test")
    c.buffer = core.open_buffer(c.source)
    c.view = panes.place(function() return Editor(c.buffer) end, { placement = "new", focus = true })
    local deadline = system.get_time() + 5
    while not c.index:can_resolve() and system.get_time() < deadline do coroutine.yield(0.01) end
    test.ok(c.index:can_resolve())
    live.refresh_view(c.view)
    c.show, c.open, c.warn = core.nag_view.show, core.open_file, core.warn
    c.confirmations = 0
    core.nag_view.show = function(_, title, text, choices, submit)
      c.confirm, c.confirmations = submit, c.confirmations + 1
    end
    core.open_file = function(path, options) c.opened, c.open_options = path, options; return {} end
    core.warn = function(...) c.warning = string.format(...) end
  end)

  test.after_each(function(c)
    core.nag_view.show, core.open_file, core.warn = c.show, c.open, c.warn
    panes.reset_for_tests()
    c.buffer:clean()
    for i = #core.buffers, 1, -1 do
      if core.buffers[i] == c.buffer then table.remove(core.buffers, i) end
    end
    c.buffer:on_close()
    core.projects = c.projects
    common.rm(c.root, true)
  end)

  test.it("creates a missing note and its folders only after confirmation", function(c)
    local link = links.from_target("wiki", "folder/New")
    test.ok(live.open_link(c.view, { link = link }))
    test.ok(c.confirm, "activation should request confirmation")
    local path = common.normalize_path(c.root .. PATHSEP .. "folder" .. PATHSEP .. "New.md")
    test.is_nil(system.get_file_info(path))
    c.confirm({ text = "Cancel" })
    test.is_nil(system.get_file_info(common.dirname(path)))
    c.confirm({ text = "Create Note" })
    test.equal(system.get_file_info(path).type, "file")
    test.equal(c.opened, path)
  end)

  test.it("asks once when the link is activated again while the note index loads", function(c)
    local ready = false
    c.index.can_resolve = function() return ready end
    c.index.resolve_preview = function(self, link, path)
      if not ready then return { status = "pending" } end
      return getmetatable(self).resolve_preview(self, link, path)
    end
    local link = links.from_target("wiki", "New")
    test.ok(live.open_link(c.view, { link = link }))
    test.ok(live.open_link(c.view, { link = link }))
    ready = true
    local deadline = system.get_time() + 5
    while not c.confirm and system.get_time() < deadline do coroutine.yield(0.01) end
    for _ = 1, 10 do coroutine.yield(0.01) end
    c.index.can_resolve, c.index.resolve_preview = nil, nil
    test.equal(c.confirmations, 1)
  end)

  test.it("creates the file that a Markdown link names, and opens it the next time", function(c)
    local link = links.from_target("markdown", "notes/todo.txt")
    test.ok(live.open_link(c.view, { link = link }))
    c.confirm({ text = "Create Note" })
    local path = common.normalize_path(c.root .. PATHSEP .. "notes" .. PATHSEP .. "todo.txt")
    test.equal(system.get_file_info(path).type, "file")
    test.equal(c.opened, path)
    c.confirm, c.opened = nil, nil
    test.ok(live.open_link(c.view, { link = link }))
    test.is_nil(c.confirm)
    test.equal(c.opened, path)
  end)

  test.it("resolves and opens an existing file that a Wikilink names with its extension", function(c)
    local path = common.normalize_path(c.root .. PATHSEP .. "attachments" .. PATHSEP .. "spec.html")
    test.ok(common.mkdirp(common.dirname(path)))
    local file = assert(io.open(path, "wb")); file:write("<html></html>\n"); file:close()
    local link = links.from_target("wiki", "attachments/spec.html")
    local resolution = c.index:resolve(link, c.source)
    test.equal(resolution.status, "resolved")
    test.equal(common.normalize_path(resolution.path), path)
    test.ok(live.open_link(c.view, { link = link }))
    test.is_nil(c.confirm)
    test.equal(c.opened, path)
  end)

  test.it("asks how to open a clicked link to another file, as a Terminal link does", function(c)
    local path = common.normalize_path(c.root .. PATHSEP .. "spec.html")
    local file = assert(io.open(path, "wb")); file:write("<html></html>\n"); file:close()
    local menu = require "core.context_menu"
    local default_app_name, open_in_system = system.default_app_name, system.open_in_system
    local launched
    system.default_app_name = function(ext) if ext == ".html" then return "Chrome" end end
    system.open_in_system = function(target) launched = target; return true end
    local ok, err = pcall(function()
      local link = links.from_target("wiki", "spec.html")
      test.ok(live.open_link(c.view, { link = link, x = 20, y = 20 }))
      test.is_nil(c.opened)
      test.same(menu.labels(), { "spec.html", "-", "Open with Chrome", "Open in Anvil", "Show in OS File Explorer" })
      test.ok(menu.choose("Open with Chrome"))
      test.ok(common.path_equals(launched, path))
      test.ok(live.open_link(c.view, { link = link, x = 20, y = 20 }))
      test.ok(menu.choose("Open in Anvil"))
      test.equal(c.opened, path)
      c.opened = nil
      test.ok(live.open_link(c.view, { link = links.from_target("wiki", "Source"), x = 20, y = 20 }))
      test.not_ok(menu.is_open())
      test.ok(common.path_equals(c.opened, c.source))
    end)
    menu.close()
    system.default_app_name, system.open_in_system = default_app_name, open_in_system
    assert(ok, err)
  end)

  test.it("does not offer to create missing images or attachments", function(c)
    for _, link in ipairs({ links.from_target("image", "image.png"), links.from_target("wiki", "file.pdf") }) do
      test.ok(not live.open_link(c.view, { link = link }))
      test.is_nil(c.confirm)
      test.is_nil(c.opened)
    end
  end)

  test.it("keeps a note that appears while confirmation is open", function(c)
    test.ok(live.open_link(c.view, { link = links.from_target("wiki", "New") }))
    local path = common.normalize_path(c.root .. PATHSEP .. "New.md")
    local file = assert(io.open(path, "wb")); file:write("Keep this note\n"); file:close()
    c.confirm({ text = "Create Note" })
    file = assert(io.open(path, "rb"))
    test.equal(file:read("*a"), "Keep this note\n")
    file:close()
    test.equal(c.opened, path)
  end)

  test.it("warns about a missing heading without opening the note or moving the caret", function(c)
    local deadline = system.get_time() + 5
    local entry
    repeat
      entry = c.index:note(c.source)
      if entry and entry.buffer == c.buffer and entry.buffer_revision == c.buffer.text_revision then break end
      coroutine.yield(0.01)
    until system.get_time() >= deadline
    test.equal(test.not_nil(entry).buffer_revision, c.buffer.text_revision)
    c.view:set_selection_state({ selections = { 1, 3, 1, 3 }, last_selection = 1 })
    local selection, focus = c.view:get_selection_state(), core.active_view
    test.equal(live.open_link(c.view, { link = links.from_target("wiki", "Source#Missing") }), false)
    test.is_nil(c.confirm)
    test.is_nil(c.opened)
    test.same(c.view:get_selection_state(), selection)
    test.equal(core.active_view, focus)
    test.contains(c.warning, "Source#Missing")
    local file = assert(io.open(c.source, "rb"))
    test.equal(file:read("*a"), "# Source\n")
    file:close()
  end)

  test.it("opens an existing heading immediately after a code fence", function(c)
    local path = c.root .. PATHSEP .. "Functions.md"
    local file = assert(io.open(path, "wb"))
    file:write("```\n# Not a heading\n```\n#### CreaMovimientoStock(datos de ConsumosIncidencia)\nBody\n")
    file:close()
    c.index:rebuild("heading-after-fence-test")
    test.ok(live.open_link(c.view, {
      link = links.from_target("wiki", "Functions#CreaMovimientoStock(datos de ConsumosIncidencia)"),
    }))
    local deadline = system.get_time() + 10
    while not c.opened and system.get_time() < deadline do coroutine.yield(0.01) end
    test.equal(c.opened, common.normalize_path(path))
    test.equal(c.open_options.line, 4)
    test.is_nil(c.warning)
    test.is_nil(c.confirm)
    test.ok(c.index:resolve(links.from_target("wiki", "Functions#Not a heading"), c.source).subtarget_missing)
  end)

  test.it("does not create notes outside the Project", function(c)
    test.ok(not live.open_link(c.view, { link = links.from_target("wiki", "../../Outside") }))
    test.is_nil(c.confirm)
    test.is_nil(c.opened)
  end)

  test.it("visually distinguishes missing link targets from valid and unchecked links", function(c)
    c.buffer:insert(1, #c.buffer.lines[1], "\n[[Source]] [[Missing]] [[Source#Absent]] [web](https://example.com)\n\n")
    c.view:set_wrapping_enabled(false)
    c.view:set_selection_state({ selections = { 3, 1, 3, 1 }, last_selection = 1 })
    live.refresh_view(c.view)
    local colors = {}
    local deadline = system.get_time() + 5
    repeat
      coroutine.yield(0.01)
      live.refresh_view(c.view)
      for _, fragment in ipairs(c.view:iter_line_render_fragments(c.view:get_line_render(2))) do
        if fragment.link then colors[fragment.link.raw_target] = fragment.color end
      end
    until colors["https://example.com"] or system.get_time() >= deadline
    test.ok(colors.Source and colors.Missing and colors["Source#Absent"] and colors["https://example.com"])
    test.ok(colors.Missing ~= colors.Source, "missing notes should look different from valid links")
    test.ok(colors["Source#Absent"] ~= colors.Source, "missing headings should look different from valid links")
    test.equal(colors["https://example.com"], colors.Source)
  end)
end)
