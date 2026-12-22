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
local text_raw = require("internal.cosmic.text")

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
    local head, refusal = wire.read_head(input, LIMITS)
    if head == nil then
      assert(refusal.status == 0 or REFUSALS[refusal.status] == true, "status " .. tostring(refusal.status))
      if refusal.status ~= 0 then Fuzz.label("refused") end
      out[#out + 1] = "end " .. tostring(refusal.status) .. " " .. refusal.why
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

--- Header names and values a request's head may hold, among them what
--- the C read of whole header lines leaves to the lines read in Lua: a
--- name repeated in another case, a folded line (a name starting with a
--- space), a name that is no token, a value holding a control byte or a
--- CR, one padded with spaces and tabs, and one long enough to pass a
--- line's limit.
local EDGE_NAMES <const> = { "Accept", "X-A", "x-a", "Host", "Cookie", " Folded", "\tFolded", "Bad Name", "X:Y",
  "X-\xc3\xa9", "", string.rep("n", 70) }
local EDGE_VALUES <const> = { "a", "", " \tpadded\t ", "a\127", "a\0b", "a\rb", "\t", "x\ty", "h.test",
  string.rep("v", 60), string.rep("w", 110) }

--- A head of header lines drawn from the names and values above, some
--- ended by a bare LF, sometimes edited, and where to cut it.
local function gen_edge_head(src: Fuzz.Source): string
  local lines: mut {string} = { "GET / HTTP/1.1", "Host: h.test" }
  local count = 0
  while Fuzz.more(src, count, 12) do
    count = count + 1
    -- Mostly lines a head may hold, so that most heads are read whole.
    if src:int(0, 4) == 0 then
      lines[#lines + 1] = Fuzz.pick(src, EDGE_NAMES) .. Fuzz.pick(src, { ": ", ":", " : " }) .. Fuzz.pick(src, EDGE_VALUES)
    else
      lines[#lines + 1] = Fuzz.pick(src, NAMES) .. ": " .. Fuzz.pick(src, { "a", "", " \tpadded\t ", "x\ty" })
    end
  end
  local out: mut {string} = {}
  for _, line in ipairs(lines) do
    out[#out + 1] = line .. (if src:int(0, 15) == 0 then "\n" else "\r\n" end)
  end
  out[#out + 1] = "\r\n"
  local data = table.concat(out)
  if src:int(0, 3) == 0 then data = Fuzz.mutate(src, data, 3) end
  local packed: mut {string} = { data }
  while Fuzz.more(src, #packed - 1, 6) do packed[#packed + 1] = tostring(src:int(1, 40)) end
  return Fuzz.pack(packed)
end

-- Header lines whole in a read go through C, and those a byte at a time
-- through Lua: a head of edge cases reads the same either way, with the
-- same refusal and its reason.
local function fuzz_header_lines_read_the_same_in_c_and_lua(): Fuzz.Target
  return Fuzz.target({
    name = "http wire header lines",
    gen = gen_edge_head,
    check = function(input: string): boolean, string
      local data, sizes = bytes_and_sizes(input)
      local whole = transcript(data, {})
      local bytewise: mut {integer} = {}
      for i = 1, #data do
        bytewise[i] = 1
      end
      local single = transcript(data, bytewise)
      if whole ~= single then
        return false, "whole:\n" .. whole .. "\na byte at a time:\n" .. single
      end
      local cut = transcript(data, sizes)
      if whole ~= cut then return false, "whole:\n" .. whole .. "\ncut:\n" .. cut end
      -- A head read whole with a header beside Host had its lines read
      -- in C, which a reader a byte at a time never reaches.
      local _, fields = (whole:match("^[^\n]*") or ""):gsub("|[^|]*=", "")
      if fields > 1 then Fuzz.label("lines read in c") end
      return true, ""
    end,
    requires = { "head", "refused", "lines read in c" },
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
      local head, refusal = wire.read_head(in_put, LIMITS)
      if r.eol ~= "\r\n" then
        if head ~= nil or refusal.status ~= 400 then
          return false, "a head of bare LFs was not refused 400"
        end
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
          if head ~= nil or refusal.status ~= 417 then
            return false, "an expectation was taken: " .. expectation
          end
          Fuzz.label("refused expectation")
          return true, ""
        end
      end
      if head == nil then
        return false, "refused: " .. tostring(refusal.status) .. " " .. refusal.why
      end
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

--- Header names and values a reply may give, and ones its checks refuse:
--- names that are no token, ones the server writes itself, Content-Length
--- in other cases, values holding a control byte.
local REPLY_NAMES <const> = { "Content-Type", "X-A", "x-a", "Set-Cookie", "Vary", "content-length",
  "Content-Length", "Date", "CONNECTION", "Transfer-Encoding", "Bad Name", "", "X\0", "a" }
local REPLY_VALUES <const> = { "text/plain", "1", "", " spaced ", "x\ty", "a\r\nX-Evil: 1", "a\127",
  "\xc3\xa9", "007", "99999999999999999999", "-1" }

--- The most names, or values of one list, drawn at once: past the 32
--- names C holds without allocating.
local MANY <const> = 200

--- Fields as [`fuzz_reply_header_lines_in_c_are_the_checked_lines`]
--- packs them: none, a Content-Length that is sent, and what each rule
--- of [`header_refusal`] but "unsendable" refuses.
local BESIDE_MANY <const>: {{string}} = {
  {}, { "sdate\0" .. "x" }, { "scontent-LENGTH\0" .. "007" }, { "sContent-Length\0" .. "-1" }, { "sContent-Length\0" .. ("9"):rep(19) },
  { "lContent-Length\0" .. "1" }, { "sContent-Length\0" .. "1", "scontent-length\0" .. "1" },
}

--- Why a reply may not send `headers`, "" where it may, worked out line
--- by line from [`wire.lines`]: the first line, in name
--- order, that is no token or holds a control byte; then the first header the
--- server writes itself; then a Content-Length given twice, as a list, as
--- no digits or past 18 of them. Beside it, which kind it is: "unsendable",
--- "owned", "twice", "list", "digits" or "large".
local function header_refusal(headers: {string: string | {string}}): string, string
  local lines = wire.lines(headers)
  local fine, why = wire.lines_trouble(lines)
  if not fine then return tostring(why), "unsendable" end
  local owned: {string:boolean} = { date = true, ["transfer-encoding"] = true, connection = true }
  local lengths: mut {string} = {}
  for _, line in ipairs(lines) do
    local lower = line.name:lower()
    if owned[lower] == true then
      return ("header %s: the server writes it itself"):format(line.name), "owned"
    end
    if lower == "content-length" then lengths[#lengths + 1] = line.name end
  end
  if #lengths > 1 then
    return ("headers %s: Content-Length is given twice"):format(table.concat(lengths, " and ")), "twice"
  end
  if #lengths == 0 then return "", "" end
  local name = lengths[1]!
  local value = headers[name]
  if not value is string then
    return ("header %s: Content-Length is one value, not a list"):format(name), "list"
  end
  if not value:find("^%d+$") then
    return ("header %s: %q is not digits"):format(name, value), "digits"
  end
  if #(value:gsub("^0+", "")) > 18 then
    return ("header %s: %s is too large"):format(name, value), "large"
  end
  return "", ""
end

-- The header lines a reply's head holds are written in C, which checks
-- them too: the C text, and its Content-Length, are what the lines Lua
-- writes would give, and where a reply may not send the headers, the
-- check says why as [`header_refusal`] does.
local function fuzz_reply_header_lines_in_c_are_the_checked_lines(): Fuzz.Target
  return Fuzz.target({
    name = "http wire reply header lines",
    gen = function(src: Fuzz.Source): string
      local fields: mut {string} = {}
      if src:int(0, 3) > 0 then
        -- One count draws many names, and what is beside them is refused
        -- for one reason at most.
        table.insert(fields, "n" .. tostring(src:int(1, MANY)))
        table.insert(fields, "v" .. tostring(src:int(1, MANY)))
        for _, f in ipairs(Fuzz.pick(src, BESIDE_MANY)) do
          fields[#fields + 1] = f
        end
        return Fuzz.pack(fields)
      end
      local count = 0
      while Fuzz.more(src, count, 6) do
        count = count + 1
        local value = if src:int(0, 4) == 0 then Fuzz.bytes(src, 6) else Fuzz.pick(src, REPLY_VALUES) end
        table.insert(fields, Fuzz.pick(src, { "s", "s", "s", "l", "e" }) .. Fuzz.pick(src, REPLY_NAMES) .. "\0" .. value)
      end
      return Fuzz.pack(fields)
    end,
    check = function(input: string): boolean, string
      local headers: mut {string: string | {string}} = {}
      local lists: mut {string: mut {string}} = {}
      for _, f in ipairs(Fuzz.unpack(input)) do
        local kind, rest = f:sub(1, 1), f:sub(2)
        local many = if kind == "n" or kind == "v" then math.min(math.tointeger(tonumber(rest)) or 0, MANY) else 0 end
        local values: mut {string} = {}
        for i = 1, many do
          -- Not in name order as they are added: 7 and MANY share no factor.
          if kind == "n" then
            headers["X-N" .. tostring(i * 7 % MANY)] = tostring(i)
          else
            values[#values + 1] = tostring(i)
          end
        end
        if kind == "v" then headers["X-List"] = values end
        local zero = rest:find("\0", 1, true) or #rest + 1
        local name, value = rest:sub(1, zero - 1), rest:sub(zero + 1)
        if kind == "n" or kind == "v" then
          -- Added above.
        elseif kind == "e" then
          local empty: mut {string} = {}
          lists[name], headers[name] = empty, empty
        elseif kind == "l" then
          local list = lists[name] or {}
          list[#list + 1] = value
          lists[name], headers[name] = list, list
        else
          lists[name], headers[name] = nil, value
        end
      end
      local names = 0
      for _, v in pairs(headers) do
        names = names + 1
        if not v is string and #v > 64 then Fuzz.label("a long list") end
      end
      if names > 64 then Fuzz.label("many names") end
      local reply: wire.Reply = { status = 200, headers = headers, date = "" }
      local checked = trouble_of(reply)
      local refusal, refused_as = header_refusal(headers)
      if refusal ~= "" then
        if checked ~= refusal then
          return false, ("checked %q, refused %q"):format(checked, refusal)
        end
        Fuzz.label(refused_as)
        return true, ""
      end
      local text, length, length_name = text_raw.http_field_lines(headers)
      if text == nil then
        return false, "C refused headers the checks pass: " .. tostring(length)
      end
      local lines: mut {string} = {}
      wire.write_lines(lines, wire.lines(headers, "content-length"))
      local want = table.concat(lines, "\r\n") .. (if #lines > 0 then "\r\n" else "" end)
      if text ~= want then return false, ("C lines %q, Lua lines %q"):format(text, want) end
      local named: string | false = false
      local named_as = ""
      for name, v in pairs(headers) do
        if name:lower() == "content-length" and v is string then named, named_as = v, name end
      end
      if length ~= named then
        return false, ("C Content-Length %s, Lua %s"):format(tostring(length), tostring(named))
      end
      if length_name ~= named_as then
        return false, ("C Content-Length named %q, Lua %q"):format(length_name, named_as)
      end
      Fuzz.label("written in c")
      if length ~= false then Fuzz.label("content-length") end
      return true, ""
    end,
    requires = { "unsendable", "owned", "twice", "list", "digits", "large", "written in c", "content-length",
      "many names", "a long list" },
  })
end
