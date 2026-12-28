-- The Wakeup of a Tab Group: a time of day, on every day or on chosen weekdays. Plain data and local time only, so
-- each process and worker can use it.
local wakeup = {}

local DAY_MINUTES = 24 * 60
-- Names in the order of `os.date("*t").wday`: Sunday is 1.
wakeup.DAYS = {"sun", "mon", "tue", "wed", "thu", "fri", "sat"}
local SHORT = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
-- The week as people read it.
wakeup.WEEK = {2, 3, 4, 5, 6, 7, 1}

---A valid Wakeup: `minute` of the day, and `days` as sorted weekday numbers, or nil for every day. Returns nil for
---anything else.
---@param value any
---@return {minute: integer, days: integer[]?}?
function wakeup.valid(value)
  if type(value) ~= "table" or type(value.minute) ~= "number" or value.minute % 1 ~= 0
    or value.minute < 0 or value.minute >= DAY_MINUTES then return nil end
  if value.days == nil then return {minute = value.minute} end
  if type(value.days) ~= "table" then return nil end
  local chosen, days = {}, {}
  for _, day in ipairs(value.days) do
    if type(day) ~= "number" or day % 1 ~= 0 or day < 1 or day > 7 then return nil end
    chosen[day] = true
  end
  for day = 1, 7 do if chosen[day] then days[#days + 1] = day end end
  if #days == 0 then return nil end
  return {minute = value.minute, days = #days < 7 and days or nil}
end

---The minute of the day that `text` names: "9", "9:00", "09.30" or "0930". Nil for other text.
function wakeup.parse_time(text)
  text = tostring(text):match("^%s*(.-)%s*$")
  local hours, minutes = text:match("^(%d%d?)[:%.](%d%d)$")
  if not hours then hours, minutes = text:match("^(%d%d)(%d%d)$") end
  if not hours then hours, minutes = text:match("^(%d%d?)$"), 0 end
  hours, minutes = tonumber(hours), tonumber(minutes)
  if not hours or hours > 23 or minutes > 59 then return nil end
  return hours * 60 + minutes
end

function wakeup.time_text(minute)
  return string.format("%02d:%02d", math.floor(minute / 60), minute % 60)
end

---Whether the Wakeup comes on the weekday number `wday`.
function wakeup.has_day(value, wday)
  if not value.days then return true end
  for _, day in ipairs(value.days) do if day == wday then return true end end
  return false
end

---The first time after `now` at which the Wakeup comes, in Unix seconds. A day without that time, when clocks go
---forward, uses the time that Windows gives for it.
function wakeup.next(value, now)
  local today = os.date("*t", now)
  for offset = 0, 8 do
    local time = os.time {year = today.year, month = today.month, day = today.day + offset,
      hour = math.floor(value.minute / 60), min = value.minute % 60, sec = 0}
    if time and time > now and wakeup.has_day(value, os.date("*t", time).wday) then return time end
  end
end

---The last time at or before `now` at which the Wakeup came, in Unix seconds.
function wakeup.previous(value, now)
  local today = os.date("*t", now)
  for offset = 0, 8 do
    local time = os.time {year = today.year, month = today.month, day = today.day - offset,
      hour = math.floor(value.minute / 60), min = value.minute % 60, sec = 0}
    if time and time <= now and wakeup.has_day(value, os.date("*t", time).wday) then return time end
  end
end

---The days before the time: "" for every day, "Mon–Fri", or "Mon, Wed".
function wakeup.days_text(value)
  if not value.days then return "" end
  local chosen, runs = {}, {}
  for _, day in ipairs(value.days) do chosen[day] = true end
  local index = 1
  while index <= 7 do
    if chosen[wakeup.WEEK[index]] then
      local first = index
      while index < 7 and chosen[wakeup.WEEK[index + 1]] do index = index + 1 end
      local from, to = SHORT[wakeup.WEEK[first]], SHORT[wakeup.WEEK[index]]
      runs[#runs + 1] = index == first and from or index == first + 1 and from .. ", " .. to or from .. "\u{2013}" .. to
    end
    index = index + 1
  end
  return table.concat(runs, ", ")
end

---What a Tab Group's row shows: "09:00" or "Mon–Fri 09:00".
function wakeup.text(value)
  local days = wakeup.days_text(value)
  return (days ~= "" and days .. " " or "") .. wakeup.time_text(value.minute)
end

---The Wakeup in words: "every day at 09:00" or "Mon, Wed at 09:00".
function wakeup.long_text(value)
  return (value.days and wakeup.days_text(value) or "every day") .. " at " .. wakeup.time_text(value.minute)
end

---A coming time in words: "09:00", "Tomorrow 09:00", or "Mon 09:00".
function wakeup.when_text(time, now)
  local at, today = os.date("*t", time), os.date("*t", now)
  local clock = string.format("%02d:%02d", at.hour, at.min)
  if at.year == today.year and at.yday == today.yday then return clock end
  local next_day = os.date("*t", os.time {year = today.year, month = today.month, day = today.day + 1, hour = 12})
  if at.year == next_day.year and at.yday == next_day.yday then return "Tomorrow " .. clock end
  return SHORT[at.wday] .. " " .. clock
end

---A Wakeup from day names and a time, as an agent gives them, or nil and the reason.
function wakeup.from_text(time, days)
  local minute, numbers = wakeup.parse_time(time), nil
  if not minute then return nil, "The time must be like 09:00" end
  for _, name in ipairs(days or {}) do
    numbers = numbers or {}
    for index, day in ipairs(wakeup.DAYS) do if day == name then numbers[#numbers + 1] = index end end
  end
  return wakeup.valid {minute = minute, days = numbers}
end

---Whether two Wakeups come at the same times.
function wakeup.same(a, b)
  if not a or not b then return a == b end
  return a.minute == b.minute and table.concat(a.days or {}, ",") == table.concat(b.days or {}, ",")
end

return wakeup
