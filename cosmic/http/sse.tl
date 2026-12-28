--- Server-sent events (the `text/event-stream` format). [`Sse.read`] hands each event on as it arrives,
--- [`Sse.events`] reads a whole stream, and [`Sse.format`] writes one event. [`cosmic.web.sse`] serves streams and
--- fans events out. This module does not depend on it.
---
---     local response <close> = assert(Http.open(url, { timeout_ns = Clock.seconds(30) }))
---     assert(Sse.read(function(): (string | false) | (nil, Failure) return response:read() end,
---       function(event: Sse.Received): (boolean) | (nil, Failure) print(event.event, event.data); return true end))
--- @public
--- @computes

local Failure = require("cosmic.failure")

local record Sse
  --- One event. Every field is optional. A field that holds a line ending where the wire format cannot carry it
  --- raises in [`Sse.format`].
  record Event
    --- The `id:` field. The client echoes the last id it saw in `Last-Event-ID`. Must not hold CR, LF or NUL
    --- (raises). An empty id resets the client's id.
    id?: string
    --- The `event:` field (a client sees "message" when absent). htmx's `sse-swap="name"` listens for it. Must not
    --- hold CR, LF or NUL (raises, as a browser drops an event whose name holds NUL).
    event?: string
    --- The `data:` field. Any line ending (LF, CR, CRLF) splits it into separate `data:` lines, which a client
    --- rejoins with LF. For htmx, this is an HTML fragment. A client drops an event that has no data.
    data?: string
    --- The `retry:` field: the client's reconnection delay in milliseconds. Set nil or 0 for none. Any other value
    --- that is not a positive integer raises.
    retry_ms?: integer
    --- A comment (`: text` lines), which a client ignores: a heartbeat.
    comment?: string
  end

  --- One event as a client reads it, from [`Sse.read`] and
  --- [`Sse.events`]: always with data, as the format drops an event with
  --- no `data:` line.
  ---
  --- A client that reconnects waits `retry_ms` and sends the last `id` it saw as the `Last-Event-ID` header, so the
  --- server can resume from there. Both values arrive with the next event that has data. A stream that ends before an
  --- event with data reports neither.
  record Received
    --- The `event:` field; "message" when it has none.
    event: string
    --- The `data:` lines, joined by newlines.
    data: string
    --- The last id the stream sent, with this event or an earlier one. It is nil if the stream has sent none, and ""
    --- if the stream cleared it.
    id?: string
    --- The last delay the stream asked for (`retry:`), in milliseconds, or nil if it has asked for none.
    retry_ms?: integer
  end

  --- What [`Sse.read`] takes.
  record ReadOptions
    --- The maximum bytes to buffer for an incomplete event, including line endings and field names (4 MiB when nil).
    --- Each read chunk is taken whole, so the buffer may exceed this limit by up to one chunk. Completed events in
    --- that chunk are handed on before the read fails.
    max_bytes?: integer
    --- When true, hands on an incomplete event at the end of the stream (one with no trailing blank line), which the
    --- format normally drops. `act` receives it like any other event, but any failure or stop that `act` returns for
    --- it is ignored.
    partial?: boolean
  end
end

--- The default maximum bytes a read buffers for an incomplete event.
local DEFAULT_READ_BYTES <const> = 4 * 1024 * 1024

--- The byte order mark a stream may start with (U+FEFF in UTF-8).
local BOM <const> = "\239\187\191"

