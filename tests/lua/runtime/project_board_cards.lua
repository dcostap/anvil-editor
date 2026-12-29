local cards = require "plugins.project_board.cards"
local style = require "core.style"
local test = require "core.test"

test.describe("Project Board cards", function()
  test.it("takes the name of a session from its Terminal title", function()
    test.equal(cards.title("\u{03C0} - Queued image tap fix - anvil-editor", "pi"), "Queued image tap fix")
    test.equal(cards.title("\u{280B} \u{03C0} - Fix a - b - garden", "pi"), "Fix a - b")
    test.equal(cards.title("\u{03C0} - garden", "pi"), "New Pi")
    test.equal(cards.title("Claude Code", "claude"), "Claude Code")
    test.equal(cards.title("", "pi"), "Terminal")
  end)

  test.it("shows a reply's Markdown as one paragraph", function()
    test.same(cards.spans("## Result\n- **Two** of `a b`, see [docs](x.md).\n```c\nint x;\n```\n| a |\n1. Next\n---\n"), {
      {"Two", "strong"}, {" of ", "plain"}, {"a b", "code"}, {", see docs. Next", "plain"}})
    test.same(cards.spans(""), {})
    test.same(cards.spans("a ** b ` c"), {{"a ** b ` c", "plain"}})
  end)

  test.it("wraps to the width, and marks a text that goes on", function()
    local font = style.code_font
    local fonts, letter = {plain = font, strong = font, code = font}, font:get_width("a")
    local lines = cards.wrap({{"one two ", "plain"}, {"three", "strong"}, {" four five six", "plain"}}, letter * 10, 2, fonts, 0)
    test.equal(#lines, 2)
    test.equal(lines[1][1].text, "one two")
    test.equal(lines[2][1].text, "three")
    test.ok(lines[2][#lines[2]].text:find("…$"))
    for _, line in ipairs(lines) do for _, run in ipairs(line) do test.ok(run.x + run.w <= letter * 10 + 0.5) end end
    local long = cards.wrap({{("x"):rep(50), "code"}}, letter * 10, 2, fonts, 0)
    test.ok(long[1][1].w <= letter * 10 + 0.5, "A long word is cut")
    test.equal(#cards.wrap({}, 100, 2, fonts, 0)[1], 0)
  end)
end)
