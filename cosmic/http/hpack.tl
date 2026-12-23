--- HPACK, the header compression of HTTP/2 (RFC 7541): an [`Encoder`]
--- turns a list of header fields into a header block and a [`Decoder`]
--- reads one back. Each keeps the dynamic table of its direction of a
--- connection, so the blocks of one connection go through one encoder
--- (or decoder) in the order they are sent (or received).
---
---     local encoder = Hpack.encoder()
---     local decoder = Hpack.decoder()
---     local block = encoder:encode({ { name = ":method", value = "GET" }, { name = "x-id", value = "7" } })
---     local fields = assert(decoder:decode(block))
---     local field = fields[2]!
---     assert(field.name == "x-id" and field.value == "7")
---
--- A decoder that fails with [`Hpack.MALFORMED`] has lost its place in
--- the table, so the connection it serves cannot go on (a
--- COMPRESSION_ERROR in HTTP/2). One that fails with [`Hpack.TOO_LARGE`]
--- read the whole block and is still in step: only that header list is
--- refused.
--- @public
--- @computes

local Failure = require("cosmic.failure")
local String = require("cosmic.string")

local record Hpack
  --- One header field. Names are lowercase in HTTP/2; neither side here
  --- changes or checks a name's case.
  record Field
    --- The field's name.
    name: string
    --- The field's value.
    value: string
    --- That the field must never enter a dynamic table, at this hop or
    --- the next (a never-indexed literal): for a secret a peer could
    --- otherwise probe for through the table's compression.
    sensitive?: boolean
  end

  --- When an encoder writes a string with the Huffman code: "shorter",
  --- where that is shorter than the plain bytes; "always"; or "never".
  enum Huffman
    "shorter"
    "always"
    "never"
  end

  record EncoderOptions
    --- The largest dynamic table the encoder uses, in the RFC's measure
    --- (each entry's name and value lengths plus 32): 4096 when nil, the
    --- size every peer starts with. [`Encoder.limit`] lowers it to what
    --- the peer allows.
    max_size?: integer
    --- "shorter" when nil.
    huffman?: Hpack.Huffman
  end

  record DecoderOptions
    --- The largest dynamic table a block may ask for, as sent in
    --- SETTINGS_HEADER_TABLE_SIZE: 4096 when nil.
    max_size?: integer
    --- The largest header list a block may decode to, each field counted
    --- as its name and value lengths plus 32 (SETTINGS_MAX_HEADER_LIST_SIZE):
    --- 256 KiB when nil. A larger one fails with [`Hpack.TOO_LARGE`].
    max_list_bytes?: integer
  end

  --- What [`Hpack.encoder`] returns.
  interface Encoder
    --- The header block for `fields`, in order. It enters a field in the
    --- dynamic table unless it is `sensitive`, and refers to an entry
    --- where one matches.
    encode: function(self: Encoder, fields: {Hpack.Field}): string
    --- Sets the largest dynamic table the peer allows (its
    --- SETTINGS_HEADER_TABLE_SIZE). The encoder uses the smaller of
    --- that and its own `max_size`, and the next block tells the peer.
    limit: function(self: Encoder, peer_max: integer)
    --- The dynamic table's entries, newest first.
    entries: function(self: Encoder): {Hpack.Field}
    --- The dynamic table's size, in the RFC's measure.
    size: function(self: Encoder): integer
  end

  --- What [`Hpack.decoder`] returns.
  interface Decoder
    --- The fields of one whole header block, in order; nil and a
    --- [`Failure`] whose `code` is [`Hpack.MALFORMED`] or
    --- [`Hpack.TOO_LARGE`] (see the module's description).
    decode: function(self: Decoder, block: string): ({Hpack.Field}) | (nil, Failure)
    --- The dynamic table's entries, newest first.
    entries: function(self: Decoder): {Hpack.Field}
    --- The dynamic table's size, in the RFC's measure.
    size: function(self: Decoder): integer
  end

  --- The `code` of a [`Failure`] for a block that breaks the format.
  MALFORMED: integer
  --- The `code` of a [`Failure`] for a header list past `max_list_bytes`.
  TOO_LARGE: integer
end

Hpack.MALFORMED = 1
Hpack.TOO_LARGE = 2

local DEFAULT_TABLE_SIZE <const> = 4096
local DEFAULT_LIST_BYTES <const> = 256 * 1024
--- What an entry costs beyond its name and value (RFC 7541 4.1).
local ENTRY_OVERHEAD <const> = 32
--- The largest integer a block may hold: more than any length or index a
--- sane peer sends, and far from wrapping.
local MOST_INTEGER <const> = 0x7fffffff

--- The static table (RFC 7541 Appendix A), by index from 1.
local STATIC_NAMES <const>: {string} = {
  ":authority", ":method", ":method", ":path", ":path", ":scheme", ":scheme", ":status", ":status", ":status",
  ":status", ":status", ":status", ":status", "accept-charset", "accept-encoding", "accept-language",
  "accept-ranges", "accept", "access-control-allow-origin", "age", "allow", "authorization", "cache-control",
  "content-disposition", "content-encoding", "content-language", "content-length", "content-location",
  "content-range", "content-type", "cookie", "date", "etag", "expect", "expires", "from", "host", "if-match",
  "if-modified-since", "if-none-match", "if-range", "if-unmodified-since", "last-modified", "link", "location",
  "max-forwards", "proxy-authenticate", "proxy-authorization", "range", "referer", "refresh", "retry-after",
  "server", "set-cookie", "strict-transport-security", "transfer-encoding", "user-agent", "vary", "via",
  "www-authenticate",
}
local STATIC_VALUES <const>: {integer: string} = {
  [2] = "GET", [3] = "POST", [4] = "/", [5] = "/index.html", [6] = "http", [7] = "https", [8] = "200", [9] = "204",
  [10] = "206", [11] = "304", [12] = "400", [13] = "404", [14] = "500", [16] = "gzip, deflate",
}
local STATIC_COUNT <const> = #STATIC_NAMES

--- The first static index of each name, and of each name and value.
local static_name: {string: integer} = {}
local static_pair: {string: integer} = {}
do
  local names: mut {string: integer} = {}
  local pairs_: mut {string: integer} = {}
  for i = STATIC_COUNT, 1, -1 do
    local name = STATIC_NAMES[i]!
    names[name] = i
    pairs_[name .. "\0" .. (STATIC_VALUES[i] or "")] = i
  end
  static_name = names
  static_pair = pairs_
end

--- The Huffman code's length for each byte 0..255 (RFC 7541 Appendix B).
--- The code is canonical, so the lengths alone fix it: codes are given
--- in order of length, then of symbol, each the last plus one, shifted
--- left as the length grows. EOS (256) is 30 ones.
local CODE_LENGTHS <const>: {integer} = {
  13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28,
  28, 28, 28, 28, 6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15,
  6, 12, 10, 13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
  15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5, 6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28, 20, 22,
  20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23, 24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23,
  23, 24, 22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21, 23, 22, 23, 23, 20, 22,
  22, 22, 23, 22, 22, 23, 26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26,
  27, 24, 21, 21, 26, 26, 28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23, 26, 27,
  26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
}
local EOS <const> = 256
local EOS_LENGTH <const> = 30

--- Each byte's code, by byte from 0 (index byte + 1), and the symbol of
--- each code, keyed by its length times 2^32 plus the code.
local codes: {integer: integer} = {}
local symbols: {integer: integer} = {}
do
  local order: mut {integer} = {}
  for sym = 0, EOS do
    order[#order + 1] = sym
  end
  local function length(sym: integer): integer
    return if sym == EOS then EOS_LENGTH else CODE_LENGTHS[sym + 1]! end
  end
  table.sort(order, function(a: integer, b: integer): boolean
    local la, lb = length(a), length(b)
    if la ~= lb then return la < lb end
    return a < b
  end)
  local made: mut {integer: integer} = {}
  local by_code: mut {integer: integer} = {}
  local code, previous = -1, length(order[1]!)
  for _, sym in ipairs(order) do
    local l = length(sym)
    code = (code + 1) << (l - previous)
    previous = l
    if sym ~= EOS then made[sym + 1] = code end
    by_code[(l << 32) | code] = sym
  end
  codes = made
  symbols = by_code
end

--- `text` in the Huffman code, padded to a byte with the start of EOS.
function Hpack.huffman_encode(text: string): string
  local out: mut {string} = {}
  local bits, held = 0, 0
  for i = 1, #text do
    local b = text:byte(i)!
    local l = CODE_LENGTHS[b + 1]!
    bits = (bits << l) | codes[b + 1]!
    held = held + l
    while held >= 8 do
      held = held - 8
      out[#out + 1] = string.char((bits >> held) & 0xff)
    end
    bits = bits & ((1 << held) - 1)
  end
  if held > 0 then
    out[#out + 1] = string.char(((bits << (8 - held)) | ((1 << (8 - held)) - 1)) & 0xff)
  end
  return table.concat(out)
end

--- How many bytes [`Hpack.huffman_encode`] makes of `text`.
local function huffman_length(text: string): integer
  local bits = 0
  for i = 1, #text do
    bits = bits + CODE_LENGTHS[text:byte(i)! + 1]!
  end
  return (bits + 7) // 8
end

--- The text whose Huffman code is `data`, or nil and why: a code that is
--- EOS, or padding that is longer than 7 bits or is not the start of EOS
--- (RFC 7541 5.2).
function Hpack.huffman_decode(data: string): (string) | (nil, Failure)
  local out: mut {string} = {}
  local code, length = 0, 0
  for i = 1, #data do
    local b = data:byte(i)!
    for shift = 7, 0, -1 do
      code = (code << 1) | ((b >> shift) & 1)
      length = length + 1
      if length >= 5 then
        local sym = symbols[(length << 32) | code]
        if sym ~= nil then
          if sym == EOS then
            return nil, Failure.coded("hpack: a string holds EOS", Hpack.MALFORMED)
          end
          out[#out + 1] = string.char(sym)
          code, length = 0, 0
        elseif length >= EOS_LENGTH then
          return nil, Failure.coded("hpack: a string holds no code", Hpack.MALFORMED)
        end
      end
    end
  end
  if length > 7 or code ~= (1 << length) - 1 then
    return nil, Failure.coded("hpack: a string's padding is not the start of EOS", Hpack.MALFORMED)
  end
  return table.concat(out)
end

--- `n` with an `prefix`-bit prefix, the first byte's high bits `flags`
--- (RFC 7541 5.1).
local function integer_bytes(n: integer, prefix: integer, flags: integer): string
  local most = (1 << prefix) - 1
  if n < most then return string.char(flags | n) end
  local out: mut {string} = { string.char(flags | most) }
  local rest = n - most
  while rest >= 128 do
    out[#out + 1] = string.char((rest & 0x7f) | 0x80)
    rest = rest >> 7
  end
  out[#out + 1] = string.char(rest)
  return table.concat(out)
end

--- A dynamic table: entries from `first` to `last`, newest last, so
--- the newest is index 1. Eviction moves `first` up and copies what is
--- kept down only once as many slots are dropped as kept, so that each
--- entry is copied a bounded number of times, not once per add.
local record Table
  mut entries: mut {integer: Hpack.Field}
  mut first: integer
  mut last: integer
  mut size: integer
  mut max: integer
end

local function entry_size(name: string, value: string): integer
  return #name + #value + ENTRY_OVERHEAD
end

--- Drops the oldest entries until the table fits `max`.
local function evict(t: Table)
  local entries = t.entries
  while t.size > t.max do
    local e = entries[t.first]!
    entries[t.first] = nil
    t.first = t.first + 1
    t.size = t.size - entry_size(e.name, e.value)
  end
  local count = t.last - t.first + 1
  if t.first > 16 and t.first > count then
    local kept: mut {integer: Hpack.Field} = {}
    for i = 1, count do
      kept[i] = entries[t.first + i - 1]!
    end
    t.entries, t.first, t.last = kept, 1, count
  end
end

--- Adds an entry, after evicting what it needs room for; one larger
--- than the whole table empties it and is not added (RFC 7541 4.4).
local function add(t: Table, name: string, value: string)
  local size = entry_size(name, value)
  if size > t.max then
    t.entries, t.first, t.last = {}, 1, 0
    t.size = 0
    return
  end
  t.size = t.size + size
  t.last = t.last + 1
  t.entries[t.last] = { name = name, value = value }
  evict(t)
end

local function listed(t: Table): {Hpack.Field}
  local out: mut {Hpack.Field} = {}
  for i = t.last, t.first, -1 do
    local e = t.entries[i]!
    out[#out + 1] = { name = e.name, value = e.value }
  end
  return out
end

--- A string literal: its length, Huffman flag and bytes.
local function string_bytes(mode: Hpack.Huffman, text: string): string
  local coded = mode == "always" or (mode == "shorter" and huffman_length(text) < #text)
  if coded then
    local data = Hpack.huffman_encode(text)
    return integer_bytes(#data, 7, 0x80) .. data
  end
  return integer_bytes(#text, 7, 0) .. text
end

local class HpackEncoder is Hpack.Encoder
  table_: Table
  huffman: Hpack.Huffman
  --- The encoder's own largest table.
  own_max: integer
  --- The smallest size the table was set to since the last block, and
  --- the last; nil when the table's size has not changed since then.
  mut least?: integer
  mut final?: integer

  function encode(self, fields: {Hpack.Field}): string
    local out: mut {string} = {}
    local least, final = self.least, self.final
    if final ~= nil then
      if least ~= nil and least < final then out[#out + 1] = integer_bytes(least, 5, 0x20) end
      out[#out + 1] = integer_bytes(final, 5, 0x20)
      self.least, self.final = nil, nil
    end
    local t = self.table_
    for _, f in ipairs(fields) do
      local name, value = f.name, f.value
      local exact = static_pair[name .. "\0" .. value]
      local named = static_name[name]
      if exact == nil or named == nil then
        local entries, last = t.entries, t.last
        for i = last, t.first, -1 do
          local e = entries[i]!
          if e.name == name then
            local index = STATIC_COUNT + last - i + 1
            if named == nil then named = index end
            if e.value == value and exact == nil then
              exact = index
              break
            end
          end
        end
      end
      if exact ~= nil and f.sensitive ~= true then
        out[#out + 1] = integer_bytes(exact, 7, 0x80)
      else
        local prefix, flags = 6, 0x40
        if f.sensitive == true then prefix, flags = 4, 0x10 end
        out[#out + 1] = integer_bytes(named or 0, prefix, flags)
        if named == nil then out[#out + 1] = string_bytes(self.huffman, name) end
        out[#out + 1] = string_bytes(self.huffman, value)
        if f.sensitive ~= true then add(t, name, value) end
      end
    end
    return table.concat(out)
  end

  function limit(self, peer_max: integer)
    local size = math.min(peer_max, self.own_max)
    local t = self.table_
    if size == t.max then return end
    t.max = size
    evict(t)
    local least = self.least
    if least == nil or size < least then self.least = size end
    self.final = size
  end

  function entries(self): {Hpack.Field}
    return listed(self.table_)
  end

  function size(self): integer
    return self.table_.size
  end
end

--- A new encoder, its dynamic table empty.
function Hpack.encoder(opts?: Hpack.EncoderOptions): Hpack.Encoder
  local o = opts or {}
  local max = o.max_size or DEFAULT_TABLE_SIZE
  if max < 0 then error("hpack: max_size must not be negative", 2) end
  local e: HpackEncoder = {
    table_ = { entries = {}, first = 1, last = 0, size = 0, max = math.min(max, DEFAULT_TABLE_SIZE) },
    huffman = o.huffman or "shorter",
    own_max = max,
    least = nil,
    final = nil,
  }
  if max < DEFAULT_TABLE_SIZE then
    e.least, e.final = max, max
  end
  return e
end

local class HpackDecoder is Hpack.Decoder
  table_: Table
  max_size: integer
  max_list: integer

  function decode(self, block: string): ({Hpack.Field}) | (nil, Failure)
    local t = self.table_
    local at, stop = 1, #block
    local out: mut {Hpack.Field} = {}
    local list_bytes = 0
    local fields_seen = false

    local function malformed(why: string): (nil, Failure)
      return nil, Failure.coded("hpack: " .. why, Hpack.MALFORMED)
    end

    --- The integer at `at` with a `prefix`-bit prefix, or nil.
    local function integer(prefix: integer): integer?
      local most = (1 << prefix) - 1
      local n = block:byte(at)! & most
      at = at + 1
      if n < most then return n end
      local shift = 0
      while true do
        -- Five bytes past the prefix hold 35 bits, past MOST_INTEGER: a
        -- sixth is refused before its shift could carry `n` past 2^63.
        if at > stop or shift > 28 then return nil end
        local b = block:byte(at)!
        at = at + 1
        -- A last byte of 0 adds nothing: an encoding longer than it need
        -- be (RFC 7541 5.1).
        if b == 0 and shift > 0 then return nil end
        n = n + ((b & 0x7f) << shift)
        if n > MOST_INTEGER then return nil end
        if (b & 0x80) == 0 then return n end
        shift = shift + 7
      end
    end

    local function text(): string?, string
      if at > stop then return nil, "a block ends inside a string" end
      local coded = (block:byte(at)! & 0x80) ~= 0
      local length = integer(7)
      if length == nil then return nil, "a string's length is cut short or too large" end
      if length > stop - at + 1 then return nil, "a string runs past the block" end
      local raw = block:sub(at, at + length - 1)
      at = at + length
      if not coded then return raw, "" end
      local plain, why = Hpack.huffman_decode(raw)
      if plain == nil then return nil, (why.message:gsub("^hpack: ", "")) end
      return plain, ""
    end

    --- The entry at `index`, or nil past the tables.
    local function at_index(index: integer): Hpack.Field?
      if index >= 1 and index <= STATIC_COUNT then
        return { name = STATIC_NAMES[index]!, value = STATIC_VALUES[index] or "" }
      end
      local back = index - STATIC_COUNT
      if back < 1 or back > t.last - t.first + 1 then return nil end
      return t.entries[t.last - back + 1]!
    end

    while at <= stop do
      local b = block:byte(at)!
      local name, value: string?, string?
      local sensitive = false
      local index_it = false
      if (b & 0x80) ~= 0 then
        local index = integer(7)
        if index == nil or index == 0 then
          return malformed("an index is 0, cut short or too large")
        end
        local e = at_index(index)
        if e == nil then return malformed("index " .. tostring(index) .. " is past the tables") end
        name, value = e.name, e.value
      elseif (b & 0xe0) == 0x20 then
        if fields_seen then return malformed("a table size update follows a field") end
        local size = integer(5)
        if size == nil or size > self.max_size then
          return malformed("a table size update is past " .. tostring(self.max_size))
        end
        t.max = size
        evict(t)
      else
        local prefix = 4
        if (b & 0xc0) == 0x40 then
          prefix = 6
          index_it = true
        elseif (b & 0xf0) == 0x10 then
          sensitive = true
        end
        local index = integer(prefix)
        if index == nil then return malformed("an index is cut short or too large") end
        if index == 0 then
          local n, why = text()
          if n == nil then return malformed(why) end
          name = n
        else
          local e = at_index(index)
          if e == nil then
            return malformed("index " .. tostring(index) .. " is past the tables")
          end
          name = e.name
        end
        local v, why = text()
        if v == nil then return malformed(why) end
        value = v
      end
      if name ~= nil and value ~= nil then
        fields_seen = true
        if index_it then add(t, name, value) end
        list_bytes = list_bytes + entry_size(name, value)
        if list_bytes <= self.max_list then
          out[#out + 1] = { name = name, value = value, sensitive = if sensitive then true else nil end }
        end
      end
    end
    if list_bytes > self.max_list then
      return nil, Failure.coded("hpack: a header list is larger than " .. String.counted(self.max_list, "byte"),
        Hpack.TOO_LARGE)
    end
    return out
  end

  function entries(self): {Hpack.Field}
    return listed(self.table_)
  end

  function size(self): integer
    return self.table_.size
  end
end

--- A new decoder, its dynamic table empty.
function Hpack.decoder(opts?: Hpack.DecoderOptions): Hpack.Decoder
  local o = opts or {}
  local max = o.max_size or DEFAULT_TABLE_SIZE
  if max < 0 then error("hpack: max_size must not be negative", 2) end
  local d: HpackDecoder = {
    table_ = { entries = {}, first = 1, last = 0, size = 0, max = max },
    max_size = max,
    max_list = o.max_list_bytes or DEFAULT_LIST_BYTES,
  }
  return d
end

return Hpack
