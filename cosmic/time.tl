--- The calendar, in UTC and in time zones. Every reading is in nanoseconds, so callers do not track units. A moment
--- is an integer of nanoseconds since 1970-01-01T00:00:00Z without leap seconds. On the proleptic Gregorian calendar,
--- 64 bits span 1677-09-21T00:12:43.145224192Z through 2262-04-11T23:47:16.854775807Z.
---
--- A span of exact time is also an integer of nanoseconds. [`cosmic.clock`]'s `ms`, `seconds`, `minutes` and `hours`
--- make one from a count (`Clock.seconds(5)`). The clocks live there too, and this module does not require it. A
--- calendar span of whole years, months, days and a remainder is a [`Duration`]. [`add_calendar`] moves a moment by
--- one, [`between`] returns one, and [`parse_duration`] and [`format_duration`] read and write one as text.
---
--- A zone gives the UTC offset, abbreviation and daylight saving state for each moment. `zone` loads an IANA zone by
--- name from the tz database carried in the binary, never from the host's zone files, so a name uses the same rules
--- on every host. [`local_zone`] loads the host's zone from the carried zone named by `TZ`, /etc/localtime or
--- /etc/timezone, or from a POSIX TZ string in `TZ`. A zone can also be read from TZif bytes (RFC 8536).
---
--- Every function that reads or writes the calendar takes its zone
--- right after the data it works on, and its options last:
--- `civil(ns, zone?)`, `from_civil(c, zone?, opts?)`,
--- `add_calendar(ns, duration, zone?, opts?)`, `between(from, to,
--- zone?)` and `format_rfc3339(ns, zone?, opts?)`. Each reads the UTC
--- calendar without a zone.

local Array = require("cosmic.array")
local type Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Number = require("cosmic.number")
local String = require("cosmic.string")

local record Time
  --- A moment in nanoseconds since the Unix epoch, aliased to `integer` for the signatures here. The JavaScript
  --- modules in `js/` use a bigint for it, because it exceeds the integers a JavaScript number can hold.
  type Instant = integer

  --- The calendar fields that [`from_civil`] reads. A caller passes these without the rest using [`Wall`]. [`Civil`]
  --- has them all.
  interface CivilFields
    --- 1677 through 2262.
    mut year: integer
    --- 1 (January) through 12.
    mut month: integer
    --- 1 through the month's last day.
    mut day: integer
    --- 0 through 23.
    mut hour: integer
    --- 0 through 59.
    mut minute: integer
    --- 0 through 59: there are no leap seconds.
    mut second: integer
    --- Nanoseconds after the second, 0 through 999999999.
    mut ns: integer
    --- Seconds east of UTC for the local time. Read only to choose between the two moments that share one local time
    --- when clocks go back.
    offset?: integer
  end

  --- A moment as a person writes it, with the fields [`from_civil`] reads
  --- and no others: a table literal of this makes one.
  record Wall is CivilFields
    --- As [`Time.CivilFields.year`].
    mut year: integer
    --- As [`Time.CivilFields.month`].
    mut month: integer
    --- As [`Time.CivilFields.day`].
    mut day: integer
    --- As [`Time.CivilFields.hour`].
    mut hour: integer
    --- As [`Time.CivilFields.minute`].
    mut minute: integer
    --- As [`Time.CivilFields.second`].
    mut second: integer
    --- As [`Time.CivilFields.ns`].
    mut ns: integer
    --- As [`Time.CivilFields.offset`].
    offset?: integer
  end

  --- A moment as a calendar names it: UTC's, or a zone's local time, as
  --- [`civil`] returns it, with the fields [`from_civil`] ignores.
  record Civil is CivilFields
    --- As [`Time.CivilFields.year`].
    mut year: integer
    --- As [`Time.CivilFields.month`].
    mut month: integer
    --- As [`Time.CivilFields.day`].
    mut day: integer
    --- As [`Time.CivilFields.hour`].
    mut hour: integer
    --- As [`Time.CivilFields.minute`].
    mut minute: integer
    --- As [`Time.CivilFields.second`].
    mut second: integer
    --- As [`Time.CivilFields.ns`].
    mut ns: integer
    --- Seconds east of UTC; 0 on the UTC calendar.
    offset: integer
    --- ISO 8601's: 1 (Monday) through 7 (Sunday).
    weekday: integer
    --- The day of the year, 1 through 366.
    yday: integer
    --- The zone's abbreviation at that moment, such as "EDT", or "UTC" on the UTC calendar.
    mut abbreviation: string
    --- Whether the zone is in daylight saving time.
    mut dst: boolean
  end

  --- A time zone: the offset from UTC, abbreviation and daylight saving
  --- time it gives each moment. `zone`, [`local_zone`] and
  --- [`zone_from_tzif`] make one; a table made by hand is refused.
  record Zone
    --- The IANA name (such as "America/New_York"), the POSIX TZ string it was read from, or the name given to
    --- [`zone_from_tzif`]. [`format_rfc3339`] writes the IANA name when `zone_name` is set.
    name: string
  end

  --- How to pick a moment when a zone's clocks skip a local time (a gap, such as spring forward) or pass it twice (a
  --- fold, such as fall back), matching Temporal's `disambiguation`. "reject" refuses both. "earlier" and "later"
  --- pick the earlier or later moment of a fold. In a gap, they use the offset from after or before the change, so
  --- "earlier" lands before the gap and "later" lands after it. "compatible" uses "earlier" in a fold and "later" in
  --- a gap, matching a wall clock set forward.
  enum Disambiguation
    "reject"
    "earlier"
    "later"
    "compatible"
  end

  --- What [`add_calendar`] does when the target month does not have that day, such as January 31 plus a month.
  --- "reject" refuses it. "clamp" takes the month's last day.
  enum Overflow
    "reject"
    "clamp"
  end

  --- Options for [`from_civil`] and [`add_calendar`], beside the zone argument. Every field is optional, and each
  --- function reads only the fields it uses.
  record AddOptions
    --- For a local time in a gap or a fold of the zone; "reject" when
    --- absent.
    disambiguation?: Time.Disambiguation
    --- Only [`add_calendar`] reads it: "reject" when absent.
    overflow?: Time.Overflow
  end

  --- Options for [`format_rfc3339`]. Every field is optional.
  record FormatOptions
    --- Fractional second digits to write (0 through 9), cut toward the past. By default, writes as many as the
    --- nanoseconds need, or none when they are zero.
    digits?: integer
    --- Whether to write the zone's IANA name after the offset in RFC 9557 form: `[America/New_York]`.
    zone_name?: boolean
  end

  --- Overrides for what [`local_zone`] reads from the host.
  record LocalOptions
    --- The `TZ` value to read, in place of the environment's: nil reads
    --- the environment's, unless `unset` is set.
    tz?: string
    --- When `tz` is nil, treats `TZ` as unset instead of reading the environment.
    unset?: boolean
    --- The link read in place of /etc/localtime.
    localtime?: string
    --- The file read in place of /etc/timezone.
    timezone?: string
  end

  --- A moment read from RFC 3339 text, and the zone it names.
  record Zoned
    --- The moment, in nanoseconds since the Unix epoch.
    ns: Time.Instant
    --- The zone named by the RFC 9557 suffix, or a fixed-offset zone for the offset (such as "+05:30") when there is
    --- no suffix. Uses UTC for `Z` and `-00:00`, which indicate an unknown local offset.
    zone: Time.Zone
  end

  --- A span of time as people write it, `1y2mo3d4h5m6s`: a calendar
  --- part, which [`add_calendar`] moves along a calendar, and an exact
  --- part in nanoseconds. Every field has the duration's one sign: a
  --- negative duration has each field at most zero. A missing field is
  --- zero.
  record Duration
    --- Whole years of the calendar part.
    years?: integer
    --- Whole months of the calendar part.
    months?: integer
    --- Whole days of the calendar part.
    days?: integer
    --- The hours, minutes and seconds, in nanoseconds. A value from [`between`] can exceed a day when a whole day
    --- step would overshoot into a fold or a skipped day.
    ns?: integer
  end

  --- Coordinated Universal Time, the zone every other is an offset from.
  UTC: Time.Zone
end

local NS <const> = 1000000000
local DAY <const> = 86400

--- The first and last moments an integer holds, as whole seconds and the
--- nanoseconds past them.
local MIN_S <const> = math.mininteger // NS
local MIN_NS <const> = math.mininteger % NS
local MAX_S <const> = math.maxinteger // NS
local MAX_NS <const> = math.maxinteger % NS
--- Returns nil and a [`Failure`] of `why` under the module's name. Only public functions return failures through it.
--- Private readers (the parsers, the TZif reader, the zone cache) return a bare `why`, so a message that quotes one,
--- such as a zone's or a footer's, is not prefixed twice.
local refuse <const> = Failure.refuser("time")

local RANGE <const> = "outside 1677-09-21T00:12:43.145224192Z through " ..
  "2262-04-11T23:47:16.854775807Z, what an integer of nanoseconds holds"

