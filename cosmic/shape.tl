--- Checks a decoded value against a declared shape, and hands it back as
--- a typed record. What `cosmic.json` decodes, or a loaded chunk returns,
--- is `any`, and reading a field from it costs a cast that nothing checks.
--- `into` walks the value against a [`Spec`] once, and returns a new value
--- holding what the spec names and nothing else, so every read after it is
--- an ordinary typed read. A `Spec<T>` is the shape of a `T`. The functions
--- that build one give it the type of the check they make, so `into`
--- returns a `T`, with no annotation between the two.
---
--- A record's spec is made by [`record_of`], which the build reads off the
--- record's own declaration, so a field added to the record is checked
--- from then on. Its parts are built from the others: `list`, `map`,
--- `optional`, [`one_of`], [`sparse_list`], and the leaves `string`, `number`,
--- `integer`, `boolean` and `any`.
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
--- A field that is one of several records has a shape where each record
--- requires a field no other declares: the value is the record whose
--- field it holds, and `is` tells them apart after `into`
--- (`grants: {Path | Calls}`, where only `Path` declares `path` and only
--- `Calls` declares `calls`). Any other union of more than one type is
--- refused when the module is built. Write it as a tagged record, with a
--- `kind` enum and an optional field for each kind, and test `kind` after
--- `into`:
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
--- An array holds every index from 1, so a list that may have a missing
--- element is not a `{T}`: `list(optional(x))` does not compile
--- (`array_of_optional`), and [`sparse_list`] returns `{integer: T}`.
---
--- A record's check is generated, not walked. For each record that
--- [`record_of`] names, the build writes a Teal function that builds the record
--- field by field, from the checks of its fields' types. So the checker types
--- it as any other code, and a hand-written one must return a `T` or fail to
--- compile.
---
--- The rules, fixed here:
---
--- - The result is a copy. A record keeps only the fields its spec
---   names, so a key the payload grew is dropped rather than refused
---   ([`Typed.strict`] refuses it instead), and the value handed in is
---   never written to.
--- - JSON is the decoder in mind. A missing key and [`Json.null`], which
---   `Json.decode(text, { null_value = Json.null })` puts where the text
---   says `null`, are the same thing: `optional` admits either and
---   returns nil. A list returns a JSON array ([`Json.is_array`]), so an
---   empty one encodes as `[]`, and a map or record refuses one.
--- - Nothing is converted, with one exception: `integer` takes a float
---   with no fraction, like the `8080.0` another language's encoder
---   writes, and returns the integer. `number` refuses `"1"`.
--- - A failure names the first value that does not fit by its path from
---   the root `$`, list indices counted from 0 as the JSON document
---   counts them: `$.rows[1].id: want string, got integer`. A key that
---   is not an identifier is quoted as JSON quotes it, `$["a b"]`, and
---   a value that is not there, or [`Json.null`], is `$.rows[1].id: missing`. A failure of
---   [`record_of`]'s `into` starts with the record's name, as
---   `Envelope: $.rows[1].id: missing`. A record's
---   fields and a map's keys are reported in byte order, and a list's
---   elements in index order, so the same value
---   always reports the same failure. Only the first is returned: a
---   config file whose author wants every mistake sees them one at a
---   time, re-running after each fix. [`Spec.misses`] finds them all.
--- - `into` never raises on a value, whatever it holds.
---
--- [`Typed.lenient`] reads a payload of a service that is not the
--- program's own as far as it fits:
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
  type Table = {any: any} -- declared: key_type

  --- How a record's check reads what it is given: "plain" as [`record_of`] returns it, "strict" refusing a key the
  --- record does not name ([`Typed.strict`]), "lenient" passing over what does not fit where it can ([`Typed.lenient`]).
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

  --- What the build read of a record's declaration, for what needs its structure: [`Input.bind_strings`] binds the
  --- fields of a record from flat strings and [`Typed.strict`] describes a strict one. It checks nothing: a [`Spec`]'s
  --- `check` does, and runs over whatever is bound last.
  record Node
    --- Which check this node is.
    kind: Shape.Kind
    --- Whether a missing value satisfies it.
    optional: boolean
    --- The element's node, for "list" and "map".
    of?: Node
    --- The fields' nodes, for "record".
    fields?: {string: Node}
    --- Whether a key `fields` does not name is refused, for "record".
    strict?: boolean
    --- The values admitted, for "one_of".
    values?: {string | number | boolean}
    --- The records a "union" is one of, each told by the field of `by` at its index, which only it declares.
    arms?: {Node}
    --- For "union", the field that tells each of `arms`: a value is the one whose field it holds, and one that holds
    --- none or two is refused.
    by?: {string}
  end

  --- What a [`Miss`] is about, named as [`cosmic.web`] names the error of a form's field: "required" for a missing value,
  --- "unknown" for a key a strict record does not name, "integer", "number", "boolean" and "one_of" for a value that is
  --- not what the shape of that name admits, and "type" for one that is of another kind than its shape.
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
    --- The steps from the value checked to the one that does not fit: a member's name, or an element's index from 1, as
    --- [`Json.pointer`] takes them. Whatever checks a value inside another puts its own step first.
    steps: {string | integer}
  end

  --- A shape, and the type `T` of what it checks: a value that passes it is a `T`. It is a check, and nothing else:
  --- `check` returns a `T` or why the value is not one, so a spec written by hand is a function the checker holds to its
  --- type, and `T` is true of whatever it passes. The functions below build one from another's check, so `T` follows
  --- from how it was built, and [`into`] returns it with no annotation to disagree. A record's spec is made by
  --- [`Shape.record_of`], from the record's own declaration.
  record Spec<T>
    --- `value` checked: true and it as a `T`, or false and the first thing that did not fit. A missing value (nil or
    --- [`Json.null`]) gets true and nil from an optional spec, and a "required" miss from any other.
    check: function(value: any): (true, T) | (false, Shape.Miss)
    --- The node of a record's spec, for what reads its structure. It only advises: what those return is run through
    --- `check` last, so a `describe` that lies cannot make a value of the wrong type.
    describe?: function(): Node
    --- Everything in `value` that `check` refuses, in the order it looks, so that the first is the one `check` returns;
    --- none where it fits. At most [`Shape.MOST_MISSES`], and fewer where their paths and messages are long, since a map's
    --- key in each path is the value's own text. A record's plain and strict specs have it; a lenient one, which passes
    --- over what it can, does not. It walks all of the value, which costs a few times what
    --- `check` does with one that fits: call it once `check` has refused.
    misses?: function(value: any): {Shape.Miss}
  end

  --- A [`Spec`] and the record `T` it was built from, which [`record_of`] returns. Its `into` and [`decode_into`] return a `T`.
  record Typed<T is Some>
    --- The record's shape: what [`record_of`] builds for the fields it declares.
    spec: Spec<T>
    --- The record's name, as [`record_of`] was given it. A failure of
    --- `into` or [`decode_into`] starts with it: `Envelope: $.items[3].name: missing`.
    name: string
    --- The record's check in each [`Mode`]; what the build generated for it.
    make: function(mode: Shape.Mode): Spec<T>
    --- What the build read of the record's fields.
    node: Node
    --- [`into`] over `spec`, returning a `T`.
    into: function(self: Typed<T>, value: any): (T) | (nil, Failure)
    --- [`decode_into`] over `spec`, returning a `T`.
    decode_into: function(self: Typed<T>, text: string, opts?: Json.DecodeOptions): (T) | (nil, Failure)
    --- This record's shape, refusing every key a record in it does not name (`{"prot": 8080}` fails with `$.prot: unknown
    --- key` where the record has `port`), for a config file where a misspelled key should fail rather than vanish.
    strict: function(self: Typed<T>): Typed<T>
    --- The result of `strict`, kept by it.
    mut stricter?: Typed<T>
    --- This record's shape, passing over what does not fit where it can, in it and in every record below it: an
    --- optional field that does not fit reads as nil, a list keeps the elements that fit and a map the values that fit,
    --- and a required field that is missing or does not fit fails the record, or drops it from a list or map it is
    --- in. A list's elements kept are numbered from 1 again, so an index no longer names the payload's element.
    --- Nothing is converted: a `"3"` does not fit an integer here either. A record is lenient or strict, not both:
    --- `lenient` of a strict record raises, as `strict` of a lenient one does.
    lenient: function(self: Typed<T>): Typed<T>
    --- The result of `lenient`, kept by it.
    mut lenienter?: Typed<T>
  end

  --- What the code the build generates for [`record_of`] calls. Nothing else has a use for them.
  record Build
    --- `value` as the table of a record of `names`, or false and why it is none: a missing value, a value that is no
    --- table or is a JSON array, and, in the "strict" mode, a key the record does not name.
    object: function(value: any, names: {string}, mode: Shape.Mode): (true, Shape.Table) | (false, Shape.Miss)
    --- [`Shape.optional`] in `mode`; in "lenient", a value `of` refuses reads as nil.
    optional: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<A?>
    --- [`Shape.list`] in `mode`; in "lenient", an element that `of` refuses or reads as nothing is dropped.
    list: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{A}>
    --- [`Shape.map`] in `mode`; in "lenient", a value that `of` refuses or reads as nothing is dropped.
    map: function<A>(mode: Shape.Mode, of: Spec<A>): Spec<{string: A}>
    --- The field `name` of the table `object` returned.
    get: function(t: Shape.Table, name: string): any
    --- `miss`, of the value one `step` inside another, as the other's.
    under: function(miss: Shape.Miss, step: string | integer): Shape.Miss
    --- The miss of an enumeration, as [`one_of`] words it.
    not_one_of: function(value: any, ...: string): Shape.Miss
    --- The arm of a union that `value` is: the index in `names` of the first field it holds, each a field one
    --- record alone declares; false and why where it is no table, a JSON array, or holds none or two of them.
    arm: function(value: any, names: {string}): (true, integer) | (false, Shape.Miss)
  end

  --- The most that [`Spec.misses`] returns (100), however much of a value does not fit.
  MOST_MISSES: integer

  --- `value` checked against `spec`, as a new value holding what the spec
  --- names. nil and the first thing that did not fit, named by its path,
  --- when it does not. The result's type is the spec's, which follows from
  --- how the spec was built. A spec whose value may
  --- be nil ([`optional`], `any`) does not compile here, since nil says the
  --- value did not fit: call its `check`.
  --- @param value any The decoded value
  --- @param spec Spec<T> The shape it must have
  --- @return T The value, typed
  --- @return Failure What did not fit
  into: function<T is Some>(value: any, spec: Spec<T>): (T) | (nil, Failure)

  --- The JSON `text` holds, checked against `spec` as `into` does. nil and
  --- a [`Failure`] when it does not: [`Json.decode`]'s own, which names
  --- the line and column, when the text is not JSON, or `into`'s, naming
  --- the path to the first value that does not fit, when it is JSON of
  --- another shape. `opts` are [`Json.decode`]'s, forwarded as they are
  --- (`json5`, `null_value`, `max_depth`). The result's type is the spec's,
  --- as `into`'s is. Text that is `null` decodes to [`Json.null`], a
  --- missing value, so it returns nil and `$: missing`.
  ---
  ---     local SERVER <const> = Shape.record_of("Server")
  ---     local server, err = decode_into(text, SERVER.spec)
  ---     -- server.port == 8080; with "port": "x", err.message is
  ---     -- '$.port: want integer, got string'
  --- @param text string The JSON text
  --- @param spec Spec<T> The shape it must have
  --- @param opts Json.DecodeOptions What [`Json.decode`] takes
  --- @return T The value, typed
  --- @return Failure What was wrong with the text
  decode_into: function<T is Some>(text: string, spec: Spec<T>, opts?: Json.DecodeOptions): (T) | (nil, Failure)

  --- A list whose every element has shape `of`: a table whose every key
  --- is a positive integer, the empty table included, returned as `{A}`. An index
  --- missing below the highest is a missing element, and so is one that `of` reads as nothing: a list of optional
  --- elements has holes, which an array cannot hold, so `list(optional(x))` does not compile
  --- (`array_of_optional`) and fails at run time where an element is missing. [`sparse_list`] types it as `{integer: A}`.
  --- The result is marked a JSON array, so an empty one still encodes as `[]`.
  --- @param of Spec<A> Each element's shape
  --- @return Spec<{A}> The list's shape
  list: function<A>(of: Spec<A>): Spec<{A}>

  --- A list whose elements may be missing or [`Json.null`], returned as a map from each index that is there:
  --- `[1, null, 3]` against `sparse_list(Shape.optional(Shape.integer))` is `{[1] = 1, [3] = 3}`. The result is marked
  --- a JSON array of that length ([`Json.with_holes`]). `{integer: A}` is a map, so a read of an index is optional.
  --- @param of Spec<A?> The shape of each element, an optional one
  --- @return Spec<{integer: A}> The list's shape
  sparse_list: function<A>(of: Spec<A?>): Spec<{integer: A}>

  --- A table whose every key is a string and every value has shape `of`,
  --- the empty table included. The values are checked in no fixed order, and
  --- the failure is that of the first key in byte order.
  --- @param of Spec<A> Each value's shape
  --- @return Spec<{string: A}> The map's shape
  map: function<A>(of: Spec<A>): Spec<{string: A}>

  --- The shape `of`, which a missing value, or [`Json.null`], also
  --- satisfies; either reads back as nil.
  --- @param of Spec<A> The shape a present value must have
  --- @return Spec<A?> The optional shape
  optional: function<A>(of: Spec<A>): Spec<A?>

  --- Exactly one of `values`, compared with `==`: the members of an
  --- enumeration, such as `Shape.one_of("debug", "info", "warn")`.
  --- Raises when given none.
  --- @param ... string The values admitted
  --- @return Spec<string> The enumeration's shape
  one_of: function(...: string): Spec<string>

  --- The check of the Teal record `name`, written by the build off the record's own declaration and returned with the
  --- record's type, so a record and its shape are one declaration: `into` and [`decode_into`] return a `T`, and no
  --- annotation can say another.
  ---
  ---     local record Server
  ---       host: string
  ---       port: integer?
  ---     end
  ---     local SERVER <const> = Shape.record_of("Server")
  ---     local server, err = SERVER:into(decoded)
  ---
  --- `name` is a string literal: `Record` for a record declared above the
  --- call, in a block the call is in (a test's, or an example's, too), or
  --- `module.Record` for one declared inside the module `module`'s record,
  --- which the calling module requires at its top level. A record may hold
  --- strings, integers, numbers, booleans and `any`; arrays and
  --- string-keyed maps of those; an enum; records of those; and a field typed
  --- `T | nil`, which may be missing. A JSON object inside the payload, such as
  --- `{"cfg": {"x": 2}}`, is a field typed by another record (`cfg: Settings`),
  --- with both records declared at the module's top level: the check the build
  --- writes there cannot name a record that a function declares. A union of records each told by a field it alone
  --- declares is the one whose field the payload holds. A function, any other union of more
  --- than one type, a generic, an interface and a record that holds itself
  --- are refused when the module is built, naming the field. A field of type
  --- `any` may be missing, since `any` holds nil: a payload that
  --- lacks its key is accepted and the field is nil, where a field of any other
  --- type must be there. To refuse a missing key, test the field after `into`.
  --- The record keeps its fields only: a key the payload grew is dropped.
  ---
  --- The build, not the program, writes the check: it puts after `name` a function
  --- that builds the record and the node that describes its fields, which are `make` and
  --- `node` (write neither). Anything a program passes there is a function the
  --- checker types, so it returns a `T` or does not compile; a call the build did
  --- not complete (through another name, with a computed name, in a chunk loaded
  --- by hand, or in a script run with `--standalone`, which has no build) raises
  --- here. Such a script runs as `cosmic script.tl`, which builds the tree around it.
  --- @param name string The record, as a string literal
  --- @param make function(mode: Mode): Spec<T> What the build wrote
  --- @param node Node What the build read off the record
  --- @return Typed<T> The spec and the record it checks
  record_of: function<T is Some>(name: string, make?: function(mode: Mode): Spec<T>, node?: Node): Typed<T>

  --- What the generated code calls.
  build: Build

  --- Any string.
  string: Spec<string>
  --- Any number, integer or float.
  number: Spec<number>
  --- An integer, or a float with no fractional part that fits in one,
  --- which reads back as that integer.
  integer: Spec<integer>
  --- true or false.
  boolean: Spec<boolean>
  --- Anything but a missing value, unchecked and not copied.
  any: Spec<any>
end

local quoted = FieldPath.quote

local MOST_MISSES <const> = 100
--- The bytes of paths and messages past which [`Shape.Spec.misses`] looks for no more.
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
  -- A copy: a spec written by hand may answer one miss each time.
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

--- What a value is, for a message: the Lua type, with integer and float
--- told apart, and arrays and big numbers ([`Json.Number`]) by their JSON
--- names.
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

--- A value, spelled out for a message about which one it was.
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

--- What `values` ask for, for a message.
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
local function least_refused(t: {any: any}, good: function(any): boolean): any -- declared: key_type
  local least: any = nil -- checked: any_use
  for k in next, t do
    if not good(k) and (least == nil or key_before(k, least)) then least = k end
  end
  return least
end

--- The miss of a container of `kind` that holds a key it refuses.
local function refusal(kind: string, key: any): Shape.Miss
  return miss_of("type", ("want %s, got %s"):format(kind, key_named(key)))
end

--- What a strict record of `names` refuses in `t`, before any field is looked at: a key that is not a string, named
--- where the record stands, or else the string keys it does not name, in byte order, each named where that key is
--- (`$.prot: unknown key`), at most `most` of them. A key that is not a string takes precedence, so a strict record
--- fails where it stands or at its keys.
local function unknown_keys(t: {any: any}, names: {string}, most: integer): {Shape.Miss} -- declared: key_type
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

--- `v` as the `T` the caller says. The one cast of the module, for [`Shape.list`], which types as an array the dense table of
--- what its element spec checked, before [`Json.array`] marks it.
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

--- How many elements `t` holds, where its keys are 1 to that and a walk meets them in order, as it does those of an
--- array that [`Json.decode`] or a loop filled; nil where the walk meets any other key, which tells nothing of `t`.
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

--- The elements of the list `value`, each checked by `of`, in index order: a map from each index there is,
--- and the first missing index below the highest (a hole) when `sparse` is false.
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

--- `of`, reading as nothing where it refuses a value: a lenient record's field, element or value that does not
--- fit is passed over rather than failing what holds it.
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

--- The miss of a `value` that is none of an enumeration's, which `want` spells.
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

  --- Adds `miss`, whose steps lead on from where the walk stands; one after the first that is too long ends the walk.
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

  --- The field names of the record `node`, sorted once a walk.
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

  --- Gathers from `value`, one `step` further, of the shape `of`.
  function below(self, step: string | integer, of: Shape.Node, value: any)
    self.steps[#self.steps + 1] = step
    self:gather(of, value)
    self.steps[#self.steps] = nil
  end

  --- Adds what [`Shape.Spec.misses`] finds in `value`, of the shape `node`, which stands where the walk does.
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
          -- A key that is no name fails the record where it stands.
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

--- `node` and every record below it refusing a key it does not name.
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
