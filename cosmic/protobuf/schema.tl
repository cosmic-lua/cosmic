--- Declare a Protocol Buffers message once as a Teal record with field numbers, then read and write it as that
--- record. [`cosmic.protobuf`] provides the schemaless wire format. This module adds schemas, so a program that uses
--- only the wire codec does not carry it.
---
---     local Schema = require("cosmic.protobuf.schema")
---
---     local record Track
---       title?: string
---       seconds?: number
---       tags: {string}
---     end
---     local TRACK <const> = Schema.message_of("Track", { title = Schema.string(1), seconds = 2, tags = 3 })
---     local bytes = assert(TRACK:encode({ title = "Blue", seconds = 215.5, tags = { "jazz" } }))
---     local track = assert(TRACK:decode(bytes))
---
--- The build generates a message's reader and writer from the record declaration and the table passed to
--- [`message_of`]. As a result, `decode` returns the record and `encode` takes a record literal.
---
--- A bare field number uses the default encoding for the field's type, and a helper chooses another:
---
--- - `integer`: a varint (`int32`, `int64`, `uint32` or `uint64`). Use [`sint`], [`fixed32`], [`fixed64`],
---   [`sfixed32`] or [`sfixed64`] for the other encodings.
--- - `number`: a double. Use [`float`] for a float.
--- - `boolean`: a bool.
--- - `string`: arbitrary bytes (`bytes`). Use [`string`] to require UTF-8 (a `.proto` `string`).
--- - an enum: use [`enum`] with the codec returned by [`enum_of`].
--- - a record: use [`message`] with the codec returned by [`message_of`], or [`self`] for the record itself.
--- - `{T}`: a repeated field using `T`'s encoding, written as one field per element and read either packed or
---   unpacked. `{ packed = true }` writes numbers, booleans and enums packed.
--- - [`Unknown`]: holds what the record keeps of a message without understanding it. It takes no field number.
---
--- Presence follows the field's declaration:
---
--- - `f?: T` is nil when absent and is not written when nil.
--- - `f: T` is required: `decode` fails if it is absent, and `encode` always writes it.
--- - `f: {T}` is an empty array when absent, and `f?: {T}` is nil.
--- - `{ implicit = true }` on `f: T` matches proto3 implicit presence: an absent field reads as zero, `""` or false,
---   and that value is not written.
--- - `{ default = 0 }` on `f: T` reads an absent field as the default, like proto2 `[default = 0]`. Unlike proto2,
---   which has presence, the field is always written, including the default value. The default must be a literal of
---   the field's type: an integer, a number, a boolean or a string.
---
--- A record with an [`Unknown`] field keeps data it does not understand, so decoding, editing a field and re-encoding
--- loses nothing of the rest. It keeps three things:
---
--- - a field whose number is not in the schema
--- - a known field that arrives with another wire type
--- - an enum value whose number is not in the enum
---
--- A wrong wire type or unknown enum value leaves an optional field nil and is written back while that field stays
--- nil. In a repeated field, it is always written back. On a required field (`f: T`), which cannot be nil, either
--- causes `decode` to fail. However, a wrong wire type does not fail when the field has a default: the field reads as
--- its default, and the kept data is not written back because the field itself is written. A record with no
--- [`Unknown`] field drops unknown field numbers and unknown enum values, and fails `decode` on a wrong wire type.
---
--- Calling `decode` with `{ lenient = true }` ([`DecodeOptions`]) skips any known field that arrives with another
--- wire type, in the message and every nested message, and reads the rest, as the reference implementations do. The
--- skipped field reads as absent: nil, its default, or zero when `implicit`. Use this when a schema may be wrong
--- about a field, such as one worked out from what a device sends. The reference implementations keep such a field as
--- unknown. Here, a record with no [`Unknown`] field drops it and does not write it back, and a record with
--- [`Unknown`] keeps it as it does without `{ lenient = true }`. A required field with no default still fails
--- `decode`.
---
--- `decode` never raises for any bytes. It returns nil and a failure for the first mismatch, with its field path from
--- the root: `protobuf: Album.tracks[2].title (field 1): not UTF-8`. It uses the wire codec's bounds
--- ([`Protobuf.Options`]) and raises if a bound is not an integer of 1 or more, as [`Protobuf.decode`] does. `encode`
--- returns nil and a failure for a record the schema cannot write, such as an integer outside a `fixed32`. A record
--- that references itself through its own fields (which `decode` never returns) has no valid encoding, and `encode`
--- on one does not return.
--- @public
--- @computes

local Failure = require("cosmic.failure")
local Protobuf = require("cosmic.protobuf")

