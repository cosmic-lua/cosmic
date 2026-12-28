--- JSON Schema (draft 2020-12) validation for [`Json.Value`]. [`JsonSchema.compile`] compiles a schema once and
--- returns a [`JsonSchema.Schema`] that checks whether the schema allows a value and reports where it does not.
---
---     local Json = require("cosmic.json")
---     local JsonSchema = require("cosmic.jsonschema")
---
---     local schema = assert(JsonSchema.compile(Json.decode_object(
---       '{"type":"object","properties":{"n":{"type":"integer","minimum":0}},"required":["n"]}')!))
---     assert(schema:check({ n = 2 }))
---     local ok, why = schema:check({ n = -1 })
---     print(ok, why!.path, why!.message) -- nil  /n  -1 is less than the minimum, 0
---     local id = assert(JsonSchema.compile({ type = "string", pattern = "^t\\d+$" }))
---     assert(id:check("t7") and not id:check("x7"))
---
--- A schema may contain only the keywords this module enforces, so any accepted value satisfies the schema. Supported
--- assertion keywords: `type`, `enum`, `const`; `properties`, `required`, `additionalProperties`,
--- `patternProperties`, `propertyNames`, `minProperties`, `maxProperties`, `dependentRequired`; `items`,
--- `prefixItems`, `minItems`, `maxItems`, `uniqueItems`, `contains`, `minContains`, `maxContains`; `minLength`,
--- `maxLength`, `pattern`; `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`; `allOf`,
--- `anyOf`, `oneOf`, `not`, `if`, `then`, `else`; and `$ref`.
---
--- `$ref` may target the schema root (`#`), a `$defs` entry (`#/$defs/name`), a `definitions` entry
--- (`#/definitions/name`, the older name for `$defs`), or an `$anchor` on the root or one of those definitions
--- (`#name`). `$defs` and `definitions` are kept separate, and `~` or `/` in a name is escaped as in
--- [`Json.pointer_token`]. A `$ref` to any other target or anchor is refused.
---
--- `true` and `false` are also schemas. Annotation keywords are accepted and assert nothing: `$schema`, `$id` (at the
--- root only), `$comment`, `title`, `description`, `default`, `examples`, `deprecated`, `readOnly`, `writeOnly`,
--- `format` (an annotation in 2020-12), `contentMediaType`, `contentEncoding`, and any keyword starting with `x-`.
--- Any other keyword is refused.
---
--- `pattern` and the keys of `patternProperties` are ECMAScript regular expressions, matched anywhere in the string
--- unless anchored. Each compiles to an equivalent [`cosmic.regex`] pattern: `.` stops at the four ECMAScript line
--- ends, `\s` and `\S` match ECMAScript Unicode white space (not ASCII), and `\uHHHH` and `\u{H...}` match code
--- points. Strings are matched one code point at a time (as with ECMAScript's `u` flag), so `.` matches one emoji and
--- an escape of half a UTF-16 pair is refused. Features that behave differently or need backtracking are refused at
--- compile time instead of being read another way: backreferences, lookaround, `\cX`, `\p{...}`, escapes ECMAScript
--- does not define (`\A`, `\z`), `(?` other than `(?:` and `(?<name>`, and `[:` in a class.
---
--- Compile also refuses a `$ref` to a missing `$defs` entry, `definitions` entry, or `$anchor`. It refuses an
--- `$anchor` that is not a valid name (a letter or `_`, followed by letters, digits, `-`, `.`, and `_`), and any name
--- anchored twice anywhere in the schema by `$anchor` or `$dynamicAnchor`, including in data (a `default`) and in a
--- schema under a property named for a keyword.
---
--- [`JsonSchema.of`] writes the schema of a record from its declaration, for arguments a program reads as that
--- record.
---
--- A failure's `path` is the JSON Pointer of the value that broke the schema ("" for the whole value, "/n" above),
--- and its message says what is wrong and which keyword says so. A value nested past 64 levels, or a `$ref` that
--- leads back to itself without reading into the value, fails instead of recursing forever. A check also fails past
--- 200000 steps, which bounds schemas whose `anyOf` or `$ref` branch on each other. Comparing two values (as in
--- `uniqueItems`) counts as one step, and numbers with many digits take extra steps each time they are compared or
--- divided. Either limit fails the whole check: a subschema under `not`, `if`, `oneOf`, or `contains` that hits a
--- limit is not treated as a non-match. Only a matching branch of an `anyOf` recovers from another branch nesting too
--- deep. A schema with more than 10000 parts is refused.
---
--- Values are checked as they exist in Lua. A JSON `null` is present only when decoded with `null_value = Json.null`.
--- Without that option, a `null` member is absent and is checked as absent, matching what the code sees.
--- @public
--- @computes

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Regex = require("cosmic.regex")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")

local record JsonSchema
  --- A compiled schema: [`JsonSchema.compile`]'s result.
  interface Schema
    --- Returns true if the schema allows `value`. Otherwise returns nil and a failure for the first violation, with
    --- the value's JSON Pointer in `path`.
    check: function(Schema, value: Json.Value): (true) | (nil, Failure)
  end
end

--- How deep a value, or a chain of `$ref`, is followed.
local MAX_DEPTH <const> = 64

--- Maximum steps in one check (visiting a schema, comparing two values, or extra steps for numbers with many digits).
--- Bounds schemas whose `anyOf` or `$ref` branch on each other so checks do not take exponential time.
local MAX_STEPS <const> = 200000

--- The most schemas one compile reads.
local MAX_NODES <const> = 10000

--- Annotation keywords for readers; they assert nothing.
local ANNOTATIONS <const>: {string: boolean} = {
  ["$schema"] = true, ["$comment"] = true, ["$defs"] = true,
  definitions = true, title = true, description = true, default = true, examples = true, deprecated = true,
  readOnly = true, writeOnly = true, format = true, contentMediaType = true, contentEncoding = true,
}

--- The names `type` takes.
local TYPES <const>: {string: boolean} = {
  null = true, boolean = true, object = true, array = true, number = true, integer = true, string = true,
}

--- One member of `patternProperties`: the names its pattern matches are checked by its schema.
local record PatternProperty
  pattern: Regex.Pattern
  node: Node
end

--- One schema, compiled: a `true` or `false`, or the keywords of an object.
local record Node
  --- For `true` and `false` schemas: whether every value matches.
  mut always?: boolean
  mut types?: {string: boolean}
  mut type_text?: string
  mut enum?: {Json.Value}
  mut const?: Json.Value
  mut has_const: boolean
  mut properties?: {string: Node}
  --- The names of `properties`, sorted.
  mut property_order?: {string}
  mut required?: {string}
  mut additional?: Node
  mut property_names?: Node
  mut min_properties?: integer
  mut max_properties?: integer
  mut dependent_required?: {string: {string}}
  mut items?: Node
  mut prefix_items?: {Node}
  mut min_items?: integer
  mut max_items?: integer
  mut unique_items: boolean
  mut contains?: Node
  mut min_contains?: integer
  mut max_contains?: integer
  mut min_length?: integer
  mut max_length?: integer
  mut pattern?: Regex.Pattern
  mut pattern_text?: string
  mut pattern_properties?: {PatternProperty}
  mut minimum?: number | Json.Number
  mut maximum?: number | Json.Number
  mut exclusive_minimum?: number | Json.Number
  mut exclusive_maximum?: number | Json.Number
  mut multiple_of?: number
  mut all_of?: {Node}
  mut any_of?: {Node}
  mut one_of?: {Node}
  mut negated?: Node
  mut if_node?: Node
  mut then_node?: Node
  mut else_node?: Node
  --- Whether any keyword read by [`S.combined`] is present.
  mut combines: boolean
  --- The JSON Pointer of the definition a `$ref` names (`/$defs/<name>` or `/definitions/<name>`, "" for the
  --- root), resolved as the check reads it.
  mut ref?: string
end

--- Shared empty defaults used when a node lacks a keyword.
local NO_NAMES <const>: {string} = {}
local NO_NEEDS <const>: {string: {string}} = {}
local NO_PROPERTIES <const>: {string: Node} = {}
local NO_PATTERNS <const>: {PatternProperty} = {}
local NO_NODES <const>: {Node} = {}

--- What a compile is building: the definitions a `$ref` may name, each by its JSON Pointer.
local record Build
  defs: {string: Json.Value}
  --- Maps each `$anchor` on the root or a definition to its JSON Pointer ("" for the root).
  anchors: {string: string}
  compiled: mut {string: Node}
  mut root?: Node
  --- The schemas read so far.
  mut nodes: integer
  --- The path of steps from the root value to the current nested value: a member name or a 1-based item index. A
  --- check at depth `at` reads the first `at` entries. Entries past `at` are left over from an earlier check.
  mut place: mut {integer: string | integer}
  --- Cached JSON Pointers for the first `i` steps of `place`, valid up to `spelled`. Each pointer is formatted once
  --- per place because failing branches of `anyOf` reuse it and names may be long.
  mut pointers: mut {integer: string}
  mut spelled: integer
  --- The steps taken by the current check.
  mut steps: integer
  --- The failure recorded when the current check exceeds [`MAX_DEPTH`].
  mut too_deep?: Failure
end

--- Returns whether the RFC 8259 number `text` is a whole number. After dropping trailing zeros, its digits must end
--- at or left of the decimal point after applying the exponent.
local function names_an_integer(text: string): boolean
  local whole, fraction, exponent = text:match("^%-?(%d+)%.?(%d*)[eE]?([+-]?%d*)$")
  if whole == nil or fraction == nil or exponent == nil then return false end
  local digits = (whole .. fraction):gsub("^0+", "")
  local trimmed = digits:match("^.*[^0]") or ""
  if trimmed == "" then return true end
  -- An exponent past 2^53 exceeds any digit count. Clamping it prevents the sum below from wrapping.
  local shift = math.tointeger(tonumber(if exponent ~= "" then exponent else "0" end))
  if shift == nil or shift > 2 ^ 53 or shift < -(2 ^ 53) then
    shift = if exponent:sub(1, 1) == "-" then -(1 << 53) else 1 << 53 end
  end
  return shift - #fraction + (#digits - #trimmed) >= 0
end

--- Returns `v` if it is a Lua number or a [`Json.Number`], or nil otherwise.
local function numeric(v: Json.Value): (number | Json.Number)?
  if v is number then return v end
  return Json.as_number(v)
end

--- Returns the JSON type of `v` ("null", "boolean", "number", "integer" for whole numbers, "string", "array", or
--- "object"), plus `v` as an array or object when applicable. A [`Json.Number`] is an integer when its text
--- represents a whole number regardless of decimal point or exponent: `1.0` and `1e400` are integers, and `1.5` is
--- not.
local function read(v: Json.Value): string, {Json.Value}?, {string: Json.Value}?
  if v is string then return "string", nil, nil end
  if v is boolean then return "boolean", nil, nil end
  if v is number then
    if math.type(v) == "integer" or (v > -(2 ^ 63) and v < 2 ^ 63 and v == math.floor(v)) then
      return "integer", nil, nil
    end
    return "number", nil, nil
  end
  local members = Json.object_of(v)
  if members ~= nil then return "object", nil, members end
  local items = Json.array_of(v)
  if items ~= nil then return "array", items, nil end
  if rawequal(v, Json.null) then return "null", nil, nil end
  local big = Json.as_number(v)
  if big ~= nil then
    return if names_an_integer(tostring(big)) then "integer" else "number" end, nil, nil
  end
  return "object", nil, nil
end

--- Returns the extra step cost of reading or comparing `v` beyond the base step: one step per 64 digits of a long
--- number, since all digits are read.
local function digits_cost(v: Json.Value): integer
  local big = Json.as_number(v)
  if big == nil then return 0 end
  return #tostring(big) // 64
end

--- Returns the JSON type of `v`, as [`read`] classifies it.
local function kind_of(v: Json.Value): string
  local kind = read(v)
  return kind
end

local token <const> = Json.pointer_token

local function fail(path: string, message: string): Failure
  return Failure.new(message, path)
end

--- Returns a failure for the value reached by the first `at` steps of `build`.
local function refuse(build: Build, at: integer, message: string): Failure
  for i = build.spelled + 1, at do
    local step = assert(build.place[i])
    build.pointers[i] = (build.pointers[i - 1] or "") .. "/" ..
      (if step is integer then tostring(step - 1) else token(step) end)
    build.spelled = i
  end
  return fail(build.pointers[at] or "", message)
end

--- Sets the next step after `at` in `build.place` to `step` and invalidates cached pointers past `at`.
local function enter(build: Build, at: integer, step: string | integer)
  build.place[at + 1] = step
  if build.spelled > at then build.spelled = at end
end

--- Holds mutually recursive functions on a record, as required by the Teal checker.
local record S
end

--- Returns whether `a` is less than `b`, adding step cost when either has many digits. Two Lua numbers use Lua's
--- exact comparison.
local function below(build: Build, a: number | Json.Number, b: number | Json.Number): boolean
  if a is number and b is number then return a < b end
  build.steps = build.steps + digits_cost(a) + digits_cost(b)
  return Json.compare_numbers(a, b) == -1
end

--- Returns whether `a` and `b` are equal JSON values: numbers by value, arrays by order, and objects by members.
function S.equal(build: Build, a: Json.Value, b: Json.Value, depth: integer): boolean
  build.steps = build.steps + 1 + digits_cost(a) + digits_cost(b)
  if depth > MAX_DEPTH then return false end
  local ka, a_items, a_members = read(a)
  local kb, b_items, b_members = read(b)
  if (ka == "integer" or ka == "number") and (kb == "integer" or kb == "number") then
    if a is number and b is number then return a == b end
    return Json.compare_numbers(numeric(a)!, numeric(b)!) == 0
  end
  if ka ~= kb then return false end
  if ka == "array" then
    local xs, ys = assert(a_items), assert(b_items)
    if #xs ~= #ys then return false end
    for i, v in ipairs(xs) do
      local w = ys[i]
      if w == nil or not S.equal(build, v, w, depth + 1) then return false end
    end
    return true
  elseif ka == "object" then
    local xs, ys = assert(a_members), assert(b_members)
    for k, v in pairs(xs) do
      local w = ys[k]
      if w == nil or not S.equal(build, v, w, depth + 1) then return false end
    end
    for k in pairs(ys) do
      if xs[k] == nil then return false end
    end
    return true
  end
  return rawequal(a, b) or a == b
end

--- Returns `value` as a whole number of at least 0 for the keyword `name`, or nil and a failure.
local function count_of(value: Json.Value, name: string, at: string): (integer) | (nil, Failure)
  if value is number then
    local n = math.tointeger(value)
    if n ~= nil and n >= 0 then return n end
  end
  return nil, fail(at, name .. " must be a whole number of at least 0")
end

--- Compiles an array of schemas for keyword `name`, or returns nil and a failure.
function S.list(build: Build, value: Json.Value, name: string, at: string, depth: integer): ({Node}) | (nil, Failure)
  local listed = Json.array_of(value)
  if listed == nil then return nil, fail(at, name .. " must be an array of schemas") end
  local out: mut {Node} = {}
  for i, each in ipairs(listed) do
    local node, why = S.compile(build, each, at .. "/" .. tostring(i - 1), depth + 1)
    if node == nil then return nil, why end
    out[#out + 1] = node
  end
  if #out == 0 then return nil, fail(at, name .. " must hold at least one schema") end
  return out
end

--- ECMAScript whitespace characters matched by `\s`, formatted as character class members.
local SPACE <const> = "\\t\\n\\v\\f\\r \\x{a0}\\x{1680}\\x{2000}-\\x{200a}\\x{2028}\\x{2029}\\x{202f}\\x{205f}\\x{3000}\\x{feff}"

--- The escapes that mean the same in both: a character class or an anchor (`\b` only outside a class).
local SAME <const>: {string: boolean} = { d = true, D = true, w = true, W = true, n = true, t = true, r = true,
  f = true, v = true }

--- Translates the ECMAScript regular expression `source` to an equivalent [`cosmic.regex`] pattern, or returns nil
--- and a reason.
local function ecmascript(source: string): string?, string
  local out: mut {string} = {}
  local i, n = 1, #source
  local in_class = false
  -- True when the previous class member is a shorthand set (`\d`, `\w`, `\s`, etc.). A `-` after it is a literal in
  -- ECMAScript, but starts a range from the set's last character in cosmic.regex.
  local after_set = false
  -- Index of the first member in the open character class, past `[` and any `^`. A `-` there is a literal, not a
  -- range.
  local class_first = 0
  while i <= n do
    local c = source:sub(i, i)
    local was_set = after_set
    after_set = false
    if c == "\\" then
      local e = source:sub(i + 1, i + 1)
      if e == "" then return nil, "it ends in a lone \\" end
      local step = 2
      if in_class and e:match("^[dDwWs]$") ~= nil then
        after_set = true
        -- A `-` after an odd run of backslashes is a literal. After an even run, the backslashes pair up and `-`
        -- starts a range.
        local slashes = 0
        while i - 2 - slashes >= 1 and source:sub(i - 2 - slashes, i - 2 - slashes) == "\\" do
          slashes = slashes + 1
        end
        if source:sub(i - 1, i - 1) == "-" and i - 1 ~= class_first and slashes % 2 == 0 then
          return nil, "a range to \\" .. e .. " has a different meaning in cosmic.regex"
        end
      end
      if SAME[e] == true then
        out[#out + 1] = "\\" .. e
      elseif e == "b" or e == "B" then
        if in_class then
          if e == "B" then return nil, "\\B in a class is not a valid ECMAScript escape" end
          out[#out + 1] = "\\x{8}"
        else
          out[#out + 1] = "\\" .. e
        end
      elseif e == "s" then
        out[#out + 1] = if in_class then SPACE else "[" .. SPACE .. "]" end
      elseif e == "S" then
        if in_class then return nil, "\\S in a class is not supported" end
        out[#out + 1] = "[^" .. SPACE .. "]"
      elseif e == "0" then
        if source:sub(i + 2, i + 2):match("%d") ~= nil then
          return nil, "an octal escape is refused"
        end
        out[#out + 1] = "\\x{0}"
      elseif e:match("%d") ~= nil then
        return nil, "a backreference (\\" .. e .. ") needs backtracking"
      elseif e == "x" then
        local hex = source:sub(i + 2, i + 3)
        if hex:match("^%x%x$") == nil then return nil, "\\x takes two hex digits" end
        out[#out + 1] = "\\x{" .. hex .. "}"
        step = 4
      elseif e == "u" then
        local braced = source:match("^{(%x+)}", i + 2)
        local four = source:match("^(%x%x%x%x)", i + 2)
        local code = tonumber(braced or four or "", 16)
        if code ~= nil and code >= 0xD800 and code <= 0xDFFF then
          return nil, "\\u" .. (braced or four or "") .. " is half a UTF-16 pair; write the character as \\u{hex}"
        end
        if braced ~= nil then
          out[#out + 1] = "\\x{" .. braced .. "}"
          step = 2 + #braced + 2
        elseif four ~= nil then
          out[#out + 1] = "\\x{" .. four .. "}"
          step = 6
        else
          return nil, "\\u takes four hex digits or {hex}"
        end
      elseif e:match("[%^%$%.%*%+%?%(%)%[%]{}|/\\%-]") ~= nil then
        out[#out + 1] = "\\" .. e
      else
        return nil, "\\" .. e .. " is not an escape with the same meaning in ECMAScript and cosmic.regex"
      end
      i = i + step
    elseif in_class then
      if c == "-" and was_set and source:sub(i + 1, i + 1) ~= "]" then
        return nil, "a range from a set such as \\s has a different meaning in cosmic.regex"
      end
      if c == "[" and source:sub(i + 1, i + 1) == ":" then
        return nil, "[: in a class reads as a POSIX class"
      end
      if c == "]" then in_class = false end
      out[#out + 1] = c
      i = i + 1
    elseif c == "[" then
      in_class = true
      out[#out + 1] = c
      -- A ] first in the class, or after ^, is a member in cosmic.regex but ends an empty class in ECMAScript.
      local after = source:sub(i + 1, i + 1)
      if after == "^" then
        out[#out + 1] = "^"
        i = i + 1
        after = source:sub(i + 1, i + 1)
      end
      if after == "]" then
        return nil, "an empty class ([] or [^]) has a different meaning in cosmic.regex"
      end
      i = i + 1
      class_first = i
    elseif c == "." then
      out[#out + 1] = "[^\\n\\r\\x{2028}\\x{2029}]"
      i = i + 1
    elseif c == "(" and source:sub(i + 1, i + 1) == "?" then
      local rest = source:sub(i + 2, i + 3)
      if rest:sub(1, 1) == ":" then
        out[#out + 1] = "(?:"
        i = i + 3
      elseif rest:sub(1, 1) == "<" and rest:sub(2, 2) ~= "=" and rest:sub(2, 2) ~= "!" then
        out[#out + 1] = "(?<"
        i = i + 3
      else
        return nil, "(?" .. rest:sub(1, 1) .. " is lookaround or a flag, which is not supported"
      end
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  if in_class then return nil, "a class is not closed" end
  return table.concat(out), ""
end

--- Compiles the ECMAScript regular expression `source`, or returns nil and a failure at `at`.
local function regex_of(source: string, at: string, key: string): (Regex.Pattern) | (nil, Failure)
  local translated, why = ecmascript(source)
  if translated == nil then
    return nil, fail(at, key .. " " .. Json.quote(source) .. ": " .. why)
  end
  local pattern, bad = Regex.compile(translated)
  if pattern == nil then
    return nil, fail(at, key .. " " .. Json.quote(source) .. ": " .. tostring(bad))
  end
  return pattern
end

--- Reads keyword `key` of `o` into `node`, returning nil or a failure.
function S.keyword(build: Build, node: Node, o: {string: Json.Value}, key: string, value: Json.Value, at: string,
                   depth: integer): Failure?
  local here = at .. "/" .. token(key)
  local function sub(): (Node) | (nil, Failure)
    return S.compile(build, value, here, depth + 1)
  end
  if ANNOTATIONS[key] == true or key:sub(1, 2) == "x-" then
    return nil
  elseif key == "$anchor" then
    if not value is string or value:find("^[%a_][%w%-%._]*$") == nil then
      return fail(here, "$anchor must be a name: a letter or _, then letters, digits, -, . and _")
    end
    return nil
  elseif key == "$id" then
    -- A nested $id changes the base that $ref resolves against, which this checker does not support.
    if at ~= "" then
      return fail(here, "$id is allowed only at the schema's root, not in one of its parts")
    end
    return nil
  elseif key == "type" then
    local names: mut {string} = {}
    if value is string then
      names[1] = value
    elseif Json.array_of(value) ~= nil then
      for _, v in ipairs(assert(Json.array_of(value))) do
        if not v is string then return fail(here, "type must be a name or an array of names") end
        names[#names + 1] = v
      end
    else
      return fail(here, "type must be a name or an array of names")
    end
    local types: mut {string: boolean} = {}
    for _, name in ipairs(names) do
      if TYPES[name] ~= true then return fail(here, Json.quote(name) .. " is not a type") end
      types[name] = true
    end
    node.types, node.type_text = types, table.concat(names, " or ")
  elseif key == "enum" then
    local listed = Json.array_of(value)
    if listed == nil then return fail(here, "enum must be an array") end
    node.enum = listed
  elseif key == "const" then
    node.const, node.has_const = value, true
  elseif key == "properties" then
    local members = Json.object_of(value)
    if members == nil then return fail(here, "properties must be an object of schemas") end
    local order: mut {string} = {}
    for name in pairs(members) do
      order[#order + 1] = name
    end
    table.sort(order)
    local props: mut {string: Node} = {}
    for _, name in ipairs(order) do
      local n, why = S.compile(build, members[name]!, here .. "/" .. token(name), depth + 1)
      if n == nil then return why end
      props[name] = n
    end
    node.properties, node.property_order = props, order
  elseif key == "required" or key == "dependentRequired" then
    local function names_of(v: Json.Value, at_: string): ({string}) | (nil, Failure)
      local listed = Json.array_of(v)
      if listed == nil then return nil, fail(at_, key .. " must list names") end
      local out: mut {string} = {}
      for _, n in ipairs(listed) do
        if not n is string then return nil, fail(at_, key .. " must list names") end
        out[#out + 1] = n
      end
      return out
    end
    if key == "required" then
      local names, why = names_of(value, here)
      if names == nil then return why end
      node.required = names
    else
      local members = Json.object_of(value)
      if members == nil then return fail(here, "dependentRequired must be an object") end
      local deps: mut {string: {string}} = {}
      for name, each in pairs(members) do
        local names, why = names_of(each, here .. "/" .. token(name))
        if names == nil then return why end
        deps[name] = names
      end
      node.dependent_required = deps
    end
  elseif key == "additionalProperties" or key == "propertyNames" or key == "items" or key == "contains" or
      key == "not" or key == "if" or key == "then" or key == "else" then
    local n, why = sub()
    if n == nil then return why end
    if key == "additionalProperties" then
      node.additional = n
    elseif key == "propertyNames" then
      node.property_names = n
    elseif key == "items" then
      node.items = n
    elseif key == "contains" then
      node.contains = n
    elseif key == "not" then
      node.negated = n
    elseif key == "if" then
      node.if_node = n
    elseif key == "then" then
      node.then_node = n
    else
      node.else_node = n
    end
  elseif key == "prefixItems" or key == "allOf" or key == "anyOf" or key == "oneOf" then
    local list, why = S.list(build, value, key, here, depth)
    if list == nil then return why end
    if key == "prefixItems" then
      node.prefix_items = list
    elseif key == "allOf" then
      node.all_of = list
    elseif key == "anyOf" then
      node.any_of = list
    else
      node.one_of = list
    end
  elseif key == "minProperties" or key == "maxProperties" or key == "minItems" or key == "maxItems" or
      key == "minContains" or key == "maxContains" or key == "minLength" or key == "maxLength" then
    local n, why = count_of(value, key, here)
    if n == nil then return why end
    if key == "minProperties" then
      node.min_properties = n
    elseif key == "maxProperties" then
      node.max_properties = n
    elseif key == "minItems" then
      node.min_items = n
    elseif key == "maxItems" then
      node.max_items = n
    elseif key == "minContains" then
      node.min_contains = n
    elseif key == "maxContains" then
      node.max_contains = n
    elseif key == "minLength" then
      node.min_length = n
    else
      node.max_length = n
    end
  elseif key == "multipleOf" then
    if not value is number then
      return fail(here, "multipleOf must be a number of no more than 64 bits")
    end
    if value <= 0 then return fail(here, "multipleOf must be above 0") end
    node.multiple_of = value
  elseif key == "minimum" or key == "maximum" or key == "exclusiveMinimum" or key == "exclusiveMaximum" then
    local n = numeric(value)
    if n == nil then return fail(here, key .. " must be a number") end
    if key == "minimum" then
      node.minimum = n
    elseif key == "maximum" then
      node.maximum = n
    elseif key == "exclusiveMinimum" then
      node.exclusive_minimum = n
    else
      node.exclusive_maximum = n
    end
  elseif key == "pattern" then
    if not value is string then return fail(here, "pattern must be a string") end
    local pattern, why = regex_of(value, here, "pattern")
    if pattern == nil then return why end
    node.pattern, node.pattern_text = pattern, value
  elseif key == "patternProperties" then
    local members = Json.object_of(value)
    if members == nil then return fail(here, "patternProperties must be an object of schemas") end
    -- Sort by pattern source so failures do not change from run to run.
    local sources: mut {string} = {}
    for source in pairs(members) do
      sources[#sources + 1] = source
    end
    table.sort(sources)
    local by: mut {PatternProperty} = {}
    for _, source in ipairs(sources) do
      local at_ = here .. "/" .. token(source)
      local pattern, why = regex_of(source, at_, "patternProperties")
      if pattern == nil then return why end
      local n, bad = S.compile(build, members[source]!, at_, depth + 1)
      if n == nil then return bad end
      by[#by + 1] = { pattern = pattern, node = n }
    end
    node.pattern_properties = by
  elseif key == "uniqueItems" then
    if not value is boolean then return fail(here, "uniqueItems must be true or false") end
    node.unique_items = value
  elseif key == "$ref" then
    if not value is string then return fail(here, "$ref must be a string") end
    local name: string?
    local anchor = value:match("^#([%a_][%w%-%._]*)$")
    if value == "#" then
      name = ""
    elseif anchor ~= nil then
      name = build.anchors[anchor]
      if name == nil then
        return fail(here, "$ref " .. Json.quote(value) .. " names no $anchor of the schema's root or of one of " ..
            "its definitions: only those are followed")
      end
    else
      local under, escaped = value:match("^#/(%$defs)/([^/]+)$")
      if under == nil then under, escaped = value:match("^#/(definitions)/([^/]+)$") end
      if under ~= nil and escaped ~= nil then
        name = "/" .. under .. "/" .. escaped
      end
    end
    if name == nil then
      return fail(here, "$ref " .. Json.quote(value) .. " is not #, #/$defs/<name>, " ..
          "#/definitions/<name> or #<anchor>: only a schema's own definitions are followed")
    end
    if name ~= "" and build.defs[name] == nil then
      return fail(here, "$ref " .. Json.quote(value) .. " refers to a definition the schema does not have")
    end
    node.ref = name
  else
    return fail(here, "the keyword " .. Json.quote(key) .. " is not supported by this checker, so a value the checker " ..
        "allows could be rejected by the schema")
  end
  local _ = o
  return nil
end

--- Compiles `value` as the schema at `at`, or returns nil and a failure.
function S.compile(build: Build, value: Json.Value, at: string, depth: integer): (Node) | (nil, Failure)
  if depth > MAX_DEPTH then return nil, fail(at, "the schema is nested past 64 levels") end
  build.nodes = build.nodes + 1
  if build.nodes > MAX_NODES then
    return nil, fail(at, "the schema holds more than " .. String.counted(MAX_NODES, "schema"))
  end
  if value is boolean then
    return { always = value, has_const = false, unique_items = false, combines = false }
  end
  local members = if kind_of(value) == "object" then Json.object_of(value) else nil end
  if members == nil then return nil, fail(at, "a schema must be an object, true or false") end
  local node: Node = { has_const = false, unique_items = false, combines = false }
  local keys: mut {string} = {}
  for k in pairs(members) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local member = members[k]
    assert(member ~= nil)
    local why = S.keyword(build, node, members, k, member, at, depth)
    if why ~= nil then return nil, why end
  end
  node.combines = node.all_of ~= nil or node.any_of ~= nil or node.one_of ~= nil or node.negated ~= nil or node.if_node ~= nil
  return node
end

--- Returns the compiled node for `$ref` target `name`, compiling it once.
local function resolved(build: Build, name: string): Node
  if name == "" then return assert(build.root) end
  local done = build.compiled[name]
  if done ~= nil then return done end
  local def = build.defs[name]
  assert(def ~= nil)
  local node = assert(S.compile(build, def, name, 1))
  build.compiled[name] = node
  return node
end

--- Returns whether the whole number in `text` (with an exponent, a point, or neither) is a multiple of `m`, where `m`
--- is above 0.
local function whole_multiple(text: string, m: integer): boolean
  local whole, fraction, exponent = text:match("^%-?(%d+)%.?(%d*)[eE]?([+-]?%d*)$")
  local digits = assert(whole) .. assert(fraction)
  -- The number is `digits` times ten to the power of `zeros`. If `zeros` is below 0, `digits` loses that many
  -- trailing zeros because the number is whole. An exponent past 2^53 exceeds any digit count and is clamped there so
  -- the difference fits.
  local zeros = math.max(math.min(tonumber(exponent) or 0, 1 << 53), -(1 << 53)) - #assert(fraction)
  if zeros < 0 then
    digits = digits:sub(1, math.tointeger(math.max(#digits + zeros, 0)))
  end
  -- Ten to the power of `zeros` cancels that many factors of two and five from `m`. Whatever remains must divide the
  -- digits.
  for _, prime in ipairs({ 2, 5 }) do
    local left = zeros
    while left > 0 and m % prime == 0 do
      m = m // prime
      left = left - 1
    end
  end
  -- Long division keeping every intermediate sum below `m`. Since `m` can be near 2^63, `plus` avoids overflowing it.
  local rest = 0
  local function plus(a: integer, b: integer): integer
    return if a < m - b then a + b else a - (m - b) end
  end
  for i = 1, #digits do
    local twice = plus(rest, rest)
    local five = plus(plus(twice, twice), rest)
    rest = plus(plus(five, five), (String.byte_at(digits, i) - 48) % m)
  end
  return rest == 0
end

--- Returns whether `v` is a multiple of `m`. The check is exact for integers and for a [`Json.Number`] with a whole
--- `m`. Otherwise it checks within quotient rounding tolerance, so 0.3 is a multiple of 0.1 while 1e-10 is not a
--- multiple of 1. A quotient of 2^53 or more has no exact whole part to test and returns false.
local function multiple(build: Build, v: number | Json.Number, m: number): boolean
  local mi = math.tointeger(m)
  local n: number
  if v is number then
    local vi = math.tointeger(v)
    if vi ~= nil and mi ~= nil then return vi % mi == 0 end
    n = v
  else
    local text = tostring(v)
    if mi ~= nil then
      -- Charge steps for reading every digit, preventing a long number from being re-scanned cheaply across many
      -- branches.
      build.steps = build.steps + #text // 16
      return names_an_integer(text) and whole_multiple(text, mi)
    end
    n = assert(tonumber(text), "a JSON number is one to Lua")
  end
  local q = n / m
  if q ~= q or math.abs(q) >= 2 ^ 53 then return false end
  local whole = math.floor(q + 0.5)
  return math.abs(q - whole) <= math.max(math.abs(q), 1) * 1e-12 and (whole ~= 0 or n == 0)
end

--- Returns the failure for a check that exceeds [`MAX_STEPS`].
local function too_long(build: Build, at: integer): Failure
  return refuse(build, at, "the check took more than " .. String.counted(MAX_STEPS, "step") ..
      ": the schema and the value are too large together, as where anyOf, oneOf or $ref branch on each other")
end

--- Returns the failure if the check exceeded its depth or step limit, or nil. A cut-short check has not judged the
--- value and must not be treated as a mismatch, or `not` would accept what it should refuse. Every keyword that
--- inspects a subschema's failure checks here first.
local function cut_short(build: Build, at: integer): Failure?
  if build.too_deep ~= nil then return build.too_deep end
  if build.steps > MAX_STEPS then return too_long(build, at) end
  return nil
end

--- Returns whether `v` is nested at most [`MAX_DEPTH`] levels deep.
local function shallow(v: Json.Value, depth: integer): boolean
  local _, items, members = read(v)
  if depth == MAX_DEPTH then
    -- A scalar is a level too, and the loops below skip scalars.
    return (items == nil or items[1] == nil) and (members == nil or next(members) == nil)
  end
  if items ~= nil then
    for _, each in ipairs(items) do
      if not (each is string or each is number or each is boolean) and not shallow(each, depth + 1) then
        return false
      end
    end
  elseif members ~= nil then
    for _, each in pairs(members) do
      if not (each is string or each is number or each is boolean) and not shallow(each, depth + 1) then
        return false
      end
    end
  end
  return true
end

--- Maximum bytes of a value shown in a message.
local MOST_SHOWN <const> = 40

--- Maximum object members inspected for a message, since they are sorted before display.
local MOST_MEMBERS <const> = 16

--- Truncates `text` to at most `most` bytes at a character boundary, up to three bytes shorter.
local function cut(text: string, most: integer): string
  local last = most
  while last > most - 3 and ((text:byte(last + 1) or 0) & 0xC0) == 0x80 do last = last - 1 end
  return text:sub(1, last)
end

--- Returns as much of string or key `s` as a message can show: more than [`MOST_SHOWN`] bytes when `s` is longer,
--- wherever the cut falls.
local function start_of(s: string): string
  return cut(s, MOST_SHOWN + 3)
end

--- Returns `v` formatted as JSON, truncated past [`MOST_SHOWN`] bytes. Non-empty containers format as `[...]` or
--- `{...}` without reading their members, since there may be many. Returns nil for a non-UTF-8 string.
local function spell(v: Json.Value): string?
  if v is string then
    local text, _ = Json.encode(start_of(v))
    return text
  end
  local big = Json.as_number(v)
  if big ~= nil then return tostring(big):sub(1, MOST_SHOWN + 1) end
  if v is number or v is boolean or rawequal(v, Json.null) then
    local text, _ = Json.encode(v)
    return text
  end
  local _, items, members = read(v)
  if items ~= nil then return if #items == 0 then "[]" else "[...]" end end
  return if members ~= nil and next(members) == nil then "{}" else "{...}" end
end

--- Formats `v` for a message as truncated JSON, omitting nested containers and showing an object with many members as
--- `{...}`.
local function shown(v: Json.Value): string
  local _, items, members = read(v)
  local text = ""
  if items ~= nil then
    text = "["
    for i, each in ipairs(items) do
      if #text > MOST_SHOWN then break end
      local item = spell(each)
      if item == nil then return "the value" end
      text = text .. (if i > 1 then "," else "" end) .. item
    end
    text = text .. "]"
  elseif members ~= nil then
    -- Names alike past what is shown of them may come in any order: what tells them apart is not shown either.
    local pairs_of: mut {{name: string, value: Json.Value}} = {}
    for name, value in pairs(members) do
      if #pairs_of == MOST_MEMBERS then return "{...}" end
      pairs_of[#pairs_of + 1] = { name = start_of(name), value = value }
    end
    table.sort(pairs_of, function(a: {name: string, value: Json.Value}, b: {name: string, value: Json.Value}): boolean
      return a.name < b.name
    end)
    text = "{"
    for i, each in ipairs(pairs_of) do
      if #text > MOST_SHOWN then break end
      local name, value = spell(each.name), spell(each.value)
      if name == nil or value == nil then return "the value" end
      text = text .. (if i > 1 then "," else "" end) .. name .. ":" .. value
    end
    text = text .. "}"
  else
    local scalar = spell(v)
    if scalar == nil then return "the value" end
    text = scalar
  end
  if #text > MOST_SHOWN then return cut(text, MOST_SHOWN - 3) .. "..." end
  return text
end

--- Checks `v` (at the first `at` steps of `build.place`) against `node`. `depth` counts nesting levels and followed
--- `$ref` links.
function S.check(build: Build, node: Node, v: Json.Value, at: integer, depth: integer): Failure?
  if depth > MAX_DEPTH then
    local why = refuse(build, at, "the value is nested past 64 levels, or a $ref leads back to itself")
    build.too_deep = why
    return why
  end
  build.steps = build.steps + 1
  if build.steps > MAX_STEPS then return too_long(build, at) end
  local always = node.always
  if always ~= nil then
    if always then return nil end
    return refuse(build, at, "no value is allowed here (the schema is false)")
  end
  local ref = node.ref
  if ref ~= nil then
    local why = S.check(build, resolved(build, ref), v, at, depth + 1)
    if why ~= nil then return why end
  end
  local kind, items, members = read(v)
  if (kind == "integer" or kind == "number") and not v is number then
    build.steps = build.steps + digits_cost(v)
    if build.steps > MAX_STEPS then return too_long(build, at) end
  end
  local types = node.types
  if types ~= nil and types[kind] ~= true and not (kind == "integer" and types["number"] == true) then
    return refuse(build, at, shown(v) .. " is not " .. (node.type_text or "of the type") .. " (type)")
  end
  local enum = node.enum
  if enum ~= nil then
    local found = false
    for _, e in ipairs(enum) do
      if S.equal(build, v, e, 0) then
        found = true
        break
      end
      if build.steps > MAX_STEPS then return too_long(build, at) end
    end
    if not found then
      return refuse(build, at, shown(v) .. " is not one of the values enum allows")
    end
  end
  local const = node.const
  if node.has_const and const ~= nil and not S.equal(build, v, const, 0) then
    return refuse(build, at, shown(v) .. " is not " .. shown(const) .. " (const)")
  end
  if v is string then
    local length = utf8.len(v) or #v
    local least, most = node.min_length, node.max_length
    if least ~= nil and length < least then
      return refuse(build, at, "the string is shorter than " .. tostring(least) .. " (minLength)")
    end
    if most ~= nil and length > most then
      return refuse(build, at, "the string is longer than " .. tostring(most) .. " (maxLength)")
    end
    local pattern = node.pattern
    if pattern ~= nil and not pattern:test(v) then
      return refuse(build, at, shown(v) .. " does not match " .. Json.quote(node.pattern_text or "") .. " (pattern)")
    end
  elseif kind == "integer" or kind == "number" then
    local n = numeric(v)!
    local lo, hi, xlo, xhi, m = node.minimum, node.maximum, node.exclusive_minimum, node.exclusive_maximum,
      node.multiple_of
    if lo ~= nil and below(build, n, lo) then
      return refuse(build, at, shown(v) .. " is less than the minimum, " .. shown(lo))
    end
    if hi ~= nil and below(build, hi, n) then
      return refuse(build, at, shown(v) .. " is more than the maximum, " .. shown(hi))
    end
    if xlo ~= nil and not below(build, xlo, n) then
      return refuse(build, at, shown(v) .. " is not above " .. shown(xlo) .. " (exclusiveMinimum)")
    end
    if xhi ~= nil and not below(build, n, xhi) then
      return refuse(build, at, shown(v) .. " is not below " .. shown(xhi) .. " (exclusiveMaximum)")
    end
    if m ~= nil and not multiple(build, n, m) then
      return refuse(build, at, shown(v) .. " is not a multiple of " .. shown(m))
    end
  elseif kind == "array" then
    local why = S.array(build, node, assert(items), at, depth)
    if why ~= nil then return why end
  elseif kind == "object" then
    local why = S.object(build, node, assert(members), at, depth)
    if why ~= nil then return why end
  end
  return if node.combines then S.combined(build, node, v, at, depth) else nil end
end

function S.array(build: Build, node: Node, v: {Json.Value}, at: integer, depth: integer): Failure?
  local n = #v
  local least_items, most_items = node.min_items, node.max_items
  if least_items ~= nil and n < least_items then
    return refuse(build, at, "the array holds fewer than " .. String.counted(least_items, "item") .. " (minItems)")
  end
  if most_items ~= nil and n > most_items then
    return refuse(build, at, "the array holds more than " .. String.counted(most_items, "item") .. " (maxItems)")
  end
  local prefix, rest = node.prefix_items or NO_NODES, node.items
  if rest ~= nil or #prefix > 0 then
    for i, item in ipairs(v) do
      local schema = prefix[i] or rest
      if schema ~= nil then
        enter(build, at, i)
        local why = S.check(build, schema, item, at + 1, depth + 1)
        if why ~= nil then return why end
      end
    end
  end
  if node.unique_items then
    for i = 1, n do
      for j = i + 1, n do
        local a, b = v[i], v[j]
        local over = cut_short(build, at)
        if over ~= nil then return over end
        if a ~= nil and b ~= nil and S.equal(build, a, b, 0) then
          return refuse(build, at, "items " .. tostring(i - 1) .. " and " .. tostring(j - 1) .. " are the same (uniqueItems)")
        end
      end
    end
  end
  local contains = node.contains
  if contains ~= nil then
    local matched = 0
    for _, item in ipairs(v) do
      if S.check(build, contains, item, at, depth + 1) == nil then matched = matched + 1 end
      local over = cut_short(build, at)
      if over ~= nil then return over end
    end
    local least = node.min_contains or 1
    if matched < least then return refuse(build, at, "too few items match contains") end
    local most_contains = node.max_contains
    if most_contains ~= nil and matched > most_contains then
      return refuse(build, at, "too many items match contains (maxContains)")
    end
  end
  return nil
end

function S.object(build: Build, node: Node, v: {string: Json.Value}, at: integer, depth: integer): Failure?
  local props = node.properties or NO_PROPERTIES
  local count, named = 0, true
  for name in pairs(v) do
    count = count + 1
    if props[name] == nil then named = false end
  end
  -- Checking an object reads and may sort all its keys; charge steps by key count so repeated checks of a wide object
  -- cannot run cheaply.
  build.steps = build.steps + count // 8
  if build.steps > MAX_STEPS then return too_long(build, at) end
  local least_props, most_props = node.min_properties, node.max_properties
  if least_props ~= nil and count < least_props then
    return refuse(build, at, "the object holds fewer than " .. String.counted(least_props, "member") .. " (minProperties)")
  end
  if most_props ~= nil and count > most_props then
    return refuse(build, at, "the object holds more than " .. String.counted(most_props, "member") .. " (maxProperties)")
  end
  for _, name in ipairs(node.required or NO_NAMES) do
    if v[name] == nil then
      return refuse(build, at, "the member " .. Json.quote(name) .. " is required")
    end
  end
  for name, needs in pairs(node.dependent_required or NO_NEEDS) do
    if v[name] ~= nil then
      for _, other in ipairs(needs) do
        if v[other] == nil then
          return refuse(build, at, "the member " .. Json.quote(other) .. " is required with " .. Json.quote(name))
        end
      end
    end
  end
  local keys, patterns, additional = node.property_names, node.pattern_properties, node.additional
  -- Check members in key order so failures do not change from run to run. When only keys in `properties` are checked,
  -- reuse the schema's pre-sorted order unless it lists far more keys than the object has.
  local order = node.property_order or NO_NAMES
  if keys == nil and patterns == nil and (named or additional == nil) and #order <= 4 * count then
    for _, name in ipairs(order) do
      local member = v[name]
      if member ~= nil then
        enter(build, at, name)
        local why = S.check(build, props[name]!, member, at + 1, depth + 1)
        if why ~= nil then return why end
      end
    end
    return nil
  end
  local names: mut {string} = {}
  for name in pairs(v) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local member = v[name]
    assert(member ~= nil)
    enter(build, at, name)
    if keys ~= nil then
      local why = S.check(build, keys, name, at + 1, depth + 1)
      if why ~= nil then return why end
    end
    local matched = false
    for _, each in ipairs(patterns or NO_PATTERNS) do
      if each.pattern:test(name) then
        matched = true
        local why = S.check(build, each.node, member, at + 1, depth + 1)
        if why ~= nil then return why end
      end
    end
    local schema = props[name] or (if matched then nil else additional end)
    if schema ~= nil then
      local why = S.check(build, schema, member, at + 1, depth + 1)
      if why ~= nil then
        if props[name] == nil and schema.always == false then
          return refuse(build, at + 1, "the member " .. Json.quote(name) .. " is not listed in the schema (additionalProperties)")
        end
        return why
      end
    end
  end
  return nil
end

function S.combined(build: Build, node: Node, v: Json.Value, at: integer, depth: integer): Failure?
  for _, each in ipairs(node.all_of or NO_NODES) do
    local why = S.check(build, each, v, at, depth + 1)
    if why ~= nil then return why end
  end
  local any = node.any_of
  if any ~= nil then
    local first: Failure? = nil
    local too_deep: Failure? = nil
    local ok = false
    for _, each in ipairs(any) do
      local why = S.check(build, each, v, at, depth + 1)
      if why == nil then
        ok = true
        break
      end
      if build.steps > MAX_STEPS then return too_long(build, at) end
      -- A matching branch decides the result, regardless of what another branch ran out of.
      too_deep = too_deep or build.too_deep
      build.too_deep = nil
      first = first or why
    end
    if not ok and too_deep ~= nil then
      build.too_deep = too_deep
      return too_deep
    end
    if not ok then
      return refuse(build, at, "the value matches none of anyOf: " .. (if first ~= nil then first.message else "" end))
    end
  end
  local one = node.one_of
  if one ~= nil then
    local matched = 0
    for _, each in ipairs(one) do
      if S.check(build, each, v, at, depth + 1) == nil then matched = matched + 1 end
      local over = cut_short(build, at)
      if over ~= nil then return over end
    end
    if matched ~= 1 then
      return refuse(build, at, "the value matches " .. tostring(matched) .. " of oneOf's schemas, not exactly one")
    end
  end
  local negated = node.negated
  if negated ~= nil then
    local matches = S.check(build, negated, v, at, depth + 1) == nil
    local over = cut_short(build, at)
    if over ~= nil then return over end
    if matches then return refuse(build, at, "the value matches the schema forbidden by not") end
  end
  local cond = node.if_node
  if cond ~= nil then
    local held = S.check(build, cond, v, at, depth + 1) == nil
    local over = cut_short(build, at)
    if over ~= nil then return over end
    local branch = if held then node.then_node else node.else_node end
    if branch ~= nil then
      local why = S.check(build, branch, v, at, depth + 1)
      if why ~= nil then return why end
    end
  end
  return nil
end

--- A compiled schema backed by its build.
local class Compiled is JsonSchema.Schema
  build: Build

  function check(self, value: Json.Value): (true) | (nil, Failure)
    if not shallow(value, 0) then
      return nil, fail("", "the value is nested past 64 levels")
    end
    self.build.steps = 0
    self.build.too_deep = nil
    local why = S.check(self.build, assert(self.build.root), value, 0, 0)
    -- Names from the value may be long, and the schema may outlive it by far.
    self.build.place, self.build.spelled = {}, 0
    if next(self.build.pointers) ~= nil then self.build.pointers = {} end
    if why ~= nil then return nil, why end
    return true
  end
end

--- Records the JSON Pointer of each `$anchor` and `$dynamicAnchor` in `value` (at `pointer`) in `found` by name.
--- Returns a failure if a name is anchored twice or the schema is nested too deep. Every key is visited, including
--- property names and data like `default` or `enum`: whether a subobject is a schema depends on context, and skipping
--- one could miss a duplicate anchor.
local function anchors_in(value: Json.Value, pointer: string, found: mut {string: string}, depth: integer): Failure?
  if depth > MAX_DEPTH * 4 then return fail(pointer, "the schema is nested past the limit") end
  if kind_of(value) == "array" then
    for i, each in ipairs(Json.array_of(value) or {}) do
      local why = anchors_in(each, pointer .. "/" .. tostring(i - 1), found, depth + 1)
      if why ~= nil then return why end
    end
    return nil
  end
  local o = if kind_of(value) == "object" then Json.object_of(value) else nil end
  if o == nil then return nil end
  local keys: mut {string} = {}
  for key in pairs(o) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local each = o[key]!
    if (key == "$anchor" or key == "$dynamicAnchor") and each is string then
      local before = found[each]
      if before ~= nil then
        return fail(pointer .. "/" .. key, key .. " " .. Json.quote(each) .. " is anchored at " ..
            (if before == "" then "the root" else before end) .. " too")
      end
      found[each] = pointer
    end
    local why = anchors_in(each, pointer .. "/" .. token(key), found, depth + 1)
    if why ~= nil then return why end
  end
  return nil
end

--- Compiles `schema` (a JSON Schema as returned by [`Json.decode`]), or returns nil and a failure. The failure's
--- `path` is the JSON Pointer to the rejected part of the schema, and its message explains why (an unsupported
--- keyword, an unfollowed `$ref`, or an invalid keyword value). Every entry in `$defs` and `definitions` is compiled
--- even if no `$ref` reaches it. The two namespaces are separate, so `#/$defs/x` and `#/definitions/x` are distinct
--- schemas.
function JsonSchema.compile(schema: Json.Value): (JsonSchema.Schema) | (nil, Failure)
  local defs: mut {string: Json.Value} = {}
  local anchors: mut {string: string} = {}
  local top = if kind_of(schema) == "object" then Json.object_of(schema) else nil end
  if top ~= nil then
    for _, key in ipairs({ "$defs", "definitions" }) do
      local listed = top[key]
      if listed ~= nil then
        local named = if kind_of(listed) == "object" then Json.object_of(listed) else nil end
        if named == nil then
          return nil, fail("/" .. key, key .. " must be an object of schemas")
        end
        for name, each in pairs(named) do
          defs["/" .. key .. "/" .. token(name)] = each
        end
      end
    end
  end
  -- Reject duplicate anchors anywhere in the schema so any anchor a $ref follows (at the root or in a definition) is
  -- unique.
  local found: mut {string: string} = {}
  local doubled = anchors_in(schema, "", found, 0)
  if doubled ~= nil then return nil, doubled end
  for name, pointer in pairs(found) do
    if pointer == "" or defs[pointer] ~= nil then anchors[name] = pointer end
  end
  local build: Build = { defs = defs, anchors = anchors, compiled = {}, nodes = 0, place = {}, pointers = {}, spelled = 0, steps = 0 }
  local root, why = S.compile(build, schema, "", 0)
  if root == nil then return nil, why end
  build.root = root
  local pointers: mut {string} = {}
  for pointer in pairs(defs) do
    pointers[#pointers + 1] = pointer
  end
  table.sort(pointers)
  for _, pointer in ipairs(pointers) do
    local def = defs[pointer]
    assert(def ~= nil)
    local node, bad = S.compile(build, def, pointer, 1)
    if node == nil then return nil, bad end
    build.compiled[pointer] = node
  end
  local compiled: Compiled = { build = build }
  return compiled
end

--- Returns the JSON Schema table for `node`.
local function schema_of(node: Shape.Node): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  local kind = node.kind
  local of = node.of
  if node.about ~= nil then out["description"] = node.about end
  if kind == "one_of" then
    local values: mut {Json.Value} = {}
    for _, value in ipairs(node.values or {}) do
      values[#values + 1] = value
    end
    out["type"], out["enum"] = "string", Json.array(values)
  elseif kind == "list" then
    out["type"] = "array"
    if of ~= nil then out["items"] = schema_of(of) end
  elseif kind == "map" then
    out["type"] = "object"
    if of ~= nil then out["additionalProperties"] = schema_of(of) end
  elseif kind == "union" then
    local arms: mut {Json.Value} = {}
    for _, arm in ipairs(node.arms or {}) do
      arms[#arms + 1] = schema_of(arm)
    end
    out["oneOf"] = Json.array(arms)
  elseif kind == "record" then
    local properties: mut {string: Json.Value} = {}
    local names: mut {string} = {}
    for name, field in pairs(node.fields or {}) do
      properties[name] = schema_of(field)
      if not field.optional then names[#names + 1] = name end
    end
    table.sort(names)
    local required: mut {Json.Value} = {}
    for _, name in ipairs(names) do
      required[#required + 1] = name
    end
    out["type"], out["properties"], out["additionalProperties"] = "object", properties, false
    if #required > 0 then out["required"] = Json.array(required) end
  elseif kind ~= "any" then
    out["type"] = kind
  end
  return out
end

--- The JSON types that each [`JsonSchema.of`] limit keyword applies to. A keyword on another type would pass every
--- value.
local LIMITS <const>: {string: {string: boolean}} = {
  minLength = { string = true }, maxLength = { string = true }, pattern = { string = true },
  minimum = { integer = true, number = true }, maximum = { integer = true, number = true },
  exclusiveMinimum = { integer = true, number = true }, exclusiveMaximum = { integer = true, number = true },
  multipleOf = { integer = true, number = true },
  minItems = { array = true }, maxItems = { array = true }, uniqueItems = { array = true }, contains = { array = true },
  minContains = { array = true }, maxContains = { array = true },
  minProperties = { object = true }, maxProperties = { object = true }, propertyNames = { object = true },
  dependentRequired = { object = true },
}

--- Keywords controlled solely by the record definition, even when omitted from its schema.
local DECIDED <const>: {string: boolean} = {
  type = true, properties = true, patternProperties = true, additionalProperties = true, required = true, items = true,
  prefixItems = true,
}

--- Returns a copy of `schema` with the keywords from `limits` added, or nil and an error message. `named` is true
--- when keys are field names, and `at` is the path to `schema`.
local function limited(schema: {string: Json.Value}, limits: {string: Json.Value}, named: boolean, at: string):
    {string: Json.Value}?, string
  local out: mut {string: Json.Value} = {}
  for key, value in pairs(schema) do
    out[key] = value
  end
  -- A union's value is one of its records.
  local kind = if schema["oneOf"] ~= nil then "object" else Json.string_of(schema["type"]) end
  local keys: mut {string} = {}
  for key in pairs(limits) do
    keys[#keys + 1] = key
  end
  -- Sort in byte order so the same error is reported when multiple faults exist.
  table.sort(keys)
  for _, key in ipairs(keys) do
    local limit = limits[key]!
    local path = if at == "" then key else at .. "." .. key end
    local held, more = Json.object_of(schema[key]), Json.object_of(limit)
    local takes = if named then nil else LIMITS[key] end
    if held ~= nil and more ~= nil then
      local inner, why = limited(held, more, not named and key == "properties", path)
      if inner == nil then return nil, why end
      out[key] = inner
    elseif held ~= nil then
      return nil, path .. " must be an object of keywords"
    elseif named then
      return nil, path .. " is not a field of the record"
    elseif schema[key] ~= nil or DECIDED[key] == true then
      return nil, path .. ": the record decides it: change its declaration"
    elseif takes ~= nil and kind ~= nil and takes[kind] ~= true then
      return nil, path .. " does not apply to a value of type " .. kind
    else
      out[key] = limit
    end
  end
  return out, ""
end

--- Returns the JSON Schema for a record from its declaration: each field's type, each field's doc comment as
--- `description` (see [`Shape.Node`]'s `about`), non-optional fields in `required`, and no additional keys allowed.
--- This does not replace [`Shape.Typed`]'s `into` check: the schema rejects unknown keys and [`Json.null`] (except
--- for `any` fields), while `into` rejects [`Json.null`] inside a list or map of `any`. Validate a value with both,
--- running the schema first.
---
--- `limits` adds keywords that a type cannot express, keyed by field name, and also inside a field's `items`,
--- `properties`, and `additionalProperties`. Returns nil and a failure for an unknown field name, a keyword
--- controlled by the record (such as `type`), or a keyword for a different type than the field's (such as `minLength`
--- on an integer). Keyword values are not validated here; [`JsonSchema.compile`] checks them.
---
---     local record Search
---       --- words to look for
---       words: string
---       limit?: integer
---     end
---     local schema = assert(JsonSchema.of(Shape.record_of("Search"), {
---       words = { minLength = 1 }, limit = { maximum = 100 },
---     }))
function JsonSchema.of<T is Some>(record_type: Shape.Typed<T>, limits?: {string: Json.Value}):
    ({string: Json.Value}) | (nil, Failure)
  local schema = schema_of(record_type.node)
  if limits == nil then return schema end
  local fields = Json.object_of(schema["properties"]) or {}
  local held, why = limited(fields, limits, true, "")
  if held == nil then
    return nil, Failure.new("the limits of " .. record_type.name .. ": " .. why)
  end
  schema["properties"] = held
  return schema
end

return JsonSchema
