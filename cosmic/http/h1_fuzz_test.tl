--- Fuzz properties for cosmic.http.h1, the client's end of an HTTP/1.1
--- exchange, which reads the bytes any server sends: a response as drawn
--- comes back whole, after any interim ones, however its bytes arrive;
--- a connection goes back for another request only at the exact end of a
--- response that allows one, for bytes left on it would be read as the
--- next one's; and damaged bytes end in a response or a failure, the
--- same one however they arrive.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Fuzz = require("cosmic.fuzz")
local H1 = require("cosmic.http.h1")
local type Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local type wire = require("cosmic.http.wire")

--- A connection that reads `data` in pieces of `sizes`, then the rest
--- whole, and takes whatever is written.
local class Pieces is Connection.Carrier
  data: string
  sizes: {integer}
  mut at: integer
  mut taken: integer
  mut open: boolean
  skip?: function(Pieces, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.open then return nil, Failure.new("closed") end
    if self.at > #self.data then return false end
    self.taken = self.taken + 1
    local size = math.min(self.sizes[self.taken] or #self.data, max_bytes or #self.data)
    local piece = self.data:sub(self.at, self.at + size - 1)
    self.at = self.at + #piece
    return piece
  end

  function write(self, _: string): (true) | (nil, Failure)
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.open = false
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return true
  end

  function set_timeout(self, _: integer?)
  end

  function peer(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("none")
  end

  function address(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("none")
  end

  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new("none")
  end

  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new("none")
  end

  function gone(self): boolean
    return not self.open
  end

  function wait_gone(self, _?: integer): (true) | (nil, Failure)
    return nil, Failure.new("none")
  end
end

--- What one exchange came to.
local record Outcome
  --- Its status, headers, body and failure as one text.
  text: string
  --- Whether its body was read to its end.
  whole: boolean
  --- How many bytes were read of the connection when it was given back;
  --- nil where it was not.
  kept?: integer
  open: boolean
  --- The parser it was given back with.
  parser?: wire.Parser
end

--- Sends `method` over a connection that answers `data`, in pieces of
--- `sizes`, and reads the answer to its end, with `parser`, one given
--- back before.
local function exchange(method: string, data: string, sizes: {integer}, parser?: wire.Parser): Outcome
  local carrier: Pieces = { data = data, sizes = sizes, at = 1, taken = 0, open = true, skip = nil }
  local kept: integer? = nil
  local used: wire.Parser? = nil
  local answer, why = H1.send(Connection.over(carrier), {
    method = method, target = "/", fields = { { name = "Host", value = "h.test" } }, closing = false,
    host = "h.test", port = 80, limits = { low_speed_bytes = 0, low_speed_ns = 0 }, body_first = false,
    give_back = function(_: Net.Conn, done: wire.Parser)
      assert(kept == nil, "a connection given back twice")
      kept, used = carrier.at - 1, done
    end,
  }, parser)
  if answer == nil then
    return { text = "failed: " .. tostring(why), whole = false, kept = kept, open = carrier.open, parser = used }
  end
  local lines: mut {string} = {}
  for name, value in pairs(answer.headers) do
    lines[#lines + 1] = name .. "=" .. value
  end
  table.sort(lines)
  local body, cut = Stream.read_all(answer.body)
  lines[#lines + 1] = if body ~= nil then "body: " .. body else "cut: " .. tostring(cut) end
  -- What a reader that goes on is told is what it was told first.
  local more, again = answer.body:read()
  assert(if body ~= nil then more == false else more == nil and tostring(again) == tostring(cut) end, "another end")
  assert(answer.body:close())
  assert(answer.body:read() == nil, "a read past close")
  return { text = tostring(answer.status) .. "\n" .. table.concat(lines, "\n"), whole = body ~= nil, kept = kept, open = carrier.open, parser = used }
end

local CHUNKS <const> = { "a", "hello", "\r\n", "0\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", string.rep("z", 40) }
local INTERIM <const> = { "HTTP/1.1 100 Continue\r\n\r\n", "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\nX-A: early\r\n\r\n" }
local LINES <const> = { "X-A: a", "x-a: b", "Set-Cookie: a=1", "Set-Cookie: b=2", "X-Empty:", "Location: /next" }

--- What is wanted of one drawn answer: its fields, by letter.
---   m the method, i an interim response, h a header line, f the framing,
---   c a piece of the body, k "keep", "close" or "1.0", t bytes after it,
---   s the size of a piece of the arriving bytes
local function gen_answer(src: Fuzz.Source): string
  local fields: mut {string} = { "m" .. Fuzz.pick(src, { "GET", "GET", "HEAD", "HEAD", "POST" }) }
  while Fuzz.more(src, #fields - 1, 3) do fields[#fields + 1] = "i" .. Fuzz.pick(src, INTERIM) end
  local count = 0
  while Fuzz.more(src, count, 5) do
    count = count + 1
    fields[#fields + 1] = "h" .. Fuzz.pick(src, LINES)
  end
  fields[#fields + 1] = "f" .. Fuzz.pick(src, { "length", "chunked", "end", "204", "304" })
  fields[#fields + 1] = "k" .. Fuzz.pick(src, { "keep", "keep", "close", "1.0" })
  count = 0
  while Fuzz.more(src, count, 4) do
    count = count + 1
    fields[#fields + 1] = "c" .. Fuzz.pick(src, CHUNKS)
  end
  if src:int(0, 3) == 0 then
    fields[#fields + 1] = "t" .. Fuzz.pick(src, { "x", "\r\n", "HTTP/1.1 200 OK\r\n\r\n" })
  end
  count = 0
  while Fuzz.more(src, count, 12) do
    count = count + 1
    fields[#fields + 1] = "s" .. tostring(src:int(1, 24))
  end
  return Fuzz.pack(fields)
end

--- One drawn answer.
local record Answer
  mut method: string
  --- The bytes, less those after the answer, and those.
  mut bytes: string
  mut after: string
  mut body: string
  --- Whether its end is its connection's.
  mut ending: boolean
  --- Whether it allows another request.
  mut keeps: boolean
  sizes: mut {integer}
end

--- The answer `input` holds.
local function answer_of(input: string): Answer
  local interim, lines, chunks: mut {string}, mut {string}, mut {string} = {}, {}, {}
  local a: Answer = { method = "GET", bytes = "", after = "", body = "", ending = false, keeps = true, sizes = {} }
  local framing, keep = "length", "keep"
  for _, one in ipairs(Fuzz.unpack(input)) do
    local kind, rest = one:sub(1, 1), one:sub(2)
    if kind == "m" then
      a.method = rest
    elseif kind == "i" then
      interim[#interim + 1] = rest
    elseif kind == "h" then
      lines[#lines + 1] = rest
    elseif kind == "f" then
      framing = rest
    elseif kind == "k" then
      keep = rest
    elseif kind == "c" then
      chunks[#chunks + 1] = rest
    elseif kind == "t" then
      a.after = rest
    elseif kind == "s" then
      local size = math.max(1, math.tointeger(tonumber(rest)) or 1)
      a.sizes[#a.sizes + 1] = size
    end
  end
  if keep == "1.0" and framing == "chunked" then keep = "close" end
  local status = if framing == "204" or framing == "304" then framing else "200" end
  local body = table.concat(chunks)
  local encoded = body
  if framing == "length" then
    lines[#lines + 1] = "Content-Length: " .. tostring(#body)
  elseif framing == "chunked" then
    lines[#lines + 1] = "Transfer-Encoding: chunked"
    local parts: mut {string} = {}
    for _, chunk in ipairs(chunks) do
      parts[#parts + 1] = ("%x\r\n%s\r\n"):format(#chunk, chunk)
    end
    encoded = table.concat(parts) .. "0\r\n\r\n"
  end
  local bare = a.method == "HEAD" or status ~= "200"
  if bare then body, encoded = "", "" end
  if keep == "close" then lines[#lines + 1] = "Connection: close" end
  table.insert(lines, 1, (if keep == "1.0" then "HTTP/1.0 " else "HTTP/1.1 " end) .. status .. " Said")
  a.body, a.ending = body, not bare and framing == "end"
  if a.ending then a.after = "" end
  a.keeps = keep == "keep" and not a.ending
  a.bytes = table.concat(interim) .. table.concat(lines, "\r\n") .. "\r\n\r\n" .. encoded
  return a
end

--- `size` pieces of one byte.
local function bytewise(size: integer): {integer}
  local sizes: mut {integer} = {}
  for i = 1, size do
    sizes[i] = 1
  end
  return sizes
end

local function fuzz_an_answer_is_read_whole_and_keeps_its_connection_at_its_end(): Fuzz.Target
  return Fuzz.target({
    name = "http h1 answer",
    gen = gen_answer,
    check = function(input: string): boolean, string
      local a = answer_of(input)
      local first = ""
      for _, sizes in ipairs({ bytewise(0), a.sizes, bytewise(#a.bytes) }) do
        local got = exchange(a.method, a.bytes .. a.after, sizes)
        if not got.whole then return false, "not whole: " .. got.text end
        if got.text:sub(-#a.body - 6) ~= "body: " .. a.body then
          return false, ("body %q, not %q"):format(got.text, a.body)
        end
        if first == "" then first = got.text end
        if got.text ~= first then
          return false, ("%q, and in other pieces %q"):format(first, got.text)
        end
        local kept = got.kept
        if kept ~= nil then
          if not a.keeps then return false, "kept a connection its answer ends" end
          if kept ~= #a.bytes then
            return false, ("kept with %d bytes read of %d"):format(kept, #a.bytes)
          end
          Fuzz.label("kept")
        else
          if got.open then return false, "a connection neither kept nor closed" end
          if a.keeps and a.after == "" then return false, "closed a connection fit to keep" end
          Fuzz.label(if a.keeps then "bytes after" else "closed" end)
        end
      end
      return true, ""
    end,
    requires = { "kept", "bytes after", "closed" },
    shares = { kept = 0.2 },
  })
end

--- The bytes of a drawn answer, edited, and the pieces they come in.
local function gen_damaged(src: Fuzz.Source): string
  local a = answer_of(gen_answer(src))
  local fields: mut {string} = { a.method, Fuzz.mutate(src, a.bytes .. a.after, 4) }
  for _, size in ipairs(a.sizes) do
    fields[#fields + 1] = tostring(size)
  end
  return Fuzz.pack(fields)
end

local function fuzz_damaged_bytes_end_the_same_in_any_pieces(): Fuzz.Target
  return Fuzz.target({
    name = "http h1 damaged",
    gen = gen_damaged,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local method, data = fields[1] or "GET", fields[2] or ""
      local cuts: mut {integer} = {}
      for i = 3, #fields do
        cuts[#cuts + 1] = math.max(1, math.tointeger(tonumber(fields[i])) or 1)
      end
      local whole = exchange(method, data, {})
      Fuzz.label(if whole.whole then "read" elseif whole.text:find("^failed") ~= nil then "failed" else "cut" end)
      for _, sizes in ipairs({ cuts, bytewise(#data) }) do
        local got = exchange(method, data, sizes)
        if got.text ~= whole.text then
          return false, ("%q, and in other pieces %q"):format(whole.text, got.text)
        end
        if got.kept == nil and got.open then
          return false, "a connection neither kept nor closed"
        end
      end
      return true, ""
    end,
    requires = { "read", "failed", "cut" },
  })
end

--- Two answers over one connection, the first drawn as it is and the
--- second edited: the parser the first left reads the second as a new one
--- does.
local function fuzz_a_used_parser_reads_as_a_new_one(): Fuzz.Target
  return Fuzz.target({
    name = "http h1 used parser",
    gen = function(src: Fuzz.Source): string
      return Fuzz.pack({ gen_answer(src), gen_damaged(src) })
    end,
    check = function(input: string): boolean, string
      local both = Fuzz.unpack(input)
      local a = answer_of(both[1] or "")
      local parser = exchange(a.method, a.bytes, a.sizes).parser
      if parser == nil then return true, "" end
      Fuzz.label("used " .. a.method)
      local fields = Fuzz.unpack(both[2] or "")
      local method, data = fields[1] or "GET", fields[2] or ""
      local new = exchange(method, data, {})
      local used = exchange(method, data, {}, parser)
      if used.text ~= new.text or used.kept ~= new.kept then
        return false, ("a new parser %q, a used one %q"):format(new.text, used.text)
      end
      return true, ""
    end,
    requires = { "used GET", "used HEAD" },
  })
end
