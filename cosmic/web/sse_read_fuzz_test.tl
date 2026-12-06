--- Fuzz and table properties for reading an event stream ([`Sse.events`], [`Sse.splitter`], [`Sse.read`]): the
--- splitter gives the events a stream holds however it is cut, holds no more than its limit, and the reader hands
--- them on alike. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Sse = require("cosmic.web.sse")

--- Event streams as a server sends them, to mutate: every line end, an event cut off by the end, one the end's CR
--- completes, a byte order mark, a NUL, and blank lines with no event between.
local STREAMS <const>: {string} = {
  "event: message\r\ndata: {\"a\":1}\r\n\r\n: working\n\ndata: one\ndata: two\n\nid: 3\rdata: x\r\r" ..
    "data: tail",
  "data: a\r\ndata: b\r\r\ndata: end\r\r",
  "\239\187\191data: bom\n\ndata: n\0ul\n\n\n\n\ndata:x\ndata\n\n",
}

--- The events the splitter gives for `text` fed in pieces of the sizes `cuts` cycles through, and then its end; a
--- piece of size 0 is an empty chunk.
local function split(text: string, cuts: {integer}): {string}?
  local splitter = Sse.splitter()
  local out: mut {string} = {}
  local at, i = 1, 1
  while at <= #text do
    local size = assert(cuts[(i - 1) % #cuts + 1])
    local chunk = text:sub(at, at + size - 1)
    if chunk:sub(-1) == "\r" and at + size <= #text then Fuzz.label("CR ends a chunk") end
    local got = splitter.feed(chunk)
    if got == nil then return nil end
    for _, each in ipairs(got) do
      out[#out + 1] = each
    end
    at = at + size
    i = i + 1
    -- Only empty chunks: give the rest in one piece.
    if i > #cuts * 2 and at == 1 then cuts = { #text } end
  end
  local last = splitter.finish()
  if #last > 0 then Fuzz.label("the end completes an event") end
  for _, each in ipairs(last) do
    out[#out + 1] = each
  end
  return out
end

--- What [`Sse.events`] and the splitter read of streams whose events are known.
local function test_events_are_read_as_the_format_has_them()
  local function same(a: {string}, b: {string}): boolean
    if #a ~= #b then return false end
    for i, each in ipairs(a) do
      if b[i] ~= each then return false end
    end
    return true
  end
  local record Case
    text: string
    events: {string}
  end
  local cases: {Case} = {
    { text = "data: a\r\r", events = { "a" } },
    { text = "data: a\r\n\r\n", events = { "a" } },
    { text = "data: a\n\n", events = { "a" } },
    { text = "data:x\n\n", events = { "x" } },
    { text = "data:  x\n\n", events = { " x" } },
    { text = "data\n\n", events = { "" } },
    { text = ": a comment\ndata: a\n\n", events = { "a" } },
    { text = "data: a\n\ndata: cut off", events = { "a" } },
    { text = "data: one\ndata: two\n\n", events = { "one\ntwo" } },
    { text = "event: x\nid: 1\n\n", events = {} },
    { text = "\n\n\n", events = {} },
    { text = "\239\187\191data: bom\n\n", events = { "bom" } },
    { text = "\239\187data: no\n\n", events = {} },
    { text = "data: a\n\n\239\187\191data: b\n\n", events = { "a" } },
  }
  for _, case in ipairs(cases) do
    local text, want = case.text, case.events
    assert(same(Sse.events(text), want), text)
    for size = 1, #text do
      local got = assert(split(text, { size }), text)
      assert(same(got, want), text .. " cut every " .. tostring(size))
    end
  end
  -- The end, given twice or with nothing before it, gives no event again.
  local splitter = Sse.splitter()
  assert(#assert(splitter.feed("data: a\r")) == 0)
  assert(#assert(splitter.feed("\r")) == 0)
  assert(same(splitter.finish(), { "a" }))
  assert(#splitter.finish() == 0)
  assert(#Sse.splitter().finish() == 0)
end

--- An event as long as the limit (4 MiB) is read; one byte more held is refused, and the end never is.
local function test_the_splitter_holds_no_more_than_its_limit()
  local MAX <const> = 4 * 1024 * 1024
  local whole = "data: " .. string.rep("a", MAX - 7) .. "\n"
  assert(#whole == MAX)
  local splitter = Sse.splitter()
  for at = 1, #whole, 65536 do
    assert(splitter.feed(whole:sub(at, at + 65535)))
  end
  local got = assert(splitter.feed("\n"))
  assert(#got == 1 and #assert(got[1]) == MAX - 7)
  local over = Sse.splitter()
  assert(over.feed(whole) ~= nil)
  assert(over.feed("a") == nil, "one byte more than the limit is refused")
  -- Held to the limit, a CR at the end, and then the end: not refused, and nothing whole to give.
  local edge = Sse.splitter()
  assert(edge.feed(whole:sub(1, -2) .. "a\r") ~= nil)
  assert(#edge.finish() == 0)
end

local function fuzz_a_stream_splits_alike_however_it_is_cut(): Fuzz.Target
  return Fuzz.target({
    name = "split a changed event stream",
    requires = { "events", "CR ends a chunk", "the end completes an event" },
    gen = function(src: Fuzz.Source): string
      local cuts: mut {string} = {}
      for _ = 1, src:int(1, 4) do
        cuts[#cuts + 1] = tostring(if src:int(0, 9) == 0 then src:int(10, 200) else src:int(0, 9) end)
      end
      return Fuzz.pack({ Fuzz.mutate(src, Fuzz.pick(src, STREAMS), 8), table.concat(cuts, ",") })
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local text, spec = fields[1] or "", fields[2] or "1"
      local cuts: mut {integer} = {}
      for n in spec:gmatch("%d+") do
        cuts[#cuts + 1] = math.max(0, math.tointeger(tonumber(n)) or 0)
      end
      if #cuts == 0 then cuts[1] = 1 end
      local whole = Sse.events(text)
      local pieces = split(text, cuts)
      if pieces == nil then return false, "the splitter refused a stream shorter than its limit" end
      if #whole > 0 then Fuzz.label("events") end
      if #pieces ~= #whole then
        return false, "cut, the stream gave " .. tostring(#pieces) .. " events; whole, " .. tostring(#whole)
      end
      for i, each in ipairs(whole) do
        if pieces[i] ~= each then
          return false, "event " .. tostring(i) .. " differs when the stream is cut"
        end
      end
      return true, ""
    end,
  })
end
