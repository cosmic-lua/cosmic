--- `cosmic rand`: a UUID, a token, a number or a shuffled list, for the
--- ten-second question ("give me an id", "pick one of these") that a
--- script costs more than.
---
--- WHERE THE BYTES COME FROM. Everything secret-grade -- `uuid`, `token`,
--- and `int`, `pick` and `shuffle` without `--seed` -- is drawn from the
--- operating system's entropy source, [`Rand.entropy`], and from nothing else: `fetch` below is the one
--- read of it, through `secret`, and no seeded generator is ever reached
--- from those paths. `--seed <n>` is the other road and the only
--- one to [`Rand.new`], a replayable xoshiro256** that is not secret: it
--- exists so a test or a script can name its chance, and its output must
--- never be used as a key, token or nonce. `--seed` is refused with
--- `uuid` and `token`, which have no use for it.
---
--- Like `cosmic json` it prints no summary: its standard output is
--- data for a pipe. Exit 0 is ok, 2 a command line it refuses, 5 a file it
--- cannot read, a request it cannot meet, a failed write to standard
--- output or the operating system's entropy source failing. Complaints go to standard
--- error as `cosmic: rand: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- UUIDs. Version 4 is 122 bits of entropy. Version 7 (RFC 9562) is the
--- Unix time in milliseconds from [`cosmic.clock`], then the rest from
--- entropy. Its 12 bits after the version are the RFC's method 3
--- (section 6.2, increased clock precision): the clock's fraction of the
--- current millisecond, in 4096ths, and where a draw would not sort after
--- the one before -- the same fraction, or a clock that stepped back --
--- the previous value plus one, carrying into the milliseconds. So the
--- values of one run always sort in the order they were drawn. A clock
--- that steps far back leaves the timestamps ahead of real time for the
--- rest of the run: each draw then adds 1/4096 of a millisecond until
--- the clock overtakes them. Only one run is ordered: two runs in one
--- millisecond can draw either way.
--- A clock that reads before 1970 has no version 7 layout: the request
--- could not be done, exit 5. [`Rand.uuid_maker`] makes both versions, and a
--- program draws its own with [`Rand.uuid`].
---
--- Lines (`pick`, `shuffle`) end at "\n", and a "\r" before it is
--- dropped, so CRLF input gives the same lines as LF input; output ends
--- each line with "\n".

local Codec = require("cosmic.codec")
local Verb = require("cmd.cosmic.help.rand")
local Flags = require("cosmic.flags")
local Rand = require("cosmic.rand")
local type Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("internal.build.plural")

--- The `cosmic rand` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads, writes and draws: what a test stands in for.
  record Io is bare.Io
    --- Standard input: [`bare.stdin`].
    stdin: bare.Stdin
    --- The operating system's entropy: [`Rand.entropy`] when nil.
    entropy: function(count: integer): (string) | (nil, Failure)
    --- The wall clock in nanoseconds: [`Clock.now_ns`] when nil.
    now_ns: function(): integer
  end

  --- The most bytes `token --bytes` gives, [`Rand.entropy`]'s own limit.
  mut MAX_BYTES: integer
  --- The most values `-n` asks for.
  mut MAX_COUNT: integer
end

verb.MAX_BYTES = 1048576
verb.MAX_COUNT = 10000000

--- Parses `word` as a whole decimal integer, or nil.
local function integer_of(word: string): integer?
  if not word:match("^[+-]?%d+$") then return nil end
  return math.tointeger(tonumber(word))
end

--- What `argv` asks for, checked against the subcommand.
local record Request
  command: string
  mut version: integer
  mut count?: integer
  mut bytes: integer
  mut encoding: string
  mut seed?: integer
  words: mut {string}
end

--- What the subcommand `command` asks for in the line Flags.dispatch read (`parsed`), or nil and why it is refused.
local function arguments(command: string, parsed: Flags.Parsed): Request?, string
  local request: Request = { command = command, version = 4, bytes = 32, encoding = "base64url", words = {} }
  for _, word in ipairs(parsed.words) do
    request.words[#request.words + 1] = word
  end
  if parsed.set["--v7"] == true then request.version = 7 end
  if parsed.set["--hex"] == true then request.encoding = "hex" end
  request.count = parsed.integers["-n"]
  request.bytes = parsed.integers["--bytes"] or request.bytes
  request.seed = parsed.integers["--seed"]
  local words = request.words
  if command == "int" then
    if #words ~= 2 then
      return nil, "give a low and a high bound, not " .. plural.count(#words, "word")
    end
  elseif command == "pick" or command == "shuffle" then
    if #words > 1 then
      return nil, "give one file at most, not " .. plural.count(#words, "word")
    end
    if words[1] == "" then return nil, bare.empty_file end
  elseif #words > 0 then
    return nil, command .. " takes no words, not " .. tostring(#words)
  end
  return request, ""
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
  entropy = Rand.entropy,
  now_ns = Clock.now_ns,
}

--- The lines of `text`, split at "\n" with a "\r" before it dropped. A
--- last line's newline ends it and does not begin another, so "" is no
--- lines and "a\n\nb" is three.
local function lines_of(text: string): {string}
  local lines: mut {string} = {}
  local at = 1
  while at <= #text do
    local stop = text:find("\n", at, true)
    if stop == nil then
      lines[#lines + 1] = text:sub(at)
      break
    end
    local last = stop - 1
    if last >= at and text:byte(last) == 13 then last = last - 1 end
    lines[#lines + 1] = text:sub(at, last)
    at = stop + 1
  end
  return lines
end

--- Runs the subcommand Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("rand", to.err)
  local refuse = Flags.refuser(Verb, "cosmic rand", complain)
  local sub = assert(read.path[1], "rand runs a subcommand")
  local found, trouble = arguments(sub, read.line)
  if found == nil then return refuse(sub .. ": " .. trouble, sub) end
  local request: Request = found
  local draw_entropy = to.entropy or Rand.entropy -- checked: condition_type
  local now_ns = to.now_ns or Clock.now_ns -- checked: condition_type

  -- THE ONE READ OF THE OPERATING SYSTEM'S ENTROPY. Every value that
  -- may be a secret is made from bytes this returns; a seeded
  -- generator ([`Rand.new`]) is reached only for `--seed`, below.
  local record Drawn
    mut broken?: string
    mut pool: string
    mut used: integer
  end
  local drawn: Drawn = { pool = "", used = 0 }
  local function fetch(count: integer): string
    local bytes, why = draw_entropy(count) -- untyped: call
    if bytes == nil then
      drawn.broken = tostring(why)
      error("entropy", 0)
    end
    if #bytes ~= count then
      drawn.broken = "short read"
      error("entropy", 0)
    end
    return bytes
  end
  -- Small draws share one read of the entropy source (one getentropy
  -- for many values), which is still the operating system's entropy:
  -- each byte is handed out once. A large draw reads for itself.
  local POOL <const> = 8192
  local function secret(count: integer): string
    if count > 64 then return fetch(count) end
    if drawn.used + count > #drawn.pool then
      drawn.pool, drawn.used = fetch(POOL), 0
    end
    local bytes = drawn.pool:sub(drawn.used + 1, drawn.used + count)
    drawn.used = drawn.used + count
    return bytes
  end

  --- 64 bits of entropy as an integer: what [`Rand.uniform`] draws from.
  local function secret_bits(): integer
    return (string.unpack("<i8", secret(8)))
  end

  --- Uniform over lo..hi from entropy, by [`Rand.uniform`]'s rejection.
  local function secret_int(lo: integer, hi: integer): integer
    if lo == hi then return lo end
    return Rand.uniform(secret_bits, lo, hi)
  end

  -- One draw, uniform over the inclusive range: from entropy, or from the replayable, NOT secret, source `--seed` names.
  local draw_int = secret_int
  local seed = request.seed
  if seed ~= nil then
    local seeded = Rand.new(seed)
    draw_int = function(lo: integer, hi: integer): integer return seeded:int(lo, hi) end
  end

  -- Output goes out in pieces, so a large -n is never held whole.
  local record Output
    mut pending: mut {string}
    mut size: integer
  end
  local output: Output = { pending = {}, size = 0 }
  local function flush(): boolean
    if output.size == 0 then return true end
    local text = table.concat(output.pending)
    output.pending, output.size = {}, 0
    return bare.delivered(complain, to.out(text))
  end
  local function emit(text: string): boolean
    output.pending[#output.pending + 1] = text
    output.pending[#output.pending + 1] = "\n"
    output.size = output.size + #text + 1
    if output.size >= 65536 then return flush() end
    return true
  end

  -- One maker for the run, so its version 7 values sort as drawn; it
  -- draws through `secret` and reads the stood-in clock.
  local draw_uuid = Rand.uuid_maker(function(count: integer): (string) | (nil, Failure)
    return secret(count)
  end, now_ns)

  local function body(): integer
    local command = request.command
    if command == "uuid" then
      for _ = 1, request.count or 1 do
        -- `secret` raises rather than fail, so a refusal is the clock's.
        local text, why = draw_uuid(request.version)
        if text == nil then
          flush()
          complain((tostring(why):gsub("^rand: ", "")))
          return bare.undone
        end
        if not emit(text) then
          return bare.undone
        end
      end
    elseif command == "token" then
      local bytes = secret(request.bytes)
      local text = if request.encoding == "hex" then Codec.hex(bytes) else Codec.base64url(bytes) end
      if not emit(text) then
        return bare.undone
      end
    elseif command == "int" then
      local low_word = assert(request.words[1], "int takes two bounds, which the arity check holds it to")
      local high_word = assert(request.words[2], "int takes two bounds, which the arity check holds it to")
      local lo, hi = integer_of(low_word), integer_of(high_word)
      if lo == nil or hi == nil then
        complain("the bounds are whole numbers, not " .. bare.shown(low_word) .. " and " .. bare.shown(high_word))
        return bare.refused
      end
      if lo > hi then
        complain(("the low bound %d is above the high bound %d"):format(lo, hi))
        return bare.refused
      end
      for _ = 1, request.count or 1 do
        if not emit(tostring(draw_int(lo, hi))) then
          return bare.undone
        end
      end
    else
      local text, why = bare.input(request.words[1], to.stdin)
      if text == nil then
        complain(why)
        return bare.undone
      end
      local lines = lines_of(text)
      local count = #lines
      -- The lines by slot, a map: a swap of two slots is then no write that could leave a hole.
      local items: mut {integer: string} = {}
      for slot, line in ipairs(lines) do
        items[slot] = line
      end
      -- Fisher-Yates: each step swaps slot i with a uniform slot from i
      -- to the end, so every order is equally likely. `pick` stops after
      -- the slots it prints, `shuffle` runs to the end.
      local wanted = count
      if command == "pick" then
        wanted = request.count or 1
        if wanted > count then
          complain(("cannot pick %d of %s"):format(wanted, plural.count(count, "line")))
          return bare.undone
        end
      end
      for slot = 1, wanted do
        local other = draw_int(slot, count)
        local at_slot = assert(items[slot], "a slot up to the count is a line")
        local at_other = assert(items[other], "a slot drawn up to the end is a line")
        items[slot], items[other] = at_other, at_slot
        if not emit(at_other) then
          return bare.undone
        end
      end
    end
    if not flush() then return bare.undone end
    return 0
  end

  local ok, result = pcall(body)
  if not ok then
    local drawn_broken = drawn.broken
    if drawn_broken ~= nil then
      complain("the operating system's entropy source failed: " .. drawn_broken)
      return bare.undone
    end
    error(result, 0)
  end
  return result
end

--- `cosmic rand <subcommand> ...`: prints what it draws, and returns the
--- exit code: 0 ok, 2 a command line it refuses, 5 a file it cannot read, a
--- request it cannot meet, a standard output that took no write, or an entropy
--- source that failed.
--- @param argv the command line, `rand` at slot 1
--- @param io where text is read and written and bytes drawn; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("rand", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `rand` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree,
--- so it is never stale-checked.
verb.spec = {
  name = "rand",
  guide = "more quick tools",
  tests = { "cmd.cosmic.rand_test", "cmd.cosmic.rand_tool_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  takes = "a subcommand and its words",
  exits = "`rand` prints what it draws and nothing after; it exits 2 when it refuses its command line, 5 when it cannot read a file, a write fails or the entropy source failed.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/rand_test.tl)",
}

return verb