--- Days since 1970-01-01 of a proleptic Gregorian date: Howard Hinnant's
--- [`days_from_civil`], with floor division.
local function days_from_civil(y: integer, m: integer, d: integer): integer
  y = if m <= 2 then y - 1 else y end
  local era = y // 400
  local yoe = y - era * 400
  local doy = (153 * (if m > 2 then m - 3 else m + 9 end) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

--- The inverse of [`days_from_civil`]: Hinnant's [`civil_from_days`].
local function civil_from_days(z: integer): Time.Wall
  z = z + 719468
  local era = z // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local month = if mp < 10 then mp + 3 else mp - 9 end
  return {
    year = yoe + era * 400 + (if month <= 2 then 1 else 0 end),
    month = month,
    day = doy - (153 * mp + 2) // 5 + 1,
    hour = 0,
    minute = 0,
    second = 0,
    ns = 0,
  }
end

local function leap(y: integer): boolean
  return y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
end

local MONTH_DAYS <const> = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function month_days(y: integer, m: integer): integer
  return if m == 2 and leap(y) then 29 else Array.at(MONTH_DAYS, m) end
end

--- Why `value`, the field `name`, is not from `lo` through `hi`, or nil
--- when it is.
local function outside(name: string, value: integer, lo: integer, hi: integer): string?
  if value < lo or value > hi then
    return ("%s %d is not %d through %d"):format(name, value, lo, hi)
  end
  return nil
end

--- The seconds the fields of `c` name on the UTC calendar, or nil and
--- which field is wrong. A year either side of the range is let through,
--- so an offset can still reach the range's edges.
local function seconds_of(c: Time.CivilFields): integer?, string
  local why = outside("year", c.year, math.mininteger, math.maxinteger) or
    outside("month", c.month, 1, 12)
  if why ~= nil then return nil, why end
  if c.year < 1676 or c.year > 2263 then return nil, RANGE end
  why = outside("day", c.day, 1, month_days(c.year, c.month)) or
    outside("hour", c.hour, 0, 23) or
    outside("minute", c.minute, 0, 59) or
    outside("second", c.second, 0, 59) or
    outside("ns", c.ns, 0, NS - 1)
  if why ~= nil then return nil, why end
  return days_from_civil(c.year, c.month, c.day) * DAY +
    c.hour * 3600 + c.minute * 60 + c.second, ""
end

--- Returns the nanoseconds for `s` seconds and `n` nanoseconds past the epoch, or nil and a message if they are
--- outside what an integer holds.
local function instant(s: integer, n: integer): integer?, string
  if s < MIN_S or (s == MIN_S and n < MIN_NS) or s > MAX_S or (s == MAX_S and n > MAX_NS) then
    return nil, RANGE
  end
  -- MIN_S * NS is outside what an integer holds, though the sum is not.
  if s < 0 then return (s + 1) * NS + (n - NS), "" end
  return s * NS + n, ""
end

--- The nanoseconds of a calendar moment `offset` seconds east of UTC,
--- or nil and which field is wrong, or that the moment is outside what
--- an integer holds.
local function moment(c: Time.CivilFields, offset: integer): integer?, string
  local s, why = seconds_of(c)
  if s == nil then return nil, why end
  return instant(s - offset, c.ns)
end

--- The calendar fields of `s` seconds and `n` nanoseconds on the UTC
--- calendar.
local function civil_at(s: integer, n: integer, offset: integer, abbreviation: string, dst: boolean): Time.Civil
  s = s + offset
  local days, into = s // DAY, s % DAY
  local d = civil_from_days(days)
  return {
    year = d.year, month = d.month, day = d.day,
    hour = into // 3600, minute = (into % 3600) // 60, second = into % 60, ns = n,
    weekday = (days + 3) % 7 + 1, yday = days - days_from_civil(d.year, 1, 1) + 1,
    offset = offset, abbreviation = abbreviation, dst = dst,
  }
end

-- Text.

--- The nanoseconds the digits of a fraction of a second spell, one to
--- nine of them: `5` is 500000000.
local function fraction_ns(digits: string): integer
  return assert(Number.integer(digits .. ("0"):rep(9 - #digits)))
end

--- Returns the nanoseconds represented by one to nine fractional-second digits, or nil for invalid text. Reads back
--- what [`Time.fraction_text`] writes for a nonzero `ns` given no `digits`.
---
---     Time.fraction_ns("5") -- 500000000
---
--- `digits` are the digits after a decimal point.
function Time.fraction_ns(digits: string): integer?
  if #digits < 1 or #digits > 9 or digits:find("[^0-9]") ~= nil then return nil end
  return fraction_ns(digits)
end

--- Returns `ns` formatted as fractional-second digits. Writes `digits` digits, cut toward the past, or as few as
--- needed with trailing zeros dropped when `digits` is nil, and "" for zero.
local function fraction_text(ns: integer, digits?: integer): string
  if ns == 0 and digits == nil then return "" end
  local text = ("%09d"):format(ns)
  if digits == nil then return (text:gsub("0+$", "")) end
  return text:sub(1, digits)
end

--- Returns `ns` formatted as digits after a decimal point. Writes `digits` digits, cut toward the past, or as few as
--- needed when `digits` is omitted, and "" for zero. Raises if `ns` is outside 0 to 999999999 or `digits` is outside
--- 0 to 9.
---
---     Time.fraction_text(500000000)    -- "5"
---     Time.fraction_text(500000000, 3) -- "500"
function Time.fraction_text(ns: integer, digits?: integer): string
  if ns < 0 or ns >= NS then
    error("time: fraction_text takes 0 to 999999999 nanoseconds, not " .. tostring(ns), 2)
  end
  if digits ~= nil and (digits < 0 or digits > 9) then
    error("time: fraction_text writes 0 to 9 digits, not " .. tostring(digits), 2)
  end
  return fraction_text(ns, digits)
end

--- What of a calendar moment [`civil_text`] writes.
local enum Part
  --- `2026-09-25`.
  "date"
  --- `04:09:21`.
  "clock"
  --- `2026-09-25T04:09`.
  "minute"
  --- `2026-09-25T04:09:21`.
  "second"
end

--- The `part` of `c`, zero-padded.
local function civil_text(c: Time.CivilFields, part: Part): string
  if part == "date" then return ("%04d-%02d-%02d"):format(c.year, c.month, c.day) end
  if part == "clock" then return ("%02d:%02d:%02d"):format(c.hour, c.minute, c.second) end
  if part == "minute" then
    return ("%04d-%02d-%02dT%02d:%02d"):format(c.year, c.month, c.day, c.hour, c.minute)
  end
  return ("%04d-%02d-%02dT%02d:%02d:%02d"):format(c.year, c.month, c.day, c.hour, c.minute, c.second)
end

--- Where a reader of `text` is, and why it stopped, if it has. The
--- first failure is kept and every read after it returns nil and moves
--- nothing, so a run of reads is checked once, by `why`.
local class Cursor
  mut text: string
  --- The byte the next read starts at.
  mut at: integer
  --- Why a read failed, with the byte it failed at; nil while none has.
  mut why?: string

  --- Ends a borrowing ([`borrow`]): the text is let go, so a large one is
  --- not held until the next read.
  function __close(self)
    self.text = ""
  end
end

--- A cursor over `text`, of its own.
local function cursor(text: string): Cursor
  return { text = text, at = 1, why = nil }
end

local sub <const> = string.sub

local lent: Cursor = cursor("")

--- Returns a shared cursor over `text` so per-request readers do not allocate; hold it in a `<close>` variable. It is
--- safe because no code a reader calls borrows it again, and the readers never yield. Nothing reachable from `zone`
--- (the store, or the TZif and POSIX readers, which use their own [`cursor`]) calls `parse`, [`parse_date`] or
--- [`parse_http`]. A module loaded mid-read that called them would corrupt the read.
local function borrow(text: string): Cursor
  lent.text, lent.at, lent.why = text, 1, nil
  return lent
end

--- Fails the cursor with `why`, unless it has failed already.
local function fail(cur: Cursor, why: string)
  if cur.why == nil then cur.why = why end
end

--- Reads `most` ASCII digits at the cursor (or `least` to `most` when `least` is given) and returns their integer
--- value. On failure, names the field `what`. Once the cursor has failed, returns 0; callers check `cur.why` before
--- using the value.
local function read_digits(cur: Cursor, most: integer, what: string, least?: integer): integer
  if cur.why ~= nil then return 0 end
  local text, first = cur.text, cur.at
  local at, n = first, 0
  local stop = first + most
  while at < stop do
    local b = text:byte(at)
    if b == nil or b < 48 or b > 57 then break end
    n = n * 10 + (b - 48)
    at = at + 1
  end
  if at - first < (least or most) then
    fail(cur, ("%s: expected %s at byte %d"):format(what,
      if least == nil then String.counted(most, "digit") else "a number" end, first))
    return 0
  end
  cur.at = at
  return n
end

--- Moves past `want`, which the text must hold here, or fails naming
--- what it stands for (`what`). A `T` is read as `t` too.
local function expect(cur: Cursor, want: string, what: string)
  if cur.why ~= nil then return end
  local at = cur.at
  local got = sub(cur.text, at, at + #want - 1)
  if got ~= want and not (want == "T" and got == "t") then
    fail(cur, ("expected %q %s at byte %d"):format(want, what, at))
    return
  end
  cur.at = at + #want
end

--- Moves past `want` and returns true when the text holds it here.
local function accept(cur: Cursor, want: string): boolean
  local at = cur.at
  if cur.why ~= nil or sub(cur.text, at, at + #want - 1) ~= want then return false end
  cur.at = at + #want
  return true
end

--- Matches an entry in `names` at the cursor, moves past it and returns its index. On failure, records that `what`
--- was expected and returns 0.
local function name_of(cur: Cursor, names: {string}, what: string): integer
  if cur.why ~= nil then return 0 end
  local text, at = cur.text, cur.at
  for i, name in ipairs(names) do
    if sub(text, at, at + #name - 1) == name then
      cur.at = at + #name
      return i
    end
  end
  fail(cur, ("expected %s at byte %d"):format(what, at))
  return 0
end

--- The nanoseconds of the one to nine digits of a fraction here, or 0 once
--- the cursor has failed.
local function read_fraction(cur: Cursor): integer
  if cur.why ~= nil then return 0 end
  -- No match is no digit here, which the message counts as 0.
  local digits = cur.text:match("^%d+", cur.at)
  if digits == nil or #digits > 9 then
    fail(cur, ("fraction at byte %d: expected 1 to 9 digits, not %d"):format(cur.at,
      if digits == nil then 0 else #digits end))
    return 0
  end
  cur.at = cur.at + #digits
  return fraction_ns(digits)
end

--- Fails when any text is left past the cursor.
local function finish(cur: Cursor)
  if cur.why == nil and cur.at <= #cur.text then
    fail(cur, ("unexpected text at byte %d"):format(cur.at))
  end
end

-- Zones.

--- What a zone says of a span of time.
local record Kind
  --- Seconds east of UTC.
  offset: integer
  abbreviation: string
  dst: boolean
end

--- How a POSIX TZ rule names a day of the year.
local enum Form
  --- `Jn`: 1 through 365, February 29 never counted.
  "J"
  --- `n`: 0 through 365, February 29 counted.
  "n"
  --- `Mm.w.d`: weekday d (0 is Sunday) of week w (5 is the last) of
  --- month m.
  "M"
end

--- One of a POSIX TZ string's two yearly changes: a day, and the local
--- time on it, in seconds, the change happens at.
local record Rule
  mut form?: Form
  mut day?: integer
  mut month?: integer
  mut week?: integer
  mut weekday?: integer
  mut time: integer
end

--- The two changes of one year under a POSIX TZ string, as seconds since
--- the epoch.
local record Changes
  --- Daylight saving time starts.
  dst_start: integer
  --- Daylight saving time ends and standard time returns.
  dst_end: integer
end

--- A POSIX TZ string (POSIX.1-2017 8.3, with RFC 8536's version 3
--- extensions): standard time, and daylight saving time with the rules
--- it starts and ends by, if there is any.
local record Posix
  std: Kind
  mut dst?: Kind
  mut start?: Rule
  mut finish?: Rule
  --- Each year's two changes, as seconds since the epoch, once worked
  --- out: at most one per year a moment can fall in.
  years: mut {integer:Changes}
end

--- Everything a zone knows: the moments its offset changed, what it was
--- from each, what it was before the first, and the TZ string that
--- carries it on past the last.
local record Rules
  --- Seconds since the epoch, ascending.
  transitions: {integer}
  --- What the zone said from each transition on.
  kinds: mut {Kind}
  --- What it said before the first.
  first: Kind
  --- The TZ string for moments after the last transition, if any.
  mut footer?: Posix
  --- The zone's name: what a zone's record holds, and what every message
  --- and `zone_name` write, whatever a caller does to the record.
  mut name?: string
  --- Whether the name is valid for RFC 9557, so `zone_name` can write it.
  mut named?: boolean
end

--- Each zone's rules, kept apart from the record a caller holds.
local rules_of: mut {Time.Zone:Rules} = setmetatable({}, { __mode = "k" })

--- Returns a zone for `rules` named `name`. Zones are shared: `zone` returns one per name to every caller in the
--- process. Every message and `zone_name` write the rules' name, not the record's.
local function make_zone(name: string, rules: Rules): Time.Zone
  rules.name = name
  local zone: Time.Zone = { name = name }
  rules_of[zone] = rules
  return zone
end

--- Returns a zone for POSIX TZ string `tz` and rules `p`, with no transitions of its own. `p` holds for every moment.
local function posix_zone(tz: string, p: Posix): Time.Zone
  return make_zone(tz, { transitions = {}, kinds = {}, first = p.std, footer = p, named = false })
end

--- Returns the rules of `zone`. Raises on behalf of the public function's caller if no function here made `zone`.
local function rules_for(zone: Time.Zone): Rules
  local rules = rules_of[zone]
  if rules == nil then
    error("time: not a zone Time.zone made", 3)
  end
  return rules
end

local UTC_KIND <const>: Kind = { offset = 0, abbreviation = "UTC", dst = false }

Time.UTC = make_zone("UTC", { transitions = {}, kinds = {}, first = UTC_KIND, named = true })

--- Returns the day `r` names in `year`, as days since the epoch.
local function rule_day(r: Rule, year: integer): integer
  local jan1 = days_from_civil(year, 1, 1)
  local form = r.form
  if form == "J" then
    local day = assert(r.day)
    return jan1 + day - 1 + (if (day >= 60 and leap(year)) then 1 else 0 end)
  elseif form == "n" then
    return jan1 + assert(r.day)
  end
  local month, week, weekday = assert(r.month), assert(r.week), assert(r.weekday)
  local first = days_from_civil(year, month, 1)
  -- 1970-01-01 was a Thursday, weekday 4 counting Sunday as 0.
  local day = first + (weekday - (first + 4) % 7 + 7) % 7 + (week - 1) * 7
  local last = first + month_days(year, month) - 1
  while day > last do day = day - 7 end
  return day
end

--- Returns what TZ string `p` gives at `s` seconds since the epoch: the latest change at or before `s` from the
--- surrounding years. A daylight saving time start wins a tie with an end. A zone whose rules end daylight saving
--- time at the moment they restart it keeps it all year.
local function posix_kind(p: Posix, s: integer): Kind
  local dst = p.dst
  if dst == nil then return p.std end
  local start, stop = assert(p.start), assert(p.finish)
  local year = civil_from_days((s + p.std.offset) // DAY).year
  local best, starts = math.mininteger, false
  for y = year - 2, year + 1 do
    local changes = p.years[y]
    if changes == nil then
      changes = {
        dst_start = rule_day(start, y) * DAY + start.time - p.std.offset,
        dst_end = rule_day(stop, y) * DAY + stop.time - dst.offset,
      }
      p.years[y] = changes
    end
    if changes.dst_end <= s and changes.dst_end > best then
      best, starts = changes.dst_end, false
    end
    if changes.dst_start <= s and changes.dst_start >= best then
      best, starts = changes.dst_start, true
    end
  end
  return if starts then dst else p.std end
end

--- Returns what `rules` give at `s` seconds since the epoch.
local function kind_at(rules: Rules, s: integer): Kind
  local t = rules.transitions
  local n = #t
  local earliest = t[1]
  if earliest == nil or s < earliest then
    local footer = rules.footer
    -- RFC 8536 3.2: with no transitions, the footer holds for every
    -- moment; before the first, local time type 0 does.
    if n == 0 and footer ~= nil then return posix_kind(footer, s) end
    return rules.first
  end
  local footer = rules.footer
  if s > Array.at(t, n) and footer ~= nil then return posix_kind(footer, s) end
  local lo, hi = 1, n
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if Array.at(t, mid) <= s then lo = mid else hi = mid - 1 end
  end
  return Array.at(rules.kinds, lo)
end

--- Returns every offset `rules` give within two days of `s` seconds since the epoch. No zone offset exceeds 26 hours,
--- so this covers every offset that could have produced local time `s`. Both of a footer's offsets are included, near
--- a change or not.
local function offsets_near(rules: Rules, s: integer): {integer}
  local lo, hi = s - 2 * DAY, s + 2 * DAY
  local seen: mut {integer:boolean} = {}
  local out: mut {integer} = {}
  local function add(kind: Kind)
    if seen[kind.offset] ~= true then
      seen[kind.offset] = true
      out[#out + 1] = kind.offset
    end
  end
  add(kind_at(rules, lo))
  local t = rules.transitions
  local first, last = 1, #t + 1
  while first < last do
    local mid = (first + last) // 2
    if Array.at(t, mid) > lo then last = mid else first = mid + 1 end
  end
  while first <= #t and Array.at(t, first) <= hi do
    add(Array.at(rules.kinds, first))
    first = first + 1
  end
  local footer = rules.footer
  if footer ~= nil and (#t == 0 or hi > t[#t]) then
    add(footer.std)
    local dst = footer.dst
    if dst ~= nil then add(dst) end
  end
  return out
end

--- Formats `offset` seconds east of UTC in RFC 3339 form, such as `-05:00`. Appends seconds when `offset` has any, as
--- local mean time does.
local function offset_text(offset: integer): string
  local a = math.abs(offset)
  local text = ("%s%02d:%02d"):format(if offset < 0 then "-" else "+" end, a // 3600, (a % 3600) // 60)
  if a % 60 ~= 0 then text = text .. (":%02d"):format(a % 60) end
  return text
end

--- Returns `offset` rounded to the nearest whole minute, which is all an RFC 3339 offset can represent.
local function whole_minutes(offset: integer): integer
  return ((offset + 30) // 60) * 60
end

--- Parses a POSIX TZ string into a [`Posix`], or returns nil and a reason. Examples: `EST5EDT`,
--- `EST5EDT,M3.2.0,M11.1.0`, `<+0330>-3:30`, `AEST-10AEDT,M10.1.0,M4.1.0/3`. Offsets are west of UTC up to 24 hours,
--- as in POSIX. A rule's time may be negative and up to 167 hours, as RFC 8536 version 3 allows. Daylight saving time
--- with no rules uses the United States rules since 2007 (`M3.2.0,M11.1.0`), as glibc and tzcode do.
local function parse_posix(tz: string): Posix?, string
  if #tz > 256 then return nil, "a TZ string is at most 256 bytes, not " .. tostring(#tz) end
  local cur = cursor(tz)

  local function abbreviation(what: string): string
    if cur.why ~= nil then return "" end
    local first = cur.at
    if tz:sub(first, first) == "<" then
      local close = tz:find(">", first + 1, true)
      if close == nil then
        fail(cur, ("%s at byte %d: no \">\" closes it"):format(what, first))
        return ""
      end
      local body = tz:sub(first + 1, close - 1)
      if #body < 3 or body:find("[^%w+%-]") ~= nil then
        fail(cur, ("%s at byte %d: expected three or more letters, digits, \"+\" or \"-\" " ..
          "between \"<\" and \">\""):format(what, first))
        return ""
      end
      cur.at = close + 1
      return body
    end
    local last = first
    while tz:find("^[A-Za-z]", last) ~= nil do last = last + 1 end
    if last - first < 3 then
      fail(cur, ("%s at byte %d: expected three or more letters"):format(what, first))
      return ""
    end
    cur.at = last
    return tz:sub(first, last - 1)
  end

  local function number(most: integer, lo: integer, hi: integer, what: string): integer
    local first = cur.at
    local n = read_digits(cur, most, what, 1)
    if n < lo or n > hi then
      fail(cur, ("%s %d at byte %d is not %d through %d"):format(what, n, first, lo, hi))
      return 0
    end
    return n
  end

  -- [+-]hh[:mm[:ss]], as seconds.
  local function duration(hours: integer, what: string): integer
    local sign = if accept(cur, "-") then -1 else 1 end
    if sign == 1 then accept(cur, "+") end
    local h = number(3, 0, hours, what .. "'s hours")
    local m, sec = 0, 0
    if accept(cur, ":") then
      m = number(2, 0, 59, what .. "'s minutes")
      if accept(cur, ":") then sec = number(2, 0, 59, what .. "'s seconds") end
    end
    if cur.why ~= nil then return 0 end
    return sign * (h * 3600 + m * 60 + sec)
  end

  local function rule(what: string): Rule
    local r: Rule = { time = 7200 }
    if accept(cur, "J") then
      r.form = "J"
      r.day = number(3, 1, 365, what .. "'s day")
    elseif accept(cur, "M") then
      r.form = "M"
      r.month = number(2, 1, 12, what .. "'s month")
      expect(cur, ".", "after " .. what .. "'s month")
      r.week = number(1, 1, 5, what .. "'s week")
      expect(cur, ".", "after " .. what .. "'s week")
      r.weekday = number(1, 0, 6, what .. "'s weekday")
    else
      r.form = "n"
      r.day = number(3, 0, 365, what .. "'s day")
    end
    if accept(cur, "/") then r.time = duration(167, what .. "'s time") end
    return r
  end

  local std_name = abbreviation("standard time's abbreviation")
  local west = duration(24, "standard time's offset")
  local why = cur.why
  if why ~= nil then return nil, why end
  local p: Posix = { std = { offset = -west, abbreviation = std_name, dst = false }, years = {} }
  if cur.at > #tz then return p, "" end
  local dst_name = abbreviation("daylight saving time's abbreviation")
  local cur_why = cur.why
  if cur_why ~= nil then return nil, cur_why end
  local offset = p.std.offset + 3600
  if cur.at <= #tz and tz:sub(cur.at, cur.at) ~= "," then
    local dst_west = duration(24, "daylight saving time's offset")
    local cur_why2 = cur.why
    if cur_why2 ~= nil then return nil, cur_why2 end
    offset = -dst_west
  end
  p.dst = { offset = offset, abbreviation = dst_name, dst = true }
  if cur.at > #tz then
    p.start = { form = "M", month = 3, week = 2, weekday = 0, time = 7200 }
    p.finish = { form = "M", month = 11, week = 1, weekday = 0, time = 7200 }
    return p, ""
  end
  expect(cur, ",", "before daylight saving time's rules")
  p.start = rule("daylight saving time's start")
  expect(cur, ",", "between daylight saving time's start and end")
  p.finish = rule("daylight saving time's end")
  finish(cur)
  local cur_why2 = cur.why
  if cur_why2 ~= nil then return nil, cur_why2 end
  return p, ""
end

--- The six counts of a TZif header, as RFC 8536 names them with `cnt` cut
--- off.
local record Counts
  isut: integer
  isstd: integer
  leap: integer
  time: integer
  type: integer
  char: integer
end

--- A TZif file's counts, from the header at `at`.
local function tzif_counts(data: string, at: integer): Counts?, string
  if #data < at + 43 then
    return nil, ("truncated: a TZif header at byte %d needs 44 bytes, and %d remain"):format(at,
      #data - at + 1)
  end
  if data:sub(at, at + 3) ~= "TZif" then
    return nil, ("expected \"TZif\" at byte %d"):format(at)
  end
  local isut, isstd, leaps, times, types, chars = string.unpack(">I4I4I4I4I4I4", data, at + 20)
  return { isut = isut, isstd = isstd, leap = leaps, time = times, type = types, char = chars }, ""
end

--- Parses a TZif file (RFC 8536, versions 1 through 4) into [`Rules`], or returns nil and a reason. Reads version 2
--- and later files from their 64-bit block and footer, and version 1 files from their 32-bit block. Checks every
--- count against the available bytes before reading, so work is bounded by input length and nothing raises. Refuses
--- files with leap second records (a `right/` zone), because cosmic time has no leap seconds.
local function parse_tzif(data: string): Rules?, string
  local counts, why = tzif_counts(data, 1)
  if counts == nil then return nil, why end
  local version = String.byte_at(data, 5)
  if version ~= 0 and (version < 0x32 or version > 0x34) then
    return nil, ("version byte 0x%02x is not 0, \"2\", \"3\" or \"4\""):format(version)
  end
  local at, size = 45, 4
  if version ~= 0 then
    local isut, isstd, leaps, times, types, chars =
      counts.isut, counts.isstd, counts.leap, counts.time, counts.type, counts.char
    local second = at + times * 5 + types * 6 + chars + leaps * 8 + isstd + isut
    counts, why = tzif_counts(data, second)
    if counts == nil then return nil, "the version 2 header: " .. why end
    if data:byte(second + 4) ~= version then
      return nil, ("the version 2 header at byte %d names version byte 0x%02x, not 0x%02x"):format(
        second, String.byte_at(data, second + 4), version)
    end
    at, size = second + 44, 8
  end
  local isut, isstd, leaps, times, types, chars =
    counts.isut, counts.isstd, counts.leap, counts.time, counts.type, counts.char
  if types == 0 then return nil, "typecnt is 0: a zone has at least one local time type" end
  if chars == 0 then return nil, "charcnt is 0: a zone has at least one abbreviation" end
  if isut ~= 0 and isut ~= types then
    return nil, ("isutcnt %d is neither 0 nor typecnt, %d"):format(isut, types)
  end
  if isstd ~= 0 and isstd ~= types then
    return nil, ("isstdcnt %d is neither 0 nor typecnt, %d"):format(isstd, types)
  end
  if leaps ~= 0 then
    return nil, ("%d leap second records: cosmic time has no leap seconds"):format(leaps)
  end
  local length = times * (size + 1) + types * 6 + chars + isstd + isut
  if at + length - 1 > #data then
    return nil, ("truncated: the data block at byte %d needs %s, and %d remain"):format(at,
      String.counted(length, "byte"), #data - at + 1)
  end

  local transitions: mut {integer} = {}
  local previous: integer? = nil
  for i = 1, times do
    local t = if size == 8 then string.unpack(">i8", data, at) else string.unpack(">i4", data, at) end
    if previous ~= nil and t <= previous then
      return nil, ("transition %d at byte %d is not after the one before it"):format(i, at)
    end
    transitions[#transitions + 1] = t
    previous = t
    at = at + size
  end
  local indices: mut {integer} = {}
  for i = 1, times do
    local index = String.byte_at(data, at)
    if index >= types then
      return nil, ("transition %d names local time type %d, and there are %d"):format(i, index, types)
    end
    indices[i] = index + 1
    at = at + 1
  end
  local kinds: mut {Kind} = {}
  local names_at = at + types * 6
  -- An index is one byte, and cosmic caps each abbreviation at 255 bytes (its own limit, far past tzcode's 50 for all
  -- of them). Only the first 511 bytes of the abbreviations can hold an entry. One backward pass finds each index's
  -- NUL, avoiding a search that could scan the whole file once per type.
  local window = math.min(chars, 511)
  local nul_after: mut {integer:integer} = {}
  local next_nul: integer? = nil
  for k = window - 1, 0, -1 do
    if data:byte(names_at + k) == 0 then next_nul = k end
    if next_nul ~= nil then nul_after[k] = next_nul end
  end
  local abbreviations: mut {integer:string} = {}
  for i = 1, types do
    local offset, dst, name = string.unpack(">i4", data, at), String.byte_at(data, at + 4), String.byte_at(data, at + 5)
    if offset < -89999 or offset > 93599 then
      return nil, ("local time type %d's offset %d is not -89999 through 93599"):format(i - 1, offset)
    end
    if dst > 1 then
      return nil, ("local time type %d's isdst %d is not 0 or 1"):format(i - 1, dst)
    end
    if name >= chars then
      return nil, ("local time type %d's abbreviation index %d is past charcnt, %d"):format(i - 1,
        name, chars)
    end
    local abbreviation = abbreviations[name]
    if abbreviation == nil then
      local nul = nul_after[name]
      if nul == nil or nul - name > 255 then
        return nil, ("local time type %d's abbreviation has no NUL within 255 bytes and before " ..
          "the end of the abbreviations"):format(i - 1)
      end
      abbreviation = data:sub(names_at + name, names_at + nul - 1)
      abbreviations[name] = abbreviation
    end
    kinds[i] = { offset = offset, dst = dst == 1, abbreviation = abbreviation }
    at = at + 6
  end
  at = at + chars
  for i = 1, isstd + isut do
    if String.byte_at(data, at) > 1 then
      return nil, ("indicator %d at byte %d is not 0 or 1"):format(i, at)
    end
    at = at + 1
  end
  local rules: Rules = { transitions = transitions, kinds = {}, first = Array.at(kinds, 1) }
  for _, index in ipairs(indices) do
    local kind = Array.at(kinds, index)
    rules.kinds[#rules.kinds + 1] = kind
  end

  if version ~= 0 then
    if data:sub(at, at) ~= "\n" then
      return nil, ("the footer at byte %d does not begin with a newline"):format(at)
    end
    local close = data:find("\n", at + 1, true)
    if close == nil then return nil, "the footer has no newline ending it" end
    local tz = data:sub(at + 1, close - 1)
    if tz ~= "" then
      local footer, footer_why = parse_posix(tz)
      if footer == nil then
        local shown = if #tz > 64 then tz:sub(1, 64) .. "..." else tz end
        return nil, ("the footer's TZ string %q: %s"):format(shown, footer_why)
      end
      rules.footer = footer
    end
    at = close + 1
  end
  if at <= #data then
    return nil, ("%s past the end, at byte %d"):format(String.counted(#data - at + 1, "byte"), at)
  end
  return rules, ""
end

--- Files in a zoneinfo directory that are not zones of their own.
local NOT_ZONES <const>: {string:boolean} = { localtime = true, posixrules = true }

--- Returns why `name` is not a valid zone name, or nil if it is valid. A valid zone name is a relative path of
--- letters, digits and `_+-.` with no empty, `.` or `..` part, so it only names a file under a zoneinfo directory. It
--- also excludes files that are not zones of their own: `localtime` (on Debian a link to /etc/localtime, the host's
--- zone), `posixrules`, and zones under `posix/` or `right/`.
local function name_problem(name: string): string?
  if name == "" then return "the zone name is empty" end
  if #name > 255 then return ("a zone name is at most 255 bytes, not %d"):format(#name) end
  local bad = name:find("[^A-Za-z0-9_+./%-]")
  if bad ~= nil then
    return ("zone name %q holds %q at byte %d: a zone name is letters, digits and \"_+-./\""):format(
      name, name:sub(bad, bad), bad)
  end
  if name:sub(1, 1) == "/" then
    return ("zone name %q begins with \"/\": a zone name is relative"):format(name)
  end
  for part in (name .. "/"):gmatch("([^/]*)/") do
    if part == "" or part == "." or part == ".." then
      return ("zone name %q has a part %q: a zone name has no empty, \".\" or \"..\" part"):format(
        name, part)
    end
  end
  if NOT_ZONES[name] == true or name:find("^posix/") ~= nil or
      name:find("^right/") ~= nil then
    return ("%q is a file in a zoneinfo directory, not a zone name"):format(name)
  end
  return nil
end

--- Returns why RFC 9557 cannot write `name` in a suffix, or nil when it can. A writable name is a valid zone name
--- whose parts each begin with a letter, `.` or `_` (`time-zone-initial`).
local function writable_problem(name: string): string?
  local problem = name_problem(name)
  if problem ~= nil then return problem end
  for part in (name .. "/"):gmatch("([^/]*)/") do
    if part:find("^[A-Za-z._]") == nil then
      return ("zone name %q has a part that does not begin with a letter, \".\" or \"_\""):format(
        name)
    end
  end
  return nil
end

--- Whether RFC 9557 can write `name` in a suffix ([`writable_problem`]).
local function writable(name: string): boolean
  return writable_problem(name) == nil
end

--- Every zone `zone` has loaded, by name.
local zones: mut {string:Time.Zone} = {}

--- Caches refusal reasons for names `zone` could not find, so repeated lookups of unknown zones do not search twice.
--- Clears at `REFUSED_KEPT` names to bound its size.
local record Refused
  mut names: mut {string:string}
  mut count: integer
end

local refused: Refused = { names = {}, count = 0 }
local REFUSED_KEPT <const> = 1024

--- Every zone name the binary carries, read at the first lookup.
local record Carried
  mut names?: {string:boolean}
end

local carried_zones: Carried = {}

--- Hint appended when the carried database lacks a zone: tells how to refresh the tz database on this binary or a
--- program built with it for zones IANA added since the build.
local NEWER_ZONES <const> = "if the zone is new, `cosmic pack <this program> " ..
  "-o <copy> --refresh tzdata` writes a copy with a newer tz database"

--- Every zone name the binary carries, read at the first call.
local function carried_set(): {string:boolean}?, string
  local carried_zones_names = carried_zones.names
  if carried_zones_names ~= nil then return carried_zones_names, "" end
  local Store = require("cosmic.store")
  local names, trouble = Store.zone_names()
  if names == nil then return nil, tostring(trouble) end
  carried_zones.names = names
  return names, ""
end

--- Returns the zone for `name`, as [`Time.zone`] does for a non-empty name.
local function zone_of(name: string): Time.Zone?, string
  local problem = name_problem(name)
  if problem ~= nil then return nil, problem end
  local cached = zones[name]
  if cached ~= nil then return cached, "" end
  local refusal = refused.names[name]
  if refusal ~= nil then return nil, refusal end
  -- Only database results are cached. A failed query (such as EMFILE or a locked file) fails this call only and is
  -- retried next time.
  local function remember(why: string): string
    if refused.count >= REFUSED_KEPT then
      refused.names, refused.count = {}, 0
    end
    refused.names[name], refused.count = why, refused.count + 1
    return why
  end
  local Store = require("cosmic.store")
  local known, listing = carried_set()
  if known == nil then return nil, ("time zone %s: %s"):format(name, listing) end
  if known[name] ~= true then
    return nil, remember(("no time zone %s: this binary's tz database has none; %s"):format(
      name, NEWER_ZONES))
  end
  local carried, trouble = Store.zoneinfo(name)
  if carried == nil then return nil, ("time zone %s: %s"):format(name, trouble) end
  local rules, why = parse_tzif(carried)
  if rules == nil then
    return nil, remember(("the binary's time zone %s: %s"):format(name, why))
  end
  rules.named = writable(name)
  local zone = make_zone(name, rules)
  zones[name] = zone
  return zone, ""
end

--- Returns IANA zone `name` (such as "America/New_York" or "UTC") from the tz database the binary carries. Never
--- reads the host's zone files, so a name gives the same rules on every host regardless of its tz release or whether
--- it has one.
---
--- Returns nil and a [`Failure`] if `name` is empty, is not a valid zone name (absolute, has a `..` part, or contains
--- characters other than letters, digits and `_+-./`), or is not in the binary's database. Each zone is loaded once
--- per process and the same [`Zone`] is returned thereafter. Unknown names are not looked up again.
function Time.zone(name: string): (Time.Zone) | (nil, Failure)
  local zone, why = zone_of(name)
  if zone == nil then return nil, Failure.new("time: " .. why) end
  return zone
end

--- Returns a zone named `name` from TZif bytes `data` (RFC 8536), or nil and a [`Failure`] if `data` is not a TZif
--- file cosmic reads. [`format_rfc3339`]'s `zone_name` writes `name` when it is a zone name RFC 9557 can write.
function Time.zone_from_tzif(data: Codec.Bytes, name: string): (Time.Zone) | (nil, Failure)
  local rules, why = parse_tzif(data)
  if rules == nil then return refuse(why) end
  rules.named = writable(name)
  return make_zone(name, rules)
end

--- Returns the zone name from `path`, such as Europe/Berlin from `/usr/share/zoneinfo/Europe/Berlin`. Takes what
--- follows the last `zoneinfo/`, minus any leading `posix/` or `right/`, or returns nil if that is not a valid zone
--- name.
local function zoneinfo_name(path: string): string?
  local name = path:match(".*zoneinfo/(.+)$")
  if name == nil then return nil end
  name = name:gsub("^posix/", ""):gsub("^right/", "")
  if name_problem(name) ~= nil then return nil end
  return name
end

--- Returns the zone name that the symlink at `path` points to, as with /etc/localtime. Follows intermediate links
--- that do not name a zone (such as NixOS's /etc/zoneinfo) a few levels deep.
local function linked_name(path: string): string?
  for _ = 1, 8 do
    local target, _ = Fs.readlink(path)
    if target == nil then return nil end
    local name = zoneinfo_name(target)
    if name ~= nil then return name end
    if target:sub(1, 1) ~= "/" then
      target = (path:match("^(.*/)") or "") .. target
    end
    path = target
  end
  return nil
end

--- Returns the zone name from a file like Debian's /etc/timezone: the first line that is neither blank nor a `#`
--- comment, trimmed of surrounding space and any byte order mark.
local function written_name(path: string): string?
  local text, _ = Fs.read(path)
  if text == nil then return nil end
  text = text:gsub("^\239\187\191", "")
  for line in String.lines(text) do
    local name = String.trim(line)
    if name ~= "" and name:sub(1, 1) ~= "#" then
      if name_problem(name) ~= nil then return nil end
      return name
    end
  end
  return nil
end

--- Returns the host's zone when `TZ` is unset: the zone the /etc/localtime link names, else the one /etc/timezone
--- names, else UTC. Returns nil and a reason if the binary does not carry the named zone. Never falls back from the
--- link to /etc/timezone, which may be stale.
local function host_zone(localtime: string, timezone: string): Time.Zone?, string
  local path, name = localtime, linked_name(localtime)
  if name == nil then path, name = timezone, written_name(timezone) end
  if name == nil then return Time.UTC, "" end
  local zone, why = zone_of(name)
  if zone == nil then return nil, path .. ": " .. why end
  return zone, ""
end

--- Returns non-path zone name `rest` with any leading `posix/` or `right/` removed.
local function plain_name(rest: string): string
  return (rest:gsub("^posix/", ""):gsub("^right/", ""))
end

--- Returns the zone name from a `TZ` value of `:name` or `:/path`. A name is returned as is, minus any leading
--- `posix/` or `right/`. A path is read with [`zoneinfo_name`], or by its symlink target as in `TZ=:/etc/localtime`.
local function tz_name(rest: string): string?
  if rest:sub(1, 1) ~= "/" then return plain_name(rest) end
  return zoneinfo_name(rest) or linked_name(rest)
end

--- Every zone [`local_zone`] has returned with no options, by `TZ`, and
--- the one for `TZ` unset.
local locals: mut {string:Time.Zone} = {}
local unset_local: mut {Time.Zone} = {}

--- Returns the host's own zone, as Java and ICU find it: the host names a zone and the binary's tz database gives its
--- rules, as `zone` does. The host's zone files are never read.
---
--- With `TZ` unset, uses the zone that the /etc/localtime link points to (`.../zoneinfo/Europe/Berlin`), else the
--- first line of /etc/timezone, else UTC. An /etc/localtime that is missing or is a copy rather than a link names no
--- zone.
---
--- With `TZ` set:
---
--- - Empty or `:` returns UTC.
--- - `:Name` returns `zone(Name)` with any leading `posix/` or `right/` removed.
--- - `:/path` or `/path` returns the zone named by the path (as with the link), else the zone it links to (as with
---   `TZ=:/etc/localtime`).
--- - `Name` returns `zone(Name)` if the binary carries it, else parses it as a POSIX TZ string (such as
---   `EST5EDT,M3.2.0,M11.1.0` or `<+0330>-3:30`) whose `name` is the string itself. Offsets are west of UTC, as in
---   POSIX. A rule's time may be negative or past 24 hours, as RFC 8536 version 3 allows. Daylight saving time named
---   with no rules uses the United States rules (`M3.2.0,M11.1.0`), as glibc does.
---
--- Returns nil and a [`Failure`] if the host names a zone the binary does not carry (such as one IANA added since the
--- tz database was built), rather than silently falling back to UTC. The /etc/localtime link, /etc/timezone, and a
--- `TZ` of `:Name` or a path all fail this way. /etc/timezone is not read when the link names a zone. A bare `TZ`
--- that is neither a carried zone nor a POSIX TZ string also fails.
---
--- `opts.tz` overrides `TZ` (nil reads the environment unless `opts.unset` is true), `opts.localtime` overrides
--- /etc/localtime, and `opts.timezone` overrides /etc/timezone. With no options, the result is read once per process.
function Time.local_zone(opts?: Time.LocalOptions): (Time.Zone) | (nil, Failure)
  local tz: string? = nil
  local localtime, timezone = "/etc/localtime", "/etc/timezone"
  if opts ~= nil then
    tz = opts.tz
    localtime = opts.localtime or localtime
    timezone = opts.timezone or timezone
  end
  if tz == nil and not (opts ~= nil and opts.unset == true) then tz = Env.read("TZ") end
  local cacheable = opts == nil
  if cacheable then
    local cached: Time.Zone?
    if tz == nil then cached = unset_local[1] else cached = locals[tz] end
    if cached ~= nil then return cached end
  end
  local zone: Time.Zone?
  -- Empty or a bare ":": UTC.
  if tz ~= nil and tz:gsub("^:", "") == "" then
    zone = Time.UTC
  elseif tz == nil then
    local why: string
    zone, why = host_zone(localtime, timezone)
    if zone == nil then return refuse(why) end
  elseif tz:sub(1, 1) == ":" or tz:sub(1, 1) == "/" then
    local name = tz_name((tz:gsub("^:", "")))
    if name == nil then
      return refuse(("TZ=%s: a path names a zone only by what follows its \"zoneinfo/\", " ..
        "or by where it links"):format(tz))
    end
    local why: string
    zone, why = zone_of(name)
    if zone == nil then return refuse(("TZ=%s: %s"):format(tz, why)) end
  else
    local name = plain_name(tz)
    local zone_name = name_problem(name) == nil
    if zone_name then
      local named, _ = zone_of(name)
      zone = named
    end
    if zone == nil then
      local p, why = parse_posix(tz)
      if p == nil then
        -- Written as a zone name, it may be one IANA added since.
        return refuse(("TZ=%s names no zone this binary carries, and is no POSIX TZ string: %s%s"):format(
          tz, why, if zone_name then "; " .. NEWER_ZONES else "" end))
      end
      zone = posix_zone(tz, p)
    end
  end
  if cacheable then
    if tz == nil then unset_local[1] = zone else locals[tz] = zone end
  end
  return zone
end

--- Returns `ns` on the calendar of `zone` (UTC by default), with its offset, abbreviation and daylight saving time.
--- Every integer is in range. Raises if no function here made `zone`.
function Time.civil(ns: Time.Instant, zone?: Time.Zone): Time.Civil
  local s, n = ns // NS, ns % NS
  local kind = if zone ~= nil then kind_at(rules_for(zone), s) else UTC_KIND end
  return civil_at(s, n, kind.offset, kind.abbreviation, kind.dst)
end

--- `opts.disambiguation`, "reject" when there is none.
local function disambiguation_in(opts: Time.AddOptions?): Time.Disambiguation
  if opts == nil then return "reject" end
  return opts.disambiguation or "reject"
end

--- Returns the whole seconds since the epoch for local time `c` in `zone` (UTC when nil), resolved according to
--- `how`, or nil and a reason. Acts like [`from_civil`] without nanoseconds or their range check.
local function resolve(c: Time.CivilFields, zone: Time.Zone?, how: Time.Disambiguation): integer?, string
  if zone == nil then return seconds_of(c) end
  local rules = rules_for(zone)
  local s, why = seconds_of(c)
  if s == nil then return nil, why end
  -- Each offset active near `s` gives a candidate instant `s - offset`. A candidate is valid if that instant has that
  -- offset. The earliest candidate has the offset before any transition there, and the latest has the offset after
  -- it.
  local offsets = offsets_near(rules, s)
  local found: mut {integer} = {}
  -- [`offsets_near`] returns at least the offset at `s - 2 * DAY`.
  local lowest, highest = Array.at(offsets, 1), Array.at(offsets, 1)
  for _, offset in ipairs(offsets) do
    if kind_at(rules, s - offset).offset == offset then found[#found + 1] = s - offset end
    lowest, highest = math.min(lowest, offset), math.max(highest, offset)
  end
  table.sort(found)
  local before, after = kind_at(rules, s - highest).offset, kind_at(rules, s - lowest).offset
  local chosen: integer?
  if #found == 0 then
    if how == "reject" then
      return nil, ("%s does not exist in %s: clocks moved from %s to %s"):format(
        civil_text(c, "minute"), rules.name, offset_text(before), offset_text(after))
    end
    chosen = if how == "earlier" then s - after else s - before end
  elseif #found == 1 then
    chosen = found[1]
  else
    for _, t in ipairs(found) do
      if s - t == c.offset then chosen = t end
    end
    if chosen == nil then
      if how == "reject" then
        return nil, ("%s happens twice in %s: clocks moved from %s to %s; disambiguation " ..
          "\"earlier\" or \"later\" picks one"):format(civil_text(c, "minute"), rules.name,
            offset_text(before), offset_text(after))
      end
      chosen = if how == "later" then found[#found] else found[1] end
    end
  end
  return chosen, ""
end

--- Returns the nanoseconds since 1970 for `s` whole seconds plus `ns` nanoseconds. Returns nil and a failure if the
--- result falls outside the integer nanosecond range (1677-09-21 through 2262-04-11). For a negative instant, `s`
--- counts toward the past and `ns` counts toward the future: -1.5 s is `Time.instant(-2, 500000000)`. Raises if `ns`
--- is outside 0 to 999999999.
---
---     print(Time.instant(1700000000, 500000000)!) -- 1700000000500000000
function Time.instant(s: integer, ns: integer): (Time.Instant) | (nil, Failure)
  if ns < 0 or ns >= NS then
    error("time: instant takes 0 to 999999999 nanoseconds past a second, not " .. tostring(ns), 2)
  end
  local at, why = instant(s, ns)
  if at == nil then return refuse(why) end
  return at
end

--- Returns the instant for civil time `c` (written as a [`Time.Wall`]) in `zone`, or UTC by default. Returns nil and
--- a [`Failure`] naming any out-of-range field (month 13, February 30, hour 24), or if the instant is outside the
--- integer range. Nothing is normalized: day 32 is refused, not carried into the next month. For a plain date,
--- [`Time.parse_date`] returns its first moment. A local time that `zone` skipped or passed twice is resolved with
--- `opts.disambiguation`, and is refused by default with a failure naming the transition. When a local time happens
--- twice and one instant has offset `c.offset`, that instant is chosen regardless of `opts.disambiguation`, so
--- `from_civil(civil(ns, zone), zone)` is always `ns`. Raises if `zone` was not created by this module.
function Time.from_civil(c: Time.CivilFields, zone?: Time.Zone, opts?: Time.AddOptions): (Time.Instant) | (nil, Failure)
  local how = disambiguation_in(opts)
  local s, why = resolve(c, zone, how)
  if s == nil then return refuse(why) end
  local ns, range_why = instant(s, c.ns)
  if ns == nil then return refuse(range_why) end
  return ns
end

--- Returns `ns` moved by `duration` on the calendar of `zone`, or UTC by default. Years and months are added first,
--- keeping the day and local time of day, then days. The resulting local time is resolved like [`from_civil`] with
--- `opts.disambiguation`, so a day across an offset change is not 86400 seconds. Then `duration.ns` is added
--- directly. If the resulting local time happens twice and one instant has `ns`'s offset, that instant is chosen
--- regardless of `opts.disambiguation`. Missing fields in `duration` default to zero. Returns nil and a [`Failure`]
--- if adding years and months lands past the month's end and `opts.overflow` is not "clamp", or if
--- `opts.disambiguation` refuses a gap or fold. Also fails if a field exceeds its bound (which only prevents
--- arithmetic wrap) or if the result is outside the integer range. Raises if `zone` was not created by this module.
function Time.add_calendar(ns: Time.Instant, duration: Time.Duration, zone?: Time.Zone,
                           opts?: Time.AddOptions): (Time.Instant) | (nil, Failure)
  local years, months, days = duration.years or 0, duration.months or 0, duration.days or 0
  local exact = duration.ns or 0
  local why = outside("years", years, -10000, 10000) or outside("months", months, -120000, 120000) or
    outside("days", days, -3650000, 3650000) or
    outside("ns", exact, math.mininteger, math.maxinteger)
  if why ~= nil then return refuse(why) end
  local overflow = if opts ~= nil and opts.overflow ~= nil then opts.overflow else "reject" end
  local how = disambiguation_in(opts)
  local c = Time.civil(ns, zone)
  local index = c.year * 12 + (c.month - 1) + years * 12 + months
  c.year, c.month = index // 12, index % 12 + 1
  local last = month_days(c.year, c.month)
  if c.day > last then
    if overflow ~= "clamp" then
      return refuse(("%04d-%02d has no day %d; overflow \"clamp\" takes its last"):format(
        c.year, c.month, c.day))
    end
    c.day = last
  end
  local moved = civil_from_days(days_from_civil(c.year, c.month, c.day) + days)
  c.year, c.month, c.day = moved.year, moved.month, moved.day
  -- If the reached local time happens twice and one instant has the starting offset, keep that offset so a zero
  -- duration moves nothing, even in a fold. This differs from Temporal, which resolves a nonzero duration as
  -- "compatible" (taking the earlier instant).
  local s, trouble = resolve(c, zone, how)
  if s == nil then return refuse(trouble) end
  -- The range is checked on the sum, so a local time just outside it that
  -- the exact part brings back is no refusal. One more than a year
  -- outside is, as [`from_civil`] holds every local time to.
  local n = c.ns + exact % NS
  s = s + exact // NS
  if n >= NS then s, n = s + 1, n - NS end
  local moved_ns, range_why = instant(s, n)
  if moved_ns == nil then return refuse(range_why) end
  return moved_ns
end

--- Returns the local seconds of `ns` in `zone`, or UTC if `zone` is nil.
local function local_seconds(ns: integer, zone: Time.Zone?): integer
  local s = ns // NS
  if zone == nil then return s end
  return s + kind_at(rules_for(zone), s).offset
end

--- Returns whole calendar months from `from` to `to` in `zone`, matching Java's `ChronoUnit.MONTHS.between` (negative
--- when `to` is earlier). If `to`'s local time of day has not reached `from`'s, `to`'s date steps one day toward
--- `from`'s. A month counts once the day of the month reaches `from`'s: January 31 to February 29 is 0, and January
--- 31 to March 31 is 2.
local function whole_months(from: integer, to: integer, zone: Time.Zone?): integer
  local a_s, b_s = local_seconds(from, zone), local_seconds(to, zone)
  local a_day, b_day = a_s // DAY, b_s // DAY
  local a_time, b_time = (a_s % DAY) * NS + from % NS, (b_s % DAY) * NS + to % NS
  if b_day > a_day and b_time < a_time then
    b_day = b_day - 1
  elseif b_day < a_day and b_time > a_time then
    b_day = b_day + 1
  end
  local a, b = civil_from_days(a_day), civil_from_days(b_day)
  local packed = ((b.year * 12 + b.month) * 32 + b.day) - ((a.year * 12 + a.month) * 32 + a.day)
  -- Toward zero, as Java's integer division.
  return if packed >= 0 then packed // 32 else -((-packed) // 32) end
end

--- The whole years, months and days from `from` to `to` on the calendar
--- of `zone`, UTC's by default, and the rest as `ns`: a [`Duration`]
--- whose fields are all of one sign, negative when `to` is earlier, and
--- which [`add_calendar`] adds to `from` to give `to` exactly, as
--- `add_calendar(from, between(from, to, zone), zone, { overflow =
--- "clamp", disambiguation = "compatible" })`. The months are Java's
--- `ChronoUnit.MONTHS.between` (January 31 to February 29 is 0 months;
--- to March 31, 2), the years are their twelves, and the days are
--- counted from the date those months reach, where a month with no such
--- day gives its last. Where a gap, a fold or a day a zone skipped would
--- put that sum past `to`, the days and then the months are one fewer
--- until it is not, so the rest is never against the sign. The days are
--- the most that are not past `to`, so where one more would overshoot
--- into a fold or a day the zone skipped, `ns` can exceed a day (up to
--- about 47 hours in Apia).
function Time.between(from: Time.Instant, to: Time.Instant, zone?: Time.Zone): Time.Duration
  if from == to then return { years = 0, months = 0, days = 0, ns = 0 } end
  local dir = if to > from then 1 else -1 end
  local options: Time.AddOptions = { overflow = "clamp", disambiguation = "compatible" }
  local months = whole_months(from, to, zone)
  if months * dir < 0 then months = 0 end
  while true do
    local anchor, _ = Time.add_calendar(from, { months = months }, zone, options)
    local first = 0
    if anchor ~= nil then
      first = local_seconds(to, zone) // DAY - local_seconds(anchor, zone) // DAY
      if first * dir < 0 then first = 0 end
    end
    for days = first, 0, -dir do
      local moved, _ = Time.add_calendar(from, { months = months, days = days }, zone, options)
      -- An out-of-range result means the step overshot `to` (or `from`).
      if moved ~= nil and (to - moved) * dir >= 0 then
        return {
          years = dir * (math.abs(months) // 12), months = dir * (math.abs(months) % 12),
          days = days, ns = to - moved,
        }
      end
    end
    -- With no months and no days the sum is `from`, which never is past `to`.
    if months == 0 then error("time: between found no span", 2) end
    months = months - dir
  end
end

--- Formats `ns` as RFC 3339 text, such as `2026-09-25T04:09:21Z` in UTC, with fractional digits controlled by
--- `opts.digits` (`2026-09-25T04:09:21.5Z` by default). With `zone`, formats the local time and offset
--- (`2026-09-25T00:09:21-04:00`). With `opts.zone_name`, appends the IANA zone name in RFC 9557 form
--- (`2026-09-25T00:09:21-04:00[America/New_York]`). An offset with seconds (such as local mean time before standard
--- time) is rounded to the minute and the local time shifts to match, so the text still names `ns`. Truncating the
--- fraction in the range's first second names a moment before the range, which [`parse_rfc3339`] refuses. Raises if
--- `digits` is not 0 through 9, if `zone_name` is set without a zone or for a zone with no IANA name, or if `zone`
--- was not created by this module.
function Time.format_rfc3339(ns: Time.Instant, zone?: Time.Zone, opts?: Time.FormatOptions): string
  local digits = if opts ~= nil then opts.digits else nil end
  local bad = if digits ~= nil then outside("digits", digits, 0, 9) else nil end
  if bad ~= nil then error("time: " .. bad, 2) end
  local zone_name = opts ~= nil and opts.zone_name == true
  local s, n = ns // NS, ns % NS
  local shift, tail = 0, "Z"
  if zone ~= nil then
    local rules = rules_for(zone)
    shift = whole_minutes(kind_at(rules, s).offset)
    tail = offset_text(shift)
    if zone_name then
      local name = rules.name
      if rules.named ~= true or name == nil then
        error(("time: zone %q has no IANA name for zone_name to write"):format(tostring(name)), 2)
      end
      tail = tail .. "[" .. name .. "]"
    end
  elseif zone_name then
    error("time: zone_name writes the name of a zone, and there is none", 2)
  end
  local fraction = fraction_text(n, digits)
  return civil_text(civil_at(s + shift, n, 0, "UTC", false), "second") ..
    (if fraction ~= "" then "." .. fraction else "" end) .. tail
end

--- Parses `YYYY-MM-DD` at `cur` into `c`.
local function date_into(cur: Cursor, c: Time.CivilFields)
  c.year = read_digits(cur, 4, "year")
  expect(cur, "-", "after the year")
  c.month = read_digits(cur, 2, "month")
  expect(cur, "-", "after the month")
  c.day = read_digits(cur, 2, "day")
end

--- Parses `hh:mm:ss` at `cur` into `c`.
local function clock_into(cur: Cursor, c: Time.CivilFields)
  c.hour = read_digits(cur, 2, "hour")
  expect(cur, ":", "after the hour")
  c.minute = read_digits(cur, 2, "minute")
  expect(cur, ":", "after the minute")
  c.second = read_digits(cur, 2, "second")
  if c.second == 60 then
    fail(cur, "second 60 is not 0 through 59: cosmic time has no leap seconds")
  end
end

--- Why the RFC 9557 suffix tag `body`, the text between one `[` and
--- its `]` less a leading `!`, is no `key=value`, or nil when it is one.
local function tag_problem(body: string): string?
  local key = body:match("^([a-z_][a-z0-9_%-]*)=")
  if key == nil then return "expected a key of lowercase letters, digits, \"_\" and \"-\"" end
  local value = body:sub(#key + 2)
  if value == "" or value:find("[^%w%-]") ~= nil or value:sub(1, 1) == "-" or
      value:sub(-1) == "-" or value:find("--", 1, true) ~= nil then
    return ("%s's value %q is not letters and digits joined by \"-\""):format(key, value)
  end
  return nil
end

--- The offset `+hh:mm` or `-hh:mm` at the cursor, in seconds east of
--- UTC: hours through 23, minutes through 59. `what` names it in a failure.
local function offset_at(cur: Cursor, what: string): integer
  local sign = cur.text:sub(cur.at, cur.at)
  if cur.why == nil and sign ~= "+" and sign ~= "-" then
    fail(cur, ("expected \"+\" or \"-\" to begin %s at byte %d"):format(what, cur.at))
  end
  cur.at = cur.at + 1
  local hours = read_digits(cur, 2, what .. "'s hour")
  expect(cur, ":", "in " .. what)
  local minutes = read_digits(cur, 2, what .. "'s minute")
  if cur.why ~= nil then return 0 end
  local why = outside(what .. "'s hour", hours, 0, 23) or outside(what .. "'s minute", minutes, 0, 59)
  if why ~= nil then
    fail(cur, why)
    return 0
  end
  local offset = (hours * 60 + minutes) * 60
  return if sign == "-" then -offset else offset end
end

--- Cache of fixed-offset zones for numeric RFC 9557 suffixes, keyed by offset and named as the suffix spells them.
local fixed: mut {integer:Time.Zone} = {}

local function fixed_zone(offset: integer): Time.Zone
  local zone = fixed[offset]
  if zone == nil then
    local name = offset_text(offset)
    zone = make_zone(name, { transitions = {}, kinds = {},
      first = { offset = offset, abbreviation = name, dst = false }, named = true })
    fixed[offset] = zone
  end
  return zone
end

--- Parses RFC 3339 text and any RFC 9557 suffix for [`parse_rfc3339`] and [`parse_rfc3339_zoned`].
local function parse(text: string): Time.Zoned?, string
  local cur <close> = borrow(text)
  local c: Time.Wall = { year = 0, month = 0, day = 0, hour = 0, minute = 0, second = 0, ns = 0 }
  date_into(cur, c)
  expect(cur, "T", "between the date and the time")
  clock_into(cur, c)
  c.ns = if accept(cur, ".") then read_fraction(cur) else 0 end
  local why = cur.why
  if why ~= nil then return nil, why end
  local offset = 0
  -- `Z` and `-00:00` say the local offset is unknown (RFC 9557 2.2), so
  -- a zone after either is not held to the offset.
  local unknown = true
  local mark = text:sub(cur.at, cur.at)
  if mark == "+" or mark == "-" then
    offset = offset_at(cur, "the offset")
    local cur_why = cur.why
    if cur_why ~= nil then return nil, cur_why end
    unknown = mark == "-" and offset == 0
  elseif mark == "Z" or mark == "z" then
    cur.at = cur.at + 1
  else
    return nil, ("expected \"Z\" or an offset at byte %d"):format(cur.at)
  end
  local ns, range_why = moment(c, offset)
  if ns == nil then return nil, range_why end
  local named: Time.Zone? = nil
  local first = true
  while text:sub(cur.at, cur.at) == "[" do
    local at = cur.at
    local close = text:find("]", at + 1, true)
    if close == nil then return nil, ("suffix at byte %d: no \"]\" closes it"):format(at) end
    local body = text:sub(at + 1, close - 1)
    local critical = body:sub(1, 1) == "!"
    if critical then body = body:sub(2) end
    if body:find("=", 1, true) ~= nil then
      local problem = tag_problem(body)
      if problem ~= nil then return nil, ("suffix at byte %d: %s"):format(at, problem) end
      if critical then
        return nil, ("suffix at byte %d: [!%s] is critical, and cosmic knows no such tag"):format(at,
          body)
      end
    elseif not first then
      return nil, ("suffix at byte %d: a time zone comes first, before any tag, and once"):format(at)
    elseif body:find("^[+-]") ~= nil then
      local inside = cursor(body)
      local annotated = offset_at(inside, "the suffix's offset")
      if inside.why ~= nil or #body ~= 6 then
        return nil, ("suffix at byte %d: %s"):format(at, inside.why or "expected an offset as +hh:mm")
      end
      if not unknown and annotated ~= offset then
        return nil, ("offset %s does not match the suffix's, %s"):format(offset_text(offset),
          offset_text(annotated))
      end
      named = fixed_zone(annotated)
    else
      local problem = writable_problem(body)
      if problem ~= nil then return nil, ("suffix at byte %d: %s"):format(at, problem) end
      local zone, zone_why = zone_of(body)
      if zone == nil then return nil, ("suffix at byte %d: %s"):format(at, zone_why) end
      if not unknown then
        local want = whole_minutes(kind_at(rules_for(zone), ns // NS).offset)
        if want ~= offset then
          return nil, ("offset %s is not %s's at that moment, %s"):format(offset_text(offset),
            body, offset_text(want))
        end
      end
      named = zone
    end
    first = false
    cur.at = close + 1
  end
  finish(cur)
  local cur_why = cur.why
  if cur_why ~= nil then return nil, cur_why end
  if named == nil then named = if unknown then Time.UTC else fixed_zone(offset) end end
  return { ns = ns, zone = named }, ""
end

--- Parses an RFC 3339 timestamp such as `2026-09-25T04:09:21.5+05:30` and returns its instant in nanoseconds. Accepts
--- `T` or `t` between date and time, one to nine fractional digits, and `Z`, `z` or a numeric offset (`-00:00` is
--- also UTC). An RFC 9557 suffix may follow: a zone like `[America/New_York]` (or `[!America/New_York]`) or an offset
--- like `[+05:30]`, then any elective `[key=value]` tags, which are ignored. The timestamp's offset still determines
--- the instant and must match the zone's offset then to the minute, unless the offset is `Z` or `-00:00` (which mark
--- the local offset as unknown). Returns nil and a [`Failure`] for invalid syntax, a leap second, an out-of-range
--- instant, a zone the binary does not carry, an offset the zone does not have then, or a critical `[!key=value]`
--- tag.
function Time.parse_rfc3339(text: string): (Time.Instant) | (nil, Failure)
  local zoned, why = parse(text)
  if zoned == nil then return refuse(why) end
  return zoned.ns
end

--- Parses `text` like [`parse_rfc3339`] and returns the instant with the zone named by `text`. Uses the RFC 9557
--- suffix if present: an offset suffix such as `[+05:30]` gives a fixed-offset zone named "+05:30". Otherwise uses
--- the timestamp's offset as a fixed-offset zone named the same way (`+05:30`), or UTC for `Z` and `-00:00`. Returns
--- nil and a [`Failure`] for any text [`parse_rfc3339`] refuses.
function Time.parse_rfc3339_zoned(text: string): (Time.Zoned) | (nil, Failure)
  local zoned, why = parse(text)
  if zoned == nil then return refuse(why) end
  return zoned
end

--- Formats `ns` as a `YYYY-MM-DD` date (such as `2026-09-25`) in `zone`, or UTC by default. Raises if `zone` was not
--- created by this module.
function Time.format_date(ns: Time.Instant, zone?: Time.Zone): string
  return civil_text(Time.civil(ns, zone), "date")
end

--- Returns the first instant of a `YYYY-MM-DD` date (such as `2026-09-25`) in `zone`, or UTC by default, matching
--- Temporal's `startOfDay`. Usually this is midnight, taking the earlier instant if midnight happens twice. If `zone`
--- skipped midnight, it returns the first instant the day has (for example, Toronto's 1919-03-31 began at
--- 00:30-04:00). A day skipped completely begins where the next day begins, so [`format_date`] on the result can
--- return the next day (Apia's 2011-12-30 parses to 2011-12-31's first moment). Returns nil and a [`Failure`] for
--- invalid syntax, a day the month does not have, or a date whose first instant is outside the integer range (such as
--- 1677-09-21 in UTC). Raises if `zone` was not created by this module.
function Time.parse_date(text: string, zone?: Time.Zone): (Time.Instant) | (nil, Failure)
  -- Validate `zone` here so a foreign zone raises at this caller.
  if zone ~= nil then local _ = rules_for(zone) end
  local c: Time.Wall = { year = 0, month = 0, day = 0, hour = 0, minute = 0, second = 0, ns = 0 }
  local cur <close> = borrow(text)
  date_into(cur, c)
  finish(cur)
  local why = cur.why
  if why ~= nil then return refuse(why) end
  if zone == nil then
    local ns, range_why = moment(c, 0)
    if ns == nil then return refuse(range_why) end
    return ns
  end
  local rules = rules_for(zone)
  local midnight, midnight_why = seconds_of(c)
  if midnight == nil then return refuse(midnight_why) end
  local earliest, earliest_why = Time.from_civil(c, zone, { disambiguation = "earlier" })
  -- from_civil's failures carry the module's name already.
  if earliest == nil then return nil, earliest_why end
  local lo = earliest // NS
  if lo + kind_at(rules, lo).offset == midnight then return earliest end
  -- Skipped: `lo`, before the gap, is still the day before; find the
  -- first second whose local time has reached the day.
  local hi = lo + 2 * DAY
  while hi - lo > 1 do
    local mid = (lo + hi) // 2
    if mid + kind_at(rules, mid).offset >= midnight then hi = mid else lo = mid end
  end
  local ns, range_why = instant(hi, 0)
  if ns == nil then return refuse(range_why) end
  return ns
end

local SHORT_DAYS <const> = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local LONG_DAYS <const> = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
  "Sunday" }
local MONTHS <const> = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct",
  "Nov", "Dec" }

--- Formats `ns` as an RFC 9110 IMF-fixdate (`Fri, 25 Sep 2026 05:22:21 GMT`), truncating the fractional second toward
--- the past. Truncating in the range's first second names a moment before the range, which [`parse_http`] refuses.
function Time.format_http(ns: Time.Instant): string
  local c = Time.civil(ns)
  return ("%s, %02d %s %04d %s GMT"):format(SHORT_DAYS[c.weekday], c.day, MONTHS[c.month],
    c.year, civil_text(c, "clock"))
end

--- Parses an HTTP date in any of RFC 9110 section 5.6.7's three forms and returns its instant in nanoseconds:
--- IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), the obsolete RFC 850 form (`Sunday, 06-Nov-94 08:49:37 GMT`), or
--- asctime (`Sun Nov  6 08:49:37 1994`, with a two-digit day or a space and one digit). Day and month names are
--- case-sensitive. The day name must be a valid weekday in that form's length, but need not match the date:
--- `Mon, 26 Jul 1997 05:00:00 GMT` (a Saturday) is parsed by its date. In RFC 850 dates, years 69 through 99 mean
--- 1969 through 1999 and 00 through 68 mean 2000 through 2068, matching POSIX `%y` so the result does not depend on
--- the current clock as RFC 9110's rule of fifty years ahead would. Returns nil and a [`Failure`] for invalid syntax,
--- a leap second, or an out-of-range instant.
function Time.parse_http(text: string): (Time.Instant) | (nil, Failure)
  local c: Time.Wall = { year = 0, month = 0, day = 0, hour = 0, minute = 0, second = 0, ns = 0 }
  local cur <close> = borrow(text)
  local separator = text:sub(4, 4)
  if separator == "," then
    name_of(cur, SHORT_DAYS, "a day name")
    expect(cur, ", ", "after the day name")
    c.day = read_digits(cur, 2, "day")
    expect(cur, " ", "after the day")
    c.month = name_of(cur, MONTHS, "a month name")
    expect(cur, " ", "after the month")
    c.year = read_digits(cur, 4, "year")
    expect(cur, " ", "after the year")
    clock_into(cur, c)
    expect(cur, " GMT", "after the time")
  elseif separator == " " then
    name_of(cur, SHORT_DAYS, "a day name")
    expect(cur, " ", "after the day name")
    c.month = name_of(cur, MONTHS, "a month name")
    expect(cur, " ", "after the month")
    c.day = if accept(cur, " ") then read_digits(cur, 1, "day") else read_digits(cur, 2, "day") end
    expect(cur, " ", "after the day")
    clock_into(cur, c)
    expect(cur, " ", "after the time")
    c.year = read_digits(cur, 4, "year")
  else
    name_of(cur, LONG_DAYS, "a day name")
    expect(cur, ", ", "after the day name")
    c.day = read_digits(cur, 2, "day")
    expect(cur, "-", "after the day")
    c.month = name_of(cur, MONTHS, "a month name")
    expect(cur, "-", "after the month")
    local year = read_digits(cur, 2, "year")
    c.year = year + (if year >= 69 then 1900 else 2000 end)
    expect(cur, " ", "after the year")
    clock_into(cur, c)
    expect(cur, " GMT", "after the time")
  end
  finish(cur)
  local cur_why = cur.why
  if cur_why ~= nil then return refuse(cur_why) end
  local ns, why = moment(c, 0)
  if ns == nil then return refuse(why) end
  return ns
end

--- The most seconds a duration's exact part holds, so its nanoseconds
--- still fit an integer.
local MAX_SPAN_S <const> = math.maxinteger // NS

--- The fields of a duration text, each the number written before its unit.
local record Spelled
  mut years: integer
  mut months: integer
  mut days: integer
  mut hours: integer
  mut minutes: integer
  mut seconds: integer
end

--- Returns the duration `text` spells, or nil and a [`Failure`]. `text` starts with an optional sign, then each of
--- `y`, `mo`, `d`, `h`, `m` and `s` at most once in that order, each after a whole number: `1y2mo3d4h5m6s`, `90m`,
--- `-1d12h`, `+0.5s`. Seconds may have a fraction of one to nine digits. The sign applies to the whole duration. Each
--- number has at most nine digits, and the exact part fits in nanoseconds (about 292 years). Calendar parts outside
--- the range of [`add_calendar`] are refused there, not here.
function Time.parse_duration(text: string): (Time.Duration) | (nil, Failure)
  local at = 1
  local sign = 1
  local first = text:sub(1, 1)
  if first == "-" or first == "+" then
    sign = if first == "-" then -1 else 1 end
    at = 2
  end
  if at > #text then return refuse("expected a duration such as 1y2mo3d4h5m6s, not nothing") end
  local units = { "y", "mo", "d", "h", "m", "s" }
  local seen = 0
  -- What the text spells, 0 for a unit it leaves out.
  local spelled: Spelled = { years = 0, months = 0, days = 0, hours = 0, minutes = 0, seconds = 0 }
  local fraction = 0
  while at <= #text do
    local digits = text:match("^%d+", at)
    if digits == nil then
      return refuse(("expected a number at byte %d of the duration"):format(at))
    end
    if #digits > 9 then
      return refuse(("the number at byte %d has %s: at most 9"):format(at,
        String.counted(#digits, "digit")))
    end
    local number = math.tointeger(tonumber(digits))
    at = at + #digits
    local unit = 0
    if text:sub(at, at + 1) == "mo" then
      unit = 2
    else
      for index, name in ipairs(units) do
        if text:sub(at, at) == name then unit = index end
      end
    end
    if text:sub(at, at) == "." then
      local frac = text:match("^%.(%d+)s", at)
      if frac == nil or #frac > 9 then
        return refuse(("expected 1 to 9 digits of fraction and then \"s\" at byte %d"):format(at))
      end
      fraction = fraction_ns(frac)
      at = at + 1 + #frac
      unit = 6
    end
    if unit == 0 then
      return refuse(("expected a unit y, mo, d, h, m or s at byte %d of the duration"):format(at))
    end
    if unit <= seen then
      return refuse(("unit %s at byte %d is repeated or out of order: y, mo, d, h, m, s"):format(
        units[unit], at))
    end
    seen = unit
    local value = assert(number)
    if unit == 1 then
      spelled.years = value
    elseif unit == 2 then
      spelled.months = value
    elseif unit == 3 then
      spelled.days = value
    elseif unit == 4 then
      spelled.hours = value
    elseif unit == 5 then
      spelled.minutes = value
    else
      spelled.seconds = value
    end
    at = at + #Array.at(units, unit)
  end
  local seconds = spelled.hours * 3600 + spelled.minutes * 60 + spelled.seconds
  if seconds > MAX_SPAN_S or (seconds == MAX_SPAN_S and fraction > math.maxinteger % NS) then
    return refuse("the hours, minutes and seconds are more than 292 years")
  end
  return {
    years = sign * spelled.years, months = sign * spelled.months, days = sign * spelled.days,
    ns = sign * (seconds * NS + fraction),
  }
end

--- Formats `d` as [`parse_duration`] reads it, so the two round trip: `1y2mo3d4h5m6.5s`, with `-` before a negative
--- duration, and `0s` for zero. Each calendar field is written as it is, `14mo` not `1y2mo`. Raises if the fields of
--- `d` do not all have the same sign.
function Time.format_duration(d: Time.Duration): string
  local years, months, days, ns = d.years or 0, d.months or 0, d.days or 0, d.ns or 0
  local negative = years < 0 or months < 0 or days < 0 or ns < 0
  if negative and (years > 0 or months > 0 or days > 0 or ns > 0) then
    error("time: a duration's fields are all of one sign", 2)
  end
  local parts: mut {string} = {}
  local function put(n: integer, unit: string)
    if n ~= 0 then parts[#parts + 1] = tostring(n):gsub("^-", "") .. unit end
  end
  put(years, "y")
  put(months, "mo")
  put(days, "d")
  -- Split before the sign is dropped: the least integer has no positive one.
  local nanos = if ns < 0 then -(ns % -NS) else ns % NS end
  local whole = if ns < 0 then (ns + nanos) // -NS else ns // NS end
  put(whole // 3600, "h")
  put((whole % 3600) // 60, "m")
  local seconds = whole % 60
  if seconds ~= 0 or nanos ~= 0 then
    local text = ("%d"):format(seconds)
    if nanos ~= 0 then text = text .. "." .. fraction_text(nanos) end
    parts[#parts + 1] = text .. "s"
  end
  if #parts == 0 then return "0s" end
  return (if negative then "-" else "" end) .. table.concat(parts)
end

return Time
