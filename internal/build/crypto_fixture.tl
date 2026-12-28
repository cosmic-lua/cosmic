--- Bytes for the tests of the ciphers, hashes and keys. Test support.

local record crypto_fixture
end

--- Returns `n` bytes counting up from `start`, wrapping at 256: the keys, nonces and inputs used by the Go vector
--- generator.
function crypto_fixture.counting(n: integer, start: integer): string
  local bytes: mut {string} = {}
  for i = 0, n - 1 do
    bytes[#bytes + 1] = string.char((start + i) % 256)
  end
  return table.concat(bytes)
end

--- Returns `s` with bit `bit` inverted (0 is the lowest bit of the first byte).
function crypto_fixture.flipped(s: string, bit: integer): string
  local at = bit // 8 + 1
  local byte = assert(s:byte(at))
  return s:sub(1, at - 1) .. string.char(byte ~ (1 << (bit % 8))) .. s:sub(at + 1)
end

return crypto_fixture
