--- Times as the commands of a shell write and read them: the letters of `date +FORMAT`, and what `date -d` and `touch -d` take.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Time = require("cosmic.time")
local type sys = require("cosmic.sys")

local record When
  months: {string}
  days: {string}
end

local MONTHS <const> = { "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" }
local DAYS <const> = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }

--- The zone that POSIX writes out, as `EST5EDT,M3.2.0,M11.1.0` or `<+03>-3`; nil where `name` is none. It is the last line of
--- a file of zones, so this makes the shortest file that has it.
local function written(name: string): Time.Zone?
  if name:find("^<?[%w+-]+>?[+-]?%d") == nil then return nil end
  local block = "TZif2" .. ("\0"):rep(15) .. string.pack(">I4I4I4I4I4I4", 0, 0, 0, 0, 1, 4) .. string.pack(">i4BB", 0, 0, 0) .. "UTC\0"
  local zone, _ = Time.zone_from_tzif(block .. block .. "\n" .. name .. "\n", name)
  return zone
end

--- The zone that the variable `TZ` names, or the system's.
function When.zone(name?: string): Time.Zone?
  local named = name or Env.get("TZ")
  if named == "" or named == "UTC" or named == "UTC0" then return nil end
  if named ~= nil then
    local spelled = named:gsub("^:", "")
    local zone, _ = Time.zone(spelled)
    return if zone ~= nil then zone else written(spelled) end
  end
  local zone, _ = Time.local_zone()
  return zone
end

local function two(n: integer): string return string.format("%02d", n) end

--- The week of the year whose first day is `first` (0 for Sunday, 1 for Monday).
local function week(yday: integer, weekday: integer, first: integer): integer
  local since = (weekday % 7 - first) % 7
  return (yday - 1 + 7 - since) // 7
end

