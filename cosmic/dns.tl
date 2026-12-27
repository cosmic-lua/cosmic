--- DNS messages (RFC 1035): bytes in, records out, and back. This module is the codec alone. It opens no sockets and
--- performs no lookups. Use [`cosmic.net.resolve`] to ask the system's resolver for a host's addresses. Use this
--- module when a program speaks DNS itself, such as a server, a test stand-in for a server, or multicast DNS.
---
--- [`Dns.decode`] reads a message and [`Dns.encode`] writes one. [`Dns.query`] builds a message that asks one
--- question, and [`Dns.reply`] builds an empty response to a query.
---
--- A name is text: its labels joined by dots, with no trailing dot, and `.` alone for the root. A label holds 1 to 63
--- bytes of any value. The text escapes bytes that would not read back, as a master file does (RFC 1035 section 5.1).
--- `\.` is a dot inside a label, `\\` is a backslash, and `\DDD` is the byte of that decimal value for control bytes
--- (0 to 31 and 127). Every other byte stands for itself, so a UTF-8 label reads as text. A name's text always reads
--- back as the same labels, whatever their bytes. [`Dns.labels`] and [`Dns.name`] convert between text and labels.
--- This module does not change the case of a name or read Punycode. Names that differ only in ASCII letter case are
--- the same name in DNS, so comparing them is up to the caller.
---
--- An internet-class record stores its typed data in a dedicated field: `address` for A and AAAA, `target` for NS,
--- CNAME and PTR, `svcb` for SVCB and HTTPS, and `mx`, `txt`, `srv`, `soa` and `caa` for their matching types. A
--- record of any other type or class has only `rdata`, the raw bytes of its data. [`Dns.attributes`] reads the
--- strings of a TXT record as DNS-SD keys and values.
---
--- [`Dns.decode`] accepts untrusted bytes. It never raises and never reads outside the message. A compression pointer
--- must point past the header and before the current labels, and a name follows at most 127 pointers, so no name can
--- loop. If the header counts more questions and records than the bytes can hold, decoding fails before reading any.
--- Decoding is strict. It returns nil and a failure for a name over 255 bytes, a record whose data does not match its
--- type, or bytes after the last record.
---
--- [`Dns.encode`] writes every name in full with no compression, so the encoded message may be longer than the one
--- that was read.
--- @computes

local DnsMessage = require("internal.cosmic.dns_message")
local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local raw = require("internal.cosmic.dns")
local String = require("cosmic.string")

local record Dns
  --- The data of an MX record.
  type Mx = DnsMessage.Mx

  --- The data of an SRV record (RFC 2782).
  type Srv = DnsMessage.Srv

  --- The data of an SOA record.
  type Soa = DnsMessage.Soa

  --- The data of a CAA record (RFC 8659).
  type Caa = DnsMessage.Caa

  --- The data of an SVCB or HTTPS record (RFC 9460).
  type Svcb = DnsMessage.Svcb

  --- One question of a message.
  type Question = DnsMessage.Question

  --- One resource record of a message.
  type Record = DnsMessage.Record

  --- A whole message.
  type Message = DnsMessage.Message

  --- The type of an IPv4 address.
  A: integer
  --- The type of the name of a zone's server.
  NS: integer
  --- The type of the name another name stands for.
  CNAME: integer
  --- The type of the start of a zone of authority.
  SOA: integer
  --- The type of a pointer to a name.
  PTR: integer
  --- The type of a mail exchange.
  MX: integer
  --- The type of strings of text.
  TXT: integer
  --- The type of an IPv6 address (RFC 3596).
  AAAA: integer
  --- The type of the host and port of a service (RFC 2782).
  SRV: integer
  --- The type of an endpoint of a service and the params to reach it by (RFC 9460).
  SVCB: integer
  --- The type of an endpoint of an `https` or `http` origin, with the data of an SVCB record (RFC 9460).
  HTTPS: integer
  --- The query type that asks for all records of a name.
  ANY: integer
  --- The type of a property of the certificate authorities that may issue for a name (RFC 8659).
  CAA: integer
  --- The class of the internet.
  IN: integer
end

