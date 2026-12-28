local test = require "core.test"
local wakeup = require "core.wakeup"

local function at(year, month, day, hour, min)
  return os.time {year = year, month = month, day = day, hour = hour, min = min, sec = 0}
end

test.describe("Wakeup", function()
  test.it("comes each day at its time, first after now", function()
    local nine = {minute = 9 * 60}
    -- 2026-12-28 is a Monday.
    test.equal(wakeup.next(nine, at(2026, 12, 28, 8, 59)), at(2026, 12, 28, 9, 0))
    test.equal(wakeup.next(nine, at(2026, 12, 28, 9, 0)), at(2026, 12, 29, 9, 0))
    test.equal(wakeup.next(nine, at(2026, 12, 31, 10, 0)), at(2027, 1, 1, 9, 0))
  end)

  test.it("skips the days that it does not name", function()
    local weekdays = {minute = 9 * 60, days = {2, 3, 4, 5, 6}}
    test.equal(wakeup.next(weekdays, at(2026, 12, 25, 9, 0)), at(2026, 12, 28, 9, 0))
    local monday = {minute = 9 * 60, days = {2}}
    test.equal(wakeup.next(monday, at(2026, 12, 28, 9, 0)), at(2027, 1, 4, 9, 0))
  end)

  test.it("keeps its clock time over a change of the clocks", function()
    local time = at(2026, 1, 1, 12, 0)
    for _ = 1, 400 do
      local next = wakeup.next({minute = 12 * 60}, time)
      test.equal(os.date("%H:%M", next), "12:00")
      test.ok(next - time >= 23 * 3600 and next - time <= 25 * 3600)
      time = next
    end
  end)

  test.it("reads a time as people write it, and refuses others", function()
    for text, minute in pairs {["9"] = 540, ["9:05"] = 545, ["09.30"] = 570, ["0930"] = 570, [" 23:59 "] = 1439,
      ["0:00"] = 0} do test.equal(wakeup.parse_time(text), minute, text) end
    for _, text in ipairs {"", "24:00", "9:60", "nine", "9:5", "-1", "12345"} do
      test.equal(wakeup.parse_time(text), nil, text)
    end
  end)

  test.it("accepts only a real schedule", function()
    test.same(wakeup.valid {minute = 540, days = {6, 2, 2}}, {minute = 540, days = {2, 6}})
    test.same(wakeup.valid {minute = 540, days = {1, 2, 3, 4, 5, 6, 7}}, {minute = 540})
    for _, value in ipairs {{}, {minute = 1440}, {minute = 1.5}, {minute = 1, days = {}}, {minute = 1, days = {8}},
      {minute = 1, days = "mon"}, "9:00"} do test.equal(wakeup.valid(value), nil) end
  end)

  test.it("says its days in short", function()
    test.equal(wakeup.text {minute = 540}, "09:00")
    test.equal(wakeup.text {minute = 540, days = {2, 3, 4, 5, 6}}, "Mon–Fri 09:00")
    test.equal(wakeup.text {minute = 540, days = {1, 7}}, "Sat, Sun 09:00")
    test.equal(wakeup.text {minute = 540, days = {2, 4}}, "Mon, Wed 09:00")
  end)
end)
