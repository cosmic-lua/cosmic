--- A signature checked by a raw public key. Test support.

local Key = require("cosmic.key")

local record key_fixture
end

--- Whether `signature` is one of `message` by the key whose public half is `public`; false too where that is no key.
function key_fixture.verifies(alg: Key.Algorithm, public: string, message: string, signature: string): boolean
  local key, _ = Key.public(alg, public)
  return key ~= nil and key:verify(message, signature)
end

return key_fixture