local record Schema
  --- What a field's entry may say beside its number.
  record Options
    --- Write a repeated field of numbers, booleans or enums packed (default false).
    packed?: boolean
    --- Read an absent field as zero, `""` or false, and do not write that value (default false).
    implicit?: boolean
    --- Value an absent field declared `f: T` reads as. The field is always written. Must be a literal of the field's
    --- type written in the call: an integer, a number, a boolean or a string (default none: the field must be
    --- present). The build reads it from the call.
    default?: number | boolean | string
  end

  --- Options for a codec's `decode`. Every field is optional.
  record DecodeOptions
    --- How deep messages may nest, as [`Protobuf.Options`]' `max_depth`.
    max_depth?: integer
    --- How many fields one message may hold, as [`Protobuf.Options`]' `max_fields`.
    max_fields?: integer
    --- Skip a field with a named number and a different wire type, in this message and every message it holds
    --- (default false). Without this option, `decode` fails. A record that keeps what it does not understand holds
    --- such a field either way.
    lenient?: boolean
  end

  --- A field's entry in the table of [`message_of`]: its number and encoding. The build reads the call (such as
  --- `Schema.float(6)`) written directly in that table. A program has no other use for it.
  record Entry
    --- The field's number.
    number: integer
  end

  --- What a record keeps of a message without understanding it, as a field of this type. Nil where a message
  --- held nothing of the kind.
  record Unknown
    --- The fields whose numbers the record's call does not name, in the order of the bytes.
    fields: {Protobuf.Field}
    --- Fields with a named number that were set aside: a different wire type than its encoding, or an enum number the
    --- enum does not name. Each is written back while its field is nil.
    held: {Protobuf.Field}
  end

  --- A message as the wire codec read it, which a codec's `read` takes.
  type Message = Protobuf.Message

  --- Why a message was not read or written, which a codec's methods return.
  type Failed = Failure

  --- An enum and its numbers, which [`enum_of`] returns.
  record Enum<E>
    --- Returns the value for `number`, or nil if `number` is nil or the enum has no value for it.
    name: function(number: integer?): E?
    --- Returns the number for `value`.
    number: function(value: E): integer
  end

  --- A message's reader and writer, which [`message_of`] returns.
  record Codec<T is Some>
    --- The record's name, as [`message_of`] was given it.
    name: string
    --- Returns the bytes of `value`, or nil and a failure if the schema cannot write it.
    encode: function(self: Codec<T>, value: T): (string) | (nil, Failure)
    --- Decodes a message from `bytes`, which may come from anywhere. Returns the message, or nil and a failure for
    --- the first thing that did not fit. Never raises for any bytes.
    decode: function(self: Codec<T>, bytes: string, opts?: DecodeOptions): (T) | (nil, Failure)
    --- Generated reader for the record. Returns the decoded record for `message`, or nil and a failure with no root,
    --- a path from this message, and a reason. `lenient` matches [`DecodeOptions`]' `lenient` (default false).
    read: function(message: Protobuf.Message, lenient: boolean): (T) | (nil, Failure)
    --- Generated writer for the record. Returns the bytes of `value`, or nil and a failure with no root. When `into`
    --- (the enclosing message's writing) is given, writes the fields into `into` in place and returns "".
    write: function(value: T, into?: Writing): (string) | (nil, Failure)
  end

  --- What the build wrote of a record's fields, made once for the codec.
  record Plan
    --- Each named number's wire type, plus 8 where a packed field of that number fits too.
    wires: {integer: integer}
    --- Each named number's field.
    names: {integer: string}
    --- The named numbers, least first.
    numbers: {integer}
    --- Each named number's allowed wire types, in the form [`Protobuf.Message`]'s `unfit` takes. A field with another
    --- wire type or an unnamed number is one the record does not understand.
    fits: {integer: integer}
  end

  --- One message being read by the code the build wrote.
  record Reading
    --- The message as the wire codec read it.
    message: Protobuf.Message
    --- Whether the record keeps what it does not understand.
    keeps: boolean
    --- Whether to skip a field with a named number and a different wire type, in this message and every message it
    --- holds.
    lenient: boolean
    --- What becomes the record's [`Unknown`]: its `fields`.
    unknown: mut {Protobuf.Field}
    --- What becomes the record's [`Unknown`]: its `held`.
    held: mut {Protobuf.Field}
    --- The first thing that did not fit, as a path and a reason, or "".
    mut bad: string
  end

  --- One message being written by the code the build wrote.
  record Writing
    --- The fields written so far.
    writer: Protobuf.Writer
    --- The first thing that could not be written, or "".
    mut bad: string
    --- How many embedded messages are open in the writer, each being written in place.
    mut depth: integer
  end

  --- Helpers called by the code the build generates for [`message_of`]. Nothing else uses them.
  record Build
    --- Builds a plan for a codec's reader. `wires` maps each named number to its wire type (plus 8 if a packed field
    --- also fits), and `names` maps each number to its field name.
    plan: function(wires: {integer: integer}, names: {integer: string}): Plan
    --- Starts a reading of `message`. `enums` maps each enum field number to a function that reports whether the enum
    --- names a number. If `keeps` is true, fields the record does not understand are set aside. Otherwise, a named
    --- number with a different wire type records a failure unless `lenient` is true.
    open: function(message: Protobuf.Message, plan: Plan, enums: {integer: function(integer): boolean},
      keeps: boolean, lenient: boolean): Reading
    --- Returns `value` for a required field. If `value` is nil, records a failure in `r` and returns `zero`.
    need: function<V>(r: Reading, number: integer, field: string, value: V?, zero: V): V
    --- Returns a UTF-8 field's text, or nil if absent. Records a failure in `r` if the bytes are not valid UTF-8.
    text: function(r: Reading, number: integer, field: string): string?
    --- An embedded message, read by `read`, or nil where the number has none.
    message: function<T is Some>(r: Reading, number: integer, field: string,
      read: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): T?
    --- Returns `named` for a required enum field. If the field is missing or the enum does not name its number,
    --- records a failure in `r` and returns `first` (a fallback enum value).
    need_enum: function<E>(r: Reading, number: integer, field: string, named: E?, first: E): E
    --- Returns `value`, or `zero` if `value` is nil. Used for a field without presence or a field with a default
    --- (passed as `zero`).
    or_zero: function<V>(value: V?, zero: V): V
    --- Returns why a required message is absent: the reading's failure if one is recorded, or a missing-field
    --- failure.
    missing: function(r: Reading, number: integer, field: string): Failure
    --- A repeated field of integers of that kind, packed or not.
    integers: function(r: Reading, number: integer, field: string, kind: string): {integer}
    --- A repeated `float` or `double`, packed or not.
    numbers: function(r: Reading, number: integer, field: string, kind: string): {number}
    --- A repeated field of any bytes.
    all_bytes: function(r: Reading, number: integer, field: string): {string}
    --- A repeated `bool`.
    bools: function(r: Reading, number: integer, field: string): {boolean}
    --- A repeated field held to UTF-8.
    texts: function(r: Reading, number: integer, field: string): {string}
    --- A repeated enum: the values the enum names, in order.
    enums: function<E>(r: Reading, number: integer, field: string, name: function(integer?): E?): {E}
    --- A repeated embedded message, each read by `read`.
    messages: function<T is Some>(r: Reading, number: integer, field: string,
      read: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): {T}
    --- `values`, or nil where it is empty: an optional repeated field.
    some: function<V>(values: {V}): {V}?
    --- What the record keeps, or nil where the message held nothing of the kind.
    unknown: function(r: Reading): Unknown?
    --- `value`, or nil and the reading's failure.
    done: function<T is Some>(r: Reading, value: T): (T) | (nil, Failure)

    --- Returns a writing state for a message. If `into` is given, returns `into` itself, whose writer already has the
    --- message open.
    writer: function(into?: Writing): Writing
    --- Writes a varint field when `value` is not nil. Each `put_` helper below works the same way: it does nothing
    --- for nil and records a failure in `w` if the kind cannot hold `value`.
    put_int: function(w: Writing, number: integer, value: integer?)
    --- A `sint`.
    put_sint: function(w: Writing, number: integer, value: integer?)
    --- A `bool`.
    put_bool: function(w: Writing, number: integer, value: boolean?)
    --- A `fixed32`, from 0 to 4294967295.
    put_fixed32: function(w: Writing, number: integer, value: integer?)
    --- An `sfixed32`, from -2147483648 to 2147483647.
    put_sfixed32: function(w: Writing, number: integer, value: integer?)
    --- A `fixed64` or an `sfixed64`.
    put_fixed64: function(w: Writing, number: integer, value: integer?)
    --- A `float`.
    put_float: function(w: Writing, number: integer, value: number?)
    --- A `double`.
    put_double: function(w: Writing, number: integer, value: number?)
    --- A field of any bytes.
    put_bytes: function(w: Writing, number: integer, value: string?)
    --- A field held to UTF-8.
    put_string: function(w: Writing, number: integer, value: string?)
    --- An enum, by its number.
    put_enum: function<E>(w: Writing, number: integer, value: E?, number_of: function(E): integer)
    --- An embedded message, written by `write`.
    put_message: function<T is Some>(w: Writing, number: integer, field: string, value: T?,
      write: function(T, into?: Writing): (string) | (nil, Failure))
    --- A repeated field of numbers of that kind: packed where `packed`, one field each otherwise.
    put_numbers: function(w: Writing, number: integer, kind: string, values: {number}?, packed: boolean)
    --- A repeated `bool`.
    put_bools: function(w: Writing, number: integer, values: {boolean}?, packed: boolean)
    --- A repeated field of any bytes.
    put_all_bytes: function(w: Writing, number: integer, values: {string}?)
    --- A repeated field held to UTF-8.
    put_all_strings: function(w: Writing, number: integer, values: {string}?)
    --- A repeated enum.
    put_enums: function<E>(w: Writing, number: integer, values: {E}?, number_of: function(E): integer,
      packed: boolean)
    --- A repeated embedded message, each written by `write`.
    put_messages: function<T is Some>(w: Writing, number: integer, field: string, values: {T}?,
      write: function(T, into?: Writing): (string) | (nil, Failure))
    --- Returns the written bytes, followed by what the record keeps: every unknown field and each held field not
    --- marked set in `present`. `present` holds every number the record names. If a field could not be written,
    --- returns nil and a failure with a path from this message (`.field` per level), `: `, and the reason.
    close: function(w: Writing, unknown?: Unknown, present?: {integer: boolean}): (string) | (nil, Failure)
  end

  --- Returns the codec for enum `name`. The build generates it from the enum's declaration and `numbers`, which maps
  --- each value to its number: `Schema.enum_of("Module.Kind", { Play = 1, Pause = 2 })`. Numbers may be zero or
  --- negative. The build refuses a value with no number, a number with no value, or two values with the same number.
  --- `name` must be a string literal, as in [`message_of`]. The build supplies the last two arguments; do not pass
  --- them.
  enum_of: function<E>(name: string, numbers: {string: integer}, name_of?: function(integer?): E?,
    number_of?: function(E): integer): Enum<E>

  --- Returns the codec for the Teal record `name`. The build generates it from the record's declaration and `fields`,
  --- which maps each field to its number or to an entry from a helper in this module.
  ---
  --- `name` is a string literal, read as in [`Shape.record_of`]: `Record` for a record declared above the call, or
  --- `module.Record` for one declared by a required module. `fields` is a table written in the call, with each key
  --- naming a field of the record. The build refuses, at the call site:
  ---
  --- - a field with no number, or a number with no field
  --- - a number used twice, outside 1 to 536870911, or in the reserved range 19000 to 19999
  --- - an encoding that does not fit the field's type
  --- - a field whose type has no encoding (a function, a union or a generic)
  --- - a field named by a keyword
  --- - a default on a field not declared `f: T` where `T` is a number, a boolean or a string
  --- - a default that is not a literal of the field's type (or not a valid `float` value)
  --- - a default combined with `implicit`
  --- - a record that is also an array or implements an interface
  --- - two records that hold each other
  --- - more than 150 required embedded messages
  --- - a repeated enum in a record that keeps what it does not understand (declare `{integer}`)
  ---
  --- A Lua function can capture at most 255 locals, and the record's reader captures each codec its fields reference.
  --- If a message has more embedded types than that, hold their codecs as fields of one record so they count as one
  --- capture.
  ---
  --- The build appends the write and read functions after `fields`; do not pass either. A call the build did not
  --- complete (through another name, in a chunk loaded by hand, or in the Lua `cosmic compile` writes) raises.
  message_of: function<T is Some>(name: string, fields: {string: integer | Entry}, write?: function(T, into?: Writing): (string) | (nil, Failure),
    read?: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): Codec<T>

  --- The field's own encoding, with options.
  field: function(number: integer, opts?: Options): Entry
  --- A `sint32` or `sint64`, for an `integer`.
  sint: function(number: integer, opts?: Options): Entry
  --- A `fixed32`, from 0 to 4294967295, for an `integer`.
  fixed32: function(number: integer, opts?: Options): Entry
  --- A `fixed64`, for an `integer`.
  fixed64: function(number: integer, opts?: Options): Entry
  --- An `sfixed32`, from -2147483648 to 2147483647, for an `integer`.
  sfixed32: function(number: integer, opts?: Options): Entry
  --- An `sfixed64`, for an `integer`.
  sfixed64: function(number: integer, opts?: Options): Entry
  --- A `float`, for a `number`.
  float: function(number: integer, opts?: Options): Entry
  --- A `string`, held to UTF-8 when read and when written, for a `string`.
  string: function(number: integer, opts?: Options): Entry
  --- An enum, by its codec.
  enum: function<E>(number: integer, codec: Enum<E>, opts?: Options): Entry
  --- An embedded message, by its codec.
  message: function<T is Some>(number: integer, codec: Codec<T>, opts?: Options): Entry
  --- An embedded message of the record the call is for: a message that holds itself.
  self: function(number: integer, opts?: Options): Entry

  --- What the generated code calls.
  build: Build
