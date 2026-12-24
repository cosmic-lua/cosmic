local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Time = require("cosmic.time")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")

local NS <const> = 1000000000

local function civil(year: integer, month: integer, day: integer, hour?: integer, minute?: integer,
                     second?: integer, ns?: integer): Time.CivilFields
  return { year = year, month = month, day = day, hour = hour or 0, minute = minute or 0, -- checked: literal_shape
    second = second or 0, ns = ns or 0 }
end

local function same_moment(got: Time.CivilFields, want: Time.CivilFields)
  local function text(c: Time.CivilFields): string
    return ("%d-%d-%d %d:%d:%d.%d"):format(c.year, c.month, c.day, c.hour, c.minute, c.second,
      c.ns)
  end
  assert(text(got) == text(want), ("got %s, want %s"):format(text(got), text(want)))
end

local function test_a_wall_literal_is_read_by_from_civil_as_a_civil_is()
  local wall: Time.Wall = { year = 2000, month = 2, day = 29, hour = 0, minute = 0, second = 0, ns = 0 }
  assert(assert(Time.from_civil(wall)) == 951782400 * NS)
  assert(assert(Time.from_civil(Time.civil(951782400 * NS))) == 951782400 * NS)
end

local function test_civil_names_known_moments()
  same_moment(Time.civil(0), civil(1970, 1, 1))
  same_moment(Time.civil(951782400 * NS), civil(2000, 2, 29))
  same_moment(Time.civil(-1), civil(1969, 12, 31, 23, 59, 59, 999999999))
  same_moment(Time.civil(1790309361 * NS + 123), civil(2026, 9, 25, 4, 9, 21, 123))
  same_moment(Time.civil(-2208988800 * NS), civil(1900, 1, 1))
  same_moment(Time.civil(4107542400 * NS), civil(2100, 3, 1))
  same_moment(Time.civil(4107542400 * NS - 1), civil(2100, 2, 28, 23, 59, 59, 999999999))
end

local function test_civil_spans_every_integer()
  same_moment(Time.civil(math.mininteger), civil(1677, 9, 21, 0, 12, 43, 145224192))
  same_moment(Time.civil(math.maxinteger), civil(2262, 4, 11, 23, 47, 16, 854775807))
end

