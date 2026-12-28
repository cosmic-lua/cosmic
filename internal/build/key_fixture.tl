--- A signature checked by a raw public key. Test support.

local Key = require("cosmic.key")

local record key_fixture
end

--- Returns true if `signature` signs `message` under the public key `public`. Also returns false if `public` is not a
--- valid key.
function key_fixture.verifies(alg: Key.Algorithm, public: string, message: string, signature: string): boolean
  local key, _ = Key.public(alg, public)
  return key ~= nil and key:verify(message, signature)
end

return key_fixture