Dns.A = 1
Dns.NS = 2
Dns.CNAME = 5
Dns.SOA = 6
Dns.PTR = 12
Dns.MX = 15
Dns.TXT = 16
Dns.AAAA = 28
Dns.SRV = 33
Dns.SVCB = 64
Dns.HTTPS = 65
Dns.ANY = 255
Dns.CAA = 257
Dns.IN = 1

--- Maximum bytes for a name on the wire (RFC 1035), including each label's length byte and the root byte.
local MAX_NAME <const> = 255

--- Maximum bytes in one label. The top two bits of a length byte mark that what follows is not a label.
local MAX_LABEL <const> = 63

--- The bytes a message holds over TCP, where two bytes give its length.
local MAX_MESSAGE <const> = 65535

--- Escape sequences for bytes in a name that would not read back directly.
local escapes: mut {string: string} = { ["."] = "\\.", ["\\"] = "\\\\" }
for byte = 0, 31 do
  escapes[string.char(byte)] = ("\\%03d"):format(byte)
end
escapes["\x7f"] = "\\127"

--- Returns `label` escaped for use in name text.
local function escaped(label: string): string
  return (label:gsub("[%c.\\]", escapes))
end

--- Returns the name text formed from `labels`, where each label may contain any bytes. An empty list returns the
--- root, `.`. Returns nil and a failure if any label is empty or over 63 bytes, or if the name exceeds 255 bytes on
--- the wire.
function Dns.name(labels: {string}): (string) | (nil, Failure)
  local parts: mut {string} = {}
  local size = 1
  for i, label in ipairs(labels) do
    if label == "" then
      return nil, Failure.new(("dns: label %d of the name is empty"):format(i))
    end
    if #label > MAX_LABEL then
      return nil, Failure.new(("dns: label %d of the name is %s, and a label holds 63"):format(i, String.counted(#label, "byte")))
    end
    size = size + 1 + #label
    parts[i] = escaped(label)
  end
  if size > MAX_NAME then
    return nil, Failure.new(("dns: the name is %s on the wire, and a name holds 255"):format(String.counted(size, "byte")))
  end
  if #parts == 0 then return "." end
  return table.concat(parts, ".")
end

--- Returns the unescaped byte labels of `name`. The root (`.` or the empty string) returns an empty list, and a
--- trailing dot is ignored. A backslash before a non-digit gives that character.
---
--- Returns nil and a failure if:
--- - a label is empty or over 63 bytes,
--- - the name exceeds 255 bytes on the wire,
--- - a backslash ends the text, or
--- - digits after a backslash are not three digits from `\000` to `\255`.
function Dns.labels(name: string): ({string}) | (nil, Failure)
  local labels: mut {string} = {}
  if name == "" or name == "." then return labels end
  local pieces: mut {string} = {}
  local size = 1
  local pos = 1
  while true do
    local at = name:find("[.\\]", pos) or (#name + 1)
    if at > pos then
      local plain = name:sub(pos, at - 1)
      pieces[#pieces + 1] = plain
    end
    if at <= #name and name:sub(at, at) == "\\" then
      local digits = name:match("^%d%d%d", at + 1)
      local byte = if digits ~= nil then math.tointeger(tonumber(digits)) else nil end
      if byte ~= nil then
        if byte > 255 then
          return nil, Failure.new(("dns: the escape \\%s in '%s' is not a valid byte"):format(digits, name))
        end
        local char = string.char(byte)
        pieces[#pieces + 1] = char
        pos = at + 4
      elseif at == #name or name:find("^%d", at + 1) ~= nil then
        return nil, Failure.new(("dns: a backslash in '%s' is followed by neither a character nor three digits"):format(name))
      else
        local char = name:sub(at + 1, at + 1)
        pieces[#pieces + 1] = char
        pos = at + 2
      end
    else
      local label = table.concat(pieces)
      if label == "" then
        return nil, Failure.new(("dns: a label of '%s' is empty"):format(name))
      end
      if #label > MAX_LABEL then
        return nil, Failure.new(("dns: label %d of '%s' is %s, and a label holds 63"):format(#labels + 1, name,
          String.counted(#label, "byte")))
      end
      size = size + 1 + #label
      labels[#labels + 1] = label
      pieces = {}
      -- A dot that ends the text is the root's, and starts no label.
      if at >= #name then break end
      pos = at + 1
    end
  end
  if size > MAX_NAME then
    return nil, Failure.new(("dns: '%s' is %s on the wire, and a name holds 255"):format(name, String.counted(size, "byte")))
  end
  return labels
end

--- Returns the strings of a TXT record parsed as DNS-SD keys and values (RFC 6763 section 6). Each string is a key,
--- `=`, and a value of any bytes. Keys are converted to lower case because DNS-SD keys are case-insensitive. If a key
--- appears more than once, the first value wins, as the RFC requires. A string with no `=` and a string ending in `=`
--- both give the value ""; read `txt` directly if you must tell them apart. Empty strings and strings starting with
--- `=` have no key and are ignored.
function Dns.attributes(txt: {Codec.Bytes}): {string: Codec.Bytes}
  local out: mut {string: Codec.Bytes} = {}
  for _, text in ipairs(txt) do
    local equals = text:find("=", 1, true)
    local key = (if equals ~= nil then text:sub(1, equals - 1) else text end):lower()
    if key ~= "" and out[key] == nil then
      out[key] = if equals ~= nil then text:sub(equals + 1) else "" end
    end
  end
  return out
end

--- Returns `name` in wire format (each label prefixed by its length, ending with the root's zero byte), or nil and a
--- failure.
local function wire_name(name: string): (string) | (nil, Failure)
  local labels, why = Dns.labels(name)
  if labels == nil then return nil, why end
  local parts: mut {string} = {}
  for i, label in ipairs(labels) do
    parts[i] = string.char(#label) .. label
  end
  parts[#parts + 1] = "\0"
  return table.concat(parts)
end

--- Returns the `size` bytes of IP address `text` as a string, or nil if `text` is not a valid address of that size.
--- Parsing uses [`Ip.address`] (IPv4 as four decimal numbers from 0 to 255 with no leading zeros, or IPv6).
local function address_bytes(text: string, size: integer): string?
  local bytes = Ip.address(text)
  if bytes == nil or #bytes ~= size then return nil end
  return string.char(table.unpack(bytes))
end

--- Decodes a DNS message from `data`, which may be untrusted bytes. Never raises. Every decoded record has `rdata`,
--- plus the typed field listed in the module doc when applicable.
---
--- Returns nil and a failure if:
--- - `data` ends early,
--- - the header counts more items than `data` can hold,
--- - a name is malformed,
--- - an internet-class record's data does not match its type, or
--- - bytes follow the last record.
function Dns.decode(data: Codec.Bytes): (Dns.Message) | (nil, Failure)
  local message, why = raw.decode(data)
  if message == nil then return nil, Failure.new("dns: " .. why) end
  return message
end

--- Returns true if `value` fits in an unsigned `bits`-bit integer.
local function fits(value: integer, bits: integer): boolean
  return value >= 0 and (value >> bits) == 0
end

--- Returns `mask` if `set` is true, else no bit.
local function bit(set: boolean, mask: integer): integer
  return if set then mask else 0 end
end

--- Returns `value` as two bytes, high byte first.
local function b16(value: integer): string
  return string.char((value >> 8) & 0xff, value & 0xff)
end

--- Returns `value` as four bytes, high byte first.
local function b32(value: integer): string
  return b16(value >> 16) .. b16(value)
end

--- Returns the `rdata` of `record`, or nil and a failure if it is absent.
local function raw_rdata(record: Dns.Record): (string) | (nil, Failure)
  local rdata = record.rdata
  if rdata == nil then
    return nil, Failure.new(("dns: a record of type %d and class %d has neither the field of its type nor rdata"):format(
      record.type, record.class))
  end
  return rdata
end

--- Returns the concatenated `size`-byte wire addresses for `addresses`, or nil if the list is empty or any address is
--- invalid.
local function hint_bytes(addresses: {string}, size: integer): string?
  local parts: mut {string} = {}
  for i, address in ipairs(addresses) do
    local bytes = address_bytes(address, size)
    if bytes == nil then return nil end
    parts[i] = bytes
  end
  if #parts == 0 then return nil end
  return table.concat(parts)
end

--- The keys of the params of an SVCB record that have a field.
local MANDATORY <const> = 0
local ALPN <const> = 1
local NO_DEFAULT_ALPN <const> = 2
local PORT <const> = 3
local IPV4HINT <const> = 4
local ECH <const> = 5
local IPV6HINT <const> = 6

--- Returns a failure reporting that SVCB parameter `param` is malformed.
local function misshapen(param: string): Failure
  return Failure.new(("dns: the %s of an SVCB or HTTPS record has the wrong shape"):format(param))
end

--- Returns `svcb` in wire format with its parameters ordered by key, or nil and a failure.
local function wire_svcb(svcb: Dns.Svcb): (string) | (nil, Failure)
  if not fits(svcb.priority, 16) then
    return nil, Failure.new("dns: the priority of an SVCB or HTTPS record is not 0 to 65535")
  end
  local target, why = wire_name(svcb.target)
  if target == nil then return nil, why end
  local parts: mut {string} = { b16(svcb.priority) .. target }
  local function param(key: integer, value: string)
    local bytes = b16(key) .. b16(#value) .. value
    parts[#parts + 1] = bytes
  end
  local mandatory, alpn, port = svcb.mandatory, svcb.alpn, svcb.port
  local ipv4hint, ech, ipv6hint, others = svcb.ipv4hint, svcb.ech, svcb.ipv6hint, svcb.others
  if mandatory ~= nil then
    local keys: mut {string} = {}
    local last = MANDATORY
    for _, key in ipairs(mandatory) do
      if not fits(key, 16) or key <= last then return nil, misshapen("mandatory") end
      local bytes = b16(key)
      keys[#keys + 1] = bytes
      last = key
    end
    if #keys == 0 then return nil, misshapen("mandatory") end
    param(MANDATORY, table.concat(keys))
  end
  if alpn ~= nil then
    local names: mut {string} = {}
    for i, name in ipairs(alpn) do
      if #name < 1 or #name > 255 then return nil, misshapen("alpn") end
      names[i] = string.char(#name) .. name
    end
    if #names == 0 then return nil, misshapen("alpn") end
    param(ALPN, table.concat(names))
  end
  if svcb.no_default_alpn == true then param(NO_DEFAULT_ALPN, "") end
  if port ~= nil then
    if not fits(port, 16) then return nil, misshapen("port") end
    param(PORT, b16(port))
  end
  if ipv4hint ~= nil then
    local bytes = hint_bytes(ipv4hint, 4)
    if bytes == nil then return nil, misshapen("ipv4hint") end
    param(IPV4HINT, bytes)
  end
  if ech ~= nil then
    if ech == "" then return nil, misshapen("ech") end
    param(ECH, ech)
  end
  if ipv6hint ~= nil then
    local bytes = hint_bytes(ipv6hint, 16)
    if bytes == nil then return nil, misshapen("ipv6hint") end
    param(IPV6HINT, bytes)
  end
  if others ~= nil then
    local keys: mut {integer} = {}
    for key in pairs(others) do
      if not fits(key, 16) or key <= IPV6HINT then
        return nil, Failure.new(("dns: the key %d of another param of an SVCB or HTTPS record is not 7 to 65535"):format(key))
      end
      keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      param(key, others[key] or "")
    end
  end
  return table.concat(parts)
end

--- Returns the wire-format data for `record`, or nil and a failure. Uses the typed field for an internet-class record
--- that sets it, and `rdata` otherwise.
local function rdata_of(record: Dns.Record): (string) | (nil, Failure)
  local rtype = record.type
  local address, target, mx, txt, srv, soa, caa, svcb = record.address, record.target, record.mx, record.txt,
    record.srv, record.soa, record.caa, record.svcb
  -- Another class gives a type's data another shape, so only `rdata` is written for it.
  if record.class ~= Dns.IN then return raw_rdata(record) end
  if (rtype == Dns.A or rtype == Dns.AAAA) and address ~= nil then
    local bytes = address_bytes(address, if rtype == Dns.A then 4 else 16 end)
    if bytes == nil then
      return nil, Failure.new(("dns: '%s' is not an %s address"):format(address, if rtype == Dns.A then "IPv4" else "IPv6" end))
    end
    return bytes
  elseif (rtype == Dns.NS or rtype == Dns.CNAME or rtype == Dns.PTR) and target ~= nil then
    return wire_name(target)
  elseif rtype == Dns.MX and mx ~= nil then
    if not fits(mx.preference, 16) then
      return nil, Failure.new("dns: the preference of an MX record is not 0 to 65535")
    end
    local exchange, why = wire_name(mx.exchange)
    if exchange == nil then return nil, why end
    return b16(mx.preference) .. exchange
  elseif rtype == Dns.TXT and txt ~= nil then
    local parts: mut {string} = {}
    for i, text in ipairs(txt) do
      if #text > 255 then
        return nil, Failure.new(("dns: string %d of a TXT record is %s, and a string holds 255"):format(i,
          String.counted(#text, "byte")))
      end
      parts[i] = string.char(#text) .. text
    end
    if #parts == 0 then return "\0" end
    return table.concat(parts)
  elseif rtype == Dns.SRV and srv ~= nil then
    if not (fits(srv.priority, 16) and fits(srv.weight, 16) and fits(srv.port, 16)) then
      return nil, Failure.new("dns: a number of an SRV record is not 0 to 65535")
    end
    local host, why = wire_name(srv.target)
    if host == nil then return nil, why end
    return b16(srv.priority) .. b16(srv.weight) .. b16(srv.port) .. host
  elseif rtype == Dns.SOA and soa ~= nil then
    if not (fits(soa.serial, 32) and fits(soa.refresh, 32) and fits(soa.retry, 32) and fits(soa.expire, 32) and
        fits(soa.minimum, 32)) then
      return nil, Failure.new("dns: a number of an SOA record is not 0 to 4294967295")
    end
    local mname, mname_why = wire_name(soa.mname)
    if mname == nil then return nil, mname_why end
    local rname, rname_why = wire_name(soa.rname)
    if rname == nil then return nil, rname_why end
    return mname .. rname .. b32(soa.serial) .. b32(soa.refresh) .. b32(soa.retry) .. b32(soa.expire) ..
      b32(soa.minimum)
  elseif rtype == Dns.CAA and caa ~= nil then
    if not fits(caa.flags, 8) then
      return nil, Failure.new("dns: the flags of a CAA record are not 0 to 255")
    end
    if #caa.tag < 1 or #caa.tag > 255 then
      return nil, Failure.new(("dns: the tag of a CAA record is %s, and a tag holds 1 to 255"):format(
        String.counted(#caa.tag, "byte")))
    end
    return string.char(caa.flags, #caa.tag) .. caa.tag .. caa.value
  elseif (rtype == Dns.SVCB or rtype == Dns.HTTPS) and svcb ~= nil then
    return wire_svcb(svcb)
  end
  return raw_rdata(record)
end

--- Returns `record` in wire format, or nil and a failure.
local function wire_record(record: Dns.Record): (string) | (nil, Failure)
  local name, why = wire_name(record.name)
  if name == nil then return nil, why end
  if not fits(record.type, 16) then return nil, Failure.new("dns: the type is not 0 to 65535") end
  if not fits(record.class, 15) then return nil, Failure.new("dns: the class is not 0 to 32767") end
  if not fits(record.ttl_seconds, 32) then
    return nil, Failure.new("dns: the ttl is not 0 to 4294967295")
  end
  local rdata, rdata_why = rdata_of(record)
  if rdata == nil then return nil, rdata_why end
  if #rdata > 65535 then
    return nil, Failure.new(("dns: the data is %s, and a record holds 65535"):format(String.counted(#rdata, "byte")))
  end
  return name .. b16(record.type) .. b16(record.class | bit(record.cache_flush, 0x8000)) ..
    b32(record.ttl_seconds) .. b16(#rdata) .. rdata
end

--- A message section paired with the name used in failure messages.
local record Section
  what: string
  records: {Dns.Record}
end

--- Encodes `message` as wire-format bytes. For an internet-class record that sets its typed field, encoding uses that
--- field and ignores `rdata`, so edits to a decoded record take effect. All other records are written from `rdata` as
--- given. Names are written in full with no compression.
---
--- Returns nil and a failure if:
--- - a number does not fit its field,
--- - a name is invalid,
--- - an address does not match its record's type,
--- - a TXT record string exceeds 255 bytes,
--- - an SVCB or HTTPS parameter breaks [`Dns.Svcb`] rules (such as an empty list or `mandatory` out of order),
--- - a record has neither its typed field nor `rdata`, or
--- - the encoded message exceeds 65535 bytes.
function Dns.encode(message: Dns.Message): (Codec.Bytes) | (nil, Failure)
  if not fits(message.id, 16) then return nil, Failure.new("dns: the id is not 0 to 65535") end
  if not fits(message.opcode, 4) then return nil, Failure.new("dns: the opcode is not 0 to 15") end
  if not fits(message.rcode, 4) then return nil, Failure.new("dns: the rcode is not 0 to 15") end
  local sections: {Section} = {
    { what = "answer", records = message.answers },
    { what = "authority", records = message.authorities },
    { what = "additional", records = message.additionals },
  }
  local flags = bit(message.response, 0x8000) | (message.opcode << 11) | bit(message.authoritative, 0x0400) |
    bit(message.truncated, 0x0200) | bit(message.recursion_desired, 0x0100) |
    bit(message.recursion_available, 0x0080) | bit(message.authentic_data, 0x0020) |
    bit(message.checking_disabled, 0x0010) | message.rcode
  if #message.questions > 65535 then
    return nil, Failure.new("dns: a message holds 65535 questions at most")
  end
  local parts: mut {string} = { b16(message.id) .. b16(flags) .. b16(#message.questions) }
  for _, section in ipairs(sections) do
    if #section.records > 65535 then
      return nil, Failure.new(("dns: a message holds 65535 %s records at most"):format(section.what))
    end
    local count = b16(#section.records)
    parts[#parts + 1] = count
  end
  for i, question in ipairs(message.questions) do
    local name, why = wire_name(question.name)
    if name == nil then return nil, Failure.within(why, ("dns: question %d"):format(i)) end
    if not fits(question.type, 16) then
      return nil, Failure.new(("dns: question %d: the type is not 0 to 65535"):format(i))
    end
    if not fits(question.class, 15) then
      return nil, Failure.new(("dns: question %d: the class is not 0 to 32767"):format(i))
    end
    local bytes = name .. b16(question.type) .. b16(question.class | bit(question.unicast_response, 0x8000))
    parts[#parts + 1] = bytes
  end
  for _, section in ipairs(sections) do
    for i, record in ipairs(section.records) do
      local bytes, why = wire_record(record)
      if bytes == nil then
        return nil, Failure.within(why, ("dns: %s %d"):format(section.what, i))
      end
      parts[#parts + 1] = bytes
    end
  end
  local out = table.concat(parts)
  if #out > MAX_MESSAGE then
    return nil, Failure.new(("dns: the message is %s, and a message holds 65535"):format(String.counted(#out, "byte")))
  end
  return out
end

--- Returns a query for records of type `rtype` and the internet class at `name`, with identifier `id` and recursion
--- desired, as a resolver client sends it. Multicast DNS uses an `id` of 0. A query to a server needs an
--- unpredictable `id` to distinguish its response from a forged one.
function Dns.query(name: string, rtype: integer, id: integer): Dns.Message
  return {
    id = id,
    response = false,
    opcode = 0,
    authoritative = false,
    truncated = false,
    recursion_desired = true,
    recursion_available = false,
    authentic_data = false,
    checking_disabled = false,
    rcode = 0,
    questions = { { name = name, type = rtype, class = Dns.IN, unicast_response = false } },
    answers = {},
    authorities = {},
    additionals = {},
  }
end

--- Returns an empty response to `query` with no error and no records. It copies the id, opcode, recursion-desired and
--- checking-disabled bits, and the questions in a new list. A server fills in the rest with a spread:
--- `{ ...Dns.reply(query), authoritative = true, answers = records }`.
function Dns.reply(query: Dns.Message): Dns.Message
  return {
    id = query.id,
    response = true,
    opcode = query.opcode,
    authoritative = false,
    truncated = false,
    recursion_desired = query.recursion_desired,
    recursion_available = false,
    authentic_data = false,
    checking_disabled = query.checking_disabled,
    rcode = 0,
    questions = table.move(query.questions, 1, #query.questions, 1, {}),
    answers = {},
    authorities = {},
    additionals = {},
  }
end

return Dns
