--- Shared helpers for fuzz properties and the tests of [`cosmic.fuzz`]. Test support.

local Fuzz = require("cosmic.fuzz")

local record fuzz_fixture
end

--- Returns field `i` of an unpacked input, which the generators pack whole.
function fuzz_fixture.field(fields: {string}, i: integer): string
  local field = fields[i]
  assert(field, "the generator packs field " .. tostring(i))
  return field
end

--- Returns up to 120 space-separated numbers under 100, for a property that draws its choices from them.
function fuzz_fixture.draws(src: Fuzz.Source): string
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 120) do
    out[#out + 1] = tostring(src:int(0, 99))
  end
  return table.concat(out, " ")
end

--- Returns `count` arbitrary bytes, for a field of a fixed size.
function fuzz_fixture.exactly(src: Fuzz.Source, count: integer): string
  local out: mut {string} = {}
  for i = 1, count do
    out[i] = string.char(src:int(0, 255))
  end
  return table.concat(out)
end

--- Returns the report that [`Fuzz.run`] raises for `p`, which must fail.
function fuzz_fixture.report(p: Fuzz.Property): string
  local ok, err = pcall(Fuzz.run, p)
  assert(not ok, "the property held")
  return tostring(err)
end

return fuzz_fixture
