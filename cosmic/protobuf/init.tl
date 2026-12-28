--- The Protocol Buffers wire format, read and written with no schema. A message on the wire is a list of fields, each
--- a number, a wire type and a value. The wire format carries no field meaning, so the caller supplies it.
--- [`Protobuf.Message`] has a method for each type (`int`, `sint`, `double`, `string`, `message`), and
--- [`Protobuf.Writer`] has a matching method of the same name to write it.
---
--- [`Protobuf.decode`] reads the fields of a message and [`Protobuf.writer`] builds the bytes of one.
--- [`Protobuf.encode`] writes a list of fields as they were read, for the fields a program passes on without knowing
--- them. [`Protobuf.varint`] and [`Protobuf.decode_varint`] handle standalone varints, which also frame messages in a
--- stream. [`Protobuf.describe`] shows a message for a person, as `protoc --decode_raw` does, guessing what each
--- field holds.
---
--- The four wire types and the types of a `.proto` file each holds:
---
--- - [`Protobuf.VARINT`]: `int32`, `int64`, `uint32`, `uint64`, `bool` and an `enum` (read with `int`, or `bool`),
---   and `sint32` and `sint64` (read with `sint`).
--- - [`Protobuf.FIXED64`]: `fixed64` and `sfixed64` (`fixed64`) and `double`.
--- - [`Protobuf.LEN`]: `string`, `bytes`, an embedded message, and a packed repeated field.
--- - [`Protobuf.FIXED32`]: `fixed32`, `sfixed32` and `float`.
---
--- An integer is 64 bits. A `uint64` or `fixed64` above 9223372036854775807 is the negative integer with the same
--- bits, which `math.ult` compares and `("%x"):format` prints as unsigned. A negative `int32` takes ten bytes on the
--- wire, as the format requires, and reads back negative.
---
--- Repeated fields follow the format's rules. A single-value read returns the last value. `message` merges all
--- embedded messages of that number into one message containing all their fields. A `repeated_` read returns every
--- value in order, and accepts a packed field, an unpacked field, or both. A read skips any field with a wire type
--- other than the one requested. Every field stays in the message, known to the caller or not, and `fields` lists
--- them.
---
--- [`Protobuf.decode`] takes bytes from anywhere. It never raises on any input and never reads outside the input
--- bytes. It refuses the whole message, returning nil and a reason, for any of:
---
--- - a varint of more than 64 bits,
--- - a field number of 0 or above 536870911,
--- - a length that passes the end,
--- - a value truncated by the end of the bytes,
--- - wire types the format does not define (6 and 7),
--- - a group (wire types 3 and 4, which only proto2 writes).
---
--- A varint written in more bytes than it needs is read as its value. One whose tenth byte holds more than the 64th
--- bit is refused, whereas the reference implementations drop the extra bits. A decode holds at most
--- [`Protobuf.Options`]' `max_fields` fields and nests messages at most `max_depth` deep. Past either limit, it
--- returns nil and a reason. A decode takes time and memory proportional to the input size and copies no bytes.
--- Embedded messages are read in place when requested.
--- @computes

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Raw = require("internal.cosmic.protobuf")

