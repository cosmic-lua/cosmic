--- Reads a server-sent event stream (the `text/event-stream` format), as
--- a client gets it: [`Sse.read`] hands each event's data on as it comes,
--- and [`Sse.events`] reads a whole stream. The server's side, which
--- writes streams and fans events out, is [`cosmic.web.sse`]; this module
--- needs none of it.
---
---     local response <close> = assert(Http.open(url, { timeout_ns = Clock.seconds(30) }))
---     assert(Sse.read(function(): (string | false) | (nil, Failure) return response:read() end,
---       function(data: string): (boolean) | (nil, Failure) print(data); return true end))
--- @public

local Failure = require("cosmic.failure")

local record Sse
  --- What [`Sse.read`] takes.
  record ReadOptions
    --- The most bytes of an event not yet whole to hold, its line ends
    --- and field names counted: 4 MiB when nil. A chunk is read whole,
    --- so what is held may pass it by one chunk's size before the read
    --- fails.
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

--- The data of each whole event in `text_in`, a stream's text from an
--- event's start.
local function events_of(text_in: string): {string}
  local out: mut {string} = {}
  local data: mut {string} = {}
  local function flush()
    if #data > 0 then
      local joined = table.concat(data, "\n")
      out[#out + 1] = joined
      data = {}
    end
  end
  -- A line ends at CRLF, LF or CR; an event, at a blank line, and one
  -- the stream ends inside is dropped, as the event stream format has it.
  local text = text_in:gsub("\r\n", "\n"):gsub("\r", "\n")
  for line in text:gmatch("([^\n]*)\n") do
    if line == "" then
      flush()
    else
      local field, value = line:match("^([^:]*):? ?(.*)$")
      if field == "data" and value ~= nil then data[#data + 1] = value end
    end
  end
  return out
end

--- The data of each whole event in `body`, a whole stream: an event's
--- `data:` lines joined by newlines. Comments and the other fields are
--- skipped, and so is an event with no `data:` line, or one the stream
--- ends inside.
function Sse.events(body: string): {string}
  -- A byte order mark that starts the stream is not its text.
  return events_of(if body:sub(1, #BOM) == BOM then body:sub(#BOM + 1) else body end)
end

--- A splitter of an event stream as it comes, and what it holds of an
--- event not yet whole. `feed` gives the data of each event a chunk
--- completes, or nil where more than its limit of an event not yet whole
--- is held; `finish`, those the stream's end completes (a CR held at the
--- end of the last chunk, in case a LF came next, ends a line). Each chunk
--- is looked at once, and what is held joined only when an event ends,
--- so a stream sent a byte at a time costs no more than one sent whole.
--- However the stream is cut, the events are those [`Sse.events`] reads
--- of it whole.
local record Split
  feed: function(chunk: string): {string}?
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
  local function feed(given: string): {string}?
    local chunk = given
    local h = head
    if h ~= nil then
      local start = h .. given
      if #start < #BOM and BOM:sub(1, #start) == start then
        head = start
        return {}
      end
      head = nil
      chunk = if start:sub(1, #BOM) == BOM then start:sub(#BOM + 1) else start end
    end
    local c = if cr then "\r" .. chunk else chunk end
    cr = c:sub(-1) == "\r"
    if cr then c = c:sub(1, -2) end
    c = c:gsub("\r\n", "\n"):gsub("\r", "\n")
    if c == "" then return {} end
    if (last_byte .. c):find("\n\n", 1, true) == nil then
      parts[#parts + 1] = c
      size = size + #c
      last_byte = c:sub(-1)
      if size > most then return nil end
      return {}
    end
    parts[#parts + 1] = c
    local text = table.concat(parts)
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
    if size > most then return nil end
    return events_of(text:sub(1, last))
  end
  local function ended(): {string}
    if not cr then return {} end
    cr = false
    -- The held CR ends a line. The stream is over, so nothing is held to refuse.
    return feed("\n") or {}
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
    local datas = split.feed(chunk)
    if datas == nil then
      return nil, Failure.new("sse: an event is longer than max_bytes, " .. tostring(most))
    end
    local more, bad = each(datas)
    if more == nil then return nil, bad end
    if not more then return true end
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
