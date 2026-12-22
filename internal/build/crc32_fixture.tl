--- A CRC-32 to hold the core to. Test support.

local String = require("cosmic.string")

local record crc32_fixture
end

--- The CRC-32 (IEEE) of `data`, a byte at a time: a reference that shares nothing with the core's.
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