end

local LEN <const> = Protobuf.LEN

--- A failure of the field `field`, numbered `number`: its path and why.
local function trouble(field: string, number: integer, why: string): string
  return (".%s (field %d): %s"):format(field, number, why)
end

--- A wire codec's failure without the module's name, which the root's failure carries once.
local function bare(why: string): string
  return (why:gsub("^protobuf: ", ""))
end

local function fail(r: Schema.Reading, field: string, number: integer, why: string)
  if r.bad == "" then r.bad = trouble(field, number, why) end
end

--- A failure the wire codec returned for the field.
local function fail_wire(r: Schema.Reading, field: string, number: integer, why: string)
  fail(r, field, number, bare(why))
end

--- Records a failure below `field`, which may be an element (`tracks[2]`). `inner` is the failure from reading the
--- embedded message, giving its path and reason.
local function fail_below(r: Schema.Reading, field: string, inner: Failure)
  if r.bad == "" then r.bad = "." .. field .. inner.message end
end

--- Returns the bits of [`Protobuf.Message`]'s `wires` that fit a field whose entry in a plan's `wires` is `wire`.
local function fitting(wire: integer): integer
  local bits = 1 << (wire & 7)
  if wire >= 8 then bits = bits | (1 << LEN) end
  return bits
end

local MISFIT <const> = "its wire type does not match its encoding"

