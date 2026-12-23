--- `cosmic time`: the clock and the calendar the same on every host, for
--- the ten-second question ("what is this timestamp in Tokyo?", "how many
--- days from then to now?") that GNU and BSD `date` settle in different
--- dialects. Zones come from the tz database the binary carries and the
--- arithmetic from [`cosmic.time`], so a command means one thing on Linux,
--- macOS and Windows; only the default zone (the host's own, which
--- `TZ` and /etc/localtime name) is the host's.
---
--- Like `cosmic json` it prints no summary: its standard output is
--- data for a pipe or a `$(...)`, and complaints go to standard error.
--- Its exit status is the verdict: 0 done, 1 an `add` whose result does
--- not exist (the day its month lacks, a moment outside what the calendar
--- holds, a result in a gap a zone skipped, under `--disambiguate
--- reject`), 2 a command line, a time, a duration or a zone it cannot
--- read, 5 a failed write. So a local time a zone skipped or repeated that the user typed,
--- read under `reject`, is bad input (2), while one an `add` lands in is
--- a result that does not exist (1). cmd/cosmic/dispatch.tl's `bare` names
--- the verb.
---
--- Local times a zone skips or repeats: `YYYY-MM-DDTHH:MM[:SS]` read in a
--- zone that had no such time (a spring-forward gap) or two (a fall-back
--- overlap) is resolved by `--disambiguate`, "compatible" by default: a
--- time in a gap lands after the gap (02:30 in a gap from 02:00 to 03:00
--- is 03:30, the offset before the change applied), and a time in an
--- overlap is the earlier of its two moments. "earlier" and "later" take
--- the moment before or after in both cases; "reject" refuses it.
---
--- `--json` prints one object. `now`, `convert` and `add` print the moment:
--- `epoch` (whole seconds, floored), `rfc3339`, `zone` (the IANA name,
--- "UTC", or an offset like "+05:30"), `offset` (seconds east of UTC),
--- `abbreviation`, `dst`, and the civil fields `year`, `month`, `day`,
--- `hour`, `minute`, `second`, `nanosecond`, `weekday` (1 Monday) and
--- `yday`. `between` prints `unit` ("days", "months", "seconds" or
--- "duration"), `value` (a number, or the duration text) and the moments
--- `from` and `to` as above.
---
--- `between` counts calendar days and months on the calendar of `--zone`,
--- else of the first time's own zone (else the host's); `--seconds` is
--- elapsed time and ignores the calendar. Its default duration reads
--- months as `--clamp` does (a day the month lacks is its last), so
--- feeding it back to `add` may need `--clamp`.
---
--- `add` moves years and months first, keeping the day of the month and
--- the local time of day, then days along the calendar, then the exact
--- hours, minutes and seconds. A month with no such day (January 31 plus
--- 1mo) is refused, [`cosmic.time`]'s rule; `--clamp` takes the month's last
--- day instead (February 28 or 29). A date plus years, months and days
--- alone prints as a date unless `--format` or `--json` is given; hours, minutes or
--- seconds make it a time.
---
--- `now` is the clock in whole seconds wherever a time is read.

