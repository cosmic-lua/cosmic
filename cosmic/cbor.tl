--- CBOR, the Concise Binary Object Representation (RFC 8949), is the binary format that WebAuthn, COSE and CTAP use.
--- [`Cbor.decode`] reads bytes into a [`Cbor.Item`] tree and [`Cbor.encode`] writes one back.
---
---     local item = assert(Cbor.decode("\xa2\x01\x02\x63key\x44\x01\x02\x03\x04"))
---     assert(Cbor.get(item, 1)!.integer == 2)
---     assert(Cbor.get(item, "key")!.bytes == "\1\2\3\4")
---     assert(Cbor.encode(item) == "\xa2\x01\x02\x63key\x44\x01\x02\x03\x04")
---
--- An item carries its CBOR `kind` and holds its value in the matching field. Both byte strings and text strings are
--- Lua strings in `bytes`, distinguished by `kind`. An integer in the 64-bit signed range has kind "integer". One
--- outside that range, which CBOR's 64-bit heads can represent, has kind "big", with its magnitude in `bytes`. A tag
--- number of 2^63 or more (which no registered tag has) is refused. Every NaN is written as the quiet NaN `f97e00`,
--- without its payload.
---
--- Decoding accepts untrusted bytes. Invalid CBOR or nesting past `max_depth` returns nil and a reason; only an
--- allocation failure raises. Each item is a Lua table of a hundred bytes or more, so bound the input length where
--- memory counts. A map with a duplicate key is refused (as RFC 8949 section 5.6 allows), so two readers cannot see
--- different values for the same key. A length longer than the remaining bytes is refused before anything is made of
--- it.
---
--- Encoding writes the preferred serialization (section 4.1): shortest heads, definite lengths, and each float in the
--- shortest of half, single and double that holds it exactly. `sort = true` also sorts each map's keys by their
--- encoded bytes, which with the rest is section 4.2.1's core deterministic encoding.
--- @public
--- @computes

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")

local record Cbor
  --- What kind of item an [`Item`] is.
  enum Kind
    --- An integer of the 64-bit signed range: `integer`.
    "integer"
    --- An integer past it: the big-endian magnitude in `bytes`, and `negative`. A negative integer has value -1 minus
    --- the magnitude, as in CBOR major type 1.
    "big"
    --- A byte string: `bytes`.
    "bytes"
    --- A text string, UTF-8: `bytes`.
    "text"
    --- An array: `items`.
    "array"
    --- A map: `entries`, in the order the bytes hold them.
    "map"
    --- A tagged item: `tag`, and the item in `of`.
    "tag"
    --- A float: `number`.
    "float"
    --- A simple value: `simple`, 20 for false, 21 for true, 22 for
    --- null, 23 for undefined.
    "simple"
  end

  --- One CBOR data item.
  record Item
    --- The item's kind, which determines which fields below are set.
    kind: Kind
    --- An "integer"'s value.
    integer?: integer
    --- A "bytes" or "text" item's bytes; a "big" item's magnitude.
    bytes?: Codec.Bytes
    --- Whether a "big" item is negative.
    negative?: boolean
    --- An "array"'s items.
    items?: {Item}
    --- A "map"'s entries.
    entries?: {Entry}
    --- A "tag" item's tag number.
    tag?: integer
    --- What a "tag" item tags.
    of?: Item
    --- A "float"'s value.
    number?: number
    --- A "simple" item's value, 0 to 255.
    simple?: integer
  end

  --- One key and its value, of a map.
  record Entry
    --- The key.
    key: Item
    --- Its value.
    value: Item
  end

  --- What [`Cbor.decode`] takes.
  record DecodeOptions
    --- How many arrays, maps and tags may nest, 1 to 1000 (64).
    max_depth?: integer
  end

  --- What [`Cbor.decode_first`] returns.
  record Decoded
    --- The item.
    item: Item
    --- Where the bytes after it start.
    next: integer
  end

  --- What [`Cbor.encode`] takes.
  record EncodeOptions
    --- Sort each map's keys by their encoded bytes (false).
    sort?: boolean
  end
end

local type Item = Cbor.Item

local DEFAULT_DEPTH <const> = 64
--- The deepest `max_depth`: each level is a Lua call, and Lua's stack
--- holds about 200000.
local MAX_DEPTH <const> = 1000

