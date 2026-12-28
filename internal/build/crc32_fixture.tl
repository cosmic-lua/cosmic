--- Reference CRC-32 implementation for testing the core. Test support.

local String = require("cosmic.string")

local record crc32_fixture
end

--- Returns the CRC-32 (IEEE) of `data`, computed a byte at a time as a reference that shares nothing with the core's
--- implementation.
function crc32_fixture.reference(data: string): integer
  local c = 0xFFFFFFFF
  for i = 1, #data do
    c = c ~ String.byte_at(data, i)
    for _ = 1, 8 do
      c = (c >> 1) ~ (0xEDB88320 & -(c & 1))
    end
  end
  return c ~ 0xFFFFFFFF
end

return crc32_fixture
