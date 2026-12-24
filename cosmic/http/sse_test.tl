--- Reading an event stream as it comes: [`Sse.read`] cuts events at blank lines however the stream is chunked,
--- drops or keeps an event cut short, and stops where `act` or its limit says.

local Bench = require("cosmic.bench")
local Failure = require("cosmic.failure")
local Sse = require("cosmic.http.sse")
local Test = require("cosmic.test")

--- The data of each event `chunks` holds, as [`Sse.read`] hands them on, and what it returned. `act` fails at the
--- event `fail`, and stops the read once `stop_after` events were handed on.
local function read_events(chunks: {string}, fail?: string, stop_after?: integer, opts?: Sse.ReadOptions):
    {string}, true?, Failure?
  local left: mut {string} = {}
  for _, c in ipairs(chunks) do
    left[#left + 1] = c
  end
  local seen: mut {string} = {}
  local ok, why = Sse.read(function(): (string | false) | (nil, Failure)
    local piece = table.remove(left, 1)
    if piece == nil then return false end
    return piece
  end, function(event: Sse.Received): (boolean) | (nil, Failure)
    local data = event.data
    seen[#seen + 1] = data
    if data == fail then return nil, Failure.new("failed at " .. data) end
    return stop_after == nil or #seen < stop_after
  end, opts)
  return seen, ok, if ok == nil then why else nil end
end

local function test_format_splits_data_on_every_line_ending()
  assert(Sse.format({ data = "a\nb\r\nc\rd" }) == "data: a\ndata: b\ndata: c\ndata: d\n\n")
  assert(Sse.format({ data = "a\n" }) == "data: a\ndata: \n\n", "a trailing newline keeps its empty line")
  assert(Sse.format({ data = "" }) == "data: \n\n")
  assert(Sse.format({ data = "x\n\nevent: evil" }) == "data: x\ndata: \ndata: event: evil\n\n")
end

local function test_format_writes_each_field_once_and_a_comment_alone()
  assert(Sse.format({ id = "7", event = "tick", retry_ms = 1500, data = " lead" }) ==
      "event: tick\nid: 7\nretry: 1500\ndata:  lead\n\n")
  assert(Sse.format({ comment = "ping" }) == ": ping\n\n")
  assert(Sse.format({ comment = "a\nb" }) == ": a\n: b\n\n")
  assert(Sse.format({}) == "" and Sse.format({ retry_ms = 0 }) == "")
  assert(Sse.format({ id = "" }) == "id: \n\n", "an empty id resets the client's")
end

local function test_format_refuses_a_field_that_would_start_another()
  assert(Test.raises(function() local _ = Sse.format({ id = "1\nevent: x" }) end):find("id must not hold", 1, true))
  assert(Test.raises(function() local _ = Sse.format({ id = "a\0b" }) end):find("NUL", 1, true))
  assert(Test.raises(function() local _ = Sse.format({ event = "a\rb" }) end):find("event must not hold", 1, true))
  assert(Test.raises(function() local _ = Sse.format({ retry_ms = -1 }) end):find("retry_ms", 1, true))
end

local function test_events_reads_back_what_format_writes()
  assert(Sse.events(Sse.format({ event = "message", data = "a\r\nb" }))[1]!.data == "a\nb")
  local sent: Sse.Event = { id = "7", event = "tick", retry_ms = 1500, data = " lead" }
  local got = Sse.events(Sse.format(sent))[1]!
  assert(got.id == sent.id and got.event == sent.event and got.retry_ms == sent.retry_ms and got.data == sent.data)
end

--- Each event as `event/data/id/retry_ms`, read whole and cut at every size.
local function test_an_event_has_its_name_and_the_last_id_and_delay()
  local record Case
    text: string
    want: string
  end
  local cases: {Case} = {
    { text = "data: a\n\n", want = "message/a/nil/nil" },
    { text = "event: tick\ndata: a\n\ndata: b\n\n", want = "tick/a/nil/nil message/b/nil/nil" },
    -- A name does not outlive its event, dropped or not; an id and a delay do.
    { text = "event: x\nid: 1\nretry: 20\n\ndata: a\n\n", want = "message/a/1/20" },
    { text = "id: 1\ndata: a\n\ndata: b\n\nid: 2\ndata: c\n\n", want = "message/a/1/nil message/b/1/nil message/c/2/nil" },
    { text = "id: 1\ndata: a\n\nid\ndata: b\n\n", want = "message/a/1/nil message/b//nil" },
    { text = "data: a\nid:1\nid: 2\nevent: x\nevent:\n\n", want = "message/a/2/nil" },
    { text = "id: a\0b\nretry: 1x\nretry:\nretry: -1\nretry: 9999999999999\ndata: a\n\n", want = "message/a/nil/nil" },
    { text = "ids: 1\nID: 1\n id: 1\n: id: 1\neventx: x\nidx\nid 5\nid7\nretry5\nevent-id: x\nevent_type: x\nevent2: x\ndata: a\n\n", want = "message/a/nil/nil" },
    { text = "id:  1:2 \r\ndata: a\r\n\r\nid: 3\ndata: cut", want = "message/a/ 1:2 /nil" },
  }
  for _, case in ipairs(cases) do
    local function shown(events: {Sse.Received}): string
      local out: mut {string} = {}
      for i, each in ipairs(events) do
        out[i] = table.concat({ each.event, each.data, tostring(each.id), tostring(each.retry_ms) }, "/")
      end
      return table.concat(out, " ")
    end
    assert(shown(Sse.events(case.text)) == case.want, case.text .. shown(Sse.events(case.text)))
    for size = 1, #case.text do
      local at, seen: integer, mut {Sse.Received} = 1, {}
      assert(Sse.read(function(): (string | false) | (nil, Failure)
        if at > #case.text then return false end
        at = at + size
        return case.text:sub(at - size, at - 1)
      end, function(event: Sse.Received): (boolean) | (nil, Failure)
        seen[#seen + 1] = event
        return true
      end))
      assert(shown(seen) == case.want, case.text .. shown(seen))
    end
  end
end

local function test_read_cuts_events_at_blank_lines_whatever_the_chunks()
  local seen, ok = read_events({ "data: one\n", "\ndata: two\r", "\n\r\n", "data: a\ndata: b\n\n" })
  assert(ok == true and table.concat(seen, "|") == "one|two|a\nb", table.concat(seen, "|"))
  local skipped = read_events({ ": keep-alive\n\n", "event: delta\nid: 3\ndata:{\"x\":1}\n\n" })
  assert(#skipped == 1 and skipped[1] == "{\"x\":1}", table.concat(skipped, "|"))
end

local function test_read_drops_an_event_cut_short_unless_asked()
  local dropped, ok = read_events({ "data: one\n\ndata: last" })
  assert(ok == true and table.concat(dropped, "|") == "one", table.concat(dropped, "|"))
  local kept = read_events({ "data: one\n\ndata: last\r" }, nil, nil, { partial = true })
  assert(table.concat(kept, "|") == "one|last", table.concat(kept, "|"))
  -- Cut short, a failure of `act` says nothing more than that the stream was.
  local cut, cut_ok = read_events({ "data: one\n\ndata: last" }, "last", nil, { partial = true })
  assert(cut_ok == true and #cut == 2)
end

local function test_read_stops_where_act_says()
  local stopped, failed, why = read_events({ "data: one\n\ndata: two\n\ndata: three\n\n" }, "two")
  assert(failed == nil and why!.message == "failed at two" and #stopped == 2, tostring(why))
  local done, ok = read_events({ "data: one\n\n", "data: two\n\n", "data: three" }, nil, 1, { partial = true })
  assert(ok == true and #done == 1, table.concat(done, "|"))
end

local function test_read_fails_with_the_stream_and_past_its_limit()
  local reset = Failure.new("reset")
  local ok, why = Sse.read(function(): (string | false) | (nil, Failure) return nil, reset end,
    function(_: Sse.Received): (boolean) | (nil, Failure) return true end)
  assert(ok == nil and why == reset)
  local _, long, long_why = read_events({ "data: " .. string.rep("a", 64), "\n\n" }, nil, nil, { max_bytes = 32 })
  assert(long == nil and long_why!.message == "sse: an event is longer than max_bytes, 32", tostring(long_why))
  -- The events that ended ahead of it in the same bytes are handed on first.
  local ahead, past, past_why = read_events({ "data: one\n\ndata: " .. string.rep("a", 64) }, nil, nil, { max_bytes = 32 })
  assert(past == nil and past_why!.message == long_why!.message and table.concat(ahead) == "one", table.concat(ahead))
  Test.raises(function()
    local _, _ = Sse.read(function(): (string | false) | (nil, Failure) return false end,
      function(_: Sse.Received): (boolean) | (nil, Failure) return true end, { max_bytes = 0 })
  end, "max_bytes must be positive")
end

--- The data of an event as a model's API streams it: JSON on one line.
local DELTA <const> = "{\"id\":\"gen-1766500000-abcdefghij\",\"model\":\"anthropic/claude\",\"object\":\"chat.completion.chunk\"," ..
  "\"created\":1766500000,\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\" hello\"}," ..
  "\"finish_reason\":null,\"native_finish_reason\":null,\"logprobs\":null}]}"

--- Reads `n` chunks of `events` events each.
local function read_deltas(n: integer, events: integer)
  local chunk = ("data: " .. DELTA .. "\n\n"):rep(events)
  local left, seen = n, 0
  assert(Sse.read(function(): (string | false) | (nil, Failure)
    if left == 0 then return false end
    left = left - 1
    return chunk
  end, function(_: Sse.Received): (boolean) | (nil, Failure)
    seen = seen + 1
    return true
  end))
  assert(seen == n * events, tostring(seen))
end

--- A stream read as an API sends it, an event a chunk.
local function bench_read_an_event_a_chunk(b: Bench.B) read_deltas(b.n, 1) end

--- A stream read where many events come at once.
local function bench_read_40_events_a_chunk(b: Bench.B) read_deltas(b.n, 40) end

--- An event of one line of data.
local function bench_format_an_event(b: Bench.B)
  for i = 1, b.n do
    local _ = Sse.format({ event = "delta", id = tostring(i), data = DELTA })
  end
end