--- Time.instant joins whole seconds and nanoseconds past them, to both ends of an integer and no further.
local function test_instant_joins_seconds_and_nanoseconds_to_the_ends_of_an_integer()
  assert(assert(Time.instant(1700000000, 500000000)) == 1700000000500000000)
  assert(assert(Time.instant(-2, 500000000)) == -1500000000)
  assert(assert(Time.instant(math.mininteger // NS, math.mininteger % NS)) == math.mininteger)
  assert(assert(Time.instant(math.maxinteger // NS, math.maxinteger % NS)) == math.maxinteger)
  local past, why = Time.instant(math.maxinteger // NS, math.maxinteger % NS + 1)
  assert(past == nil and tostring(why):find("^time: outside 1677%-09%-21") ~= nil, tostring(why))
  local before, _ = Time.instant(math.mininteger // NS - 1, 999999999)
  assert(before == nil, "a moment before the first is refused")
  Test.raises(function() local _, _ = Time.instant(0, NS) end)
  Test.raises(function() local _, _ = Time.instant(0, -1) end)
end

--- A fraction's digits read back as the nanoseconds they were written from.
local function test_a_fraction_reads_back_from_its_digits()
  assert(Time.fraction_ns("5") == 500000000 and Time.fraction_ns("000000001") == 1)
  assert(Time.fraction_ns("") == nil and Time.fraction_ns("1234567890") == nil and Time.fraction_ns("1a") == nil)
  assert(Time.fraction_text(500000000) == "5" and Time.fraction_text(0) == "")
  assert(Time.fraction_text(500000000, 3) == "500" and Time.fraction_text(123456789, 2) == "12")
  for _, ns in ipairs({ 1, 10, 123456789, 999999999, 500000000 }) do
    assert(Time.fraction_ns(Time.fraction_text(ns)) == ns, tostring(ns))
  end
  Test.raises(function() Time.fraction_text(NS) end)
  Test.raises(function() Time.fraction_text(1, 10) end)
end

local function test_weekday_is_iso()
  assert(Time.civil(0).weekday == 4) -- 1970-01-01, a Thursday
  assert(Time.civil(-1).weekday == 3)
  assert(Time.civil(951782400 * NS).weekday == 2) -- 2000-02-29, a Tuesday
  assert(Time.civil(1790309361 * NS).weekday == 5) -- 2026-09-25, a Friday
  assert(assert(Time.from_civil(civil(2026, 9, 27))) // NS == 1790467200)
  assert(Time.civil(1790467200 * NS).weekday == 7) -- a Sunday
  assert(Time.civil(1790467200 * NS + 86400 * NS).weekday == 1)
  assert(Time.civil(-2208988800 * NS).weekday == 1) -- 1900-01-01, a Monday
end

local function test_yday_runs_from_one_to_the_years_length()
  local function yday(y: integer, m: integer, d: integer): integer
    return Time.civil((assert(Time.from_civil(civil(y, m, d))))).yday
  end
  assert(yday(2026, 1, 1) == 1)
  assert(yday(2026, 12, 31) == 365)
  assert(yday(2000, 12, 31) == 366)
  assert(yday(2000, 3, 1) == 61)
  assert(yday(1900, 3, 1) == 60)
  assert(yday(1969, 12, 31) == 365)
  assert(yday(1968, 12, 31) == 366)
end

local function test_leap_years_follow_the_gregorian_rule()
  assert(Time.from_civil(civil(2000, 2, 29)))
  assert(Time.from_civil(civil(2024, 2, 29)))
  local v, why = Time.from_civil(civil(1900, 2, 29))
  assert(v == nil and tostring(why):find("day 29", 1, true) ~= nil, why)
  v, why = Time.from_civil(civil(2100, 2, 29))
  assert(v == nil and tostring(why):find("day 29", 1, true) ~= nil, why)
  v, why = Time.from_civil(civil(2026, 2, 29))
  assert(v == nil and tostring(why):find("day 29", 1, true) ~= nil, why)
end

local function test_from_civil_inverts_civil()
  for _, ns in ipairs({ 0, -1, 1, math.mininteger, math.maxinteger, 951782400 * NS,
      -2208988800 * NS - 7, 4107542400 * NS - 1, 1790309361 * NS + 500000000 }) do
    local back, why = Time.from_civil(Time.civil(ns))
    assert(back == ns, ("%d came back as %s: %s"):format(ns, tostring(back), why))
  end
end

local function test_from_civil_refuses_fields_out_of_range()
  for _, c in ipairs({
      civil(2026, 13, 1), civil(2026, 0, 1), civil(2026, 2, 30), civil(2026, 4, 31),
      civil(2026, 1, 0), civil(2026, 1, 1, 24), civil(2026, 1, 1, -1), civil(2026, 1, 1, 0, 60),
      civil(2026, 1, 1, 0, 0, 60), civil(2026, 1, 1, 0, 0, 0, NS), civil(2026, 1, 1, 0, 0, 0, -1),
  }) do
    local v, why = Time.from_civil(c)
    assert(v == nil and tostring(why):find("^time: ") ~= nil, tostring(v))
  end
end

local function test_from_civil_refuses_what_an_integer_cannot_hold()
  local record Edge
    fields: Time.CivilFields
    fits: boolean
  end
  local edges: {Edge} = {
    { fields = civil(1677, 9, 21, 0, 12, 43, 145224192), fits = true },
    { fields = civil(1677, 9, 21, 0, 12, 43, 145224191), fits = false },
    { fields = civil(2262, 4, 11, 23, 47, 16, 854775807), fits = true },
    { fields = civil(2262, 4, 11, 23, 47, 17), fits = false },
    { fields = civil(1600, 1, 1), fits = false },
    { fields = civil(3000, 1, 1), fits = false },
    { fields = civil(math.maxinteger, 1, 1), fits = false },
    { fields = civil(math.mininteger, 1, 1), fits = false },
  }
  for _, e in ipairs(edges) do
    local v, why = Time.from_civil(e.fields)
    assert((v ~= nil) == e.fits, why)
    if not e.fits then assert(tostring(why):find("outside", 1, true), why) end
  end
  assert(assert(Time.from_civil(Array.at(edges, 1).fields)) == math.mininteger)
  assert(assert(Time.from_civil(Array.at(edges, 3).fields)) == math.maxinteger)
end

local function test_format_writes_a_fraction_only_when_there_is_one()
  assert(Time.format_rfc3339(0) == "1970-01-01T00:00:00Z")
  assert(Time.format_rfc3339(1790309361 * NS) == "2026-09-25T04:09:21Z")
  assert(Time.format_rfc3339(1790309361 * NS + 500000000) == "2026-09-25T04:09:21.5Z")
  assert(Time.format_rfc3339(1790309361 * NS + 1000) == "2026-09-25T04:09:21.000001Z")
  assert(Time.format_rfc3339(-1) == "1969-12-31T23:59:59.999999999Z")
  assert(Time.format_rfc3339(math.mininteger) == "1677-09-21T00:12:43.145224192Z")
  assert(Time.format_rfc3339(math.maxinteger) == "2262-04-11T23:47:16.854775807Z")
end

local function test_format_digits_fix_the_fraction_cut_toward_the_past()
  assert(Time.format_rfc3339(0, nil, { digits = 3 }) == "1970-01-01T00:00:00.000Z")
  assert(Time.format_rfc3339(-1, nil, { digits = 3 }) == "1969-12-31T23:59:59.999Z")
  assert(Time.format_rfc3339(-1, nil, { digits = 0 }) == "1969-12-31T23:59:59Z")
  assert(Time.format_rfc3339(123456789, nil, { digits = 9 }) == "1970-01-01T00:00:00.123456789Z")
  for _, digits in ipairs({ -1, 10 }) do
    Test.raises(function() Time.format_rfc3339(0, nil, { digits = digits }) end, "digits")
  end
end

local function test_parse_reads_offsets_and_fractions()
  local base = 1790309361 * NS
  local cases: {string: integer} = {
    ["2026-09-25T04:09:21Z"] = base,
    ["2026-09-25t04:09:21z"] = base,
    ["2026-09-25T04:09:21.5Z"] = base + 500000000,
    ["2026-09-25T04:09:21.000000001Z"] = base + 1,
    ["2026-09-25T09:39:21+05:30"] = base,
    ["2026-09-24T20:09:21-08:00"] = base,
    ["2026-09-25T04:09:21-00:00"] = base,
    ["1970-01-01T00:00:00Z"] = 0,
    ["1969-12-31T23:59:59.999999999Z"] = -1,
    ["2000-02-29T00:00:00Z"] = 951782400 * NS,
    -- Offsets that cross a day and a year.
    ["2027-01-01T01:00:00+02:00"] = (assert(Time.from_civil(civil(2026, 12, 31, 23)))),
    ["2026-12-31T23:30:00-01:00"] = (assert(Time.from_civil(civil(2027, 1, 1, 0, 30)))),
    ["2000-03-01T00:00:00+00:01"] = (assert(Time.from_civil(civil(2000, 2, 29, 23, 59)))),
    -- The edges, reached through an offset from a year past them.
    ["1677-09-20T23:12:43.145224192-01:00"] = math.mininteger,
    ["2262-04-12T00:47:16.854775807+01:00"] = math.maxinteger,
  }
  for text, want in pairs(cases) do
    local got, why = Time.parse_rfc3339(text)
    assert(got == want, ("%s: got %s, want %d: %s"):format(text, tostring(got), want, why))
  end
end

local function test_parse_says_there_are_no_leap_seconds()
  local got, why = Time.parse_rfc3339("2026-09-25T04:09:60Z")
  assert(got == nil and tostring(why):find("second 60 is not 0 through 59", 1, true) ~= nil, why)
end

local function test_parse_refuses_what_rfc3339_does_not_say()
  for _, text in ipairs({
      "", "2026-09-25", "2026-09-25T04:09:21", "2026-09-25 04:09:21Z", "2026-09-25T04:09Z",
      "26-09-25T04:09:21Z", "+2026-09-25T04:09:21Z", "2026-9-25T04:09:21Z", "2026-09-25T4:09:21Z",
      "2026-13-25T04:09:21Z", "2026-02-29T04:09:21Z", "2026-09-31T04:09:21Z",
      "2026-09-25T24:00:00Z", "2026-09-25T04:60:21Z", "2026-09-25T23:59:60Z",
      "2026-09-25T04:09:21.Z", "2026-09-25T04:09:21.0000000001Z", "2026-09-25T04:09:21,5Z",
      "2026-09-25T04:09:21+0530", "2026-09-25T04:09:21+05", "2026-09-25T04:09:21+24:00",
      "2026-09-25T04:09:21+05:60", "2026-09-25T04:09:21Z ", "2026-09-25T04:09:21ZZ",
      " 2026-09-25T04:09:21Z", "2026-09-25T04:09:21UTC", "2026-09-25T04:09:21+05:30x",
      "0000-01-01T00:00:00Z", "9999-12-31T23:59:59Z", "2262-04-11T23:47:17Z",
      "1677-09-21T00:12:43.145224191Z", "2026-09-25T04:09:21\0Z", "2026-09-25T04:09:2aZ",
  }) do
    local got, why = Time.parse_rfc3339(text)
    assert(got == nil and tostring(why):find("^time: ") ~= nil, ("%q: got %s"):format(text, tostring(got)))
  end
end

--- The nanoseconds `text` names, which must parse.
local function at(text: string): integer
  return (assert(Time.parse_rfc3339(text)))
end

local function test_add_calendar_moves_years_months_then_days()
  local from = at("2024-01-31T10:20:30.5Z")
  local record Case
    duration: Time.Duration
    overflow: string
    want: string
  end
  local cases: {Case} = {
    { duration = { days = 1 }, overflow = "reject", want = "2024-02-01T10:20:30.5Z" },
    { duration = { days = -31 }, overflow = "reject", want = "2023-12-31T10:20:30.5Z" },
    { duration = { months = 2 }, overflow = "reject", want = "2024-03-31T10:20:30.5Z" },
    { duration = { months = 1 }, overflow = "clamp", want = "2024-02-29T10:20:30.5Z" },
    { duration = { years = 1, months = 1 }, overflow = "clamp", want = "2025-02-28T10:20:30.5Z" },
    { duration = { months = -13 }, overflow = "reject", want = "2022-12-31T10:20:30.5Z" },
    -- The month first, then the day: February 29, then March 1.
    { duration = { months = 1, days = 1 }, overflow = "clamp", want = "2024-03-01T10:20:30.5Z" },
    { duration = {}, overflow = "reject", want = "2024-01-31T10:20:30.5Z" },
  }
  for _, case in ipairs(cases) do
    local moved = assert(Time.add_calendar(from, case.duration, nil, { overflow = case.overflow as Time.Overflow })) -- checked: cast_refused
    assert(Time.format_rfc3339(moved) == case.want, Time.format_rfc3339(moved) .. " not " .. case.want)
  end
  local leap_day = at("2024-02-29T00:00:00Z")
  assert(Time.format_rfc3339((assert(Time.add_calendar(leap_day, { years = 4 })))) ==
      "2028-02-29T00:00:00Z")
  local clamped = assert(Time.add_calendar(leap_day, { years = 1 }, nil, { overflow = "clamp" }))
  assert(Time.format_rfc3339(clamped) == "2025-02-28T00:00:00Z")
end

--- The exact part comes last, after the calendar's own, as nanoseconds.
local function test_add_calendar_adds_the_exact_part_last()
  local from = at("2024-01-31T10:00:00Z")
  local moved = assert(Time.add_calendar(from, { months = 1, ns = Clock.minutes(90) }, nil,
    { overflow = "clamp" }))
  assert(Time.format_rfc3339(moved) == "2024-02-29T11:30:00Z", Time.format_rfc3339(moved))
  local back = assert(Time.add_calendar(from, { days = 1, ns = -Clock.hours(25) }))
  assert(Time.format_rfc3339(back) == "2024-01-31T09:00:00Z", Time.format_rfc3339(back))
  assert(assert(Time.add_calendar(from, { ns = 7 })) == from + 7)
  -- The sum is checked against the range, not wrapped.
  local none, why = Time.add_calendar(math.maxinteger - 5, { ns = 6 })
  assert(none == nil and tostring(why):find("outside", 1, true) ~= nil, why)
  none, why = Time.add_calendar(math.mininteger + 5, { ns = -6 })
  assert(none == nil and tostring(why):find("outside", 1, true) ~= nil, why)
  assert(assert(Time.add_calendar(math.maxinteger - 5, { ns = 5 })) == math.maxinteger)
end

--- The calendar part may leave the range on the way when the exact part
--- brings the sum back into it.
local function test_add_calendar_holds_only_the_sum_to_the_range()
  local near_end = math.maxinteger - 86400 * NS + 1
  assert(assert(Time.add_calendar(near_end, { days = 1, ns = -1 })) == math.maxinteger)
  assert(assert(Time.add_calendar(math.mininteger + 86400 * NS - 1, { days = -1, ns = 1 })) == math.mininteger)
  local none, why = Time.add_calendar(near_end, { days = 1 })
  assert(none == nil and tostring(why):find("outside", 1, true) ~= nil, why)
end

local function test_add_calendar_refuses_a_day_its_month_lacks_by_default()
  local none, why = Time.add_calendar(at("2024-01-31T00:00:00Z"), { months = 1 })
  assert(none == nil and tostring(why) == "time: 2024-02 has no day 31; overflow \"clamp\" takes its last", why)
  none, why = Time.add_calendar(at("2024-02-29T00:00:00Z"), { years = 1 }, nil, { overflow = "reject" })
  assert(none == nil and tostring(why):find("2025-02 has no day 29", 1, true) ~= nil, why)
  -- A step past the range on the way is not refused: the result is what counts.
  local back = assert(Time.add_calendar(at("2262-01-01T00:00:00Z"), { years = 10, days = -3652 }))
  assert(Time.format_rfc3339(back) == "2262-01-01T00:00:00Z", Time.format_rfc3339(back))
  none, why = Time.add_calendar(at("2262-01-01T00:00:00Z"), { years = 1 })
  assert(none == nil and tostring(why):find("outside", 1, true) ~= nil, why)
  none, why = Time.add_calendar(at("1678-01-01T00:00:00Z"), { days = -200 })
  assert(none == nil and tostring(why):find("outside", 1, true) ~= nil, why)
  none, why = Time.add_calendar(0, { years = math.maxinteger })
  assert(none == nil and tostring(why):find("years", 1, true) ~= nil, why)
end

--- `between`'s whole months, against what Java's `ChronoUnit.MONTHS.between`
--- returns: the years are their twelves, so a count of months is a
--- duration's years times 12 plus its months.
local function test_between_counts_whole_months()
  local record Case
    from: string
    to: string
    months: integer
  end
  local cases: {Case} = {
    { from = "2024-01-31T00:00:00Z", to = "2024-02-29T00:00:00Z", months = 0 },
    { from = "2024-01-31T00:00:00Z", to = "2024-03-31T00:00:00Z", months = 2 },
    { from = "2024-01-15T12:00:00Z", to = "2024-02-15T11:59:59Z", months = 0 },
    { from = "2024-01-15T12:00:00Z", to = "2024-02-15T12:00:00Z", months = 1 },
    { from = "2000-02-29T00:00:00Z", to = "2026-02-28T00:00:00Z", months = 311 },
    { from = "2024-03-15T00:00:00Z", to = "2024-01-16T00:00:00Z", months = -1 },
    { from = "2024-03-15T00:00:00Z", to = "2024-01-15T00:00:00Z", months = -2 },
    { from = "1969-12-31T23:59:59Z", to = "1970-01-31T23:59:59Z", months = 1 },
    -- Java's own results, where the time of day and a shorter month meet.
    { from = "2024-01-31T12:00:00Z", to = "2024-03-01T06:00:00Z", months = 0 },
    { from = "2000-12-29T23:59:59.999Z", to = "2001-03-01T00:00:00Z", months = 1 },
    { from = "2024-02-29T12:00:00Z", to = "2023-02-28T23:59:59.999Z", months = -11 },
    { from = "2239-04-30T06:00:00Z", to = "2239-02-28T11:02:00Z", months = -1 },
    { from = "1969-05-31T00:00:00Z", to = "1969-02-28T12:00:00Z", months = -2 },
  }
  for _, case in ipairs(cases) do
    local span = assert(Time.between(at(case.from), at(case.to)))
    local got = (span.years or 0) * 12 + (span.months or 0)
    assert(got == case.months, case.from .. " to " .. case.to .. ": " .. tostring(got))
  end
  -- A birthday's years: the whole years of a count that is not negative.
  local age = assert(Time.between(at("1990-06-15T00:00:00Z"), at("2026-06-14T00:00:00Z"))).years
  assert(age == 35, tostring(age))
end

local function test_between_answers_years_months_days_and_the_rest()
  local function span(from: string, to: string, zone?: Time.Zone): string
    return Time.format_duration((assert(Time.between(at(from), at(to), zone))))
  end
  assert(span("2024-01-31T09:00:00Z", "2026-03-15T10:30:00Z") == "2y1mo15d1h30m")
  assert(span("2024-01-31T09:00:00Z", "2024-01-31T09:00:00Z") == "0s")
  assert(span("2024-01-31T09:00:00Z", "2024-01-31T09:00:00.25Z") == "0.25s")
  assert(span("2024-01-15T12:00:00Z", "2024-02-15T11:59:59Z") == "30d23h59m59s")
  -- The days run from the date the months reach, which a short month
  -- clamps: January 31 plus a month is February 29, and March 1 is a day on.
  assert(span("2024-01-31T00:00:00Z", "2024-03-01T00:00:00Z") == "1mo1d")
  -- Every field is at most zero when `to` is earlier.
  assert(span("2026-03-15T10:30:00Z", "2024-01-31T09:00:00Z") == "-2y1mo15d1h30m")
end

--- The duration is what `add_calendar` takes, and clamping the month, as
--- `between` does, gives the moment `between` was asked about.
local function test_between_and_add_calendar_are_inverses()
  local record Pair
    from: string
    to: string
  end
  local pairs_of_times: {Pair} = {
    { from = "2024-01-31T09:00:00Z", to = "2026-03-15T10:30:00Z" },
    { from = "2024-05-31T23:59:59.999999999Z", to = "2024-06-30T00:00:00Z" },
    { from = "2026-03-15T10:30:00Z", to = "2024-01-31T09:00:00Z" },
    { from = "1999-12-31T00:00:00Z", to = "2000-02-29T12:00:00Z" },
    { from = "2020-02-29T00:00:00Z", to = "2021-02-28T00:00:00Z" },
  }
  for _, pair in ipairs(pairs_of_times) do
    local from, to = at(pair.from), at(pair.to)
    local span = assert(Time.between(from, to))
    local back = assert(Time.add_calendar(from, span, nil, { overflow = "clamp" }))
    assert(back == to, ("%s to %s: %s adds to %s"):format(pair.from, pair.to,
      Time.format_duration(span), Time.format_rfc3339(back)))
  end
end

local function test_between_spans_the_whole_range()
  local far = assert(Time.between(math.mininteger, math.maxinteger))
  assert(far.years == 584 and far.months == 6, ("%s %s"):format(tostring(far.years), tostring(far.months)))
end

--- What a malformed RFC 3339 or HTTP text is told, by where it goes wrong.
local function test_a_text_that_stops_says_where_and_what_it_wanted()
  local function why(parse: function(string): (integer) | (nil, Failure), text: string): string
    local got, refusal = parse(text)
    assert(got == nil, text)
    local reason = tostring(refusal)
    assert(reason:sub(1, 6) == "time: ", reason)
    return reason:sub(7)
  end
  local rfc = Time.parse_rfc3339
  assert(why(rfc, "2026-9-25T04:09:21Z") == "month: expected 2 digits at byte 6")
  assert(why(rfc, "2026-09-25 04:09:21Z") == "expected \"T\" between the date and the time at byte 11")
  assert(why(rfc, "2026-09-25T04:09:21") == "expected \"Z\" or an offset at byte 20")
  assert(why(rfc, "2026-09-25T04:09:21+05") == "expected \":\" in the offset at byte 23")
  assert(why(rfc, "2026-09-25T04:09:21.Z") == "fraction at byte 21: expected 1 to 9 digits, not 0")
  assert(why(rfc, "2026-09-25T04:09:21.1234567890Z") == "fraction at byte 21: expected 1 to 9 digits, not 10")
  assert(why(rfc, "2026-09-25T04:09:21Zx") == "unexpected text at byte 21")
  assert(why(rfc, "2026-09-25T04:09:21+24:00") == "the offset's hour 24 is not 0 through 23")
  assert(why(Time.parse_http, "Mox, 26 Jul 1997 05:00:00 GMT") == "expected a day name at byte 1")
  assert(why(Time.parse_http, "Mon, 26 Jul 1997 05:00:00 UTC") == "expected \" GMT\" after the time at byte 26")
  assert(why(Time.parse_http, "Mon, 26 Jul 97 05:00:00 GMT") == "year: expected 4 digits at byte 13")
  assert(why(Time.parse_date, "2026-09-25x") == "unexpected text at byte 11")
end

--- Every failure this module's functions return opens `time: `, once: a
--- moment out of range, a field, a calendar rule, a parser's, a duration's.
local function test_a_returned_failure_names_the_module_once()
  local function named(why: string?, rest: string)
    assert(why ~= nil and why:sub(1, 6) == "time: ", tostring(why))
    local _, count = why:gsub("time: ", "")
    assert(count == 1, why)
    assert(why:find(rest, 1, true) ~= nil, why)
  end
  local ns, why = Time.from_civil(civil(2026, 13, 1))
  assert(ns == nil)
  named(tostring(why), "month 13 is not 1 through 12")
  ns, why = Time.from_civil(civil(2300, 1, 1))
  assert(ns == nil)
  named(tostring(why), "outside 1677-09-21")
  ns, why = Time.add_calendar(0, { months = 1000000 })
  assert(ns == nil)
  named(tostring(why), "months 1000000 is not")
  ns, why = Time.add_calendar(math.maxinteger, { days = 1 })
  assert(ns == nil)
  named(tostring(why), "outside")
  ns, why = Time.parse_rfc3339("2026-09-25T04:09:21")
  assert(ns == nil)
  named(tostring(why), "expected \"Z\" or an offset at byte 20")
  ns, why = Time.parse_rfc3339("2300-01-01T00:00:00Z")
  assert(ns == nil)
  named(tostring(why), "outside")
  local zoned, zoned_why = Time.parse_rfc3339_zoned("2026-09-25T04:09:21Z[Nowhere/Nothing]")
  assert(zoned == nil)
  named(tostring(zoned_why), "suffix at byte 21")
  ns, why = Time.parse_date("2026-02-30")
  assert(ns == nil)
  named(tostring(why), "day 30")
  ns, why = Time.parse_http("Mox, 26 Jul 1997 05:00:00 GMT")
  assert(ns == nil)
  named(tostring(why), "expected a day name at byte 1")
  local duration, duration_why = Time.parse_duration("")
  assert(duration == nil)
  named(tostring(duration_why), "expected a duration")
  duration, duration_why = Time.parse_duration("5 minutes")
  assert(duration == nil)
  named(tostring(duration_why), "at byte 2")
end

local function test_format_date_is_the_utc_date()
  assert(Time.format_date(0) == "1970-01-01")
  assert(Time.format_date(-1) == "1969-12-31")
  assert(Time.format_date(951782400 * NS + 86399 * NS) == "2000-02-29")
  assert(Time.format_date(math.mininteger) == "1677-09-21")
  assert(Time.format_date(math.maxinteger) == "2262-04-11")
end

local function test_parse_date_is_its_midnight()
  assert(assert(Time.parse_date("1970-01-01")) == 0)
  assert(assert(Time.parse_date("2000-02-29")) == 951782400 * NS)
  assert(assert(Time.parse_date("1969-12-31")) == -86400 * NS)
  assert(assert(Time.parse_date("1677-09-22")) == ((math.mininteger // NS) // 86400 + 1) * 86400 * NS)
  assert(assert(Time.parse_date("2262-04-11")) == ((math.maxinteger // NS) // 86400) * 86400 * NS)
end

local function test_parse_date_refuses_what_is_not_a_date()
  for _, text in ipairs({
      "", "2026-09-25T00:00:00Z", "2026-09-25 ", " 2026-09-25", "2026-9-25", "26-09-25",
      "2026/09/25", "2026-02-29", "1900-02-29", "2026-13-01", "2026-00-01", "2026-09-00",
      "2026-09-31", "1677-09-21", "2262-04-12", "0000-01-01", "9999-12-31", "2026-09-2a",
  }) do
    local got, why = Time.parse_date(text)
    assert(got == nil and tostring(why):find("^time: ") ~= nil, ("%q: got %s"):format(text, tostring(got)))
  end
end

local function test_format_http_is_imf_fixdate()
  assert(Time.format_http(784111777 * NS) == "Sun, 06 Nov 1994 08:49:37 GMT")
  assert(Time.format_http(1790313741 * NS + 999999999) == "Fri, 25 Sep 2026 05:22:21 GMT")
  assert(Time.format_http(-1) == "Wed, 31 Dec 1969 23:59:59 GMT")
  assert(Time.format_http(math.maxinteger) == "Fri, 11 Apr 2262 23:47:16 GMT")
end

local function test_parse_http_reads_rfc_9110s_three_forms()
  for _, text in ipairs({
      "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT",
      "Sun Nov  6 08:49:37 1994", "Sun Nov 06 08:49:37 1994",
  }) do
    local got, why = Time.parse_http(text)
    assert(got == 784111777 * NS, ("%s: got %s: %s"):format(text, tostring(got), why))
  end
  assert(assert(Time.parse_http("Fri, 25 Sep 2026 05:22:21 GMT")) == 1790313741 * NS)
  assert(assert(Time.parse_http("Fri Sep 25 05:22:21 2026")) == 1790313741 * NS)
  assert(assert(Time.parse_http("Wednesday, 31-Dec-69 23:59:59 GMT")) == -NS)
  assert(assert(Time.parse_http("Thursday, 01-Jan-70 00:00:00 GMT")) == 0)
end

local function test_parse_http_reads_two_digit_years_as_posix_does()
  local function year(text: string): integer
    return Time.civil((assert(Time.parse_http(text)))).year
  end
  assert(year("Wednesday, 01-Jan-69 00:00:00 GMT") == 1969)
  assert(year("Friday, 31-Dec-99 00:00:00 GMT") == 1999)
  assert(year("Saturday, 01-Jan-00 00:00:00 GMT") == 2000)
  assert(year("Monday, 31-Dec-68 00:00:00 GMT") == 2068)
end

local function test_parse_http_reads_the_date_whatever_its_weekday_name()
  for _, text in ipairs({
      "Mon, 26 Jul 1997 05:00:00 GMT", "Monday, 26-Jul-97 05:00:00 GMT", "Mon Jul 26 05:00:00 1997",
  }) do
    local got, why = Time.parse_http(text)
    assert(got == 869893200 * NS, ("%s: got %s: %s"):format(text, tostring(got), why))
  end
  for _, text in ipairs({
      "Mox, 26 Jul 1997 05:00:00 GMT", "Mon., 26 Jul 1997 05:00:00 GMT",
      "Monday, 26 Jul 1997 05:00:00 GMT", "Mon, 26-Jul-97 05:00:00 GMT",
      "Mond, 26-Jul-97 05:00:00 GMT", "mon Jul 26 05:00:00 1997", "Monday Jul 26 05:00:00 1997",
  }) do
    local got, why = Time.parse_http(text)
    assert(got == nil and tostring(why):find("^time: ") ~= nil, ("%q: got %s"):format(text, tostring(got)))
  end
end

local function test_parse_http_refuses_what_rfc_9110_does_not_say()
  for _, text in ipairs({
      "", "Sun", "Sun,", "Sun, 06 Nov 1994 08:49:37", "Sun, 06 Nov 1994 08:49:37 UTC",
      "Sun, 06 Nov 1994 08:49:37 GMT ", " Sun, 06 Nov 1994 08:49:37 GMT",
      "Sun, 6 Nov 1994 08:49:37 GMT", "Sun, 06 nov 1994 08:49:37 GMT", "sun, 06 Nov 1994 08:49:37 GMT",
      "Sun, 06 Nov 94 08:49:37 GMT", "Sun, 06 Nov 1994 8:49:37 GMT", "Sun, 06-Nov-1994 08:49:37 GMT",
      "Sun,  06 Nov 1994 08:49:37 GMT", "Sun, 06 Nov 1994 08:49:37 +0000",
      "Sun, 06 Nov 1994 24:00:00 GMT", "Sun, 06 Nov 1994 08:60:37 GMT",
      "Sun, 06 Nov 1994 08:49:60 GMT", "Sun, 31 Nov 1994 08:49:37 GMT",
      "Sun, 2026-09-25T04:09:21Z", "2026-09-25T04:09:21Z", "Sunday, 06 Nov 1994 08:49:37 GMT",
      "Sun, 06-Nov-94 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37", "Sunday, 6-Nov-94 08:49:37 GMT",
      "Sundays, 06-Nov-94 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMTx",
      "Sun Nov 6 08:49:37 1994", "Sun Nov  6 08:49:37 94", "Sun Nov  6 08:49:37 1994 ",
      "Sun Nov  6 08:49:37 1994 GMT", "Sun  Nov 6 08:49:37 1994", "Sun Nov  x 08:49:37 1994",
      "Tue, 21 Sep 1677 00:12:43 GMT", "Sat, 12 Apr 2262 00:00:00 GMT",
      "Sat, 01 Jan 0000 00:00:00 GMT",
  }) do
    local got, why = Time.parse_http(text)
    assert(got == nil and tostring(why):find("^time: ") ~= nil, ("%q: got %s"):format(text, tostring(got)))
  end
end

local function test_parse_http_reaches_the_ranges_edges()
  assert(assert(Time.parse_http("Fri, 11 Apr 2262 23:47:16 GMT")) == math.maxinteger - math.maxinteger % NS)
  assert(assert(Time.parse_http("Tue, 21 Sep 1677 00:12:44 GMT")) == (math.mininteger // NS + 1) * NS)
end

--- Benches. RFC 3339 and HTTP dates, written and parsed, and civil fields in a named zone.
local function bench_format_rfc3339(b: Bench.B)
  local now = Clock.now_ns()
  for _ = 1, b.n do
    local _ = Time.format_rfc3339(now)
  end
end

local function bench_parse_rfc3339(b: Bench.B)
  local stamp = Time.format_rfc3339(Clock.now_ns())
  for _ = 1, b.n do
    local _ = Time.parse_rfc3339(stamp)!
  end
end

local function bench_format_http(b: Bench.B)
  local now = Clock.now_ns()
  for _ = 1, b.n do
    local _ = Time.format_http(now)
  end
end

local function bench_parse_http(b: Bench.B)
  local http = Time.format_http(Clock.now_ns())
  for _ = 1, b.n do
    local _ = Time.parse_http(http)!
  end
end

local function bench_civil_in_zone(b: Bench.B)
  local now, zone = Clock.now_ns(), Time.zone("America/Los_Angeles")!
  b.reset()
  for _ = 1, b.n do
    local _ = Time.civil(now, zone)
  end
end
