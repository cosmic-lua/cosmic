--- Worked examples for [`cosmic.protobuf`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See the `examples` table in doc/design.md.

local Codec = require("cosmic.codec")
local Protobuf = require("cosmic.protobuf")

local record Example end

--- A message is written a field at a time, each by the method of its type and under its number. The `.proto`
--- file this one follows would say `string name = 1; int32 id = 2; repeated string emails = 3;`.
function Example.writer()
  local person = Protobuf.writer():string(1, "Ada"):int(2, 150):string(3, "ada@example.com"):string(3, "a@example.org")
  local bytes = assert(person:encode())
  print(Codec.hex(bytes))
  assert(Codec.hex(bytes:sub(1, 8)) == "0a03416461109601")
end

--- Decoding specifies each field's type using the same method names and field numbers, because the wire bytes do not
--- carry types. An absent field returns nil, so the caller can supply the default from its `.proto` file.
function Example.decode()
  local bytes = assert(Protobuf.writer():string(1, "Ada"):int(2, 150):string(3, "ada@example.com"):encode())
  local person = assert(Protobuf.decode(bytes))
  local name = person:string(1) or ""
  local id = person:int(2) or 0
  local active = person:bool(4) == true
  local emails = person:repeated_bytes(3)
  print(name, id, active, #emails, emails[1])
  assert(name == "Ada" and id == 150 and not active and emails[1] == "ada@example.com")
end

--- An embedded message is a writer handed to `message`, and is read back with `message`. A repeated number is
--- packed into one field, and `repeated_double` reads it whether the writer packed it or not.
function Example.embedded()
  local point = Protobuf.writer():sint(1, -3):sint(2, 4)
  local shape = Protobuf.writer():string(1, "probe"):message(2, point):packed(3, "double", { 0.5, 1.5, 2.5 })
  local bytes = assert(shape:encode())

  local read = assert(Protobuf.decode(bytes))
  local at = assert(read:message(2))
  local samples = assert(read:repeated_double(3))
  print(read:string(1), at:sint(1), at:sint(2), #samples, samples[3])
  assert(at:sint(1) == -3 and at:sint(2) == 4 and #samples == 3 and samples[3] == 2.5)
end

--- Reading an absent message field returns an empty message, so a chain of `message` calls only needs to check the
--- final value.
function Example.absent_message()
  local read = assert(Protobuf.decode(""))
  local inner = assert(read:message(5))
  print(read:has(5), #inner:fields(), inner:int(1))
  assert(not read:has(5) and inner:int(1) == nil)
end

--- A `uint64` above 2^63 - 1 is the negative integer of the same bits: `math.ult` orders it and `%x` prints it.
function Example.unsigned()
  local bytes = assert(Protobuf.writer():int(1, -1):fixed64(2, math.mininteger):encode())
  local read = assert(Protobuf.decode(bytes))
  local all_ones, top_bit = assert(read:int(1)), assert(read:fixed64(2))
  print(("%x %x"):format(all_ones, top_bit), math.ult(top_bit, all_ones))
  assert(all_ones == -1 and math.ult(1, all_ones) and math.ult(top_bit, all_ones))
end

--- A message lists every field, including unknown ones, so a program can change one field and pass the rest through.
--- Here field 2 is dropped and the remaining fields are written back unchanged.
function Example.fields()
  local names: {integer: string} = {
    [Protobuf.VARINT] = "varint",
    [Protobuf.FIXED64] = "8 bytes",
    [Protobuf.LEN] = "bytes",
    [Protobuf.FIXED32] = "4 bytes",
  }
  local bytes = assert(Protobuf.writer():int(1, 7):string(2, "secret"):double(3, 0.5):fixed32(9, 1):encode())
  local kept: mut {Protobuf.Field} = {}
  for _, field in ipairs(assert(Protobuf.decode(bytes)):fields()) do
    print(field.number, names[field.wire])
    if field.number ~= 2 then kept[#kept + 1] = field end
  end
  local passed_on = assert(Protobuf.encode(kept))
  local read = assert(Protobuf.decode(passed_on))
  assert(read:int(1) == 7 and not read:has(2) and read:double(3) == 0.5 and read:fixed32(9) == 1)
end

--- A field built by hand: the wire type determines whether its value is an integer or bytes.
function Example.encode()
  local bytes = assert(Protobuf.encode({
    { number = 1, wire = Protobuf.VARINT, value = 150 },
    { number = 2, wire = Protobuf.LEN, value = "hi" },
  }))
  print(Codec.hex(bytes))
  assert(Codec.hex(bytes) == "08960112026869")
  local refused, why = Protobuf.encode({ { number = 1, wire = Protobuf.LEN, value = 150 } })
  print(why)
  assert(refused == nil and why.message ~= "")
end

--- Invalid bytes return nil and a Failure rather than raising. Here the last field claims five bytes, but only two
--- follow.
function Example.decode_refuses()
  local message, why = Protobuf.decode("\x08\x01\x12\x05ab")
  print(why)
  assert(message == nil and tostring(why) == "protobuf: byte 3: the length of field 2 passes the end of the bytes")
end

--- Decoding enforces limits on field count and nesting depth for untrusted input, returning nil and a Failure when
--- either is exceeded. A recursive reader, like the one below following field 1, stops at the depth limit rather than
--- overflowing the stack.
function Example.bounds()
  print(Protobuf.default_fields, Protobuf.default_depth)
  local flood = ("\x08\x01"):rep(1000)
  local refused, why = Protobuf.decode(flood, { max_fields = 100 })
  print(why)
  assert(refused == nil and tostring(why) == "protobuf: the message holds more than 100 fields")

  local nest = ""
  for _ = 1, 50 do
    nest = assert(Protobuf.writer():bytes(1, nest):encode())
  end
  local at = assert(Protobuf.decode(nest, { max_depth = 10 }))
  local depth = 1
  local stopped = ""
  while at:has(1) do
    local inner, inner_why = at:message(1)
    if inner == nil then
      stopped = inner_why
      break
    end
    at = inner
    depth = depth + 1
  end
  print(depth, stopped)
  assert(depth == 10 and stopped == "protobuf: field 1 nests deeper than 10 messages")
end

--- A length-delimited stream prefixes each message with its byte length as a varint. The reader extracts complete
--- messages from the buffer and keeps any partial length or message until more bytes arrive. Because the length comes
--- from the peer and can be any 64-bit value, check it against a limit before waiting for that many bytes.
function Example.stream()
  local limit = 1 << 20
  local sent = ""
  for id = 1, 3 do
    local message = assert(Protobuf.writer():int(1, id * 100):encode())
    sent = sent .. Protobuf.varint(#message) .. message
  end

  local buffered = ""
  local ids: mut {integer} = {}
  -- The bytes arrive four at a time.
  for start = 1, #sent, 4 do
    buffered = buffered .. sent:sub(start, start + 3)
    while true do
      local length = Protobuf.decode_varint(buffered)
      -- A varint is at most 10 bytes, so failing with 10 or more bytes buffered means invalid data, not an incomplete
      -- varint.
      if length == nil then
        assert(#buffered < 10, "the stream is not framed")
        break
      end
      -- As an unsigned number: a length above 2^63 - 1 is negative here.
      assert(math.ult(length.value, limit + 1), "a message over the limit")
      local last = length.next + length.value - 1
      if last > #buffered then break end
      local message = assert(Protobuf.decode(buffered:sub(length.next, last)))
      ids[#ids + 1] = assert(message:int(1))
      buffered = buffered:sub(last + 1)
    end
  end
  print(table.concat(ids, " "))
  assert(#ids == 3 and ids[3] == 300 and buffered == "")
end

--- Inspects a message without its schema by formatting each field according to how it looks. Text is quoted, embedded
--- messages use braces, and fixed fields that look like numbers are shown as numbers. With `indent`, each field
--- appears on its own line, like `protoc --decode_raw`.
function Example.describe()
  local point = Protobuf.writer():int(1, 3):double(2, 0.25)
  local bytes = assert(Protobuf.writer():string(1, "probe"):message(2, point):bytes(3, "\0\1"):encode())
  local shown = assert(Protobuf.describe(bytes))
  print(shown)
  assert(shown == '{1: "probe", 2: {1: 3, 2: 0.25}, 3: <0001>}')
  local lines = assert(Protobuf.describe(bytes, { indent = "  " }))
  print(lines)
  assert(lines == '1: "probe"\n2 {\n  1: 3\n  2: 0.25\n}\n3: <0001>\n')
end

return Example
