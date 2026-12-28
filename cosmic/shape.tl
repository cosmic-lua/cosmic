--- Checks a decoded value against a declared shape and returns it as a typed record. `cosmic.json` and loaded chunks
--- return `any`, where reading a field requires an unchecked cast. `into` walks the value against a [`Spec`] once and
--- returns a new value holding only what the spec describes, so every read after it is an ordinary typed read. A
--- `Spec<T>` describes the shape of a `T`. Each builder function types its spec for the check it makes, so `into`
--- returns `T` without extra annotations.
---
--- [`record_of`] builds a record's spec from the record's declaration at build time, so adding a field to the record
--- checks it automatically. Other specs are built from `list`, `map`, `optional`, [`one_of`], [`sparse_list`], and
--- the leaves `string`, `number`, `integer`, `boolean`, and `any`.
---
---     local record Server
---       host: string
---       port: integer?
---     end
---     local SERVER <const> = Shape.record_of("Server")
---     local server, err = SERVER:into(decoded)
---     local servers, why = into(decoded, Shape.list(SERVER.spec))
---
--- [`decode_into`] is [`Json.decode`] and `into` in one call, for text that
--- is not used as anything but the record:
---
---     local server, err = decode_into(text, SERVER.spec)
---
--- A union of records is valid when each record requires a field that no other record in the union declares. The
--- value matches the record whose field it holds, and `is` tells them apart after `into` (for example,
--- `grants: {Path | Calls}`, where only `Path` declares `path` and only `Calls` declares `calls`). Any other union of
--- multiple types is refused at build time. Write it instead as a tagged record with a `kind` enum and an optional
--- field for each kind, then test `kind` after `into`:
---
---     local record Event
---       enum Kind
---         "click"
---         "key"
---       end
---       kind: Kind
---       x?: integer
---       key?: string
---     end
---
--- An array holds every index from 1, so a list that may have a missing element is not a `{T}`: `list(optional(x))`
--- does not compile (`array_of_optional`), and [`sparse_list`] returns `{integer: T}`.
---
--- A record's check is generated, not walked. For each record that [`record_of`] names, the build generates a Teal
--- function that builds the record field by field from its field checks. The type checker checks it like any other
--- code, and a hand-written check must return `T` or fail to compile.
---
--- The rules, fixed here:
---
--- - The result is a copy. A record keeps only the fields its spec names, so extra keys in the payload are dropped
---   rather than refused ([`Typed.strict`] refuses them instead). The input value is never modified.
--- - The rules follow JSON. A missing key and [`Json.null`] (which `Json.decode(text, { null_value = Json.null })`
---   produces for `null`) are treated the same: `optional` accepts either and returns nil. A list returns a JSON
---   array ([`Json.is_array`]), so an empty list encodes as `[]`, while a map or record refuses an array.
--- - Nothing is converted, with one exception: `integer` accepts a whole-number float, such as `8080.0`, and returns
---   the integer. `number` refuses `"1"`.
--- - A failure reports the first invalid value by its path from the root `$`, with 0-based list indices matching
---   JSON: `$.rows[1].id: want string, got integer`. A key that is not an identifier is JSON-quoted, such as
---   `$["a b"]`. A missing value or [`Json.null`] reports `$.rows[1].id: missing`. A failure from [`record_of`]'s
---   `into` starts with the record's name, such as `Envelope: $.rows[1].id: missing`. Record fields and map keys are
---   checked in byte order, and list elements in index order, so the same input always reports the same failure.
---   `into` returns only the first failure. [`Spec.misses`] returns all of them.
--- - `into` never raises on any input value.
---
--- [`Typed.lenient`] reads an external service's payload as far as it fits:
---
---     local record Artist
---       name: string
---       score: integer?
---       tags: {Tag}?
---     end
---     local ARTIST <const> = Shape.record_of("Artist"):lenient()
--- @computes

local Failure = require("cosmic.failure")
local FieldPath = require("internal.cosmic.field_path")
local Json = require("cosmic.json")

