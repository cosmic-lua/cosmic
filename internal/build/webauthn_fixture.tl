--- A signature as an authenticator spells it. Test support.

local record webauthn_fixture
end

--- Returns the DER INTEGER for the unsigned big-endian `b`.
local function der_int(b: string): string
  local trimmed = b:gsub("^\0+", "")
  if trimmed == "" then trimmed = "\0" end
  if (trimmed:byte(1) or 0) >= 0x80 then trimmed = "\0" .. trimmed end
  return "\2" .. string.char(#trimmed) .. trimmed
end

--- Returns the DER ECDSA-Sig-Value of the 64-byte `raw` (R then S), as WebAuthn spells ES256.
function webauthn_fixture.der_of(raw: string): string
  local body = der_int(raw:sub(1, 32)) .. der_int(raw:sub(33, 64))
  return "\x30" .. string.char(#body) .. body
end

return webauthn_fixture
