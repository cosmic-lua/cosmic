--- Fuzz properties for [`cosmic.time`]'s TZif reader (RFC 8536), which
--- reads files from the host and from wherever a caller's bytes came
--- from: `zone_from_tzif` is total -- whatever bytes it is handed, it
--- returns a zone or a failure and never raises, and a zone it returns
--- names every moment without raising -- and a file written from drawn
--- transitions and types reads back as what was drawn. Inputs are
--- mutations of the zones the binary carries, of files written here,
--- and arbitrary bytes. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs
--- (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Store = require("cosmic.store")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")

local NS <const> = 1000000000

--- Real zones to mutate, chosen for what their files hold: a footer
--- with rules, one without, a half-hour change, a skipped day, negative
--- daylight saving time, a two-hour change, and no transitions at all.
local CARRIED <const> = { "America/New_York", "Asia/Kolkata", "Australia/Lord_Howe", "Pacific/Apia",
  "Europe/Dublin", "Antarctica/Troll", "UTC", "America/Sao_Paulo", "Pacific/Chatham" }

local samples: mut {string} = {}
for _, name in ipairs(CARRIED) do
  local appended = assert(Store.zoneinfo(name))
  samples[#samples + 1] = appended
end

--- Moments every zone read is asked about: the range's ends, the epoch,
--- around 32-bit time's end, and now-ish.
local PROBES <const> = { math.mininteger, math.maxinteger, 0, -1, 2147483647 * NS,
  2147483648 * NS, 1790309361 * NS, -2208988800 * NS, 4107542400 * NS }

--- Footers a written file may carry.
local FOOTERS <const> = { "", "UTC0", "EST5EDT,M3.2.0,M11.1.0", "<+0330>-3:30",
  "AEST-10AEDT,M10.1.0,M4.1.0/3", "EST5EDT4,0/0,J365/25", "<-03>3<-02>,M3.5.0/-2,M10.5.0/-1" }

local ABBREVIATIONS <const> = { "UTC", "EST", "EDT", "+0530", "-00", "LMT", "CEST" }

--- One local time type: an offset east of UTC, whether it is daylight
--- saving time, and its abbreviation.
local record Type
  offset: integer
  dst: boolean
  abbreviation: string
end

--- What a written file should say: its bytes, and the transitions and
--- types drawn for it.
local record Drawn
  bytes: string
  times: {integer}
  indices: {integer}
  types: {Type}
end

--- A TZif file as zic writes one: for version 2 and later, a version 1
--- block standing for nothing (a reader of the 64-bit block skips it),
--- then the 64-bit block and the footer.
local function write(version: string, times: {integer}, indices: {integer}, types: {Type},
                     footer: string): string
  local chars: mut {string} = {}
  local at: mut {string:integer} = {}
  local length = 0
  for _, t in ipairs(types) do
    if at[t.abbreviation] == nil then
      at[t.abbreviation] = length
      chars[#chars + 1] = t.abbreviation .. "\0"
      length = length + #t.abbreviation + 1
    end
  end
  local function block(wide: boolean, count: integer): string
    local parts = { "TZif", version, ("\0"):rep(15),
      string.pack(">I4I4I4I4I4I4", 0, 0, 0, count, #types, length) }
    for i = 1, count do
      parts[#parts + 1] = string.pack(if wide then ">i8" else ">i4" end, times[i])
    end
    -- `draw` appends to `times` and `indices` together, and `count` is
    -- at most `#times`.
    for i = 1, count do
      parts[#parts + 1] = string.char(Array.at(indices, i) - 1)
    end
    for _, t in ipairs(types) do
      local start = assert(at[t.abbreviation], "the first loop gave every abbreviation a start")
      parts[#parts + 1] = string.pack(">i4BB", t.offset, if t.dst then 1 else 0 end, start)
    end
    parts[#parts + 1] = table.concat(chars)
    return table.concat(parts)
  end
  if version == "\0" then return block(false, #times) end
  return block(false, 0) .. block(true, #times) .. "\n" .. footer .. "\n"
end

--- Transitions and types drawn into a file: each collection one
--- element at a time, so shrinking can cut any of them.
local function draw(src: Fuzz.Source): Drawn
  local version = Fuzz.pick(src, { "\0", "2", "3", "4" })
  local types: mut {Type} = {}
  repeat
    types[#types + 1] = {
      offset = if src:int(0, 1) == 0 then src:int(-56, 56) * 900 else src:int(-89999, 93599) end,
      dst = src:int(0, 1) == 1,
      abbreviation = Fuzz.pick(src, ABBREVIATIONS),
    }
  until not Fuzz.more(src, #types, 6)
  local times: mut {integer} = {}
  local indices: mut {integer} = {}
  -- 32-bit times for a version 1 file, and any for later ones.
  local wide = version ~= "\0"
  local t = if wide then src:int(-(1 << 40), 1 << 34) else src:int(-(1 << 31), 0) end
  while Fuzz.more(src, #times, 12) do
    t = t + src:int(1, if wide then 1 << 30 else 1 << 26 end)
    if not wide and t > (1 << 31) - 1 then break end
    times[#times + 1] = t
    indices[#indices + 1] = src:int(1, #types)
  end
  local footer = if version ~= "\0" then Fuzz.pick(src, FOOTERS) else "" end
  return { bytes = write(version, times, indices, types, footer), times = times, indices = indices,
    types = types }
end

--- A file of many local time types over many bytes of abbreviations,
--- with its NULs few and far along: the shape that makes a reader
--- searching from each type to the end take time quadratic in its
--- length.
local function crowded(src: Fuzz.Source): string
  local count = src:int(1, 40000)
  local chars = count * src:int(1, 6)
  local index = src:int(0, 255)
  local abbreviations = ("A"):rep(chars)
  local nul = src:int(1, chars)
  abbreviations = abbreviations:sub(1, nul - 1) .. "\0" .. abbreviations:sub(nul + 1)
  return table.concat({ "TZif", "\0", ("\0"):rep(15),
    string.pack(">I4I4I4I4I4I4", 0, 0, 0, 0, count, chars),
    string.pack(">i4BB", 0, 0, math.min(index, chars - 1)):rep(count), abbreviations })
end

--- What a linear read of the largest file `crowded` draws, 40000
--- types, costs on this host: ten times the least of three reads of a
--- tenth of it, 4000 types each naming a one-letter abbreviation, so a
--- cost that grows faster than the length, which the reference would
--- share, still leaves it short of the largest drawn read. Taken the
--- first time a read is slow enough to ask.
local reference_ns: integer? = nil
local function reference(): integer
  if reference_ns == nil then
    local count = 4000
    local data = table.concat({ "TZif", "\0", ("\0"):rep(15),
      string.pack(">I4I4I4I4I4I4", 0, 0, 0, 0, count, count * 6),
      string.pack(">i4BB", 0, 0, 0):rep(count), "A\0", ("A"):rep(count * 6 - 2) })
    local least = math.maxinteger
    for _ = 1, 3 do
      local started = Clock.monotonic_ns()
      local _, _ = pcall(function()
        local _, _ = Time.zone_from_tzif(data, "Fuzz/Zone")
      end)
      least = math.min(least, Clock.monotonic_ns() - started)
    end
    reference_ns = 10 * least
  end
  return assert(reference_ns)
end

--- Whatever `data` is, reading it and asking the zone about moments
--- raises nothing, and a refusal says why. That a read is linear in
--- the length is cosmic/time_zone_test.tl's to hold, by a ratio; here
--- the bound is against a blowup: a read past a second must also be
--- past twenty times a linear read of the largest drawn file on this
--- host ([`reference`]), so a slow host (the checked core, a loaded one) does not fail
--- it.
local function total(data: string): boolean, string
  local started = Clock.monotonic_ns()
  local zone: Time.Zone?
  local why = ""
  local ok, raised = pcall(function()
    local read, refusal = Time.zone_from_tzif(data, "Fuzz/Zone")
    zone = read
    if read == nil then why = tostring(refusal) end
  end)
  local elapsed = Clock.monotonic_ns() - started
  if elapsed > NS and elapsed > 20 * reference() then
    return false, ("reading %d bytes took %d ms, a linear read of the largest %d ms"):format(
      #data, elapsed // 1000000, reference() // 1000000)
  end
  if #data > 100000 then Fuzz.label("large") end
  if not ok then return false, "zone_from_tzif raised: " .. tostring(raised) end
  if zone == nil then
    Fuzz.label("refused")
    if why:find("^time: ") == nil then return false, "refused without a reason: " .. why end
    return true, ""
  end
  Fuzz.label("read")
  for _, ns in ipairs(PROBES) do
    local civil_ok, c = pcall(Time.civil, ns, zone)
    if not civil_ok then return false, ("civil(%d) raised: %s"):format(ns, tostring(c)) end
    if c.offset < -89999 or c.offset > 93599 then
      return false, ("civil(%d) has offset %d"):format(ns, c.offset)
    end
    local back: integer?
    local from_ok, from_raised = pcall(function()
      local read, _ = Time.from_civil(c, zone)
      back = read
    end)
    if not from_ok then
      return false, ("from_civil of civil(%d) raised: %s"):format(ns, tostring(from_raised))
    end
    if back == ns then Fuzz.label("round trip") end
    local format_ok, text = pcall(Time.format_rfc3339, ns, zone, { zone_name = true })
    if not format_ok then return false, ("format_rfc3339(%d) raised: %s"):format(ns, text) end
  end
  return true, ""
end

local function fuzz_reading_tzif_is_total(): Fuzz.Target
  return Fuzz.target({
    name = "tzif read total",
    gen = function(src: Fuzz.Source): string
      local kind = src:int(0, 7)
      if kind == 0 then return Fuzz.bytes(src, 80) end
      if kind == 7 then return crowded(src) end
      if kind == 1 then return Fuzz.mutate(src, draw(src).bytes, 6) end
      return Fuzz.mutate(src, Fuzz.pick(src, samples), 6)
    end,
    check = total,
    requires = { "read", "refused", "round trip", "large" },
  })
end

--- A file written from drawn transitions reads back as drawn: type 0
--- before the first transition, and each transition's type from it on,
--- with every local time it names read back as the moment it came from.
local function reads_back(input: string): boolean, string
  local bytes, times_text, types_text = string.unpack("<s4s4s4", input)
  local zone, why = Time.zone_from_tzif(bytes, "Fuzz/Zone")
  if zone == nil then return false, "a written file was refused: " .. tostring(why) end
  Fuzz.label("read")
  local types: mut {Type} = {}
  for offset, dst, abbreviation in types_text:gmatch("(%S+) (%S+) (%S+)\n") do
    -- `gen` below wrote the offset with `%d`.
    types[#types + 1] = { offset = assert(math.tointeger(offset), "an offset is an integer"),
      dst = dst == "true", abbreviation = abbreviation }
  end
  local function holds(ns: integer, t: Type): string?
    local c = Time.civil(ns, zone)
    if c.offset ~= t.offset or c.dst ~= t.dst or c.abbreviation ~= t.abbreviation then
      return ("at %d: %d %s %s, want %d %s %s"):format(ns, c.offset, tostring(c.dst),
        c.abbreviation, t.offset, tostring(t.dst), t.abbreviation)
    end
    local back, back_why = Time.from_civil(c, zone)
    if back ~= ns then
      return ("at %d: %s read back as %s: %s"):format(ns, Time.format_rfc3339(ns, zone),
        tostring(back), back_why)
    end
    return nil
  end
  local first = true
  for s, index in times_text:gmatch("(%S+) (%S+)\n") do
    -- `gen` below wrote both with `%d`.
    local seconds = assert(math.tointeger(s), "a transition time is an integer")
    local i = assert(math.tointeger(index), "a type index is an integer")
    -- Only moments an integer of nanoseconds holds can be asked about.
    if seconds > math.mininteger // NS + 1 and seconds < math.maxinteger // NS then
      if first then
        local wrong = holds((seconds - 1) * NS, Array.at(types, 1))
        if wrong ~= nil then return false, "before the first transition, " .. wrong end
      end
      local wrong = holds(seconds * NS, Array.at(types, i))
      if wrong ~= nil then return false, wrong end
      Fuzz.label("transition")
    end
    first = false
  end
  return true, ""
end

local function fuzz_a_written_file_reads_back_as_drawn(): Fuzz.Target
  return Fuzz.target({
    name = "tzif reads back",
    gen = function(src: Fuzz.Source): string
      local drawn = draw(src)
      local times: mut {string} = {}
      for i, t in ipairs(drawn.times) do
        times[i] = ("%d %d\n"):format(t, Array.at(drawn.indices, i))
      end
      local types: mut {string} = {}
      for i, t in ipairs(drawn.types) do
        types[i] = ("%d %s %s\n"):format(t.offset, tostring(t.dst), t.abbreviation)
      end
      return string.pack("<s4s4s4", drawn.bytes, table.concat(times), table.concat(types))
    end,
    check = reads_back,
    requires = { "read", "transition" },
  })
end