local Verb = require("cmd.cosmic.help.time")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic time` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- A moment the verb read: its epoch and the zone the text named, none for
  --- an epoch or a date, which name an instant and no zone.
  record Moment
    ns: integer
    zone?: Time.Zone
  end
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- The wall clock, in nanoseconds since 1970.
    now: function(): integer
    --- The host's zone, or nil and a Failure.
    local_zone: function(): (Time.Zone) | (nil, Failure)
  end
end

local NS <const> = 1000000000

--- How many words each subcommand takes after its name.
local arity: {string:integer} = { now = 0, convert = 1, between = 2, add = 2 }

--- A moment in one zone, ready to print.
local record Seen
  ns: integer
  zone: Time.Zone
end

--- The record `--json` prints for a moment: its epoch, RFC 3339 text, zone,
--- offset and civil fields.
local function record_of(seen: Seen): {string: Json.Value}
  local c = Time.civil(seen.ns, seen.zone)
  local out: mut {string: Json.Value} = {
    epoch = seen.ns // NS,
    rfc3339 = Time.format_rfc3339(seen.ns, seen.zone),
    offset = c.offset,
    abbreviation = c.abbreviation,
    dst = c.dst,
    year = c.year, month = c.month, day = c.day,
    hour = c.hour, minute = c.minute, second = c.second, nanosecond = c.ns,
    weekday = c.weekday, yday = c.yday,
  }
  local zone = if seen.zone.name == "Etc/UTC" then "UTC" else seen.zone.name end
  if zone ~= nil then out["zone"] = zone end
  return out
end

--- `ns` as seconds since 1970, with a fraction when it has one, signed as
--- `@` reads it back.
local function epoch_text(ns: integer): string
  local s, n = ns // NS, ns % NS
  local negative = ns < 0
  local whole, fraction = s, n
  if negative then
    if n > 0 then whole, fraction = -(s + 1), NS - n else whole = -s end
  end
  local text = ("%d"):format(whole)
  if fraction > 0 then
    text = text .. "." .. Time.fraction_text(fraction)
  end
  return (if negative then "-" else "" end) .. text
end

--- A date with no time of day.
local DATE <const> = "^%d%d%d%d%-%d%d%-%d%d$"

--- What the text of a time may spell.
local INPUT_FORMS <const> = "expected RFC 3339 (2026-09-25T04:09:21Z), a date (2026-09-25), " ..
  "a local time (2026-09-25T04:09[:21]), @<epoch seconds> or now"

--- A failure of [`cosmic.time`] less its leading "time: ": the verb's
--- complaint opens `cosmic: time: ` already.
local function plain(why: string): string
  return (why:gsub("^time: ", ""))
end

--- [`verb.parse_input`] less the forms' names in its failures.
local function read_input(text: string, zone: Time.Zone?,
                          how: Time.Disambiguation): verb.Moment?, string
  if text:sub(1, 1) == "@" then
    local sign, whole, dot, frac = text:match("^@([+-]?)(%d+)(%.?)(%d*)$")
    if whole == nil or frac == nil or #whole > 10 or #frac > 9 or (dot == "." and frac == "") then
      return nil, "@ and seconds since 1970, as @1700000000 or @-1.5, at most 10 digits " ..
        "(the calendar ends in 2262) and 9 of fraction"
    end
    local s = assert(math.tointeger(tonumber(whole)), "at most ten digits spell an integer")
    local n = if frac == "" then 0 else assert(Time.fraction_ns(frac), "one to nine digits") end
    if sign == "-" then
      s = -s
      if n > 0 then s, n = s - 1, NS - n end
    end
    local ns, why = Time.instant(s, n)
    if ns == nil then return nil, plain(tostring(why)) end
    return { ns = ns }, ""
  end
  if text:match(DATE) then
    local ns, why = Time.parse_date(text, zone)
    if ns == nil then return nil, plain(tostring(why)) end
    return { ns = ns }, ""
  end
  local year, month, day, hour, minute, tail = text:match(
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt](%d%d):(%d%d)(.*)$")
  if tail ~= nil and (tail == "" or tail:match("^:%d%d$") ~= nil or tail:match("^:%d%d%.%d+$") ~= nil) then
    local c: Time.CivilFields = { -- checked: literal_shape
      year = math.tointeger(tonumber(year))!, month = math.tointeger(tonumber(month))!,
      day = math.tointeger(tonumber(day))!, hour = math.tointeger(tonumber(hour))!,
      minute = math.tointeger(tonumber(minute))!, second = 0, ns = 0,
    }
    if tail ~= "" then
      c.second = assert(math.tointeger(tonumber(tail:sub(2, 3))), "a tail of seconds starts with two digits")
      if c.second == 60 then
        return nil, "second 60 is not 0 through 59: cosmic time has no leap seconds"
      end
      if #tail > 3 then
        local digits = #tail - 4
        if digits > 9 then
          return nil, ("fraction: expected 1 to 9 digits, not %d"):format(digits)
        end
        c.ns = assert(Time.fraction_ns(tail:sub(5)), "one to nine digits")
      end
    end
    local ns, from_why = Time.from_civil(c, zone, { disambiguation = how })
    if ns == nil then return nil, plain(tostring(from_why)) end
    return { ns = ns }, ""
  end
  -- Seconds are optional as in the local form: `T12:00Z` is `T12:00:00Z`.
  local zoned: Time.Zoned?
  local why = ""
  local minutes, rest = text:match("^(%d%d%d%d%-%d%d%-%d%d[Tt]%d%d:%d%d)([Zz+%-].*)$")
  if minutes ~= nil and rest ~= nil then
    local read, refusal = Time.parse_rfc3339_zoned(minutes .. ":00" .. rest)
    zoned = read
    if read == nil then
      -- The text parsed had ":00" at bytes 17 to 19: a byte past them is 3 earlier in the user's.
      why = tostring(refusal):gsub("byte (%d+)", function(n: string): string
        local at = math.tointeger(n) or 0
        return "byte " .. tostring((if at >= 17 then at - 3 else at end))
      end)
    end
  else
    local read, refusal = Time.parse_rfc3339_zoned(text)
    zoned = read
    if read == nil then why = tostring(refusal) end
  end
  if zoned == nil then return nil, plain(why) end
  return { ns = zoned.ns, zone = zoned.zone }, ""
end

--- The moment a user's text names, in whichever form they wrote it, or
--- nil and why: RFC 3339 as [`Time.parse_rfc3339_zoned`] reads it, whose
--- zone is the suffix's, or else the text's own offset (`Z` is UTC); a
--- date `2026-09-25`, its first moment on the calendar of `zone` (UTC's
--- when nil), as [`Time.parse_date`] has it; a local time
--- `2026-09-25T04:09` or `2026-09-25T04:09:21.5`, without `Z` or an
--- offset, on the calendar of `zone`, resolved as `how` says
--- ("compatible" when absent, as a wall clock would: a time in a gap
--- lands after the gap, and a time passed twice is the earlier); and `@`
--- and seconds since 1970, an integer with an optional sign and
--- fraction, `@1700000000`, `@-1.5`. Seconds are optional in the clock
--- of RFC 3339 text as in local text (`2026-09-25T04:09Z`), and a failure
--- names the forms, then the fault; one of a time only "reject" refuses
--- is the fault alone. The zone returned is nil for the
--- last three, which name none. `now`, which the forms name too, is the
--- verb's to read: it needs a clock. Any text gives a moment or a failure.
--- Raises for a `zone` no function of [`cosmic.time`] made.
function verb.parse_input(text: string, zone?: Time.Zone, how?: Time.Disambiguation): verb.Moment?, string
  local zoned, why = read_input(text, zone, how or "compatible")
  if zoned == nil then
    -- A time that only "reject" refuses is written right: the zone's clocks skipped it or passed it twice.
    if how == "reject" then
      local written, _ = read_input(text, zone, "compatible")
      if written ~= nil then return nil, why end
    end
    return nil, INPUT_FORMS .. ": " .. why
  end
  return zoned, ""
end

--- Whether `text` is a date or a local time, which [`verb.parse_input`] reads on a zone's calendar.
local function is_local(text: string): boolean
  return text:find("^%d%d%d%d%-%d%d%-%d%d[^Zz+%-]*$") ~= nil
end

--- Whether `text` is RFC 3339 text, which names its own zone or offset.
local function is_zoned(text: string): boolean
  return text:find("^%d%d%d%d%-%d%d%-%d%d.*[Zz+%-]") ~= nil
end

--- The whole days from the epoch to the local date `ns` falls on in `zone`.
local function local_day(ns: integer, zone: Time.Zone): integer
  return (ns // NS + Time.civil(ns, zone).offset) // 86400
end

--- `seen` in the format the command line named.
local function shown(seen: Seen, format: string, digits?: integer): string
  if format == "epoch" then return epoch_text(seen.ns) end
  if format == "date" then return Time.format_date(seen.ns, seen.zone) end
  if format == "http" then return Time.format_http(seen.ns) end
  return Time.format_rfc3339(seen.ns, seen.zone, { digits = digits })
end

--- The process's own streams, clock and zone.
local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  now = Clock.now_ns,
  local_zone = function(): (Time.Zone) | (nil, Failure)
    return Time.local_zone()
  end,
}

--- Runs the subcommand Flags.dispatch read (`read`), writing to `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("time", to.err)
  local refuser = Flags.refuser(Verb, "cosmic time", complain)
  local sub = assert(read.path[1], "time runs a subcommand")
  local function refuse(line: string): integer return refuser(line, sub) end
  local parsed = read.line
  local words_taken = assert(arity[sub], "arity names every subcommand of cmd.cosmic.help.time")
  if #parsed.words ~= words_taken then
    return refuse(("%s takes %d word%s, not %d"):format(sub, words_taken,
      if words_taken == 1 then "" else "s" end, #parsed.words))
  end
  local as_json = parsed.set["--json"] == true
  local format = parsed.values["--format"] or "rfc3339"
  if as_json and parsed.all["--format"] ~= nil then
    return refuse("--json prints a record, which --format does not shape")
  end
  local how = parsed.values["--disambiguate"] or "compatible"
  local choices: {string:Time.Disambiguation} = {
    reject = "reject", earlier = "earlier", later = "later", compatible = "compatible",
  }
  -- The option's choices, which Flags.parse holds it to, are these four.
  local disambiguation = assert(choices[how], "--disambiguate takes only its choices")

  -- The host's zone once asked for, which is asked for once.
  local host: mut {Time.Zone} = {}
  local function local_zone(): Time.Zone?
    if host[1] == nil then
      local zone, why = to.local_zone()
      if zone == nil then
        complain("the host's time zone: " .. plain(tostring(why)) .. "; name one with --zone or --local-zone")
        return nil
      end
      host[1] = zone
    end
    return host[1]
  end
  --- The zone an option names, and when it is not given the host's, or UTC
  --- where not `needed`, when no zone changes the answer: a host whose zone
  --- cannot be read is then answered all the same. Nil after a complaint.
  local function zone_of(name: string, needed: boolean): Time.Zone?
    local text = parsed.values[name]
    if text == nil then return if needed then local_zone() else Time.UTC end end
    if text == "" then
      complain(name .. ": the zone name is empty")
      return nil
    end
    local zone, why = Time.zone(text)
    if zone == nil then
      complain(name .. ": " .. plain(tostring(why)))
      return nil
    end
    return zone
  end
  local function written(text: string): integer
    return bare.written(complain, to.out(text))
  end
  local function print_seen(seen: Seen, digits?: integer): integer
    if as_json then
      local encoded, why = Json.encode(record_of(seen), { layout = "expanded" })
      if encoded == nil then
        complain(tostring(why))
        return bare.refused
      end
      return written(encoded .. "\n")
    end
    return written(shown(seen, format, digits) .. "\n")
  end
  -- Whether what is printed of a moment depends on its zone.
  local prints_zone = as_json or format == "rfc3339" or format == "date"
  -- The clock in whole seconds, read once, so that two `now` on a line are one moment.
  local clock: mut {integer} = {}
  local function now_ns(): integer
    local read_at = clock[1]
    if read_at == nil then
      local ns = to.now()
      read_at = ns - ns % NS
      clock[1] = read_at
    end
    return read_at
  end
  --- What a time argument names: nil after a complaint.
  local function read_time(text: string, zone: Time.Zone): verb.Moment?
    if text == "now" then return { ns = now_ns() } end
    local zoned, why = verb.parse_input(text, zone, disambiguation)
    if zoned == nil then
      complain(("%q: %s"):format(text, why))
      return nil
    end
    return zoned
  end

  if sub == "now" then
    local zone = zone_of("--zone", prints_zone)
    if zone == nil then return bare.refused end
    return print_seen({ ns = now_ns(), zone = zone }, 0)
  end

  if sub == "convert" then
    local convert_word = assert(parsed.words[1], "convert takes one word, which the arity check holds it to")
    local from = zone_of("--local-zone", is_local(convert_word))
    if from == nil then return bare.refused end
    local zoned = read_time(convert_word, from)
    if zoned == nil then return bare.refused end
    local target = zone_of("--zone", prints_zone)
    if target == nil then return bare.refused end
    return print_seen({ ns = zoned.ns, zone = target })
  end

  -- The calendar the arithmetic runs on: --zone, else the first time's
  -- own zone, else the host's.
  local first_word = assert(parsed.words[1], "between and add take two words, which the arity check holds them to")
  local second_word = assert(parsed.words[2], "between and add take two words, which the arity check holds them to")
  -- A date plus years, months and days is a date, whatever a zone's clocks skip on the way: counted in UTC, which
  -- skips nothing. A line that asks for more than the date gets the moment.
  local dates = sub == "add" and not as_json and (parsed.values["--format"] or "date") == "date" and
    first_word:match(DATE) ~= nil and second_word:gsub("mo", ""):find("[hms]") == nil
  -- Two moments, and the seconds between them or added to one, are the same on every calendar.
  local moments = not as_json and not is_local(first_word)
  if sub == "add" then
    moments = moments and not prints_zone and second_word:find("[dy]") == nil and second_word:find("mo", 1, true) == nil
  else
    moments = moments and not is_local(second_word) and parsed.set["--seconds"] == true
  end
  local fallback = zone_of("--zone", not dates and not moments and not is_zoned(first_word))
  if fallback == nil then return bare.refused end
  local first = read_time(first_word, fallback)
  if first == nil then return bare.refused end
  local calendar = parsed.values["--zone"] ~= nil and fallback or first.zone or fallback -- checked: and_ternary

  if sub == "add" then
    local duration, why = Time.parse_duration(second_word)
    if duration == nil then
      complain(("%q: %s"):format(second_word, plain(tostring(why))))
      return bare.refused
    end
    local start, along = first.ns, calendar
    if dates then
      local date, date_why = Time.parse_date(first_word, Time.UTC)
      if date == nil then
        complain(("%q: %s"):format(first_word, plain(tostring(date_why))))
        return bare.refused
      end
      start, along, format = date, Time.UTC, "date"
    end
    local moved, moved_why = Time.add_calendar(start, duration, along, {
      overflow = if parsed.set["--clamp"] == true then "clamp" else "reject" end, disambiguation = disambiguation,
    })
    if moved == nil then
      complain((plain(tostring(moved_why)):gsub('overflow "clamp" takes its last', "--clamp takes its last")))
      return bare.failed
    end
    return print_seen({ ns = moved, zone = along })
  end

  local second = read_time(second_word, calendar)
  if second == nil then return bare.refused end
  local modes: mut {string} = {}
  for _, name in ipairs({ "--days", "--months", "--seconds" }) do
    if parsed.set[name] == true then modes[#modes + 1] = name end
  end
  if #modes > 1 then
    return refuse("name one of " .. table.concat(modes, " and ") .. ", not both")
  end
  local unit = #modes == 1 and modes[1]:sub(3) or "duration" -- checked: and_ternary
  local value: integer | string
  if unit == "days" then
    value = local_day(second.ns, calendar) - local_day(first.ns, calendar)
  elseif unit == "seconds" then
    local whole = second.ns // NS - first.ns // NS
    local fraction = second.ns % NS - first.ns % NS
    if whole > 0 and fraction < 0 then
      whole = whole - 1
    elseif whole < 0 and fraction > 0 then
      whole = whole + 1
    end
    value = whole
  else
    local span = Time.between(first.ns, second.ns, calendar)
    value = if unit == "months" then (span.years or 0) * 12 + (span.months or 0) else Time.format_duration(span) end
  end
  if as_json then
    local encoded, why = Json.encode({
      unit = unit, value = value,
      from = record_of({ ns = first.ns, zone = calendar }),
      to = record_of({ ns = second.ns, zone = calendar }),
    }, { layout = "expanded" })
    if encoded == nil then
      complain(tostring(why))
      return bare.refused
    end
    return written(encoded .. "\n")
  end
  return written(tostring(value) .. "\n")
end

--- `cosmic time [subcommand] ...`: prints what it is asked and returns the
--- exit code: 0 done, 1 an `add` with no result, 2 a command line or an input it
--- cannot read, 5 a failed write.
--- @param argv the command line, `time` at slot 1
--- @param io where the text is written and the clock read; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("time", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `time` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads the clock and
--- the zones the binary carries, never the tree: never stale-checked.
verb.spec = {
  name = "time",
  guide = "more quick tools",
  tests = { "cmd.cosmic.time_test", "cmd.cosmic.time_tool_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`time` prints its answer and nothing after; it exits 0 when it did, 1 when an `add` has no result, 2 when it refuses its command line, a time, a duration or a zone, 5 when a write fails.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/time_test.tl)",
}

return verb
