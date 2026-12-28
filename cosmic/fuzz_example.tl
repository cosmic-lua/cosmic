--- Worked examples for [`cosmic.fuzz`]. `cosmic docs` shows each under the symbol it demonstrates, and `cosmic test`
--- runs them like any other test. See the `examples` table in doc/design.md.

local Codec = require("cosmic.codec")
local Fuzz = require("cosmic.fuzz")

local record Example
end

--- What a test file's `fuzz_*` function returns: a property that any bytes
--- come back whole from hex. `cosmic test` checks it at a few inputs, and
--- `cosmic test --fuzz-deep` at many. [`Fuzz.replay`] checks one input alone.
function Example.target()
  local function fuzz_hex_round_trips(): Fuzz.Target
    return Fuzz.target({
      name = "example hex round trip",
      gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 40) end,
      check = function(input: string): boolean, string
        return Codec.unhex(Codec.hex(input)) == input, "the bytes changed"
      end,
    })
  end
  local target = fuzz_hex_round_trips()
  local held, why = Fuzz.replay(assert(target.properties[1]), "\0\255")
  assert(held, why)
  -- The same seed draws the same inputs.
  local first, again = Fuzz.inputs(target, 8, 7), Fuzz.inputs(target, 8, 7)
  assert(#first == 8 and table.concat(first, "|") == table.concat(again, "|"))
end

--- A `name=value` reader that forgets a value may hold a "=". The run finds a failing input and shrinks it to a small
--- one before showing it. `iters` sets how many inputs the run draws, which the test runner otherwise chooses.
function Example.run()
  local function value_of(line: string): string?
    return line:match("^[a-z]+=([^=]*)$")
  end
  local property: Fuzz.Property = {
    name = "example value",
    gen = function(src: Fuzz.Source): string
      local value: mut {string} = {}
      while Fuzz.more(src, #value, 12) do
        value[#value + 1] = Fuzz.pick(src, { "a", "b", " ", "=" })
      end
      return "name=" .. table.concat(value)
    end,
    check = function(input: string): boolean, string
      return value_of(input) == input:sub(#"name=" + 1), "the value was not read whole"
    end,
    iters = 64,
  }
  local ran, report = pcall(Fuzz.run, property)
  print(report)
  assert(not ran and tostring(report):find("the value was not read whole", 1, true) ~= nil)
  assert(not Fuzz.replay(property, "name=="))
end

--- Inputs close to a valid one reach further into a parser than arbitrary bytes do. Labels record how far inputs
--- reach, and `requires` fails the run if no input reaches a label. This catches a generator whose inputs are all
--- refused at once.
function Example.mutate()
  local checked = Fuzz.run({
    name = "example hex mutated",
    gen = function(src: Fuzz.Source): string return Fuzz.mutate(src, "00ff10", 3) end,
    check = function(input: string): boolean, string
      local bytes, _ = Codec.unhex(input)
      if bytes == nil then
        Fuzz.label("refused")
        return true, ""
      end
      Fuzz.label("read")
      return Codec.hex(bytes) == input:lower(), "the bytes are not the digits'"
    end,
    requires = { "refused", "read" },
    iters = 64,
  })
  assert(checked == 64)
end

--- One input that holds several fields: the generator draws each field, so
--- a failing input is shrunk field by field, and the check takes them apart.
function Example.pack()
  local input = Fuzz.pack({ "name", "", "a\0b" })
  local fields = Fuzz.unpack(input)
  print(#fields, fields[1]) -- 3  name
  assert(#fields == 3 and fields[1] == "name" and fields[2] == "" and fields[3] == "a\0b")
end

return Example
