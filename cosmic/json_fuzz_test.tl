--- Fuzz properties for `cosmic.json`: decode is total on any bytes, in
--- either grammar; what decodes encodes, to text that is a fixed point;
--- text RFC 8259 reads, JSON5 reads the same; encode is total on any
--- Lua value, and what it writes decodes back to the same value; the
--- depth limits hold exactly; and JSON Lines is total and round-trips.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).
---
--- yyjson itself is fuzzed upstream. What these reach is this tree's
--- own C in core/json.c -- the walk from yyjson's document into Lua
--- values, the encoder, its error paths -- and the Teal above it.

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local type Failure = require("cosmic.failure")
local String = require("cosmic.string")
-- TODO: once a generator can build a value that is not a Json.Value (a function, a cycle, a table of mixed keys) with a type, the `any` plumbing of this file, json_path_fuzz_test.tl and json_reader_fuzz_test.tl goes.

--- Well-formed and nearly well-formed texts to mutate: every shape the
--- walk builds, the number and string corners, and JSON5's forms.
local SAMPLES <const> = {
  '{"\\udbff": ["\\ud83d", "x\\ude00", "\\ud83d\\ude00"]}',
  '{"a": [1, 2.5, "x", true, false, null], "b": {"c": {}, "d": []}}',
  '[0, -0, 1e308, 5e-324, 1E+2, 0.1e-5, -9223372036854775808, 9223372036854775807]',
  '[18446744073709551615, 18446744073709551616, 123456789012345678901234567890, 1e400]',
  '"\\u0000\\u001f\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\\ud83d\\ude00"',
  '"\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80"',
  '{"a": 1, "a": null, "a": [null, {"a": null}]}',
  '[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]',
  '{"k":{"k":{"k":{"k":{"k":{"k":[{"k":null}]}}}}}}',
  "// c\n{unquoted: 'single', trailing: [1, 2,], hex: 0x1F, lead: .5, nan: NaN, inf: -Infinity,}",
  "/* block */ ['\\a\\e\\x41', +1, 5.,]",
  '# c\n{"a": [1, # two\n2], "#": "# not one"} # end',
  "null", "true", "0", '""', "[]", "{}",
}

--- Bytes JSON singles out, drawn more often than chance would.
local TOKENS <const> = { "{", "}", "[", "]", ":", ",", '"', "\\", "\\u", "d8", "dc", "0", "1",
  "-", "+", ".", "e", "E", "x", "true", "false", "null", "NaN", "Infinity", "/", "*", "'", "#",
  " ", "\n", "\r", "\t", "\0", "\xc3", "\xa9", "\xed", "\xa0", "\x80", "\xff", "\xef\xbb\xbf",
  "\\ud83d", "\\ude00", "\\uDBFF" }

