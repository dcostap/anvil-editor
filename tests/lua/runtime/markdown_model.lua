local Buffer = require "core.buffer"
local markdown_model = require "core.markdown.model"
local test = require "core.test"
local worker_pool = require "core.worker_pool"

local function make_buffer(text, filename)
  filename = filename or "model.md"
  local buffer = Buffer(filename, filename, true)
  buffer:insert(1, 1, text)
  buffer:clear_undo_redo()
  return buffer
end

local function wait_status(instance, wanted, timeout)
  local deadline = system.get_time() + (timeout or 5)
  repeat
    local pool = worker_pool.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    if instance.status == wanted then return true end
    coroutine.yield(0.01)
  until system.get_time() >= deadline
  return instance.status == wanted
end

local function find_node(nodes, node_type)
  for _, node in ipairs(nodes or {}) do
    if node.type == node_type then return node end
  end
end

test.describe("Markdown semantic model", function()
  test.it("keeps read-only snapshots asynchronous during pre-draw settling", function()
    local buffer = make_buffer("# Preview\n")
    buffer.read_only = true
    local instance = markdown_model.get(buffer)
    instance:add_listener("preview", function() end)
    instance:settle(1000)
    local after_settle = instance.status
    test.ok(wait_status(instance, "ready", 30), instance.reason)
    test.not_nil(find_node(instance:nodes_for_lines(1, 1), "heading"))
    markdown_model.close(buffer, "test")
    test.equal(after_settle, "pending", "the UI thread must leave a read-only parse to its worker")
  end)

  test.it("completes fenced-code info metadata from a body-line lookup", function()
    local buffer = make_buffer("```javascript title=example\nconst value = 1\n```\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)

    local fenced, reason = instance:fenced_node_for_line(2)
    test.not_nil(fenced, reason)
    test.equal(fenced.type, "code_fenced")
    test.not_nil(fenced.attributes.code_info)
    test.equal(fenced.attributes.code_info.line1, 1)
    test.equal(
      buffer.lines[1]:sub(
        fenced.attributes.code_info.col1,
        fenced.attributes.code_info.col2 - 1
      ),
      "javascript title=example"
    )
    markdown_model.close(buffer, "test")
  end)

  test.it("shares one asynchronously published model per Buffer", function()
    local buffer = make_buffer("# Heading\n\nText with **bold** and *italic*.\n")
    local first = markdown_model.get(buffer)
    local second = markdown_model.get(buffer)
    test.equal(first, second)
    test.equal(first.status, "pending")
    test.ok(wait_status(first, "ready"), first.reason)
    test.equal(first.published_revision, buffer.text_revision)

    local nodes, reason = first:nodes_for_lines(1, 3)
    test.not_nil(nodes, reason)
    local heading = test.not_nil(find_node(nodes, "heading"))
    local strong = test.not_nil(find_node(nodes, "strong"))
    local emphasis = test.not_nil(find_node(nodes, "emphasis"))
    test.ok(#heading.marker_ranges >= 1)
    test.ok(#strong.marker_ranges >= 2)
    test.equal(#emphasis.marker_ranges, 2)
    test.equal(strong.source.line1, 3)
    test.equal(strong.source.col1, 11)
    test.equal(strong.source.col2, 19)

    markdown_model.close(buffer, "test")
  end)

  test.it("preserves semantic identities through incremental publications", function()
    local buffer = make_buffer("# Heading\n\nText with **bold**.\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local before = test.not_nil(instance:nodes_for_lines(1, 3))
    local heading_id = test.not_nil(find_node(before, "heading")).id
    local strong_id = test.not_nil(find_node(before, "strong")).id

    buffer:insert(#buffer.lines, 1, "Tail paragraph.\n")
    test.equal(instance.status, "pending")
    test.ok(wait_status(instance, "ready"), instance.reason)
    local after = test.not_nil(instance:nodes_for_lines(1, 3))
    test.equal(test.not_nil(find_node(after, "heading")).id, heading_id)
    test.equal(test.not_nil(find_node(after, "strong")).id, strong_id)
    test.equal(instance.diagnostics.incremental_publications, 1)
    test.equal(#instance.changed_ranges, 1)
    test.ok(instance.changed_ranges[1].line1 <= 4)
    test.ok(instance.changed_ranges[1].line2 >= 5)
    local published_result = instance.result
    markdown_model.close(buffer, "test")
    test.equal(pcall(function() published_result:summary() end), false)
  end)

  test.it("keeps identities with shifted nodes when another node takes their old range", function()
    local buffer = make_buffer("**one**\n\n**two**\n\n**end**\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready", 30), instance.reason)
    local before = test.not_nil(instance:nodes_for_lines(1, 6))
    local old_ids = {}
    for _, node in ipairs(before) do
      if node.type == "strong" then old_ids[node.source.line1] = node.id end
    end
    test.not_nil(old_ids[1])
    test.not_nil(old_ids[3])
    test.not_nil(old_ids[5])
    buffer:insert(1, 1, "**add**\n\n")
    test.ok(wait_status(instance, "ready", 30), instance.reason)
    local after = test.not_nil(instance:nodes_for_lines(1, 8))
    local seen = {}
    for _, node in ipairs(after) do
      test.ok(not seen[node.id], "duplicate identity: " .. node.id)
      seen[node.id] = true
      if node.type == "strong" then
        if node.source.line1 == 1 then
          for _, old_id in pairs(old_ids) do test.ok(node.id ~= old_id) end
        elseif node.source.line1 == 3 then
          -- The worker's byte diff includes the common opening marker of the first node.
          -- That node can get a new identity, but it cannot take an unrelated identity.
          test.ok(node.id ~= old_ids[3] and node.id ~= old_ids[5])
        else
          test.equal(node.id, old_ids[node.source.line1 - 2], "identity moved to a different node")
        end
      end
    end
    markdown_model.close(buffer, "test")
  end)

  test.it("dispatches edits immediately after a fast publication", function()
    local buffer = make_buffer("# Heading\n\nBody\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.diagnostics.last_total_ms <= 8)
    local requests = instance.diagnostics.requests

    buffer:insert(3, 5, " text")

    test.equal(instance.status, "pending")
    test.equal(instance.diagnostics.requests, requests + 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("dispatches edits without a debounce delay", function()
    local buffer = make_buffer("# Heading\n\nBody\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    instance.diagnostics.last_total_ms = math.huge
    local requests = instance.diagnostics.requests

    buffer:insert(3, 5, " text")

    test.equal(instance.status, "pending")
    test.equal(instance.diagnostics.requests, requests + 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("drops stale inline captures when an edited construct becomes plain source", function()
    local buffer = make_buffer("Text with **bold**.\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.not_nil(find_node(test.not_nil(instance:nodes_for_lines(1, 1)), "strong"))

    buffer:remove(1, 11, 1, 13)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local after = test.not_nil(instance:nodes_for_lines(1, 1))
    test.equal(find_node(after, "strong"), nil)
    test.not_nil(find_node(after, "paragraph"))
    test.equal(instance.diagnostics.incremental_publications, 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("publishes the semantic range affected by a Setext marker", function()
    local buffer = make_buffer("Title\n\nBody\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)

    buffer:insert(2, 1, "=")
    test.ok(wait_status(instance, "ready"), instance.reason)

    local changed = test.not_nil(instance.changed_ranges[1])
    test.equal(changed.line1, 1)
    test.ok(changed.line2 >= 2)
    markdown_model.close(buffer, "test")
  end)

  test.it("keeps pending and incomplete syntax on the raw-fallback path", function()
    local buffer = make_buffer("Incomplete **bold\n")
    local instance = markdown_model.get(buffer)
    local nodes, reason = instance:nodes_for_lines(1, 1)
    test.equal(nodes, nil)
    test.equal(reason, "pending")
    test.ok(wait_status(instance, "ready"), instance.reason)
    nodes = test.not_nil(instance:nodes_for_lines(1, 1))
    test.equal(find_node(nodes, "strong"), nil)
    markdown_model.close(buffer, "test")
  end)

  test.it("rejects stale parse publication after a newer text revision", function()
    local lines = {}
    for i = 1, 4000 do lines[i] = "Paragraph " .. i .. " with **bold** text." end
    local buffer = make_buffer(table.concat(lines, "\n"))
    local instance = markdown_model.get(buffer)
    local first_generation = instance.parse_generation
    buffer:insert(1, 1, "# New heading\n")
    test.ok(wait_status(instance, "ready", 10), instance.reason)
    test.ok(instance.parse_generation > first_generation)
    test.equal(instance.published_revision, buffer.text_revision)
    local nodes = test.not_nil(instance:nodes_for_lines(1, 1))
    test.not_nil(find_node(nodes, "heading"))
    test.ok(instance.diagnostics.stale + instance.diagnostics.cancelled >= 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("closes native results rejected during publication", function()
    local buffer = make_buffer("# Heading\n")
    local instance = markdown_model.get(buffer, { ensure = false })
    local closed = 0
    local result = { close = function() closed = closed + 1; return true end }

    test.equal(instance:publish(result, buffer.text_revision + 1, "stale", instance.parse_generation), false)
    test.equal(closed, 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("reads an escaped pipe in a Wikilink as its alias separator", function()
    local buffer = make_buffer("| [[Note\\|Alias]] | x |\n| --- | --- |\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local wiki = test.not_nil(find_node(test.not_nil(instance:nodes_for_lines(1, 1)), "wiki_link"))
    test.equal(wiki.attributes.target.col1, 5)
    test.equal(wiki.attributes.target.col2, 9)
    test.equal(wiki.attributes.alias.col1, 11)
    test.equal(wiki.attributes.alias.col2, 16)
    markdown_model.close(buffer, "test")
  end)

  test.it("publishes exact Obsidian Wikilink and embed semantics", function()
    local buffer = make_buffer("[[Note#Heading|Alias]] and ![[image.png|640x480]]\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local nodes = test.not_nil(instance:nodes_for_lines(1, 1))
    local wiki = test.not_nil(find_node(nodes, "wiki_link"))
    test.equal(wiki.source.col1, 1)
    test.equal(wiki.source.col2, 23)
    test.equal(#wiki.marker_ranges, 2)
    test.equal(wiki.attributes.target.col1, 3)
    test.equal(wiki.attributes.target.col2, 15)
    test.equal(wiki.attributes.alias.col1, 16)
    test.equal(wiki.attributes.alias.col2, 21)
    local embed = test.not_nil(find_node(nodes, "embed"))
    test.equal(#embed.marker_ranges, 2)
    test.not_nil(embed.attributes.target)
    test.not_nil(embed.attributes.alias)
    test.equal(find_node(nodes, "link_reference"), nil)
    local captures = test.not_nil(instance:captures_for_lines("inline", 1, 1))
    local wiki_match, embed_match, wiki_marker_match
    for _, capture in ipairs(captures) do
      if capture.capture == "span.wiki_link" then wiki_match = capture.match_id end
      if capture.capture == "span.embed" then embed_match = capture.match_id end
      if capture.capture == "marker.wiki_open" then wiki_marker_match = capture.match_id end
    end
    test.not_nil(wiki_match)
    test.not_nil(embed_match)
    test.ok(wiki_match ~= embed_match)
    test.equal(wiki_marker_match, wiki_match)
    markdown_model.close(buffer, "test")
  end)

  test.it("publishes highlights and multiline comments with code suppression", function()
    local buffer = make_buffer("==highlight **bold**== and `==code==`\n%%hidden **not bold**\nstill hidden%%\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local nodes = test.not_nil(instance:nodes_for_lines(1, 3))
    test.not_nil(find_node(nodes, "highlight"))
    test.not_nil(find_node(nodes, "strong"))
    local comment = test.not_nil(find_node(nodes, "comment"))
    test.equal(comment.source.line1, 2)
    test.equal(comment.source.line2, 3)
    local strong_count = 0
    local highlight_count = 0
    for _, node in ipairs(nodes) do
      if node.type == "strong" then strong_count = strong_count + 1 end
      if node.type == "highlight" then highlight_count = highlight_count + 1 end
    end
    test.equal(strong_count, 1)
    test.equal(highlight_count, 1)
    markdown_model.close(buffer, "test")
  end)

  test.it("publishes footnote references and the lines of their definitions", function()
    local buffer = make_buffer("Read the book[^1] and **this**[^aside].\n\n[^1]: Is *this* right?\n\n[^aside]: An aside.\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local line = buffer.lines[1]
    local function text(range) return line:sub(range.col1, range.col2 - 1) end
    local references = {}
    for _, node in ipairs(test.not_nil(instance:nodes_for_lines(1, 1))) do
      test.ok(node.type ~= "link_reference", "a footnote reference reads as a link")
      if node.type == "footnote_reference" then references[#references + 1] = node end
    end
    test.equal(#references, 2)
    test.equal(text(references[1].source), "[^1]")
    test.equal(text(references[1].attributes.footnote_label), "1")
    test.equal(text(references[2].attributes.footnote_label), "aside")
    local definition
    for _, node in ipairs(test.not_nil(instance:nodes_for_lines(3, 3))) do
      if node.type == "footnote_definition" then definition = node end
    end
    local range = test.not_nil(definition).attributes.footnote_text
    test.equal(buffer.lines[3]:sub(range.col1, range.col2 - 1), "Is *this* right?")
    test.same(instance:footnote_definitions(), { ["1"] = 3, aside = 5 })
    test.same(instance:footnote_lines(), { 1 })
    markdown_model.close(buffer, "test")
  end)

  test.it("publishes an inline footnote and its line", function()
    local buffer = make_buffer("Intro.\n\nRead the book^[See [the index] first.] today.\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local line = buffer.lines[3]
    local note
    for _, node in ipairs(test.not_nil(instance:nodes_for_lines(3, 3))) do
      test.ok(node.type ~= "link_reference", "an inline footnote reads as a link")
      if node.type == "footnote_inline" then note = node end
    end
    local range = test.not_nil(note).attributes.footnote_text
    test.equal(line:sub(note.source.col1, note.source.col2 - 1), "^[See [the index] first.]")
    test.equal(line:sub(range.col1, range.col2 - 1), "See [the index] first.")
    test.same(instance:footnote_lines(), { 3 })
    markdown_model.close(buffer, "test")
  end)

  test.it("leaves escaped and incomplete Obsidian delimiters raw", function()
    local buffer = make_buffer("\\[[Escaped]] [[Incomplete\n\\==escaped==\n==incomplete\n[[]] [[|Alias]] %%%%\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local nodes = test.not_nil(instance:nodes_for_lines(1, 4))
    test.equal(find_node(nodes, "wiki_link"), nil)
    test.equal(find_node(nodes, "highlight"), nil)
    test.equal(find_node(nodes, "comment"), nil)
    markdown_model.close(buffer, "test")
  end)

  test.it("republishes after legacy raw edits and reload", function()
    local buffer = make_buffer("# Original\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local generation = instance.generation

    buffer:raw_insert(1, 1, "prefix\n", buffer.undo_stack, system.get_time())
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.generation > generation)
    local heading = test.not_nil(find_node(instance:nodes_for_lines(2, 2), "heading"))
    test.equal(heading.source.line1, 2)

    local path = USERDIR .. PATHSEP .. "markdown-model-reload-" .. system.get_process_id() .. ".md"
    local fp = test.not_nil(io.open(path, "wb"))
    fp:write("# Reloaded\n")
    fp:close()
    generation = instance.generation
    buffer:load(path)
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.generation > generation)
    heading = test.not_nil(find_node(instance:nodes_for_lines(1, 1), "heading"))
    test.equal(heading.source.line1, 1)

    generation = instance.generation
    buffer:load(path)
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.ok(instance.generation > generation)
    test.equal(instance.published_revision, buffer.text_revision)
    os.remove(path)
    markdown_model.close(buffer, "test")
  end)

  test.it("cancels an in-flight parse when the model closes", function()
    local buffer = make_buffer("# Before\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    instance.diagnostics.last_total_ms = math.huge
    buffer:insert(2, 1, "change\n")
    local requests = instance.diagnostics.requests
    test.equal(instance.status, "pending")
    test.equal(markdown_model.close(buffer, "test-close"), true)
    coroutine.yield(0.03)
    local pool = worker_pool.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    test.equal(instance.status, "closed")
    test.equal(instance.diagnostics.requests, requests)
    test.equal(markdown_model.peek(buffer), nil)
  end)

  test.it("does not parse Markdown nested inside raw HTML blocks", function()
    local buffer = make_buffer("<div>\n**not emphasis** ==not highlight== [[Not a link]]\n</div>\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    local nodes = test.not_nil(instance:nodes_for_lines(1, 3))
    test.not_nil(find_node(nodes, "html"))
    test.equal(find_node(nodes, "strong"), nil)
    test.equal(find_node(nodes, "highlight"), nil)
    test.equal(find_node(nodes, "wiki_link"), nil)
    markdown_model.close(buffer, "test")
  end)

  test.it("automatically detaches and republishes across metadata eligibility changes", function()
    local buffer = make_buffer("# Heading\n", "note.md")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)

    buffer:set_filename("note.txt", "note.txt")
    test.equal(instance.status, "detached")
    test.equal(instance.result, nil)

    buffer:set_filename("note.md", "note.md")
    test.equal(instance.status, "pending")
    test.ok(wait_status(instance, "ready"), instance.reason)
    test.equal(instance.published_revision, buffer.text_revision)
    markdown_model.close(buffer, "test")
  end)

  test.it("dispatches a metadata edit after the text edit", function()
    local buffer = make_buffer("# Heading\n", "note.md")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    instance.diagnostics.last_total_ms = math.huge
    local requests = instance.diagnostics.requests

    buffer:insert(1, #buffer.lines[1], " changed")
    buffer:set_filename("moved.md", "moved.md")
    test.ok(wait_status(instance, "ready"), instance.reason)
    coroutine.yield(0.03)
    local pool = worker_pool.current_system()
    if pool then pool:drain({ max_ms = 5, max_messages = 64 }) end
    test.equal(instance.diagnostics.requests, requests + 2)
    markdown_model.close(buffer, "test")
  end)

  test.it("keeps active edit ranges unsafe for published rendering", function()
    local buffer = make_buffer("first\nsecond\nthird\nfourth\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    instance.diagnostics.last_total_ms = math.huge

    buffer:insert(2, 1, "changed ")
    test.equal(instance.status, "pending")
    test.ok(instance:submit("active-range-test"))
    test.equal(test.not_nil(instance.active_changed_range).line1, 2)

    buffer:insert(4, 1, "queued ")
    test.equal(instance.status, "pending")
    test.equal(instance.pending_changed_range, nil)
    test.equal(test.not_nil(instance.active_changed_range).line1, 2)
    test.equal(instance.active_changed_range.line2, 4)
    test.equal(instance:can_render_published_line(2), false)
    test.equal(instance:can_render_published_line(4), false)

    markdown_model.close(buffer, "test")
  end)

  test.it("preserves structural invalidation when a parse is superseded", function()
    local buffer = make_buffer("one\ntwo\nthree\n")
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)
    instance.diagnostics.last_total_ms = math.huge

    buffer:insert(2, 1, "inserted\n")
    test.ok(instance:submit("active-structural-test"))
    test.equal(instance.active_structural_change, true)
    buffer:insert(4, 1, "changed ")
    test.ok(instance:submit("replacement-structural-test"))
    test.equal(instance.active_structural_change, true)
    test.equal(instance:can_render_published_line(2), false)

    markdown_model.close(buffer, "test")
  end)

  test.it("computes native line masks accurately including edge cases", function()
    require "core.bit"
    local LM = markdown_model.LINE_MASK
    local sample = table.concat({
      "# Heading",
      "",
      "Plain paragraph text.",
      "Formatted **bold** and `code`.",
      "- list item with #tag and [[Wiki]]",
      "> quoted line",
      "",
      "| A | B |",
      "| - | - |",
      "| 1 | 2 |",
      "",
      "```lua",
      "local x = 1",
      "```",
      "Bad UTF-8 \255\254 bytes and " .. string.rep("x", 9000),
      "%%comment%% and [^1]",
      "",
      "[^1]: Footnote body",
    }, "\n") .. "\n"
    local buffer = make_buffer(sample)
    local instance = markdown_model.get(buffer)
    test.ok(wait_status(instance, "ready"), instance.reason)

    test.ok(bit.band(instance:line_mask(1), LM.HEADING) ~= 0)
    test.equal(instance:line_mask(2), 0)
    test.equal(bit.band(instance:line_mask(3), 65533), 0)
    test.ok(bit.band(instance:line_mask(4), LM.FORMATTING) ~= 0)
    test.ok(bit.band(instance:line_mask(5), LM.LIST) ~= 0)
    test.ok(bit.band(instance:line_mask(5), LM.TAG) ~= 0)
    test.ok(bit.band(instance:line_mask(5), LM.LINK) ~= 0)
    test.ok(bit.band(instance:line_mask(6), LM.QUOTE) ~= 0)
    test.ok(bit.band(instance:line_mask(8), LM.TABLE) ~= 0)
    test.ok(bit.band(instance:line_mask(13), LM.CODE_FENCED) ~= 0)
    test.equal(bit.band(instance:line_mask(15), 65533), 0)
    test.ok(bit.band(instance:line_mask(16), LM.COMMENT) ~= 0)
    test.ok(bit.band(instance:line_mask(16), LM.FOOTNOTE) ~= 0)
    test.ok(bit.band(instance:line_mask(18), LM.FOOTNOTE) ~= 0)
    test.equal(instance:line_mask(99999), 0)
    markdown_model.close(buffer, "test")

    local empty_buf = make_buffer("")
    local empty_inst = markdown_model.get(empty_buf)
    test.ok(wait_status(empty_inst, "ready"), empty_inst.reason)
    test.equal(empty_inst:line_mask(1), 0)
    markdown_model.close(empty_buf, "test")
  end)

  test.it("does not allocate models for non-Markdown Buffers", function()
    local buffer = make_buffer("# Plain text", "note.txt")
    test.equal(markdown_model.get(buffer), nil)
    test.equal(markdown_model.peek(buffer), nil)
  end)
end)
