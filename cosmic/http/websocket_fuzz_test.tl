--- Fuzz properties for [`cosmic.http.websocket`]: a [`WebSocket.Socket`] over a stream that gives whatever a peer
--- might send, cut anywhere, reads what a plain reading of the whole bytes does, asks for no more once it can tell,
--- and never raises; and what one end sends, the other reads. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs
--- (cosmic/fuzz.tl).

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local HeldClock = require("cosmic.clock.testing")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")

--- A stream that gives `text` in pieces of the sizes `cuts` cycles through, 0 for a read that times out (and the
--- next gives a byte), then ends; and keeps what is written to it.
local class Peer is Stream.Duplex
  text: string
  cuts: {integer}
  mut reads: integer
  --- How many bytes of `text` were given, and how many before the last read that gave some or found the end.
  mut given: integer
  mut before: integer
  mut quiet: boolean
  mut wrote: string
  mut closed: boolean
  --- The timeout set last, what each write found it to be, and what runs within a write, as another task would.
  mut limit?: integer
  limits: mut {integer}
  mut meanwhile?: function()
  --- What a close waits in, and the failure of every write, where set.
  mut ending?: function()
  --- What each read waits in where set, to time out.
  mut idle?: function()
  mut refusal?: Failure

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    assert(not self.closed, "a read of a closed stream")
    self.reads = self.reads + 1
    local idle = self.idle
    if idle ~= nil then
      idle()
      return nil, Failure.timeout("timed out")
    end
    local size = self.cuts[(self.reads - 1) % #self.cuts + 1]!
    if size == 0 then
      if not self.quiet then
        self.quiet = true
        return nil, Failure.of_words("timed out")
      end
      size = 1
    end
    self.quiet = false
    self.before = self.given
    local piece = self.text:sub(self.given + 1, self.given + size)
    if piece == "" then return false end
    self.given = self.given + #piece
    return piece
  end

  function write(self, data: string): (true) | (nil, Failure)
    assert(not self.closed, "a write to a closed stream")
    self.wrote = self.wrote .. data
    table.insert(self.limits, self.limit or 0)
    local meanwhile = self.meanwhile
    if meanwhile ~= nil then meanwhile() end
    local refusal = self.refusal
    if refusal ~= nil then return nil, refusal end
    return true
  end

  function set_timeout(self, wait_ns: integer?)
    self.limit = wait_ns
  end

  function shutdown(self, _how: Stream.Shutdown): (true) | (nil, Failure)
    return true
  end

  function close(self): (true) | (nil, Failure)
    local ending = self.ending
    if ending ~= nil then ending() end
    self.closed = true
    return true
  end

  function abort(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

local function peer(text: string, cuts: {integer}): Peer
  return { text = text, cuts = cuts, reads = 0, given = 0, before = 0, quiet = false, wrote = "", closed = false, limit = nil, limits = {},
    meanwhile = nil, ending = nil, idle = nil, refusal = nil, skip = nil }
end

--- `data` with each byte xored with the key's at its place, the slow and plain way.
local function masked(data: string, key: string): string
  local out: mut {string} = {}
  for i = 1, #data do
    out[i] = string.char(data:byte(i)! ~ key:byte((i - 1) % 4 + 1)!)
  end
  return table.concat(out)
end

--- One frame read by the plain reading below.
local record Frame
  fin: boolean
  opcode: integer
  payload: string
end

--- The frame of `text` at `at`, and where the next starts; or nil, the close code of what is wrong with it (1006 for
--- `text` ending first), and how many bytes of `text` it takes to tell. A data frame of over `room` bytes is wrong, and
--- one marked compressed unless `packed`.
local function plain_frame(text: string, at: integer, from_client: boolean, room: integer,
                           packed?: boolean): Frame?, integer, integer
  if at + 1 > #text then return nil, 1006, #text + 1 end
  local b1, b2 = text:byte(at)!, text:byte(at + 1)!
  local opcode, size = b1 & 15, b2 & 127
  local control = opcode >= 8
  if (b1 & (if packed == true then 0x30 else 0x70 end)) ~= 0 or opcode > 10 or (opcode > 2 and opcode < 8) or (b2 >= 128) ~= from_client or
      (control and (b1 < 128 or size > 125)) then
    return nil, 1002, at + 1
  end
  local past = at + 2
  local wide = if size == 126 then 2 elseif size == 127 then 8 else 0 end
  if wide > 0 then
    if past + wide - 1 > #text then return nil, 1006, #text + 1 end
    size = 0
    for i = past, past + wide - 1 do
      size = (size << 8) | text:byte(i)!
    end
    past = past + wide
    -- The shortest form alone, so a length of eight bytes sets no top bit.
    if size < (if wide == 2 then 126 else 65536 end) then return nil, 1002, past - 1 end
  end
  if not control and size > room then return nil, 1009, past - 1 end
  local key = "\0\0\0\0"
  if from_client then
    key = text:sub(past, past + 3)
    past = past + 4
  end
  if past + size - 1 > #text then return nil, 1006, #text + 1 end
  return { fin = b1 >= 128, opcode = opcode, payload = masked(text:sub(past, past + size - 1), key) }, past + size, past + size - 1
end

--- What a socket did with a stream, as lines: each message, the end, each frame it wrote. `takes[i]` is how many bytes
--- of the stream it takes to know the i-th message or the end.
local record Told
  heard: mut {string}
  takes: mut {integer}
  wrote: mut {string}
end

local function line(kind: string, code: integer?, data: string): string
  return ("%s %s %q"):format(kind, tostring(code), data)
end

--- Whether a peer may send the close code `code`.
local function code_sent(code: integer): boolean
  return code == 1000 or code == 1001 or code == 1002 or code == 1003 or (code >= 1007 and code <= 1014) or
    (code >= 3000 and code <= 4999)
end

--- What RFC 6455 has a socket that takes messages of `max` bytes do with the whole of `text`, read plainly.
local function plain(text: string, from_client: boolean, max: integer): Told
  local told: Told = { heard = {}, takes = {}, wrote = {} }
  local function ended(code: integer, takes: integer): Told
    told.heard[#told.heard + 1] = "failed " .. tostring(code)
    told.takes[#told.takes + 1] = takes
    if code ~= 1006 then
      table.insert(told.wrote, line("frame", 8, string.pack(">I2", code)))
    end
    return told
  end
  local at = 1
  local kind = ""
  local message = ""
  while true do
    local frame, past, takes = plain_frame(text, at, from_client, max - #message)
    if frame == nil then return ended(past, takes) end
    at = past
    local opcode, payload = frame.opcode, frame.payload
    if opcode == 8 then
      local code: integer? = nil
      if #payload == 1 then return ended(1002, takes) end
      if #payload > 1 then
        code = string.unpack(">I2", payload)
        if not code_sent(code) then return ended(1002, takes) end
        if utf8.len(payload, 3) == nil then return ended(1007, takes) end
      end
      table.insert(told.wrote, line("frame", 8, payload:sub(1, 2)))
      table.insert(told.heard, line("close", code, payload:sub(3)))
      told.takes[#told.takes + 1] = takes
      return told
    elseif opcode == 9 then
      table.insert(told.wrote, line("frame", 10, payload))
    elseif opcode ~= 10 then
      if (opcode == 0) ~= (kind ~= "") then return ended(1002, takes) end
      if opcode == 1 then kind = "text" elseif opcode == 2 then kind = "binary" end
      message = message .. payload
      if frame.fin then
        if kind == "text" and utf8.len(message) == nil then return ended(1007, takes) end
        if opcode == 0 then Fuzz.label("fragments joined") end
        Fuzz.label(kind)
        table.insert(told.heard, line(kind, nil, message))
        told.takes[#told.takes + 1] = takes
        kind, message = "", ""
      end
    end
  end
end

--- The frames a socket wrote. Raises for bytes that are no whole frames.
local function frames_of(wrote: string, from_client: boolean): {string}
  local out: mut {string} = {}
  local at = 1
  while at <= #wrote do
    local frame, past = plain_frame(wrote, at, from_client, math.maxinteger)
    assert(frame ~= nil, "the socket wrote no whole frame")
    assert(frame.fin, "the socket wrote a fragment")
    table.insert(out, line("frame", frame.opcode, frame.payload))
    at = past
  end
  return out
end

--- Why `got` is not `want`, or "".
local function differs(what: string, got: {string}, want: {string}): string
  for i = 1, math.max(#got, #want) do
    if got[i] ~= want[i] then
      return ("%s %d is %s, not %s"):format(what, i, tostring(got[i]), tostring(want[i]))
    end
  end
  return ""
end

--- The next message or the end, with receives that have no time to wait where `hurried`: each gives up at a read that
--- times out, and the next goes on from there.
local function received(ws: WebSocket.Socket, hurried: boolean): (WebSocket.Message) | (nil, Failure)
  while true do
    local message, why = ws:receive(if hurried then 0 else nil end)
    if message ~= nil then return message end
    if why.kind ~= "timeout" or ws.ended ~= nil then return nil, why end
    Fuzz.label("gave up and went on")
  end
end

--- Whether a socket at the end `side` reads `text`, cut by `cuts`, as the plain reading does, its receives
--- `hurried` or not.
local function reads_as_plain(side: WebSocket.End, text: string, max: integer, cuts: {integer}, hurried: boolean): boolean, string
  local from_client = side == "server"
  local want = plain(text, from_client, max)
  local stream = peer(text, cuts)
  local ws = WebSocket.over(stream, side, { max_message_bytes = max })
  local heard: mut {string} = {}
  while true do
    local message, why = received(ws, hurried)
    local n = #heard + 1
    table.insert(heard, if message ~= nil then line(message.kind, message.code, message.data)
      else "failed " .. tostring(why.code) end)
    -- The read before the last left it short of a byte it had to have.
    if stream.before >= (want.takes[n] or 0) then
      return false, ("message %d takes %s bytes, and the socket read on after %d"):format(n, tostring(want.takes[n]), stream.before)
    end
    if message == nil or message.kind == "close" then break end
    if #message.data > max then return false, "a message is past the limit" end
  end
  local trouble = differs("message", heard, want.heard)
  if trouble == "" then
    trouble = differs("frame written", frames_of(stream.wrote, not from_client), want.wrote)
  end
  if trouble ~= "" then return false, trouble end
  if not stream.closed then return false, "the stream is left open" end
  if (ws:receive()) ~= nil then return false, "a message came after the end" end
  Fuzz.label((heard[#heard]!:match("^failed %d+")) or "closed")
  if #want.wrote > 1 then Fuzz.label("a pong") end
  return true, ""
end

--- Text to send, whole and as fragments that cut a character in two.
local PIECES <const>: {string} = { "", "a", "hello", "h\195\169", "\195", "\169", "\240\159\152", "\128", "\255\0",
  "\237\160\128", ("x"):rep(8), ("x"):rep(9), ("x"):rep(50), ("x"):rep(51), ("h\195\169"):rep(60) }

--- Close frames' payloads: codes a peer sends and ones it must not, reasons that are UTF-8 and one that is not.
local CLOSES <const>: {string} = { "", "", "", "\3\232", "\3\232", "\3\232bye", "\3\232bye", "\3\232h\195\169", "\3\233", "\15\160", "\3\237", "\3\238", "\19\136", "\3",
  "\3\232\255" }

--- One frame, as a peer that may break any rule writes it.
local function draw_frame(src: Fuzz.Source, from_client: boolean, opcode: integer, fin: boolean, payload: string): string
  local b1 = (if fin then 0x80 else 0 end) | opcode
  if src:int(0, 200) == 200 then b1 = b1 ~ (1 << src:int(0, 7)) end
  local mask = if from_client then 0x80 else 0 end
  if src:int(0, 200) == 200 then mask = mask ~ 0x80 end
  local size = #payload
  -- A length that lies, small or huge.
  if src:int(0, 200) == 200 then
    size = Fuzz.pick(src, { 0, 1, 125, 126, 0xFFFF, 0x10000, math.maxinteger, -1 })
  end
  -- At times a longer form than the length needs, which is refused.
  local form = src:int(0, 200)
  local head: string
  if size < 0 or size > 0xFFFF or form == 199 then
    head = string.pack(">BBi8", b1, mask | 127, size)
  elseif size > 125 or form == 198 then
    head = string.pack(">BBI2", b1, mask | 126, size)
  else
    head = string.pack("BB", b1, mask | size)
  end
  if mask == 0 then return head .. payload end
  local key = Fuzz.pick(src, { "\0\0\0\0", "\1\2\3\4", "\255\128\0\7" })
  return head .. key .. masked(payload, key)
end

--- What a peer sends: messages whole and in fragments, with control frames between, and at times a frame out of place
--- or bytes changed anywhere.
local function draw_stream(src: Fuzz.Source, from_client: boolean): string
  local out: mut {string} = {}
  local function control()
    local opcode = src:int(9, 10)
    table.insert(out, draw_frame(src, from_client, opcode, true, Fuzz.pick(src, PIECES)))
  end
  local units = 0
  while Fuzz.more(src, units, 8) do
    units = units + 1
    local what = src:int(0, 24)
    if what <= 5 then
      table.insert(out, draw_frame(src, from_client, src:int(1, 2), true, Fuzz.pick(src, PIECES)))
    elseif what <= 13 then
      -- A character cut by a fragment's end, or any pieces.
      local pieces: {string} = if src:int(0, 1) == 0 then { "h\195", "", "\169" }
        else { Fuzz.pick(src, PIECES), Fuzz.pick(src, PIECES) } end
      local opcode = src:int(1, 2)
      for i, piece in ipairs(pieces) do
        table.insert(out, draw_frame(src, from_client, if i == 1 then opcode else 0 end, i == #pieces, piece))
        if src:int(0, 3) == 3 then control() end
      end
    elseif what <= 18 then
      control()
    elseif what <= 23 then
      table.insert(out, draw_frame(src, from_client, 8, true, Fuzz.pick(src, CLOSES)))
    else
      table.insert(out, draw_frame(src, from_client, src:int(0, 15), src:int(0, 1) == 0, Fuzz.pick(src, PIECES)))
    end
  end
  local text = table.concat(out)
  return if src:int(0, 5) == 5 then Fuzz.mutate(src, text, 4) else text end
end

--- The sizes a stream is cut into, as text.
local function draw_cuts(src: Fuzz.Source): string
  local cuts: mut {string} = { tostring(src:int(0, 9)) }
  while Fuzz.more(src, #cuts, 4) do
    cuts[#cuts + 1] = tostring(if src:int(0, 4) == 4 then src:int(10, 400) else src:int(0, 9) end)
  end
  return table.concat(cuts, ",")
end

local function cuts_of(spec: string): {integer}
  local cuts: mut {integer} = {}
  for n in spec:gmatch("%d+") do
    cuts[#cuts + 1] = assert(math.tointeger(tonumber(n)))
  end
  return cuts
end

--- What was read past the handshake is read before the stream, and the options reach the socket.
local function test_over_takes_a_stream_whose_handshake_is_done()
  local stream = peer("llo\x81\2me", { 1 })
  local ws = WebSocket.over(stream, "client", { protocol = "chat", buffered = "\x81\5he", max_message_bytes = 5 })
  assert(ws.protocol == "chat")
  assert(assert(ws:receive()).data == "hello" and assert(ws:receive()).data == "me")
  assert(WebSocket.over(peer("", { 1 }), "server").protocol == "")
  Test.raises(function()
    local _ = WebSocket.over(peer("", { 1 }), "client", { max_message_bytes = 0 })
  end, "max_message_bytes")
end

--- A receive with no time to wait takes a message that has come in many reads, and no more than a message's worth of
--- frames that are none.
local function test_a_receive_out_of_time_reads_what_has_come_and_no_flood()
  local data = ("x"):rep(200000)
  local ws = WebSocket.over(peer("\x82\x7F" .. string.pack(">I8", #data) .. data, { 65536 }), "client")
  assert(assert(ws:receive(0)).data == data)
  local flood = peer(("\x8A\0"):rep(10000), { 2 })
  ws = WebSocket.over(flood, "client", { max_message_bytes = 100 })
  local none, why = ws:receive(0)
  assert(none == nil and why.kind == "timeout" and ws.ended == nil, tostring(why))
  assert(flood.given == 100, tostring(flood.given))
end

--- A receive that gives up at once while another task sends leaves the rest of the frame its own time.
local function test_a_short_receive_leaves_a_send_its_time()
  local stream = peer("", { 0 })
  local ws = WebSocket.over(stream, "client", { timeout_ns = 1000 })
  stream.meanwhile = function()
    local none, why = ws:receive(0)
    assert(none == nil and why.kind == "timeout" and ws.ended == nil, tostring(why))
    -- The next read times out as this one did.
    stream.quiet = false
  end
  -- Too long to go in one write with the frame's head.
  assert(ws:send(("x"):rep(9000)))
  assert(#stream.limits == 2 and stream.limits[1] == 1000 and stream.limits[2] == 1000)
end

--- A short payload goes in one write with its frame's head, and so does an empty one.
local function test_a_short_frame_is_one_write()
  for size, writes in pairs({ [0] = 1, [5] = 1, [8192] = 1, [8193] = 2 }) do
    local sides: {WebSocket.End} = { "client", "server" }
    for _, side in ipairs(sides) do
      local stream = peer("", { 0 })
      assert(WebSocket.over(stream, side):send(("x"):rep(size)))
      assert(#stream.limits == writes, side .. " " .. tostring(size))
      local frames = frames_of(stream.wrote, side == "client")
      assert(#frames == 1 and frames[1] == line("frame", 1, ("x"):rep(size)))
    end
  end
end

--- A ping read while another task's frame is being written is answered by that task, right after it.
local function test_a_ping_read_within_a_write_is_answered_after_it()
  local stream = peer("\x89\x82\0\0\0\0hi", { 8, 0 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function()
    stream.meanwhile = nil
    local none, why = ws:receive(0)
    assert(none == nil and why.kind == "timeout" and ws.ended == nil, tostring(why))
  end
  Poll.run(function()
    assert(ws:send("a"))
    assert(stream.wrote == "\x81\1a\x8A\2hi", stream.wrote)
    local _, why = ws:receive()
    assert(why ~= nil and why.code == 1006, tostring(why))
  end)
  assert(stream.wrote == "\x81\1a\x8A\2hi", stream.wrote)
end

--- A task killed as it closes a connection whose write failed leaves none that waits its turn behind, and the stream
--- ended.
local function test_a_task_killed_in_a_slow_close_leaves_no_send_waiting()
  local _time <close> = HeldClock.hold()
  local stream = peer("", { 0 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function() assert(Clock.sleep(Clock.ms(10))) end
  stream.refusal = Failure.timeout("timed out")
  stream.ending = function() assert(Clock.sleep(Clock.ms(200))) end
  Poll.run(function()
    local first = Poll.spawn(function() local _, _ = ws:send("a") end)
    local late: Failure? = nil
    local second = Poll.spawn(function()
      local _, why = ws:send("b")
      late = why
    end)
    assert(Clock.sleep(Clock.ms(50)))
    first:kill()
    assert(second:join(Clock.seconds(1)))
    assert(late ~= nil and stream.closed and stream.wrote == "\x81\1a", tostring(late))
  end)
end

--- A close that waits for the task receiving returns once the connection is closed, and one killed as it closes it
--- leaves it closed.
local function test_a_close_returns_once_the_connection_is_closed()
  local _time <close> = HeldClock.hold()
  for _, kills in ipairs({ false, true }) do
    local stream = peer("\x88\x80\0\0\0\0", { 6 })
    local ws = WebSocket.over(stream, "server")
    stream.ending = function() assert(Clock.sleep(Clock.ms(200))) end
    stream.idle = function()
      assert(Clock.sleep(Clock.ms(20)))
      stream.idle = nil
    end
    Poll.run(function()
      local reading = Poll.spawn(function() local _, _ = ws:receive() end)
      assert(Clock.sleep(Clock.ms(10)))
      local closing = Poll.spawn(function()
        assert(ws:close())
        assert(stream.closed, "the close returned first")
      end)
      assert(Clock.sleep(Clock.ms(50)))
      assert(not stream.closed)
      if kills then reading:kill() end
      assert(closing:join(Clock.seconds(1)))
    end)
  end
end

--- A close asked for while the task receiving is inside a slow close of the connection returns once that is over, by its
--- end or by a kill of that task; one that is cancelled does not wait for it, and nor does one in a `<close>` handler of
--- a task being killed, which cannot.
local function test_a_close_waits_for_the_close_another_task_is_in()
  local _time <close> = HeldClock.hold()
  for _, how in ipairs({ "ends", "killed", "cancelled" }) do
    local stream = peer("\x88\x80\0\0\0\0", { 6 })
    local ws = WebSocket.over(stream, "server")
    stream.ending = function() assert(Clock.sleep(Clock.ms(200))) end
    Poll.run(function()
      local reading = Poll.spawn(function() local _, _ = ws:receive() end)
      assert(Clock.sleep(Clock.ms(50)))
      assert(ws.closed and not stream.closed, how)
      local closing = Poll.spawn(function()
        local ok, why = ws:close()
        if how == "cancelled" then
          assert(ok == nil and why.kind == "cancelled" and not stream.closed, how)
        else
          assert(ok and stream.closed, how .. ": the close returned first")
        end
      end)
      assert(Clock.sleep(Clock.ms(50)))
      if how == "killed" then reading:kill() end
      if how == "cancelled" then closing:cancel() end
      assert(closing:join(Clock.seconds(1)))
    end)
  end
end

--- The last case of the test above: the kill returns, and the other task's close goes on to its end.
local function test_a_close_in_a_killed_tasks_cleanup_waits_for_no_other()
  local _time <close> = HeldClock.hold()
  local stream = peer("\x88\x80\0\0\0\0", { 6 })
  local ws = WebSocket.over(stream, "server")
  stream.ending = function() assert(Clock.sleep(Clock.ms(200))) end
  local cleaned = false
  Poll.run(function()
    local reading = Poll.spawn(function() local _, _ = ws:receive() end)
    local held = Poll.spawn(function()
      local _over <close> = Defer.new(function() cleaned = ws:close() == true end)
      assert(Clock.sleep(Clock.seconds(1)))
    end)
    assert(Clock.sleep(Clock.ms(50)))
    assert(ws.closed and not stream.closed)
    held:kill()
    assert(cleaned and not stream.closed)
    assert(reading:join(Clock.seconds(1)))
    assert(stream.closed)
  end)
end

--- Where the close frame cannot be written, each of two closes says so.
local function test_each_close_whose_frame_is_refused_fails()
  local _time <close> = HeldClock.hold()
  local stream = peer("", { 0 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function() assert(Clock.sleep(Clock.ms(10))) end
  stream.idle = function() local _, _ = Clock.sleep(Clock.ms(5)) end
  stream.refusal = Failure.new("Broken pipe")
  local told: mut {string} = {}
  Poll.run(function()
    for _ = 1, 2 do
      Poll.spawn(function()
        local ok, why = ws:close()
        assert(ok == nil, "a close said it went")
        local words = tostring(why)
        told[#told + 1] = words
      end)
    end
  end)
  assert(#told == 2 and told[1]!:find("Broken pipe", 1, true) ~= nil and told[2]!:find("Broken pipe", 1, true) ~= nil,
    table.concat(told, "; "))
end

--- A peer that ends the connection as one close waits for a slow send, and a second close reads: neither close frame
--- went, and each close says so.
local function test_two_closes_of_an_ended_connection_fail()
  local _time <close> = HeldClock.hold()
  local stream = peer("", { 1 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function() assert(Clock.sleep(Clock.ms(100))) end
  stream.idle = function()
    assert(Clock.sleep(Clock.ms(20)))
    stream.idle = nil
  end
  local failed = 0
  Poll.run(function()
    Poll.spawn(function() local _, _ = ws:send("a") end)
    for _ = 1, 2 do
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(5)))
        local ok, _ = ws:close()
        assert(ok == nil, "a close said its frame went")
        failed = failed + 1
      end)
    end
  end)
  assert(failed == 2 and stream.wrote == "\x81\1a", tostring(failed))
end

--- A send that takes longer than `timeout_ns` in its two writes still answers a ping read meanwhile.
local function test_a_long_send_answers_a_ping()
  local _time <close> = HeldClock.hold()
  local stream = peer("\x89\2hi", { 4, 0 })
  local ws = WebSocket.over(stream, "client", { timeout_ns = Clock.ms(100) })
  stream.meanwhile = function() assert(Clock.sleep(Clock.ms(60))) end
  Poll.run(function()
    local sending = Poll.spawn(function() assert(ws:send(("x"):rep(9000))) end)
    assert(Clock.sleep(Clock.ms(1)))
    stream.idle = nil
    local reading = Poll.spawn(function()
      -- One read gives the ping; the next ones find nothing.
      local none, _ = ws:receive(0)
      assert(none == nil)
    end)
    assert(reading:join() and sending:join())
  end)
  local frames = frames_of(stream.wrote, true)
  assert(#frames == 2 and frames[2] == line("frame", 10, "hi"), table.concat(frames, "; "))
end

--- A close that finds the frame of another's cut off has sent none: it says so.
local function test_a_close_after_a_cut_one_fails()
  local _time <close> = HeldClock.hold()
  local stream = peer("", { 0 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function() assert(Clock.sleep(Clock.ms(100))) end
  stream.idle = function() local _, _ = Clock.sleep(Clock.ms(5)) end
  Poll.run(function()
    local first = Poll.spawn(function() local _, _ = ws:close() end)
    local late: Failure? = nil
    local second = Poll.spawn(function()
      local ok, why = ws:close()
      assert(ok == nil)
      late = why
    end)
    assert(Clock.sleep(Clock.ms(10)))
    first:kill()
    assert(second:join(Clock.seconds(1)))
    assert(late ~= nil and late!.message:find("cut off", 1, true) ~= nil, tostring(late))
  end)
end

--- An answer to a ping that a close got ahead of is dropped, and the peer's own close still heard.
local function test_a_close_ahead_of_a_pong_leaves_the_peers_close_to_hear()
  local _time <close> = HeldClock.hold()
  local stream = peer("\x89\x80\0\0\0\0\x88\x80\0\0\0\0", { 6 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function()
    stream.meanwhile = nil
    assert(Clock.sleep(Clock.ms(10)))
  end
  local kind = ""
  Poll.run(function()
    local closing = Poll.spawn(function()
      assert(ws:send("a"))
      assert(ws:close())
    end)
    -- Within the write of what it sends.
    assert(Clock.sleep(Clock.ms(1)))
    local message, why = ws:receive()
    kind = if message ~= nil then message.kind else tostring(why) end
    assert(closing:join())
  end)
  assert(kind == "close", kind)
end

--- The answer to the peer's close goes before the sends that wait their turn, which fail.
local function test_the_peers_close_is_answered_before_waiting_sends()
  local _time <close> = HeldClock.hold()
  local stream = peer("\x88\x80\0\0\0\0", { 6 })
  local ws = WebSocket.over(stream, "server")
  stream.meanwhile = function()
    stream.meanwhile = nil
    assert(Clock.sleep(Clock.ms(10)))
  end
  local refused = 0
  Poll.run(function()
    local sending: mut {Poll.Task} = {}
    for i, data in ipairs({ "a", "b", "c" }) do
      sending[i] = Poll.spawn(function()
        if (ws:send(data)) == nil then refused = refused + 1 end
      end)
    end
    assert(Clock.sleep(Clock.ms(1)))
    assert(assert(ws:receive()).kind == "close")
    for _, task in ipairs(sending) do
      assert(task:join())
    end
  end)
  assert(refused == 2 and stream.wrote == "\x81\1a\x88\0", stream.wrote)
end

--- A message of bytes that do not compress is taken at the limit, though it is longer on the wire.
local function test_compressed_messages_at_the_limit_are_taken()
  local parts: mut {string} = {}
  for i = 1, 2000 do
    parts[i] = Hash.digest("sha256", tostring(i))
  end
  local data = table.concat(parts)
  local sending = peer("", { 1 })
  local ws = WebSocket.over(sending, "server", { compress = "shared" })
  assert(ws:send(data, "binary"))
  assert(#sending.wrote > #data + 10)
  local other = WebSocket.over(peer(sending.wrote, { 4000 }), "client", { compress = "shared", max_message_bytes = #data })
  assert(assert(other:receive()).data == data)
  -- A peer with little memory keeps its stored blocks short.
  local blocks: mut {string} = {}
  for at = 1, #data, 120 do
    local piece = data:sub(at, at + 119)
    table.insert(blocks, string.pack("<BI2I2", 0, #piece, ~#piece & 0xFFFF) .. piece)
  end
  local short = table.concat(blocks) .. "\0"
  local frame = string.pack(">BBI8", 0xC2, 127, #short) .. short
  local third = WebSocket.over(peer(frame, { 4000 }), "client", { compress = "shared", max_message_bytes = #data })
  assert(assert(third:receive()).data == data)
end

--- A length near the largest integer is past every limit.
local function test_no_limit_takes_a_length_no_string_has()
  local ws = WebSocket.over(peer("\x82\x7F" .. string.pack(">i8", math.maxinteger), { 10 }), "client",
    { max_message_bytes = math.maxinteger })
  local _, why = ws:receive()
  assert(why ~= nil and why.code == 1009, tostring(why))
end

--- A closed socket says so, though no peer ended it.
local function test_a_socket_closed_here_has_ended()
  local stream = peer("", { 0 })
  local ws = WebSocket.over(stream, "client", { timeout_ns = 1 })
  local ok, why = ws:close()
  assert(ok == nil and why.kind == "timeout" and ws.ended ~= nil and stream.closed, tostring(why))
end

local function fuzz_a_socket_reads_any_peer_as_a_plain_reading_does(): Fuzz.Target
  return Fuzz.target({
    name = "websocket frames cut anywhere",
    requires = { "text", "binary", "fragments joined", "a pong", "closed", "failed 1002", "failed 1006", "failed 1007",
      "failed 1009", "gave up and went on" },
    gen = function(src: Fuzz.Source): string
      local side = Fuzz.pick(src, { "server", "client" })
      return Fuzz.pack({ side, Fuzz.pick(src, { "50", "100000", "8", "8" }), draw_cuts(src),
        draw_stream(src, side == "server") })
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local side: WebSocket.End = if fields[1] == "client" then "client" else "server" end
      local max = assert(math.tointeger(tonumber(fields[2])))
      local text = fields[4]!
      for _, cuts in ipairs({ cuts_of(fields[3]!), { 0 }, { #text + 1 } }) do
        for _, hurried in ipairs({ false, true }) do
          local ok, why = reads_as_plain(side, text, max, cuts, hurried)
          if not ok then
            return false, ("cut by %s%s: %s"):format(table.concat(cuts, ","), if hurried then ", hurried" else "" end, why)
          end
        end
      end
      return true, ""
    end,
  })
end

--- What a socket that takes compressed messages of `max` bytes hears of `text`, cut by `cuts`, and what it wrote.
local function heard_packed(side: WebSocket.End, compress: WebSocket.Compression, text: string, max: integer,
                            cuts: {integer}): {string}
  local stream = peer(text, cuts)
  local ws = WebSocket.over(stream, side, { max_message_bytes = max, compress = compress })
  local out: mut {string} = {}
  while true do
    local message, why = received(ws, true)
    if message == nil then
      table.insert(out, "failed " .. tostring(why.code))
      break
    end
    assert(#message.data <= max, "a message is past the limit")
    assert(message.kind ~= "text" or utf8.len(message.data) ~= nil, "text is not UTF-8")
    table.insert(out, line(message.kind, message.code, message.data))
    if message.kind == "close" then break end
  end
  assert(stream.closed, "the stream is left open")
  table.insert(out, table.concat(frames_of(stream.wrote, side == "client"), "\n"))
  return out
end

--- Deflate data no compressor of ours writes: stored blocks, a stream ended within its message with nothing, a byte or
--- another stream after it, a reference to before the first byte, and a block of the type that is none.
local BLOCKS <const>: {string} = { "\0\5\0\250\255Hello\0", "\xf3\x48\xcd\xc9\xc9\7\0\0", "\xf3\x48\xcd\xc9\xc9\7\0",
  "\3\0\3\0\0", "\xf2\0\x11\0\0", "\7", "", "\0" }

local function fuzz_compressed_messages_read_alike_however_cut(): Fuzz.Target
  return Fuzz.target({
    name = "websocket compressed frames",
    requires = { "text", "binary", "failed 1007", "failed 1009" },
    gen = function(src: Fuzz.Source): string
      local side: WebSocket.End = if src:int(0, 1) == 0 then "server" else "client" end
      local compress: WebSocket.Compression = if src:int(0, 1) == 0 then "alone" else "shared" end
      -- What the other end sends, compressed, and at times frames of other blocks or changed bytes.
      local sending = peer("", { 1 })
      local ws = WebSocket.over(sending, if side == "server" then "client" else "server" end, { compress = compress })
      local out: mut {string} = {}
      while Fuzz.more(src, #out, 6) do
        if src:int(0, 6) == 6 then
          local packed = Fuzz.pick(src, BLOCKS)
          local frame = draw_frame(src, side == "server", src:int(1, 2), true, packed)
          table.insert(out, string.char(frame:byte(1)! ~ 0x40) .. frame:sub(2))
        else
          local data = Fuzz.pick(src, PIECES):rep(Fuzz.pick(src, { 1, 1, 3, 200 }))
          assert(ws:send(data, if utf8.len(data) ~= nil then "text" else "binary" end))
          -- The client's masks are drawn from no seed, so its frames are written again.
          local frame = assert(plain_frame(sending.wrote, 1, side == "server", math.maxinteger, true))
          local first = sending.wrote:byte(1)!
          sending.wrote = ""
          local size = #frame.payload
          local mask = if side == "server" then 0x80 else 0 end
          local head = if size > 125 then string.pack(">BBI2", first, mask | 126, size)
            else string.pack("BB", first, mask | size) end
          table.insert(out, head .. (if mask ~= 0 then "\1\2\3\4" .. masked(frame.payload, "\1\2\3\4") else frame.payload end))
        end
      end
      local text = table.concat(out)
      if src:int(0, 1) == 1 then text = Fuzz.mutate(src, text, 3) end
      return Fuzz.pack({ side, compress, Fuzz.pick(src, { "100", "300", "100000" }), draw_cuts(src), text })
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local side: WebSocket.End = if fields[1] == "client" then "client" else "server" end
      local compress: WebSocket.Compression = if fields[2] == "shared" then "shared" else "alone" end
      local max = assert(math.tointeger(tonumber(fields[3])))
      local text = fields[5]!
      local whole = heard_packed(side, compress, text, max, { #text + 1 })
      for _, told in ipairs(whole) do
        Fuzz.label((told:match("^failed %d+")) or told:match("^%l+") or "wrote nothing")
      end
      local trouble = differs("message", heard_packed(side, compress, text, max, cuts_of(fields[4]!)), whole)
      return trouble == "", trouble
    end,
  })
end

local function fuzz_what_one_end_sends_the_other_reads(): Fuzz.Target
  return Fuzz.target({
    name = "websocket messages read back",
    requires = { "from the client", "from the server", "over 125 bytes", "over 65535 bytes", "plain", "alone", "shared" },
    gen = function(src: Fuzz.Source): string
      local fields: mut {string} = { Fuzz.pick(src, { "client", "server" }), draw_cuts(src),
        Fuzz.pick(src, { "plain", "alone", "shared" }) }
      while Fuzz.more(src, #fields - 3, 5) do
        local times = Fuzz.pick(src, { 1, 1, 1, 125, 126, 127, 300, 65535, 65536 })
        fields[#fields + 1] = if times == 1 then Fuzz.bytes(src, 20) else Fuzz.pick(src, { "a", "\200" }):rep(times) end
      end
      return Fuzz.pack(fields)
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local from: WebSocket.End = if fields[1] == "client" then "client" else "server" end
      Fuzz.label("from the " .. from)
      local sending = peer("", { 1 })
      local compress: WebSocket.Compression? = if fields[3] == "alone" then "alone"
        elseif fields[3] == "shared" then "shared" else nil end
      Fuzz.label(fields[3]!)
      local ws = WebSocket.over(sending, from, { compress = compress })
      local want: mut {string} = {}
      for i = 4, #fields do
        local data = fields[i]!
        local kind = if utf8.len(data) ~= nil then "text" else "binary" end
        assert(ws:send(data, kind))
        want[#want + 1] = line(kind, nil, data)
        if #data > 125 then Fuzz.label("over 125 bytes") end
        if #data > 65535 then Fuzz.label("over 65535 bytes") end
      end
      -- Small cuts of a large stream cost a read a byte.
      local cuts = if #sending.wrote > 4096 then { 4000, 7 } else cuts_of(fields[2]!) end
      local other = WebSocket.over(peer(sending.wrote, cuts), if from == "client" then "server" else "client" end,
        { compress = compress })
      local got: mut {string} = {}
      while true do
        local message, why = other:receive()
        if message == nil then
          if why.code ~= 1006 then return false, tostring(why) end
          break
        end
        got[#got + 1] = line(message.kind, message.code, message.data)
      end
      local trouble = differs("message", got, want)
      return trouble == "", trouble
    end,
  })
end