local record Protobuf
  --- One wire field. `number` is the field number, from 1 to 536870911. `wire` is the wire type ([`Protobuf.VARINT`],
  --- [`Protobuf.FIXED64`], [`Protobuf.LEN`] or [`Protobuf.FIXED32`]). `value` is the bytes for a [`Protobuf.LEN`]
  --- field, or an integer for any other wire type. A [`Protobuf.FIXED32`] value is from 0 to 4294967295.
  --- [`Protobuf.encode`] also accepts values down to -2147483648.
  type Field = Raw.Field

  --- Options for [`Protobuf.decode`]. Every field is optional.
  record Options
    --- Maximum message nesting depth, counting the decoded message itself. Must be 1 or more (default
    --- [`Protobuf.default_depth`], 100). At this depth, `message` and `repeated_message` return nil and an error.
    max_depth?: integer
    --- Maximum number of fields in one message. Must be 1 or more (default [`Protobuf.default_fields`], 65536).
    --- Decoding refuses a message with more fields, including an embedded message when read. An embedded message
    --- counts the fields of every part merged into it. Packed field elements are not counted. A `repeated_` read
    --- returns at most one element per byte of the field.
    max_fields?: integer
    --- Used only by [`Protobuf.describe`]. Places each field on its own line and indents an embedded message's fields
    --- by this string. Nil (the default) writes the message on one line.
    indent?: string
  end

  --- The element type for `packed`, named after the method that writes one value. One of `"int"`, `"sint"`,
  --- `"fixed32"`, `"fixed64"`, `"float"`, `"double"`.
  type Kind = Raw.Kind

  --- A decoded varint from [`Protobuf.decode_varint`]. `value` is the integer and `next` is the position of the byte
  --- after it.
  type Varint = Raw.Varint

  --- A decoded message from [`Protobuf.decode`]. No method raises or modifies it. Every method except `fields` and
  --- `has` takes a field number and reads the fields of that number with the wire type it expects.
  ---
  --- `fields(keep?)`: Returns every field in byte order, including unknown ones. An embedded message is its bytes.
  --- With `keep`, returns only the fields for which `keep` returns true, given the number and wire type. Bytes of
  --- other fields are not copied, so a program can extract unknown fields from a message it has already read.
  ---
  --- `unfit(fits, named?)`: Returns the fields whose wire type does not fit their number, as `fields` lists them, or
  --- nil if every field fits. `fits` maps each field number to a bitmask of allowed wire types (`1 << Protobuf.LEN`).
  --- A number not in `fits` fits none. With `named`, skips fields whose number is not in `fits`. A schema can use
  --- this to find undeclared fields in one pass.
  ---
  --- `has(number)`: Returns whether any field has `number`, of any wire type.
  ---
  --- `wires(number)`: Returns a bitmask of the wire types present for `number`, or 0 if no field has `number`. For
  --- example, `1 << Protobuf.LEN` is set if a field is length-delimited. Reads by number skip fields of other wire
  --- types, so this detects them.
  ---
  --- `int(number)`: The last varint of that number as an `int32`, `int64`, `uint32`, `uint64` or an `enum`, or nil.
  --- It is the 64 bits of the varint: nothing is cut to 32.
  ---
  --- `sint(number)`: The last varint of that number as a `sint32` or `sint64`, whose sign is in its low bit, or nil.
  ---
  --- `bool(number)`: The last varint of that number as a `bool`, true unless it is 0, or nil.
  ---
  --- `fixed32(number)`: The last 4-byte field of that number as a `fixed32`, from 0 to 4294967295, or nil.
  ---
  --- `sfixed32(number)`: The last 4-byte field of that number as a `sfixed32`, from -2147483648 to 2147483647, or
  --- nil.
  ---
  --- `fixed64(number)`: The last 8-byte field of that number as a `fixed64` or `sfixed64`, or nil.
  ---
  --- `float(number)`: The last 4-byte field of that number as a `float`, or nil.
  ---
  --- `double(number)`: The last 8-byte field of that number as a `double`, or nil.
  ---
  --- `bytes(number)`: The bytes of the last length-delimited field of that number, or nil.
  ---
  --- `string(number)`: Like `bytes`, when the bytes are UTF-8 for a `string`. Returns nil when the bytes are not
  --- UTF-8 or when no such field is present. Use `bytes` to tell the two apart.
  ---
  --- `message(number)`: The embedded message of that number. Reads every length-delimited field of that number as a
  --- message and merges their fields in order. Returns an empty message when no such field is present. Returns nil
  --- and a reason if the bytes are not a message, if the fields exceed `max_fields`, or if this message is
  --- `max_depth` deep. Each call reads the fields again, so keep the result if you need it more than once.
  ---
  --- `repeated_int(number)`: Every `int` of `number` in order, packed or unpacked, or an empty list if none. Returns
  --- nil and an error if a packed field ends inside a varint or holds a malformed varint.
  ---
  --- `repeated_sint(number)`: Every `sint` of `number`, like `repeated_int`.
  ---
  --- `repeated_fixed32(number)`: Every `fixed32` of `number` in order, packed or unpacked. Returns nil and an error
  --- if a packed field's length is not a multiple of 4.
  ---
  --- `repeated_sfixed32(number)`: Every `sfixed32` of `number`, like `repeated_fixed32`.
  ---
  --- `repeated_fixed64(number)`: Every `fixed64` of `number` in order, packed or unpacked. Returns nil and an error
  --- if a packed field's length is not a multiple of 8.
  ---
  --- `repeated_float(number)`: Every `float` of `number`, like `repeated_fixed32`.
  ---
  --- `repeated_double(number)`: Every `double` of `number`, like `repeated_fixed64`.
  ---
  --- `repeated_bytes(number)`: The bytes of every length-delimited field of `number` in order, for a repeated `bytes`
  --- or `string`.
  ---
  --- `repeated_message(number)`: Every embedded message of `number` in order, decoded separately and not merged.
  --- Returns nil and an error for the first embedded message that fails, under the same conditions as `message`.
  type Message = Raw.Message

  --- A message builder from [`Protobuf.writer`]. Each method except `encode` appends a field and returns the writer
  --- so calls can chain. No method raises for an invalid field (such as an invalid field number or an out-of-range
  --- value). Instead, the first error stops further writes and causes `encode` to fail.
  ---
  --- `int(number, value)`: Writes a varint field (`int32`, `int64`, `uint32`, `uint64` or `enum`). A negative value
  --- takes ten bytes.
  ---
  --- `sint(number, value)`: Writes a varint field (`sint32` or `sint64`) with its sign in the low bit, so small
  --- negative values are short.
  ---
  --- `bool(number, value)`: Writes a `bool` as varint 1 or 0.
  ---
  --- `fixed32(number, value)`: Writes a 4-byte field (`fixed32` or `sfixed32`). `value` must be from -2147483648
  --- to 4294967295.
  ---
  --- `fixed64(number, value)`: Writes an 8-byte field (`fixed64` or `sfixed64`).
  ---
  --- `float(number, value)`: Writes a `float`, rounding `value` to the nearest single-precision float. Values outside
  --- single-precision range become infinity with the same sign. Any NaN is encoded as `00 00 c0 7f` regardless of
  --- sign and payload.
  ---
  --- `double(number, value)`: Writes a `double`. Any NaN is encoded as `00 00 00 00 00 00 f8 7f` regardless of sign
  --- and payload.
  ---
  --- `bytes(number, value)`: Writes a length-delimited field of any bytes.
  ---
  --- `string(number, value)`: Writes a `string` like `bytes`. `value` must be valid UTF-8.
  ---
  --- `message(number, child)`: Writes an embedded message from the fields `child` holds now. Later writes to `child`
  --- do not affect this writer. If `child` cannot be encoded, this writer fails with the same error.
  ---
  --- `packed(number, kind, values)`: Writes a packed repeated field, encoding all values into one length-delimited
  --- field according to `kind`. An empty list writes no field, per the wire format. For an integer kind, a
  --- non-integer or out-of-range value fails. Pack a `bool` using kind "int" with 1 or 0.
  ---
  --- `open(number)`: Starts an embedded message in place. Fields written until `close` belong to it without copying
  --- bytes to a separate writer. Embedded messages can nest.
  ---
  --- `close()`: Ends the embedded message started by the last `open`. Calling `close` without a matching `open`
  --- causes `encode` to fail.
  ---
  --- `append(bytes)`: Appends pre-encoded field bytes, such as those from [`Protobuf.encode`], as they are. The bytes
  --- are not validated, so invalid bytes produce an invalid message.
  ---
  --- `trouble()`: Returns the error from the first failed write (the same error `encode` returns), or "" if no write
  --- has failed.
  ---
  --- `encode()`: Returns the encoded bytes of the fields written so far. Returns nil and an error if a write failed
  --- or if an embedded message is still open. You can call `encode` again after writing more fields. Concatenating
  --- the bytes of two messages produces the bytes of the two merged.
  type Writer = Raw.Writer

  --- The wire type of a varint: an integer in 1 to 10 bytes, 7 bits in each, the low ones first.
  VARINT: integer
  --- The wire type of 8 bytes, the low one first.
  FIXED64: integer
  --- The wire type of a length, as a varint, and that many bytes.
  LEN: integer
  --- The wire type of 4 bytes, the low one first.
  FIXED32: integer
  --- Default `max_depth` for decoding, matching the reference implementations.
  default_depth: integer
  --- Default `max_fields` for decoding.
  default_fields: integer
