--- Fuzz properties for cosmic.http.wire, which reads the bytes any
--- client sends [`Server.serve`]: reading requests is total and bounded,
--- returning a head or one of the server's refusals; a request written
--- out is read back as it was; the same bytes read the same in any
--- chunking, which a reader that kept bytes it read ahead in the wrong
--- place would not; and a reply is written with no body where it may
--- carry none, and with a Content-Length equal to the bytes sent, given
--- one by the handler or not.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Stream = require("cosmic.stream")
local wire = require("cosmic.http.wire")
local type Failure = require("cosmic.failure")

local LIMITS <const>: wire.Limits = { head_bytes = 512, body_bytes = 256, line_bytes = 128, max_headers = 8 }

--- The statuses a request may be refused with.
local REFUSALS <const>: {integer:boolean} = { [400] = true, [413] = true, [417] = true,
  [431] = true, [501] = true, [505] = true }

local METHODS <const> = { "GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "X-Custom!" }

--- Targets, and the path, query and Host each is read as.
local TARGETS <const> = {
  { "/", "/", "", "h.test" }, { "/a/b", "/a/b", "", "h.test" }, { "/a?b=c&d", "/a", "b=c&d", "h.test" },
  { "/%41?", "/%41", "", "h.test" }, { "/x?y?z", "/x", "y?z", "h.test" },
  { "http://other.test/p?q", "/p", "q", "other.test" }, { "https://H.test:8443", "/", "", "h.test:8443" },
}

local NAMES <const> = { "Accept", "X-A", "user-agent", "Cookie", "X-Empty", "Expect" }
local VALUES <const> = { "a", "*/*", "a, b", "x\ty", "", "100-continue", "\xc3\xa9" }
local CHUNKS <const> = { "a", "hello", "\r\n", "0\r\n\r\n", "GET / HTTP/1.1\r\n", string.rep("z", 40) }

--- One request as drawn: what the writer below makes into bytes.
local record Request
  mut method: string
  mut target: integer
  mut version: string
  --- "\r\n", or "\n", which the server refuses.
  mut eol: string
  --- Name and value pairs.
  headers: mut {{string}}
  --- "none", "length" or "chunked".
  mut framing: string
  chunks: mut {string}
end

--- Why [`wire.check`] refuses `reply`, "" where it does not.
local function trouble_of(reply: wire.Reply): string
  local ok, why = wire.check(reply)
  if ok then return "" end
  return tostring(why)
end

--- Draws one request's fields onto `fields`, each a letter and its text.
local function draw_request(src: Fuzz.Source, fields: mut {string})
  fields[#fields + 1] = "r"
  table.insert(fields, "m" .. Fuzz.pick(src, METHODS))
  table.insert(fields, "t" .. tostring(src:int(1, #TARGETS)))
  table.insert(fields, "v" .. Fuzz.pick(src, { "HTTP/1.1", "HTTP/1.1", "HTTP/1.0" }))
  table.insert(fields, "e" .. Fuzz.pick(src, { "\r\n", "\r\n", "\n" }))
  local count = 0
  while Fuzz.more(src, count, 4) do
    count = count + 1
    table.insert(fields, "h" .. Fuzz.pick(src, NAMES) .. "\0" .. Fuzz.pick(src, VALUES))
  end
  table.insert(fields, "f" .. Fuzz.pick(src, { "none", "length", "chunked" }))
  local chunks = 0
  while Fuzz.more(src, chunks, 4) do
    chunks = chunks + 1
    table.insert(fields, "c" .. (if src:int(0, 3) == 0 then Fuzz.bytes(src, 8) else Fuzz.pick(src, CHUNKS) end))
  end
end

--- The requests `fields` hold, from the first "r" on.
local function requests_of(fields: {string}): {Request}
  local out: mut {Request} = {}
  local current: Request? = nil
  for _, f in ipairs(fields) do
    local letter, text = f:sub(1, 1), f:sub(2)
    if letter == "r" then
      current = { method = "GET", target = 1, version = "HTTP/1.1", eol = "\r\n", headers = {},
        framing = "none", chunks = {} }
      out[#out + 1] = current
    elseif current ~= nil then
      if letter == "m" then
        current.method = text
      elseif letter == "t" then
        current.target = math.tointeger(tonumber(text)) or 1
      elseif letter == "v" then
        current.version = text
      elseif letter == "e" then
        current.eol = text
      elseif letter == "h" then
        local zero = text:find("\0", 1, true) or #text + 1
        table.insert(current.headers, { text:sub(1, zero - 1), text:sub(zero + 1) })
      elseif letter == "f" then
        current.framing = text
      elseif letter == "c" then
        current.chunks[#current.chunks + 1] = text
      end
    end
  end
  return out
end

--- Field `i` of `r`'s target `key`: the request line, path, query and host.
local function target_field(key: integer, i: integer): string
  local target = TARGETS[key]
  assert(target, "the generator draws a target from TARGETS")
  local field = target[i]
  assert(field, "every target holds four fields")
  return field
end

--- The name and value of a header pair.
local function pair_of(pair: {string}): string, string
  local name, value = pair[1], pair[2]
  assert(name and value, "a header is a name and a value")
  return name, value
end

--- The field `i` of an unpacked input, which the generators pack whole.
local function unpacked(fields: {string}, i: integer): string
  local field = fields[i]
  assert(field, "the generator packs field " .. tostring(i))
  return field
end

--- The integer in field `i` of an unpacked input.
local function unpacked_integer(fields: {string}, i: integer): integer
  local number = math.tointeger(tonumber(unpacked(fields, i)))
  assert(number, "the generator packs an integer in field " .. tostring(i))
  return number
end

--- `r` as the bytes a client sends: its head's lines ended by `eol`,
--- and a chunked body's by CRLF, as a server holds them to. An
--- HTTP/1.0 request is never chunked, which that version cannot carry.
local function written(r: Request): string
  local eol = r.eol
  local framing = r.framing
  if framing == "chunked" and r.version == "HTTP/1.0" then framing = "length" end
  local lines: mut {string} = { r.method .. " " .. target_field(r.target, 1) .. " " .. r.version, "Host: h.test" }
  for _, pair in ipairs(r.headers) do
    local name, value = pair_of(pair)
    lines[#lines + 1] = name .. ": " .. value
  end
  local body = table.concat(r.chunks)
  local encoded = ""
  if framing == "length" then
    lines[#lines + 1] = "Content-Length: " .. tostring(#body)
    encoded = body
  elseif framing == "chunked" then
    lines[#lines + 1] = "Transfer-Encoding: chunked"
    local parts: mut {string} = {}
    for _, chunk in ipairs(r.chunks) do
      if chunk ~= "" then parts[#parts + 1] = ("%x"):format(#chunk) .. "\r\n" .. chunk .. "\r\n" end
    end
    parts[#parts + 1] = "0\r\n\r\n"
    encoded = table.concat(parts)
  end
  return table.concat(lines, eol) .. eol .. eol .. encoded
end

--- A Reader of `data` in pieces of `sizes`, then the rest whole; a read
--- asking for less gets less.
local class Pieces is Stream.Reader
  data: string
  sizes: {integer}
  mut at: integer
  mut next_size: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.at > #self.data then return false end
    local n = self.sizes[self.next_size] or #self.data
    self.next_size = self.next_size + 1
    if max_bytes ~= nil and max_bytes < n then n = max_bytes end
    local piece = self.data:sub(self.at, self.at + n - 1)
    self.at = self.at + #piece
    return piece
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local function pieces(data: string, sizes: {integer}): Stream.Reader
  local r: Pieces = { data = data, sizes = sizes, at = 1, next_size = 1, skip = nil }
  return r
end

--- What reading every request of `data`, cut into `sizes`, gives, as
--- text: each head's fields and its body, and how reading ended. Raises
--- where reading is not total and bounded: a status the server never
--- sends, a body past its limit, or more requests than bytes.
local function transcript(data: string, sizes: {integer}): string
  local input = wire.input(pieces(data, sizes))
  local out: mut {string} = {}
  for count = 1, #data + 1 do
    local read = wire.read_head(input, LIMITS)
    local head = read.head
    if head == nil then
      assert(read.status == 0 or REFUSALS[read.status] == true, "status " .. tostring(read.status))
      if read.status ~= 0 then Fuzz.label("refused") end
      out[#out + 1] = "end " .. tostring(read.status)
      return table.concat(out, "\n")
    end
    Fuzz.label("head")
    if count == 2 then Fuzz.label("second pipelined request") end
    local names: mut {string} = {}
    for name in pairs(head.headers) do
      names[#names + 1] = name
    end
    table.sort(names)
    local fields: mut {string} = { head.method, head.target, head.path, head.query, head.version,
      tostring(head.length), tostring(head.chunked), tostring(head.close), tostring(head.continue) }
    for _, name in ipairs(names) do
      local value = head.headers[name]
      assert(value, "a name collected from the headers holds a value")
      fields[#fields + 1] = name .. "=" .. value
    end
    out[#out + 1] = table.concat(fields, "|")
    local body = wire.body(input, head)
    local got, _ = Stream.read_all(body)
    assert(got == nil or #got <= LIMITS.body_bytes, "a body past its limit")
    out[#out + 1] = "body " .. body.state .. " " .. (got or "")
    if body.state ~= "done" then return table.concat(out, "\n") end
    if got ~= nil and got ~= "" then
      Fuzz.label(if head.chunked then "chunked body" else "content-length body" end)
    end
  end
  error("more requests read than bytes")
end

--- Requests, a few pipelined, sometimes edited, and where to cut them:
--- the bytes, then the size of each piece.
local function gen_bytes(src: Fuzz.Source): string
  local fields: mut {string} = {}
  local count = 0
  while count == 0 or Fuzz.more(src, count, 3) do
    count = count + 1
    draw_request(src, fields)
  end
  local parts: mut {string} = {}
  for _, r in ipairs(requests_of(fields)) do
    parts[#parts + 1] = written(r)
  end
  local data = table.concat(parts)
  if src:int(0, 2) == 0 then data = Fuzz.mutate(src, data, 4) end
  local packed: mut {string} = { data }
  while Fuzz.more(src, #packed - 1, 12) do packed[#packed + 1] = tostring(src:int(1, 24)) end
  return Fuzz.pack(packed)
end

local function bytes_and_sizes(input: string): string, {integer}
  local fields = Fuzz.unpack(input)
  local sizes: mut {integer} = {}
  for i = 2, #fields do
    sizes[#sizes + 1] = math.max(1, math.tointeger(tonumber(fields[i])) or 1)
  end
  return fields[1] or "", sizes
end

-- Reading any bytes ends, in a head or a refusal the server sends,
-- with no body past its limit.
local function fuzz_reading_requests_is_total_and_bounded(): Fuzz.Target
  return Fuzz.target({
    name = "http wire total",
    gen = gen_bytes,
    check = function(input: string): boolean, string
      local data, sizes = bytes_and_sizes(input)
      local _ = transcript(data, sizes)
      return true, ""
    end,
    requires = { "head", "content-length body", "chunked body", "second pipelined request", "refused" },
    shares = { head = 0.3 },
  })
end

-- The same bytes read the same however they arrive.
local function fuzz_any_chunking_reads_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "http wire chunking",
    gen = gen_bytes,
    check = function(input: string): boolean, string
      local data, sizes = bytes_and_sizes(input)
      local whole = transcript(data, {})
      local cut = transcript(data, sizes)
      if whole ~= cut then return false, "whole:\n" .. whole .. "\ncut:\n" .. cut end
      local bytewise: mut {integer} = {}
      for i = 1, #data do
        bytewise[i] = 1
      end
      local single = transcript(data, bytewise)
      if whole ~= single then
        return false, "whole:\n" .. whole .. "\na byte at a time:\n" .. single
      end
      return true, ""
    end,
    requires = { "head", "second pipelined request" },
  })
end

-- A request written out is read back as it was written.
local function fuzz_a_written_request_reads_back(): Fuzz.Target
  return Fuzz.target({
    name = "http wire round trip",
    gen = function(src: Fuzz.Source): string
      local fields: mut {string} = {}
      draw_request(src, fields)
      return Fuzz.pack(fields)
    end,
    check = function(input: string): boolean, string
      local r = requests_of(Fuzz.unpack(input))[1]
      if r == nil then return true, "" end
      local framing = r.framing
      if framing == "chunked" and r.version == "HTTP/1.0" then framing = "length" end
      local body = table.concat(r.chunks)
      if #body > LIMITS.body_bytes then return true, "" end
      local in_put = wire.input(Stream.from_string(written(r)))
      local read = wire.read_head(in_put, LIMITS)
      local head = read.head
      if r.eol ~= "\r\n" then
        if read.status ~= 400 then return false, "a head of bare LFs was not refused 400" end
        Fuzz.label("refused bare LF")
        return true, ""
      end
      local expectations: mut {string} = {}
      for _, pair in ipairs(r.headers) do
        local header, header_value = pair_of(pair)
        if header == "Expect" and r.version == "HTTP/1.1" then
          for member in header_value:lower():gmatch("[^,]+") do
            local bare = member:match("^%s*(%S.-)%s*$")
            if bare ~= nil then expectations[#expectations + 1] = bare end
          end
        end
      end
      for _, expectation in ipairs(expectations) do
        if expectation ~= "100-continue" then
          if read.status ~= 417 then return false, "an expectation was taken: " .. expectation end
          Fuzz.label("refused expectation")
          return true, ""
        end
      end
      if head == nil then return false, "refused: " .. tostring(read.status) .. " " .. read.why end
      if head.method ~= r.method or head.target ~= target_field(r.target, 1) or head.version ~= r.version or
          head.path ~= target_field(r.target, 2) or head.query ~= target_field(r.target, 3) then
        return false, "the request line read differs"
      end
      local expected: mut {string:string} = {}
      for _, pair in ipairs(r.headers) do
        local header, header_value = pair_of(pair)
        local name = header:lower()
        local joiner = if name == "cookie" then "; " else ", " end
        local earlier = expected[name]
        expected[name] = if earlier ~= nil then earlier .. joiner .. header_value else header_value end
      end
      expected["host"] = target_field(r.target, 4)
      if framing == "length" then expected["content-length"] = tostring(#body) end
      if framing == "chunked" then expected["transfer-encoding"] = "chunked" end
      for name, value in pairs(expected) do
        if head.headers[name] ~= value then
          return false, ("header %s: %q, not %q"):format(name, tostring(head.headers[name]), value)
        end
      end
      for name in pairs(head.headers) do
        if expected[name] == nil then return false, "header " .. name .. " was never sent" end
      end
      local got, why = Stream.read_all(wire.body(in_put, head))
      if got ~= (if framing == "none" then "" else body end) then
        return false, "the body differs: " .. (if why ~= nil then tostring(why) else "" end)
      end
      if head.chunked ~= (framing == "chunked") then return false, "chunked differs" end
      if framing ~= "chunked" and head.length ~= (if framing == "length" then #body else 0 end) then
        return false, "the length differs"
      end
      Fuzz.label(framing .. " framing")
      return true, ""
    end,
    requires = { "chunked framing", "length framing", "none framing", "refused bare LF" },
  })
end

--- A Reader body that ends short of a reply's length: the bytes it has.
local SHORT <const> = "short"

--- The spellings of a Content-Length header a handler gives.
local LENGTH_NAMES <const> = { "Content-Length", "content-length", "CONTENT-LENGTH" }

-- A reply carries no body where it may not, and its Content-Length is
-- the bytes sent after its head, one the handler gave held to them; a
-- reply cut short closes.
local function fuzz_a_reply_is_framed_as_its_status_and_method_say(): Fuzz.Target
  return Fuzz.target({
    name = "http wire reply",
    gen = function(src: Fuzz.Source): string
      local status = if src:int(0, 2) == 0 then src:int(100, 999) else
        Fuzz.pick(src, { 100, 200, 201, 204, 304, 404, 500 }) end
      return Fuzz.pack({
        Fuzz.pick(src, { "GET", "HEAD", "POST" }), tostring(status),
        Fuzz.pick(src, { "HTTP/1.1", "HTTP/1.0" }),
        Fuzz.pick(src, { "none", "string", "reader", "sized", SHORT }),
        if src:int(0, 2) == 0 then "" else Fuzz.bytes(src, 40) end,
        -- A Content-Length the handler gives: none, the body's size, or
        -- one more.
        Fuzz.pick(src, { "", "", "same", "more" }), Fuzz.pick(src, LENGTH_NAMES),
        -- Set-Cookie values the handler gives as a list: none to two.
        tostring(src:int(0, 2)),
      })
    end,
    check = function(input: string): boolean, string
      local f = Fuzz.unpack(input)
      local method, status, version, kind, text =
        unpacked(f, 1), unpacked_integer(f, 2), unpacked(f, 3), unpacked(f, 4), unpacked(f, 5)
      local given, given_name = f[6] or "", f[7] or "Content-Length"
      local cookies = math.tointeger(tonumber(f[8] or "0")) or 0
      local reply_headers: mut {string: string | {string}} = { ["X-A"] = "1" }
      local reply: wire.Reply = { status = status, headers = reply_headers, method = method,
        version = version, date = "Thu, 01 Jan 1970 00:00:00 GMT" }
      if kind == "string" then reply.body = text end
      if kind == "reader" then reply.body = Stream.from_string(text) end
      if kind == "sized" then reply.body, reply.length = Stream.from_string(text), #text end
      if kind == SHORT then reply.body, reply.length = Stream.from_string(text), #text + 3 end
      if cookies > 0 then
        local list: mut {string} = {}
        for i = 1, cookies do
          list[i] = ("c%d=v; Expires=Wed, 21 Oct 2026"):format(i)
        end
        reply_headers["Set-Cookie"] = list
      end
      local declared: integer? = nil
      if given ~= "" then
        declared = if given == "same" then #text else #text + 1 end
        reply_headers[given_name] = tostring(declared)
      end
      local bodiless = status < 200 or status == 204 or status == 304
      local sent_text = if kind == "none" then "" else text end
      local why = trouble_of(reply)
      if bodiless and kind ~= "none" and not (kind == "string" and text == "") then
        if why == "" then return false, "a body for a " .. tostring(status) .. " was taken" end
        Fuzz.label("bodiless")
        return true, ""
      end
      -- What a given size may not be: other than `length`, given a 1xx
      -- or 204, or not the body's, which is 0 for none but to HEAD.
      local own: integer? = nil
      if kind == "string" and text ~= "" then
        own = #text
      elseif (kind == "none" or kind == "string") and method ~= "HEAD" then
        own = 0
      end
      local length = reply.length
      if declared ~= nil and ((length ~= nil and declared ~= length) or
          (bodiless and status ~= 304) or (not bodiless and own ~= nil and declared ~= own)) then
        if why == "" then
          return false, "a Content-Length of " .. tostring(declared) .. " was taken"
        end
        Fuzz.label("refused length")
        return true, ""
      end
      if why ~= "" then return false, "refused: " .. why end
      if declared ~= nil then Fuzz.label("given length") end
      -- A Reader given a size past its bytes ends short of it.
      local short = kind == SHORT or (kind == "reader" and given == "more")
      local sink = Stream.collect()
      local sent = wire.send(sink, reply)
      local out = sink:result()
      local stop = out:find("\r\n\r\n", 1, true)
      if stop == nil then return false, "no head" end
      local head, rest = out:sub(1, stop + 1), out:sub(stop + 4)
      local headers: mut {string:string} = {}
      local lines = 0
      for name, value in head:gmatch("\r\n([^:]+): ([^\r]*)") do
        if name == "Set-Cookie" then
          lines = lines + 1
          if value ~= ("c%d=v; Expires=Wed, 21 Oct 2026"):format(lines) then
            return false, "Set-Cookie line " .. tostring(lines) .. " is " .. value
          end
        elseif headers[name:lower()] ~= nil then
          return false, "header " .. name .. " is written twice"
        end
        headers[name:lower()] = value
      end
      if lines ~= cookies then
        return false, ("%d Set-Cookie lines given, %d written"):format(cookies, lines)
      end
      if cookies > 0 then Fuzz.label("set-cookie") end
      if declared ~= nil and headers["content-length"] ~= tostring(declared) then
        return false, ("a Content-Length of %d was sent as %s"):format(declared,
          tostring(headers["content-length"]))
      end
      if bodiless then
        Fuzz.label("bodiless")
        if (declared == nil and headers["content-length"] ~= nil) or headers["transfer-encoding"] ~= nil then
          return false, "a " .. tostring(status) .. " reply is framed"
        end
        if rest ~= "" then return false, "a " .. tostring(status) .. " reply carries a body" end
        return true, ""
      end
      if method == "HEAD" then
        Fuzz.label("head")
        if rest ~= "" then return false, "a HEAD reply carries a body" end
      end
      local cl = headers["content-length"]
      if cl ~= nil then
        Fuzz.label("content-length")
        if method == "HEAD" then return true, "" end
        local n = math.tointeger(tonumber(cl))
        if n == nil then return false, "Content-Length is no integer: " .. cl end
        if short then
          if not (sent.close and sent.body_failure ~= "" and #rest < n) then
            return false, "a body cut short was not said so"
          end
        elseif #rest ~= n or rest ~= sent_text then
          return false, ("Content-Length %s, %d bytes sent"):format(cl, #rest)
        end
      elseif headers["transfer-encoding"] == "chunked" then
        Fuzz.label("chunked")
        if method == "HEAD" then return true, "" end
        local got: mut {string} = {}
        local at = 1
        while true do
          local size_text, after = rest:match("^(%x+)\r\n()", at)
          if size_text == nil or after == nil then return false, "malformed chunks" end
          local size = math.tointeger(tonumber(size_text, 16))
          if size == nil then return false, "malformed chunks" end
          if size == 0 then
            if rest:sub(after) ~= "\r\n" then return false, "bytes after the last chunk" end
            break
          end
          got[#got + 1] = rest:sub(after, after + size - 1)
          at = after + size + 2
        end
        if table.concat(got) ~= sent_text then return false, "the chunks differ from the body" end
      else
        Fuzz.label("until close")
        if not (version == "HTTP/1.0" and kind == "reader" and sent.close) then
          return false, "a reply framed by neither length nor chunks keeps the connection"
        end
        if method ~= "HEAD" and rest ~= sent_text then return false, "the body differs" end
      end
      return true, ""
    end,
    requires = { "bodiless", "head", "content-length", "chunked", "until close", "given length",
      "refused length", "set-cookie" },
  })
end
