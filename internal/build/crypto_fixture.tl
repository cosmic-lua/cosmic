--- Bytes for the tests of the ciphers, hashes and keys. Test support.

local record crypto_fixture
end

--- `n` bytes counting up from `start`, wrapping at 256: the keys, nonces and inputs the Go generator of the vectors
--- used.
function crypto_fixture.counting(n: integer, start: integer): string
  local bytes: mut {string} = {}
  for i = 0, n - 1 do
    bytes[#bytes + 1] = string.char((start + i) % 256)
  end
  return table.concat(bytes)
end

--- `s` with bit `bit` (0 is the lowest bit of the first byte) inverted.
function crypto_fixture.flipped(s: string, bit: integer): string
  local at = bit // 8 + 1
  local byte = assert(s:byte(at))
  return s:sub(1, at - 1) .. string.char(byte ~ (1 << (bit % 8))) .. s:sub(at + 1)
end

return crypto_fixture