--- ISO 8601's year and week.
local function iso_week(at: Time.Civil): integer, integer
  local function weeks(year: integer): integer
    local function p(y: integer): integer return (y + y // 4 - y // 100 + y // 400) % 7 end
    return if p(year) == 4 or p(year - 1) == 3 then 53 else 52 end
  end
  local n = (at.yday - at.weekday + 10) // 7
  if n < 1 then return at.year - 1, weeks(at.year - 1) end
  if n > weeks(at.year) then return at.year + 1, 1 end
  return at.year, n
end

--- When `at` was last changed ("m"), read ("a"), or given another name, mode or owner ("c"), in nanoseconds.
function When.of(at: sys.Stat, which: "a" | "c" | "m"): integer
  if which == "a" then return at.atime * 1000000000 + at.atime_ns end
  if which == "c" then return at.ctime * 1000000000 + at.ctime_ns end
  return at.mtime * 1000000000 + at.mtime_ns
end

--- `ns` as the format says, in `zone`, or in UTC where it is nil.
function When.format(ns: integer, format: string, zone?: Time.Zone): string
  local at = Time.civil(ns, zone)
  local seconds = ns // 1000000000
  local function letter(flag: string, name: string): string
    local text: string? = nil
    local pad, width = "0", 2
    local n: integer? = nil
    if name == "Y" then
      n, width = at.year, 1
    elseif name == "C" then
      n = at.year // 100
    elseif name == "y" then
      n = at.year % 100
    elseif name == "m" then
      n = at.month
    elseif name == "d" then
      n = at.day
    elseif name == "e" then
      n, pad = at.day, " "
    elseif name == "H" then
      n = at.hour
    elseif name == "k" then
      n, pad = at.hour, " "
    elseif name == "I" then
      n = (at.hour + 11) % 12 + 1
    elseif name == "l" then
      n, pad = (at.hour + 11) % 12 + 1, " "
    elseif name == "M" then
      n = at.minute
    elseif name == "S" then
      n = at.second
    elseif name == "j" then
      n, width = at.yday, 3
    elseif name == "u" then
      n, width = at.weekday, 1
    elseif name == "w" then
      n, width = at.weekday % 7, 1
    elseif name == "s" then
      n, width = seconds, 1
    elseif name == "N" then
      n, width = at.ns, 9
    elseif name == "U" then
      n = week(at.yday, at.weekday, 0)
    elseif name == "W" then
      n = week(at.yday, at.weekday, 1)
    elseif name == "V" then
      local _, number = iso_week(at)
      n = number
    elseif name == "G" then
      local year, _ = iso_week(at)
      n, width = year, 1
    end
    if n ~= nil then
      if flag == "-" then return tostring(n) end
      if flag == "_" then pad = " " end
      local digits = tostring(math.abs(n))
      return (if n < 0 then "-" else "" end) .. pad:rep(width - #digits) .. digits
    end
    local month, day = MONTHS[at.month] or "", DAYS[at.weekday] or ""
    if name == "B" then
      text = month
    elseif name == "b" or name == "h" then
      text = month:sub(1, 3)
    elseif name == "A" then
      text = day
    elseif name == "a" then
      text = day:sub(1, 3)
    elseif name == "p" then
      text = if at.hour < 12 then "AM" else "PM" end
    elseif name == "P" then
      text = if at.hour < 12 then "am" else "pm" end
    elseif name == "Z" then
      text = if zone == nil then "UTC" else at.abbreviation end
    elseif name == "z" then
      local off = math.abs(at.offset) // 60
      text = (if at.offset < 0 then "-" else "+" end) .. two(off // 60) .. two(off % 60)
    elseif name == "n" then
      text = "\n"
    elseif name == "t" then
      text = "\t"
    elseif name == "%" then
      text = "%"
    else
      local whole: {string: string} = {
        F = "%Y-%m-%d", T = "%H:%M:%S", R = "%H:%M", D = "%m/%d/%y", x = "%m/%d/%y", X = "%H:%M:%S", r = "%I:%M:%S %p",
        c = "%a %b %e %H:%M:%S %Y",
      }
      local inner = whole[name]
      text = if inner ~= nil then When.format(ns, inner, zone) else "%" .. flag .. name end
    end
    return if flag == "^" then text:upper() else text end
  end
  return (format:gsub("%%:z", function(_: string): string
    local z = letter("", "z")
    return z:sub(1, 3) .. ":" .. z:sub(4)
  end):gsub("%%([-_^]?)(.)", letter))
end

local UNITS <const>: {string: integer} = { sec = 1, second = 1, min = 60, minute = 60, hour = 3600 }

--- Units of whole days, which are 23 or 25 hours long where the clocks change.
local DAYS_IN <const>: {string: integer} = { day = 1, week = 7, fortnight = 14 }

--- The number of the day of the week that `text` names, from 1 for Monday, or nil.
local function day_named(text: string): integer?
  for i, day in ipairs(DAYS) do
    if #text >= 3 and day:lower():sub(1, #text) == text then return i end
  end
  return nil
end

local function month_named(text: string): integer?
  for i, name in ipairs(MONTHS) do
    if #text >= 3 and name:lower():sub(1, #text) == text:lower() then return i end
  end
  return nil
end

local function no_time(text: string): nil, Failure
  return nil, Failure.new("`" .. text .. "` is no time; write 2024-02-29 13:45, @0, or `2 days ago`")
end

--- When a day of UTC begins.
local function midnight(year: integer, month: integer, day: integer): (integer) | (nil, Failure)
  return Time.parse_date(string.format("%04d-%02d-%02d", year, month, day))
end

--- The time that `text` names, in nanoseconds, with `zone` for what says none.
function When.parse(text: string, zone?: Time.Zone): (integer) | (nil, Failure)
  local now = Clock.now_ns()
  local at = Time.civil(now, zone)
  local moved = 0
  local months, days = 0, 0
  -- A day of the week, and which of them: 0 for today or the next there is.
  local weekday: integer? = nil
  local which = 0
  local rest = text:gsub("^%s+", ""):gsub("%s+$", "")
  local whole, part = rest:match("^@(-?%d+)%.?(%d*)$")
  if whole ~= nil then
    local seconds = math.tointeger(tonumber(whole))
    local ns = math.tointeger(tonumber(((part or "") .. "000000000"):sub(1, 9))) or 0
    if seconds == nil or math.abs(seconds) > 9000000000 then return no_time(text) end
    return seconds * 1000000000 + ns
  end
  local utc = false
  local offset: integer? = nil
  -- `MMDDhhmm`, with the year and the seconds after it.
  local mo, dd, hh, mi, tail = rest:match("^(%d%d)(%d%d)(%d%d)(%d%d)([%d.]*)$")
  if mo ~= nil and dd ~= nil and hh ~= nil and mi ~= nil and tail ~= nil then
    local year, second = tail:match("^(%d*)%.?(%d*)$")
    if year == nil or second == nil or (#year ~= 0 and #year ~= 2 and #year ~= 4) then
      return no_time(text)
    end
    if year ~= "" then
      local n = math.tointeger(tonumber(year)) or 0
      at.year = if #year == 4 then n elseif n < 69 then 2000 + n else 1900 + n end
    end
    at.month, at.day = math.tointeger(tonumber(mo)) or 0, math.tointeger(tonumber(dd)) or 0
    at.hour, at.minute = math.tointeger(tonumber(hh)) or 0, math.tointeger(tonumber(mi)) or 0
    at.second, at.ns = math.tointeger(tonumber(second)) or 0, 0
    return Time.from_civil(at, zone)
  end
  local clock = false
  local dated = false
  local function takes(pattern: string): {string}?
    local from, to = rest:find("^" .. pattern .. "%f[^%w:]")
    if from == nil or to == nil then return nil end
    local found = { rest:match("^" .. pattern) }
    rest = rest:sub(to + 1):gsub("^[%s,]+", "")
    return found
  end
  local function number(found: {string}, i: integer): integer
    return math.tointeger(tonumber(found[i] or "")) or 0
  end
  while rest ~= "" do
    local found = takes("(%d%d%d%d)%-(%d%d?)%-(%d%d?)")
    if found == nil then
      local from, to = rest:find("^%d%d%d%d%-%d%d%-%d%dT")
      if from ~= nil and to ~= nil then
        found = { rest:sub(1, 4), rest:sub(6, 7), rest:sub(9, 10) }
        rest = rest:sub(to + 1)
      end
    end
    if found ~= nil then
      at.year, at.month, at.day = number(found, 1), number(found, 2), number(found, 3)
      dated = true
      continue
    end
    local h, m, s, f, after = rest:match("^(%d%d?):(%d%d):?(%d*)([.%d]*)(.*)$")
    if h ~= nil and m ~= nil and s ~= nil and f ~= nil and after ~= nil then
      at.hour, at.minute, at.second = math.tointeger(tonumber(h)) or 0, math.tointeger(tonumber(m)) or 0, math.tointeger(tonumber(s)) or 0
      at.ns = math.tointeger(tonumber((f:sub(2) .. "000000000"):sub(1, 9))) or 0
      clock = true
      local sign, zh, zm = after:match("^%s*([-+])(%d%d):?(%d%d)")
      if sign ~= nil and zh ~= nil and zm ~= nil then
        offset = ((math.tointeger(tonumber(zh)) or 0) * 3600 + (math.tointeger(tonumber(zm)) or 0) * 60) * (if sign == "-" then -1 else 1 end)
        after = after:gsub("^%s*[-+]%d%d:?%d%d", "")
      elseif after:sub(1, 1) == "Z" then
        utc = true
        after = after:sub(2)
      end
      rest = after:gsub("^[%s,]+", "")
      continue
    end
    found = takes("([-+]?%d+)%s*(%a+)")
    if found ~= nil then
      local unit = (found[2] or ""):lower():gsub("s$", "")
      local n = number(found, 1)
      if math.abs(n) > 1000000000 then return no_time(text) end
      if takes("ago") ~= nil then n = -n end
      local by = UNITS[unit]
      if by ~= nil then
        moved = moved + n * by
      elseif DAYS_IN[unit] ~= nil then
        days = days + n * (DAYS_IN[unit] or 1)
      elseif day_named(unit) ~= nil then
        weekday, which = day_named(unit), n
        dated = true
      elseif unit == "month" then
        months = months + n
      elseif unit == "year" then
        months = months + n * 12
      elseif month_named(unit) ~= nil then
        at.day, at.month = n, month_named(unit)!
        dated = true
      else
        return no_time(text)
      end
      continue
    end
    found = takes("(%a+)")
    if found ~= nil then
      local word = (found[1] or ""):lower()
      if word == "yesterday" then
        days = days - 1
      elseif word == "tomorrow" then
        days = days + 1
      elseif word == "utc" or word == "gmt" or word == "z" then
        utc = true
      elseif word == "next" or word == "last" then
        rest = (if word == "next" then "1 " else "-1 " end) .. rest
      elseif month_named(word) ~= nil then
        at.month = month_named(word)!
        local day = takes("(%d%d?)")
        if day ~= nil then at.day = number(day, 1) end
        dated = true
      elseif word ~= "now" and word ~= "today" then
        weekday = day_named(word)
        if weekday == nil then return no_time(text) end
        dated = true
      end
      continue
    end
    found = takes("(%d%d%d%d)")
    if found == nil then return no_time(text) end
    at.year = number(found, 1)
  end
  if dated and not clock then
    at.hour, at.minute, at.second, at.ns = 0, 0, 0, 0
  end
  local month = at.year * 12 + at.month - 1 + months
  at.year, at.month = month // 12, month % 12 + 1
  if weekday ~= nil then
    local first, why = midnight(at.year, at.month, at.day)
    if first == nil then return nil, Failure.new("`" .. text .. "`: " .. why.message) end
    local ahead = (weekday - Time.civil(first).weekday) % 7
    days = days + ahead + 7 * (if which > 0 and ahead ~= 0 then which - 1 else which end)
  end
  if months ~= 0 or days ~= 0 then
    -- 31 January and a month is 2 or 3 March.
    local first, why = midnight(at.year, at.month, 1)
    if first == nil then return nil, Failure.new("`" .. text .. "`: " .. why.message) end
    local moved_to = Time.civil(first + (at.day - 1 + days) * 86400000000000)
    at.year, at.month, at.day = moved_to.year, moved_to.month, moved_to.day
  end
  local ns, why = Time.from_civil(at, if utc or offset ~= nil then nil else zone end)
  if ns == nil then return nil, Failure.new("`" .. text .. "`: " .. why.message) end
  return ns + (moved - (offset or 0)) * 1000000000
end

--- The names of the months.
When.months = MONTHS
When.days = DAYS

return When