--- The leaves a drawn text is built from: numbers at the edges of an
--- integer, a double and what only a big number holds; a string's
--- escapes, paired and lone surrogates, and multibyte UTF-8; keys, some
--- repeated; and the whitespace between tokens. Each list's second half
--- is JSON5's alone, drawn only into a text meant for JSON5.
local NUMBERS <const>: {{string}} = {
  { "0", "-0", "1", "-1", "2.5", "1e308", "5e-324", "1E+2", "0.1e-5", "1e400", "-9223372036854775808",
    "9223372036854775807", "9223372036854775808", "18446744073709551616", "123456789012345678901234567890" },
  { "0x1F", ".5", "5.", "+1", "NaN", "-Infinity", "Infinity" },
}
local CHUNKS <const>: {{string}} = {
  { "a", "x", " ", "\\\"", "\\\\", "\\/", "\\b", "\\f", "\\n", "\\r", "\\t", "\\u0000", "\\u001f",
    "\\u00e9", "\\ud83d\\ude00", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80" },
  { "\\x41", "\\a", "'" },
}
--- Halves of a surrogate pair, alone: rare, since each makes a text
--- only `lone_surrogates` reads.
local LONE <const> = { "\\ud83d", "\\ude00", "\\uDBFF" }
local KEYS <const>: {{string}} = {
  { '"a"', '"k"', '""', '"\\u0000"', '"\xc3\xa9"' },
  { "unquoted", "'single'", "$_" },
}
local GAPS <const>: {{string}} = {
  { "", "", "", " ", "\n", "\t", "\r\n" },
  { "/* c */", "// c\n", "\xc2\xa0" },
}

--- One of `lists`' strict half, or, in a text meant for JSON5, now and
--- then one of its JSON5 half.
local function leaf(src: Fuzz.Source, lists: {{string}}, json5: boolean): string
  -- Every caller passes a strict half and a JSON5 half: two lists.
  if json5 and src:int(0, 3) == 0 then return Fuzz.pick(src, Array.at(lists, 2)) end
  return Fuzz.pick(src, Array.at(lists, 1))
end

--- A value drawn from the grammar, nested at most `depth` deep, each
--- container's elements drawn with [`Fuzz.more`] so shrinking can cut
--- any of them. Strict JSON unless `json5`, which adds its forms and
--- trailing commas.
local function gen_value(src: Fuzz.Source, depth: integer, json5: boolean): string
  local kind = src:int(0, if depth > 0 then 5 else 2 end)
  if kind == 0 then return Fuzz.pick(src, { "null", "true", "false" }) end
  if kind == 1 then return leaf(src, NUMBERS, json5) end
  if kind == 2 or kind == 3 then
    local chunks: mut {string} = {}
    while Fuzz.more(src, #chunks, 8) do
      chunks[#chunks + 1] = if src:int(0, 31) == 0 then Fuzz.pick(src, LONE) else leaf(src, CHUNKS, json5) end
    end
    local text = table.concat(chunks)
    if json5 and src:int(0, 3) == 0 then return "'" .. text:gsub("'", "\\'") .. "'" end
    return '"' .. text .. '"'
  end
  local items: mut {string} = {}
  while Fuzz.more(src, #items, 6) do
    local item = gen_value(src, depth - 1, json5)
    if kind == 5 then
      item = leaf(src, KEYS, json5) .. leaf(src, GAPS, json5) .. ":" .. leaf(src, GAPS, json5) .. item
    end
    items[#items + 1] = leaf(src, GAPS, json5) .. item .. leaf(src, GAPS, json5)
  end
  local trailing = if json5 and #items > 0 and src:int(0, 3) == 0 then "," else "" end
  local open, close = "[", "]"
  if kind == 5 then open, close = "{", "}" end
  return open .. table.concat(items, ",") .. trailing .. close
end

--- A text drawn from the grammar with each `//` comment a `#` one and a
--- `#` one ending each line. No drawn string holds a raw line end, so
--- none lands inside one.
local function hashed(text: string): string
  return (text:gsub("// c\n", "# c\n"):gsub("\n", " # c\n"))
end

--- A text to decode: on a fifth of draws a soup of tokens; else a
--- sample or a value drawn from the grammar, under up to 8 edits on a
--- fifth, at most one on a fifth, and none on the rest, so that the
--- walk into Lua values and the re-encoding checks run on most draws
--- while edits still reach the refusals.
local function gen_text(src: Fuzz.Source): string
  local shape = src:int(0, 4)
  if shape == 0 then
    local parts: mut {string} = {}
    while Fuzz.more(src, #parts, 40) do
      parts[#parts + 1] = if src:int(0, 3) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, TOKENS) end
    end
    return table.concat(parts)
  end
  local base: string
  if src:int(0, 1) == 0 then
    base = Fuzz.pick(src, SAMPLES)
  else
    base = gen_value(src, 4, src:int(0, 1) == 0)
    -- On a third of drawn texts, `#` comments only `hash_comments`
    -- reads.
    if src:int(0, 2) == 0 then base = hashed(base) end
  end
  if shape >= 3 then return base end
  return Fuzz.mutate(src, base, if shape == 1 then 8 else 1 end)
end

--- The options every check re-encodes with.
local CANONICAL <const>: Json.EncodeOptions = { max_depth = 1000 }

--- `value` as it re-encodes: a decoded value holds NaN and the
--- infinities where JSON5 wrote them, which `encode` refuses, so each
--- becomes [`Json.null`]. Every null is a stand-in, never a hole, in what
--- the checks decode.
local function finite(value: any): any
  if value is number then
    if value ~= value or value == math.huge or value == -math.huge then return Json.null end -- checked: any_use
    return value -- checked: any_use
  end
  if not (value is {any: any}) then return value end -- declared: key_type
  local out: mut {any: any} -- declared: key_type
  local marked: {any} = Json.array()
  if Json.is_array(value) then out = marked as {any: any} else out = {} end -- declared: key_type -- checked: cast_refused
  for k, v in pairs(value) do -- checked: any_use
    out[k] = finite(v)
  end
  return out
end

--- `value`'s canonical text, which must re-read as itself.
local function canonical(value: any, where: string): string?, string
  local text, err = Json.encode_any(finite(value), CANONICAL)
  if text == nil then return nil, where .. ": decoded, but did not encode: " .. tostring(err) end
  -- A big number encodes as its text, which only `big_numbers` reads
  -- back; what any other value encodes as reads the same either way.
  local back, berr = Json.decode(text, { null_value = Json.null, max_depth = 1000, big_numbers = true })
  if berr ~= nil then
    return nil, where .. ": encode wrote what decode refuses: " .. tostring(berr)
  end
  local again, aerr = Json.encode_any(finite(back), CANONICAL)
  if again ~= text then
    return nil, where .. ": not a fixed point: " .. text .. " -> " .. (again or tostring(aerr))
  end
  return text, ""
end

--- One decode, under pcall: nil and why when it broke its contract,
--- else what it returned.
local function decode_once(input: string, opts: Json.DecodeOptions, where: string): boolean, Json.Value?, string
  local ok, value, err = pcall(function(): Json.Value?, Failure?
    local v, why = Json.decode(input, opts)
    return v, why
  end)
  if not ok then return false, nil, where .. ": raised: " .. tostring(value) end
  if (err == nil) == (value == nil) then
    return false, nil, where .. ": a value and a failure, or neither"
  end
  return true, value, if err == nil then "" else tostring(err) end
end

--- Whether `compact`, the text [`Json.format`] writes, has an object that
--- holds one key twice, or nil when it is nothing. One scan keeps, for
--- each open object, the key literals it has had; it shares nothing with
--- the check in core/json.c. Format writes a string one way, so equal
--- keys are equal literals.
local function holds_key_twice(compact: string?): boolean?
  if compact == nil then return nil end
  local open: mut {mut {string: boolean}} = {}
  local objects: mut {boolean} = {}
  local expecting = false
  local i = 1
  while i <= #compact do
    local c = compact:sub(i, i)
    if c == '"' then
      local j = i + 1
      while compact:sub(j, j) ~= '"' do
        j = j + (if compact:sub(j, j) == "\\" then 2 else 1 end)
      end
      if expecting then
        -- A key is expected only after the `{` that pushed `open`'s last object.
        local keys = Array.at(open, #open)
        local literal = compact:sub(i, j)
        if keys[literal] == true then return true end
        keys[literal] = true
        expecting = false
      end
      i = j
    elseif c == "{" then
      open[#open + 1] = {}
      objects[#objects + 1] = true
      expecting = true
    elseif c == "[" then
      open[#open + 1] = {}
      objects[#objects + 1] = false
      expecting = false
    elseif c == "}" or c == "]" then
      open[#open] = nil
      objects[#objects] = nil
      expecting = false
    elseif c == "," then
      expecting = #open > 0 and objects[#open] -- checked: or_mix
    end
    i = i + 1
  end
  return false
end

--- What [`decode_holds`] asks of the module, for a run with its
--- allocations cut short: every mode's decode, and the encoding and the
--- format of what it reads, one line for each mode, since a mode reads
--- the text afresh whatever the one before it met.
local function decode_starved(input: string): string
  local function flat(text: string): string return (text:gsub("\n", "\\n")) end
  local lines: mut {string} = {}
  for _, json5 in ipairs({ false, true }) do
    for _, big in ipairs({ false, true }) do
      local value, why = Json.decode(input, { null_value = Json.null, json5 = json5, big_numbers = big })
      local line = "decode: " .. flat(tostring(why))
      if value ~= nil then
        local encoded, ewhy = Json.encode(value)
        line = line .. " encode: " .. flat(if encoded ~= nil then encoded else tostring(ewhy) end)
        local formatted, fwhy = Json.format(input, { json5 = json5, duplicate_keys = true })
        line = line .. " format: " .. flat(if formatted ~= nil then formatted else tostring(fwhy) end)
      end
      lines[#lines + 1] = line
    end
  end
  return table.concat(lines, "\n")
end

local function decode_holds(input: string): boolean, string
  local strict_text: string? = nil
  for _, json5 in ipairs({ false, true }) do
    -- What decode without big_numbers said of the text, which
    -- format reads as it does ("" when it read).
    local small_err = ""
    for _, big in ipairs({ false, true }) do
      local where = ("json5=%s big=%s"):format(tostring(json5), tostring(big))
      local ok, value, err = decode_once(input, { null_value = Json.null, json5 = json5,
        big_numbers = big, duplicate_keys = true }, where)
      if not ok then return false, err end
      if not big then small_err = err end
      -- Without duplicate_keys, a text reads as it did with it, or is
      -- refused for a key twice, naming where; and only such a text.
      local once_ok, once_value, once_err = decode_once(input, { null_value = Json.null, json5 = json5,
        big_numbers = big }, where .. " refusing duplicate keys")
      if not once_ok then return false, once_err end
      -- Whether a text that reads holds a key twice is decided from
      -- the members `format` writes, not by decode's own check.
      -- `format` reads a text as `decode` reads it without
      -- big_numbers, so a number past a double's range
      -- (`1e400`) that only big_numbers reads is refused there;
      -- and it refuses JSON5's NaN and infinities, which JSON has no text for.
      local formatted, format_err = Json.format(input, { json5 = json5, duplicate_keys = true })
      if err == "" and formatted == nil then
        local said = tostring(format_err)
        if big and small_err ~= "" then
          if said ~= small_err then
            return false, where .. ": format refused it as " .. said .. ", not as decode does: " .. small_err
          end
          Fuzz.label("format refused a number only big numbers read")
        elseif said:match("^json: cannot format NaN") or said:match("^json: cannot format an infinite number") then
          Fuzz.label("format refused NaN or an infinity")
        else
          return false, where .. ": read, but format refused it: " .. said
        end
      elseif err == "" then
        local twice = holds_key_twice(formatted)
        if twice ~= nil then
          Fuzz.label(if twice then "oracle saw a key twice" else "oracle saw no key twice" end)
          if twice ~= (once_err ~= "") then
            return false, where .. ": a key twice in the members, but decode said \"" .. once_err .. "\""
          end
        end
      end
      if once_err:match("^json: duplicate key ") then
        -- A key twice comes before whatever the text holds after it,
        -- which may nest too deep to read.
        if err ~= "" and not err:match("^json: JSON nests deeper ") then
          return false, where .. ": a key twice in text that did not read: " .. err
        end
        if not once_err:match('^json: duplicate key at line %d+, column %d+ %(pointer "[^\n]*"%)$') then
          return false, where .. ": " .. once_err
        end
        Fuzz.label("refused a key twice")
      elseif (once_err == "") ~= (err == "") then
        return false, where .. ": duplicate_keys changed more than a key twice: " .. once_err .. " vs " .. err
      elseif err == "" and canonical(value, where) ~= canonical(once_value, where) then
        return false, where .. ": duplicate_keys read a text without a key twice differently"
      end
      if err == "" then
        Fuzz.label(if json5 then "decoded as JSON5" else "decoded" end)
        local text, why = canonical(value, where)
        if text == nil then return false, why end
        if not json5 and not big then
          strict_text = text
        elseif json5 and not big and strict_text ~= nil and text ~= strict_text then
          return false, "JSON5 read strict JSON differently: " .. strict_text .. " vs " .. text
        end
      elseif json5 and not big and strict_text ~= nil then
        return false, "strict JSON read, JSON5 refused it: " .. err
      end
      -- Without a stand-in, a null is a hole: still total.
      local plain_ok, _, plain_err = decode_once(input, { json5 = json5, duplicate_keys = true },
        where .. " without null_value")
      if not plain_ok then return false, plain_err end
      -- lone_surrogates is total too, and changes only what failed.
      local lone_ok, lone_value, lone_err = decode_once(input, { null_value = Json.null, json5 = json5,
        big_numbers = big, lone_surrogates = true, duplicate_keys = true }, where .. " lone_surrogates")
      if not lone_ok then return false, lone_err end
      if err == "" then
        if lone_err ~= "" then
          return false, where .. ": lone_surrogates refused what read: " .. lone_err
        end
        local a, b = canonical(value, where), canonical(lone_value, where)
        if a ~= b then return false, where .. ": lone_surrogates read it differently" end
      elseif lone_err == "" then
        local text, why = canonical(lone_value, where .. " lone_surrogates")
        if text == nil then return false, why end
      end
      -- hash_comments is total too, and only widens what reads: a text
      -- that read without it holds `#` only inside strings.
      local hash_ok, hash_value, hash_err = decode_once(input, { null_value = Json.null, json5 = json5,
        big_numbers = big, hash_comments = true, duplicate_keys = true }, where .. " hash_comments")
      if not hash_ok then return false, hash_err end
      if err == "" then
        if hash_err ~= "" then
          return false, where .. ": hash_comments refused what read: " .. hash_err
        end
        if canonical(value, where) ~= canonical(hash_value, where) then
          return false, where .. ": hash_comments read it differently"
        end
      elseif hash_err == "" then
        Fuzz.label("decoded only with # comments")
        local text, why = canonical(hash_value, where .. " hash_comments")
        if text == nil then return false, why end
      end
    end
  end
  return true, ""
end

--- `a` and `b`'s decodes under `a_opts` and `b_opts` agree: both fail,
--- or both read the same value. Whether they read.
local function same_reading(a: string, a_opts: Json.DecodeOptions, b: string,
                            b_opts: Json.DecodeOptions, where: string): boolean, boolean, string
  local va, ea = Json.decode(a, a_opts)
  local vb, eb = Json.decode(b, b_opts)
  if (ea == nil) ~= (eb == nil) then
    return false, false, where .. ": one read and one did not: " .. tostring(if ea ~= nil then ea else eb end)
  end
  if ea ~= nil then return true, false, "" end
  if canonical(va, where) ~= canonical(vb, where) then
    return false, false, where .. ": read differently"
  end
  return true, true, ""
end

-- A `#` comment reads as a `//` one or a line end would: a text drawn
-- from the grammar, made `hashed`, reads with `hash_comments` exactly
-- as it read before as JSON5, and as RFC 8259 as it read with each
-- `//` comment a bare line end; and one that gained a `#` comment
-- reads without `hash_comments` as neither. About 70% of drawn texts
-- read strictly, 88% as JSON5, and 22% gain a `#` comment; a share
-- well under each fails the run.
local function fuzz_hash_comments_read_as_line_comments(): Fuzz.Target
  return Fuzz.target({
    name = "json hash comments",
    gen = function(src: Fuzz.Source): string return gen_value(src, 4, src:int(0, 1) == 0) end,
    check = function(input: string): boolean, string
      local text = hashed(input)
      for _, five in ipairs({ false, true }) do
        local where = if five then "JSON5" else "RFC 8259" end
        local before = if five then input else (input:gsub("// c\n", "\n")) end
        local ok, read, why = same_reading(before, { null_value = Json.null, json5 = five, duplicate_keys = true },
          text, { null_value = Json.null, json5 = five, hash_comments = true, duplicate_keys = true }, where)
        if not ok then return false, why end
        if read then Fuzz.label(if five then "read as JSON5" else "read" end) end
        if text ~= input then
          Fuzz.label("held a # comment")
          local _, err = Json.decode(text, { json5 = five, duplicate_keys = true })
          if err == nil then return false, where .. ": read a # comment without hash_comments" end
        end
      end
      return true, ""
    end,
    shares = { read = 0.3, ["read as JSON5"] = 0.4, ["held a # comment"] = 0.05 },
  })
end

--- The column of the `n`th `[` or `{` in `opens`, which holds nothing
--- else that brackets: the one a depth limit of n - 1 refuses.
local function deepest(opens: string, n: integer): integer
  local at = 0
  for _ = 1, n do
    at = assert(opens:find("[%[{]", at + 1))
  end
  return at
end

--- The JSON Pointer to the container the `limit + 1`th open of
--- `opens` starts, as a message names it: `/0` into each array and
--- `/k` into each object before it. Only its innermost segments are
--- kept when they run past the 199 bytes a message's pointer holds,
--- named then as the pointer's ending.
local function path_into(opens: string, limit: integer): string
  local segments: mut {string} = {}
  for open in opens:gmatch("[%[{]") do
    if #segments == limit then break end
    segments[#segments + 1] = if open == "[" then "/0" else "/k" end
  end
  local kept, length = "", 0
  for i = #segments, 1, -1 do
    local part = Array.at(segments, i)
    if length + #part >= 200 then return 'pointer ending "' .. kept .. '"' end
    kept = part .. kept
    length = length + #part
  end
  return 'pointer "' .. kept .. '"'
end

-- Most drawn texts parse -- 44% strictly and 51% as JSON5, far above
-- the 13% and 15% that edits and token soup alone reach -- so the walk
-- into Lua values and the re-encoding checks run on most; a share under
-- a fifth fails the run. A key twice is too rare among them (one input
-- in fifty) for a share of 64 inputs to hold; the key-twice property
-- below draws it.
local function fuzz_decode_is_total_on_mutated_json(): Fuzz.Target
  return Fuzz.target({ name = "json decode total", gen = gen_text, check = decode_holds, starved = decode_starved,
    shares = { decoded = 0.2, ["decoded as JSON5"] = 0.2, ["oracle saw no key twice"] = 0.2 } })
end

--- Texts that hold a key twice, or do not, with the result known from
--- how each was drawn: a member's key is written where the text records
--- it, so the first key to repeat one of its own object's, in text
--- order, is the one decode must name, with the line and column it
--- starts at and the pointer to it. Nothing here reads core/json.c's
--- check.
local record Shape
  --- The members the object holds, set when it is whole.
  mut count: integer
end

--- The first key written that repeats an earlier one of its object.
local record Repeat
  --- The 1-based byte offset in the text where the key starts.
  at: integer
  --- The JSON Pointer to the member, as a message names it.
  pointer: string
  --- Whether it is spelled otherwise than the key it repeats.
  spelled: boolean
  --- Whether both spellings hold a lone surrogate escape, and differ: one key read two ways under
  --- `lone_surrogates`.
  lone_twice?: boolean
  --- The containers open around the object that holds it.
  depth: integer
  --- That object, whose size says which way core/json.c looked.
  object: Shape
end

--- A text being written.
local record Built
  parts: mut {string}
  --- The bytes in `parts`.
  mut length: integer
  json5: boolean
  --- Whether objects but the top one repeat no key, so that a key twice
  --- in a large top object is the first in the text.
  mut quiet?: boolean
  mut first?: Repeat
  --- Whether the text is read with `lone_surrogates`: its objects' first names then hold U+FFFD, which a lone low surrogate
  --- escape also spells.
  mut lone?: boolean
end

--- FNV-1a as core/json.c's `key_hash` computes it. A change to that hash
--- leaves these keys no longer colliding, and nothing here fails: change
--- this copy with it.
local function fnv(s: string): integer
  local h = 2166136261
  for i = 1, #s do
    h = ((h ~ String.byte_at(s, i)) * 16777619) & 0xffffffff
  end
  return h
end

--- Keys whose hashes share their low 7 bits, so that in a set of 32,
--- 64 or 128 slots (what 9 to 64 members take) each probes from the
--- slot the one before it filled.
local COLLIDING <const>: {string} = (function(): {string}
  local keys: mut {string} = {}
  local n = 0
  while #keys < 20 do
    local key = "h" .. tostring(n)
    if fnv(key) & 127 == 0 then keys[#keys + 1] = key end
    n = n + 1
  end
  return keys
end)()

--- Names a key is drawn from before numbered ones: one that a pointer
--- escapes, empty, multibyte, astral, with a NUL, a line end, a quote,
--- a backslash, a word cannot be, and keys that differ only in their
--- last byte.
local NAMES <const> = { "a", "b", "k", "", "\xc3\xa9", "a b", "x~y", "p/q", "\0", "\n", '"', "\\",
  "\xf0\x9f\x98\x80", "ab", "ac", "a\xc3\xa9", "a\xc3\xa8" }

--- The keys of an object read with `lone_surrogates`: U+FFFD first, alone and after a letter, then [`NAMES`].
local LONE_NAMES <const>: {string} = (function(): {string}
  local keys: mut {string} = { "\xef\xbf\xbd", "a\xef\xbf\xbd" }
  for _, key in ipairs(NAMES) do
    keys[#keys + 1] = key
  end
  return keys
end)()

--- Gaps between tokens. Strict JSON has whitespace; JSON5 has comments
--- that hold line ends, and U+2028 and U+2029.
local OFFICIAL_GAPS <const> = { "", "", "", " ", "\n", "\t", "\r\n", "\r" }
local JSON5_GAPS <const> = { "/* c */", "// c\n", "/* a\nb */", "\xe2\x80\xa8", "\xe2\x80\xa9", "\xc2\xa0" }

local function emit(b: Built, text: string)
  b.parts[#b.parts + 1] = text
  b.length = b.length + #text
end

--- A gap, which before a key is never one of the Unicode spaces: the
--- JSON5 reader refuses a bare key after one.
local function gap(src: Fuzz.Source, b: Built, before_key: boolean)
  if b.json5 and src:int(0, 3) == 0 then
    local choice = Fuzz.pick(src, JSON5_GAPS)
    emit(b, if before_key and String.byte_at(choice, 1) > 127 then " " else choice end)
  else
    emit(b, Fuzz.pick(src, OFFICIAL_GAPS))
  end
end

--- Lone low surrogate escapes, each read as U+FFFD under `lone_surrogates`.
local LONE_ESCAPES <const> = { "\\udc00", "\\uDFFF", "\\udead" }

--- Whether `written`, a key as a text spells it, holds a lone low surrogate escape.
local function has_lone(written: string): boolean
  return written:find("\\u[dD][c-fC-F]%x%x") ~= nil
end

--- The ways one character of a key may be written in a quoted string,
--- the plainest first. Read with `lone_surrogates` (`lone`), U+FFFD is
--- also a lone low surrogate escape; never a high one, which the escape
--- (`\\uD8xx`), which a `\\uDCxx` after it would pair with.
local function forms_of(ch: string, json5: boolean, lone: boolean): {string}
  -- `ch` is one character of a key, so `codepoint` reads exactly one.
  local code = assert(utf8.codepoint(ch), "forms_of reads one character")
  local forms: mut {string} = {}
  if code >= 32 and ch ~= '"' and ch ~= "\\" then forms[1] = ch end
  if ch == "\n" then forms[#forms + 1] = "\\n" end
  if ch == '"' then forms[#forms + 1] = '\\"' end
  if ch == "\\" then forms[#forms + 1] = "\\\\" end
  if ch == "/" then forms[#forms + 1] = "\\/" end
  if code >= 0x10000 then
    local high, low = 0xd800 + ((code - 0x10000) >> 10), 0xdc00 + ((code - 0x10000) & 0x3ff)
    forms[#forms + 1] = ("\\u%04x\\u%04x"):format(high, low)
    forms[#forms + 1] = ("\\u%04X\\u%04X"):format(high, low)
  else
    forms[#forms + 1] = ("\\u%04x"):format(code)
    forms[#forms + 1] = ("\\u%04X"):format(code)
  end
  if json5 and code < 256 then forms[#forms + 1] = ("\\x%02x"):format(code) end
  if lone and code == 0xfffd then
    for _, escape in ipairs(LONE_ESCAPES) do
      forms[#forms + 1] = escape
    end
  end
  return forms
end

--- `key` spelled as a text may: quoted, each character plain or
--- another way, and in JSON5 also single-quoted, with `\x` escapes, or
--- bare. A key of a large object is mostly written plain, since the
--- draws for 70 members would dominate a run.
local function spell(src: Fuzz.Source, key: string, json5: boolean, large: boolean, lone: boolean): string
  local plain = large and src:int(0, 3) ~= 0
  if json5 and not plain and key:match("^[%a_$][%w_$]*$") ~= nil and src:int(0, 3) == 0 then
    return key
  end
  local quote = if json5 and not plain and src:int(0, 3) == 0 then "'" else '"' end
  local varied = not plain
  local body: mut {string} = {}
  for ch in key:gmatch(utf8.charpattern) do
    local forms = forms_of(ch, json5, lone)
    -- U+FFFD read with `lone_surrogates` is any of its forms, so a key that holds it is mostly spelled otherwise.
    if lone and ch == "\xef\xbf\xbd" then
      -- Mostly a lone escape, so two spellings of one key read as one are often two different escapes.
      body[#body + 1] = if src:int(0, 3) ~= 0 then Fuzz.pick(src, LONE_ESCAPES) else Fuzz.pick(src, forms) end
    else
      body[#body + 1] = varied and src:int(0, 2) == 0 and Fuzz.pick(src, forms) or forms[1] -- checked: and_ternary
    end
  end
  return quote .. table.concat(body) .. quote
end

--- `pointer` as a message writes it inside quotes: a quote or backslash
--- escaped, a control character as `\u00XX`.
local function quoted(pointer: string): string
  return (pointer:gsub('[%c"\\]', function(c: string): string
    if c == '"' or c == "\\" then return "\\" .. c end
    return ("\\u%04x"):format(String.byte_at(c, 1))
  end))
end

--- `key` as a pointer's segment.
local function segment(key: string): string
  return "/" .. key:gsub("~", "~0"):gsub("/", "~1")
end

local gen_member_value: function(Fuzz.Source, Built, integer, string, integer)

--- An object of `size` members at least, and `more` draws up to `most`
--- unless `exact`, written into `b` at `path`, `depth` containers open
--- around it. Each member after the first repeats an earlier key at the
--- rate its object draws, some objects never repeating; `large` says
--- the object is one whose members are many, so the rate is per
--- member lower.
local function gen_object(src: Fuzz.Source, b: Built, depth: integer, path: string, -- checked: not_assigned
                          size: integer, most: integer, exact: boolean, large: boolean)
  emit(b, "{")
  local names: mut {string} = {}
  local spelling: mut {string: string} = {}
  local shape: Shape = { count = 0 }
  local rate = if b.quiet == true and not large then 0 else Fuzz.pick(src, if large then { 0, 3, 4, 4 } else { 0, 2, 3, 4, 5 } end) end
  local colliding = src:int(0, 3) == 0
  local count = 0
  while count < size or (not exact and Fuzz.more(src, count, most)) do
    if count > 0 then emit(b, ",") end
    gap(src, b, true)
    local key: string
    if count > 0 and src:int(0, if large then 30 else 6 end) < rate then
      -- A member after the first: `names` holds the first member's key.
      key = Array.at(names, src:int(1, #names))
    else
      local fresh = #names + 1
      if colliding and fresh <= #COLLIDING then
        key = Array.at(COLLIDING, fresh) -- `fresh <= #COLLIDING`
      elseif fresh <= #(if b.lone == true then LONE_NAMES else NAMES end) then
        key = Array.at(if b.lone == true then LONE_NAMES else NAMES end, fresh) -- `fresh` is within the list
      else
        key = "k" .. tostring(#names)
      end
      names[#names + 1] = key
    end
    local written = spell(src, key, b.json5, large, b.lone == true)
    if b.first == nil and spelling[key] ~= nil then
      b.first = { at = b.length + 1, pointer = path .. segment(key), depth = depth,
        spelled = written ~= spelling[key], object = shape,
        lone_twice = written ~= spelling[key] and has_lone(written) and has_lone(spelling[key] or "") }
    end
    spelling[key] = spelling[key] or written
    emit(b, written)
    if not large then gap(src, b, false) end
    emit(b, ":")
    if not large then gap(src, b, false) end
    gen_member_value(src, b, depth, path .. segment(key), if large then 8 else 3 end)
    if not large then gap(src, b, false) end
    count = count + 1
  end
  shape.count = count
  if b.json5 and count > 0 and src:int(0, 3) == 0 then emit(b, ",") end
  emit(b, "}")
end

--- A member's value: usually a scalar, a null often, else a small
--- array or object, one in `nest_in` draws.
gen_member_value = function(src: Fuzz.Source, b: Built, depth: integer, path: string, nest_in: integer)
  if depth >= 4 or src:int(0, nest_in) ~= 0 then
    emit(b, Fuzz.pick(src, { "null", "null", "1", "true", '"s"', "2.5" }))
  elseif src:int(0, 2) == 0 then
    emit(b, "[")
    local n = 0
    while Fuzz.more(src, n, 3) do
      if n > 0 then emit(b, ",") end
      gap(src, b, false)
      gen_member_value(src, b, depth + 1, path .. "/" .. tostring(n), 1)
      gap(src, b, false)
      n = n + 1
    end
    emit(b, "]")
  else
    gen_object(src, b, depth + 1, path, 0, 6, false, false)
  end
end

--- The line and column of byte `at` of `text`, counted from 1, a line
--- ending at \n, \r or \r\n, and in JSON5 at U+2028 and U+2029 too.
local function place(text: string, at: integer, json5: boolean): integer, integer
  local line, column = 1, 1
  local i = 1
  while i < at do
    local c = text:sub(i, i)
    if c == "\r" and text:sub(i + 1, i + 1) == "\n" then i = i + 1 end
    local separator = text:sub(i, i + 2)
    if json5 and (separator == "\xe2\x80\xa8" or separator == "\xe2\x80\xa9") then
      i = i + 2
      c = "\n"
    end
    if c == "\n" or c == "\r" then
      line, column = line + 1, 1
    else
      column = column + 1
    end
    i = i + 1
  end
  return line, column
end

--- An input for [`repeating_holds`], packed with [`Fuzz.pack`]: a text,
--- whether it is JSON5, the options to read it under, what decode must
--- return (empty for a text with no key twice) and the labels for what
--- the repeat is. The top object has the size that decides how
--- core/json.c looks for a key twice: at most 8 members, 9 to 64, or 65
--- and more, with the edges of each drawn on their own; and sits bare,
--- in an array or in an object. A top object of more than 8 members
--- holds no repeat in the objects below it, so its own is the first.
local function gen_repeating(src: Fuzz.Source): string
  local b: Built = { parts = {}, length = 0, json5 = src:int(0, 2) == 0 }
  local wrap = src:int(0, 2)
  local path = ""
  if wrap == 1 then
    emit(b, "[1,")
    path = "/1"
  elseif wrap == 2 then
    emit(b, '{"w":')
    path = "/w"
  end
  local depth = if wrap == 0 then 1 else 2 end
  local size, most, exact = 2, 8, false
  local shape = src:int(0, 7)
  if shape == 4 then
    size, exact = Fuzz.pick(src, { 8, 9, 64, 65 }), true
  elseif shape == 5 or shape == 6 then
    size, most = 9, 64
  elseif shape == 7 then
    size, most = 65, 70
  end
  b.quiet = size > 8
  -- A strict text reads as JSON5 too, which is drawn half the time.
  local as_json5 = b.json5 or src:int(0, 1) == 0
  local null_value = src:int(0, 1) == 0
  b.lone = src:int(0, 1) == 0
  gap(src, b, false)
  gen_object(src, b, depth, path, size, most, exact, size > 8)
  gap(src, b, false)
  emit(b, if wrap == 1 then "]" elseif wrap == 2 then "}" else "" end)
  local text = table.concat(b.parts)
  local expected = ""
  local labels: mut {string} = {}
  local first = b.first
  if first ~= nil then
    local line, column = place(text, first.at, b.json5)
    expected = ('json: duplicate key at line %d, column %d (pointer "%s")'):format(line, column, quoted(first.pointer))
    local n = first.object.count
    labels[#labels + 1] = if n <= 8 then "key twice in 8 or fewer" elseif n <= 64 then "key twice in 9 to 64" else
      "key twice in more than 64" end
    if first.spelled then labels[#labels + 1] = "key twice spelled otherwise" end
    if first.depth > 1 then labels[#labels + 1] = "key twice in a nested object" end
    if first.lone_twice == true then
      labels[#labels + 1] = "key twice as a lone surrogate"
    end
  end
  return Fuzz.pack({ text, if b.json5 then "json5" else "" end, if as_json5 then "json5" else "" end, if null_value then "null" else "" end,
    expected, table.concat(labels, ";"), if b.lone == true then "lone" else "" end })
end

local function repeating_holds(input: string): boolean, string
  local fields = Fuzz.unpack(input)
  -- [`gen_repeating`] packs seven fields; an input kept before `lone` holds six.
  local text, as_json5, null_value = Array.at(fields, 1), fields[3] == "json5", fields[4] == "null"
  local lone = fields[7] == "lone"
  local expected, labels = Array.at(fields, 5), Array.at(fields, 6)
  for label in (if expected == "" then "no key twice" else labels end):gmatch("[^;]+") do
    Fuzz.label(label)
  end
  local opts: Json.DecodeOptions = { json5 = as_json5, null_value = if null_value then Json.null else nil end,
    lone_surrogates = lone }
  local where = ("json5=%s null_value=%s lone_surrogates=%s"):format(tostring(as_json5), tostring(null_value), tostring(lone))
  local value, err = Json.decode(text, opts)
  local said = if err == nil then "" else tostring(err) end
  if said ~= expected then
    return false, where .. ": decode said \"" .. tostring(err) .. "\", expected \"" .. expected .. "\""
  end
  if expected ~= "" and value ~= nil then return false, where .. ": a refusal with a value" end
  local ok, check_err = Json.check(text, { json5 = as_json5, lone_surrogates = lone })
  if (ok == true) ~= (expected == "") or (if check_err == nil then "" else tostring(check_err) end) ~= expected then
    return false, where .. ": check said \"" .. tostring(check_err) .. "\""
  end
  if expected ~= "" then
    local _, format_err = Json.format(text, { json5 = as_json5, lone_surrogates = lone })
    if tostring(format_err) ~= expected then
      return false, where .. ": format said \"" .. tostring(format_err) .. "\""
    end
  end
  opts.duplicate_keys = true
  local _, allowed = Json.decode(text, opts)
  if allowed ~= nil then
    return false, where .. ": duplicate_keys refused: " .. tostring(allowed)
  end
  return true, ""
end

-- Whether a text holds a key twice is known from how it is drawn, not
-- from decode: the object that has one is drawn at each size the walk
-- tells apart -- compared pair by pair (8 or fewer members), through a
-- set (9 to 64) and through the table being built (65 or more) -- its
-- keys including ones that share a hash, and the repeat spelled as
-- escapes, quotes or bare in JSON5, the object nested, and the first
-- repeat in the text is the one named, by line, column and pointer.
-- Decode, check and format are held to it, each input under one choice
-- of JSON5 and of a stand-in for null. What a repeat of a key is
-- compared as is checked only for what the names and spellings reach:
-- the NUL, empty, multibyte and astral keys, and keys differing in
-- their last byte. A break that overlooks a repeat of one particular
-- key, the empty one say, in objects of one size is found only once a
-- draw repeats that key there: a few hundred inputs, not 64. A share
-- well under what a run reaches fails the run.
-- Under `lone_surrogates` an object's first names hold U+FFFD, which two different
-- lone surrogate escapes spell too: one key, written two ways.
local function fuzz_a_refusal_for_a_key_twice_is_exactly_a_key_twice(): Fuzz.Target
  return Fuzz.target({
    name = "json key twice",
    gen = gen_repeating,
    check = repeating_holds,
    -- An input draws hundreds of values for its large objects, so each
    -- costs several times a mutated text.
    max_iters = 3000,
    requires = { "no key twice", "key twice in 8 or fewer", "key twice in 9 to 64",
      "key twice in more than 64", "key twice spelled otherwise", "key twice in a nested object",
      "key twice as a lone surrogate" },
    shares = { ["no key twice"] = 0.1, ["key twice in 8 or fewer"] = 0.1, ["key twice in 9 to 64"] = 0.05,
      ["key twice in more than 64"] = 0.03, ["key twice spelled otherwise"] = 0.1,
      ["key twice in a nested object"] = 0.1, ["key twice as a lone surrogate"] = 0.03 },
  })
end

--- What the text-to-text functions hold to on `input`, read as RFC
--- 8259 and as JSON5: `check` agrees with `decode`; `format`
--- reads what `decode` reads, with its messages, refusing beyond it only
--- NaN and the infinities, writes text that decodes to the same value and formats
--- to itself, compact or laid out; `canonical` is a fixed point, the
--- same through `format` and through `decode` and `encode`.
local function text_holds(input: string): boolean, string
  for _, json5 in ipairs({ false, true }) do
    local where = if json5 then "JSON5" else "RFC 8259" end
    local value, err = Json.decode(input, { null_value = Json.null, json5 = json5 })
    local ok, check_err = Json.check(input, { json5 = json5 })
    if (ok == true) ~= (err == nil) or (not ok and tostring(check_err) ~= tostring(err)) then
      return false, where .. ": check said " .. tostring(check_err) .. ", decode " .. tostring(err)
    end
    local compact, ferr = Json.format(input, { json5 = json5 })
    if compact == nil then
      if err == nil and not tostring(ferr):match("^json: cannot format ") then
        return false, where .. ": format refused what decode read: " .. tostring(ferr)
      end
      if err ~= nil and tostring(ferr) ~= tostring(err) then
        return false, where .. ": format refused otherwise than decode: " .. tostring(ferr) .. " vs " .. tostring(err)
      end
    else
      if err ~= nil then
        return false, where .. ": format read what decode refused: " .. tostring(err)
      end
      Fuzz.label(if json5 then "formatted JSON5" else "formatted" end)
      -- JSON5 reads a number past a double's range, as an infinity; RFC
      -- 8259 refuses it, so the text is read back as the input was.
      local back, berr = Json.decode(compact, { null_value = Json.null, max_depth = 1000, json5 = json5 })
      if berr ~= nil then
        return false, where .. ": format wrote what decode refuses: " .. tostring(berr)
      end
      if canonical(back, where) ~= canonical(value, where) then
        return false, where .. ": format changed the value: " .. compact
      end
      if assert(Json.format(compact, { json5 = json5 })) ~= compact then
        return false, where .. ": format is no fixed point: " .. compact
      end
      local layouts: {Json.TextLayout} = { "expanded", "fractured" }
      for _, layout in ipairs(layouts) do
        local laid, _ = Json.format(input, { json5 = json5, layout = layout, width = 40 })
        if laid == nil or assert(Json.format(laid, { json5 = json5 })) ~= compact then
          return false, where .. ": laid out " .. layout .. ", it is not the same text: " .. tostring(laid)
        end
      end
    end
    local jcs, cerr = Json.canonical(input, { json5 = json5 })
    if jcs ~= nil then
      Fuzz.label("canonical")
      if assert(Json.canonical(jcs)) ~= jcs then
        return false, where .. ": canonical is no fixed point: " .. jcs
      end
      if compact == nil or assert(Json.canonical(compact)) ~= jcs then
        return false, where .. ": canonical differs through format: " .. jcs
      end
      local encoded, _ = Json.encode_any(finite(value), CANONICAL)
      if encoded == nil or assert(Json.canonical(encoded)) ~= jcs then
        return false, where .. ": canonical differs through decode and encode: " .. jcs
      end
    elseif compact ~= nil and not (tostring(cerr):match("^json: cannot format ") or tostring(cerr):match("infinity")) then
      return false, where .. ": canonical refused what format wrote: " .. tostring(cerr)
    end
  end
  return true, ""
end

local function fuzz_text_to_text_holds_on_mutated_json(): Fuzz.Target
  return Fuzz.target({ name = "json text to text", gen = gen_text, check = text_holds,
    shares = { formatted = 0.15, ["formatted JSON5"] = 0.15, canonical = 0.1 } })
end

local function fuzz_decode_is_total_on_arbitrary_bytes(): Fuzz.Target
  return Fuzz.target({
    name = "json decode total on bytes",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 64) end,
    check = decode_holds,
    starved = decode_starved,
  })
end

--- Reads a value out of a recipe's bytes, so the encoder's input is
--- drawn -- and shrunk -- as bytes. Every value a Lua program could hand
--- `encode` is reachable: each JSON type, NaN and the infinities, bytes
--- that are not UTF-8, holes, mixed and odd keys, functions, the null
--- stand-in, marked arrays, and a table that contains itself.
local record Recipe
  bytes: string
  mut at: integer
end

local function next_byte(r: Recipe): integer
  r.at = r.at + 1
  return r.bytes:byte(r.at) or 0
end

local function next_bytes(r: Recipe, n: integer): string
  local s = r.bytes:sub(r.at + 1, r.at + n)
  r.at = r.at + n
  return s .. string.rep("\0", n - #s)
end

--- Whether a collection of `have` elements a recipe reads takes one more, at most `max`: a byte of its own before
--- each element, whose low end stops, as [`Fuzz.more`] draws (near enough: a byte's 256 values are not a multiple
--- of every range), so shrinking cuts any element, not only the last.
local function more(r: Recipe, have: integer, max: integer): boolean
  if have >= max then return false end
  return next_byte(r) % (math.max(1, (max + 1) // 2) + 1) ~= 0
end

--- A new table that any key can be put in.
local function any_table(): mut {any: any} -- declared: key_type
  return {}
end

local CHARS <const> = { "a", "Z", "0", " ", '"', "\\", "/", "\n", "\t", "\r", "\b", "\f", "\0", "\31", "\127",
  "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80" }

local function recipe_value(r: Recipe, depth: integer, parent?: {any: any}): any -- declared: key_type
  local op = next_byte(r) % 13
  if depth > 6 and op >= 7 then op = op % 7 end
  if op == 0 then return nil end -- checked: any_use
  if op == 1 then return next_byte(r) % 2 == 1 end -- checked: any_use
  if op == 2 then return next_byte(r) - 128 end -- checked: any_use
  if op == 3 then return (string.unpack("<i8", next_bytes(r, 8))) end -- checked: any_use
  if op == 4 then return (string.unpack("<d", next_bytes(r, 8))) end -- checked: any_use
  if op == 5 then
    local bytes: mut {string} = {}
    while more(r, #bytes, 11) do
      bytes[#bytes + 1] = string.char(next_byte(r))
    end
    return table.concat(bytes) -- checked: any_use
  end
  if op == 6 then
    local parts: mut {string} = {}
    while more(r, #parts, 7) do
      local char = assert(CHARS[next_byte(r) % #CHARS + 1])
      parts[#parts + 1] = char
    end
    return table.concat(parts) -- checked: any_use
  end
  if op == 7 then
    local t = any_table()
    local n = 0
    while more(r, n, 4) do
      n = n + 1
      t[n] = recipe_value(r, depth + 1, t)
    end
    return t
  end
  if op == 8 then
    local t = any_table()
    local n = 0
    while more(r, n, 4) do
      n = n + 1
      local key = recipe_value(r, 9, t)
      if key is string then t[key] = recipe_value(r, depth + 1, t) end
    end
    return t
  end
  if op == 9 then return Json.null end -- checked: any_use
  if op == 10 then
    local t: mut {Json.Value} = {}
    Json.array(t)
    local n = 0
    while more(r, n, 3) do
      n = n + 1
      local element = recipe_value(r, depth + 1, t)
      t[#t + 1] = element -- checked: any_use
    end
    return t -- checked: any_use
  end
  if op == 11 then
    local odd: {{any: any}} = { { [true] = 1 }, { [1.5] = 1 }, { [0] = 1 }, { 1, nil, 3 }, -- declared: key_type
      { [40] = 1 }, { 1, a = 2 }, { [{}] = 1 }, { ["\xff"] = 1 } }
    return odd[next_byte(r) % #odd + 1]
  end
  if parent ~= nil and next_byte(r) % 2 == 0 then return parent end
  return print -- checked: any_use
end

local function recipe_options(r: Recipe): Json.EncodeOptions
  local bits = next_byte(r)
  local layouts: {Json.TextLayout} = { "compact", "expanded", "fractured", "fractured" }
  local opts: Json.EncodeOptions = { layout = layouts[(bits & 1) + (bits >> 6 & 2) + 1], width = ((bits >> 3) & 7) * 10 + 1 }
  if bits & 2 ~= 0 then opts.max_depth = next_byte(r) % 8 + 1 end
  opts.ascii = bits & 4 ~= 0
  return opts
end

local function encode_holds(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  local opts = recipe_options(r)
  local value = recipe_value(r, 0)
  local encoded: string?
  local err: Failure?
  local ok, raised = pcall(function() encoded, err = Json.encode_any(value, opts) end)
  if not ok then return false, "raised: " .. tostring(raised) end
  local text = encoded
  Fuzz.label(if text ~= nil then "encoded" else "refused" end)
  if opts.ascii == true then
    -- `ascii` changes how a string is written, never whether the value
    -- encodes, and the text has no byte past 0x7f.
    local plain, _ = Json.encode_any(value, { layout = opts.layout, width = opts.width, max_depth = opts.max_depth })
    if (plain == nil) ~= (text == nil) then
      return false, "ascii changed whether the value encodes"
    end
    if text ~= nil then
      if text:find("[\128-\255]") then return false, "ascii wrote a byte past 0x7f: " .. text end
      Fuzz.label(if plain ~= text then "ascii escaped" else "ascii plain" end)
    end
  end
  if text == nil then
    if tostring(err) == "" then return false, "a failure without a reason" end
    -- A path too long to tell whole names its innermost part.
    if tostring(err):find(" at ", 1, true) ~= nil and not tostring(err):find(' at pointer "', 1, true) and
        not tostring(err):find(' at pointer ending "', 1, true) then
      return false, "a location that is not a pointer: " .. tostring(err)
    end
    return true, ""
  end
  if err ~= nil then return false, "a success with a message: " .. tostring(err) end
  local expected, eerr = Json.encode_any(value, { max_depth = opts.max_depth })
  if expected == nil then
    return false, "encoded laid out, but not compactly: " .. tostring(eerr)
  end
  -- A big number encodes as its text, which only `big_numbers` reads
  -- back; what any other value encodes as reads the same either way.
  local back, berr = Json.decode(text, { null_value = Json.null, max_depth = 1000, big_numbers = true })
  if berr ~= nil then
    return false, "wrote what decode refuses: " .. tostring(berr) .. ": " .. text
  end
  local got, gerr = Json.encode_any(back, { max_depth = 1000 })
  if got ~= expected then
    return false, "did not read back the same: " .. expected .. " vs " .. (got or tostring(gerr))
  end
  return true, ""
end

local function fuzz_encode_is_total_and_round_trips(): Fuzz.Target
  return Fuzz.target({
    name = "json encode total",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 200) end,
    check = encode_holds,
    requires = { "encoded", "refused" },
  })
end

--- A string of the code points a recipe's bytes name, three bytes to
--- one, surrogates moved out of their range: any scalar value, in every
--- width of UTF-8.
local function scalars(input: string): string
  local parts: mut {string} = {}
  for at = 1, #input - 2, 3 do
    -- `at + 2 <= #input` by the loop's bound.
    local b1, b2, b3 = String.byte_at(input, at), String.byte_at(input, at + 1), String.byte_at(input, at + 2)
    local code = (b1 << 16 | b2 << 8 | b3) % 0x110000
    -- Two draws in three are kept small, so that the short widths and
    -- ASCII are drawn as often as the astral planes.
    if b1 % 3 == 1 then code = code % 0x800 elseif b1 % 3 == 2 then code = code % 0x10000 end
    if code >= 0xd800 and code <= 0xdfff then code = code - 0x800 end
    parts[#parts + 1] = utf8.char(code)
  end
  return table.concat(parts)
end

--- With `ascii`, any string of scalar values encodes to ASCII alone
--- that decodes to the same string, whatever it holds, as a value and
--- as a key; and the same string with a stray byte after it is refused,
--- as it is without the option.
local function ascii_holds(input: string): boolean, string
  local text = scalars(input)
  local value = { [text] = text }
  local out, err = Json.encode(value, { ascii = true })
  if out == nil then return false, "refused a string of scalar values: " .. tostring(err) end
  if out:find("[\128-\255]") then return false, "wrote a byte past 0x7f: " .. out end
  Fuzz.label(if text:find("[\128-\255]") then "escaped" else "plain" end)
  local back, berr = Json.decode(out)
  if back == nil then return false, "wrote what decode refuses: " .. tostring(berr) end
  local got1, why1 = Json.get(back, { text })
  assert(got1 ~= nil, tostring(why1))
  if got1 ~= text then
    return false, "did not read back the same: " .. out
  end
  local plain = assert(Json.encode(value))
  local reread, reread_trouble = Json.decode(plain)
  assert(reread ~= nil, reread_trouble)
  if assert(Json.encode_any(reread)) ~= assert(Json.encode_any(back)) then
    return false, "reads differently from the text without the option: " .. out
  end
  local stray, _ = Json.encode(text .. "\xff", { ascii = true })
  if stray ~= nil then return false, "wrote a string that is not UTF-8" end
  return true, ""
end

local function fuzz_ascii_text_decodes_to_the_same_string(): Fuzz.Target
  return Fuzz.target({
    name = "json ascii",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 90) end,
    check = ascii_holds,
    requires = { "escaped" },
  })
end

--- An input `n` containers deep, and the limit to read it under.
local function fuzz_the_depth_limits_are_exact(): Fuzz.Target
  return Fuzz.target({
    name = "json depth",
    gen = function(src: Fuzz.Source): string
      local opens: mut {string} = {}
      while Fuzz.more(src, #opens, 1200) do
        opens[#opens + 1] = if src:int(0, 1) == 0 then "[" else '{"k":' end
      end
      return Fuzz.pack({ table.concat(opens), tostring(src:int(1, 1000)) })
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      -- The generator packs the opens, then the limit.
      local opens, limit = Array.at(fields, 1), assert(math.tointeger(tonumber(fields[2])))
      local closes = opens:reverse():gsub(":\"k\"{", "}"):gsub("%[", "]")
      local _, n = opens:gsub("[%[{]", "")
      local value, err = Json.decode(opens .. "1" .. closes, { max_depth = limit })
      if n <= limit then
        if err ~= nil then
          return false, ("%d levels under a limit of %d: %s"):format(n, limit, err)
        end
      elseif value ~= nil or tostring(err) ~= ("json: JSON nests deeper than %d level%s at line 1, column %d (%s)"):
          format(limit, if limit == 1 then "" else "s" end, deepest(opens, limit + 1), path_into(opens, limit)) then
        return false, ("%d levels over a limit of %d: %s"):format(n, limit, err)
      end
      if err == nil then
        local text, eerr = Json.encode_any(value, { max_depth = limit })
        if n <= limit and text == nil then
          return false, ("%d levels encode under a limit of %d: %s"):format(n, limit, eerr)
        end
      end
      return true, ""
    end,
  })
end

--- JSON Lines text: samples a line each, joined by any line end, then
--- mutated.
local function gen_lines(src: Fuzz.Source): string
  local lines: mut {string} = {}
  while Fuzz.more(src, #lines, 5) do lines[#lines + 1] = Fuzz.pick(src, SAMPLES):gsub("\n", " ") end
  return Fuzz.mutate(src, table.concat(lines, Fuzz.pick(src, { "\n", "\r\n", "\n\n" })), 6)
end

local function fuzz_json_lines_are_total_and_round_trip(): Fuzz.Target
  return Fuzz.target({
    name = "json lines",
    gen = gen_lines,
    check = function(input: string): boolean, string
      local ok, values, err = pcall(function(): {Json.Value}?, Failure?
        local v, why = Json.decode_lines(input, { null_value = Json.null, json5 = true, duplicate_keys = true })
        return v, why
      end)
      if not ok then return false, "raised: " .. tostring(values) end
      if values == nil then
        if tostring(err) == "" then return false, "a failure without a reason" end
        return true, ""
      end
      local written: mut {string} = {}
      for i = 1, #values do
        local line, eerr = Json.encode_any(finite(values[i]))
        if line == nil then
          return false, "decoded line " .. tostring(i) .. " did not encode: " .. tostring(eerr)
        end
        written[i] = line .. "\n"
      end
      local text = table.concat(written)
      local back, berr = Json.decode_lines(text, { null_value = Json.null })
      if back == nil then
        return false, "encoded lines are what decode_lines refuses: " .. tostring(berr)
      end
      local a, _ = Json.encode_any(finite(values), CANONICAL)
      local b, _ = Json.encode_any(finite(back), CANONICAL)
      if a ~= b then
        return false, "lines did not read back the same: " .. tostring(a) .. " vs " .. tostring(b)
      end
      return true, ""
    end,
  })
end

--- Sorts keys that are all strings or all integers.
local function sorted_keys(keys: mut {string | integer})
  table.sort(keys, function(a: string | integer, b: string | integer): boolean
    if a is string and b is string then return a < b end
    if a is integer and b is integer then return a < b end
    error("keys of two kinds")
  end)
end

--- `k` when it is a string key.
local function string_key(k: any): string?
  if k is string then return k end
  return nil
end

--- `k` when it is an integer key from 1 up.
local function index_key(k: any): integer?
  if k is integer and k >= 1 then return k end
  return nil
end

--- How `t` encodes and what a walk over it visits, as cosmic/json.tl
--- classified a table in Teal before core/json.c did: the reference the
--- core's scan is held to, refusals and all. Its `pairs` walks read the
--- keys raw only because the fuzzed tables carry no `__pairs`.
local function reference_classify<K is Key, V>(t: {K: V}, members: boolean, gaps: boolean): string, {string | integer}, integer
  if Json.is_array(t) then
    local extent = 0
    local keys: mut {string | integer} = {}
    if members then
      local count = 0
      for key in pairs(t) do
        local k = index_key(key)
        if k == nil then return "mixed", {}, 0 end
        count = count + 1
        if k > extent then extent = k end
      end
      if gaps and count ~= extent then
        for key in pairs(t) do
          local k = index_key(key)
          if k ~= nil then keys[#keys + 1] = k end
        end
        sorted_keys(keys)
      end
    end
    return "array", keys, extent
  end
  local keys: mut {string | integer} = {}
  local strings, numbers, top = 0, 0, 0
  for key in pairs(t) do
    local name, index = string_key(key), index_key(key)
    if name ~= nil then
      strings = strings + 1
      keys[#keys + 1] = name
    elseif index ~= nil then
      numbers = numbers + 1
      if index > top then top = index end
      keys[#keys + 1] = index
    else
      return "mixed", {}, 0
    end
  end
  if strings > 0 and numbers > 0 then return "mixed", {}, 0 end
  -- As many distinct keys from 1 up as the highest are exactly 1 to it,
  -- whose one border `rawlen` is.
  if numbers > 0 and top == numbers then return "array", {}, numbers end
  sorted_keys(keys)
  return if numbers > 0 then "hole" else "object" end, keys, 0
end

--- Keys whose first eight bytes agree, or that differ only past a zero
--- byte, so that an order read from a key's head alone is caught.
local NEAR_KEYS <const> = { "abcdefgh", "abcdefghi", "abcdefgh\0", "abcdefgh\0a", "abcdefg", "abcdefg\0",
  "abcdefg\0\0", "", "\0", "\xff", "\xff\xff\xff\xff\xff\xff\xff\xff\x01", "b" }

--- Puts integer keys a recipe's bytes name: from 1 up, with gaps, in
--- runs past the core's few-key path, and below 1 when `low`.
local function put_integers(r: Recipe, low: boolean, put: function(integer))
  for _ = 1, next_byte(r) % 6 do
    local op = next_byte(r) % 4
    if op == 0 then
      put(next_byte(r) % 8 + 1)
    elseif op == 1 then
      put(next_byte(r) % 90 + 1)
    elseif op == 2 then
      for i = 1, next_byte(r) % 100 + 1 do
        put(i)
      end
    elseif low then
      put(-(next_byte(r) % 3))
    end
  end
end

--- Puts string keys a recipe's bytes name: ones whose heads tie, any
--- bytes, and runs past the core's few-key path.
local function put_strings(r: Recipe, put: function(string))
  for _ = 1, next_byte(r) % 6 do
    local op = next_byte(r) % 3
    if op == 0 then
      put(assert(NEAR_KEYS[next_byte(r) % #NEAR_KEYS + 1]))
    elseif op == 1 then
      put(next_bytes(r, next_byte(r) % 10))
    else
      for i = 1, 60 + next_byte(r) % 20 do
        put("k" .. tostring(i * 7919 % 1000))
      end
    end
  end
end

--- Puts keys of every kind a Lua table can hold that a recipe's bytes
--- name, in any number past the core's few-key path.
local function put_any(r: Recipe, put: function(any))
  for _ = 1, next_byte(r) % 6 do
    local op = next_byte(r) % 5
    if op == 0 then
      put_integers(r, true, function(k: integer) put(k) end)
    elseif op == 1 then
      put(next_byte(r) / 7 + 0.5)
    elseif op == 2 then
      put(next_byte(r) % 2 == 1)
    elseif op == 3 then
      put_strings(r, function(k: string) put(k) end)
    else
      put_integers(r, false, function(k: integer) put(k) end)
    end
  end
end

--- `layout` and `members` say of `t` what the Teal reference says, with
--- the same keys in the same order; a table it calls mixed is one
--- `encode` refuses and a step into it is refused.
local function same_layout<K is Key, V>(t: {K: V}): boolean, string
  local want = reference_classify(t, false, false)
  local got = Json.layout(t)
  if got ~= want then return false, ("layout %s, the reference %s"):format(got, want) end
  Fuzz.label(got)
  local count = 0
  for _ in pairs(t) do
    count = count + 1
  end
  if count > 64 then Fuzz.label("many keys") end
  -- An object of more keys than the core sorts on the stack.
  if count > 64 and got == "object" then Fuzz.label("many string keys") end
  for _, gaps in ipairs({ false, true }) do
    local m = Json.members(t, gaps)
    local layout, keys, extent = reference_classify(t, true, gaps)
    if m.layout ~= layout or m.extent ~= extent or #m.keys ~= #keys then
      return false, ("members(gaps=%s) %s %d keys extent %d, the reference %s %d keys extent %d"):format(
        tostring(gaps), m.layout, #m.keys, m.extent, layout, #keys, extent)
    end
    for i, key in ipairs(keys) do
      if m.keys[i] ~= key then
        return false, ("members(gaps=%s) key %d is %s, the reference's %s"):format(tostring(gaps), i,
          Json.quote(tostring(m.keys[i])), Json.quote(tostring(key)))
      end
    end
  end
  if got == "mixed" then
    local text, _ = Json.encode_any(t)
    if text ~= nil then return false, "encoded a table layout calls mixed: " .. text end
    local outer: {string: {K: V}} = { t = t }
    local value, _ = Json.get(outer, { "t" })
    if value ~= nil then return false, "Json.get gave back a table layout calls mixed" end
    local step, _ = Json.get(t, { 1 })
    if step ~= nil then return false, "Json.get stepped into a table layout calls mixed" end
  end
  return true, ""
end

--- A table a recipe's bytes build, held to the reference: unmarked with
--- keys of any kind, string keys alone or integer keys alone, some
--- removed again, or marked.
local function layout_holds(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  local kind = next_byte(r) % 4
  if kind < 3 then
    local t = any_table()
    if kind == 0 then
      put_any(r, function(k: any) t[k] = 1 end)
    elseif kind == 1 then
      put_strings(r, function(k: string) t[k] = 1 end)
    else
      put_integers(r, false, function(k: integer) t[k] = 1 end)
    end
    for _ = 1, next_byte(r) % 3 do
      local victim: any = next(t)
      if victim ~= nil then t[victim] = nil end
    end
    return same_layout(t)
  end
  -- Marked as an array when the keys first put leave no gap, else as
  -- one with holes; either way given keys below 1 after.
  local items: mut {integer: integer} = {}
  put_integers(r, false, function(k: integer) items[k] = 1 end)
  local t = assert(Json.with_holes(items))
  put_integers(r, true, function(k: integer) items[k] = 1 end)
  return same_layout(t)
end

--- The core's table scan classifies as the Teal it replaced did.
local function fuzz_layout_classifies_as_the_teal_reference(): Fuzz.Target
  return Fuzz.target({
    name = "json layout",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 40) end,
    check = layout_holds,
    requires = { "array", "object", "hole", "mixed", "many keys", "many string keys" },
  })
end