--- Returns a head of `major` with argument `n` in the shortest encoding.
local function head(major: integer, n: integer): string
  local m = major << 5
  if n < 24 then
    if n < 0 then error(("cbor: an argument of %d cannot be written"):format(n), 0) end
    return string.char(m | n)
  end
  if n < 0x100 then return string.char(m | 24, n) end
  if n < 0x10000 then return string.char(m | 25, n >> 8, n & 0xff) end
  if n < 0x100000000 then return string.pack(">BI4", m | 26, n) end
  return string.pack(">Bi8", m | 27, n)
end

--- Returns the encoded bytes of the integer `n`.
local function whole(n: integer): string
  if n >= 0 then return head(0, n) end
  return head(1, -1 - n)
end

--- Returns the encoded bytes of the float `x` in the shortest width that holds it exactly.
local function float(x: number): string
  local double = string.pack(">d", x)
  local bits = (string.unpack(">i8", double))
  local exp = ((bits >> 52) & 0x7ff) - 1023
  local mant = bits & 0xfffffffffffff
  local sign = (bits >> 48) & 0x8000
  if exp == 1024 then
    return string.pack(">BI2", 0xf9, if mant == 0 then sign | 0x7c00 else 0x7e00 end)
  end
  if exp == -1023 and mant == 0 then return string.pack(">BI2", 0xf9, sign) end
  if exp >= -24 and exp <= 15 then
    -- A half keeps the top 10 of the 52 bits, and one fewer for each
    -- power of two below its least normal exponent, -14, where it writes
    -- the leading 1 out.
    local dropped = if exp >= -14 then 42 else 28 - exp end
    if (mant & ((1 << dropped) - 1)) == 0 then
      local kept = if exp >= -14 then ((exp + 15) << 10) | (mant >> 42) else ((1 << 52) | mant) >> dropped end
      return string.pack(">BI2", 0xf9, sign | kept)
    end
  end
  local single = string.pack(">f", x)
  if (string.unpack(">f", single)) == x then return "\xfa" .. single end
  return "\xfb" .. double
end

