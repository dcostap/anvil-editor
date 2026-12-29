local path_links = require "core.path_links"
local test = require "core.test"

test.describe("Path links", function()
  local function found(line, ...)
    local known = {}
    for _, path in ipairs {...} do known[path] = true end
    local list = {}
    for _, link in ipairs(path_links.find(line, function(path) return known[path] end)) do
      test.equal(line:sub(link.col1, link.col2 - 1), link.path)
      list[#list + 1] = link.name
    end
    return list
  end

  test.it("finds paths between words, with spaces and before punctuation", function()
    test.same(found("See C:\\a\\shot.png, and D:/My Files/notes 1.md.", "C:\\a\\shot.png", "D:/My Files/notes 1.md"),
      {"shot.png", "notes 1.md"})
    test.same(found("(/home/me/a.txt) then /home/me/b.txt", "/home/me/a.txt", "/home/me/b.txt"), {"a.txt", "b.txt"})
    test.same(found("C:\\a\\b.lua:12 fails", "C:\\a\\b.lua"), {"b.lua"})
    test.same(found("C:\\a\\folder\\ here", "C:\\a\\folder\\"), {"folder"})
  end)

  test.it("leaves other text alone", function()
    test.same(found(""), {})
    test.same(found("and/or https://a.com/x/y C:\\missing.png é\xff", "x"), {})
    test.same(found(("word "):rep(5000) .. "C:\\" .. ("a "):rep(2000)), {})
  end)
end)