local record Shape
  --- A table of anything, which [`Shape.Build.object`] returns for the generated code to read fields from.
  type Table = {any: any}

  --- How a record's check reads its input. "plain" is what [`record_of`] returns. "strict" refuses keys the record
  --- does not declare ([`Typed.strict`]). "lenient" skips values that do not fit where it can ([`Typed.lenient`]).
  enum Mode
    "plain"
    "strict"
    "lenient"
  end

  --- Which check a [`Node`] describes.
  enum Kind
    "string"
    "number"
    "integer"
    "boolean"
    "any"
    "list"
    "map"
    "record"
    "one_of"
    "union"
  end

  --- The structure of a record's declaration, recorded by the build for callers that need it. [`Input.bind_strings`]
  --- binds a record's fields from flat strings, and [`Typed.strict`] describes a strict record. A node checks nothing
  --- itself. A [`Spec`]'s `check` runs last on the bound value.
  record Node
    --- Which check this node is.
    kind: Shape.Kind
    --- Whether a missing value satisfies it.
    optional: boolean
    --- The element's node, for "list" and "map".
    of?: Node
    --- The fields' nodes, for "record".
    fields?: {string: Node}
    --- Whether a key not in `fields` is refused, for "record".
    strict?: boolean
    --- The values admitted, for "one_of".
    values?: {string | number | boolean}
    --- The member records of a "union". Each arm is identified by the field at the same index in `by`, which only
    --- that arm declares.
    arms?: {Node}
    --- The identifying field for each arm in `arms`, for "union". A value matches the arm whose field it contains. A
    --- value with none or more than one of these fields is refused.
    by?: {string}
    --- The field's doc comment on one line. Set only for fields declared on a record in the module that calls
    --- [`record_of`]. Fields from another module's record or from an interface have none.
    about?: string
  end

  --- The kind of error in a [`Miss`], using the same names as form field errors in [`cosmic.web`]:
  --- - "required": a missing value.
  --- - "unknown": a key a strict record does not declare.
  --- - "integer", "number", "boolean", "one_of": a value that fails that shape.
  --- - "type": a value of a different kind than its shape expects.
  enum MissCode
    "required"
    "unknown"
    "integer"
    "number"
    "boolean"
    "one_of"
    "type"
  end

  --- Why a value does not fit a [`Spec`].
  record Miss
    --- The kind of the fault, for a program.
    code: Shape.MissCode
    --- What is wrong with the value there, for a person: `missing`, `want string, got integer`.
    message: string
    --- The path from the checked value to the one that failed: a member name or a 1-based index, in the form
    --- [`Json.pointer`] takes. Each enclosing check prepends its own step.
    steps: {string | integer}
  end

  --- A shape that checks a value and produces type `T`. `check` returns a `T` or a miss, so the type checker holds
  --- hand-written specs to `T`. The functions below build specs from other checks so `T` follows automatically, and
  --- [`into`] returns `T` with no separate annotation. [`Shape.record_of`] builds a record's spec from its
  --- declaration.
  record Spec<T>
    --- Checks `value` and returns true and the value as a `T`, or false and the first miss. For a missing value (nil
    --- or [`Json.null`]), an optional spec returns true and nil, and any other spec returns a "required" miss.
    check: function(value: any): (true, T) | (false, Shape.Miss)
    --- Returns the node of a record's spec for callers that inspect its structure. This is advisory only: callers
    --- still run the result through `check` last, so an inaccurate `describe` cannot produce a value of the wrong
    --- type.
    describe?: function(): Node
    --- Returns every miss in `value` in the order `check` inspects it, so the first matches what `check` returns.
    --- Returns an empty list if `value` fits. Caps the result at [`Shape.MOST_MISSES`], or fewer when paths and
    --- messages are long (since map keys come from `value`). Plain and strict record specs provide this function,
    --- while lenient specs do not. Call it only after `check` fails, because walking the whole value costs several
    --- times more than a passing `check`.
    misses?: function(value: any): {Shape.Miss}
  end

  --- A [`Spec`] and the record `T` it was built from, which [`record_of`] returns. Its `into` and [`decode_into`] return a `T`.
  record Typed<T is Some>
    --- The record's shape: what [`record_of`] builds for the fields it declares.
    spec: Spec<T>
    --- The record's name, as [`record_of`] was given it. A failure of
    --- `into` or [`decode_into`] starts with it: `Envelope: $.items[3].name: missing`.
    name: string
    --- Returns the record's spec for the given [`Mode`], generated by the build.
    make: function(mode: Shape.Mode): Spec<T>
    --- What the build read of the record's fields.
    node: Node
    --- Runs [`into`] with `spec`, returning a `T`.
    into: function(self: Typed<T>, value: any): (T) | (nil, Failure)
    --- Runs [`decode_into`] with `spec`, returning a `T`.
    decode_into: function(self: Typed<T>, text: string, opts?: Json.DecodeOptions): (T) | (nil, Failure)
    --- Returns a strict version of this shape that refuses keys not declared by any record in it. For example,
    --- `{"prot": 8080}` fails with `$.prot: unknown key` when the record declares `port`. Use this for config files
    --- where a misspelled key must fail instead of being ignored.
    strict: function(self: Typed<T>): Typed<T>
    --- The result of `strict`, kept by it.
    mut stricter?: Typed<T>
    --- Returns a lenient version of this shape that skips values that do not fit, recursively across nested records:
    --- - An optional field that does not fit becomes nil.
    --- - A list keeps only the elements that fit, renumbered from 1 (so indices do not match the original payload).
    --- - A map keeps only the values that fit.
    --- - A missing or invalid required field fails the record, or drops it from an enclosing list or map.
    ---
    --- No values are converted: `"3"` still fails an integer check. A record cannot be both lenient and strict.
    --- Calling `lenient` on a strict record or `strict` on a lenient record raises.
    lenient: function(self: Typed<T>): Typed<T>
    --- The result of `lenient`, kept by it.
    mut lenienter?: Typed<T>
  end

  --- Helpers called by code that the build generates for [`record_of`]. Not for direct use.
  record Build
    --- Checks that `value` is a record table with fields `names`, returning true and the table, or false and a miss.
    --- Fails on a missing value, a non-table, a JSON array, or (in "strict" mode) a key not in `names`.
    object: function(value: any, names: {string}, mode: Shape.Mode): (true, Shape.Table) | (false, Shape.Miss)
    --- Returns [`Shape.optional`] for `mode`. In "lenient" mode, a value that `of` refuses reads as nil.
    optional: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<A?>
    --- Returns [`Shape.list`] for `mode`. In "lenient" mode, elements that `of` refuses or reads as nil are dropped.
    list: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{A}>
    --- Returns [`Shape.map`] for `mode`. In "lenient" mode, values that `of` refuses or reads as nil are dropped.
    map: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{string: A}>
    --- Returns field `name` from the table `t` returned by `object`.
    get: function(t: Shape.Table, name: string): any
    --- Returns `miss` with `step` prepended to its path.
    under: function(miss: Shape.Miss, step: string | integer): Shape.Miss
    --- Returns the enumeration miss for `value`, formatted as [`one_of`] does.
    not_one_of: function(value: any, ...: string): Shape.Miss
    --- Identifies which union arm `value` matches. Returns true and the index in `names` of the matching field, where
    --- each field is declared by only one arm. Returns false and a miss if `value` is not a table, is a JSON array,
    --- or has none or more than one of the fields in `names`.
    arm: function(value: any, names: {string}): (true, integer) | (false, Shape.Miss)
  end

  --- The maximum number of misses [`Spec.misses`] returns (100).
  MOST_MISSES: integer

  --- Checks `value` against `spec` and returns a new value of `spec`'s type holding what `spec` describes. If `value`
  --- does not fit, returns nil and a failure naming the path to the first miss. A spec whose value may be nil
  --- ([`optional`], `any`) does not compile here because nil signals failure. Call its `check` instead.
  into: function<T is Some>(value: any, spec: Spec<T>): (T) | (nil, Failure)

  --- Decodes JSON from `text` and checks it against `spec`, like `into`. On failure, returns nil and a [`Failure`]:
  --- [`Json.decode`]'s error with line and column for invalid JSON, or `into`'s error with the path to the first miss
  --- for a shape mismatch. Forwards `opts` (`json5`, `null_value`, `max_depth`) directly to [`Json.decode`]. JSON
  --- `null` decodes to [`Json.null`], which is a missing value, so it fails with `$: missing`.
  ---
  ---     local SERVER <const> = Shape.record_of("Server")
  ---     local server, err = decode_into(text, SERVER.spec)
  ---     -- server.port == 8080; with "port": "x", err.message is
  ---     -- '$.port: want integer, got string'
  decode_into: function<T is Some>(text: string, spec: Spec<T>, opts?: Json.DecodeOptions): (T) | (nil, Failure)

  --- Returns a shape for a list whose elements have shape `of`: a table with only positive integer keys (including an
  --- empty table), returned as `{A}`. Any gap below the highest index, or an element that `of` reads as nil, is a
  --- missing element. Arrays cannot hold holes, so `list(optional(x))` fails to compile (`array_of_optional`) and
  --- fails at run time if an element is missing. Use [`sparse_list`] for `{integer: A}`. The result is marked as a
  --- JSON array so an empty list encodes as `[]`.
  list: function<A>(of: Spec<A>): Spec<{A}>

  --- Returns a shape for a list whose elements may be missing or [`Json.null`], producing a map of present indices.
  --- For example, `[1, null, 3]` with `sparse_list(Shape.optional(Shape.integer))` produces `{[1] = 1, [3] = 3}`. The
  --- result is marked as a JSON array of that length ([`Json.with_holes`]). Because `{integer: A}` is a map, indexing
  --- it returns an optional value.
  sparse_list: function<A>(of: Spec<A?>): Spec<{integer: A}>

  --- Returns a shape for a table whose keys are strings and whose values have shape `of`, including the empty table.
  --- Values are checked in no fixed order, and a failure reports the first failing key in byte order.
  map: function<A>(of: Spec<A>): Spec<{string: A}>

  --- Returns a shape that accepts `of`, nil, or [`Json.null`]. A missing value or [`Json.null`] reads as nil.
  optional: function<A>(of: Spec<A>): Spec<A?>

  --- Exactly one of `values`, compared with `==`: the members of an
  --- enumeration, such as `Shape.one_of("debug", "info", "warn")`.
  --- Raises when given none.
  one_of: function(...: string): Spec<string>

  --- Returns a check for the Teal record `name`. The build writes the check from the record's declaration and gives
  --- it the record's type, so a record and its shape are one declaration. `into` and [`decode_into`] return a `T`,
  --- and no annotation can name another.
  ---
  ---     local record Server
  ---       host: string
  ---       port: integer?
  ---     end
  ---     local SERVER <const> = Shape.record_of("Server")
  ---     local server, err = SERVER:into(decoded)
  ---
  --- `name` is a string literal: `Record` for a record declared above the call in an enclosing block (including a
  --- test or example), or `module.Record` for one declared inside `module`'s record when the calling module requires
  --- `module` at its top level. A record may hold strings, integers, numbers, booleans, `any`, arrays and
  --- string-keyed maps of those, enums, records of those, and fields typed `T | nil` (which may be missing). A JSON
  --- object inside the payload, such as `{"cfg": {"x": 2}}`, is a field typed by another record (`cfg: Settings`).
  --- Both records must be declared at the module's top level, because the check the build writes there cannot name a
  --- record declared inside a function. A union of records is accepted when each record declares a field unique to
  --- it; the check picks the record whose field the payload holds. The build refuses a function, any other union of
  --- more than one type, a generic, an interface, or a record that holds itself, naming the field. A field of type
  --- `any` may be missing because `any` holds nil: a payload without its key is accepted with a nil field, while a
  --- field of any other type must be present. To refuse a missing key, test the field after `into`. The record keeps
  --- only its own fields; extra keys in the payload are dropped.
  ---
  --- The build, not the program, writes the check. After `name`, it passes `make` (a function that builds the record)
  --- and `node` (the node describing its fields); pass neither yourself. The checker types any `make` a program
  --- passes, so it either returns a `T` or fails to compile. A call the build did not complete raises an error. This
  --- happens when called through another name, with a computed name, in a chunk loaded by hand, or in a script run
  --- with `--standalone` (which has no build). Run such a script as `cosmic script.tl`, which builds the tree around
  --- it.
  record_of: function<T is Some>(name: string, make?: function(mode: Mode): Spec<T>, node?: Node): Typed<T>

  --- What the generated code calls.
  build: Build

  --- Any string.
  string: Spec<string>
  --- Any number, integer or float.
  number: Spec<number>
  --- An integer, or a float with no fractional part that fits in an integer, returned as that integer.
  integer: Spec<integer>
  --- true or false.
  boolean: Spec<boolean>
  --- Anything but a missing value, unchecked and not copied.
  any: Spec<any>
