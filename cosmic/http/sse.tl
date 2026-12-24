--- Server-sent events (the `text/event-stream` format): [`Sse.read`]
--- hands each event's data on as it comes, [`Sse.events`] reads a whole
--- stream, and [`Sse.format`] writes one event. Serving streams and
--- fanning events out is [`cosmic.web.sse`]; this module needs none of it.
---
---     local response <close> = assert(Http.open(url, { timeout_ns = Clock.seconds(30) }))
---     assert(Sse.read(function(): (string | false) | (nil, Failure) return response:read() end,
---       function(data: string): (boolean) | (nil, Failure) print(data); return true end))
--- @public
--- @computes

local Failure = require("cosmic.failure")

local record Sse
  --- One event. Every field is optional; a field that holds a line ending
  --- where the wire format could not carry it raises in [`Sse.format`].
  record Event
    --- The `id:` field: the client echoes the last one it saw in
    --- `Last-Event-ID`. Must not hold CR, LF or NUL (raises). An empty id
    --- resets the client's.
    id?: string
    --- The `event:` field (a client sees "message" when none): htmx's
    --- `sse-swap="name"` listens for it. Must not hold CR, LF or NUL
    --- (raises; a browser drops an event whose name holds NUL).
    event?: string
    --- The `data:` field; any line ending (LF, CR, CRLF) splits it into
    --- one `data:` line each, so a client rejoins them with LF. For htmx,
    --- an HTML fragment. A client drops an event that has no data.
    data?: string
    --- The `retry:` field, the client's reconnection delay in
    --- milliseconds; nil or 0 for none. Anything else but a positive
    --- integer raises.
    retry_ms?: integer
    --- A comment (`: text` lines), which a client ignores: a heartbeat.
    comment?: string
  end

  --- What [`Sse.read`] takes.
  record ReadOptions
    --- The most bytes of an event not yet whole to hold, its line ends
    --- and field names counted: 4 MiB when nil. What one read
    --- gives is taken whole, so what is held may pass it by that much
    --- before the read fails, once each event that ended is handed on.
    max_bytes?: integer
    --- Hand on an event the stream ends inside, with no blank line
    --- after it, which the format drops: some streams end so. `act`
    --- sees it as any other, but it was cut short, so a failure or a
    --- stop `act` returns for it is ignored.
    partial?: boolean
  end
end

--- The most bytes of an event not yet whole a read holds by default.
local DEFAULT_READ_BYTES <const> = 4 * 1024 * 1024

--- The byte order mark a stream may start with (U+FEFF in UTF-8).
local BOM <const> = "\239\187\191"

--- `text` with each CRLF and CR, which end a line as LF does, made LF.
local function unified(text: string): string
  if text:find("\r", 1, true) == nil then return text end
  return (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

--- The data of each whole event in `text`, a stream's text from an
--- event's start, its line ends all LF. An event ends at a blank line,
--- and one the stream ends inside is dropped, as the event stream
--- format has it.
local function events_of(text: string): {string}
  local out: mut {string} = {}
  -- The data of the event so far, and its lines apart once it has two.
  local data: string? = nil
  local lines: (mut {string})? = nil
  local at = 1
  while true do
    local stop = text:find("\n", at, true)
    if stop == nil then return out end
    if stop == at then
      if data ~= nil then
        out[#out + 1] = if lines ~= nil then table.concat(lines, "\n") else data end
        data, lines = nil, nil
      end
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
    end
    at = stop + 1
  end
end

--- The data of each whole event in `body`, a whole stream: an event's
--- `data:` lines joined by newlines. Comments and the other fields are
--- skipped, and so is an event with no `data:` line, or one the stream
--- ends inside.
function Sse.events(body: string): {string}
  -- A byte order mark that starts the stream is not its text.
  return events_of(unified(if body:sub(1, #BOM) == BOM then body:sub(#BOM + 1) else body end))
end

--- The lines of `text`, any of LF, CR and CRLF ending one; a final line
--- ending gives a last empty line.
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

--- Writes `ev` in the wire format: lines `field: value`, ended by a
--- blank line. Whatever `ev` holds, the result is one event at most: a
--- line ending in `data` or `comment` starts another line of the same
--- field, and an `id`, `event` or `retry` that could start a field of
--- its own raises. An event with no field gives "". The text is not
--- checked to be UTF-8; a client reads bad bytes as U+FFFD.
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

--- A splitter of an event stream as it comes, and what it holds of an
--- event not yet whole. `feed` gives the data of each event a chunk
--- completes, and whether more than its limit of an event not yet whole
--- is held; `finish`, those the stream's end completes (a CR held at the
--- end of the last chunk, in case a LF came next, ends a line). Each chunk
--- is looked at once, and what is held joined only when an event ends,
--- so a stream sent a byte at a time costs no more than one sent whole.
--- However the stream is cut, the events are those [`Sse.events`] reads
--- of it whole.
local record Split
  feed: function(chunk: string): {string}, boolean
  finish: function(): {string}
  held: function(): string
end

--- A splitter for at most `most` bytes an event.
local function splitting(most: integer): Split
  -- The chunks since the last whole event, their line ends made LF, and their size.
  local parts: mut {string} = {}
  local size = 0
  -- The last byte held, so a blank line split between two chunks is found.
  local last_byte = ""
  -- A CR that ended the last chunk, which may be the first half of a CRLF.
  local cr = false
  -- The bytes the stream starts with, held until they can be told from a byte order mark; nil once they are.
  local head: string? = ""
  local function feed(given: string): {string}, boolean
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
    return events_of(text:sub(1, last)), size > most
  end
  local function ended(): {string}
    if not cr then return {} end
    cr = false
    -- The held CR ends a line. The stream is over, so nothing is held to refuse.
    local datas, _ = feed("\n")
    return datas
  end
  local function held(): string
    return table.concat(parts)
  end
  return { feed = feed, finish = ended, held = held }
end

--- Reads the event stream `read` gives, a chunk at a time (`false` at
--- its end, nil and a failure where it failed, as a [`cosmic.stream`] Reader's
--- `read` does), and hands each event's data to `act` as the event
--- ends. `act` returns true to read on, false to stop the read there
--- (the stream said all it will), or nil and a failure to stop it as
--- failed. More than `opts.max_bytes` held of an event fails the read. True,
--- or nil and the failure of the stream, of `act` or of the limit.
function Sse.read(read: function(): (string | false) | (nil, Failure),
                  act: function(data: string): (boolean) | (nil, Failure),
                  opts?: Sse.ReadOptions): (true) | (nil, Failure)
  local o = opts or {}
  local most = o.max_bytes or DEFAULT_READ_BYTES
  if most < 1 then error("sse: read's max_bytes must be positive", 2) end
  local split = splitting(most)
  local function each(datas: {string}): (boolean) | (nil, Failure)
    for _, data in ipairs(datas) do
      local more, why = act(data)
      if more == nil then return nil, why end
      if not more then return false end
    end
    return true
  end
  while true do
    local chunk, why = read()
    if chunk == nil then return nil, why end
    if chunk == false then break end
    local datas, over = split.feed(chunk)
    local more, bad = each(datas)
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
      local _, _ = each(events_of(rest .. "\n\n"))
    end
  end
  return true
end

return Sse