--- Shared empty list for readings of records that drop unknown fields. Nothing is ever put in it.
local NONE <const>: mut {Protobuf.Field} = {}

local function plan(wires: {integer: integer}, names: {integer: string}): Schema.Plan
  local numbers: mut {integer} = {}
  for number in pairs(wires) do
    numbers[#numbers + 1] = number
  end
  table.sort(numbers)
  local fits: mut {integer: integer} = {}
  for number, wire in pairs(wires) do
    fits[number] = fitting(wire)
  end
  return { wires = wires, names = names, numbers = numbers, fits = fits }
end

local function open(message: Protobuf.Message, planned: Schema.Plan,
                    enums: {integer: function(integer): boolean}, keeps: boolean, lenient: boolean): Schema.Reading
  local wires = planned.wires
  local bad = ""
  if not keeps then
    -- A lenient reading skips misfits. Every read by number skips fields with another wire type than it asks for.
    if lenient then
      return { message = message, keeps = false, lenient = true, unknown = NONE, held = NONE, bad = bad }
    end
    -- The least number, as the fields are declared, whatever the order of the bytes.
    local odd = message:unfit(planned.fits, true)
    if odd ~= nil then
      local least = assert(odd[1]).number
      for _, f in ipairs(odd) do
        if f.number < least then least = f.number end
      end
      bad = trouble(assert(planned.names[least]), least, MISFIT)
    end
    return { message = message, keeps = false, lenient = false, unknown = NONE, held = NONE, bad = bad }
  end
  local unknown: mut {Protobuf.Field} = {}
  local held: mut {Protobuf.Field} = {}
  for _, f in ipairs(message:unfit(planned.fits) or {}) do
    if wires[f.number] == nil then
      unknown[#unknown + 1] = f
    else
      held[#held + 1] = f
    end
  end
  -- An enum's number is its last varint, which is what reading the field takes. An earlier varint replaced by a later
  -- field is not what the message says, and holding it would bring it back.
  for _, number in ipairs(planned.numbers) do
    local named = enums[number]
    if named ~= nil then
      local value = message:int(number)
      if value ~= nil and not named(value) then
        held[#held + 1] = { number = number, wire = Protobuf.VARINT, value = value }
      end
    end
  end
  return { message = message, keeps = true, lenient = lenient, unknown = unknown, held = held, bad = bad }
end

--- Returns why a required field has no value. Either no field with `number` is present, or those present have another
--- wire type that a record that keeps set aside.
local function absent(r: Schema.Reading, number: integer): string
  if r.message:wires(number) == 0 then return "missing" end
  return MISFIT
end

local function need<V>(r: Schema.Reading, number: integer, field: string, value: V?, zero: V): V
  if value ~= nil then return value end
  fail(r, field, number, absent(r, number))
  return zero
end

local function text(r: Schema.Reading, number: integer, field: string): string?
  local m = r.message
  local value = m:string(number)
  if value == nil and m:bytes(number) ~= nil then fail(r, field, number, "not UTF-8") end
  return value
end

--- Whether the number has a length-delimited field, which an embedded message is.
local function embedded(r: Schema.Reading, number: integer): boolean
  return (r.message:wires(number) & (1 << LEN)) ~= 0
end

local function message<T is Some>(r: Schema.Reading, number: integer, field: string,
                                  read: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): T?
  if not embedded(r, number) then return nil end
  local inner, why = r.message:message(number)
  if inner == nil then
    fail_wire(r, field, number, why)
    return nil
  end
  local value, bad = read(inner, r.lenient)
  if value == nil then fail_below(r, field, bad) end
  return value
end

local function list<V>(r: Schema.Reading, number: integer, field: string, values: {V}?, why: string): {V}
  if values == nil then
    fail_wire(r, field, number, why)
    return {}
  end
  return values
end

local function integers(r: Schema.Reading, number: integer, field: string, kind: string): {integer}
  local m = r.message
  local values, why: {integer}?, string
  if kind == "sint" then
    values, why = m:repeated_sint(number)
  elseif kind == "fixed32" then
    values, why = m:repeated_fixed32(number)
  elseif kind == "sfixed32" then
    values, why = m:repeated_sfixed32(number)
  elseif kind == "fixed64" or kind == "sfixed64" then
    values, why = m:repeated_fixed64(number)
  else
    values, why = m:repeated_int(number)
  end
  return list(r, number, field, values, why)
end

local function numbers(r: Schema.Reading, number: integer, field: string, kind: string): {number}
  local m = r.message
  local values, why: {number}?, string
  if kind == "float" then
    values, why = m:repeated_float(number)
  else
    values, why = m:repeated_double(number)
  end
  return list(r, number, field, values, why)
end

local function all_bytes(r: Schema.Reading, number: integer, field: string): {string}
  return list(r, number, field, r.message:repeated_bytes(number), "")
end

local function need_enum<E>(r: Schema.Reading, number: integer, field: string, named: E?, first: E): E
  if named ~= nil then return named end
  local raw = r.message:int(number)
  if raw ~= nil then
    fail(r, field, number, ("the enum names no number %d"):format(raw))
  else
    fail(r, field, number, absent(r, number))
  end
  return first
end

local function or_zero<V>(value: V?, zero: V): V
  if value ~= nil then return value end
  return zero
end

local function missing(r: Schema.Reading, number: integer, field: string): Failure
  if r.bad ~= "" then return Failure.new(r.bad) end
  return Failure.new(trouble(field, number, absent(r, number)))
end

local function bools(r: Schema.Reading, number: integer, field: string): {boolean}
  local values, why = r.message:repeated_int(number)
  local out: mut {boolean} = {}
  for _, value in ipairs(list(r, number, field, values, why)) do
    out[#out + 1] = value ~= 0
  end
  return out
end

local function texts(r: Schema.Reading, number: integer, field: string): {string}
  local values = r.message:repeated_bytes(number)
  for i, value in ipairs(values) do
    if utf8.len(value) == nil then
      if r.bad == "" then r.bad = (".%s[%d] (field %d): not UTF-8"):format(field, i, number) end
      return {}
    end
  end
  return list(r, number, field, values, "")
end

local function enums<E>(r: Schema.Reading, number: integer, field: string, name: function(integer?): E?): {E}
  local values, why = r.message:repeated_int(number)
  local out: mut {E} = {}
  for _, value in ipairs(list(r, number, field, values, why)) do
    local named = name(value)
    if named ~= nil then out[#out + 1] = named end
  end
  return out
end

local function messages<T is Some>(r: Schema.Reading, number: integer, field: string,
                                   read: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): {T}
  local out: mut {T} = {}
  local inner, why = r.message:repeated_message(number)
  for i, each in ipairs(list(r, number, field, inner, why)) do
    local value, bad = read(each, r.lenient)
    if value == nil then
      fail_below(r, ("%s[%d]"):format(field, i), bad)
      return {}
    end
    out[#out + 1] = value
  end
  return out
end

local function some<V>(values: {V}): {V}?
  if #values == 0 then return nil end
  return values
end

local function unknown(r: Schema.Reading): Schema.Unknown?
  if #r.unknown == 0 and #r.held == 0 then return nil end
  return { fields = r.unknown, held = r.held }
end

local function done<T is Some>(r: Schema.Reading, value: T): (T) | (nil, Failure)
  if r.bad ~= "" then return nil, Failure.new(r.bad) end
  return value
end

local function writer(into?: Schema.Writing): Schema.Writing
  if into ~= nil then return into end
  return { writer = Protobuf.writer(), bad = "", depth = 0 }
end

local function put_int(w: Schema.Writing, number: integer, value: integer?)
  if value ~= nil then w.writer:int(number, value) end
end

local function put_sint(w: Schema.Writing, number: integer, value: integer?)
  if value ~= nil then w.writer:sint(number, value) end
end

local function put_bool(w: Schema.Writing, number: integer, value: boolean?)
  if value ~= nil then w.writer:bool(number, value) end
end

--- The wire codec's `fixed32` takes a `fixed32` or an `sfixed32`, so the range of each is held here.
local function ranged(w: Schema.Writing, number: integer, value: integer, least: integer, most: integer): boolean
  if value >= least and value <= most then return true end
  if w.bad == "" then
    w.bad = (": field %d: %d is outside %d to %d"):format(number, value, least, most)
  end
  return false
end

local function put_fixed32(w: Schema.Writing, number: integer, value: integer?)
  if value ~= nil and ranged(w, number, value, 0, 4294967295) then
    w.writer:fixed32(number, value)
  end
end

local function put_sfixed32(w: Schema.Writing, number: integer, value: integer?)
  if value ~= nil and ranged(w, number, value, -2147483648, 2147483647) then
    w.writer:fixed32(number, value)
  end
end

local function put_fixed64(w: Schema.Writing, number: integer, value: integer?)
  if value ~= nil then w.writer:fixed64(number, value) end
end

local function put_float(w: Schema.Writing, number: integer, value: number?)
  if value ~= nil then w.writer:float(number, value) end
end

local function put_double(w: Schema.Writing, number: integer, value: number?)
  if value ~= nil then w.writer:double(number, value) end
end

local function put_bytes(w: Schema.Writing, number: integer, value: string?)
  if value ~= nil then w.writer:bytes(number, value) end
end

local function put_string(w: Schema.Writing, number: integer, value: string?)
  if value ~= nil then w.writer:string(number, value) end
end

local function put_enum<E>(w: Schema.Writing, number: integer, value: E?, number_of: function(E): integer)
  if value ~= nil then w.writer:int(number, number_of(value)) end
end

--- Writes an embedded message in place without copying its bytes. The writer opens it, and `write` (a codec function)
--- puts its fields and what it keeps into the [`Writing`] it receives and closes it. `index` is the element's place
--- in a repeated field, or 0. The path is built only on failure.
local function put_one<T is Some>(w: Schema.Writing, number: integer, field: string, index: integer, value: T,
                                  write: function(T, into?: Schema.Writing): (string) | (nil, Failure))
  -- A failure before this message is not one of its fields'.
  if w.bad ~= "" or w.writer:trouble() ~= "" then return end
  w.writer:open(number)
  w.depth = w.depth + 1
  local bytes, why = write(value, w)
  if bytes == nil then
    w.bad = if index == 0 then "." .. field .. why.message else (".%s[%d]%s"):format(field, index, why.message) end
  end
end

local function put_message<T is Some>(w: Schema.Writing, number: integer, field: string, value: T?,
                                      write: function(T, into?: Schema.Writing): (string) | (nil, Failure))
  if value ~= nil then put_one(w, number, field, 0, value, write) end
end

--- How [`Protobuf.Writer`]'s `packed` names each kind of number.
local PACKS <const>: {string: Protobuf.Kind} = {
  int = "int", sint = "sint", fixed32 = "fixed32", sfixed32 = "fixed32", fixed64 = "fixed64", sfixed64 = "fixed64",
  float = "float", double = "double",
}

local function put_numbers(w: Schema.Writing, number: integer, kind: string, values: {number}?, packed: boolean)
  if values == nil then return end
  local out = w.writer
  if kind == "double" or kind == "float" then
    if packed then
      out:packed(number, if kind == "double" then "double" else "float" end, values)
      return
    end
    for _, value in ipairs(values) do
      if kind == "double" then
        out:double(number, value)
      else
        out:float(number, value)
      end
    end
    return
  end
  for _, value in ipairs(values) do
    local whole = math.tointeger(value)
    if whole == nil then
      if w.bad == "" then
        w.bad = (": field %d: %s is no integer"):format(number, tostring(value))
      end
      return
    end
    if kind == "fixed32" and not ranged(w, number, whole, 0, 4294967295) then return end
    if kind == "sfixed32" and not ranged(w, number, whole, -2147483648, 2147483647) then return end
    if not packed then
      if kind == "int" then
        out:int(number, whole)
      elseif kind == "sint" then
        out:sint(number, whole)
      elseif kind == "fixed32" or kind == "sfixed32" then
        out:fixed32(number, whole)
      else
        out:fixed64(number, whole)
      end
    end
  end
  if packed then
    out:packed(number, assert(PACKS[kind], "the build names a kind of number"), values)
  end
end

local function put_bools(w: Schema.Writing, number: integer, values: {boolean}?, packed: boolean)
  if values == nil then return end
  if packed then
    local bits: mut {number} = {}
    for _, value in ipairs(values) do
      bits[#bits + 1] = if value then 1 else 0 end
    end
    w.writer:packed(number, "int", bits)
    return
  end
  for _, value in ipairs(values) do
    w.writer:bool(number, value)
  end
end

local function put_all_bytes(w: Schema.Writing, number: integer, values: {string}?)
  if values == nil then return end
  for _, value in ipairs(values) do
    w.writer:bytes(number, value)
  end
end

local function put_all_strings(w: Schema.Writing, number: integer, values: {string}?)
  if values == nil then return end
  for _, value in ipairs(values) do
    w.writer:string(number, value)
  end
end

local function put_enums<E>(w: Schema.Writing, number: integer, values: {E}?, number_of: function(E): integer,
                            packed: boolean)
  if values == nil then return end
  if packed then
    local each: mut {number} = {}
    for _, value in ipairs(values) do
      local n = number_of(value)
      each[#each + 1] = n
    end
    w.writer:packed(number, "int", each)
    return
  end
  for _, value in ipairs(values) do
    w.writer:int(number, number_of(value))
  end
end

local function put_messages<T is Some>(w: Schema.Writing, number: integer, field: string, values: {T}?,
                                       write: function(T, into?: Schema.Writing): (string) | (nil, Failure))
  if values == nil then return end
  for i, value in ipairs(values) do
    put_one(w, number, field, i, value, write)
  end
end

--- The bytes of what the record keeps, written after its fields, or nil and why.
local function kept_bytes(kept: Schema.Unknown, present?: {integer: boolean}): (string) | (nil, Failure)
  local rest: mut {Protobuf.Field} = {}
  -- `present` has every field number the record declares. An unknown field with one of those numbers, which only a
  -- hand-built [`Unknown`] can hold, is skipped. Written after the field, a reader would take it over the field's
  -- value.
  for _, f in ipairs(kept.fields) do
    if present == nil or present[f.number] == nil then rest[#rest + 1] = f end
  end
  for _, f in ipairs(kept.held) do
    if present == nil or present[f.number] ~= true then rest[#rest + 1] = f end
  end
  return Protobuf.encode(rest)
end

--- Ends the message `w` is writing. Returns "" for a message written in place inside another (which is closed there),
--- and the bytes for the outermost message.
local function close(w: Schema.Writing, kept?: Schema.Unknown, present?: {integer: boolean}): (string) | (nil, Failure)
  local nested = w.depth > 0
  if nested then w.depth = w.depth - 1 end
  if w.bad ~= "" then return nil, Failure.new(w.bad) end
  local out = w.writer
  local why = out:trouble()
  if why ~= "" then return nil, Failure.new(": " .. bare(why)) end
  if kept ~= nil then
    local tail, tail_why = kept_bytes(kept, present)
    if tail == nil then return nil, Failure.new(": " .. bare(tail_why.message)) end
    out:append(tail)
  end
  if nested then
    out:close()
    return ""
  end
  local bytes, encode_why = out:encode()
  if bytes == nil then return nil, Failure.new(": " .. bare(encode_why)) end
  return bytes
end

local BUILD: Schema.Build = {
  plan = plan, open = open, need = need, text = text, message = message, need_enum = need_enum, or_zero = or_zero,
  missing = missing, integers = integers, numbers = numbers, all_bytes = all_bytes, bools = bools, texts = texts,
  enums = enums, messages = messages, some = some, unknown = unknown, done = done, writer = writer,
  put_int = put_int, put_sint = put_sint, put_bool = put_bool, put_fixed32 = put_fixed32, put_sfixed32 = put_sfixed32,
  put_fixed64 = put_fixed64, put_float = put_float, put_double = put_double, put_bytes = put_bytes,
  put_string = put_string, put_enum = put_enum, put_message = put_message, put_numbers = put_numbers,
  put_bools = put_bools, put_all_bytes = put_all_bytes, put_all_strings = put_all_strings, put_enums = put_enums,
  put_messages = put_messages, close = close,
}

local UNRESOLVED <const> = "schema: %s(%q) was not resolved: the build writes a codec from a call written as " ..
  "Schema.%s(\"Name\", { ... }) in a module it compiles, so an aliased or computed call, a chunk loaded by hand " ..
  "and the Lua `cosmic compile` writes have none for it; call it directly, in a module the build compiles"

local function enum_of<E>(name: string, _numbers: {string: integer}, name_of?: function(integer?): E?,
                          number_of?: function(E): integer): Schema.Enum<E>
  if name_of == nil or number_of == nil then
    error(UNRESOLVED:format("enum_of", name, "enum_of"), 2)
  end
  return { name = name_of, number = number_of }
end

local function codec_encode<T is Some>(self: Schema.Codec<T>, value: T): (string) | (nil, Failure)
  local bytes, why = self.write(value)
  if bytes == nil then return nil, Failure.new("protobuf: " .. self.name .. why.message) end
  return bytes
end

local function codec_decode<T is Some>(self: Schema.Codec<T>, bytes: string, opts?: Schema.DecodeOptions): (T) | (nil, Failure)
  local bounds: Protobuf.Options? = nil
  local lenient = false
  if opts ~= nil then
    bounds = { max_depth = opts.max_depth, max_fields = opts.max_fields }
    lenient = opts.lenient == true
  end
  local decoded, why = Protobuf.decode(bytes, bounds)
  if decoded == nil then
    return nil, Failure.new("protobuf: " .. self.name .. ": " .. bare(why.message))
  end
  local value, bad = self.read(decoded, lenient)
  if value == nil then return nil, Failure.new("protobuf: " .. self.name .. bad.message) end
  return value
end

local function message_of<T is Some>(name: string, _fields: {string: integer | Schema.Entry},
                                     write?: function(T, into?: Schema.Writing): (string) | (nil, Failure),
                                     read?: function(Protobuf.Message, lenient: boolean): (T) | (nil, Failure)): Schema.Codec<T>
  if write == nil or read == nil then
    error(UNRESOLVED:format("message_of", name, "message_of"), 2)
  end
  return { name = name, encode = codec_encode, decode = codec_decode, read = read, write = write }
end

local function entry(number: integer, _opts?: Schema.Options): Schema.Entry
  return { number = number }
end

local function enum_entry<E>(number: integer, _codec: Schema.Enum<E>, _opts?: Schema.Options): Schema.Entry
  return { number = number }
end

local function message_entry<T is Some>(number: integer, _codec: Schema.Codec<T>, _opts?: Schema.Options): Schema.Entry
  return { number = number }
end

local schema: Schema = {
  enum_of = enum_of, message_of = message_of, field = entry, sint = entry, fixed32 = entry, fixed64 = entry,
  sfixed32 = entry, sfixed64 = entry, float = entry, string = entry, enum = enum_entry, message = message_entry,
  self = entry, build = BUILD,
}

return schema
