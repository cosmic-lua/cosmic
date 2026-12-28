--- Big-endian fields in a string, for the tests that damage a file. Test support.

local record bytes_fixture
end

--- Overwrites the big-endian `width`-byte field at `at` in `s`.
function bytes_fixture.set_field(s: string, at: integer, width: integer, value: integer): string
  local packed = string.pack(">i8", value):sub(9 - width)
  return s:sub(1, at - 1) .. packed .. s:sub(at + width)
end

--- Returns the big-endian `width`-byte field at `at` in `s`. Bytes past the end of `s`, which an earlier edit may
--- have cut, are read as 0.
function bytes_fixture.field(s: string, at: integer, width: integer): integer
  local v = 0
  for i = at, at + width - 1 do
    v = (v << 8) | (s:byte(i) or 0)
  end
  return v
end

return bytes_fixture