--- Returns `text` with every CRLF and CR replaced by LF.
local function unified(text: string): string
  if text:find("\r", 1, true) == nil then return text end
  return (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

--- Stream state that persists across events until the stream updates it.
local record Standing
  mut id: string?
  mut retry_ms: integer?
end

--- The most digits of a `retry:` taken: over 30 years of milliseconds.
local MOST_RETRY_DIGITS <const> = 12

--- Returns each complete event in `text`, which starts at an event boundary and uses LF line endings. An event ends
--- at a blank line. An incomplete event at the end is dropped, as the format requires. `standing` holds the stream
--- state before `text` and is updated to its state at the end.
local function events_of(text: string, standing: Standing): {Sse.Received}
  local out: mut {Sse.Received} = {}
  local name = ""
  -- The data of the event so far, and its lines apart once it has two.
  local data: string? = nil
  local lines: (mut {string})? = nil
  local at = 1
  while true do
    local stop = text:find("\n", at, true)
    if stop == nil then return out end
    if stop == at then
      if data ~= nil then
        out[#out + 1] = {
          event = if name == "" then "message" else name end,
          data = if lines ~= nil then table.concat(lines, "\n") else data end,
          id = standing.id, retry_ms = standing.retry_ms,
        }
        data, lines = nil, nil
      end
      name = ""
    elseif text:find("^data[:\n]", at) ~= nil then
      -- Past the colon, where there is one, and one space after it.
      local from = at + 5
      if from < stop and text:byte(from) == 32 then from = from + 1 end
      local value = text:sub(from, stop - 1)
      if data == nil then
        data = value
      elseif lines == nil then
        lines = { data, value }
      else
        lines[#lines + 1] = value
      end
    else
      -- The name is all before the first colon, or the whole line: `event-id` is another field than `event`. A comment
      -- has an empty one.
      local field, given = text:sub(at, stop - 1):match("^([^:]*):? ?(.*)$")
      local value = given or ""
      if field == "event" then
        name = value
      elseif field == "id" then
        if value:find("\0", 1, true) == nil then standing.id = value end
      elseif field == "retry" and #value <= MOST_RETRY_DIGITS and value:find("^%d+$") ~= nil then
        standing.retry_ms = math.tointeger(value)
      end
    end
    at = stop + 1
  end
end

--- Returns each complete event in `body`, a whole stream. Comments, events without a `data:` line, and an incomplete
--- event at the end of the stream are skipped.
function Sse.events(body: string): {Sse.Received}
  -- A byte order mark that starts the stream is not its text.
  return events_of(unified(if body:sub(1, #BOM) == BOM then body:sub(#BOM + 1) else body end), { id = nil, retry_ms = nil })
end

--- Returns the lines of `text`, split on LF, CR, or CRLF. A trailing line ending produces a final empty line.
local function lines_of(text: string): {string}
  local whole = unified(text)
  if whole:find("\n", 1, true) == nil then return { whole } end
  local lines: mut {string} = {}
  for line in (whole .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Raises unless `value` is a string without the bytes in `forbidden`
--- (a pattern class).
local function field_text(name: string, value: any, forbidden: string): string
  if not value is string then error("sse: " .. name .. " must be a string", 3) end
  if value:find(forbidden) then
    error("sse: " .. name .. " must not hold a line ending" .. (if forbidden:find("%z", 1, true) then " or NUL" else "" end), 3)
  end
  return value
end

--- Writes `ev` in the wire format: `field: value` lines ended by a blank line. Whatever `ev` holds, the result is at
--- most one event. A line ending in `data` or `comment` starts another line of the same field. An `id`, `event`, or
--- `retry` value that could start a new field raises. An event with no fields returns "". The text is not checked for
--- UTF-8, and a client reads invalid bytes as U+FFFD.
function Sse.format(ev: Sse.Event): string
  if type(ev) ~= "table" then error("sse: an event must be a table", 2) end
  local out: mut {string} = {}
  local comment = ev.comment
  if comment ~= nil then
    if type(comment) ~= "string" then error("sse: comment must be a string", 2) end
    for _, line in ipairs(lines_of(comment)) do
      out[#out + 1] = ": " .. line .. "\n"
    end
  end
  local event = ev.event
  if event ~= nil and event ~= "" then
    out[#out + 1] = "event: " .. field_text("event", event, "[\r\n%z]") .. "\n"
  end
  local id = ev.id
  if id ~= nil then
    out[#out + 1] = "id: " .. field_text("id", id, "[\r\n%z]") .. "\n"
  end
  local retry = ev.retry_ms
  if retry ~= nil and retry ~= 0 then
    if retry < 0 then
      error("sse: retry_ms must be a positive integer of milliseconds", 2)
    end
    out[#out + 1] = ("retry: %d\n"):format(retry)
  end
  local data = ev.data
  if data ~= nil then
    if type(data) ~= "string" then error("sse: data must be a string", 2) end
    for _, line in ipairs(lines_of(data)) do
      out[#out + 1] = "data: " .. line .. "\n"
    end
  end
  if #out == 0 then return "" end
  out[#out + 1] = "\n"
  return table.concat(out)
end

--- Splits an incoming event stream and buffers any incomplete event. `feed` returns the events completed by a chunk
--- and whether the buffered incomplete event exceeds the byte limit. `finish` returns any events completed by the end
--- of the stream (a trailing CR held in case LF followed ends a line). Each chunk is scanned once, and buffered
--- chunks are joined only when an event ends, so a byte-at-a-time stream costs no more than a whole one. Regardless
--- of chunk boundaries, the events match what [`Sse.events`] reads from the whole stream.
local record Split
  feed: function(chunk: string): {Sse.Received}, boolean
  finish: function(): {Sse.Received}
  held: function(): string
  standing: Standing
end

--- Returns a splitter that buffers at most `most` bytes per incomplete event.
local function splitting(most: integer): Split
  local standing: Standing = { id = nil, retry_ms = nil }
  -- The chunks since the last whole event, their line ends made LF, and their size.
  local parts: mut {string} = {}
  local size = 0
  -- The last byte held, so a blank line split between two chunks is found.
  local last_byte = ""
  -- A CR that ended the last chunk, which may be the first half of a CRLF.
  local cr = false
  -- The bytes the stream starts with, held until they can be told from a byte order mark; nil once they are.
  local head: string? = ""
  local function feed(given: string): {Sse.Received}, boolean
    local chunk = given
    local h = head
    if h ~= nil then
      local start = h .. given
      if #start < #BOM and BOM:sub(1, #start) == start then
        head = start
        return {}, false
      end
      head = nil
      chunk = if start:sub(1, #BOM) == BOM then start:sub(#BOM + 1) else start end
    end
    local c = if cr then "\r" .. chunk else chunk end
    cr = c:sub(-1) == "\r"
    if cr then c = c:sub(1, -2) end
    c = unified(c)
    if c == "" then return {}, false end
    local ends = (last_byte == "\n" and c:byte(1) == 10) or c:find("\n\n", 1, true) ~= nil
    if not ends then
      parts[#parts + 1] = c
      size = size + #c
      last_byte = c:sub(-1)
      return {}, size > most
    end
    local text = c
    if size > 0 then
      parts[#parts + 1] = c
      text = table.concat(parts)
    end
    local last = 0
    local at = 1
    while true do
      local found = text:find("\n\n", at, true)
      if found == nil then break end
      last = found + 1
      at = found + 1
    end
    local rest = text:sub(last + 1)
    parts = { rest }
    size = #rest
    last_byte = if rest ~= "" then rest:sub(-1) else "\n" end
    return events_of(text:sub(1, last), standing), size > most
  end
  local function ended(): {Sse.Received}
    if not cr then return {} end
    cr = false
    -- The held CR ends a line. The stream is over, so nothing is held to refuse.
    local events, _ = feed("\n")
    return events
  end
  local function held(): string
    return table.concat(parts)
  end
  return { feed = feed, finish = ended, held = held, standing = standing }
end

--- Reads an event stream from `read` one chunk at a time, and hands each event to `act` as it completes. `read`
--- returns a chunk, `false` at end of stream, or nil and a failure on error, like a [`cosmic.stream`] Reader's
--- `read`. `act` returns true to continue, false to stop cleanly, or nil and a failure to fail the read. Buffering
--- more than `opts.max_bytes` for an incomplete event fails the read. Returns true, or nil and the failure from
--- `read`, `act`, or the byte limit.
function Sse.read(read: function(): (string | false) | (nil, Failure),
                  act: function(event: Sse.Received): (boolean) | (nil, Failure),
                  opts?: Sse.ReadOptions): (true) | (nil, Failure)
  local o = opts or {}
  local most = o.max_bytes or DEFAULT_READ_BYTES
  if most < 1 then error("sse: read's max_bytes must be positive", 2) end
  local split = splitting(most)
  local function each(events: {Sse.Received}): (boolean) | (nil, Failure)
    for _, event in ipairs(events) do
      local more, why = act(event)
      if more == nil then return nil, why end
      if not more then return false end
    end
    return true
  end
  while true do
    local chunk, why = read()
    if chunk == nil then return nil, why end
    if chunk == false then break end
    local events, over = split.feed(chunk)
    local more, bad = each(events)
    if more == nil then return nil, bad end
    if not more then return true end
    if over then
      return nil, Failure.new("sse: an event is longer than max_bytes, " .. tostring(most))
    end
  end
  local more, bad = each(split.finish())
  if more == nil then return nil, bad end
  if more and o.partial == true then
    local rest = split.held()
    if rest:match("^%s*$") == nil then
      -- Cut short, it says nothing more than that the stream was.
      local _, _ = each(events_of(rest .. "\n\n", split.standing))
    end
  end
  return true
end

return Sse
