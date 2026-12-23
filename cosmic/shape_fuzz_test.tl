--- Fuzz properties for [`cosmic.shape`]: `into` is total on any value a
--- decoder could hand it, and what it returns is already its own shape.
--- A spec and a value are both built from one recipe of draws; the value
--- mostly follows the spec and sometimes strays from it, so both the
--- walk that succeeds and every way it can fail are reached.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")

--- Reads a recipe a byte at a time; past its end every byte is 0.
local record Recipe
  bytes: string
  mut at: integer
end

local function byte(r: Recipe, n: integer): integer
  r.at = r.at + 1
  local b = r.bytes:byte(r.at) or 0
  return b % n
end

--- The names of a record node's fields in byte order.
local function names_of(node: Shape.Node): {string}
  local names: mut {string} = {}
  for name in pairs(assert(node.fields)) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

local KEYS <const> = { "a", "b", "id", "a key", "", "é", "\n", "1" }

local function key(r: Recipe): string
  -- `byte` returns 0 to `#KEYS - 1`.
  return Array.at(KEYS, byte(r, #KEYS) + 1)
end

local enum Level
  "a"
  "b"
end

local record Inner
  id: string?
  n: number
end

--- Records told apart by the field each alone declares.
local record Dot
  at: integer
end

local record Span
  first: integer
  last: integer
end

--- One field of every kind: the shapes the draws are made against.
local record Wide
  s: string
  n: number
  i: integer
  b: boolean
  anything: any
  maybe: string?
  l: {integer}
  m: {string: boolean}
  level: Level
  inner: Inner
  opt: Inner?
  inners: {Inner}
  deep: {string: {string}}
  either: Dot | Span
  eithers: {Dot | Span}
end

local record Plain
  id: integer
  note: string?
end

local WIDE <const> = Shape.record_of("Wide")
local PLAIN <const> = Shape.record_of("Plain")

local STRAYS <const>: {any} = {
  "x", "\xff\xfe", 0, -1, math.mininteger, 1.5, 2.0, -0.0, 2.0 ^ 63, 1 / 0, 0 / 0, -- checked: any_use*11
  true, false, Json.null, print, -- checked: any_use*4
}

local ANYNODE <const>: Shape.Node = { kind = "any", optional = false }

--- A value for `spec`. Unless `strict`, one time in eight it is whatever
--- else, and a record's required field may be missing. A strict value
--- fits its spec and holds only what JSON can carry.
local function gen_value(r: Recipe, spec: Shape.Node, depth: integer, strict: boolean): any
  if not strict and (byte(r, 8) == 0 or depth == 0) then
    local pick = byte(r, #STRAYS + 3)
    if pick < #STRAYS then return STRAYS[pick + 1] end
    if pick == #STRAYS then return nil end -- checked: any_use
    local t: mut {any: any} = {} -- declared: key_type
    for _ = 1, byte(r, 3) do
      local k: any = byte(r, 2) == 0 and key(r) or byte(r, 4) -- checked: and_ternary
      t[k] = gen_value(r, ANYNODE, depth - 1, false)
    end
    if byte(r, 4) == 0 and next(t) == nil then Json.array(t as {any}) end -- checked: cast_refused
    return t
  end
  local kind = spec.kind
  if kind == "string" or kind == "any" then
    return key(r) -- checked: any_use
  elseif kind == "number" then
    return byte(r, 2) == 0 and byte(r, 100) or byte(r, 100) / 8 -- checked: and_ternary
  elseif kind == "integer" then
    return byte(r, 2) == 0 and byte(r, 100) or byte(r, 100) * 1.0 -- checked: and_ternary
  elseif kind == "boolean" then
    return byte(r, 2) == 0 -- checked: any_use
  elseif kind == "one_of" then
    local values = spec.values
    return assert(values)[byte(r, #assert(values)) + 1] -- checked: any_use
  elseif kind == "list" then
    local t: mut {integer: any} = {}
    for i = 1, byte(r, 4) do
      t[i] = gen_value(r, assert(spec.of), depth - 1, strict)
    end
    -- A list the recipe marks is a JSON array, however empty; an item that is nil leaves a hole.
    local answer: {integer: any} = t
    if byte(r, 4) ~= 0 then
      local list, why = Json.with_holes(t)
      answer = assert(list, why)
    end
    return answer -- checked: any_use
  elseif kind == "map" then
    local t: mut {string: any} = {}
    for _ = 1, byte(r, 4) do
      t[key(r)] = gen_value(r, assert(spec.of), depth - 1, strict)
    end
    return t -- checked: any_use
  elseif kind == "record" then
    local t: mut {string: any} = {}
    for _, name in ipairs(names_of(spec)) do
      -- [`names_of`] lists the keys of `spec.fields`.
      local field = assert(assert(spec.fields)[name], "names_of lists only keys of spec.fields")
      local pick = byte(r, 6)
      if pick == 0 and (field.optional or not strict) then
        -- left out
      elseif pick == 1 and field.optional then
        t[name] = Json.null -- checked: any_use
      else
        t[name] = gen_value(r, field, depth - 1, strict)
      end
    end
    -- A strict value for a strict record has no key the record lacks.
    if byte(r, 4) == 0 and not (strict and spec.strict) then -- checked: or_mix
      local extra = key(r)
      if assert(spec.fields)[extra] == nil then t[extra] = "extra" end -- checked: any_use
    end
    return t -- checked: any_use
  elseif kind == "union" then
    -- One of the records, which holds the field that tells it.
    local arms = assert(spec.arms)
    return gen_value(r, assert(arms[byte(r, #arms) + 1]), depth, strict)
  end
end

local same: function(a: any, b: any): boolean

--- Whether `a` and `b` hold the same values, NaN matching NaN.
same = function(a: any, b: any): boolean -- checked: not_assigned
  if a is number and b is number then
    return a == b and math.type(a) == math.type(b) or (a ~= a and b ~= b)
  end
  if not (a is table) or not (b is table) then
    return rawequal(a, b)
  end
  local ta, tb = a as {any: any}, b as {any: any} -- declared: key_type*2 -- checked: cast_refused*2
  for k, v in next, ta do -- checked: overload_value
    if not same(v, rawget(tb, k)) then return false end
  end
  for k in next, tb do -- checked: overload_value
    if rawget(ta, k) == nil then return false end
  end
  return true
end

--- Whether a result strictly is `spec`: the oracle, written apart from
--- the walk. A result is never [`Json.null`] outside an `any`, holds
--- integers where the spec says integer, a JSON array for a list, and no
--- key a record does not name.
local function fits(v: any, spec: Shape.Node): boolean
  if v == nil then return spec.optional end
  if rawequal(v, Json.null) then return false end
  local kind = spec.kind
  if kind == "string" then
    return v is string
  elseif kind == "number" then
    return v is number
  elseif kind == "integer" then
    return math.type(v) == "integer"
  elseif kind == "boolean" then
    return v is boolean
  elseif kind == "any" then
    return true
  elseif kind == "one_of" then
    for _, want in ipairs(assert(spec.values)) do
      if v == want then return true end
    end
    return false
  end
  if not (v is table) then return false end
  local t = v as {any: any} -- declared: key_type -- checked: cast_refused
  if kind == "list" then
    if not Json.is_array(t) then return false end
    local n = 0
    for k, e in next, t do -- checked: overload_value
      if not (k is integer) or k < 1 or not fits(e, assert(spec.of)) then return false end
      if k > n then n = k end
    end
    for i = 1, n do
      if rawget(t, i) == nil and not assert(spec.of).optional then return false end
    end
    return true
  end
  if Json.is_array(t) then return false end
  if kind == "union" then
    -- The one arm whose field is there; none or two fit nothing.
    local arms, by = assert(spec.arms), assert(spec.by)
    local found: Shape.Node? = nil
    for i, name in ipairs(by) do
      local held = rawget(t, name)
      if held ~= nil and not rawequal(held, Json.null) then
        if found ~= nil then return false end
        found = arms[i]
      end
    end
    return found ~= nil and fits(v, found)
  end
  if kind == "map" then
    for k, e in next, t do -- checked: overload_value
      if not (k is string) or not fits(e, assert(spec.of)) then return false end
    end
    return true
  end
  for k in next, t do -- checked: overload_value
    if not (k is string) or assert(spec.fields)[k] == nil then return false end
  end
  for _, name in ipairs(names_of(spec)) do
    -- [`names_of`] lists the keys of `spec.fields`.
    local field = assert(assert(spec.fields)[name], "names_of lists only keys of spec.fields")
    if not fits(rawget(t, name), field) then return false end
  end
  return true
end

local function total<T is Some>(r: Recipe, typed: Shape.Typed<T>): boolean, string
  local spec = typed.node
  local value = gen_value(r, spec, 4, false)
  local out, err = Shape.into(value, typed.spec)
  -- The same value gets the same failure on every call.
  local _, again_err = Shape.into(value, typed.spec)
  if tostring(again_err) ~= tostring(err) then
    return false, ("two calls answered %q and %q"):format(tostring(err), tostring(again_err))
  end
  if out == nil then
    if err.message:sub(1, 1) ~= "$" then
      return false, "a failure without a path: " .. tostring(err)
    end
    return true, ""
  end
  if not fits(out, spec) then return false, "the answer is not its shape" end
  local again, err2 = Shape.into(out, typed.spec)
  if again == nil then return false, "the answer does not fit its own shape: " .. tostring(err2) end
  if not same(out, again) then return false, "the answer changed on a second walk" end
  return true, ""
end

local function check_total(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  if byte(r, 3) == 0 then return total(r, PLAIN) end
  return total(r, WIDE)
end

--- A miss as text, to compare two.
local function told(miss: Shape.Miss): string
  local parts: mut {string} = { miss.code, miss.message }
  for _, step in ipairs(miss.steps) do
    parts[#parts + 1] = if step is integer then "#" .. tostring(step) else step end
  end
  return table.concat(parts, "|")
end

--- What `misses` finds agrees with `check`: nothing where the value fits, and else the same miss first, then each
--- where no other is.
local function agrees<T is Some>(r: Recipe, typed: Shape.Typed<T>): boolean, string
  local value = gen_value(r, typed.node, 4, false)
  local misses = typed.spec.misses!(value)
  local fit, miss = typed.spec.check(value)
  if fit then return #misses == 0, "a value that fits has misses" end
  local first = misses[1]
  if first == nil then return false, "a value refused has no miss: " .. told(miss) end
  if told(first) ~= told(miss) then return false, told(first) .. " is not first: " .. told(miss) end
  if #misses > Shape.MOST_MISSES then return false, "more misses than the most" end
  local seen: mut {string: boolean} = {}
  for _, each in ipairs(misses) do
    local place = told({ code = "type", message = "", steps = each.steps })
    if seen[place] == true then return false, "two misses at " .. place end
    seen[place] = true
  end
  return true, ""
end

local function check_misses(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  local strict = byte(r, 2) == 0
  if byte(r, 3) == 0 then return agrees(r, if strict then PLAIN:strict() else PLAIN end) end
  return agrees(r, if strict then WIDE:strict() else WIDE end)
end

--- `value` with each hole of a list, which a null read without a stand-in
--- leaves, written as [`Json.null`], so that it encodes.
local function filled(value: any): any
  if not (value is {any: any}) then return value end -- declared: key_type
  local top = 0
  local listed = true
  for k in pairs(value) do -- checked: any_use
    if k is integer and k > top then top = k elseif not (k is integer) then listed = false end
  end
  local out: mut {any: any} -- declared: key_type
  local marked: {any} = Json.array()
  if Json.is_array(value) then out = marked as {any: any} else out = {} end -- declared: key_type -- checked: cast_refused
  if listed then
    for i = 1, top do
      local v = filled(value[i]) -- checked: any_use
      if v == nil then v = Json.null end -- checked: any_use
      out[i] = v
    end
  else
    for k, v in pairs(value) do -- checked: any_use
      out[k] = filled(v)
    end
  end
  return out
end

--- A value that fits, encoded and decoded, with nulls kept or not:
--- the decoded value still fits, its result is its shape, and the result
--- re-encodes and reads back as itself.
local function through_json<T is Some>(r: Recipe, typed: Shape.Typed<T>): boolean, string
  local spec = typed.node
  local value = gen_value(r, spec, 4, true)
  local text, eerr = Json.encode_any(value)
  if text == nil then return false, "a strict value did not encode: " .. tostring(eerr) end
  local opts: Json.DecodeOptions = {}
  if byte(r, 2) == 0 then opts.null_value = Json.null end
  local decoded, derr = Json.decode(text, opts)
  if derr ~= nil then return false, "its text did not decode: " .. tostring(derr) end
  local out, err = Shape.into(decoded, typed.spec)
  if out == nil then return false, ("%s no longer fits: %s"):format(text, err) end
  if not fits(out, spec) then return false, text .. ": the answer is not its shape" end
  local again_text, aerr = Json.encode_any(filled(out))
  if again_text == nil then
    return false, text .. ": the answer did not encode: " .. tostring(aerr)
  end
  -- Read back as it was first read: under `any` the result keeps
  -- [`Json.null`], which only the same `null_value` reads back as itself.
  local got1, why1 = Json.decode(again_text, opts)
  assert(got1 ~= nil, tostring(why1))
  local again, err2 = Shape.into(got1, typed.spec)
  if again == nil then return false, again_text .. " does not fit: " .. tostring(err2) end
  if not same(out, again) then return false, again_text .. " read back as another answer" end
  return true, ""
end

local function check_json(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  if byte(r, 3) == 0 then return through_json(r, PLAIN) end
  return through_json(r, WIDE)
end

--- A strict record given a value that fits it but for one key it does
--- not name -- a string or an integer, whatever its value, [`Json.null`]
--- included -- refuses it, and names that key.
local function strictly<T is Some>(r: Recipe, typed: Shape.Typed<T>): boolean, string
  local strict = typed:strict()
  local spec = strict.node
  local value = gen_value(r, spec, 4, true) as {any: any} -- declared: key_type -- checked: cast_refused
  local fields = assert(spec.fields)
  local extra: any
  local want: string?
  if byte(r, 2) == 0 then
    extra = byte(r, 4) - 1 -- checked: any_use
    want = ("$: want record, got the integer key %d"):format(extra as integer) -- checked: cast_refused
  else
    local k = key(r)
    if fields[k] ~= nil then k = "not a field" end
    extra = k -- checked: any_use
  end
  value[extra] = STRAYS[byte(r, #STRAYS) + 1]
  local out, err = Shape.into(value, strict.spec)
  if out ~= nil then return false, "a strict record admitted an unknown key" end
  if want ~= nil then
    if tostring(err) ~= want then
      return false, ("wanted %q, got %q"):format(want, tostring(err))
    end
  elseif tostring(err):sub(-13) ~= ": unknown key" or tostring(err):find("^%$[%.%[]") == nil then
    return false, "an unknown key reported as " .. tostring(err)
  end
  return true, ""
end

local function check_strict(input: string): boolean, string
  local r: Recipe = { bytes = input, at = 0 }
  if byte(r, 2) == 0 then return strictly(r, PLAIN) end
  return strictly(r, WIDE)
end

local function fuzz_into_is_total_and_its_answer_fits_its_shape(): Fuzz.Target
  return Fuzz.target({
    name = "shape into total",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 200) end,
    check = check_total,
  })
end

local function fuzz_misses_agree_with_the_check(): Fuzz.Target
  return Fuzz.target({
    name = "shape misses",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 200) end,
    check = check_misses,
  })
end

local function fuzz_a_fitting_value_survives_json(): Fuzz.Target
  return Fuzz.target({
    name = "shape through json",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 200) end,
    check = check_json,
  })
end

local function fuzz_a_strict_record_refuses_an_unknown_key(): Fuzz.Target
  return Fuzz.target({
    name = "shape strict record",
    gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 200) end,
    check = check_strict,
  })
end
