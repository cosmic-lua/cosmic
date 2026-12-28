--- Builders for the tests of [`internal.cosmic.relay_wire`]: the bytes a program
--- sends the relay, whole or damaged by a test, and a read of its
--- reply.

local type Net = require("cosmic.net")

local record relay_wire_fixture
  --- What a synthetic ClientHello holds.
  record HelloOptions
    --- Host name for the server_name extension; omitted when nil.
    name?: string
    --- Length of the session id, 0 to 255.
    session?: integer
    --- Number of cipher suites, each two bytes; defaults to 1.
    suites?: integer
    --- Extensions written after the server_name extension, whole and in order.
    extra?: {string}
    --- Data for the server_name extension, used instead of data built from `name`.
    server_name?: string
    --- Target length of the hello body in bytes, reached by appending a padding extension; defaults to no padding.
    size?: integer
  end
end

--- Returns the bytes encoded by the hex digits in `text`.
function relay_wire_fixture.bytes(text: string): string
  return (text:gsub("%x%x", function(pair: string): string
    -- The pattern matched two hex digits, so `tonumber` reads them.
    return string.char((assert(math.tointeger(tonumber(pair, 16)), "two hex digits are an integer")))
  end))
end

--- Returns `value` encoded as a big-endian integer of `width` bytes.
function relay_wire_fixture.be(value: integer, width: integer): string
  local out: mut {string} = {}
  for i = width - 1, 0, -1 do
    out[#out + 1] = string.char((value >> (8 * i)) & 255)
  end
  return table.concat(out)
end

--- Returns one extension of `kind` holding `data`.
function relay_wire_fixture.extension(kind: integer, data: string): string
  return relay_wire_fixture.be(kind, 2) .. relay_wire_fixture.be(#data, 2) .. data
end

--- Returns the data for a server_name extension naming `name`.
function relay_wire_fixture.server_name(name: string): string
  local be = relay_wire_fixture.be
  local entry = "\0" .. be(#name, 2) .. name
  return be(#entry, 2) .. entry
end

--- Returns a ClientHello handshake message (its four-byte header and body).
function relay_wire_fixture.hello(opts?: relay_wire_fixture.HelloOptions): string
  local be = relay_wire_fixture.be
  opts = opts or {}
  local suites = opts.suites or 1
  local exts: mut {string} = {}
  local server_name = opts.server_name
  local name = opts.name
  if server_name ~= nil then
    exts[#exts + 1] = relay_wire_fixture.extension(0, server_name)
  elseif name ~= nil then
    exts[#exts + 1] = relay_wire_fixture.extension(0, relay_wire_fixture.server_name(name))
  end
  for _, extra in ipairs(opts.extra or {}) do
    exts[#exts + 1] = extra
  end
  local fixed = "\3\3" .. ("r"):rep(32) .. be(opts.session or 0, 1) .. ("s"):rep(opts.session or 0) ..
    be(2 * suites, 2) .. ("\0\47"):rep(suites) .. "\1\0"
  local joined = table.concat(exts)
  local size = opts.size
  if size ~= nil then
    local pad = size - (#fixed + 2 + #joined + 4)
    if pad < 0 then
      error("hello: size is smaller than the hello's own fields", 2)
    end
    joined = joined .. relay_wire_fixture.extension(21, ("\0"):rep(pad))
  end
  local body = fixed
  if joined ~= "" then
    body = fixed .. be(#joined, 2) .. joined
  end
  return "\1" .. be(#body, 3) .. body
end

--- Returns `message` split into handshake records: the first holds `sizes[1]` bytes, the next holds `sizes[2]` bytes,
--- and the last holds the rest. `version` sets the records' legacy version and defaults to 0x0301.
function relay_wire_fixture.records(message: string, sizes?: {integer}, version?: integer): string
  local out: mut {string} = {}
  local at = 1
  local function record(payload: string)
    table.insert(out, "\22" .. relay_wire_fixture.be(version or 0x0301, 2) .. relay_wire_fixture.be(#payload, 2) .. payload)
  end
  for _, size in ipairs(sizes or {}) do
    if at > #message then
      break
    end
    record(message:sub(at, at + size - 1))
    at = at + size
  end
  if at <= #message or #out == 0 then
    record(message:sub(at))
  end
  return table.concat(out)
end

--- Returns a MongoDB message (OP_MSG) of `size` total bytes with request id `request`. MongoDB is not TLS, but its
--- first bytes can look like a ClientHello record.
function relay_wire_fixture.mongodb(size: integer, request: integer): string
  local head = string.pack("<I4I4I4I4", size, request, 0, 2013)
  return head .. ("\0"):rep(size - #head)
end

--- Returns a CONNECT request for `target` with `headers` (whole lines, no CRLF).
function relay_wire_fixture.connect(target: string, headers?: {string}, version?: string): string
  local lines = { "CONNECT " .. target .. " " .. (version or "HTTP/1.1") }
  for _, header in ipairs(headers or {}) do
    lines[#lines + 1] = header
  end
  return table.concat(lines, "\r\n") .. "\r\n\r\n"
end

--- Returns the sixteen bytes of the IPv6 address `text`, in the form [`internal.cosmic.relay_wire`] writes (lower
--- case, `::` at most once).
function relay_wire_fixture.ipv6_bytes(text: string): string
  local function side(part: string): {integer}
    local out: mut {integer} = {}
    for piece in part:gmatch("[^:]+") do
      out[#out + 1] = assert(math.tointeger(tonumber(piece, 16)), "an IPv6 piece is hex digits: " .. piece)
    end
    return out
  end
  local gap = text:find("::", 1, true)
  local left = side((gap and text:sub(1, gap - 1)) or text)
  local right = (gap and side(text:sub(gap + 2))) or {}
  local all: mut {integer} = {}
  for _, g in ipairs(left) do
    all[#all + 1] = g
  end
  for _ = 1, 8 - #left - #right do
    all[#all + 1] = 0
  end
  for _, g in ipairs(right) do
    all[#all + 1] = g
  end
  local out: mut {string} = {}
  for _, g in ipairs(all) do
    out[#out + 1] = relay_wire_fixture.be(g, 2)
  end
  return table.concat(out)
end

--- Returns a SOCKS5 request: version 5, `command`, reserved 0, `atyp`, `address` (its bytes, with a domain's length
--- in front) and `port`.
function relay_wire_fixture.socks_request(command: integer, atyp: integer, address: string, port: integer): string
  return "\5" .. string.char(command) .. "\0" .. string.char(atyp) .. address .. relay_wire_fixture.be(port, 2)
end

--- Reads and returns exactly `count` bytes from `conn`, failing the test if `conn` ends before `count` bytes are
--- read.
function relay_wire_fixture.read_exact(conn: Net.Conn, count: integer): string
  local out = ""
  while #out < count do
    local data, why = conn:read(count - #out)
    assert(data ~= nil and data ~= false, "the connection ended with " .. tostring(#out) .. " read of " .. tostring(count) .. " wanted: " .. tostring(why))
    out = out .. data
  end
  return out
end

return relay_wire_fixture