end

local quoted = FieldPath.quote

local MOST_MISSES <const> = 100
--- The byte limit on paths and messages past which [`Shape.Spec.misses`] stops.
local MOST_BYTES <const> = 16384

--- A miss at the value checked.
local function miss_of(code: Shape.MissCode, message: string): Shape.Miss
  return { code = code, message = message, steps = {} }
end

--- The miss of a value that is not there.
local function missing(): Shape.Miss
  return miss_of("required", "missing")
end

--- [`Shape.Build.under`].
local function under(miss: Shape.Miss, step: string | integer): Shape.Miss
  -- A copy: a hand-written spec may return the same miss each time.
  local steps: mut {string | integer} = { step }
  table.move(miss.steps, 1, #miss.steps, #steps + 1, steps)
  return { code = miss.code, message = miss.message, steps = steps }
end

--- `miss` as `into` words it: its path from the root, then what is wrong there.
local function worded(miss: Shape.Miss): string
  local path = FieldPath.root
  for _, step in ipairs(miss.steps) do
    path = if step is string then FieldPath.field(path, step) else FieldPath.index(path, step) end
  end
  return path .. ": " .. miss.message
end

--- Returns a value's type name for a message: the Lua type, distinguishing integer and float, and using JSON names
--- for arrays and big numbers ([`Json.Number`]).
local function kind_of(v: any): string
  -- A number is an integer or a float, so `math.type` returns which one.
  if v is number then
    local kind = assert(math.type(v), "a number is an integer or a float")
    return kind
  end
  if Json.is_array(v) then return "array" end
  if Json.as_number(v) ~= nil then return "big number" end
  return type(v)
end

--- Formats a value for a message.
local function shown(v: any): string
  if v is string then
    if #v > 40 then return quoted(v:sub(1, 40)) .. "..." end
    return quoted(v)
  end
  return tostring(v)
end

--- Whether `v` is missing: nothing, or [`Json.null`].
local function absent(v: any): boolean
  return v == nil or rawequal(v, Json.null)
end

--- The miss of a value that is not `want`.
local function mismatch(code: Shape.MissCode, want: string, v: any): Shape.Miss
  if absent(v) then return missing() end
  return miss_of(code, ("want %s, got %s"):format(want, kind_of(v)))
end

--- Formats `values` as a list for a message.
local function wanted(values: {string}): string
  local parts: mut {string} = {}
  for i, v in ipairs(values) do
    parts[i] = shown(v)
  end
  return "one of " .. table.concat(parts, ", ")
end

--- A key a list or a map refuses, for a message: a scalar by its value,
--- anything else by its type alone, since its address would make the
--- same value's message differ from run to run.
local function key_named(k: any): string
  if k is string or k is number or k is boolean then
    return ("the %s key %s"):format(kind_of(k), shown(k))
  end
  return ("a %s key"):format(type(k))
end

local KEY_RANK <const>: {string: integer} = { number = 1, boolean = 2, string = 3 }

--- An order on keys that no address decides: numbers, then booleans,
--- then strings, each by value, then the rest by type. Keys of one
--- other type tie, and their messages are the same.
local function key_before(a: any, b: any): boolean
  local ta, tb = type(a), type(b)
  if ta ~= tb then
    local ra, rb = KEY_RANK[ta] or 4, KEY_RANK[tb] or 4
    if ra ~= rb then return ra < rb end
    return ta < tb
  end
  if a is number and b is number then return a < b end
  if a is boolean and b is boolean then return not a and b end
  if a is string and b is string then return a < b end
  return false
end

local function is_index(k: any): boolean
  return k is integer and k >= 1
end

local function is_name(k: any): boolean
  return k is string
end

--- The first key of `t`, in [`key_before`]'s order, that `good` refuses,
--- or nil when it refuses none.
local function least_refused(t: {any: any}, good: function(any): boolean): any
  local held: mut {integer: any} = {}
  for k in next, t do
    if not good(k) and (next(held) == nil or key_before(k, held[1])) then rawset(held, 1, k) end
  end
  return held[1]
end

--- The miss of a container of `kind` that holds a key it refuses.
local function refusal(kind: string, key: any): Shape.Miss
  return miss_of("type", ("want %s, got %s"):format(kind, key_named(key)))
end

--- Returns what a strict record of `names` refuses in `t`, before checking any field. A non-string key fails the
--- record at its own path and takes precedence. Otherwise, returns up to `most` unknown string keys in byte order,
--- each at its key path (`$.prot: unknown key`).
local function unknown_keys(t: {any: any}, names: {string}, most: integer): {Shape.Miss}
  local members = Json.members(t)
  if members.layout ~= "object" then
    local refused = least_refused(t, is_name)
    if refused ~= nil then return { refusal("record", refused) } end
    return {}
  end
  local known: mut {string: boolean} = {}
  for _, name in ipairs(names) do
    known[name] = true
  end
  local out: mut {Shape.Miss} = {}
  for _, k in ipairs(members.keys) do
    if #out >= most then break end
    if k is string and known[k] ~= true then
      out[#out + 1] = under(miss_of("unknown", "unknown key"), k)
    end
  end
  return out
end

--- `v` as a table of anything, or nil where it is not a table.
local function as_table(v: any): Shape.Table?
  if v is Shape.Table then return v end
  return nil
end

--- Casts `v` to `T`. This is the module's only cast: [`Shape.list`] uses it to type a dense table of checked elements
--- as an array before [`Json.array`] marks it.
local function trust<T>(v: any): T
  return v as T -- checked: cast_refused
end

local function into<T is Some>(value: any, spec: Shape.Spec<T>): (T) | (nil, Failure)
  local fits, found = spec.check(value)
  if not fits then return nil, Failure.new(worded(found)) end
  return found
end

local function decode_into<T is Some>(text: string, spec: Shape.Spec<T>, opts?: Json.DecodeOptions): (T) | (nil, Failure)
  local decoded, trouble = Json.decode(text, opts)
  if decoded == nil then return nil, trouble end
  return into(decoded, spec)
end

--- The table of a list and the indices it holds, in order: `keys`, or where that is empty, 1 to `count`.
local record Listed
  t: Shape.Table
  keys: {integer | string}
  count: integer
end

local NO_KEYS <const>: {integer | string} = {}

--- Returns the element count of `t` when keys 1 through its length are visited in order, as with an array filled by
--- [`Json.decode`] or a loop. Returns nil if the walk meets any other key, which tells nothing about `t`.
local function dense_length(t: Shape.Table): integer?
  local n = 0
  for k in next, t do
    n = n + 1
    if k ~= n then return nil end
  end
  return n
end

local GAPS <const>: Json.MembersOptions = { gaps = true }

--- The list `value`, before any element is looked at.
local function listed(value: any): (true, Listed) | (false, Shape.Miss)
  if absent(value) then return false, missing() end
  local t = as_table(value)
  if t == nil then return false, mismatch("type", "list", value) end
  local length = dense_length(t)
  if length ~= nil then return true, { t = t, keys = NO_KEYS, count = length } end
  -- A key the list refuses fails it where it stands, and no element is looked at.
  local members = Json.members(t, GAPS)
  if members.layout == "mixed" or (members.layout == "object" and #members.keys > 0) then
    return false, refusal("list", least_refused(t, is_index))
  end
  local keys = members.keys
  return true, { t = t, keys = keys, count = if #keys > 0 then #keys else members.extent end }
end

--- The `i`th index that `list` holds.
local function index_at(list: Listed, i: integer): integer
  local key = list.keys[i]
  return if key is integer then key else i end
end

--- Whether `t` is a JSON array: the mark of one is its metatable.
local function is_marked(t: Shape.Table): boolean
  return getmetatable(t) ~= nil and Json.is_array(t)
end

--- The table of the map `value`, before any key is looked at.
local function map_table(value: any): (true, Shape.Table) | (false, Shape.Miss)
  if absent(value) then return false, missing() end
  local t = as_table(value)
  if t == nil or is_marked(t) then return false, mismatch("type", "map", value) end
  return true, t
end

--- The members of the map `value`, whose keys are strings, in byte order, before any is looked at.
local function mapped(value: any): (true, Listed) | (false, Shape.Miss)
  local fine, t = map_table(value)
  if not fine then return false, t end
  local members = Json.members(t)
  if members.layout ~= "object" then
    return false, refusal("map", least_refused(t, is_name))
  end
  return true, { t = t, keys = members.keys, count = #members.keys }
end

--- Checks the elements of `value` with `of` in index order and returns a map of present indices. When `sparse` is
--- false, fails at the first missing index below the highest (a hole).
local function list_of<A>(value: any, of: Shape.Spec<A?>, sparse: boolean): (true, {integer: A}) | (false, Shape.Miss)
  local fine, list = listed(value)
  if not fine then return false, list end
  local out: mut {integer: A} = {}
  local t, check = list.t, of.check
  if #list.keys == 0 then
    for i = 1, list.count do
      local fits, got = check(rawget(t, i))
      if not fits then return false, under(got, i) end
      if got ~= nil then
        out[i] = got
      elseif not sparse then
        return false, under(missing(), i)
      end
    end
    return true, out
  end
  local after = 0
  for i = 1, list.count do
    local k = index_at(list, i)
    -- A hole is a missing element, and each run of holes is one miss, at its first index.
    if not sparse and k > after + 1 then return false, under(missing(), after + 1) end
    after = k
    local fits, got = check(rawget(t, k))
    if not fits then return false, under(got, k) end
    if got ~= nil then
      out[k] = got
    elseif not sparse then
      return false, under(missing(), k)
    end
  end
  return true, out
end

local function list<A>(of: Shape.Spec<A>): Shape.Spec<{A}>
  return {
    check = function(value: any): (true, {A}) | (false, Shape.Miss)
      local fits, items = list_of(value, of, false)
      if not fits then return false, items end
      -- `items` holds every index from 1 to its length, so it is an array: marked as one, it is returned as `{A}`.
      local array: {A} = trust(items)
      return true, Json.array(array)
    end,
  }
end

local function sparse_list<A>(of: Shape.Spec<A?>): Shape.Spec<{integer: A}>
  return {
    check = function(value: any): (true, {integer: A}) | (false, Shape.Miss)
      local fits, items = list_of(value, of, true)
      if not fits then return false, items end
      local marked, trouble = Json.with_holes(items)
      assert(marked, trouble)
      return true, marked
    end,
  }
end

--- [`Shape.map`], leaving out a value that `of` reads as nothing.
local function map_of<A>(of: Shape.Spec<A?>): Shape.Spec<{string: A}>
  return {
    check = function(value: any): (true, {string: A}) | (false, Shape.Miss)
      local fine, t = map_table(value)
      if not fine then return false, t end
      local out: mut {string: A} = {}
      local check = of.check
      -- The same map always reports the same miss, whatever order the walk meets its keys in: that of a key it refuses,
      -- or else that of the first key in byte order whose value does not fit.
      local least: string? = nil
      local worst: Shape.Miss? = nil
      for k, v in next, t do
        if not (k is string) then return false, refusal("map", least_refused(t, is_name)) end
        -- After a miss, only an earlier key can change the answer, so a map of misses builds few of them.
        if least == nil or key_before(k, least) then
          local fits, got = check(v)
          if not fits then
            least, worst = k, got
          elseif got ~= nil then
            out[k] = got
          end
        end
      end
      if least ~= nil then return false, under(worst!, least) end
      return true, out
    end,
  }
end

local function map<A>(of: Shape.Spec<A>): Shape.Spec<{string: A}>
  return map_of(of)
end

--- Wraps `of` to return nil when a value does not fit: a lenient record passes over a field, element or value that
--- does not fit instead of failing its container.
local function passing<A>(of: Shape.Spec<A>): Shape.Spec<A?>
  return {
    check = function(value: any): (true, A?) | (false, Shape.Miss)
      local fits, got = of.check(value)
      if not fits then return true, nil end
      return true, got
    end,
  }
end

local function optional<A>(of: Shape.Spec<A>): Shape.Spec<A?>
  return {
    check = function(value: any): (true, A?) | (false, Shape.Miss)
      if absent(value) then return true, nil end
      return of.check(value)
    end,
  }
end

--- Returns the miss for a `value` that does not match any of the enumeration values listed in `want`.
local function not_one_of(want: string, value: any): Shape.Miss
  if value is string or value is number or value is boolean then
    return miss_of("one_of", ("want %s, got %s"):format(want, shown(value)))
  end
  return mismatch("one_of", want, value)
end

local function one_of(...: string): Shape.Spec<string>
  local values: {string} = { ... }
  if #values == 0 or #values ~= select("#", ...) then
    error("shape: one_of needs at least one value, and no nil", 2)
  end
  local want = wanted(values)
  return {
    check = function(value: any): (true, string) | (false, Shape.Miss)
      for _, allowed in ipairs(values) do
        if value == allowed then return true, allowed end
      end
      return false, not_one_of(want, value)
    end,
  }
end

local function typed_into<T is Some>(self: Shape.Typed<T>, value: any): (T) | (nil, Failure)
  local out, failed = into(value, self.spec)
  if out == nil then return nil, Failure.within(failed, self.name) end
  return out
end

local function typed_decode_into<T is Some>(self: Shape.Typed<T>, text: string,
                                            opts?: Json.DecodeOptions): (T) | (nil, Failure)
  local decoded, trouble = Json.decode(text, opts)
  if decoded == nil then return nil, trouble end
  return typed_into(self, decoded)
end

local function build_optional<A>(mode: Shape.Mode, of: Shape.Spec<A>): Shape.Spec<A?>
  if mode ~= "lenient" then return optional(of) end
  return optional(passing(of))
end

local function build_list<A>(mode: Shape.Mode, of: Shape.Spec<A>): Shape.Spec<{A}>
  if mode ~= "lenient" then return list(of) end
  local kept = passing(of)
  return {
    check = function(value: any): (true, {A}) | (false, Shape.Miss)
      local fits, items = list_of(value, kept, true)
      if not fits then return false, items end
      local indices: mut {integer} = {}
      for k in pairs(items) do
        indices[#indices + 1] = k
      end
      table.sort(indices)
      -- The elements kept, renumbered from 1 in index order, so the result is an array again.
      local out: mut {integer: A} = {}
      local n = 0
      for _, k in ipairs(indices) do
        local v = items[k]
        if v ~= nil then
          n = n + 1
          out[n] = v
        end
      end
      local array: {A} = trust(out)
      return true, Json.array(array)
    end,
  }
end

local function build_map<A>(mode: Shape.Mode, of: Shape.Spec<A>): Shape.Spec<{string: A}>
  if mode ~= "lenient" then return map(of) end
  return map_of(passing(of))
end

local BUILD: Shape.Build = {
  object = function(value: any, names: {string}, mode: Shape.Mode): (true, Shape.Table) | (false, Shape.Miss)
    local t = as_table(value)
    if t == nil or is_marked(t) then return false, mismatch("type", "record", value) end
    if mode == "strict" then
      local unknown = unknown_keys(t, names, 1)[1]
      if unknown ~= nil then return false, unknown end
    end
    return true, t
  end,
  optional = build_optional, list = build_list, map = build_map,
  get = function(t: Shape.Table, name: string): any return rawget(t, name) end,
  under = under,
  not_one_of = function(value: any, ...: string): Shape.Miss
    return not_one_of(wanted({ ... }), value)
  end,
  arm = function(value: any, names: {string}): (true, integer) | (false, Shape.Miss)
    local t = as_table(value)
    if t == nil or is_marked(t) then return false, mismatch("type", "record", value) end
    local found: integer? = nil
    for i, name in ipairs(names) do
      if not absent(rawget(t, name)) then
        if found ~= nil then
          local two: mut {string} = { names[found] or "", name }
          table.sort(two)
          return false, miss_of("type", ("holds both %s and %s, which tell different records apart; keep one"):format(
            quoted(two[1] or ""), quoted(two[2] or "")))
        end
        found = i
      end
    end
    if found ~= nil then return true, found end
    local fields: mut {string} = {}
    for i, name in ipairs(names) do
      fields[i] = name
    end
    table.sort(fields)
    for i, name in ipairs(fields) do
      fields[i] = quoted(name)
    end
    return false, miss_of("type", "want a record with one of the fields " .. table.concat(fields, ", "))
  end,
}

local STRING_SPEC: Shape.Spec<string> = {
  check = function(value: any): (true, string) | (false, Shape.Miss)
    if value is string then return true, value end
    return false, mismatch("type", "string", value)
  end,
}
local NUMBER_SPEC: Shape.Spec<number> = {
  check = function(value: any): (true, number) | (false, Shape.Miss)
    if value is number then return true, value end
    return false, mismatch("number", "number", value)
  end,
}
local INTEGER_SPEC: Shape.Spec<integer> = {
  check = function(value: any): (true, integer) | (false, Shape.Miss)
    if value is integer then return true, value end
    if value is number then
      local whole = math.tointeger(value)
      if whole ~= nil then return true, whole end
      return false, miss_of("integer", "want integer, got " .. shown(value))
    end
    return false, mismatch("integer", "integer", value)
  end,
}
local BOOLEAN_SPEC: Shape.Spec<boolean> = {
  check = function(value: any): (true, boolean) | (false, Shape.Miss)
    if value is boolean then return true, value end
    return false, mismatch("boolean", "boolean", value)
  end,
}

local ANY_SPEC: Shape.Spec<any> = {
  check = function(value: any): (true, any) | (false, Shape.Miss)
    if absent(value) then return false, missing() end
    return true, value
  end,
}

local LEAVES <const>: {string: function(value: any): Shape.Miss?} = {
  string = function(value: any): Shape.Miss?
    local fits, miss = STRING_SPEC.check(value)
    return if fits then nil else miss end
  end,
  number = function(value: any): Shape.Miss?
    local fits, miss = NUMBER_SPEC.check(value)
    return if fits then nil else miss end
  end,
  integer = function(value: any): Shape.Miss?
    local fits, miss = INTEGER_SPEC.check(value)
    return if fits then nil else miss end
  end,
  boolean = function(value: any): Shape.Miss?
    local fits, miss = BOOLEAN_SPEC.check(value)
    return if fits then nil else miss end
  end,
  any = function(value: any): Shape.Miss?
    local fits, miss = ANY_SPEC.check(value)
    return if fits then nil else miss end
  end,
}

--- The walk of a value that finds every miss in it.
local class Misses
  --- What it found so far.
  found: mut {Shape.Miss}
  --- The bytes of their paths and messages.
  mut bytes: integer
  --- Where it stands.
  steps: mut {string | integer}
  --- The field names of each record it met, in order.
  names: mut {Shape.Node: {string}}

  --- Whether it has found all it may.
  function full(self): boolean
    return #self.found >= MOST_MISSES or self.bytes > MOST_BYTES
  end

  --- Adds `miss` with steps relative to the current path. After the first miss, one that exceeds the byte limit ends
  --- the walk.
  function add(self, miss: Shape.Miss?)
    if miss == nil or self:full() then return end
    local whole: mut {string | integer} = {}
    table.move(self.steps, 1, #self.steps, 1, whole)
    table.move(miss.steps, 1, #miss.steps, #whole + 1, whole)
    self.bytes = self.bytes + #miss.message
    for _, step in ipairs(whole) do
      self.bytes = self.bytes + (if step is string then #step else 8 end)
    end
    if #self.found > 0 and self.bytes > MOST_BYTES then return end
    self.found[#self.found + 1] = { code = miss.code, message = miss.message, steps = whole }
  end

  --- Returns the field names of `node`, sorted once per walk.
  function names_of(self, node: Shape.Node): {string}
    local held = self.names[node]
    if held ~= nil then return held end
    local names: mut {string} = {}
    for name in pairs(node.fields or {}) do
      names[#names + 1] = name
    end
    table.sort(names)
    self.names[node] = names
    return names
  end

  --- Gathers misses from `value` of shape `of`, one `step` deeper.
  function below(self, step: string | integer, of: Shape.Node, value: any)
    self.steps[#self.steps + 1] = step
    self:gather(of, value)
    self.steps[#self.steps] = nil
  end

  --- Adds the misses that [`Shape.Spec.misses`] finds in `value` of shape `node` at the current path.
  function gather(self, node: Shape.Node, value: any)
    if node.optional and absent(value) then return end
    local kind = node.kind
    if kind == "one_of" then
      local names: mut {string} = {}
      for _, each in ipairs(node.values or {}) do
        if rawequal(each, value) then return end
      end
      for _, each in ipairs(node.values or {}) do
        names[#names + 1] = tostring(each)
      end
      self:add(BUILD.not_one_of(value, table.unpack(names)))
    elseif kind == "record" then
      local fields = node.fields or {}
      local names = self:names_of(node)
      local fits, t = BUILD.object(value, names, "plain")
      if not fits then
        self:add(t)
        return
      end
      if node.strict == true then
        for _, miss in ipairs(unknown_keys(t, names, MOST_MISSES)) do
          self:add(miss)
          -- A non-string key fails the record at its own path.
          if #miss.steps == 0 then return end
        end
      end
      for _, name in ipairs(names) do
        if self:full() then return end
        self:below(name, fields[name]!, rawget(t, name))
      end
    elseif kind == "list" then
      local fits, held = listed(value)
      if not fits then
        self:add(held)
        return
      end
      local after = 0
      for i = 1, held.count do
        if self:full() then return end
        local k = index_at(held, i)
        if k > after + 1 then self:add(under(missing(), after + 1)) end
        after = k
        local element = rawget(held.t, k)
        -- A list holds no missing element.
        if absent(element) then
          self:add(under(missing(), k))
        else
          self:below(k, node.of!, element)
        end
      end
    elseif kind == "map" then
      local fits, held = mapped(value)
      if not fits then
        self:add(held)
        return
      end
      for _, k in ipairs(held.keys) do
        if self:full() then return end
        if k is string then self:below(k, node.of!, rawget(held.t, k)) end
      end
    elseif kind == "union" then
      local fits, arm = BUILD.arm(value, node.by or {})
      if not fits then
        self:add(arm)
        return
      end
      self:gather(node.arms![arm]!, value)
    else
      self:add(LEAVES[kind]!(value))
    end
  end
end

--- Returns a copy of `node` where it and every record below it refuse unknown keys.
local function strict_node(node: Shape.Node): Shape.Node
  local fields: {string: Shape.Node}? = nil
  if node.fields ~= nil then
    local own: mut {string: Shape.Node} = {}
    for name, field in pairs(node.fields) do
      own[name] = strict_node(field)
    end
    fields = own
  end
  local of = node.of
  local arms: {Shape.Node}? = nil
  if node.arms ~= nil then
    local own: mut {Shape.Node} = {}
    for i, arm in ipairs(node.arms) do
      own[i] = strict_node(arm)
    end
    arms = own
  end
  return {
    kind = node.kind, optional = node.optional, of = if of ~= nil then strict_node(of) else nil end, fields = fields,
    strict = if node.kind == "record" then true else node.strict end, values = node.values, arms = arms, by = node.by,
    about = node.about,
  }
end

--- The record's spec for `strict`, over what the build generated, with the node that describes it.
local function spec_for<T>(make: function(mode: Shape.Mode): Shape.Spec<T>, node: Shape.Node, mode: Shape.Mode):
    Shape.Spec<T>
  local made = make(mode)
  -- The node does not say which values a lenient check passes over.
  if mode == "lenient" then
    return { check = made.check, describe = function(): Shape.Node return node end }
  end
  return { check = made.check, describe = function(): Shape.Node return node end,
    misses = function(value: any): {Shape.Miss}
      local out: mut {Shape.Miss} = {}
      local walk: Misses = { found = out, bytes = 0, steps = {}, names = {} }
      walk:gather(node, value)
      return out
    end }
end

local function typed_strict<T is Some>(self: Shape.Typed<T>): Shape.Typed<T>
  if self.lenienter == self then
    error("shape: " .. self.name .. " is lenient, and a record is not strict as well", 2)
  end
  local held = self.stricter
  if held ~= nil then
    return held
  end
  local node = strict_node(self.node)
  local strict: Shape.Typed<T> = {
    name = self.name, spec = spec_for(self.make, node, "strict"), make = self.make, node = node, into = typed_into,
    decode_into = typed_decode_into, strict = typed_strict, lenient = self.lenient,
  }
  -- A strict record made strict again is itself; kept, so that a call per request builds nothing.
  strict.stricter = strict
  self.stricter = strict
  return strict
end

local function typed_lenient<T is Some>(self: Shape.Typed<T>): Shape.Typed<T>
  if self.stricter == self then
    error("shape: " .. self.name .. " is strict, and a record is not lenient as well", 2)
  end
  local held = self.lenienter
  if held ~= nil then
    return held
  end
  local lenient: Shape.Typed<T> = {
    name = self.name, spec = spec_for(self.make, self.node, "lenient"), make = self.make, node = self.node,
    into = typed_into, decode_into = typed_decode_into, strict = typed_strict, lenient = typed_lenient,
  }
  lenient.lenienter = lenient
  self.lenienter = lenient
  return lenient
end

local function record_of<T is Some>(name: string, make?: function(mode: Shape.Mode): Shape.Spec<T>, node?: Shape.Node):
    Shape.Typed<T>
  if make == nil or node == nil then
    error(("shape: record_of(%q) was not resolved: the build writes a record's check from a call written as " ..
      "Shape.record_of(\"Name\") in a module it compiles, so an aliased or computed call, a chunk loaded by " ..
      "hand, and a script run with --standalone have none for it; call Shape.record_of(\"Name\") directly " ..
      "under a build, or run the script as `cosmic script.tl`"):format(name), 2)
  end
  return {
    name = name, spec = spec_for(make, node, "plain"), make = make, node = node, into = typed_into,
    decode_into = typed_decode_into, strict = typed_strict, lenient = typed_lenient,
  }
end

--- The module: its constants are fixed here, in the one literal, so that no importer can replace a check the generated
--- code reads.
local exported: Shape = {
  string = STRING_SPEC, number = NUMBER_SPEC, integer = INTEGER_SPEC, boolean = BOOLEAN_SPEC, any = ANY_SPEC,
  build = BUILD, into = into, decode_into = decode_into, list = list, sparse_list = sparse_list, map = map,
  optional = optional, one_of = one_of, record_of = record_of, MOST_MISSES = MOST_MISSES,
}

return exported