--- Appends the bytes of `item` to `out`, in pieces. `spelled_keys` holds
--- the bytes of map keys in it that are spelled already.
local function write(item: Cbor.Item, sort: boolean, out: mut {string}, spelled_keys?: {Item: string})
  local kind = item.kind
  if kind == "text" or kind == "bytes" then
    local s = item.bytes
    if s == nil then error("cbor: a string item has no bytes", 0) end
    local piece = head(if kind == "text" then 3 else 2 end, #s)
    out[#out + 1] = piece
    out[#out + 1] = s
  elseif kind == "integer" then
    local n = item.integer
    if n == nil then error("cbor: an integer item has no integer", 0) end
    local piece = whole(n)
    out[#out + 1] = piece
  elseif kind == "map" then
    local entries = item.entries or {}
    local piece = head(5, #entries)
    out[#out + 1] = piece
    if not sort then
      for _, entry in ipairs(entries) do
        local known = if spelled_keys ~= nil then spelled_keys[entry.key] else nil end
        if known ~= nil then
          out[#out + 1] = known
        else
          write(entry.key, false, out, spelled_keys)
        end
        write(entry.value, false, out, spelled_keys)
      end
      return
    end
    local spelled: mut {string} = {}
    for _, entry in ipairs(entries) do
      local pieces: mut {string} = {}
      write(entry.key, true, pieces)
      write(entry.value, true, pieces)
      local pair = table.concat(pieces)
      spelled[#spelled + 1] = pair
    end
    -- No item's bytes start another's, so whole entries sort as their keys
    -- do. `<` is by byte: cosmic runs in the C locale alone, which has no
    -- other collation.
    table.sort(spelled)
    for _, pair in ipairs(spelled) do
      out[#out + 1] = pair
    end
  elseif kind == "array" then
    local items = item.items or {}
    local piece = head(4, #items)
    out[#out + 1] = piece
    for _, each in ipairs(items) do
      write(each, sort, out, spelled_keys)
    end
  elseif kind == "float" then
    local x = item.number
    if x == nil then error("cbor: a float item has no number", 0) end
    local piece = float(x)
    out[#out + 1] = piece
  elseif kind == "tag" then
    local tag, of = item.tag, item.of
    if tag == nil then error("cbor: a tag item has no tag", 0) end
    if of == nil then error("cbor: a tag item tags nothing", 0) end
    local piece = head(6, tag)
    out[#out + 1] = piece
    write(of, sort, out, spelled_keys)
  elseif kind == "big" then
    local magnitude = item.bytes
    if magnitude == nil then error("cbor: a big item has no bytes", 0) end
    local trimmed = magnitude:gsub("^\0+", "")
    if #trimmed > 8 then error("cbor: a big item is past 64 bits", 0) end
    local padded = ("\0"):rep(8 - #trimmed) .. trimmed
    local major = if item.negative == true then 1 else 0 end
    if (padded:byte(1) or 0) >= 0x80 then
      local piece = string.char((major << 5) | 27) .. padded
      out[#out + 1] = piece
    else
      local piece = head(major, (string.unpack(">i8", padded)))
      out[#out + 1] = piece
    end
  else
    local v = item.simple
    if v == nil then error("cbor: a simple item has no value", 0) end
    if v < 0 or (v >= 24 and v < 32) or v > 255 then
      error(("cbor: a simple value of %d cannot be written"):format(v), 0)
    end
    local piece = if v < 24 then string.char(0xe0 | v) else string.char(0xf8, v) end
    out[#out + 1] = piece
  end
end

--- Returns the encoded bytes of `item` as one string.
local function spell(item: Cbor.Item, sort: boolean, spelled_keys?: {Item: string}): string
  local out: mut {string} = {}
  write(item, sort, out, spelled_keys)
  return table.concat(out)
end

--- Why the decode under way stopped, set where it raises. A decode
--- never yields, so one is under way at a time.
local failure: string? = nil

local function stop(why: string): never
  failure = why
  error("cbor: " .. why, 0)
end

--- Reads the argument of a head with additional information `ai` starting at `at`. Returns the index after the
--- argument, the argument itself (nil for indefinite length 31 or a 64-bit value past the signed range), and the 8
--- raw bytes for that 64-bit case (or "" otherwise).
local function argument(text: string, at: integer, ai: integer): integer, integer?, string
  if ai < 24 then return at, ai, "" end
  if ai == 24 then
    local n = text:byte(at)
    if n == nil then stop("the bytes end inside an item") end
    return at + 1, n, ""
  end
  if ai == 31 then return at, nil, "" end
  if ai > 27 then stop(("a head's additional information %d is reserved"):format(ai)) end
  local after = at + (1 << (ai - 24))
  if after > #text + 1 then stop("a length runs past the end of the bytes") end
  if ai == 25 then return after, (string.unpack(">I2", text, at)), "" end
  if ai == 26 then return after, (string.unpack(">I4", text, at)), "" end
  local n = (string.unpack(">i8", text, at))
  if n < 0 then return after, nil, text:sub(at, after - 1) end
  return after, n, ""
end

--- Reads a length at `at` and returns the index where its payload starts and the length (nil for indefinite). Each
--- counted element takes at least `least` bytes, so a length past the remaining bytes stops decoding immediately.
local function length(text: string, at: integer, ai: integer, least: integer): integer, integer?
  local after, n, big = argument(text, at, ai)
  if big ~= "" or (n ~= nil and n > (#text - after + 1) // least) then
    stop("a length runs past the end of the bytes")
  end
  return after, n
end

--- Returns the float for the 16-bit IEEE 754 half-precision value `h`.
local function half(h: integer): number
  local exp = (h >> 10) & 0x1f
  local mant = h & 0x3ff
  local value: number
  if exp == 0 then
    value = mant * 2.0 ^ -24
  elseif exp == 31 then
    value = if mant == 0 then math.huge else 0.0 / 0.0 end
  else
    value = (mant + 1024) * 2.0 ^ (exp - 25)
  end
  if (h & 0x8000) ~= 0 then return -value end
  return value
end

--- Reads an indefinite-length string of `major` from `at`. Returns the joined chunks and the index after its break
--- byte.
local function chunks(text: string, at: integer, major: integer): string, integer
  local parts: mut {string} = {}
  while true do
    local b = text:byte(at)
    if b == nil then stop("the bytes end inside an item") end
    if b == 0xff then return table.concat(parts), at + 1 end
    if (b >> 5) ~= major then stop("a chunk of an indefinite string is of another type") end
    local from, n = length(text, at + 1, b & 0x1f, 1)
    if n == nil then stop("a chunk of an indefinite string is itself indefinite") end
    at = from + n
    local chunk = text:sub(from, at - 1)
    -- RFC 8949 section 3.2.3: each chunk of a text string is UTF-8 alone.
    if major == 3 and utf8.len(chunk) == nil then stop("a chunk of a text string is not UTF-8") end
    parts[#parts + 1] = chunk
  end
end

--- Returns whether the head `b` starts an array, a map or a tag.
local function holds_items(b: integer): boolean
  return b >= 0x80 and b < 0xe0
end

--- Returns the item in `text` starting at `at` (inside `depth - 1` outer items) and the index where the bytes after
--- it start. Inside a map key, `spelled_keys` records the bytes of each key in a nested map. The outer key uses them
--- so nested keys are not spelled again at every level.
local function read(text: string, at: integer, depth: integer, max_depth: integer,
                    spelled_keys?: mut {Item: string}): Item, integer
  local b = text:byte(at)
  if b == nil then stop("the bytes end inside an item") end
  local major, ai = b >> 5, b & 0x1f
  at = at + 1
  if holds_items(b) and depth > max_depth then
    stop(("items nest past max_depth (%d)"):format(max_depth))
  end
  if major == 2 or major == 3 then
    local from, n = length(text, at, ai, 1)
    local s: string
    if n == nil then
      s, at = chunks(text, from, major)
    else
      at = from + n
      s = text:sub(from, at - 1)
    end
    if major == 2 then return { kind = "bytes", bytes = s }, at end
    if utf8.len(s) == nil then stop("a text string is not UTF-8") end
    return { kind = "text", bytes = s }, at
  elseif major < 2 then
    local after, n, big = argument(text, at, ai)
    if n == nil then
      if big == "" then stop("an integer cannot be indefinite") end
      return { kind = "big", bytes = big, negative = major == 1 }, after
    end
    return { kind = "integer", integer = if major == 0 then n else -1 - n end }, after
  elseif major == 4 then
    local next_at, n = length(text, at, ai, 1)
    local items: mut {Item} = {}
    while #items ~= n do
      if n == nil and text:byte(next_at) == 0xff then
        next_at = next_at + 1
        break
      end
      local each: Item
      each, next_at = read(text, next_at, depth + 1, max_depth, spelled_keys)
      items[#items + 1] = each
    end
    return { kind = "array", items = items }, next_at
  elseif major == 5 then
    local next_at, n = length(text, at, ai, 2)
    local entries: mut {Cbor.Entry} = {}
    -- Seen keys: text keys use their string, and all other keys use their canonical encoded bytes so equivalent
    -- encodings (such as a longer head or an indefinite string) match. Integer keys are not used directly as Lua
    -- table keys because Lua hashes integers without a seed, which would allow chosen keys to collide into quadratic
    -- time.
    local texts: mut {string: boolean} = {}
    local spelled: mut {string: boolean} = {}
    while #entries ~= n do
      if n == nil and text:byte(next_at) == 0xff then
        next_at = next_at + 1
        break
      end
      local key, value: Item, Item
      local inside: mut {Item: string}? = if holds_items(text:byte(next_at) or 0) then {} else nil end
      key, next_at = read(text, next_at, depth + 1, max_depth, inside)
      local met: boolean?
      if key.kind == "text" then
        local s = key.bytes!
        met = texts[s]
        texts[s] = true
      else
        local bytes = if key.kind == "integer" then whole(key.integer!) else spell(key, false, inside) end
        met = spelled[bytes]
        spelled[bytes] = true
        if spelled_keys ~= nil then spelled_keys[key] = bytes end
      end
      if met == true then stop("a map holds a key twice") end
      value, next_at = read(text, next_at, depth + 1, max_depth, spelled_keys)
      entries[#entries + 1] = { key = key, value = value }
    end
    return { kind = "map", entries = entries }, next_at
  elseif major == 6 then
    local after, n, big = argument(text, at, ai)
    if n == nil then
      stop(if big ~= "" then "a tag number past the 64-bit signed range is not supported" else "a tag cannot be indefinite" end)
    end
    local of, next_at = read(text, after, depth + 1, max_depth, spelled_keys)
    return { kind = "tag", tag = n, of = of }, next_at
  end
  if ai < 24 then return { kind = "simple", simple = ai }, at end
  if ai == 31 then stop("a break where no indefinite item is open") end
  local after, n = argument(text, at, ai)
  if ai == 24 then
    local v = assert(n)
    if v < 32 then stop("a simple value under 32 must be encoded in one byte") end
    return { kind = "simple", simple = v }, after
  end
  local x: number
  if ai == 25 then
    x = half(assert(n))
  elseif ai == 26 then
    x = (string.unpack(">f", text, at))
  else
    x = (string.unpack(">d", text, at))
  end
  return { kind = "float", number = x }, after
end

--- Returns the first item of `text` starting at byte `at` (default 1, at least 1) and the index where the following
--- bytes start. Returns nil and a [`Failure`] if the bytes do not start with a valid item. Raises if `max_depth` is
--- out of range.
---
---     local first = assert(Cbor.decode_first("\x01\x02"))
---     assert(first.item.integer == 1 and first.next == 2)
function Cbor.decode_first(text: Codec.Bytes, at?: integer, opts?: Cbor.DecodeOptions): (Cbor.Decoded) | (nil, Failure)
  local start = at or 1
  if start < 1 then return nil, Failure.new("cbor: at must be at least 1") end
  local depth = (opts or {}).max_depth or DEFAULT_DEPTH
  if math.type(depth) ~= "integer" or depth < 1 or depth > MAX_DEPTH then
    error(("cbor: max_depth must be from 1 to %d"):format(MAX_DEPTH), 2)
  end
  failure = nil
  local ok, item, after = pcall(read, text, start, 1, depth)
  if ok then return { item = item, next = after } end
  local stopped = failure
  if stopped == nil then error(item, 0) end
  failure = nil
  return nil, Failure.new("cbor: " .. stopped)
end

--- Returns the single CBOR item in `text`. Returns nil and a [`Failure`] if `text` is not exactly one item.
---
---     local item = assert(Cbor.decode("\x83\x01\x02\x03"))
---     assert(#item.items! == 3)
function Cbor.decode(text: Codec.Bytes, opts?: Cbor.DecodeOptions): (Cbor.Item) | (nil, Failure)
  local first, why = Cbor.decode_first(text, 1, opts)
  if first == nil then return nil, why end
  if first.next <= #text then
    return nil, Failure.new(("cbor: extra bytes follow the item, from byte %d"):format(first.next))
  end
  return first.item
end

--- Returns the value of `map` for the integer or text `key`, or nil if `map` is not a map or has no such key.
---
---     local alg = Cbor.get(cose_key, 3)
function Cbor.get(map: Cbor.Item, key: integer | string): Cbor.Item?
  if map.kind ~= "map" then return nil end
  for _, entry in ipairs(map.entries or {}) do
    local k = entry.key
    if key is integer then
      if k.kind == "integer" and k.integer == key then return entry.value end
    elseif k.kind == "text" and k.bytes == key then
      return entry.value
    end
  end
  return nil
end

--- Returns an integer item.
function Cbor.integer(n: integer): Cbor.Item
  return { kind = "integer", integer = n }
end

--- Returns a byte string item.
function Cbor.bytes(s: Codec.Bytes): Cbor.Item
  return { kind = "bytes", bytes = s }
end

--- Returns a text string item. Raises if `s` is not valid UTF-8.
function Cbor.text(s: string): Cbor.Item
  if utf8.len(s) == nil then error("cbor: text is not UTF-8", 2) end
  return { kind = "text", bytes = s }
end

--- Returns an array item.
function Cbor.array(items: {Cbor.Item}): Cbor.Item
  return { kind = "array", items = items }
end

--- Returns a map item of `entries`, each a key and its value, in order.
---
---     local key = Cbor.map({ { Cbor.integer(1), Cbor.integer(2) } })
function Cbor.map(entries: {{Cbor.Item}}): Cbor.Item
  local out: mut {Cbor.Entry} = {}
  for i, pair in ipairs(entries) do
    out[i] = { key = assert(pair[1], "cbor: an entry is a key and a value"), value = assert(pair[2], "cbor: an entry is a key and a value") }
  end
  return { kind = "map", entries = out }
end

--- Returns a float item.
function Cbor.float(x: number): Cbor.Item
  return { kind = "float", number = x }
end

--- Returns a boolean item (`true` or `false`).
function Cbor.boolean(b: boolean): Cbor.Item
  return { kind = "simple", simple = if b then 21 else 20 end }
end

--- Returns the CBOR bytes of `item` in preferred serialization. With `opts.sort`, map keys are sorted for core
--- deterministic encoding. Raises if `item` is missing a required field for its kind, or holds a value CBOR cannot
--- encode: a "big" past 64 bits, a negative tag, or a simple value below 0, from 24 to 31, or past 255.
---
---     assert(Cbor.encode(Cbor.array({ Cbor.integer(1), Cbor.text("a") })) == "\x82\x01\x61a")
function Cbor.encode(item: Cbor.Item, opts?: Cbor.EncodeOptions): Codec.Bytes
  return spell(item, (opts or {}).sort == true)
end

return Cbor