end

Protobuf.VARINT = 0
Protobuf.FIXED64 = 1
Protobuf.LEN = 2
Protobuf.FIXED32 = 5
Protobuf.default_depth = 100
Protobuf.default_fields = 65536

local VARINT <const> = 0
local FIXED64 <const> = 1
local LEN <const> = 2
local FIXED32 <const> = 5

--- The greatest field number: a tag is 32 bits, and the low 3 are the wire type.
local MAX_NUMBER <const> = 536870911

--- Returns `value` encoded as a varint.
local function varint_bytes(value: integer): string
  if value >= 0 and value < 0x80 then return string.char(value) end
  local out: mut {string} = {}
  local rest = value
  while rest < 0 or rest >= 0x80 do
    out[#out + 1] = string.char((rest & 0x7f) | 0x80)
    rest = rest >> 7
  end
  out[#out + 1] = string.char(rest)
  return table.concat(out)
end

--- Returns `given`, or `default` if `given` is nil. Raises if `given` is not an integer of 1 or more, because an
--- invalid option is a caller error, not bad input bytes.
local function bound(name: string, given: integer?, default: integer): integer
  if given == nil then return default end
  if math.type(given) ~= "integer" or given < 1 then
    error(("protobuf: %s must be an integer of 1 or more"):format(name), 3)
  end
  return given
end

--- Returns the message decoded from `data`, or nil and a failure if `data` is not a valid message or holds more than
--- `max_fields` fields. `data` may come from anywhere, and `decode` never raises for any bytes. It raises if an
--- option is not an integer of 1 or more. Only the fields of this message are read. An embedded message is read when
--- `message` asks for it. Empty bytes are a message with no fields.
function Protobuf.decode(data: Codec.Bytes, opts?: Protobuf.Options): (Protobuf.Message) | (nil, Failure)
  local o: Protobuf.Options = opts or {}
  local max_depth = bound("max_depth", o.max_depth, Protobuf.default_depth)
  local max_fields = bound("max_fields", o.max_fields, Protobuf.default_fields)
  local message, why = Raw.decode(data, max_depth, max_fields)
  if message == nil then return nil, Failure.new(why) end
  return message
end

--- Returns an error message if `number` is not a valid field number, or "".
local function number_trouble(number: integer): string
  if math.type(number) == "integer" and number >= 1 and number <= MAX_NUMBER then return "" end
  return ("protobuf: %s is not a field number (1 to %d)"):format(tostring(number), MAX_NUMBER)
end

--- Returns a writer for a message with no fields yet.
function Protobuf.writer(): Protobuf.Writer
  return Raw.writer()
end

--- Returns `fields` encoded in order, or nil and a failure if a field has an invalid field number, a wire type other
--- than the four wire types, or a value that does not match its wire type. Encoding what [`Protobuf.decode`]'s
--- `fields` lists writes the same fields, with each varint in the fewest bytes.
function Protobuf.encode(fields: {Protobuf.Field}): (Codec.Bytes) | (nil, Failure)
  -- The core's writer takes each field as it is checked, so no string is built for a field in Lua.
  local writer = Raw.writer()
  for _, field in ipairs(fields) do
    local number, wire, value = field.number, field.wire, field.value
    local why = number_trouble(number)
    if why ~= "" then return nil, Failure.new(why) end
    if value is string then
      if wire ~= LEN then
        return nil, Failure.new(("protobuf: field %d: wire type %s holds no bytes"):format(number, tostring(wire)))
      end
      writer:bytes(number, value)
    elseif wire == VARINT then
      writer:int(number, value)
    elseif wire == FIXED64 then
      writer:fixed64(number, value)
    elseif wire == FIXED32 then
      writer:fixed32(number, value)
      -- A value past 32 bits is the only error the writer reports here. Return now so no later field decides the
      -- failure.
      local past = writer:trouble()
      if past ~= "" then return nil, Failure.new(past) end
    elseif wire == LEN then
      return nil, Failure.new(("protobuf: field %d: a length-delimited field holds bytes, not an integer"):format(number))
    else
      return nil, Failure.new(("protobuf: field %d: %s is not a wire type"):format(number, tostring(wire)))
    end
  end
  local bytes, trouble = writer:encode()
  if bytes == nil then return nil, Failure.new(trouble) end
  return bytes
end

--- Returns whether `data` is valid UTF-8 with no control characters (C0, DEL or C1) except tab, line feed and
--- carriage return.
local function is_text(data: string): boolean
  return utf8.len(data) ~= nil and data:find("[%z\1-\8\11\12\14-\31\127]") == nil and
    data:find("\xc2[\x80-\x9f]") == nil
end

--- Maximum nesting depth for guessing embedded messages in a description, regardless of `max_depth`. Each level uses
--- a stack frame and copies the bytes, and no message a person reads nests this deep.
local DESCRIBE_DEPTH <const> = 1000

local ESCAPES <const>: {string:string} = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r",
  ["\t"] = "\\t" }

local HEX <const>: mut {string:string} = {}
for byte = 0, 255 do
  HEX[string.char(byte)] = ("%02x"):format(byte)
end

--- Returns `bits` formatted as a float or double using the fewest digits that round-trip, when the value is 0 or has
--- a magnitude from 1e-6 to 1e15. Otherwise returns `bits` in hexadecimal, because an integer in a fixed field almost
--- always falls outside that range.
local function fixed_text(bits: integer, wide: boolean): string
  local float = if wide then "<d" else "<f" end
  local unsigned = if wide then bits else bits & 0xffffffff end
  local packed = string.pack(if wide then "<i8" else "<I4" end, unsigned)
  local value = string.unpack(float, packed)
  if value is number and (value == 0 or (math.abs(value) >= 1e-6 and math.abs(value) < 1e15)) then
    local most = if wide then 17 else 9 end
    for digits = if wide then 15 else 6 end, most do
      local text = ("%." .. tostring(digits) .. "g"):format(value)
      local back = tonumber(text)
      if digits == most or (back ~= nil and string.pack(float, back) == packed) then
        if text:find("[.e]") == nil then text = text .. ".0" end
        return text
      end
    end
  end
  return (if wide then "0x%016x" else "0x%08x" end):format(unsigned)
end

--- The bounds and indentation of a description.
local record Describing
  max_depth: integer
  max_fields: integer
  indent: string?
end

--- Returns a text description of the message in `data` at nesting `depth`, or nil and an error message if `data` is
--- not a valid message.
local function describe_message(data: string, depth: integer, d: Describing): string?, string
  local message, why = Raw.decode(data, d.max_depth, d.max_fields)
  if message == nil then return nil, why end
  local indent = d.indent
  local pad = if indent == nil then "" else indent:rep(depth - 1) end
  local parts: mut {string} = {}
  for _, field in ipairs(message:fields()) do
    local value = field.value
    local number = tostring(field.number)
    local shown: string? = nil
    if value is string then
      local text = is_text(value)
      local inner: string? = nil
      if not text and depth < d.max_depth and depth < DESCRIBE_DEPTH then
        local described, _ = describe_message(value, depth + 1, d)
        inner = described
      end
      if text then
        shown = '"' .. (value:gsub('["\\\n\r\t]', ESCAPES)) .. '"'
      elseif inner ~= nil and indent ~= nil then
        parts[#parts + 1] = pad .. number .. " {\n" .. inner .. pad .. "}\n"
      elseif inner ~= nil then
        shown = inner
      else
        shown = "<" .. (value:gsub(".", HEX)) .. ">"
      end
    elseif field.wire == FIXED64 or field.wire == FIXED32 then
      shown = fixed_text(value, field.wire == FIXED64)
    else
      shown = tostring(value)
    end
    if shown ~= nil then
      parts[#parts + 1] = if indent == nil then number .. ": " .. shown else pad .. number .. ": " .. shown .. "\n" end
    end
  end
  if indent ~= nil then return table.concat(parts), "" end
  return "{" .. table.concat(parts, ", ") .. "}", ""
end

--- Returns a human-readable description of the message in `data`, like `protoc --decode_raw`, or nil and a failure if
--- `data` is not a valid message (under the same rules as [`Protobuf.decode`]). `data` may come from anywhere, and
--- `describe` never raises for any bytes. It raises for any option that [`Protobuf.decode`] raises for, and if
--- `indent` is not a string.
---
--- Each field appears as its number, a colon and its value, in wire order. By default, a message is formatted on one
--- line with its fields in braces separated by commas: `{1: 150, 2: "Ada"}`. With `indent`, each field is on its own
--- line, and a message with no fields is "". An embedded message prints its number and `{`, its indented fields, and
--- `}`, like `protoc`.
---
--- Without a schema, each field is formatted by what it looks like, which can be wrong:
---
--- - A varint is shown as a signed 64-bit integer. A negative `int32` or `int64` is shown as itself, a `uint64` above
---   9223372036854775807 is negative, a `bool` is 0 or 1, and a `sint` is shown in zigzag form (-1 is 1).
--- - A fixed field is shown as a floating-point number (`float` for 4 bytes, `double` for 8) when its value is 0 or
---   has a magnitude from 1e-6 to 1e15, always with a decimal point or exponent to distinguish it from a varint.
---   Otherwise it is shown in hexadecimal as `0x` followed by 8 or 16 digits. An integer in a fixed field almost
---   always falls outside that range and a float almost always falls inside, but either may be shown as the other.
--- - A length-delimited field is shown as quoted text if its bytes are valid UTF-8 with no control characters (C0,
---   DEL or C1) except tab, line feed and carriage return, with `"`, `\` and those three escaped. Otherwise it is
---   shown as an embedded message if its bytes decode as one. Otherwise it is shown as hexadecimal bytes in angle
---   brackets, `<0a01>`. As a result, empty bytes, an empty string and an empty message all appear as `""`. A message
---   whose bytes happen to be printable appears as text, and a packed repeated field appears as bytes or as a message
---   if its bytes decode as one.
---
--- The bounds come from [`Protobuf.Options`]: a message holds at most `max_fields` fields, and messages nest at most
--- `max_depth` levels deep (counting the outer message) and never more than 1000 levels regardless of `max_depth`. An
--- embedded message past these limits is shown as bytes instead of failing. Time and memory grow with the input size
--- and nesting depth because an embedded message's bytes are copied once for each enclosing message.
function Protobuf.describe(data: Codec.Bytes, opts?: Protobuf.Options): (string) | (nil, Failure)
  local o: Protobuf.Options = opts or {}
  if o.indent ~= nil and type(o.indent) ~= "string" then
    error("protobuf: indent must be a string", 2)
  end
  local described, why = describe_message(data, 1, {
    max_depth = bound("max_depth", o.max_depth, Protobuf.default_depth),
    max_fields = bound("max_fields", o.max_fields, Protobuf.default_fields),
    indent = o.indent,
  })
  if described == nil then return nil, Failure.new(why) end
  return described
end

--- Returns `value` encoded as a varint in 1 to 10 bytes, using the fewest bytes that hold it (10 bytes for a negative
--- value). Prepend it to a message's bytes to length-frame the message in a stream.
function Protobuf.varint(value: integer): Codec.Bytes
  return varint_bytes(value)
end

--- Returns the varint in `data` starting at `at` (default 1) and the position after it, or nil and a failure if the
--- bytes end mid-varint or the varint holds more than 64 bits. It never raises. When fewer than 10 bytes remain from
--- `at`, a failure always means the varint is truncated, so a stream reader can wait for more bytes. A length read
--- from a peer can be any 64-bit value, and values above 2^63 - 1 are negative. Check the length against a limit
--- before waiting for that many bytes.
function Protobuf.decode_varint(data: Codec.Bytes, at?: integer): (Protobuf.Varint) | (nil, Failure)
  local start = at or 1
  if math.type(start) ~= "integer" or start < 1 then
    return nil, Failure.new(("protobuf: %s is no position"):format(tostring(start)))
  end
  local varint, why = Raw.decode_varint(data, start)
  if varint == nil then return nil, Failure.new(why) end
  return varint
end

return Protobuf
