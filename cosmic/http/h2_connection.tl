--- What HTTP/2's two sides do alike with a connection (RFC 9113): the
--- frames to write, the windows, the peer's SETTINGS, header blocks and
--- control frames. [`cosmic.http.h2`]'s client and the server's
--- [`cosmic.http.h2_server`] each hold a [`h2_connection.Core`] and say
--- through a [`h2_connection.Role`] what a header list, a body and the
--- end of a stream mean to them.
---
--- Frames that make work and no progress -- SETTINGS, PING, PRIORITY, an
--- empty DATA or CONTINUATION, a frame of a type RFC 9113 does not name --
--- spend from a budget that refills with time, past which the connection
--- ends with ENHANCE_YOUR_CALM (CVE-2019-9512, CVE-2019-9515,
--- CVE-2019-9518).

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local h2_rules = require("cosmic.http.h2_rules")
local Hpack = require("cosmic.http.hpack")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")

local record h2_connection
  --- How many bytes of a body may wait to be written before what sends
  --- it waits for them to go: the window alone could let it queue a
  --- gigabyte.
  QUEUED_MOST: integer

  --- One frame: its type, flags, stream and payload as sent, padding
  --- and all.
  record Frame
    --- The frame's type: [`cosmic.http.h2`]'s DATA, HEADERS, ...
    type: integer
    --- Its flags: [`cosmic.http.h2`]'s END_STREAM, ACK, ...
    flags: integer
    --- Its stream, 0 for the connection.
    stream: integer
    --- Its payload.
    payload: string
  end

  --- The frames of a Reader, one at a time: what [`cosmic.http.h2`]'s `frames` returns.
  interface Frames
    --- The next frame, `false` where the Reader ended between frames,
    --- or nil and a [`Failure`]: the Reader's own, one with `code`
    --- FRAME_SIZE_ERROR for a frame past the most, or one for a
    --- Reader that ended inside a frame. A Reader's failure of kind
    --- "timeout" or "cancelled" leaves the frames usable: what was read
    --- of a frame is kept.
    next: function(self: Frames): (h2_connection.Frame | false) | (nil, Failure)
    --- Sets the largest payload a frame may have.
    set_max: function(self: Frames, max_size: integer)
  end

  --- A connection error: its code and words.
  record Fault
    --- Its error code.
    code: integer
    --- What the peer did.
    words: string
  end

  --- The windows of a stream.
  record Flow
    --- What this side may still send on it.
    mut send_window: integer
    --- What the peer may still send on it.
    mut receive_window: integer
    --- What was read of it and not yet given back.
    mut unacked: integer
  end

  --- What the core knows of a stream.
  interface Exchange
    --- Its identifier.
    id: integer
    --- Its windows.
    flow: h2_connection.Flow
  end

  --- The state of one connection.
  record Core<X is h2_connection.Exchange>
    --- Whether the peer is a client: it opens the streams, and what it
    --- does to one that ended is charged to the budget.
    serving: boolean
    --- The HPACK state of what this side sends.
    encoder: Hpack.Encoder
    --- The HPACK state of what the peer sends.
    decoder: Hpack.Decoder
    --- The largest header list the peer may send.
    max_list: integer
    --- The streams frames still go to, by identifier.
    streams: mut {integer: X}
    --- The peer's SETTINGS_INITIAL_WINDOW_SIZE.
    mut peer_window: integer
    --- The peer's SETTINGS_MAX_FRAME_SIZE.
    mut peer_frame_size: integer
    --- The peer's SETTINGS_MAX_CONCURRENT_STREAMS.
    mut peer_streams: integer
    --- The windows of the connection.
    flow: h2_connection.Flow
    --- The connection's receive window, as given.
    window: integer
    --- Each stream's receive window, as given.
    stream_window: integer
    --- Frames to write, which the writer task joins.
    mut queue: mut {string}
    --- The size of `queue`.
    mut queued: integer
    --- Wakes the writer task.
    mut wake_writer: Poll.Notifier
    --- Woken as `queue` drains.
    mut room: Poll.Notifier
    --- Whether the peer's first frame, its SETTINGS, has come.
    mut greeted: boolean
    --- When the peer's last frame was read, or the connection made.
    mut heard_ns: integer
    --- Whether [`h2_connection.read`] is to return, the connection still
    --- open and no frame lost.
    mut stopping: boolean
    --- Why the connection ended.
    mut failed?: Failure
    --- The stream of the header block being read, 0 for none.
    mut block_stream: integer
    --- The parts of the header block so far.
    mut block_parts: mut {string}
    --- Their size, each frame's head counted.
    mut block_size: integer
    --- Whether the block's HEADERS ended the stream.
    mut block_ends: boolean
    --- What is left of the budget, as of `tokens_at`.
    mut tokens: number
    --- See `tokens`.
    mut tokens_at: integer
    --- How many frames the peer may send past the budget: one for each
    --- frame of a body the client sent, which some servers (gRPC's)
    --- answer with a PING.
    mut owed: integer
  end

  --- What each side does its own way. An `on_` function acts on what its
  --- frame carried, checked, and gives the connection error it makes.
  interface Role<X is h2_connection.Exchange>
    --- Whether no stream `id` was opened yet.
    idle: function(self: Role<X>, id: integer): boolean
    --- The header list of stream `id`: nil fields and why for one past the most.
    on_block: function(self: Role<X>, id: integer, fields: {Hpack.Field}?, why: Failure?, ends: boolean): h2_connection.Fault?
    --- `data` of a body, in a frame that took `length` of the connection's window.
    on_body: function(self: Role<X>, id: integer, data: string, length: integer, ends: boolean): h2_connection.Fault?
    --- The peer reset `x`.
    on_reset: function(self: Role<X>, x: X, code: integer)
    --- The echo of a PING: false where this side waits for none like it.
    on_pong: function(self: Role<X>, payload: string): boolean
    --- The peer opens or takes no stream past `last`.
    on_goaway: function(self: Role<X>, last: integer, code: integer, debug: string)
    --- The peer's windows let more be sent.
    on_room: function(self: Role<X>)
    --- A read of the connection timed out; `again` where the one before it did too.
    on_quiet: function(self: Role<X>, again: boolean)
    --- The peer closed the connection.
    on_end: function(self: Role<X>)
    --- Resets `x` for what the peer did.
    abort: function(self: Role<X>, x: X, code: integer, words: string)
    --- Sends GOAWAY for what the peer did, and ends the connection.
    break_off: function(self: Role<X>, code: integer, words: string)
    --- Ends the connection.
    fail: function(self: Role<X>, why: Failure)
  end
end

local START_FRAME_SIZE <const> = h2_rules.START_FRAME_SIZE
local MOST_WINDOW <const> = h2_rules.MOST_WINDOW
local HEAD_BYTES <const> = h2_rules.HEAD_BYTES

-- RFC 9113's numbers, as [`cosmic.http.h2`] documents them: that module
-- requires this one.
local DATA <const>, HEADERS <const>, PRIORITY <const>, RST_STREAM <const>, SETTINGS <const> = 0x0, 0x1, 0x2, 0x3, 0x4
local PUSH_PROMISE <const>, PING <const>, GOAWAY <const>, WINDOW_UPDATE <const>, CONTINUATION <const> = 0x5, 0x6, 0x7, 0x8, 0x9
local END_STREAM <const>, ACK <const>, END_HEADERS <const>, PADDED <const>, PRIORITY_FLAG <const> = 0x1, 0x1, 0x4, 0x8, 0x20
local PROTOCOL_ERROR <const>, FLOW_CONTROL_ERROR <const>, FRAME_SIZE_ERROR <const> = 0x1, 0x3, 0x6
local COMPRESSION_ERROR <const>, ENHANCE_YOUR_CALM <const> = 0x9, 0xb

h2_connection.QUEUED_MOST = 256 * 1024
--- How many before the reader stops reading until they go: what it
--- answers (PING and SETTINGS ACKs, WINDOW_UPDATE, RST_STREAM) would
--- otherwise pile up without end from a peer that sends and does not
--- read (CVE-2019-9512, CVE-2019-9515). Above QUEUED_MOST, so a body
--- queued to its most does not stop the reader.
local REPLIES_MOST <const> = 2 * h2_connection.QUEUED_MOST
--- The frames that make work and no progress a peer may send at once,
--- and how many more it may send each second.
local BUDGET_MOST <const> = 1000
local BUDGET_PER_SECOND <const> = 100
--- A client's WINDOW_UPDATE below this many bytes spends from the budget.
local SMALL_CREDIT <const> = 1024

--- The state of a connection that has sent nothing: `max_list` is the
--- largest header list the peer may send, `window` and `stream_window`
--- the receive windows this side gives the connection and each stream.
function h2_connection.new<X is h2_connection.Exchange>(serving: boolean, max_list: integer, window: integer, stream_window: integer): h2_connection.Core<X>
  return {
    serving = serving, encoder = Hpack.encoder(), decoder = Hpack.decoder({ max_list_bytes = max_list }), max_list = max_list,
    streams = {}, peer_window = h2_rules.START_WINDOW, peer_frame_size = START_FRAME_SIZE, peer_streams = math.maxinteger,
    flow = { send_window = h2_rules.START_WINDOW, receive_window = window, unacked = 0 },
    window = window, stream_window = stream_window, queue = {}, queued = 0,
    wake_writer = Poll.notifier(), room = Poll.notifier(), greeted = false, heard_ns = Clock.monotonic_ns(), stopping = false, failed = nil,
    block_stream = 0, block_parts = {}, block_size = 0, block_ends = false,
    tokens = BUDGET_MOST, tokens_at = Clock.monotonic_ns(), owed = 0,
  }
end

local function fault(code: integer, words: string): h2_connection.Fault
  return { code = code, words = words }
end

--- The bytes of a frame.
function h2_connection.frame(kind: integer, flags: integer, stream: integer, payload: string): string
  return string.pack(">I3BBI4", #payload, kind, flags, stream) .. payload
end

local frame_bytes <const> = h2_connection.frame

--- Queues `bytes` for the writer task.
function h2_connection.enqueue<X is h2_connection.Exchange>(c: h2_connection.Core<X>, bytes: string)
  local queue = c.queue
  queue[#queue + 1] = bytes
  c.queued = c.queued + #bytes
  c.wake_writer:notify_one()
end

local enqueue <const> = h2_connection.enqueue

--- Queues bytes `from` through `to` of `text` as a DATA frame of stream `id`; `ends` where it ends the stream.
function h2_connection.send_data_frame<X is h2_connection.Exchange>(c: h2_connection.Core<X>, id: integer, text: string, from: integer, to: integer, ends: boolean)
  enqueue(c, string.pack(">I3BBI4", to - from + 1, DATA, if ends then END_STREAM else 0 end, id))
  if to >= from then
    enqueue(c, if from == 1 and to == #text then text else text:sub(from, to) end)
  end
end

--- Queues a RST_STREAM of stream `id`.
function h2_connection.send_reset<X is h2_connection.Exchange>(c: h2_connection.Core<X>, id: integer, code: integer)
  enqueue(c, frame_bytes(RST_STREAM, 0, id, string.pack(">I4", code)))
end

--- Queues `fields` as the header block of stream `id`, in frames the
--- peer takes; `ends` where no body follows.
function h2_connection.send_block<X is h2_connection.Exchange>(c: h2_connection.Core<X>, id: integer, fields: {Hpack.Field}, ends: boolean)
  local block = c.encoder:encode(fields)
  local size = c.peer_frame_size
  local first = (if #block <= size then END_HEADERS else 0 end) | (if ends then END_STREAM else 0 end)
  enqueue(c, frame_bytes(HEADERS, first, id, block:sub(1, size)))
  for at = size + 1, #block, size do
    local stop = at + size - 1
    enqueue(c, frame_bytes(CONTINUATION, if stop >= #block then END_HEADERS else 0 end, id, block:sub(at, stop)))
  end
end

--- Gives the peer `n` more bytes of `flow`'s receive window, the
--- connection's own for `id` 0: once half of it is to be given.
function h2_connection.give_back<X is h2_connection.Exchange>(c: h2_connection.Core<X>, flow: h2_connection.Flow, id: integer, n: integer)
  if n <= 0 or c.failed ~= nil then return end
  flow.unacked = flow.unacked + n
  if flow.unacked >= (if id == 0 then c.window else c.stream_window end) // 2 then
    enqueue(c, frame_bytes(WINDOW_UPDATE, 0, id, string.pack(">I4", flow.unacked)))
    flow.receive_window = flow.receive_window + flow.unacked
    flow.unacked = 0
  end
end

--- Spends one of the budget: nil, or the fault once it is spent.
function h2_connection.spend<X is h2_connection.Exchange>(c: h2_connection.Core<X>): h2_connection.Fault?
  if c.owed > 0 then
    c.owed = c.owed - 1
    return nil
  end
  local now = Clock.monotonic_ns()
  c.tokens = math.min(BUDGET_MOST, c.tokens + ((now - c.tokens_at) * BUDGET_PER_SECOND) / 1e9)
  c.tokens_at = now
  c.tokens = c.tokens - 1
  if c.tokens < 0 then
    return fault(ENHANCE_YOUR_CALM, "more frames that do no work than the " .. (if c.serving then "server" else "client" end) .. " takes")
  end
  return nil
end

local spend <const> = h2_connection.spend

--- `payload` without its padding, where `flags` say it
--- has some, and without the 5 bytes of a HEADERS's priority; or nil
--- where the padding is past it.
local function unpadded(payload: string, flags: integer, kind: integer): string?
  local from, pad = 1, 0
  if (flags & (PADDED | PRIORITY_FLAG)) == 0 then return payload end
  if (flags & PADDED) ~= 0 then
    local given = payload:byte(1)
    if given == nil then return nil end
    from, pad = 2, given
  end
  if kind == HEADERS and (flags & PRIORITY_FLAG) ~= 0 then from = from + 5 end
  if from - 1 + pad > #payload then return nil end
  return payload:sub(from, #payload - pad)
end

--- Decodes the header block now whole and hands it to `role`.
local function end_block<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>): h2_connection.Fault?
  local id, ends = c.block_stream, c.block_ends
  local block = table.concat(c.block_parts)
  c.block_stream, c.block_parts, c.block_size = 0, {}, 0
  local fields, why = c.decoder:decode(block)
  if fields == nil and why.code == Hpack.MALFORMED then
    return fault(COMPRESSION_ERROR, why.message)
  end
  return role:on_block(id, fields, why, ends)
end

--- Takes the part `text` of a header block, from a frame of `size`
--- bytes past its head. Each frame counts its head too, so a flood of
--- empty CONTINUATIONs meets the bound as surely as a long block
--- (CVE-2023-45288, CVE-2024-27316); a block past it decodes to more
--- than the list allows, or is a peer making this side hold it.
local function add_block<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, text: string, size: integer, flags: integer): h2_connection.Fault?
  c.block_size = c.block_size + HEAD_BYTES + size
  local most = 2 * c.max_list + START_FRAME_SIZE
  if c.block_size > most then
    return fault(ENHANCE_YOUR_CALM, "a header block is past " .. String.counted(most, "byte"))
  end
  if text ~= "" then
    local parts = c.block_parts
    parts[#parts + 1] = text
  end
  if (flags & END_HEADERS) ~= 0 then return end_block(c, role) end
  return nil
end

local function on_headers<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if f.stream == 0 then return fault(PROTOCOL_ERROR, "HEADERS on stream 0") end
  if if c.serving then f.stream % 2 == 0 else role:idle(f.stream) end then
    return fault(PROTOCOL_ERROR, "HEADERS on a stream no client opened")
  end
  if (f.flags & PADDED) ~= 0 and f.payload == "" then
    return fault(FRAME_SIZE_ERROR, "a padded HEADERS with no payload")
  end
  local text = unpadded(f.payload, f.flags, HEADERS)
  if text == nil then return fault(PROTOCOL_ERROR, "HEADERS's padding is past its payload") end
  c.block_stream, c.block_ends = f.stream, (f.flags & END_STREAM) ~= 0
  return add_block(c, role, text, #f.payload, f.flags)
end

local function on_continuation<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if c.block_stream == 0 or f.stream ~= c.block_stream then
    return fault(PROTOCOL_ERROR, "CONTINUATION outside a header block")
  end
  if #f.payload == 0 and (f.flags & END_HEADERS) == 0 then
    local spent = spend(c)
    if spent ~= nil then return spent end
  end
  return add_block(c, role, f.payload, #f.payload, f.flags)
end

local function on_data<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if f.stream == 0 then return fault(PROTOCOL_ERROR, "DATA on stream 0") end
  if role:idle(f.stream) then return fault(PROTOCOL_ERROR, "DATA on an idle stream") end
  local length = #f.payload
  if length > c.flow.receive_window then
    return fault(FLOW_CONTROL_ERROR, "DATA past the connection's window")
  end
  c.flow.receive_window = c.flow.receive_window - length
  local data = unpadded(f.payload, f.flags, DATA)
  if data == nil then return fault(PROTOCOL_ERROR, "DATA's padding is past its payload") end
  local ends = (f.flags & END_STREAM) ~= 0
  if data == "" and not ends then
    local spent = spend(c)
    if spent ~= nil then return spent end
  end
  return role:on_body(f.stream, data, length, ends)
end

local function on_settings<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if f.stream ~= 0 then return fault(PROTOCOL_ERROR, "SETTINGS on a stream") end
  if (f.flags & ACK) ~= 0 then
    if #f.payload ~= 0 then return fault(FRAME_SIZE_ERROR, "a SETTINGS ACK with a payload") end
    -- TODO: end the connection with SETTINGS_TIMEOUT when the peer does
    -- not ACK this side's SETTINGS in time (RFC 9113 6.5.3); a server
    -- that never does is now found only by the PING a quiet read sends,
    -- where the connection has a read limit.
    return spend(c)
  end
  if #f.payload % 6 ~= 0 then
    return fault(FRAME_SIZE_ERROR, "SETTINGS of a length not a multiple of 6")
  end
  -- The frame is charged, and each setting past its first: one frame
  -- may hold thousands.
  local spent = spend(c)
  if spent ~= nil then return spent end
  -- TODO: keep SETTINGS_MAX_HEADER_LIST_SIZE and refuse a request whose
  -- header list passes it, as Go's transport does, rather than send it
  -- for the server to refuse.
  for at = 1, #f.payload, 6 do
    if at > 1 then
      spent = spend(c)
      if spent ~= nil then return spent end
    end
    local id, value = string.unpack(">I2I4", f.payload, at)
    if id == h2_rules.HEADER_TABLE_SIZE then
      c.encoder:limit(value)
    elseif id == h2_rules.ENABLE_PUSH then
      if value > 1 then
        return fault(PROTOCOL_ERROR, "SETTINGS_ENABLE_PUSH is " .. tostring(value))
      end
    elseif id == h2_rules.MAX_CONCURRENT_STREAMS then
      c.peer_streams = value
    elseif id == h2_rules.INITIAL_WINDOW_SIZE then
      if value > MOST_WINDOW then
        return fault(FLOW_CONTROL_ERROR, "SETTINGS_INITIAL_WINDOW_SIZE is past 2^31-1")
      end
      local delta = value - c.peer_window
      c.peer_window = value
      for _, x in pairs(c.streams) do
        x.flow.send_window = x.flow.send_window + delta
        if x.flow.send_window > MOST_WINDOW then
          return fault(FLOW_CONTROL_ERROR, "a stream's window is past 2^31-1")
        end
      end
    elseif id == h2_rules.MAX_FRAME_SIZE then
      if value < START_FRAME_SIZE or value > h2_rules.MOST_FRAME_SIZE then
        return fault(PROTOCOL_ERROR, "SETTINGS_MAX_FRAME_SIZE is " .. tostring(value))
      end
      c.peer_frame_size = value
    end
  end
  enqueue(c, frame_bytes(SETTINGS, ACK, 0, ""))
  role:on_room()
  return nil
end

local function on_window_update<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if #f.payload ~= 4 then return fault(FRAME_SIZE_ERROR, "a WINDOW_UPDATE not 4 bytes long") end
  local increment = string.unpack(">I4", f.payload) & MOST_WINDOW
  if f.stream == 0 and increment == 0 then return fault(PROTOCOL_ERROR, "a WINDOW_UPDATE of 0") end
  -- A small credit makes as much work as a large one: it is charged. A
  -- server's is not: some give back each read of a body, however small.
  if c.serving and increment < SMALL_CREDIT then
    local spent = spend(c)
    if spent ~= nil then return spent end
  end
  local flow = c.flow
  if f.stream ~= 0 then
    if role:idle(f.stream) then return fault(PROTOCOL_ERROR, "WINDOW_UPDATE on an idle stream") end
    local x = c.streams[f.stream]
    if x == nil then return if c.serving then spend(c) else nil end end
    if increment == 0 then
      role:abort(x, PROTOCOL_ERROR, "a WINDOW_UPDATE of 0")
      return nil
    end
    flow = x.flow
    if flow.send_window + increment > MOST_WINDOW then
      role:abort(x, FLOW_CONTROL_ERROR, "the stream's window is past 2^31-1")
      return nil
    end
  elseif flow.send_window + increment > MOST_WINDOW then
    return fault(FLOW_CONTROL_ERROR, "the connection's window is past 2^31-1")
  end
  local was = flow.send_window
  flow.send_window = was + increment
  -- Only a body out of window waits on one.
  if was <= 0 then role:on_room() end
  return nil
end

local function on_rst_stream<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if #f.payload ~= 4 then return fault(FRAME_SIZE_ERROR, "a RST_STREAM not 4 bytes long") end
  if f.stream == 0 or role:idle(f.stream) then
    return fault(PROTOCOL_ERROR, "RST_STREAM on an idle stream")
  end
  if c.serving then
    local spent = spend(c)
    if spent ~= nil then return spent end
  end
  local x = c.streams[f.stream]
  if x ~= nil then role:on_reset(x, (string.unpack(">I4", f.payload))) end
  return nil
end

local function on_ping<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  if f.stream ~= 0 then return fault(PROTOCOL_ERROR, "PING on a stream") end
  if #f.payload ~= 8 then return fault(FRAME_SIZE_ERROR, "a PING not 8 bytes long") end
  if (f.flags & ACK) ~= 0 and role:on_pong(f.payload) then return nil end
  local spent = spend(c)
  if spent ~= nil then return spent end
  if (f.flags & ACK) == 0 then enqueue(c, frame_bytes(PING, ACK, 0, f.payload)) end
  return nil
end

--- Acts on one frame: nil, or the connection error it makes.
local function on_frame<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, f: h2_connection.Frame): h2_connection.Fault?
  local kind = f.type
  if c.block_stream ~= 0 and kind ~= CONTINUATION then
    return fault(PROTOCOL_ERROR, "a header block is cut by another frame")
  end
  if kind == DATA then return on_data(c, role, f) end
  if kind == HEADERS then return on_headers(c, role, f) end
  if kind == CONTINUATION then return on_continuation(c, role, f) end
  if kind == SETTINGS then return on_settings(c, role, f) end
  if kind == WINDOW_UPDATE then return on_window_update(c, role, f) end
  if kind == PING then return on_ping(c, role, f) end
  if kind == RST_STREAM then return on_rst_stream(c, role, f) end
  if kind == GOAWAY then
    if f.stream ~= 0 then return fault(PROTOCOL_ERROR, "GOAWAY on a stream") end
    if #f.payload < 8 then return fault(FRAME_SIZE_ERROR, "a GOAWAY shorter than 8 bytes") end
    local last, code = string.unpack(">I4I4", f.payload)
    role:on_goaway(last & h2_rules.MOST_STREAM, code, f.payload:sub(9))
    return nil
  end
  if kind == PUSH_PROMISE then
    return fault(PROTOCOL_ERROR, "PUSH_PROMISE, which this side does not take")
  end
  if kind == PRIORITY then
    if f.stream == 0 then return fault(PROTOCOL_ERROR, "PRIORITY on stream 0") end
    local x = c.streams[f.stream]
    if #f.payload ~= 5 and x ~= nil then
      role:abort(x, FRAME_SIZE_ERROR, "a PRIORITY not 5 bytes long")
    end
  end
  -- PRIORITY and types RFC 9113 does not name are ignored.
  return spend(c)
end

--- Reads `frames` until the connection ends, or `stopping` is set and
--- the task cancelled. A peer that sends and does not read what it is
--- answered is read no further until it does, for at most `patience_ns`
--- (no limit when nil).
function h2_connection.read<X is h2_connection.Exchange>(c: h2_connection.Core<X>, role: h2_connection.Role<X>, frames: h2_connection.Frames, patience_ns?: integer)
  local peer = if c.serving then "client" else "server" end
  local quiet = false
  while c.failed == nil and not c.stopping do
    while c.queued >= REPLIES_MOST and c.failed == nil do
      local ok, late = c.room:wait(patience_ns)
      if not ok then
        if c.failed == nil and not c.stopping then role:fail(late) end
        return
      end
    end
    if c.failed ~= nil then return end
    local f, why = frames:next()
    if c.failed ~= nil then return end
    if f == nil then
      if c.stopping and why.kind == "cancelled" then return end
      if why.kind == "timeout" then
        role:on_quiet(quiet)
        quiet = true
      elseif why.kind == "library" and why.code == FRAME_SIZE_ERROR then
        role:break_off(FRAME_SIZE_ERROR, (why.message:gsub("^h2: ", "")))
      else
        role:fail(why)
      end
    elseif f == false then
      role:on_end()
    elseif not c.greeted and (f.type ~= SETTINGS or (f.flags & ACK) ~= 0) then
      role:break_off(PROTOCOL_ERROR, "the " .. peer .. "'s first frame is not its SETTINGS")
    else
      c.greeted, c.heard_ns, quiet = true, Clock.monotonic_ns(), false
      local trouble = on_frame(c, role, f)
      if trouble ~= nil then role:break_off(trouble.code, trouble.words) end
    end
  end
end

return h2_connection
